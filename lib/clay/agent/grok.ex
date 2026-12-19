defmodule Clay.Agent.Grok do
  @moduledoc "Grok over ACP (`grok agent stdio`), sharing Clay's one-turn ACP transport."
  @behaviour Clay.Agent.Backend

  alias Clay.Agent.{Backend, Catalog, Policy, Prompt, Usage}
  alias Clay.Agent.Grok.Catalog, as: GrokCatalog

  @doc "The Grok CLI executable, or nil when disabled or missing."
  def executable do
    case Application.get_env(:clay, :grok, "grok") do
      value when value in [false, nil, ""] ->
        nil

      configured when is_binary(configured) ->
        if Path.type(configured) == :absolute,
          do: configured,
          else: Backend.find(configured, "~/.local/bin/grok")
    end
  end

  @doc "True when Grok ACP can run on this local host."
  def available? do
    not Clay.Hosted.enabled?() and not Clay.Local.enabled?() and
      is_binary(executable()) and File.regular?(executable())
  end

  def models, do: GrokCatalog.models()

  @impl Backend
  def command(project, prompt, session, images) do
    with {:ok, binary} <- ready() do
      policy_dir = Path.join(System.tmp_dir!(), "clay-grok-policies")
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
            Enum.uniq(Policy.write_roots(project) ++ [System.tmp_dir!(), "/tmp", "/private/tmp"])
        })
      )

      File.chmod!(policy, 0o600)
      choice = Catalog.command_choice(project, "grok")

      payload = %{
        "provider" => "grok",
        "operation" => "turn",
        "binary" => binary,
        "args" => ["agent", "stdio"],
        "cwd" => project.dir,
        "version" => to_string(Application.spec(:clay, :vsn) || "0.1.0"),
        "prompt" => prompt <> "\n\n" <> Prompt.reminder(project),
        "system" =>
          Prompt.system(project) <>
            "\nUse Clay's ask_user tool for questions.",
        "session" => session,
        "images" => images,
        "policy" => policy,
        "mcp_url" => Backend.mcp_url(project),
        "model" => choice[:model],
        "effort" => choice[:effort]
      }

      env =
        [
          {"CLAY_MCP_TOKEN", Clay.MCP.Auth.token!(project)},
          {"PATH", Backend.shell_path()}
        ] ++ proposal_temp(project)

      {:ok, {elixir_path(), acp_args(payload), env}}
    end
  rescue
    _ -> {:error, RuntimeError.exception("Grok could not prepare this turn.")}
  end

  @impl Backend
  def ask(_project, prompt, system, model) do
    with {:ok, binary} <- ready() do
      payload = %{
        "provider" => "grok",
        "operation" => "ask",
        "binary" => binary,
        "args" => ["agent", "stdio"],
        "cwd" => System.tmp_dir!(),
        "version" => to_string(Application.spec(:clay, :vsn) || "0.1.0"),
        "prompt" => prompt,
        "system" => system,
        "model" => model,
        "effort" => "low"
      }

      {:ok, {elixir_path(), acp_args(payload), []}}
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

  @impl Backend
  def decode(%{"type" => "clay.session", "sessionId" => id}) when is_binary(id),
    do: [{:session, id}]

  def decode(%{"type" => "clay.message", "text" => text}) when is_binary(text),
    do: [{:text, text}]

  def decode(%{"type" => "clay.config", "configOptions" => options}) when is_list(options) do
    model = config_current(options, "model")
    effort = config_current(options, "reasoning_effort")
    info = %{} |> maybe_put(:model, model) |> maybe_put(:effort, effort)
    if info == %{}, do: [], else: [{:runtime, info}]
  end

  def decode(%{"type" => "clay.done", "error" => error} = frame) when is_binary(error),
    do: terminal_usage(frame) ++ [{:done, error}]

  def decode(%{"type" => "clay.done", "stopReason" => reason} = frame) when is_binary(reason) do
    error =
      case reason do
        "end_turn" -> nil
        "refusal" -> "Grok refused or reached its usage limit for this turn."
        _ -> "Grok stopped: #{reason}."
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

  def decode(%{
        "method" => "_x.ai/session/update",
        "params" => %{"update" => %{"sessionUpdate" => "turn_completed"} = update}
      }) do
    usage =
      case update["usage"] do
        %{} = u ->
          case Usage.grok(u) do
            nil -> []
            counts -> [{:usage, :turn, counts}]
          end

        _ ->
          []
      end

    models =
      case get_in(update, ["usage", "modelUsage"]) do
        %{} = map -> map |> Map.keys() |> Enum.filter(&is_binary/1)
        _ -> nil
      end

    runtime =
      case models do
        [sole] -> [{:runtime, %{model: sole, models: models}}]
        [_ | _] -> [{:runtime, %{models: models}}]
        _ -> []
      end

    runtime ++ usage
  end

  def decode(_), do: []

  defp ready do
    cond do
      Clay.Hosted.enabled?() or Clay.Local.enabled?() ->
        {:error, RuntimeError.exception("Grok is available only on Clay Local on this Mac.")}

      not available?() ->
        {:error,
         RuntimeError.exception("Grok CLI was not found. Install grok and sign in first.")}

      true ->
        {:ok, executable()}
    end
  end

  defp elixir_path, do: System.find_executable("elixir") || "elixir"

  defp acp_args(payload) do
    [
      "-pa",
      Application.app_dir(:clay, "ebin"),
      Application.app_dir(:clay, "priv/agent/acp_turn.exs"),
      Jason.encode!(payload)
    ]
  end

  defp proposal_temp(%{parent_id: nil}), do: []

  defp proposal_temp(project) do
    tmp = Clay.Project.path(project, "tmp")
    File.mkdir_p!(tmp)
    [{"TMPDIR", tmp}]
  end

  defp terminal_usage(%{"usage" => %{} = usage}) do
    case Usage.grok(usage) do
      nil -> []
      counts -> [{:usage, :turn, counts}]
    end
  end

  defp terminal_usage(_), do: []

  defp config_current(options, id) do
    Enum.find_value(options, fn
      %{"id" => ^id, "currentValue" => val} when is_binary(val) and val != "" -> val
      %{"category" => ^id, "currentValue" => val} when is_binary(val) and val != "" -> val
      _ -> nil
    end)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp update(%{
         "sessionUpdate" => "agent_message_chunk",
         "content" => %{"type" => "text", "text" => text}
       })
       when is_binary(text),
       do: [{:delta, text}]

  defp update(%{
         "sessionUpdate" => "agent_thought_chunk",
         "content" => %{"type" => "text", "text" => text}
       })
       when is_binary(text),
       do: [{:thought, text}]

  defp update(%{"sessionUpdate" => "agent_message", "content" => content}) when is_list(content),
    do: [{:text, content_text(content)}]

  defp update(%{"sessionUpdate" => "usage_update"}), do: []

  defp update(%{"sessionUpdate" => type, "toolCallId" => id} = tool)
       when type in ["tool_call", "tool_call_update"] and is_binary(id) do
    {name, input} = tool_info(tool)

    opened =
      if type == "tool_call",
        do: [{:tool, name, summary(input)}, {:tool_open, id}],
        else: []

    call =
      if type == "tool_call" and map_size(input) > 0, do: [{:call, name, input}], else: []

    closed =
      if tool["status"] in ["completed", "failed"],
        do: [{:tool_closed, id}, {:result, result(tool)}],
        else: []

    opened ++ call ++ closed
  end

  defp update(_), do: []

  defp tool_info(tool) do
    meta = if is_map(tool["_meta"]), do: tool["_meta"], else: %{}
    xai = if is_map(meta["x.ai/tool"]), do: meta["x.ai/tool"], else: %{}
    raw = if is_map(tool["rawInput"]), do: Map.delete(tool["rawInput"], "variant"), else: %{}
    input = if raw == %{} and is_map(xai["input"]), do: xai["input"], else: raw
    raw_name = xai["name"] || tool["name"] || tool["title"] || tool["kind"] || "tool"

    case {raw_name, input} do
      {"use_tool", %{"tool_name" => "clay__" <> mcp_name} = map} ->
        {mcp_name, if(is_map(map["tool_input"]), do: map["tool_input"], else: %{})}

      {"use_tool", %{"tool_name" => other} = map} when is_binary(other) ->
        {other, if(is_map(map["tool_input"]), do: map["tool_input"], else: %{})}

      {name, _} when is_binary(name) ->
        cleaned =
          name
          |> String.replace_prefix("mcp__clay__", "")
          |> String.replace_prefix("mcp_clay_", "")
          |> String.replace_prefix("clay__", "")

        {cleaned, input}

      _ ->
        {"tool", input}
    end
  end

  defp summary(input) do
    case input["command"] || input["Path"] || input["file_path"] || input["path"] do
      text when is_binary(text) -> String.slice(text, 0, 120)
      _ -> Backend.tool_summary(input)
    end
  end

  defp result(%{"rawOutput" => text}) when is_binary(text), do: String.slice(text, 0, 2000)

  defp result(%{"rawOutput" => %{"output" => %{"OkayOutput" => text}}}) when is_binary(text),
    do: String.slice(text, 0, 2000)

  defp result(%{"rawOutput" => %{"output_for_prompt" => text}}) when is_binary(text),
    do: String.slice(text, 0, 2000)

  defp result(%{"rawOutput" => %{"content" => text}}) when is_binary(text),
    do: String.slice(text, 0, 2000)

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
