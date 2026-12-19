defmodule Clay.Plugins.Runner do
  @moduledoc """
  Starts a plugin's process and speaks its protocol (docs/PLUGINS.md 2.2,
  3.1 to 3.3): the request as one line on stdin (kept open), JSON-line events
  on stdout, stderr to the run's `stderr.log`, the timeout, and cancellation.

  The process runs in a process group of its own, so a timeout or a cancel
  stops everything it started (an OpenSCAD it shelled out to included): the
  group gets SIGTERM, then SIGKILL after a one-second grace period.

  Cancel a run by sending `:clay_plugin_cancel` to the process that called
  `run/3` (`Clay.Plugins.cancel/1` does).
  """

  require Logger

  @install_timeout to_timeout(minute: 20)
  @stderr_lines 200

  @type outcome ::
          {:ok, map(), map()}
          | {:error, :error | :timeout | :cancelled, String.t(), map()}

  @doc "The SDK's folder, put on every plugin's PYTHONPATH: the bundled plugins' own."
  def sdk_dir, do: Path.join(Clay.Plugins.Registry.bundled_dir(), "sdk")

  @doc "The command that runs `entry` (default: the manifest's `runtime.entry`) as 2.2 says."
  @spec command(map(), String.t() | nil) :: [String.t()]
  def command(m, entry \\ nil) do
    entry = Path.join(m["dir"], entry || m["runtime"]["entry"])

    case m["runtime"]["env"] do
      "clay-py" ->
        [uv(), "run", "--quiet", "--frozen"] ++
          Clay.Hosted.uv_flags() ++
          ["--project", py_project(), "python", entry]

      "own" ->
        [uv(), "run", "--quiet", "--frozen"] ++
          Clay.Hosted.uv_flags() ++
          ["--project", m["dir"], "python", entry]

      "system" ->
        [entry]
    end
  end

  @doc "The environment every plugin process gets."
  @spec env() :: [{String.t(), String.t()}]
  def env do
    [
      {"PYTHONPATH", sdk_dir()},
      {"OPENSCADPATH", System.get_env("OPENSCADPATH") || ""},
      {"CLAY_PLUGIN_API", "1"}
    ] ++ Clay.Hosted.env()
  end

  defp uv, do: System.find_executable("uv") || Path.expand("~/.local/bin/uv")
  defp py_project, do: Application.fetch_env!(:clay, :py_project)

  @doc """
  Whether an `own` plugin still needs `uv sync` (its first run): there is no
  `.venv` in its folder.
  """
  def needs_install?(%{"runtime" => %{"env" => "own"}, "dir" => dir}),
    do: not File.dir?(Path.join(dir, ".venv"))

  def needs_install?(_m), do: false

  @doc """
  Runs `uv sync --frozen --project <plugin>` (20 minutes at most, and
  cancellable like a run). `:ok` or `{:error, status, message}`.
  """
  @spec install(map()) :: :ok | {:error, :error | :timeout | :cancelled, String.t()}
  def install(m) do
    case Clay.Hosted.local_only() do
      :ok -> install_local(m)
      {:error, message} -> {:error, :error, message}
    end
  end

  defp install_local(m) do
    port =
      Clay.Process.open(uv(), ["sync", "--frozen", "--project", m["dir"]],
        cd: m["dir"],
        timeout: @install_timeout
      )

    ref = Process.send_after(self(), {:install_timeout, port}, @install_timeout)

    result =
      try do
        install_loop(port, "")
      after
        Clay.Process.close(port)
      end

    Process.cancel_timer(ref)
    flush({:install_timeout, port})

    case result do
      {:ok, 0, _log} ->
        :ok

      {:ok, status, log} ->
        {:error, :error,
         "installing #{m["id"]} failed (uv sync exited #{status}): #{last_line(log)}"}

      :timeout ->
        {:error, :timeout, "installing #{m["id"]} took longer than 20 minutes and was stopped."}

      :cancelled ->
        {:error, :cancelled, "Cancelled from the phone."}
    end
  end

  defp install_loop(port, log) do
    receive do
      {^port, {:data, data}} ->
        install_loop(port, String.slice(log <> data, -4000, 4000))

      {^port, {:exit_status, 124}} ->
        :timeout

      {^port, {:exit_status, 125}} ->
        {:ok, 125, "stdout limit exceeded"}

      {^port, {:exit_status, status}} ->
        {:ok, status, log}

      {:install_timeout, ^port} ->
        stop_install(port)
        :timeout

      :clay_plugin_cancel ->
        stop_install(port)
        :cancelled
    end
  end

  defp stop_install(port), do: Clay.Process.stop(port)

  @doc """
  Runs plugin `m` on `request` in `run_dir` (which holds `work/`). Options:

    * `on_event`: called with every `progress` and `log` event
    * `timeout`: ms (default the manifest's `runtime.timeout_s`)

  Writes `events.jsonl` and `stderr.log` (its last 200 lines) in `run_dir`.
  Returns `{:ok, result_event, meta}` or `{:error, status, message, meta}`,
  where `meta` has `duration_s`, `exit` and `detail`.
  """
  @spec run(map(), map(), Path.t(), keyword()) :: outcome()
  def run(m, request, run_dir, opts \\ []) do
    if Clay.Hosted.enabled?() and
         (not Clay.Plugins.Registry.bundled?(m) or needs_sync?(m)) do
      {:error, :error, Clay.Hosted.message(), %{duration_s: 0.0, exit: nil, detail: nil}}
    else
      with :ok <- Clay.Uploads.worker_only(),
           :ok <- Clay.Uploads.Validation.validate_tree(request["inputs"]) do
        run_prepared(m, request, run_dir, opts)
      else
        {:error, message} ->
          {:error, :error, message, %{duration_s: 0.0, exit: nil, detail: nil}}
      end
    end
  end

  defp needs_sync?(%{"runtime" => %{"env" => "clay-py"}}),
    do: not File.dir?(Path.join(py_project(), ".venv"))

  defp needs_sync?(m), do: needs_install?(m)

  defp run_prepared(m, request, run_dir, opts) do
    on_event = opts[:on_event] || fn _ -> :ok end
    timeout = opts[:timeout] || to_timeout(second: m["runtime"]["timeout_s"])
    started = System.monotonic_time(:millisecond)
    stderr = Path.join(run_dir, "stderr.log")
    events = File.open!(Path.join(run_dir, "events.jsonl"), [:write, :utf8])

    state = %{
      m: m,
      on_event: on_event,
      events: events,
      final: nil,
      partial: ""
    }

    result =
      receive do
        :clay_plugin_cancel -> {:stopped, :cancelled, nil}
      after
        0 ->
          port = open(m, run_dir, stderr, timeout, opts)
          timer = Process.send_after(self(), {:plugin_timeout, port}, timeout)

          try do
            send_request(port, [Jason.encode_to_iodata!(request), "\n"])
            loop(port, state)
          after
            Clay.Process.close(port)
            Process.cancel_timer(timer)
            flush({:plugin_timeout, port})
          end
      end

    File.close(events)
    trim(stderr)

    meta = %{
      duration_s: Float.round((System.monotonic_time(:millisecond) - started) / 1000, 1),
      exit: nil,
      detail: nil
    }

    outcome(m, result, meta, stderr, timeout)
  end

  defp send_request(port, data) do
    Port.command(port, data)
  rescue
    # An early exit closes the port; the loop still needs its queued exit status.
    ArgumentError -> :ok
  end

  defp open(m, run_dir, stderr, timeout, opts) do
    [exe | args] = command(m)

    Clay.Process.open(exe, args,
      line: Clay.Process.max_line(),
      cd: Path.join(run_dir, "work"),
      env: env(),
      stderr: stderr,
      timeout: timeout,
      max_output: opts[:max_output] || 16 * 1024 * 1024
    )
  end

  defp loop(port, state) do
    receive do
      {^port, {:data, {:noeol, chunk}}} ->
        if byte_size(state.partial) + byte_size(chunk) > Clay.Process.max_line() do
          stop(port, state, :output_limit)
        else
          loop(port, %{state | partial: state.partial <> chunk})
        end

      {^port, {:data, {:eol, chunk}}} ->
        if byte_size(state.partial) + byte_size(chunk) > Clay.Process.max_line() do
          stop(port, state, :output_limit)
        else
          line = state.partial <> chunk
          loop(port, event(%{state | partial: ""}, line))
        end

      {^port, {:exit_status, 124}} ->
        {:stopped, :timeout, state.final}

      {^port, {:exit_status, 125}} ->
        {:stopped, :output_limit, state.final}

      {^port, {:exit_status, status}} ->
        {:exited, status, state.final}

      :clay_plugin_cancel ->
        stop(port, state, :cancelled)

      {:plugin_timeout, ^port} ->
        stop(port, state, :timeout)
    end
  end

  defp event(state, line) do
    IO.write(state.events, [line, "\n"])

    case Jason.decode(line) do
      {:ok, %{"event" => kind} = event} when kind in ["progress", "log"] ->
        state.on_event.(event)
        state

      {:ok, %{"event" => kind} = event} when kind in ["result", "error"] ->
        if state.final, do: state, else: %{state | final: event}

      _ ->
        # Not the protocol: kept in events.jsonl and otherwise ignored.
        state
    end
  end

  defp stop(port, state, why) do
    Clay.Process.stop(port)
    {:stopped, why, state.final}
  end

  defp outcome(m, result, meta, stderr, timeout) do
    id = m["id"]

    case result do
      {:stopped, :cancelled, _} ->
        {:error, :cancelled, "Cancelled from the phone.", meta}

      {:stopped, :output_limit, _} ->
        {:error, :error, "#{id} stdout limit exceeded and was stopped.", meta}

      {:stopped, :timeout, _} ->
        {:error, :timeout, "#{id} took longer than #{div(timeout, 1000)} s and was stopped.",
         meta}

      {:exited, 0, %{"event" => "result"} = result} ->
        {:ok, result, %{meta | exit: 0}}

      {:exited, 1, %{"event" => "error", "message" => msg} = e} ->
        {:error, :error, msg, %{meta | exit: 1, detail: e["detail"]}}

      {:exited, 2, final} ->
        msg = (final && final["message"]) || last_line(read(stderr))
        {:error, :error, "#{id} couldn't read Clay's request: #{msg}", %{meta | exit: 2}}

      {:exited, status, final} ->
        msg =
          case final do
            %{"event" => "error", "message" => msg} -> msg
            _ -> last_line(read(stderr)) || "it exited with status #{status} and no result"
          end

        msg = if String.starts_with?(msg, "#{id} "), do: msg, else: "#{id} crashed: #{msg}"
        {:error, :error, msg, %{meta | exit: status, detail: final && final["detail"]}}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  defp last_line(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last()
  end

  defp trim(path) do
    with {:ok, text} <- File.read(path) do
      lines = String.split(text, "\n")

      if length(lines) > @stderr_lines + 1,
        do: File.write(path, lines |> Enum.take(-(@stderr_lines + 1)) |> Enum.join("\n"))
    end
  end

  defp flush(msg) do
    receive do
      ^msg -> flush(msg)
    after
      0 -> :ok
    end
  end
end
