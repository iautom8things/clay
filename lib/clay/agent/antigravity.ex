defmodule Clay.Agent.Antigravity do
  @moduledoc "Google's official ACP agent, adapted to Clay's one-turn CLI contract."
  @behaviour Clay.Agent.Backend
  alias Clay.Agent.{Backend, Policy, Prompt, Usage}
  alias Clay.Agent.Antigravity.Setup

  def models, do: Setup.models()

  @impl Backend
  def command(project, prompt, session, images) do
    turn_command(project, prompt, session, images, Setup.method(), Setup.runtime())
  end

  def eval_command(project, prompt, session, images) do
    # Settings may change after admission. This turn must keep using the API key.
    with :ok <- Clay.Eval.backend_allowed("antigravity"),
         {:ok, {_exe, _args, env} = command} <-
           turn_command(project, prompt, session, images, "gemini-api-key", "registry") do
      key = Map.new(env)["GEMINI_API_KEY"]

      if is_binary(key) and key != "" do
        {:ok, command}
      else
        {:error,
         RuntimeError.exception(
           "Antigravity batch eval requires a Gemini API key. Set up the separate API-key profile again."
         )}
      end
    else
      {:error, message} when is_binary(message) -> {:error, RuntimeError.exception(message)}
      error -> error
    end
  end

  defp turn_command(project, prompt, session, images, method, runtime) do
    with :ok <- ready() do
      policy_dir = Path.join(Setup.root(), "policies")
      File.mkdir_p!(policy_dir)
      File.chmod!(policy_dir, 0o700)

      policy =
        Path.join(
          policy_dir,
          Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false) <> ".json"
        )

      File.write!(
        policy,
        Jason.encode!(%{
          cwd: project.dir,
          mcp_tools: Enum.map(Clay.MCP.Tools.definitions(), & &1.name),
          main_files: Clay.Workpad.Drafts.main_files(project),
          owner_mode: Clay.Hosted.owner_mode?(),
          proposal: not is_nil(project.parent_id),
          write_roots:
            Enum.uniq(
              Policy.write_roots(project) ++
                [System.tmp_dir!(), Path.join(Setup.profile(), "tmp"), "/tmp", "/private/tmp"]
            )
        })
      )

      File.chmod!(policy, 0o600)
      choice = choice(project)

      params = %{
        "cwd" => project.dir,
        "prompt" => prompt <> "\n\n" <> Prompt.reminder(project),
        "system" =>
          Prompt.system(project) <>
            "\nUse Clay's ask_user tool for questions. A timed-out Clay tool may still be running. Never retry it automatically.",
        "session" => session,
        "images" => images,
        "policy" => policy,
        "mcp_url" => Backend.mcp_url(project),
        "auth_method" => method,
        "model" => choice[:model],
        "effort" => choice[:effort]
      }

      {exe, args, env} = Setup.command("turn", params, runtime)

      {:ok,
       {exe, args,
        env ++ [{"CLAY_MCP_TOKEN", Clay.MCP.Auth.token!(project)}, {"PATH", Backend.shell_path()}]}}
    end
  rescue
    _ ->
      {:error,
       RuntimeError.exception(
         "Antigravity could not prepare this turn. Open /settings/antigravity."
       )}
  end

  defp choice(project) do
    catalog = Clay.Agent.Catalog

    if Code.ensure_loaded?(catalog) and function_exported?(catalog, :choice, 2) do
      apply(catalog, :choice, [project, "antigravity"])
    else
      values = Map.get(project, :agent_settings, %{}) |> Map.get("antigravity", %{})
      %{model: values["model"], effort: values["effort"]}
    end
  end

  @impl Backend
  def ask(_project, prompt, system, model) do
    with :ok <- ready() do
      helper_dir = Path.join(Setup.profile(), "helpers")
      File.mkdir_p!(helper_dir)

      {model, effort} =
        if String.ends_with?(model, "-low"),
          do: {String.trim_trailing(model, "-low"), "low"},
          else: {model, nil}

      {:ok,
       Setup.command("ask", %{
         "cwd" => helper_dir,
         "effort" => effort,
         "prompt" => prompt,
         "system" => system,
         "model" => model,
         "auth_method" => Setup.method()
       })}
    end
  end

  @impl Backend
  def answer(output) do
    frames =
      output
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case Jason.decode(line) do
          {:ok, %{} = frame} -> [frame]
          _ -> []
        end
      end)

    if Enum.any?(
         frames,
         &(&1["type"] == "clay.done" and &1["stopReason"] == "end_turn" and is_nil(&1["error"]))
       ) do
      frames |> Enum.filter(&(&1["type"] == "clay.message")) |> Enum.map_join("\n", & &1["text"])
    end
  end

  defp ready do
    if Setup.ready?(),
      do: :ok,
      else:
        {:error,
         RuntimeError.exception("Antigravity needs setup or sign-in. Open /settings/antigravity.")}
  end

  @impl Backend
  def decode(%{"type" => "clay.session", "sessionId" => id}) when is_binary(id),
    do: [{:session, id}]

  def decode(%{"type" => "clay.message", "text" => text}) when is_binary(text),
    do: [{:text, text}]

  def decode(%{"type" => "clay.done", "error" => error, "authRequired" => true} = frame)
      when is_binary(error) do
    Setup.mark_signed_out()
    terminal_usage(frame) ++ [{:done, error}]
  end

  def decode(%{"type" => "clay.done", "error" => error} = frame) when is_binary(error),
    do: terminal_usage(frame) ++ [{:done, error}]

  def decode(%{"type" => "clay.done", "stopReason" => reason} = frame) when is_binary(reason) do
    error =
      case reason do
        "end_turn" -> nil
        "refusal" -> "You have reached your Antigravity quota for this period."
        _ -> "Antigravity stopped: #{reason}."
      end

    terminal_usage(frame) ++ [{:done, error}]
  end

  def decode(%{
        "type" => "clay.permission",
        "decision" => "deny",
        "tool" => tool,
        "reason" => reason
      })
      when is_binary(tool) and is_binary(reason),
      do: [{:denied, tool, reason}]

  def decode(%{"method" => "session/update", "params" => %{"_meta" => %{"isReplay" => true}}}),
    do: []

  def decode(%{"method" => "session/update", "params" => %{"update" => %{} = update}}),
    do: update(update)

  def decode(_), do: []

  defp terminal_usage(%{"usage" => %{} = usage}), do: [{:usage, :turn, Usage.antigravity(usage)}]
  defp terminal_usage(_), do: []

  defp update(%{
         "sessionUpdate" => "agent_message_chunk",
         "content" => %{"type" => "text", "text" => text}
       })
       when is_binary(text), do: [{:delta, text}]

  defp update(%{
         "sessionUpdate" => "agent_thought_chunk",
         "content" => %{"type" => "text", "text" => text}
       })
       when is_binary(text), do: [{:thought, text}]

  defp update(%{"sessionUpdate" => "agent_message", "content" => content}) when is_list(content),
    do: [{:text, content_text(content)}]

  # usage_update measures context fill. Only the prompt result reports turn tokens.
  defp update(%{"sessionUpdate" => "usage_update"}), do: []

  defp update(%{"sessionUpdate" => type, "toolCallId" => id} = tool)
       when type in ["tool_call", "tool_call_update"] and is_binary(id) do
    raw_input =
      cond do
        is_map(tool["rawInput"]) and map_size(tool["rawInput"]) > 0 -> tool["rawInput"]
        is_map(tool["args"]) and map_size(tool["args"]) > 0 -> tool["args"]
        is_map(tool["rawInput"]) -> tool["rawInput"]
        true -> %{}
      end

    {name, input} = unwrap_tool(tool_name(tool), raw_input)

    if mcp_schema_read?(name, input, tool) do
      []
    else
      opened =
        if type == "tool_call",
          do: [{:tool, name, summary(input)}, {:tool_open, id}],
          else: []

      call =
        if type == "tool_call" and is_map(tool["rawInput"]), do: [{:call, name, input}], else: []

      closed =
        if tool["status"] in ["completed", "failed"],
          do:
            [{:tool_closed, id}, {:result, result(tool)}] ++
              if(tool["status"] == "failed", do: [{:tool_failed, id}], else: []),
          else: []

      opened ++ call ++ closed
    end
  end

  defp update(_), do: []

  defp tool_name(tool) do
    meta = if is_map(tool["_meta"]), do: tool["_meta"], else: %{}
    name = tool["name"] || meta["toolName"] || tool["title"] || tool["kind"] || "tool"

    if is_binary(name), do: strip_mcp_prefix(name), else: "tool"
  end

  defp unwrap_tool("call_mcp_tool", %{"ToolName" => mcp_tool} = raw_input)
       when is_binary(mcp_tool) and mcp_tool != "" do
    args = if is_map(raw_input["Arguments"]), do: raw_input["Arguments"], else: %{}
    {strip_mcp_prefix(mcp_tool), args}
  end

  defp unwrap_tool(name, raw_input), do: {name, raw_input}

  defp strip_mcp_prefix(name) do
    name
    |> String.replace_prefix("mcp__clay__", "")
    |> String.replace_prefix("mcp_clay_", "")
  end

  @doc false
  def mcp_schema_path?(path) when is_binary(path) do
    normalized = String.replace(path, "\\", "/")

    Regex.match?(
      ~r/(?:^|\/)mcp\/.+\/(?:[^\/]+\.json|instructions\.md)$/i,
      normalized
    )
  end

  def mcp_schema_path?(_), do: false

  # Antigravity lazy-loads MCP tool schemas and instructions.md with read_file from
  # its app-data mcp/<server>/ directory (under cli-gemini, .gemini, .antigravity, etc.);
  # suppress those internal plumbing reads from Talk and stage captions while keeping
  # real project files like project.json or .clay/scene.json visible.
  defp mcp_schema_read?(name, input, tool) do
    read_tool? =
      name in ["read_file", "read_text_file", "view_file", "Read"] or
        tool["kind"] == "read"

    if read_tool? do
      paths = read_paths(input, tool)

      Enum.any?(paths, &mcp_schema_path?/1) or
        (paths == [] and is_binary(tool["title"]) and mcp_schema_title?(tool["title"]))
    else
      false
    end
  end

  defp read_paths(input, tool) do
    from_input =
      for key <- ~w(Path path file_path absolute_path TargetFile),
          value = input[key],
          is_binary(value),
          do: value

    from_locations =
      for %{"path" => value} <- List.wrap(tool["locations"]),
          is_binary(value),
          do: value

    from_input ++ from_locations
  end

  defp mcp_schema_title?(title) do
    normalized = String.replace(title, "\\", "/")

    Regex.match?(
      ~r/(?:^|[\s\/])mcp\/.+\/(?:[^\/\s]+\.json|instructions\.md)(?:\s|$)/i,
      normalized
    )
  end

  defp summary(input) do
    case input["Path"] || input["path"] || input["file_path"] || input["absolute_path"] do
      path when is_binary(path) -> Path.basename(path)
      _ -> Backend.tool_summary(input)
    end
  end

  defp result(%{"rawOutput" => text}) when is_binary(text), do: String.slice(text, 0, 2000)
  defp result(tool), do: content_text(tool["content"] || []) |> String.slice(0, 2000)

  defp content_text(blocks) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) ->
        text

      %{"type" => "content", "content" => %{"type" => "text", "text" => text}}
      when is_binary(text) ->
        text

      _ ->
        ""
    end)
  end

  defp content_text(_), do: ""
end
