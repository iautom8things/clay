defmodule Clay.Agent.Backend do
  @moduledoc """
  A headless coding agent CLI that Clay drives one turn at a time.

  `command/4` builds the process to spawn. When the turn can't start, as in
  Clay Local without a ChatGPT sign-in that can pay for it, it returns
  `{:error, exception}`, whose message is for the user. `decode/1` turns one
  JSON line of its output into actions for `Clay.Agent`, and the optional
  `decode_text/1` does the same for a line that isn't JSON, such as stderr:

    * `{:session, id}`         – remember for the next turn
    * `{:delta, text}`         – streaming text
    * `{:text, text}`          – a finished assistant message
    * `{:tool, name, summary}` – a tool call, for the activity feed
    * `{:tool_open, id}`       – a tool call started running
    * `{:tool_closed, id}`     – its result came back
    * `{:file_call, id, path}` – a Claude file tool's call and the path it writes
    * `{:tool_ok, id}`         – the call's result came back without an error
    * `{:denied, tool, reason}` – Clay's draft rule refused a call (`Clay.Agent.Policy`)
    * `{:permission, request}` – Claude's SDK turn asks whether a call may run (`Clay.Agent.Claude.permission/2`)
    * `{:settings, reply}`     – the settings Claude's SDK turn loaded (`Clay.Agent.Claude.settings_check/2`)
    * `{:background, count}`   – background tasks the CLI waits on after its reply
    * `{:consumed, uuids}`     – the mid-turn messages a Claude SDK turn took (`Clay.Agent.Claude.steer/3`)
    * `{:call, name, input}`   – a tool call's whole input, for the narrator
    * `{:result, text}`        – a tool result's text, for the narrator
    * `{:phase, :waiting}`     – a request went to the model
    * `{:thinking, tokens}`    – the model is thinking (Claude counts its tokens)
    * `{:thought, text}`       – a summary of the model's reasoning (Codex)
    * `{:writing, name}`       – a tool call's input started streaming
    * `{:input, json}`         – the next piece of that input
    * `{:retry, %{attempt, max}}` – the model API failed and the CLI tries again
    * `{:usage, scope, counts}` – message snapshot or terminal turn totals
    * `{:runtime, info}`       – what the CLI reports about itself: any of
      `model` (the one that runs), `models` (all it billed), `payer` and
      `capabilities` (`Clay.Agent.Usage.put_runtime/2`)
    * `{:plan, plan}`          – a plan window (`Clay.Agent.Usage.put_plan/2`)
    * `{:fail, message}`       – stop the turn now and say why
    * `{:done, nil | error}`   – end of turn
    * `:replied`               – the model ended its reply (Claude's `end_turn`)
    * `:plan_refused`          – the model API refused the turn's ChatGPT plan token

  The actions from `{:call, …}` to `{:retry, …}` only feed the
  turn's live status (`Clay.Agent.Activity`) and the narrator
  (`Clay.Agent.Narrator`). `ask/4` builds a one-shot call of a small model
  (`Clay.Agent.SmallModel`), for the narrator and the namer; `answer/1`
  reads its reply from that call's output.
  """

  alias Clay.Project

  @type action ::
          {:session, String.t()}
          | {:delta, String.t()}
          | {:text, String.t()}
          | {:tool, String.t(), String.t()}
          | {:tool_open, String.t()}
          | {:tool_closed, String.t()}
          | {:tool_failed, String.t()}
          | {:file_call, String.t(), String.t()}
          | {:permission, map()}
          | {:settings, map()}
          | {:background, non_neg_integer()}
          | {:consumed, [String.t()]}
          | {:tool_ok, String.t()}
          | {:denied, String.t(), String.t()}
          | {:call, String.t(), map()}
          | {:result, String.t()}
          | {:phase, :waiting}
          | {:thinking, non_neg_integer() | nil}
          | {:thought, String.t()}
          | {:writing, String.t()}
          | {:input, String.t()}
          | {:retry, map()}
          | {:usage, Clay.Agent.Usage.scope(), Clay.Agent.Usage.counts() | nil}
          | {:runtime, map()}
          | {:plan, Clay.Agent.Usage.plan()}
          | {:fail, String.t()}
          | {:done, nil | String.t()}
          | :replied
          | :plan_refused

  @type command ::
          {exe :: String.t(), args :: [String.t()], env :: [{String.t(), String.t() | false}]}

  @callback command(
              Project.t(),
              prompt :: String.t(),
              session :: String.t() | nil,
              images :: [Path.t()]
            ) :: {:ok, command()} | {:error, Exception.t()}

  @callback decode(map()) :: [action()]

  @doc "Actions for an output line that isn't JSON."
  @callback decode_text(String.t()) :: [action()]

  @optional_callbacks decode_text: 1

  @doc "A one-shot question to a small model (`Clay.Agent.SmallModel`): its command."
  @callback ask(
              Project.t(),
              prompt :: String.t(),
              system :: String.t(),
              model :: String.t()
            ) ::
              {:ok, command()} | {:error, Exception.t()}

  @doc "The small model's answer in the output of `c:ask/4`'s command, or nil."
  @callback answer(output :: String.t()) :: String.t() | nil

  def for("antigravity"), do: Clay.Agent.Antigravity
  def for("grok"), do: Clay.Agent.Grok
  def for("codex"), do: Clay.Agent.Codex
  def for(_), do: Clay.Agent.Claude

  @doc "The agents this deployment offers; the first is the default. Clay Local offers only Codex."
  def names do
    names =
      Application.get_env(:clay, :agent_backends, ["claude", "codex"])
      |> Enum.reject(&(&1 in ["antigravity", "grok"]))

    names = if names == [], do: ["codex"], else: names
    names = if Clay.Agent.Antigravity.Setup.ready?(), do: names ++ ["antigravity"], else: names
    if Clay.Agent.Grok.available?(), do: names ++ ["grok"], else: names
  end

  @doc """
  The default agent. `offered`, `configured?/2` and `normalize/2` take
  `names/0` read once by a caller that asks about many projects, since
  `names/0` reads Antigravity's saved setup.
  """
  def default(offered \\ nil), do: hd(offered || names())

  @doc "`name` when this deployment offers it, otherwise the default."
  def normalize(name, offered \\ nil),
    do: if(configured?(name, offered), do: name, else: default(offered))

  def configured?(name, offered \\ nil)
  def configured?("antigravity", _offered), do: Clay.Agent.Antigravity.Setup.available?()
  def configured?("grok", offered), do: Clay.Agent.Grok.available?() or "grok" in (offered || [])
  def configured?(name, offered), do: name in (offered || names())

  @doc """
  Clay's MCP endpoint for the project's agent: the hosted worker's loopback
  (`Clay.MCP.Loopback`) when it runs, else control's `/mcp` route.
  """
  def mcp_url(%Project{} = project) do
    port =
      if Clay.Hosted.role() == :worker do
        Clay.MCP.Loopback.port() ||
          endpoint_port(Application.get_env(:clay, ClayWeb.Endpoint, [])[:http])
      else
        endpoint_port(ClayWeb.Endpoint.config(:http))
      end

    "http://127.0.0.1:#{port}/mcp/#{Project.key(project)}"
  end

  defp endpoint_port(http), do: (http || [])[:port] || 4747

  def find(name, fallback), do: System.find_executable(name) || Path.expand(fallback)

  @doc "The agent's shell PATH; prepends Clay's OpenSCAD stub only outside unsandboxed Mac owner mode."
  def shell_path do
    path = System.get_env("PATH", "")

    if Clay.Hosted.mac?(),
      do: path,
      else: Enum.join([Application.app_dir(:clay, "priv/agent/bin"), path], ":")
  end

  @doc "Why a turn stopped when Clay's MCP server didn't start for it."
  def tools_missing,
    do: "Clay's tools didn't load, so Clay stopped the turn. Send your message again to retry."

  @doc "Actions for a line of a turn's output, JSON or not."
  def decode_line(backend, line) do
    case Jason.decode(line) do
      {:ok, event} when is_map(event) ->
        backend.decode(event)

      _ ->
        if Code.ensure_loaded?(backend) and function_exported?(backend, :decode_text, 1),
          do: backend.decode_text(line),
          else: []
    end
  end

  @doc "Whether a turn's error says the CLI no longer has the saved session it was asked to resume."
  def stale_session?(error),
    do:
      error =~
        ~r/no conversation found|session not found|no rollout found|unknown session|session .* does not exist|failed to read session/i

  @doc """
  A few words on what a call to one of Clay's MCP tools is about, for the
  activity feed: the object, what a volume does to which part ("carve
  stand"), where it's pinned, the view. `input` is the call's arguments, a
  map or a JSON string.
  """
  def tool_summary(input) when is_binary(input) do
    case Jason.decode(input) do
      {:ok, %{} = map} -> tool_summary(map)
      _ -> ""
    end
  end

  def tool_summary(%{} = input) do
    destination = scalar(input["to"])
    anchor = scalar(input["anchor"])
    index = scalar(input["n"])

    [
      input["id"] || input["object"],
      volume_token(input),
      is_binary(input["template"]) && "from #{input["template"]}",
      is_binary(input["photo"]) && Path.basename(input["photo"]),
      is_list(input["picks"]) && labels(input["picks"], ", "),
      destination && "→ #{destination}#{if anchor, do: "@#{anchor}"}",
      input["preset"],
      is_map(input["values"]) &&
        Enum.map_join(input["values"], ", ", fn {k, v} -> "#{k} = #{inspect(v)}" end),
      is_list(input["objects"]) && labels(input["objects"], " ↔ "),
      is_list(input["views"]) && labels(input["views"], ", "),
      is_number(input["azimuth"]) &&
        "az #{input["azimuth"]}, el #{scalar(input["elevation"]) || 30}",
      is_map(input["section"]) && "section #{scalar(input["section"]["axis"]) || "z"}",
      is_number(input["t"]) && input["t"] != 0 && "t = #{input["t"]}",
      index && "##{index}",
      is_binary(input["question"]) && String.slice(input["question"], 0, 80),
      is_list(input["options"]) && is_nil(input["question"]) &&
        labels(input["options"], " / ")
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join(" · ")
  end

  def tool_summary(_), do: ""

  # "carve stand": what a volume does and to which part, for the turn's phrase.
  defp volume_token(%{"volume" => "{" <> _ = json} = input) do
    case Jason.decode(json) do
      {:ok, %{} = volume} -> volume_token(%{input | "volume" => volume})
      _ -> nil
    end
  end

  defp volume_token(%{"volume" => %{"kind" => kind}, "parent" => parent})
       when is_binary(kind) and is_binary(parent),
       do: "#{kind} #{parent}"

  defp volume_token(_input), do: nil

  # A pick or an option: its name or label, else its id.
  defp label(%{} = item), do: Enum.find_value(~w(name label id), &scalar(item[&1]))
  defp label(item), do: scalar(item)

  defp labels(items, separator) do
    items
    |> Enum.map(&label/1)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(separator)
  end

  defp scalar(value) when is_binary(value), do: value
  defp scalar(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp scalar(_), do: nil
end
