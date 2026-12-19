defmodule Clay.Agent.Antigravity.Setup do
  @moduledoc "The pinned official ACP runtime and Clay's private, single-account profile."

  @version "1.4.5"
  @sha "886fff7767d08994ca39eb02c3d01a7532c7325a94aa33aaf52d52068733284f"
  @url "https://dl.google.com/agy-extensions/releases/macos/agy-acp-server-1.4.5-darwin-arm64.zip"
  @removed ~w(GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS GOOGLE_CLOUD_PROJECT
    GOOGLE_CLOUD_LOCATION GOOGLE_CLOUD_QUOTA_PROJECT GOOGLE_GENAI_USE_VERTEXAI GCLOUD_PROJECT
    CLOUDSDK_CORE_PROJECT AGY_ACP_CCPA_PROJECT AGY_ACP_ENABLE_OAUTH GEMINI_HOME
    AGY_ACP_FORCE_FILE_STORAGE ANTIGRAVITY_HARNESS_PATH BROWSER PYTHONUNBUFFERED ELECTRON_RUN_AS_NODE)

  def version, do: @version
  def sha256, do: @sha
  def root, do: Keyword.get(config(), :root, Path.expand("~/.clay/antigravity"))
  def profile, do: Path.join(root(), "profile")

  def registry_binary,
    do: Keyword.get(config(), :binary, Path.join([root(), @sha, "agy_acp_server.par"]))

  def cli do
    case Keyword.get(config(), :cli, :auto) do
      false -> nil
      executable when is_binary(executable) -> executable
      _ -> System.find_executable("agy")
    end
  end

  def runtime, do: saved()["runtime"] || "registry"
  def binary, do: executable(runtime())
  defp executable("cli"), do: cli() || Path.join(root(), "missing-agy")
  defp executable(_), do: registry_binary()

  defp arguments("cli") do
    # app-data-dir is a directory name, despite the CLI help calling it a path.
    [
      "acp",
      "--process-per-session",
      "--cli_dir_name=cli",
      "--disable-telemetry",
      "--gemini-dir=" <> Path.join(profile(), "cli-gemini"),
      "--app-data-dir=" <> cli_app_data()
    ]
  end

  defp arguments(_), do: []

  defp cli_app_data do
    "clay-acp-" <>
      (root()
       |> then(&:crypto.hash(:sha256, &1))
       |> Base.encode16(case: :lower)
       |> binary_part(0, 12))
  end

  # In owner mode, omit strict review gating; outside owner mode, send every
  # tool call to Clay's draft rule (Clay.Agent.Policy).
  defp tool_settings do
    if Clay.Hosted.owner_mode?() do
      %{
        enableTerminalSandbox: false,
        permissions: %{deny: [], allow: [], ask: []}
      }
    else
      %{
        toolPermission: "strict",
        permissionPreset: "request-review",
        enableTerminalSandbox: false,
        permissions: %{deny: [], allow: [], ask: []}
      }
    end
  end

  def method, do: saved()["method"]

  # :local means the packaged Linux release. The launchd service is the Mac dev build.
  def available?,
    do:
      Application.get_env(:clay, :antigravity_dev, false) and not Clay.Hosted.enabled?() and
        not Clay.Local.enabled?()

  def supported? do
    {os, arch} =
      Keyword.get(
        config(),
        :platform,
        {:os.type(), to_string(:erlang.system_info(:system_architecture))}
      )

    os == {:unix, :darwin} and String.starts_with?(arch, "aarch64")
  end

  def installed?, do: File.regular?(binary())
  def ready?, do: available?() and supported?() and installed?() and saved()["ready"] == true

  def status do
    if available?() and supported?() and is_nil(saved()["runtime"]) and cli(), do: use_cli()
    snapshot = status_snapshot()
    Map.put(snapshot, :runtime, runtime())
  end

  @doc """
  Fast, subprocess-free status read from local setup files so HTTP dead renders
  and initial LiveView mounts stay under 50 ms before an async live probe runs.
  """
  def cached_status do
    cond do
      not available?() ->
        %{state: :unavailable, method: nil, models: [], runtime: runtime()}

      not supported?() ->
        %{state: :unsupported, method: nil, models: [], runtime: runtime()}

      true ->
        data = saved()
        rt = data["runtime"] || if(cli(), do: "cli", else: "registry")

        if File.regular?(executable(rt)) do
          %{
            state: if(data["ready"] == true, do: :ready, else: :signed_out),
            method: data["method"],
            models: models(),
            runtime: rt
          }
        else
          %{state: :not_installed, method: nil, models: [], runtime: rt}
        end
    end
  end

  defp status_snapshot do
    cond do
      not available?() ->
        %{state: :unavailable, method: nil, models: []}

      not supported?() ->
        %{state: :unsupported, method: nil, models: []}

      not installed?() ->
        %{state: :not_installed, method: nil, models: []}

      true ->
        case run("initialize", %{}) do
          {:ok, _} ->
            data = saved()

            %{
              state: if(data["ready"], do: :ready, else: :signed_out),
              method: data["method"],
              models: models()
            }

          {:error, _} ->
            %{state: :broken, method: method(), models: []}
        end
    end
  end

  def models do
    data = saved()
    options = data["config_options"] || []
    per_model = if is_map(data["model_efforts"]), do: data["model_efforts"], else: %{}
    model = Enum.find(options, &(&1["id"] == "model" or &1["category"] == "model")) || %{}
    thought = Enum.find(options, &(&1["category"] == "thought_level")) || %{}

    fallback_efforts =
      thought |> choices() |> Enum.map(& &1["value"]) |> Enum.filter(&is_binary/1)

    fallback_default = thought["currentValue"]

    for option <- choices(model),
        is_binary(option["value"]),
        is_binary(option["name"]) do
      id = option["value"]

      {efforts, default_effort} =
        model_thought_levels(id, option, per_model, fallback_efforts, fallback_default)

      %{
        id: id,
        label: option["name"],
        efforts: efforts,
        default_effort: default_effort,
        provider_default: id == model["currentValue"]
      }
    end
  end

  defp model_thought_levels(id, option, per_model, fallback_efforts, fallback_default) do
    case per_model[id] do
      %{"efforts" => list} = entry when is_list(list) ->
        efforts = Enum.filter(list, &is_binary/1)
        default = if entry["default"] in efforts, do: entry["default"]
        {efforts, default}

      _ ->
        case option_thought_levels(option) do
          {efforts, default} when is_list(efforts) ->
            {efforts, default}

          nil ->
            default = if fallback_default in fallback_efforts, do: fallback_default
            {fallback_efforts, default}
        end
    end
  end

  defp option_thought_levels(option) do
    meta = if is_map(option["_meta"]), do: option["_meta"], else: %{}

    raw =
      option["thoughtLevels"] || option["efforts"] || meta["thoughtLevels"] ||
        meta["reasoningEfforts"]

    if is_list(raw) do
      efforts =
        raw
        |> Enum.flat_map(fn
          %{"value" => value} when is_binary(value) -> [value]
          %{"id" => value} when is_binary(value) -> [value]
          value when is_binary(value) -> [value]
          _ -> []
        end)
        |> Enum.uniq()

      default =
        Enum.find_value(
          [
            option["defaultThoughtLevel"],
            option["defaultEffort"],
            meta["defaultThoughtLevel"],
            meta["thoughtLevel"],
            meta["reasoningEffort"]
          ],
          &if(&1 in efforts, do: &1)
        )

      {efforts, default}
    end
  end

  defp choices(option) do
    Enum.flat_map(option["options"] || [], fn
      %{"value" => _} = entry -> [entry]
      %{"options" => options} when is_list(options) -> options
      _ -> []
    end)
  end

  def install do
    locked(fn ->
      with :ok <- allowed(),
           true <- supported?(),
           :ok <- private_dirs(),
           :ok <- save(%{"runtime" => "registry", "ready" => false}),
           :ok <- download_and_unpack(),
           {:ok, _} <- run("initialize", %{}) do
        :ok
      else
        false -> {:error, "Antigravity setup supports macOS on Apple silicon."}
        {:error, _} = error -> error
      end
    end)
  end

  defp download_and_unpack do
    staging = Path.join(root(), "install-#{System.unique_integer([:positive])}")
    File.mkdir_p!(staging)
    archive = Path.join(staging, "acp.zip")

    try do
      with :ok <- download(archive),
           true <- digest(archive) == @sha,
           {:ok, entries} <- :zip.table(String.to_charlist(archive)),
           true <- safe_archive?(entries),
           {:ok, _} <- :zip.extract(String.to_charlist(archive), cwd: String.to_charlist(staging)),
           :ok <- File.chmod(Path.join(staging, "agy_acp_server.par"), 0o700),
           :ok <- File.chmod(Path.join(staging, "localharness_external"), 0o700) do
        File.rm!(archive)
        dest = Path.join(root(), @sha)
        if File.dir?(dest), do: File.rm_rf!(dest)
        File.rename(staging, dest)
      else
        false ->
          {:error,
           "Antigravity download failed its checksum or archive check. Nothing was installed."}

        _ ->
          {:error, "Antigravity could not be downloaded or unpacked. Try Install again."}
      end
    after
      File.rm_rf(staging)
    end
  end

  defp download(dest) do
    case Keyword.get(config(), :download) do
      fun when is_function(fun, 2) ->
        fun.(@url, dest)

      _ ->
        case Req.get(@url, into: File.stream!(dest), retry: false, receive_timeout: 120_000) do
          {:ok, %{status: 200}} -> :ok
          _ -> {:error, "Antigravity download failed. Try Install again."}
        end
    end
  end

  defp digest(file),
    do:
      file
      |> File.stream!([], 1024 * 1024)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

  defp safe_archive?(entries) do
    files = for {:zip_file, name, _, _, _, _} <- entries, do: to_string(name)
    Enum.sort(files) == ["agy_acp_server.par", "localharness_external"]
  end

  def sign_in(method, key \\ nil, on_event \\ fn _ -> :ok end) do
    locked(fn ->
      with :ok <- allowed(),
           true <- method in ["oauth-personal", "gemini-api-key"],
           :ok <- private_dirs(),
           :ok <- save(%{"runtime" => "registry", "ready" => false}),
           :ok <- credential(method, key),
           :ok <- settings(method),
           {:ok, frames} <- run("authenticate", %{"auth_method" => method}, on_event),
           %{"configOptions" => options} <- Enum.find(frames, &(&1["type"] == "clay.config")) do
        save(
          %{
            "runtime" => "registry",
            "method" => method,
            "ready" => true,
            "config_options" => options
          }
          |> put_model_efforts(frames)
        )
      else
        false -> {:error, "Choose Google sign-in or a Gemini API key."}
        {:error, _} = error -> error
        _ -> {:error, "Antigravity could not open a session. Try sign-in again."}
      end
    end)
  end

  def use_cli do
    locked(fn ->
      with :ok <- allowed(),
           cli_executable when is_binary(cli_executable) <- cli(),
           :ok <- private_dirs(),
           :ok <- save(%{"runtime" => "cli", "method" => "oauth-personal", "ready" => false}),
           {:ok, frames} <- run("refresh", %{"auth_method" => "oauth-personal"}),
           %{"configOptions" => options} <- Enum.find(frames, &(&1["type"] == "clay.config")) do
        save(
          %{
            "runtime" => "cli",
            "method" => "oauth-personal",
            "ready" => true,
            "config_options" => options
          }
          |> put_model_efforts(frames)
        )
      else
        _ ->
          {:error,
           "Clay could not confirm agy's sign-in. Sign in with agy in a terminal, then check again, or use a separate Antigravity profile."}
      end
    end)
  end

  def use_registry do
    locked(fn ->
      with :ok <- allowed(),
           :ok <- private_dirs(),
           do: save(%{"runtime" => "registry", "ready" => false})
    end)
  end

  def refresh, do: locked(fn -> refresh_options(&mark_signed_out/0) end)

  # An agy upgrade changes the offered models, so Clay start re-reads them.
  # A failure here keeps the saved state; Refresh models still reports it.
  def refresh_at_boot do
    if ready?(), do: locked(fn -> refresh_options(fn -> :ok end) end)
    :ok
  end

  defp refresh_options(on_error) do
    with :ok <- allowed(),
         method when is_binary(method) <- method(),
         {:ok, frames} <- run("refresh", %{"auth_method" => method}),
         %{"configOptions" => options} <- Enum.find(frames, &(&1["type"] == "clay.config")) do
      save(
        %{
          "runtime" => runtime(),
          "method" => method,
          "ready" => true,
          "config_options" => options
        }
        |> put_model_efforts(frames)
      )
    else
      {:error, _} = error ->
        on_error.()
        error

      _ ->
        {:error, "Sign in before refreshing models."}
    end
  end

  def sign_out do
    locked(fn ->
      with :ok <- allowed() do
        selected = runtime()
        # The CLI route shares the CLI's cached login. Disconnect only Clay, never log
        # the person out of their terminal. The separate runtime owns its own logout.
        if selected == "registry" and installed?(),
          do: run("logout", %{"auth_method" => method()})

        File.rm_rf!(profile())
        :ok = private_dirs()
        save(%{"runtime" => selected, "ready" => false})
      end
    end)
  end

  def remove do
    with :ok <- sign_out(), do: File.rm_rf(Path.join(root(), @sha)) |> then(fn _ -> :ok end)
  end

  def mark_signed_out do
    if File.dir?(profile()), do: save(Map.put(saved(), "ready", false))
    :ok
  end

  defp credential("gemini-api-key", key) when is_binary(key) do
    if String.trim(key) != "" and byte_size(key) <= 4096 and
         not String.contains?(key, ["\n", "\r", "\0"]) do
      secure_write(Path.join(profile(), "api-key"), String.trim(key))
    else
      {:error, "Enter a valid Gemini API key."}
    end
  end

  defp credential("gemini-api-key", _), do: {:error, "Enter a Gemini API key."}

  defp credential("oauth-personal", _) do
    File.rm(Path.join(profile(), "api-key"))
    :ok
  end

  defp settings(method),
    do:
      secure_write(
        Path.join([profile(), "antigravity-acp", "settings.json"]),
        Jason.encode!(Map.put(tool_settings(), :auth, %{type: method}))
      )

  def environment(method \\ nil, selected \\ runtime()) do
    :ok = private_dirs()

    removed =
      for key <- Map.keys(System.get_env()), String.upcase(key) in @removed, do: {key, false}

    key =
      if method == "gemini-api-key" and selected == "registry",
        do: File.read(Path.join(profile(), "api-key"))

    isolated =
      if selected == "registry",
        do: [
          {"GEMINI_HOME", profile()},
          {"AGY_ACP_FORCE_FILE_STORAGE", "1"},
          {"ANTIGRAVITY_HARNESS_PATH",
           Path.join(Path.dirname(registry_binary()), "localharness_external")}
        ],
        else: []

    removed ++
      Enum.map(@removed, &{&1, false}) ++
      isolated ++
      [
        {"TMPDIR", Path.join(profile(), "tmp")},
        {"BROWSER", Application.app_dir(:clay, "priv/agent/auth_browser")},
        {"PYTHONUNBUFFERED", "1"},
        {"ELECTRON_RUN_AS_NODE", "1"}
      ] ++ if(match?({:ok, _}, key), do: [{"GEMINI_API_KEY", elem(key, 1)}], else: [])
  end

  def command(operation, params, selected \\ runtime()) do
    :ok = private_dirs()

    if selected == "cli" do
      cli_dir = Path.join([profile(), "cli-gemini", cli_app_data(), "cli"])
      File.mkdir_p!(cli_dir)
      File.chmod!(cli_dir, 0o700)
      :ok = replace_settings(Path.join(cli_dir, "settings.json"), Jason.encode!(tool_settings()))
    end

    payload =
      Map.merge(
        %{
          "operation" => operation,
          "binary" => executable(selected),
          "args" => arguments(selected),
          "cwd" => profile(),
          "version" => "0.1.0"
        },
        params
      )

    # Clay's ebin on the path gives the script Clay.Agent.Policy, the shared draft rule.
    {System.find_executable("elixir") || "elixir",
     [
       "-pa",
       Application.app_dir(:clay, "ebin"),
       Application.app_dir(:clay, "priv/agent/acp_turn.exs"),
       Jason.encode!(payload)
     ], environment(params["auth_method"], selected)}
  end

  def run(operation, params, on_event \\ fn _ -> :ok end) do
    case Keyword.get(config(), :run) do
      fun when is_function(fun, 3) -> fun.(operation, params, on_event)
      _ -> run_process(operation, params, on_event)
    end
  end

  defp run_process(operation, params, on_event) do
    {exe, args, env} = command(operation, params)

    timeout =
      case operation do
        "authenticate" -> 300_000
        "initialize" -> 30_000
        _ -> 45_000
      end

    port =
      Clay.Process.open(exe, args, env: env, line: Clay.Process.agent_line(), timeout: timeout)

    try do
      collect(port, on_event, [])
    after
      Clay.Process.stop(port)
    end
  rescue
    _ -> {:error, "Antigravity could not start. Open /settings/antigravity."}
  end

  defp collect(port, on_event, frames) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case Jason.decode(line) do
          {:ok, %{"type" => "clay.done", "error" => error}} ->
            {:error, error}

          {:ok, frame} ->
            on_event.(frame)
            collect(port, on_event, [frame | frames])

          _ ->
            {:error, "Antigravity returned malformed setup output."}
        end

      {^port, {:data, {:noeol, _}}} ->
        {:error, "Antigravity setup output was too large."}

      {^port, {:exit_status, 0}} ->
        {:ok, Enum.reverse(frames)}

      {^port, {:exit_status, _}} ->
        {:error, "Antigravity setup failed. Try again."}
    after
      310_000 -> {:error, "Antigravity setup timed out. Try again."}
    end
  end

  defp allowed do
    if available?(),
      do: :ok,
      else: {:error, "Antigravity is available only in Clay Local's Mac development service."}
  end

  defp config, do: Application.get_env(:clay, :antigravity, [])
  defp locked(fun), do: :global.trans({__MODULE__, self()}, fun)

  defp saved do
    with {:ok, json} <- File.read(Path.join(profile(), "clay-state.json")),
         {:ok, %{} = data} <- Jason.decode(json),
         do: data,
         else: (_ -> %{})
  end

  defp put_model_efforts(state, frames) do
    case Enum.find(frames, &(&1["type"] == "clay.model_efforts")) do
      %{"modelEfforts" => %{} = efforts} -> Map.put(state, "model_efforts", efforts)
      _ -> state
    end
  end

  defp save(data) do
    result = secure_write(Path.join(profile(), "clay-state.json"), Jason.encode!(data))

    if result == :ok do
      try do
        Phoenix.PubSub.broadcast(Clay.PubSub, "agent:catalog", {:catalog_updated, "antigravity"})
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    result
  end

  defp private_dirs do
    for dir <- [
          root(),
          profile(),
          Path.join(profile(), "tmp"),
          Path.join(profile(), "antigravity-acp")
        ] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    :ok
  end

  defp secure_write(file, text) do
    # The parent is 0700. Set mode before writing any key bytes.
    with {:ok, io} <- File.open(file, [:write, :binary]),
         :ok <- File.chmod(file, 0o600) do
      result = IO.binwrite(io, text)
      File.close(io)
      result
    end
  end

  defp replace_settings(file, text) do
    temporary = file <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      with :ok <- secure_write(temporary, text), do: File.rename(temporary, file)
    after
      File.rm(temporary)
    end
  end
end
