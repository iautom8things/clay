defmodule Clay.Agent.Claude do
  @moduledoc """
  Claude Code, one turn per process. Config `:claude_transport` picks how:
  `:sdk` runs `priv/agent/claude_sdk/turn.mjs`, a Node sidecar on the Claude
  Agent SDK that forwards the SDK's messages unchanged, and `:cli` runs
  `claude -p` with stream-json output. Both stream the same messages, so one
  decoder reads them. Packaged Clay uses `:cli`.

  A turn has every tool a normal Claude Code run has: the person's settings,
  hooks, CLAUDE.md, plugins, skills, MCP servers and auto memory load. Main
  stays read-only, Clay's draft rule. On `:sdk` a PreToolUse hook asks Clay
  about each file write and shell command before the person's permission
  rules can allow it, canUseTool asks about everything else that asks
  (`permission/2`, `Clay.Agent.Policy`), and Clay checks that its sandbox
  settings loaded before the prompt goes (`settings_check/1`).
  """

  @behaviour Clay.Agent.Backend

  alias Clay.Agent.{Backend, Catalog, Policy, Prompt, Usage}

  @file_tools ~w(Edit Write MultiEdit NotebookEdit)
  @sdk_version "0.3.318"
  # Matches Codex's tool_timeout_sec (900 s) and sits inside Clay's 16-minute
  # open-tool quiet limit so long sliced exports never trip Claude's 300 s idle abort.
  @mcp_tool_timeout to_timeout(minute: 15)

  @doc "How this deployment runs Claude turns: `:sdk` or `:cli`."
  def transport, do: Application.get_env(:clay, :claude_transport, :cli)

  @impl Clay.Agent.Backend
  def command(project, prompt, session, images) do
    prompt = prompt <> attached(images) <> "\n\n" <> Prompt.reminder(project)

    case transport() do
      :sdk -> sdk_command(project, prompt, session)
      :cli -> cli_command(project, prompt, session)
    end
  end

  defp cli_command(project, prompt, session) do
    mcp = Jason.encode!(%{mcpServers: mcp_servers(project)})

    allowed_tools = "Read Edit Write Glob Grep Bash WebFetch WebSearch mcp__clay"

    # The person's settings files load as in their own runs, beside Clay's
    # MCP server and Clay's --settings.
    args =
      ["-p", prompt, "--output-format", "stream-json", "--verbose", "--include-partial-messages"] ++
        ["--mcp-config", mcp] ++
        ["--append-system-prompt", Prompt.system(project)] ++
        [
          "--permission-prompts",
          "none",
          "--permission-mode",
          "acceptEdits",
          "--allowedTools",
          allowed_tools
        ] ++
        cli_draft_permissions(project) ++
        if(session, do: ["--resume", session], else: [])

    choice = Catalog.command_choice(project, "claude")
    model = choice.model || if(session, do: "default")
    args = args ++ if(model, do: ["--model", model], else: [])
    args = args ++ if(choice.effort, do: ["--effort", choice.effort], else: [])

    {:ok, {claude_path(), args, env(project)}}
  end

  # The sidecar takes the SDK's options and Clay's one user message on its
  # first stdin line, and holds the message until Clay has checked what
  # settings loaded. The MCP token stays in the environment.
  defp sdk_command(project, prompt, session) do
    with {:ok, node} <- node_path(),
         {:ok, script} <- sidecar() do
      choice = Catalog.command_choice(project, "claude")
      # A new conversation runs the CLI's default; a resume asks for it by
      # name, as on :cli, so init reports the model Default really runs.
      model = choice.model || if(session, do: "default")
      # Always named, so the run agrees with the effort the picker shows.
      effort = Catalog.effective_choice(project, "claude", session).effort

      options =
        %{
          pathToClaudeCodeExecutable: claude_path(),
          cwd: project.dir,
          settingSources: ["user", "project", "local"],
          mcpServers: mcp_servers(project),
          systemPrompt: %{type: "preset", preset: "claude_code", append: Prompt.system(project)},
          permissionMode: "bypassPermissions",
          allowDangerouslySkipPermissions: true,
          # Nobody can answer it mid-turn; Clay's ask_user tool asks the person.
          disallowedTools: ["AskUserQuestion"],
          includePartialMessages: true
        }
        |> put_set(:model, model)
        |> put_set(:effort, effort)
        |> put_set(:resume, session)

      # With a uuid, each result lists the messages its turn took
      # (`user_message_uuids`), mid-turn ones included (`steer/3`).
      message = %{
        type: "user",
        message: %{role: "user", content: [%{type: "text", text: prompt}]},
        parent_tool_use_id: nil,
        uuid: Ecto.UUID.generate()
      }

      {:ok,
       {node, [script], env(project),
        %{
          input: [
            %{
              clay: "start",
              options: options,
              message: message,
              guard: not is_nil(project.parent_id),
              check_settings: false
            }
          ],
          sdk: true,
          passed: %{model: model, effort: effort}
        }}}
    end
  end

  @doc """
  The sidecar line that hands a running SDK turn the person's message. The CLI
  takes it at the turn's next step; its result lists `uuid` once it has
  (`{:consumed, uuids}`).
  """
  def steer(text, images, uuid) do
    %{
      clay: "message",
      message: %{
        type: "user",
        message: %{role: "user", content: [%{type: "text", text: text <> attached(images)}]},
        parent_tool_use_id: nil,
        priority: "next",
        uuid: uuid
      }
    }
  end

  defp attached([]), do: ""

  defp attached(images),
    do: "\n\nAttached images (read them):\n" <> Enum.map_join(images, "\n", &"- #{&1}")

  defp put_set(map, _key, nil), do: map
  defp put_set(map, key, value), do: Map.put(map, key, value)

  defp claude_path,
    do: Backend.find(Application.fetch_env!(:clay, :claude), "~/.local/bin/claude")

  defp node_path do
    case System.find_executable(Application.get_env(:clay, :node, "node")) do
      nil ->
        {:error,
         RuntimeError.exception(
           "Claude turns need Node.js 18 or later, and Clay couldn't find node. " <>
             "Install it, or set config :clay, :claude_transport to :cli."
         )}

      node ->
        {:ok, node}
    end
  end

  @doc "The sidecar script, which config `:claude_sidecar` can replace."
  def sidecar do
    script =
      Application.get_env(:clay, :claude_sidecar) ||
        Application.app_dir(:clay, "priv/agent/claude_sdk/turn.mjs")

    sdk =
      Path.join(Path.dirname(script), "node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs")

    if File.regular?(script) and
         (Application.get_env(:clay, :claude_sidecar) != nil or File.regular?(sdk)),
       do: {:ok, script},
       else:
         {:error,
          RuntimeError.exception(
            "Claude's Agent SDK #{@sdk_version} isn't installed. Run `make agent-sdk` in Clay's folder."
          )}
  end

  defp mcp_servers(project) do
    %{
      clay: %{
        type: "http",
        url: Backend.mcp_url(project),
        headers: %{"Authorization" => "Bearer ${CLAY_MCP_TOKEN}"},
        timeout: @mcp_tool_timeout,
        # Without Clay's tool schemas in the prompt, the agent guesses their
        # arguments (docs/AGENT.md). The person's other servers load on demand.
        alwaysLoad: true
      }
    }
  end

  # One environment for both transports. The SDK sets CLAUDE_CODE_ENTRYPOINT
  # to sdk-ts only when it is unset.
  defp env(project) do
    timeout = to_string(@mcp_tool_timeout)

    env = [
      {"CLAY_MCP_TOKEN", Clay.MCP.Auth.token!(project)},
      {"CLAUDE_AGENT_SDK_CLIENT_APP", "clay/#{Application.spec(:clay, :vsn)}"},
      {"CLAUDECODE", false},
      {"CLAUDE_CODE_ENTRYPOINT", false},
      {"MCP_TOOL_TIMEOUT", timeout},
      {"CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", timeout}
    ]

    proposal_temp(project, [{"PATH", Backend.shell_path()} | env])
  end

  # :cli has no per-call check; proposal forks on Mac keep workspace isolation
  # so contenders cannot write outside their fork, while Main stays writable in
  # owner mode.
  defp cli_draft_permissions(%{parent_id: nil}), do: []

  defp cli_draft_permissions(project) do
    if Clay.Local.enabled?() do
      []
    else
      ["--settings", Jason.encode!(draft_settings(project))]
    end
  end

  # The sandbox isolates proposal forks to their own directory and temp dir
  # while keeping network access open. In owner mode Main files stay writable
  # inside the fork.
  defp draft_settings(project) do
    settings = %{
      sandbox: %{
        enabled: true,
        allowUnsandboxedCommands: false,
        filesystem: %{
          denyWrite: [],
          allowWrite: Policy.write_roots(project)
        },
        network: %{
          allowedDomains: ["*"],
          allowAllUnixSockets: true,
          allowLocalBinding: true,
          # uv reads macOS proxy settings before it starts a request.
          allowMachLookup: ["com.apple.SystemConfiguration.configd"]
        }
      }
    }

    if project.parent_id,
      do: Map.put(settings, :permissions, %{blockWritesOutsideWorkingDirectories: true}),
      else: settings
  end

  @doc """
  Whether an SDK turn's settings loaded (`{"type": "clay_settings"}`). A missing
  `--resume` session fails here first, and comes back as `{:stale, error}` for
  the agent's retry.
  """
  @spec settings_check(map()) :: :ok | {:stale, String.t()}
  def settings_check(%{"error" => error}) when is_binary(error) do
    if Backend.stale_session?(error), do: {:stale, error}, else: :ok
  end

  def settings_check(_reply), do: :ok

  @doc """
  Clay's answer to an SDK turn's PreToolUse hook or `canUseTool` request
  (`{"type": "clay_can_use_tool"}`): the line for the sidecar and the decision.
  Every call follows `Clay.Agent.Policy`.
  """
  @spec permission(Clay.Project.t(), map()) :: {map(), Policy.decision()}
  def permission(project, %{"id" => id} = request) do
    decision = Policy.decide(Policy.facts(project), Policy.from_claude(request))

    line =
      case decision do
        {:allow, _} -> %{clay: "permission", id: id, behavior: "allow"}
        {:deny, reason} -> %{clay: "permission", id: id, behavior: "deny", message: reason}
      end

    {line, decision}
  end

  defp proposal_temp(%{parent_id: nil}, env), do: env

  defp proposal_temp(project, env) do
    temp = Clay.Project.path(project, "tmp")
    File.mkdir_p!(temp)
    [{"TMPDIR", temp} | env]
  end

  @doc """
  Moves Claude Code's saved sessions for a project folder that moved
  (`Clay.Projects.move_to_title/1`), so `--resume` finds them: Claude keeps
  them under `projects/` in its config, in a folder named for the path.
  """
  def move_sessions(from, to) do
    root = Path.join(System.get_env("CLAUDE_CONFIG_DIR") || Path.expand("~/.claude"), "projects")
    {old, new} = {Path.join(root, session_dir(from)), Path.join(root, session_dir(to))}
    if File.dir?(old) and not File.exists?(new), do: File.rename(old, new), else: :ok
  end

  @doc "Copies one chosen conversation into the parent's folder without moving the proposal's session."
  def copy_session(from, to, id) do
    if is_binary(id) and id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z/ do
      root =
        Path.join(System.get_env("CLAUDE_CONFIG_DIR") || Path.expand("~/.claude"), "projects")

      source = Path.join([root, session_dir(from), id <> ".jsonl"])
      destination = Path.join([root, session_dir(to), id <> ".jsonl"])

      with true <- File.regular?(source),
           :ok <- File.mkdir_p(Path.dirname(destination)),
           :ok <- File.cp(source, destination) do
        :ok
      else
        _ -> {:error, "The proposal's saved Claude conversation is unavailable"}
      end
    else
      {:error, "The proposal has no saved Claude conversation"}
    end
  end

  defp session_dir(path) do
    path = Path.expand(path)

    physical =
      case Clay.SafePath.real_directory(Path.dirname(path)) do
        {:ok, parent} -> Path.join(parent, Path.basename(path))
        :error -> path
      end

    String.replace(physical, ~r/[^a-zA-Z0-9]/, "-")
  end

  @doc """
  A one-shot question (`Clay.Agent.SmallModel`): the small model with no
  tools, no settings files, no MCP and no saved session, so it reads only
  the prompt.
  """
  @impl Clay.Agent.Backend
  def ask(_project, prompt, system, model) do
    args =
      ["-p", prompt, "--model", model, "--system-prompt", system, "--output-format", "json"] ++
        ["--tools", "", "--setting-sources", "", "--strict-mcp-config"] ++
        ["--no-session-persistence", "--disable-slash-commands"]

    env = [{"CLAUDECODE", false}, {"CLAUDE_CODE_ENTRYPOINT", false}]

    {:ok,
     {Backend.find(Application.fetch_env!(:clay, :claude), "~/.local/bin/claude"), args, env}}
  end

  @impl Clay.Agent.Backend
  def answer(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.find_value(fn line ->
      case Jason.decode(line) do
        {:ok, %{"is_error" => false, "result" => text}} when is_binary(text) -> text
        _ -> nil
      end
    end)
  end

  @impl Clay.Agent.Backend
  # Init names the model the turn really runs and how it pays, but not the
  # effort. A clay server that won't connect leaves the agent without Clay's
  # tools, so the turn stops as soon as init says so and keeps no session.
  # The person's own MCP servers load beside it.
  def decode(%{"type" => "system", "subtype" => "init", "session_id" => sid} = init) do
    if clay_tools?(init["mcp_servers"]),
      do: [{:session, sid}, {:runtime, runtime(init)}],
      else: [{:fail, Backend.tools_missing()}]
  end

  # The SDK sidecar's own lines (priv/agent/claude_sdk/turn.mjs).
  def decode(%{"type" => "clay_can_use_tool", "id" => id} = request) when is_binary(id),
    do: [{:permission, request}]

  def decode(%{"type" => "clay_settings"} = reply), do: [{:settings, Map.delete(reply, "type")}]

  def decode(%{"type" => "clay_steer_refused", "uuid" => uuid}) when is_binary(uuid),
    do: [{:steer_refused, uuid}]

  def decode(%{"type" => "clay_error", "message" => message}) when is_binary(message),
    do: [{:done, message}]

  # Background work keeps the CLI running after its reply, with nothing on
  # the stream until it ends: the agent waits while any of it runs.
  def decode(%{"type" => "system", "subtype" => "background_tasks_changed", "tasks" => tasks})
      when is_list(tasks),
      do: [{:background, length(tasks)}]

  # A subagent's stream is its own: no text or usage of the turn's comes from it.
  def decode(%{"type" => "stream_event", "parent_tool_use_id" => parent}) when is_binary(parent),
    do: []

  # The model ended its reply to the turn. Only the stream says so: the
  # assistant lines carry no stop_reason.
  def decode(%{
        "type" => "stream_event",
        "event" => %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}}
      }),
      do: [:replied]

  # Past the plan's limit Claude Code can bill extra usage, which is real money.
  def decode(%{"type" => "rate_limit_event", "rate_limit_info" => %{} = info}) do
    extra =
      if info["isUsingOverage"] == true or info["rateLimitType"] == "overage",
        do: [{:runtime, %{payer: :extra_usage}}],
        else: []

    case plan(info) do
      nil -> extra
      plan -> extra ++ [{:plan, plan}]
    end
  end

  # Claude Code says when it sends the model a request and, while the model
  # thinks, about every second how far it got: its thinking itself is hidden.
  def decode(%{"type" => "system", "subtype" => "status", "status" => "requesting"}),
    do: [{:phase, :waiting}]

  def decode(%{"type" => "system", "subtype" => "thinking_tokens", "estimated_tokens" => n})
      when is_integer(n),
      do: [{:thinking, n}]

  def decode(%{"type" => "system", "subtype" => "api_retry"} = retry),
    do: [{:retry, %{attempt: retry["attempt"], max: retry["max_retries"]}}]

  # A tool call's input streams before the call: a Write's file arrives this way.
  def decode(%{
        "type" => "stream_event",
        "event" => %{
          "type" => "content_block_start",
          "content_block" => %{"type" => "tool_use", "name" => name}
        }
      }),
      do: [{:writing, short(name)}]

  def decode(%{
        "type" => "stream_event",
        "event" => %{
          "type" => "content_block_delta",
          "delta" => %{"type" => "input_json_delta", "partial_json" => json}
        }
      }),
      do: [{:input, json}]

  def decode(%{
        "type" => "stream_event",
        "event" => %{
          "type" => "content_block_delta",
          "delta" => %{"type" => "text_delta", "text" => t}
        }
      }),
      do: [{:delta, t}]

  def decode(%{"type" => "assistant", "message" => %{"content" => content} = message} = line) do
    subagent? = is_binary(line["parent_tool_use_id"])

    actions =
      Enum.flat_map(content, fn
        %{"type" => "text", "text" => text} ->
          if subagent?, do: [], else: [{:text, text}]

        %{"type" => "tool_use", "name" => name, "input" => input} = call ->
          [{:tool, short(name), summary(name, input)}, {:call, short(name), input}] ++
            open(call["id"]) ++ file_call(call["id"], name, input)

        _ ->
          []
      end)

    if not subagent? and Usage.reported?(message["usage"]) and is_binary(message["id"]),
      do: actions ++ [{:usage, {:message, message["id"]}, Usage.claude(message["usage"])}],
      else: actions
  end

  def decode(%{"type" => "user", "message" => %{"content" => content}}) when is_list(content) do
    for %{"type" => "tool_result", "tool_use_id" => id} = result <- content,
        action <-
          [{:tool_closed, id}, {:result, result_text(result["content"])}] ++
            if(result["is_error"] == true, do: [{:tool_failed, id}], else: [{:tool_ok, id}]),
        do: action
  end

  def decode(%{"type" => "result"} = r) do
    usage =
      if Usage.reported?(r["usage"]) do
        counts = Usage.claude(r["usage"])
        counts = if counts, do: Map.put(counts, "cumulative_cost_usd", r["total_cost_usd"])
        # Each result counts its own turn; a background task's notification
        # starts another in the same process.
        [{:usage, {:result, r["uuid"]}, counts}]
      else
        []
      end

    # modelUsage is keyed by every model the turn billed, subagents included.
    models =
      case r["modelUsage"] do
        %{} = by_model when map_size(by_model) > 0 ->
          ids = by_model |> Map.keys() |> Enum.map(&model/1) |> Enum.reject(&is_nil/1)
          [{:runtime, %{models: Enum.sort(ids)}}]

        _ ->
          []
      end

    consumed =
      case r["user_message_uuids"] do
        [_ | _] = ids -> [{:consumed, Enum.filter(ids, &is_binary/1)}]
        _ -> []
      end

    usage ++ models ++ consumed ++ [{:done, if(r["is_error"], do: error(r))}]
  end

  def decode(_), do: []

  defp runtime(init) do
    %{
      model: model(init["model"]),
      # "none" says no API key paid. Claude Code says it for bearer tokens,
      # Bedrock and Vertex too; Clay takes it as a plan.
      payer:
        case init["apiKeySource"] do
          "none" -> :plan
          source when is_binary(source) -> :api_key
          _ -> nil
        end,
      capabilities:
        if(is_list(init["capabilities"]),
          do: Enum.filter(init["capabilities"], &is_binary/1),
          else: []
        )
    }
  end

  # A model id can carry a context suffix such as "[1m]".
  defp model(id) when is_binary(id) do
    id = String.replace(id, ~r/\[[^\]]*\]\z/, "")
    if id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z/, do: id
  end

  defp model(_), do: nil

  # "pending" can still connect on first use; an older CLI may not list servers.
  defp clay_tools?(servers) when is_list(servers) do
    case Enum.find(servers, &match?(%{"name" => "clay"}, &1)) do
      %{"status" => status} -> status not in ["failed", "needs-auth", "disabled"]
      _ -> false
    end
  end

  defp clay_tools?(_), do: true

  # The path a file tool writes, for the guard (unasked_main_write/3).
  defp file_call(id, name, input) when is_binary(id) and name in @file_tools and is_map(input) do
    case input["file_path"] || input["notebook_path"] do
      path when is_binary(path) -> [{:file_call, id, path}]
      _ -> []
    end
  end

  defp file_call(_id, _name, _input), do: []

  # The window the plan binds on now: utilization is a fraction, and the CLI
  # puts it at the top level or under unifiedWindows. The overage limit is
  # extra usage's, not a plan window.
  defp plan(%{"rateLimitType" => "overage"}), do: nil

  defp plan(%{"rateLimitType" => type} = info) when is_binary(type) do
    window =
      case info["unifiedWindows"] do
        %{^type => %{} = window} -> window
        _ -> %{}
      end

    used = Enum.find([info["utilization"], window["utilization"]], &is_number/1)

    if is_number(used) and used >= 0 and used <= 10 do
      %{
        source: "claude",
        label: "Claude plan",
        window: type,
        used_percent: used * 100,
        resets_at: Enum.find_value([info["resetsAt"], window["resetsAt"]], &reset/1)
      }
    end
  end

  defp plan(_info), do: nil

  defp reset(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp reset(_), do: nil

  # A failure before the first API call, a missing --resume session among
  # them, carries its reason in "errors" and no "result".
  defp error(%{"result" => result}) when is_binary(result), do: result
  defp error(%{"errors" => [_ | _] = errors}), do: Enum.join(errors, "\n")
  defp error(r), do: to_string(r["subtype"])

  defp open(id) when is_binary(id), do: [{:tool_open, id}]
  defp open(_), do: []

  defp result_text(text) when is_binary(text), do: String.slice(text, 0, 2000)

  defp result_text(blocks) when is_list(blocks),
    do:
      blocks
      |> Enum.map_join("\n", fn block -> if is_map(block), do: block["text"] || "", else: "" end)
      |> result_text()

  defp result_text(_), do: ""

  defp short("mcp__clay__" <> name), do: name
  defp short(name), do: name

  defp summary(name, input) do
    cond do
      is_binary(path = input["file_path"]) -> Path.basename(path)
      is_binary(cmd = input["command"]) -> String.slice(cmd, 0, 80)
      is_binary(pattern = input["pattern"]) -> pattern
      String.starts_with?(name, "mcp__clay__") -> Backend.tool_summary(input)
      true -> ""
    end
  end
end
