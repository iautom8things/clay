defmodule Clay.Agent.Codex do
  @moduledoc """
  Codex turns through app-server or `codex exec --json`, selected by
  `:codex_transport`. Hosted and packaged builds retain exec. The Clay prompt goes in as Codex's
  `developer_instructions`, which rank above the user's messages, as Claude's
  appended system prompt does. Codex keeps them in the session.
  """

  @behaviour Clay.Agent.Backend

  alias Clay.Agent.{Backend, Catalog, Prompt, Usage}
  alias Clay.Agent.Codex.{ChatGPTPlan, Turn}
  alias Clay.ChatGPT.PlanUnavailable

  @impl Clay.Agent.Backend
  def command(project, prompt, session, images) do
    with {:ok, opts} <- credentials(),
         :ok <- available(),
         do: {:ok, build(project, prompt, session, images, opts)}
  rescue
    # CODEX_HOME couldn't be made ready (Hosted.home!/1): the turn doesn't start.
    error in File.Error -> {:error, error}
  end

  @doc "The app-server input for a message the person sent while the turn runs (`Turn.steer/3`)."
  def steer_input(project, text, images) do
    [
      %{type: "text", text: text, text_elements: []}
      | Enum.map(images, &%{type: "localImage", path: Path.expand(&1, project.dir)})
    ]
  end

  def transport do
    if Clay.Hosted.owner_mode?(),
      do: Application.get_env(:clay, :codex_transport, :exec),
      else: :exec
  end

  defp executable do
    configured = Application.fetch_env!(:clay, :codex)

    if Path.type(configured) == :absolute,
      do: configured,
      else: Backend.find(configured, "/opt/homebrew/bin/codex")
  end

  defp available do
    if transport() == :app_server do
      binary = executable()

      if File.regular?(binary) do
        case Clay.Process.cmd(binary, ["--version"], timeout: 5_000, max_output: 4096) do
          {"codex-cli " <> version, 0} ->
            case Version.parse(String.trim(version)) do
              {:ok, version} ->
                if Version.compare(version, "0.166.0") != :lt, do: :ok, else: unavailable()

              _ ->
                unavailable()
            end

          _ ->
            unavailable()
        end
      else
        unavailable()
      end
    else
      :ok
    end
  end

  defp unavailable do
    {:error,
     RuntimeError.exception(
       "Codex app-server needs codex-cli 0.166.0 or later. Install or update Codex, or set config :clay, :codex_transport, :exec."
     )}
  end

  @doc """
  Builds a turn from explicit credentials: a hosted worker's gateway URL and
  in-memory capability from bootstrap, or Clay Local's ChatGPT access token.
  """
  def build(project, prompt, session, images, opts) do
    if transport() == :app_server,
      do: app_server(project, prompt, session, images),
      else: exec(project, prompt, session, images, opts)
  end

  defp app_server(project, prompt, session, images) do
    choice = Catalog.command_choice(project, "codex")

    config =
      Map.drop(Application.get_env(:clay, :codex_config, %{}), ["model", "model_reasoning_effort"])

    thread =
      %{
        cwd: project.dir,
        approvalPolicy: "never",
        # A legacy sandbox override clears the named permission profile in 0.166.0.
        # draft_permissions/1 keeps proposal forks isolated; ordinary owner projects run unrestricted.
        developerInstructions: instructions(project),
        config:
          Map.put(config, "mcp_servers", %{
            "clay" => %{
              enabled: true,
              url: Backend.mcp_url(project),
              bearer_token_env_var: "CLAY_MCP_TOKEN",
              default_tools_approval_mode: "approve",
              tool_timeout_sec: 900,
              required: true
            }
          })
      }
      |> then(fn map ->
        if Clay.Hosted.owner_mode?() and is_nil(project.parent_id),
          do: Map.put(map, :sandbox, "danger-full-access"),
          else: map
      end)

    thread = if choice.model, do: Map.put(thread, :model, choice.model), else: thread

    input = [
      %{
        type: "text",
        text: prompt <> "\n\n" <> Prompt.reminder(project, variant()),
        text_elements: []
      }
      | Enum.map(images, &%{type: "localImage", path: Path.expand(&1, project.dir)})
    ]

    baseline = Usage.new(project, session, choice).baseline
    protocol = Turn.new(thread, input, choice, session, baseline)

    env =
      proposal_temp(project, [
        {"PATH", Backend.shell_path()},
        {"CLAY_MCP_TOKEN", Clay.MCP.Auth.token!(project)}
      ])

    login_shell = if Clay.Hosted.mac?(), do: [], else: ["-c", "allow_login_shell=false"]
    args = ["app-server"] ++ login_shell ++ draft_permissions(project)

    {executable(), args, env, %{codex: protocol, passed: choice, stdin_eof: true}}
  end

  defp exec(project, prompt, session, images, opts) do
    {worker_args, worker_env} =
      cond do
        Clay.Hosted.enabled?() and Clay.Hosted.role() == :worker ->
          Clay.Agent.Codex.Hosted.prepare(project, opts)

        token = opts[:chatgpt_access_token] ->
          ChatGPTPlan.prepare(project, token)

        true ->
          {[], []}
      end

    sandbox_mode =
      if Clay.Hosted.owner_mode?() and is_nil(project.parent_id),
        do: "danger-full-access",
        else: "workspace-write"

    login_shell = if Clay.Hosted.mac?(), do: [], else: ["-c", "allow_login_shell=false"]

    # `exec resume` takes no -s and runs read-only, so the sandbox is set as
    # config: otherwise the agent can't edit a .scad file after its first turn.
    config =
      [
        "-c",
        ~s(sandbox_mode="#{sandbox_mode}")
      ] ++
        login_shell ++
        [
          "-c",
          ~s(mcp_servers.clay.url="#{Backend.mcp_url(project)}"),
          "-c",
          ~s(mcp_servers.clay.bearer_token_env_var="CLAY_MCP_TOKEN"),
          "-c",
          ~s(mcp_servers.clay.default_tools_approval_mode="approve"),
          "-c",
          "mcp_servers.clay.tool_timeout_sec=900",
          "-c",
          # A JSON string is a TOML basic string.
          "developer_instructions=" <> Jason.encode!(instructions(project))
        ]

    # `-i` takes several values, so a bare `-i photo` would swallow the prompt after it.
    image_args = Enum.map(images, &("--image=" <> Path.expand(&1, project.dir)))
    prompt = prompt <> "\n\n" <> Prompt.reminder(project, variant())

    args =
      case session do
        nil -> ["exec", "--json", "--skip-git-repo-check"]
        id -> ["exec", "resume", id, "--json", "--skip-git-repo-check"]
      end

    overrides =
      Application.get_env(:clay, :codex_config, %{})
      |> Enum.sort()
      |> Enum.flat_map(fn {key, value} -> ["-c", key <> "=" <> Jason.encode!(value)] end)

    choice = Catalog.effective_choice(project, "codex", session)
    selection = if choice.model, do: ["-m", choice.model], else: []

    selection =
      selection ++
        if(choice.effort,
          do: ["-c", "model_reasoning_effort=" <> Jason.encode!(choice.effort)],
          else: []
        )

    args =
      args ++
        selection ++
        overrides ++
        config ++
        hosted_config() ++
        required_tools() ++
        worker_args ++
        draft_permissions(project) ++ image_args ++ [prompt]

    auth_env =
      if List.keymember?(worker_env, "CLAY_MCP_TOKEN", 0),
        do: worker_env,
        else: [{"CLAY_MCP_TOKEN", Clay.MCP.Auth.token!(project)} | worker_env]

    env = [{"PATH", Backend.shell_path()}] ++ auth_env
    env = proposal_temp(project, env)

    {Backend.find(Application.fetch_env!(:clay, :codex), "/opt/homebrew/bin/codex"), args, env}
  end

  # With the server required, Codex 0.166.0 fails the run before its thread
  # starts when Clay's MCP server doesn't. Hosted and packaged
  # Clay run 0.160.0, where this is unchecked.
  defp required_tools do
    if Clay.Hosted.enabled?() or Clay.Local.enabled?(),
      do: [],
      else: ["-c", "mcp_servers.clay.required=true"]
  end

  # In owner mode Main files are writable; proposal forks keep workspace
  # isolation so contenders cannot overwrite each other or parent Main.
  defp draft_permissions(%{parent_id: nil}), do: []

  defp draft_permissions(_project) do
    if Clay.Hosted.enabled?() or Clay.Local.enabled?() do
      []
    else
      [
        "-c",
        ~s(default_permissions="clay"),
        "-c",
        ~s(permissions.clay.filesystem={":root"="read",":tmpdir"="write",":workspace_roots"={"."="write"}}),
        "-c",
        "permissions.clay.network={enabled=true}"
      ]
    end
  end

  defp proposal_temp(%{parent_id: nil}, env), do: env

  defp proposal_temp(project, env) do
    temp = Clay.Project.path(project, "tmp")
    File.mkdir_p!(temp)
    [{"TMPDIR", temp} | env]
  end

  # A hosted worker's bootstrap credentials, or the owner's ChatGPT plan in Clay Local.
  defp credentials do
    cond do
      Clay.Hosted.enabled?() and Clay.Hosted.role() == :worker ->
        {:ok, Clay.Runner.Worker.credentials!()}

      Clay.Local.enabled?() ->
        case Clay.ChatGPT.access_token() do
          {:ok, token} -> {:ok, [chatgpt_access_token: token]}
          {:error, reason} -> {:error, PlanUnavailable.exception(reason)}
        end

      true ->
        {:ok, []}
    end
  end

  defp instructions(project) do
    case variant() do
      :worker ->
        Prompt.system(%{project | dir: "."}, :worker) <>
          hosted_instructions() <> code_mode_instructions()

      :local ->
        Prompt.system(project) <> hosted_instructions()
    end
  end

  # The hosted worker's Codex offers Clay's MCP tools only inside code mode's
  # `exec` (Clay.MCP.Loopback).
  defp code_mode_instructions,
    do:
      "\nClay's tools run inside `exec` as `await tools.mcp__clay__<name>({...})`; pass a picture to `image()` to see it."

  defp variant,
    do: if(Clay.Hosted.enabled?() and Clay.Hosted.role() == :worker, do: :worker, else: :local)

  defp hosted_config do
    if Clay.Hosted.enabled?() do
      [
        "-c",
        ~s(web_search="disabled"),
        "-c",
        "features.multi_agent=false",
        "-c",
        "features.multi_agent_v2=false",
        "-c",
        "agents.enabled=false"
      ]
    else
      []
    end
  end

  defp hosted_instructions do
    if Clay.Hosted.enabled?() do
      "\nWeb search and sub-agents are disabled. If requested, reply: " <> Clay.Hosted.message()
    else
      ""
    end
  end

  @doc """
  A one-shot question (`Clay.Agent.SmallModel`): an ephemeral read-only
  `codex exec` with the small model at low effort, signed in as the turn
  is, without Clay's tools.
  """
  @impl Clay.Agent.Backend
  def ask(project, prompt, system, model) do
    with {:ok, opts} <- credentials() do
      {plan_args, plan_env} =
        case opts[:chatgpt_access_token] do
          nil -> {[], []}
          token -> ChatGPTPlan.prepare(project, token)
        end

      args =
        ["exec", "--json", "--skip-git-repo-check", "--ephemeral", "-m", model] ++
          ["-c", ~s(model_reasoning_effort="low"), "-c", ~s(sandbox_mode="read-only")] ++
          plan_args ++ [system <> "\n\n" <> prompt]

      {:ok,
       {Backend.find(Application.fetch_env!(:clay, :codex), "/opt/homebrew/bin/codex"), args,
        plan_env}}
    end
  end

  @impl Clay.Agent.Backend
  def answer(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => t}}} ->
          [t]

        _ ->
          []
      end
    end)
    |> List.last()
  end

  @impl Clay.Agent.Backend
  def decode(%{"type" => "thread.started", "thread_id" => id}), do: [{:session, id}]

  def decode(%{"type" => "turn.started"}), do: [{:phase, :waiting}]

  # Codex shows a summary of its reasoning: the narrator's best clue.
  def decode(%{"type" => "item.completed", "item" => %{"type" => "reasoning", "text" => text}})
      when is_binary(text),
      do: [{:thought, String.slice(text, 0, 2000)}]

  def decode(%{
        "type" => "item.completed",
        "item" => %{"type" => "agent_message", "text" => text}
      }),
      do: [{:text, text}]

  def decode(%{"type" => "item.started", "item" => item}) do
    case item do
      %{"type" => "mcp_tool_call", "tool" => tool} ->
        [{:tool, tool, Backend.tool_summary(item["arguments"])}, {:call, tool, input(item)}] ++
          open(item)

      %{"type" => "command_execution", "command" => cmd} ->
        [{:tool, "shell", String.slice(cmd, 0, 80)}, {:call, "shell", %{"command" => cmd}}] ++
          open(item)

      %{"type" => "reasoning"} ->
        [{:thinking, nil}]

      _ ->
        []
    end
  end

  def decode(%{"type" => "item.completed", "item" => %{"type" => type, "id" => id} = item})
      when type in ~w(mcp_tool_call command_execution) do
    failed? =
      item["status"] == "failed" or not is_nil(item["error"]) or
        (is_integer(item["exit_code"]) and item["exit_code"] != 0)

    [{:tool_closed, id}, {:result, result_text(item)}] ++
      if(failed?, do: [{:tool_failed, id}], else: [])
  end

  def decode(%{
        "type" => "item.completed",
        "item" => %{"type" => "file_change", "changes" => changes}
      }) do
    names = Enum.map_join(changes, ", ", &Path.basename(&1["path"] || ""))
    [{:tool, "edit", names}, {:call, "edit", %{"files" => names}}]
  end

  def decode(%{"type" => "turn.completed"} = event) do
    usage =
      if Usage.reported?(event["usage"]),
        do: [{:usage, :session, Usage.codex(event["usage"])}],
        else: []

    usage ++ [{:done, nil}]
  end

  def decode(%{"type" => "turn.failed", "error" => error}),
    do: failed(error["message"] || inspect(error))

  def decode(%{"type" => "error", "message" => msg}), do: failed(msg)
  def decode(_), do: []

  # A required MCP server that fails to start ends the run on stderr, which
  # Clay reads in the same stream, before any JSON.
  @impl Clay.Agent.Backend
  def decode_text(line) do
    if line =~ "required MCP servers failed to initialize",
      do: [{:fail, Backend.tools_missing()}],
      else: []
  end

  defp open(%{"id" => id}) when is_binary(id), do: [{:tool_open, id}]
  defp open(_item), do: []

  # Native frames use an object; older frames can carry JSON text.
  defp input(%{"arguments" => %{} = args}), do: args

  defp input(%{"arguments" => json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = args} -> args
      _ -> %{}
    end
  end

  defp input(_item), do: %{}

  defp result_text(%{"aggregated_output" => out}) when is_binary(out),
    do: String.slice(out, 0, 2000)

  defp result_text(%{"result" => %{"content" => content}}) when is_list(content),
    do:
      content
      |> Enum.map_join("\n", fn block -> if is_map(block), do: block["text"] || "", else: "" end)
      |> String.slice(0, 2000)

  defp result_text(_item), do: ""

  defp failed(message),
    do: if(Clay.Local.enabled?(), do: ChatGPTPlan.failure(message), else: [{:done, message}])
end
