defmodule Clay.Eval.Turn do
  @moduledoc """
  One agent turn, spawned the way `Clay.Agent` spawns it: the backend's own
  command (the same arguments, and the MCP config pointing at the service),
  the project directory as cwd, the session resumed. Its replies, tool calls
  and errors go into the chat as the app writes them, so a kept project reads
  like any conversation.

  It also keeps what the eval scores from the raw stream: every tool call
  with its input, which calls failed, the text each one answered, and whether
  its result included an image. Image data is not kept in the call facts.
  """

  alias Clay.{Chat, Project, Projects}
  alias Clay.Agent.{Backend, Claude, Launch, Usage}

  # Clay.Agent leaves these out of the chat too.
  @unlisted ~w(ToolSearch TodoWrite post_note)
  # Enough of a tool's answer to read what it did; looks and fit checks say it first.
  @result_chars 4000

  @type call :: %{String.t() => term()}
  @type result :: %{
          session: String.t() | nil,
          replies: [String.t()],
          calls: [call()],
          seconds: float(),
          error: String.t() | nil,
          timed_out: boolean(),
          notes: [String.t()],
          usage: map() | nil
        }

  @doc """
  Sends `text` (with `images`, project-relative) as one turn and waits for it
  to end, or kills the agent at `deadline` (monotonic milliseconds). A turn
  the backend can't start ends at once with its reason as the error.
  """
  @spec run(Project.t(), String.t(), [String.t()], String.t() | nil, integer()) :: result()
  def run(%Project{} = project, text, images, session, deadline) do
    backend = Backend.for(project.agent_backend)

    with :ok <- Clay.Eval.backend_allowed(project.agent_backend),
         {:ok, command} <- command(backend, project, text, session, images) do
      spawn_turn(project, backend, command, session, deadline)
    else
      {:error, message} when is_binary(message) -> not_started(project, session, message)
      {:error, error} -> not_started(project, session, Exception.message(error))
    end
  end

  defp command(Clay.Agent.Antigravity, project, text, session, images),
    do: Clay.Agent.Antigravity.eval_command(project, text, session, images)

  defp command(backend, project, text, session, images),
    do: backend.command(project, text, session, images)

  defp spawn_turn(project, backend, command, session, deadline) do
    started = System.monotonic_time(:millisecond)

    deadline =
      min(
        deadline,
        started + Application.get_env(:clay, :agent_turn_timeout, to_timeout(hour: 1))
      )

    port =
      Launch.open(command, project.dir, max(deadline - System.monotonic_time(:millisecond), 1))

    usage = Usage.new(Projects.get!(project.slug), session, Launch.passed(command))
    settings = Launch.settings(command)

    usage =
      if backend == Clay.Agent.Antigravity,
        do: %{usage | antigravity_method: "gemini-api-key"},
        else: usage

    state = %{
      project: project,
      backend: backend,
      usage: usage,
      session: session,
      replies: [],
      calls: [],
      failed: MapSet.new(),
      results: %{},
      done: false,
      error: nil,
      timed_out: false,
      notes: [],
      partial: "",
      fail: nil,
      port: port,
      sdk: if(settings, do: %{settings: settings, guard: Claude.guard()}),
      codex: Launch.codex(command)
    }

    state = if state.codex, do: codex_event(state, :start), else: state

    state =
      try do
        collect(port, state, deadline)
      after
        Clay.Process.close(port)
      end

    usage = Usage.record(project.slug, project.agent_backend, state.usage)

    %{
      session: state.session,
      replies: Enum.reverse(state.replies),
      calls:
        state.calls
        |> Enum.reverse()
        |> Enum.map(fn {id, name, input} ->
          %{
            "name" => name,
            "input" => input,
            "error" => MapSet.member?(state.failed, id),
            "result" => get_in(state.results, [id, :text]),
            "has_image" => get_in(state.results, [id, :has_image]) == true
          }
        end),
      seconds: (System.monotonic_time(:millisecond) - started) / 1000,
      error: state.error,
      timed_out: state.timed_out,
      notes: Enum.reverse(state.notes),
      usage: usage
    }
  end

  defp not_started(project, session, message) do
    Chat.append(project, :status, text: message, level: "error")

    %{
      session: session,
      replies: [],
      calls: [],
      seconds: 0.0,
      error: message,
      timed_out: false,
      notes: [],
      usage: nil
    }
  end

  defp collect(port, state, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      failed(port, state, "Stopped: the eval's time limit for this run.", true)
    else
      receive do
        {:codex_event, ^port, event} ->
          collect(port, codex_event(state, event), deadline)

        {^port, {:data, {:noeol, chunk}}} ->
          if byte_size(state.partial) + byte_size(chunk) > Clay.Process.agent_line() do
            failed(port, state, "Agent stdout line limit exceeded.", false)
          else
            collect(port, %{state | partial: state.partial <> chunk}, deadline)
          end

        {^port, {:data, {:eol, chunk}}} ->
          if byte_size(state.partial) + byte_size(chunk) > Clay.Process.agent_line() do
            failed(port, state, "Agent stdout line limit exceeded.", false)
          else
            line = state.partial <> chunk

            state =
              case Jason.decode(line) do
                {:ok, %{} = event} ->
                  observe(event, %{state | partial: ""})

                _ ->
                  Enum.reduce(
                    Backend.decode_line(state.backend, line),
                    %{state | partial: ""},
                    &act/2
                  )
              end

            if state.fail,
              do: failed(port, state, state.fail, false),
              else: collect(port, state, deadline)
          end

        {^port, {:exit_status, 124}} ->
          failed(port, state, "Stopped: the eval's time limit for this run.", true)

        {^port, {:exit_status, 125}} ->
          failed(port, state, "Agent stdout limit exceeded.", false)

        {^port, {:exit_status, status}} ->
          state =
            if state.codex && not state.done, do: codex_event(state, {:exit, status}), else: state

          if status != 0 and not state.done do
            msg = "The agent exited (status #{status})."
            Chat.append(state.project, :status, text: msg, level: "error")
            %{state | error: msg}
          else
            state
          end
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          failed(port, state, "Stopped: the eval's time limit for this run.", true)
      end
    end
  end

  defp failed(port, state, message, timed_out) do
    Clay.Process.stop(port)
    Chat.append(state.project, :status, text: message, level: "error")
    %{state | timed_out: timed_out, error: message, partial: ""}
  end

  defp observe(event, %{codex: %{}} = state), do: codex_event(state, event)

  defp observe(event, state) do
    state = Enum.reduce(state.backend.decode(event), state, &act/2)
    facts(event, state)
  end

  defp facts(event, state) do
    %{
      state
      | calls: Enum.reverse(calls(event)) ++ state.calls,
        failed: Enum.into(failed(event), state.failed),
        results: Map.merge(state.results, results(event)),
        notes: mcp_notes(event) ++ state.notes
    }
  end

  # The same chat entries and session bookkeeping as Clay.Agent.act/2.
  defp act({:write, frame}, state) do
    Launch.send_line(state.port, frame)
    state
  end

  defp act({:timer, event, ms}, state) do
    Process.send_after(self(), {:codex_event, state.port, event}, ms)
    state
  end

  defp act(:close_input, state) do
    Clay.Process.close_input(state.port)
    state
  end

  defp act(:terminate, state) do
    Clay.Process.interrupt(state.port)
    state
  end

  defp act({:observe, event}, state), do: facts(event, state)
  defp act(:interrupted, state), do: %{state | error: state.error || "Stopped."}

  defp act({:codex_error, message}, state) do
    Chat.append(state.project, :status, text: "Agent error: #{message}", level: "error")
    %{state | done: true, error: message}
  end

  defp act({:session, id}, %{session: id} = state), do: state

  defp act({:session, id}, state) do
    project = Projects.get!(state.project.slug)

    Projects.update(project,
      agent_sessions: Map.put(project.agent_sessions, project.agent_backend, id)
    )

    %{state | session: id}
  end

  defp act({:delta, _text}, state), do: state

  defp act({:text, text}, state) do
    if String.trim(text) == "" do
      state
    else
      Chat.append(state.project, :assistant, text: text)
      %{state | replies: [text | state.replies]}
    end
  end

  defp act({:tool, name, _summary}, state) when name in @unlisted, do: state

  defp act({:tool, name, summary}, state) do
    Chat.append(state.project, :tool, name: name, summary: summary)
    state
  end

  defp act({:done, nil}, state), do: %{state | done: true}

  defp act(:plan_refused, state), do: state

  # A Claude SDK turn: the same answers as Clay.Agent gives.
  defp act({:permission, request}, %{sdk: %{}} = state) do
    {line, decision} = Claude.permission(state.project, request)
    Launch.send_line(state.port, line)

    state = %{
      state
      | sdk: %{state.sdk | guard: Claude.guard_asked(state.sdk.guard, request["tool_use_id"])}
    }

    case decision do
      {:deny, reason} -> act({:denied, request["tool_name"], reason}, state)
      {:allow, _} -> state
    end
  end

  defp act({:settings, reply}, %{sdk: %{}} = state) do
    case Claude.settings_check(state.sdk.settings, reply) do
      :ok ->
        Launch.send_line(state.port, %{clay: "go"})
        state

      {:stale, error} ->
        act({:done, error}, state)

      {:error, message} ->
        %{state | fail: state.fail || message}
    end
  end

  defp act({:file_call, id, path}, %{sdk: %{}} = state),
    do: %{state | sdk: %{state.sdk | guard: Claude.guard_call(state.sdk.guard, id, path)}}

  defp act({:tool_ok, id}, %{sdk: %{}} = state) do
    case Claude.unasked_main_write(state.project, state.sdk.guard, id) do
      nil -> state
      message -> %{state | fail: state.fail || message}
    end
  end

  defp act({:denied, tool, reason}, state) do
    Chat.append(state.project, :denied, tool: tool, reason: reason)
    state
  end

  defp act({:usage, scope, counts}, state),
    do: %{state | usage: Usage.put(state.usage, scope, counts)}

  defp act({:runtime, info}, state), do: %{state | usage: Usage.put_runtime(state.usage, info)}
  defp act({:plan, plan}, state), do: %{state | usage: Usage.put_plan(state.usage, plan)}
  defp act({:fail, message}, state), do: %{state | fail: message}

  defp act({:done, error}, state) do
    Chat.append(state.project, :status, text: "Agent error: #{error}", level: "error")
    %{state | done: true, error: "Agent error: #{error}"}
  end

  defp act(_action, state), do: state

  defp codex_event(state, event) do
    {protocol, actions} = Clay.Agent.Codex.Turn.handle(state.codex, event)
    Enum.reduce(actions, %{state | codex: protocol}, &act/2)
  end

  ## The raw stream: Claude Code's stream-json, or `codex exec --json`

  # {call id, tool name, input}
  defp calls(%{"type" => "assistant", "message" => %{"content" => content}})
       when is_list(content) do
    for %{"type" => "tool_use", "id" => id, "name" => name} = block <- content,
        do: {id, short(name), input(block["input"])}
  end

  defp calls(%{"type" => "item.started", "item" => %{"type" => "mcp_tool_call"} = item}),
    do: [{item["id"], item["tool"], input(item["arguments"])}]

  defp calls(%{"type" => "item.started", "item" => %{"type" => "command_execution"} = item}),
    do: [{item["id"], "shell", %{"command" => item["command"]}}]

  defp calls(%{"type" => "item.completed", "item" => %{"type" => "file_change"} = item}),
    do: [
      {item["id"], "edit",
       %{"paths" => for(%{"path" => path} <- item["changes"] || [], do: path)}}
    ]

  defp calls(%{
         "method" => "session/update",
         "params" => %{
           "update" =>
             %{"sessionUpdate" => "tool_call", "toolCallId" => id, "name" => name} = tool
         }
       })
       when is_binary(id) and is_binary(name),
       do: [{id, String.replace_prefix(name, "mcp_clay_", ""), input(tool["rawInput"])}]

  defp calls(_event), do: []

  defp failed(%{"type" => "user", "message" => %{"content" => content}}) when is_list(content) do
    for %{"type" => "tool_result", "tool_use_id" => id, "is_error" => true} <- content, do: id
  end

  defp failed(%{"type" => "item.completed", "item" => %{"type" => type} = item})
       when type in ["mcp_tool_call", "command_execution"] do
    tool_error? = match?(%{"result" => %{"isError" => true}}, item)

    if item["status"] == "failed" or item["error"] not in [nil, %{}] or tool_error?,
      do: [item["id"]],
      else: []
  end

  defp failed(%{
         "method" => "session/update",
         "params" => %{
           "update" => %{
             "sessionUpdate" => "tool_call_update",
             "toolCallId" => id,
             "status" => "failed"
           }
         }
       }),
       do: [id]

  defp failed(_event), do: []

  # {call id, the text it answered}
  defp results(%{"type" => "user", "message" => %{"content" => content}}) when is_list(content) do
    for %{"type" => "tool_result", "tool_use_id" => id} = block <- content,
        into: %{},
        do: {id, answer(block["content"])}
  end

  defp results(%{"type" => "item.completed", "item" => %{"type" => "mcp_tool_call"} = item}) do
    content =
      case item do
        %{"result" => %{"content" => content}} -> content
        %{"error" => %{"message" => message}} -> message
        _ -> nil
      end

    %{item["id"] => answer(content)}
  end

  defp results(%{"type" => "item.completed", "item" => %{"type" => "command_execution"} = item}),
    do: %{item["id"] => answer(item["aggregated_output"])}

  defp results(%{
         "method" => "session/update",
         "params" => %{
           "update" =>
             %{"sessionUpdate" => "tool_call_update", "toolCallId" => id, "status" => status} =
               tool
         }
       })
       when status in ["completed", "failed"] do
    content =
      tool["rawOutput"] ||
        Enum.flat_map(if(is_list(tool["content"]), do: tool["content"], else: []), fn
          %{"type" => "content", "content" => block} -> [block]
          _ -> []
        end)

    %{id => answer(content)}
  end

  defp results(_event), do: %{}

  defp answer(content) do
    %{
      text: text(content),
      has_image:
        is_list(content) and
          Enum.any?(content, fn
            %{"type" => "image", "data" => data} when is_binary(data) and data != "" ->
              true

            %{"type" => "image", "source" => %{"type" => "base64", "data" => data}}
            when is_binary(data) and data != "" ->
              true

            _ ->
              false
          end)
    }
  end

  defp text(content) when is_binary(content), do: String.slice(content, 0, @result_chars)

  defp text(content) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => t} when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("\n")
    |> String.slice(0, @result_chars)
  end

  defp text(_content), do: nil

  # Without Clay's tools the run can't pass; say why instead of leaving a puzzle.
  defp mcp_notes(%{"type" => "system", "subtype" => "init", "mcp_servers" => servers})
       when is_list(servers) do
    for %{"name" => "clay", "status" => status} <- servers,
        status != "connected",
        do: "Clay's MCP server didn't connect for the agent (#{status})."
  end

  defp mcp_notes(_event), do: []

  defp short("mcp__clay__" <> name), do: name
  defp short(name), do: name

  # Native Codex frames use an object; older frames can carry JSON text.
  defp input(%{} = input), do: input

  defp input(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = input} -> input
      _ -> %{}
    end
  end

  defp input(_), do: %{}
end
