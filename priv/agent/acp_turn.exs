# A dependency-free, one-turn ACP v1 transport shared by Antigravity and Grok.
# stdout is JSONL for Clay's CLI loops.
defmodule ClayACPTurn do
  @max_line 64 * 1024 * 1024
  @auth_prefix "Open the following link to authenticate the ACP server: "
  @grok_hook_id "clay-pre"
  @grok_hook_timeout 600

  def main do
    try do
      [json] = System.argv()
      config = JSON.decode!(json)
      provider = config["provider"] || "antigravity"
      Process.put(:acp_provider, provider)
      policy = if config["policy"], do: JSON.decode!(File.read!(config["policy"])), else: %{}
      if config["policy"], do: File.rm(config["policy"])
      run(Map.put(config, "policy", policy))
    rescue
      _ ->
        provider = Process.get(:acp_provider, "antigravity")

        fail(
          "#{provider_label(provider)} could not read its turn configuration." <>
            provider_hint(provider)
        )
    catch
      {:acp_error, message} -> fail(message)
    end
  end

  defp provider(config), do: config["provider"] || "antigravity"
  defp provider_label("grok"), do: "Grok"
  defp provider_label(_), do: "Antigravity"
  defp provider_hint("grok"), do: ""
  defp provider_hint(_), do: " See /settings/antigravity."
  defp provider_open_hint("grok"), do: ""
  defp provider_open_hint(_), do: " Open /settings/antigravity."

  defp run(config) do
    stderr =
      Path.join(
        System.get_env("TMPDIR") || System.tmp_dir!(),
        "clay-acp-#{System.pid()}-#{System.system_time(:nanosecond)}.stderr"
      )

    File.write!(stderr, "", [:exclusive])
    File.chmod!(stderr, 0o600)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, @max_line},
        args: ["-c", ~s(exec "$@" 2>"$0"), stderr, config["binary"] | config["args"] || []],
        cd: config["cwd"]
      ])

    child =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    owner = self()
    System.trap_signal(:sigterm, :clay_acp, fn -> send(owner, :stop) end)

    state = %{
      port: port,
      config: config,
      provider: provider(config),
      session_id: nil,
      next: 1,
      text: "",
      buffer: "",
      replay: false,
      denied: false,
      finished: false,
      upstream_error: nil,
      stderr: stderr,
      stderr_offset: 0,
      stderr_pending: "",
      auth_url: nil
    }

    try do
      {init, state} =
        request(state, "initialize", %{
          protocolVersion: 1,
          clientInfo: %{name: "Clay", version: config["version"] || "0.1.0"},
          clientCapabilities: %{fs: %{readTextFile: false, writeTextFile: false}, terminal: false}
        })

      emit(%{type: "clay.initialize", result: init})
      if config["operation"] != "initialize", do: session(state, init)
    after
      stop_child(child)
      close_port(port)
      File.rm(stderr)
    end
  end

  defp session(%{provider: "grok"} = state, init) do
    config = state.config
    op = config["operation"]
    caps = init["agentCapabilities"] || %{}
    {method, replay} = open_method(config, caps, "grok")

    system_supported? = get_in(caps, ["systemPrompt"]) not in [nil, false]

    params = %{
      cwd: config["cwd"],
      mcpServers: mcp_servers(config),
      _meta: %{
        "x.ai/hooks" => %{
          "pre_tool_use" => [
            %{
              "matcher" => ".*",
              "hookCallbackIds" => [@grok_hook_id],
              "timeout" => @grok_hook_timeout
            }
          ]
        }
      }
    }

    params =
      if method == "session/new" and system_supported? and is_binary(config["system"]) and
           config["system"] != "",
         do: Map.put(params, :systemPrompt, config["system"]),
         else: params

    params =
      if config["session"], do: Map.put(params, :sessionId, config["session"]), else: params

    {opened, state} = request(%{state | replay: replay}, method, params)
    sid = config["session"] || opened["sessionId"]

    unless is_binary(sid) and sid != "",
      do: error("Grok returned a malformed session id.")

    state = %{state | replay: false, text: "", session_id: sid}
    emit(%{type: "clay.session", sessionId: sid})
    emit(%{type: "clay.config", configOptions: opened["configOptions"] || []})

    if op in ["turn", "ask"] do
      state = configure_grok(state, sid, opened["configOptions"] || [])

      prepend_system? =
        method == "session/new" and not system_supported? and is_binary(config["system"]) and
          config["system"] != ""

      blocks = prompt(config, if(prepend_system?, do: config["system"], else: nil))
      {result, state} = prompt_turn(state, sid, blocks, 3, %{})
      flush_text(state)

      emit(%{
        type: "clay.done",
        stopReason: result["stopReason"],
        usage: result["usage"]
      })
    else
      emit(%{type: "clay.done", stopReason: "end_turn"})
    end
  end

  defp session(state, init) do
    config = state.config
    op = config["operation"]

    state =
      if op in ["authenticate", "refresh", "turn", "ask"] and
           config["auth_method"] == "gemini-api-key" do
        {_, state} = request(state, "authenticate", %{methodId: "gemini-api-key"})
        state
      else
        state
      end

    state =
      if op == "authenticate" and config["auth_method"] == "oauth-personal" do
        {_, state} = request(state, "authenticate", %{methodId: "oauth-personal"})
        state
      else
        state
      end

    if op == "logout" do
      {_, _} = request(state, "logout", %{})
      emit(%{type: "clay.done", stopReason: "end_turn"})
    else
      caps = init["agentCapabilities"] || %{}
      {method, replay} = open_method(config, caps, "antigravity")

      small? = op == "ask"

      meta = %{
        disabledTools: if(small?, do: disabled_tools(), else: person_tools()),
        systemPrompt: %{append: config["system"] || ""}
      }

      params = %{
        cwd: config["cwd"],
        mcpServers: mcp_servers(config),
        _meta: %{antigravity: meta}
      }

      params =
        if config["session"], do: Map.put(params, :sessionId, config["session"]), else: params

      {opened, state} = request(%{state | replay: replay}, method, params)
      sid = config["session"] || opened["sessionId"]

      unless is_binary(sid) and sid != "",
        do: error("Antigravity returned a malformed session id.")

      state = %{state | replay: false, text: "", session_id: sid}
      options = opened["configOptions"] || []
      emit(%{type: "clay.session", sessionId: sid})
      emit(%{type: "clay.config", configOptions: options})

      if op in ["turn", "ask"] do
        state = configure(state, sid, options)

        {result, state} = prompt_turn(state, sid, prompt(config, nil), 3, %{})
        flush_text(state)

        done_frame = %{
          type: "clay.done",
          stopReason: result["stopReason"],
          usage: result["usage"]
        }

        done_frame =
          case upstream_error(result, state) do
            nil ->
              done_frame

            err ->
              Map.put(
                done_frame,
                :error,
                "#{provider_label(state.provider)}: " <> safe_error(err, state.provider)
              )
          end

        emit(done_frame)
      else
        state = probe_model_efforts(state, sid, options)
        emit(%{type: "clay.done", stopReason: "end_turn"})
        state
      end
    end
  end

  defp open_method(config, caps, provider) do
    cond do
      is_nil(config["session"]) ->
        {"session/new", false}

      is_map(get_in(caps, ["sessionCapabilities", "resume"])) ->
        {"session/resume", false}

      caps["loadSession"] == true ->
        {"session/load", true}

      true ->
        error("#{provider_label(provider)} cannot resume this session. Start a new conversation.")
    end
  end

  # During Antigravity refresh/authenticate, query each Gemini model's thought_level
  # options through set_config_option without starting any turn or spending tokens.
  defp probe_model_efforts(state, sid, options) do
    model_option = Enum.find(options, &(&1["id"] == "model" or &1["category"] == "model"))

    gemini_ids =
      if is_map(model_option) do
        option_choices(model_option)
        |> Enum.map(& &1["value"])
        |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "gemini-")))
        |> Enum.uniq()
      else
        []
      end

    current_model = model_option && model_option["currentValue"]

    {state, model_efforts} =
      Enum.reduce(gemini_ids, {state, %{}}, fn model_id, {acc, collected} ->
        if model_id == current_model do
          {acc, put_thought_entry(collected, model_id, options)}
        else
          case try_request(acc, "session/set_config_option", %{
                 sessionId: sid,
                 configId: model_option["id"],
                 value: model_id
               }) do
            {:ok, result, acc} ->
              updated = result["configOptions"] || options
              {acc, put_thought_entry(collected, model_id, updated)}

            {:error, acc} ->
              {acc, collected}
          end
        end
      end)

    if map_size(model_efforts) > 0 do
      emit(%{type: "clay.model_efforts", modelEfforts: model_efforts})
    end

    state
  end

  defp put_thought_entry(collected, model_id, options) do
    thought =
      Enum.find(options, &(&1["category"] == "thought_level" or &1["id"] == "thought_level"))

    if is_map(thought) do
      efforts =
        thought
        |> option_choices()
        |> Enum.map(& &1["value"])
        |> Enum.filter(&is_binary/1)

      Map.put(collected, model_id, %{
        "efforts" => efforts,
        "default" => thought["currentValue"]
      })
    else
      collected
    end
  end

  defp option_choices(option) do
    Enum.flat_map(option["options"] || [], fn
      %{"value" => _} = entry -> [entry]
      %{"options" => nested} when is_list(nested) -> nested
      _ -> []
    end)
  end

  defp prompt_turn(state, sid, blocks, retries, prior_usage) do
    {result, state} =
      request(
        %{state | denied: false, text: "", finished: false, upstream_error: nil},
        "session/prompt",
        %{
          sessionId: sid,
          prompt: blocks
        }
      )

    unless is_binary(result["stopReason"]),
      do: error("#{provider_label(state.provider)} returned a malformed prompt result.")

    raw_usage = extract_usage(result)
    usage = add_usage(prior_usage, raw_usage)
    Process.put(:prompt_usage, usage)

    if not owner_mode?(state) and state.denied and state.text == "" and not state.finished and
         result["stopReason"] == "end_turn" do
      if retries == 0,
        do:
          error(
            "#{provider_label(state.provider)} stopped after Clay's project policy refused an operation. Work in a draft."
          )

      prompt_turn(
        state,
        sid,
        [
          %{
            type: "text",
            text:
              "Clay's project policy refused the last operation. Main design files are protected. Write design files only in a draft's folder, with file tools, shell commands or Clay MCP tools. Continue the original task without repeating the refused operation, or explain what you could not finish."
          }
        ],
        retries - 1,
        usage
      )
    else
      {Map.put(result, "usage", usage), state}
    end
  end

  defp extract_usage(%{"usage" => %{} = usage}), do: normalize_usage_keys(usage)

  defp extract_usage(%{"_meta" => %{"usage" => %{} = usage}}),
    do: normalize_usage_keys(usage)

  defp extract_usage(_), do: nil

  defp normalize_usage_keys(usage) do
    usage
    |> maybe_alias("cachedWriteTokens", "cacheCreationTokens")
    |> maybe_alias("thoughtTokens", "reasoningTokens")
  end

  defp maybe_alias(map, target, source) do
    if Map.has_key?(map, target) or not Map.has_key?(map, source),
      do: map,
      else: Map.put(map, target, map[source])
  end

  defp owner_mode?(state),
    do: get_in(state.config, ["policy", "owner_mode"]) == true

  defp proposal?(state),
    do: get_in(state.config, ["policy", "proposal"]) == true

  defp upstream_error(result, state) do
    raw =
      result["error"] ||
        get_in(result, ["_meta", "error"]) ||
        get_in(result, ["_meta", "antigravity", "error"]) ||
        state.upstream_error

    case raw do
      msg when is_binary(msg) and msg != "" -> msg
      %{"message" => msg} when is_binary(msg) and msg != "" -> msg
      _ -> nil
    end
  end

  defp add_usage(left, %{"inputTokens" => _, "outputTokens" => _} = right) when is_map(left) do
    Enum.reduce_while(
      ~w(inputTokens outputTokens thoughtTokens cachedReadTokens cachedWriteTokens totalTokens),
      %{},
      fn key, counts ->
        a = Map.get(left, key, 0)
        b = Map.get(right, key, 0)

        if is_integer(a) and a >= 0 and is_integer(b) and b >= 0,
          do: {:cont, Map.put(counts, key, a + b)},
          else: {:halt, %{"inputTokens" => nil, "outputTokens" => nil}}
      end
    )
  end

  defp add_usage(_, _), do: %{"inputTokens" => nil, "outputTokens" => nil}

  # A turn has every native tool but the ones that wait on a person in
  # Antigravity's own app: its questions and task-mode hand-offs, which no one
  # answers mid-turn. Clay's ask_user tool asks the person instead.
  defp person_tools, do: ~w(ask_question ask_permission notify_user task_boundary)

  # The small model reads only its prompt.
  defp disabled_tools do
    ~w(run_workflow read_file read_text_file view_file view_file_outline view_code_item
       list_dir find_by_name grep_search search_in_file write_to_file write_file edit_file
       replace_file_content multi_replace_file_content run_command run_shell_command
       command_status send_command_input browser_subagent search_web read_url_content
       generate_image task_boundary notify_user codebase_search manage_task schedule list_permissions
       ask_permission invoke_subagent define_subagent send_message manage_subagents ask_question)
  end

  defp configure(state, sid, options) do
    mode_option = Enum.find(options, &(&1["category"] == "mode" or &1["id"] == "mode"))

    desired_mode =
      if state.config["operation"] == "turn" and owner_mode?(state) and not proposal?(state) and
           mode_offered?(mode_option, "accept-edits"),
         do: "accept-edits",
         else: "default"

    {_, state} =
      case mode_option do
        %{"id" => id} ->
          request(state, "session/set_config_option", %{
            sessionId: sid,
            configId: id,
            value: desired_mode
          })

        _ ->
          request(state, "session/set_mode", %{sessionId: sid, modeId: desired_mode})
      end

    {state, _options} =
      Enum.reduce(
        [{"model", state.config["model"]}, {"thought_level", state.config["effort"]}],
        {state, options},
        fn
          {_category, nil}, acc ->
            acc

          {category, value}, {acc, current_options} ->
            option =
              Enum.find(current_options, fn o ->
                o["id"] == category or o["category"] == category
              end)

            unless is_map(option),
              do:
                error(
                  "Antigravity did not offer the requested #{category}. Refresh models in /settings/antigravity."
                )

            {result, acc} =
              request(acc, "session/set_config_option", %{
                sessionId: sid,
                configId: option["id"],
                value: value
              })

            updated = result["configOptions"] || current_options
            emit(%{type: "clay.config", configOptions: updated})
            {acc, updated}
        end
      )

    state
  end

  defp configure_grok(state, sid, options) do
    {state, _options} =
      Enum.reduce(
        [{"model", state.config["model"]}, {"reasoning_effort", state.config["effort"]}],
        {state, options},
        fn
          {_category, nil}, acc ->
            acc

          {category, value}, {acc, current_options} ->
            option =
              Enum.find(current_options, fn o ->
                o["id"] == category or o["category"] == category
              end)

            cond do
              is_map(option) and option["currentValue"] == value ->
                {acc, current_options}

              is_map(option) ->
                {result, acc} =
                  request(acc, "session/set_config_option", %{
                    sessionId: sid,
                    configId: option["id"],
                    value: value
                  })

                updated = result["configOptions"] || current_options
                emit(%{type: "clay.config", configOptions: updated})
                {acc, updated}

              true ->
                case try_request(acc, "session/set_config_option", %{
                       sessionId: sid,
                       configId: category,
                       value: value
                     }) do
                  {:ok, result, acc} ->
                    updated = result["configOptions"] || current_options
                    emit(%{type: "clay.config", configOptions: updated})
                    {acc, updated}

                  {:error, acc} ->
                    {acc, current_options}
                end
            end
        end
      )

    state
  end

  defp mcp_servers(%{"mcp_url" => url}) when is_binary(url) do
    [
      %{
        type: "http",
        name: "clay",
        url: url,
        _meta: %{timeoutSeconds: 900},
        headers: [
          %{name: "Authorization", value: "Bearer " <> System.fetch_env!("CLAY_MCP_TOKEN")}
        ]
      }
    ]
  end

  defp mcp_servers(_), do: []

  defp prompt(config, prepend_system) do
    text =
      case {prepend_system, config["prompt"] || ""} do
        {sys, body} when is_binary(sys) and sys != "" -> sys <> "\n\n" <> body
        {_, body} -> body
      end

    label = provider_label(provider(config))

    [
      %{type: "text", text: text}
      | Enum.map(config["images"] || [], fn path ->
          bytes = File.read!(path)

          if byte_size(bytes) > 10 * 1024 * 1024,
            do: error("#{label} accepts images up to 10 MiB.")

          mime =
            case String.downcase(Path.extname(path)) do
              ".png" -> "image/png"
              ".webp" -> "image/webp"
              ".jpg" -> "image/jpeg"
              ".jpeg" -> "image/jpeg"
              _ -> error("#{label} needs a PNG, JPEG or WebP image.")
            end

          %{type: "image", data: Base.encode64(bytes), mimeType: mime}
        end)
    ]
  end

  defp request(state, method, params) do
    id = state.next
    send_frame(state, %{jsonrpc: "2.0", id: id, method: method, params: params})
    await(%{state | next: id + 1}, id, false)
  end

  defp try_request(state, method, params) do
    id = state.next
    send_frame(state, %{jsonrpc: "2.0", id: id, method: method, params: params})
    await(%{state | next: id + 1}, id, true)
  end

  defp await(state, id, soft_error?) do
    label = provider_label(state.provider)

    receive do
      {port, {:data, {:noeol, data}}} when port == state.port ->
        buffer = state.buffer <> data

        if byte_size(buffer) > @max_line,
          do: error("#{label} sent a protocol frame larger than 64 MiB.")

        await(%{state | buffer: buffer}, id, soft_error?)

      {port, {:data, {:eol, data}}} when port == state.port ->
        line = state.buffer <> data
        state = %{state | buffer: ""}

        case frame(line, state) do
          {:auth, state} ->
            await(state, id, soft_error?)

          {:ok, %{"jsonrpc" => "2.0", "id" => ^id, "result" => %{} = result}} ->
            if soft_error?, do: {:ok, result, state}, else: {result, state}

          {:ok, %{"jsonrpc" => "2.0", "id" => ^id, "error" => %{} = err}} ->
            cond do
              soft_error? ->
                {:error, state}

              err["code"] == -32000 ->
                auth_error(state.provider)

              true ->
                error("#{label}: " <> safe_error(err["message"], state.provider))
            end

          {:ok, %{"jsonrpc" => "2.0", "method" => method} = notification} ->
            await(handle(state, method, notification), id, soft_error?)

          _ ->
            error("#{label} sent a malformed or unexpected ACP frame.")
        end

      {port, {:exit_status, rc}} when port == state.port ->
        error(
          "#{label} stopped before the turn finished (exit #{rc})." <>
            provider_open_hint(state.provider)
        )

      :stop ->
        if is_binary(state.session_id) do
          send_frame(state, %{
            jsonrpc: "2.0",
            method: "session/cancel",
            params: %{sessionId: state.session_id}
          })
        end

        error("#{label} turn cancelled.")
    after
      100 -> await(read_stderr(state), id, soft_error?)
    end
  end

  defp frame(@auth_prefix <> url, %{provider: "antigravity"} = state),
    do: {:auth, auth_url(state, url)}

  defp frame(line, state) do
    case JSON.decode(line) do
      {:ok, %{} = frame} -> {:ok, frame}
      _ -> error("#{provider_label(state.provider)} sent malformed JSON on its ACP connection.")
    end
  end

  defp handle(state, "session/update", %{"params" => %{"update" => update}} = frame)
       when is_map(update) do
    unless valid_update?(update),
      do: error("#{provider_label(state.provider)} sent a malformed session update.")

    # Preserve the original wire line, including replay metadata, for fixture capture.
    if not state.replay, do: emit(frame)

    if state.replay do
      state
    else
      case update do
        %{
          "sessionUpdate" => "agent_message_chunk",
          "content" => %{"type" => "text", "text" => text}
        }
        when is_binary(text) ->
          %{state | text: state.text <> text}

        %{"sessionUpdate" => "agent_message"} ->
          %{state | text: "", finished: true}

        %{"sessionUpdate" => "tool_call"} ->
          %{flush_text(state) | finished: false}

        %{"sessionUpdate" => "error"} = err_update ->
          msg =
            err_update["message"] || err_update["error"] ||
              get_in(err_update, ["content", "text"])

          %{state | upstream_error: state.upstream_error || msg}

        %{"error" => err} when not is_nil(err) ->
          %{state | upstream_error: state.upstream_error || err}

        _ ->
          state
      end
    end
  end

  defp handle(state, "_x.ai/session/update", %{"params" => %{"update" => update}} = frame)
       when is_map(update) do
    if not state.replay, do: emit(frame)
    state
  end

  defp handle(state, method, %{"id" => id, "params" => params} = frame)
       when method in ["_x.ai/hooks/run", "x.ai/hooks/run"] do
    {decision, reason} =
      cond do
        params["toolInputTruncated"] == true ->
          {:deny, "Grok truncated the tool input, so Clay could not verify it."}

        true ->
          decide_grok_hook(state.config["policy"], params)
      end

    approved = decision == :allow

    result =
      if approved,
        do: %{"decision" => "allow"},
        else: %{"decision" => "deny", "reason" => reason}

    if not approved do
      emit(%{
        type: "clay.permission",
        request: frame,
        response: result,
        decision: "deny",
        tool: params["toolName"] || "a tool",
        reason: reason
      })
    end

    send_frame(state, %{jsonrpc: "2.0", id: id, result: result})
    %{state | denied: state.denied or not approved}
  end

  defp handle(state, "session/request_permission", %{"id" => id, "params" => params} = frame) do
    call = params["toolCall"] || %{}

    question? =
      is_binary(call["toolCallId"]) and String.starts_with?(call["toolCallId"], "interaction_")

    {decision, reason} =
      cond do
        question? ->
          {:deny, "Clay asks questions with its ask_user tool."}

        owner_mode?(state) and not proposal?(state) and state.config["operation"] == "turn" ->
          {:allow, "Allowed in owner mode."}

        true ->
          decide(state.config["policy"], call)
      end

    approved = decision == :allow

    option =
      if approved do
        Enum.find(params["options"] || [], &(&1["kind"] == "allow_once")) ||
          Enum.find(params["options"] || [], &(&1["kind"] == "allow_always"))
      else
        Enum.find(params["options"] || [], &(&1["kind"] == "reject_once"))
      end

    outcome =
      if not is_nil(option) and not question?,
        do: %{outcome: "selected", optionId: option["optionId"]},
        else: %{outcome: "cancelled"}

    result = %{
      outcome: outcome,
      _meta: %{clay: %{reason: reason}}
    }

    emit(%{
      type: "clay.permission",
      request: frame,
      response: result,
      decision: if(question?, do: "question", else: to_string(decision)),
      tool: tool_label(call),
      reason: reason
    })

    send_frame(state, %{jsonrpc: "2.0", id: id, result: result})
    %{state | denied: state.denied or not approved}
  end

  defp handle(state, method, %{"id" => id})
       when method in ["elicitation/create", "session/elicitation/create"] do
    send_frame(state, %{jsonrpc: "2.0", id: id, result: %{action: "cancel"}})
    state
  end

  defp handle(state, _method, %{"id" => id}) do
    send_frame(state, %{
      jsonrpc: "2.0",
      id: id,
      error: %{
        code: -32601,
        message: "Clay does not support this client method. Use Clay's MCP tools."
      }
    })

    state
  end

  defp handle(state, _method, _frame), do: state

  defp valid_update?(%{"sessionUpdate" => kind} = update) when is_binary(kind) do
    cond do
      kind in ["agent_message_chunk", "agent_thought_chunk", "user_message_chunk"] ->
        case update["content"] do
          %{"type" => "text", "text" => text} -> is_binary(text)
          %{"type" => type} -> is_binary(type)
          _ -> false
        end

      kind in ["tool_call", "tool_call_update"] ->
        is_binary(update["toolCallId"]) and
          (is_nil(update["content"]) or is_list(update["content"]))

      kind in ["agent_message", "agent_thought"] ->
        is_list(update["content"])

      true ->
        true
    end
  end

  defp valid_update?(_), do: false

  # The rule itself is Clay.Agent.Policy, on this script's code path, so
  # Antigravity, Grok and Claude follow the same draft rule.
  defp decide(%{"cwd" => cwd} = policy, call) when is_binary(cwd),
    do:
      Clay.Agent.Policy.decide(
        Clay.Agent.Policy.from_json(policy),
        Clay.Agent.Policy.from_acp(call)
      )

  defp decide(_, _),
    do: {:deny, "Clay has no project policy for this turn, so it refused the operation."}

  defp decide_grok_hook(%{"cwd" => cwd} = policy, params) when is_binary(cwd),
    do:
      Clay.Agent.Policy.decide(
        Clay.Agent.Policy.from_json(policy),
        Clay.Agent.Policy.from_grok_hook(params)
      )

  defp decide_grok_hook(_, _),
    do: {:deny, "Clay has no project policy for this turn, so it refused the operation."}

  defp tool_label(call) do
    meta = if is_map(call["_meta"]), do: call["_meta"], else: %{}
    xai = if is_map(meta["x.ai/tool"]), do: meta["x.ai/tool"], else: %{}
    label = xai["name"] || call["title"] || call["kind"]
    if is_binary(label), do: String.slice(label, 0, 120), else: "a tool"
  end

  defp read_stderr(state) do
    label = provider_label(state.provider)

    file =
      case File.open(state.stderr, [:read, :binary]) do
        {:ok, file} ->
          file

        {:error, :enoent} ->
          if state.provider == "antigravity" do
            error(
              "Antigravity was signed out in Settings. Open /settings/antigravity to reconnect."
            )
          else
            error("#{label} runtime output closed unexpectedly.")
          end

        {:error, _} ->
          error(
            "#{label} could not read its runtime output." <> provider_open_hint(state.provider)
          )
      end

    {:ok, _} = :file.position(file, state.stderr_offset)

    data =
      case IO.binread(file, 32_768) do
        bytes when is_binary(bytes) -> bytes
        _ -> ""
      end

    File.close(file)
    lines = String.split(state.stderr_pending <> data, "\n")
    {pending, complete} = List.pop_at(lines, -1)

    state = %{
      state
      | stderr_offset: state.stderr_offset + byte_size(data),
        stderr_pending: String.slice(pending || "", -32_768, 32_768)
    }

    if state.provider == "antigravity" do
      Enum.reduce(complete, state, fn line, acc ->
        case line do
          @auth_prefix <> url -> auth_url(acc, url)
          _ -> acc
        end
      end)
    else
      state
    end
  end

  defp auth_url(state, url) do
    uri = URI.parse(String.trim(url))

    if state.config["operation"] != "authenticate",
      do: auth_error("antigravity")

    unless uri.scheme == "https" and uri.host == "accounts.google.com" and is_nil(uri.userinfo) and
             byte_size(url) <= 16_384,
           do: error("Antigravity returned an invalid Google sign-in link.")

    if state.auth_url != url, do: emit(%{type: "clay.auth_url", url: String.trim(url)})
    %{state | auth_url: url}
  end

  defp flush_text(%{text: ""} = state), do: state

  defp flush_text(state) do
    emit(%{type: "clay.message", text: state.text})
    %{state | text: ""}
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp stop_child(nil), do: :ok

  defp stop_child(pid) do
    # Native harnesses can outlive their ACP parent. Stop descendants before the parent.
    {output, _} = System.cmd("/bin/ps", ["-axo", "pid=,ppid="], stderr_to_stdout: true)

    pairs =
      output
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case String.split(line) do
          [child, parent] -> [{String.to_integer(child), String.to_integer(parent)}]
          _ -> []
        end
      end)

    kill_tree(pid, pairs)
  end

  defp kill_tree(pid, pairs) do
    for {child, parent} <- pairs, parent == pid, do: kill_tree(child, pairs)
    System.cmd("/bin/kill", ["-TERM", to_string(pid)], stderr_to_stdout: true)
  end

  defp mode_offered?(%{"options" => options}, value) when is_list(options),
    do: Enum.any?(options, &(&1["value"] == value))

  defp mode_offered?(_, _), do: false

  # Surface real ACP error messages while redacting API keys, tokens and email addresses.
  defp safe_error(message, "grok") when is_binary(message) do
    cond do
      message =~
          ~r/session not found|unknown session|failed to read session|session .* does not exist/i ->
        "Session not found. Start a new conversation."

      message =~ ~r/authentication|unauthenticated|sign.in|not logged|login expired/i ->
        auth_error("grok")

      true ->
        redact_secrets(message, "The Grok ACP request failed.")
    end
  end

  defp safe_error(message, _antigravity) when is_binary(message) do
    cond do
      message =~
          ~r/session not found|unknown session|failed to read session|session .* does not exist/i ->
        "Session not found. Start a new conversation."

      message =~ ~r/authentication|unauthenticated|sign.in|not logged/i ->
        auth_error("antigravity")

      message =~ ~r/SUBSCRIPTION_REQUIRED|subscription required/i ->
        "Google requires an eligible Antigravity plan for this account. Open /settings/antigravity."

      true ->
        redact_secrets(message, "The ACP request failed. Open /settings/antigravity.")
    end
  end

  defp safe_error(_, "grok"), do: "The Grok ACP request failed."
  defp safe_error(_, _), do: "The ACP request failed. Open /settings/antigravity."

  defp redact_secrets(message, fallback) do
    message =
      Enum.reduce(~w(GEMINI_API_KEY XAI_API_KEY), message, fn var, acc ->
        case System.get_env(var) do
          key when is_binary(key) and byte_size(key) >= 4 ->
            String.replace(acc, key, "[redacted]")

          _ ->
            acc
        end
      end)

    message
    |> String.replace(~r/Bearer\s+\S+/i, "Bearer [redacted]")
    |> String.replace(
      ~r/\b(?:AIza[0-9A-Za-z_-]{10,}|ya29\.[0-9A-Za-z._-]+|sk-[0-9A-Za-z_-]{10,}|xai-[0-9A-Za-z_-]{10,})\b/,
      "[redacted]"
    )
    |> String.replace(
      ~r/\b(api[_-]?key|token|secret|password)(\s*[:=]\s*)\S+/i,
      "\\1\\2[redacted]"
    )
    |> String.replace(~r/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/, "[redacted]")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 500)
    |> case do
      "" -> fallback
      cleaned -> cleaned
    end
  end

  defp send_frame(state, frame), do: Port.command(state.port, [JSON.encode!(frame), "\n"])
  defp emit(frame), do: IO.puts(JSON.encode!(frame))
  defp error(message), do: throw({:acp_error, message})

  defp auth_error("grok") do
    Process.put(:auth_required, true)
    error("Grok needs sign-in. Run grok login in a terminal.")
  end

  defp auth_error(_) do
    Process.put(:auth_required, true)
    error("Antigravity needs sign-in. Open /settings/antigravity.")
  end

  defp fail(message) do
    emit(%{
      type: "clay.done",
      error: message,
      usage: Process.get(:prompt_usage),
      authRequired: Process.get(:auth_required, false)
    })

    System.halt(1)
  end
end

ClayACPTurn.main()
