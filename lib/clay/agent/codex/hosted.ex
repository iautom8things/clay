defmodule Clay.Agent.Codex.Hosted do
  @moduledoc """
  Codex configuration for a turn whose model requests go through Clay's
  gateway, whether the gateway refused a thread as too large
  (`thread_too_large?/1`) or found it full (`context_full?/1`), whether a
  full thread may compact (`compactable?/2`), forgetting a thread the worker
  left behind (`forget_thread/2`), and the project's
  checkpointed `CODEX_HOME` (`home!/1`), which the ChatGPT plan driver
  (`Clay.Agent.Codex.ChatGPTPlan`) uses too.
  """

  require Logger

  alias Clay.Project

  @pin Path.expand("../../../../priv/agent/codex.json", __DIR__)
  @external_resource @pin
  @version @pin |> File.read!() |> Jason.decode!() |> Map.fetch!("version")

  def version, do: @version

  def home(project), do: Project.path(project, "codex")

  @doc """
  The project's `CODEX_HOME`, ready for a turn. The agent can write it, and
  Codex loads `$CODEX_HOME/.env` at startup whatever its flags, letting it
  override the environment Clay gives it. So whatever a turn left at that name,
  a file, a link or a folder, locked or not, is removed first; if it can't be,
  the turn doesn't start.
  """
  def home!(project) do
    home = home(project)
    File.mkdir_p!(home)
    Clay.Leftovers.remove!(Path.join(home, ".env"))
    home
  end

  def prepare(project, opts) do
    url = Keyword.fetch!(opts, :gateway_url)
    capability = Keyword.fetch!(opts, :capability)
    validate_url!(url)

    unless is_binary(capability) and byte_size(capability) in 1..8192,
      do: raise(ArgumentError, "A session capability is required")

    home = home!(project)

    settings = [
      {"model", "gpt-6.1-sol"},
      {"model_provider", "clay_gateway"},
      {"model_providers.clay_gateway",
       %{
         "name" => "Clay gateway",
         "base_url" => url,
         "env_key" => "CLAY_SESSION_CAPABILITY",
         "wire_api" => "responses",
         "requires_openai_auth" => false,
         "supports_websockets" => false,
         "request_max_retries" => 0,
         "stream_max_retries" => 0
       }},
      {"model_auto_compact_token_limit", 200_000},
      {"model_reasoning_effort", "medium"},
      {"approval_policy", "never"},
      # Fargate is the sandbox. Codex's bubblewrap cannot run inside that task.
      {"sandbox_mode", "danger-full-access"},
      {"web_search", "disabled"},
      {"features.multi_agent", false},
      {"features.multi_agent_v2", false},
      {"agents.enabled", false},
      # Clay's MCP tools run as nested tools inside the code-mode host's `exec`.
      {"features.code_mode", false},
      {"features.code_mode_host", true},
      {"features.skip_host_skill_discovery", true},
      {"skills.config",
       for name <- ~w(imagegen openai-docs skill-creator skill-installer) do
         %{
           "path" => Path.join(home, "skills/.system/#{name}/SKILL.md"),
           "enabled" => false
         }
       end},
      {"analytics.enabled", false}
    ]

    args = ["--ignore-user-config", "--ignore-rules"] ++ overrides(settings)

    env = [
      {"CODEX_HOME", home},
      {"CLAY_SESSION_CAPABILITY", capability},
      {"CLAY_MCP_TOKEN", capability},
      {"OPENAI_API_KEY", false},
      {"CODEX_API_KEY", false}
    ]

    {args, env}
  end

  @doc """
  Whether Codex's `error` means the gateway refused the thread as too large:
  its 400 `context_limit` or its 413 `body_too_large`, which Codex reads over the gateway's HTTP/2.
  """
  @spec thread_too_large?(String.t()) :: boolean()
  def thread_too_large?(error), do: error =~ ~r/"error":\s*"(?:context_limit|body_too_large)"/

  @doc """
  Whether Codex's `error` says it found the thread's context full, as the
  gateway tells it near its limits. Codex then compacts the thread before the
  next request it sends in it.
  """
  @spec context_full?(String.t()) :: boolean()
  def context_full?(error), do: error =~ "ran out of room in the model's context window"

  # About one thread's rollout at the body cap (27 MB for a 9 MB body).
  @max_rollout 24 * 1_048_576

  @doc """
  Whether a full `thread` may compact rather than start over. Its rollouts
  keep every item compaction replaces and ride in every checkpoint, so one
  whose rollouts have reached 24 MiB starts over and is forgotten instead.
  """
  @spec compactable?(Project.t(), String.t()) :: boolean()
  def compactable?(project, thread) do
    bytes =
      Enum.sum_by(rollouts(project, thread), fn path ->
        case File.stat(path) do
          {:ok, %{size: size}} -> size
          {:error, _} -> 0
        end
      end)

    bytes < @max_rollout
  end

  @doc """
  Removes a thread the worker left behind (one it started over from, or
  `fresh` dropped) from `CODEX_HOME`, so it stops riding in every checkpoint:
  its rollouts, and its rows in Codex's databases, which are vacuumed
  (priv/agent/forget_thread.py). What can't be removed is logged and stays.
  """
  @spec forget_thread(Project.t(), String.t()) :: :ok
  def forget_thread(project, thread) do
    Enum.each(rollouts(project, thread), &File.rm/1)
    script = Application.app_dir(:clay, "priv/agent/forget_thread.py")

    case Clay.Process.cmd("python3", ["-I", script, home(project), thread],
           timeout: to_timeout(second: 30),
           max_output: 4096
         ) do
      {_, 0} -> :ok
      {message, _} -> Logger.warning(%{event: :worker_thread_kept, reason: String.trim(message)})
    end

    :ok
  end

  # Codex 0.160 keeps a thread at sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl.
  defp rollouts(project, thread) do
    Path.join([home(project), "sessions", "*", "*", "*", "rollout-*-#{thread}.jsonl"])
    |> Path.wildcard()
  end

  @doc "Codex `-c key=value` overrides, with values written as TOML."
  def overrides(settings),
    do: Enum.flat_map(settings, fn {key, value} -> ["-c", key <> "=" <> toml(value)] end)

  defp toml(values) when is_list(values), do: "[" <> Enum.map_join(values, ", ", &toml/1) <> "]"

  defp toml(map) when is_map(map) do
    entries =
      Enum.sort(map) |> Enum.map_join(", ", fn {key, value} -> key <> "=" <> toml(value) end)

    "{" <> entries <> "}"
  end

  defp toml(value), do: Jason.encode!(value)

  defp validate_url!(url) when is_binary(url) do
    uri = URI.parse(url)

    unless Clay.Runner.Protocol.allowed_origin?(uri) and uri.userinfo == nil and
             uri.query == nil and uri.fragment == nil and uri.path == "/v1",
           do:
             raise(
               ArgumentError,
               "Gateway URL must use HTTPS and end in /v1; local HTTP is allowed"
             )
  end

  defp validate_url!(_), do: raise(ArgumentError, "A gateway URL is required")
end
