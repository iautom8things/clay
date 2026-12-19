defmodule Clay.CurveSplit.Preview do
  @moduledoc """
  Generating curve, the Curve split panel's Continue (split-DESIGN 4.3,
  docs/PLUGINS.md 8.1): `clay-py curve-split` on a part's rendered STL,
  run through `Clay.Cli` inside a `Clay.Jobs` job of kind `curve_split`, so
  its stages show and it can be stopped. There is no plugin run, run folder
  or chat card: nothing in the project changes but the preview's own files.

  The job captures a registered planning request and invokes its actual producer
  once. The producer retains its final bytes in `.clay/cut_candidates/bundles/`.
  Current host capture is explicitly unavailable for freshness, so each panel
  request generates a new candidate. The CLI copies the same Plan's display files
  into `.clay/out/curve_split/<object>/<key>/` and keeps the newest 3 folders.
  The viewer fetches them from `base`, the folder's URL on the project file route.
  Pruning display folders cannot remove the retained candidate. The job's row is
  dismissed as it ends, so a preview leaves no trace in the job list.

  The job watches whoever waits on it: once that process is gone (Cancel,
  a closed page), it stops the CLI, or doesn't start it.
  """

  alias Clay.{Assembly, Cli, Jobs, Project}
  alias Clay.Plugins.{Run, Runner, Runs}

  @kind "curve_split"
  @stages %{"seam" => "Finding the seam", "surface" => "Cut surface", "room" => "Room for a plug"}
  @out ".clay/out/curve_split"

  @doc "The job kind the preview runs as."
  def kind, do: @kind

  @doc ~s(A progress stage in words: "Finding the seam", "Cut surface", "Room for a plug".)
  def stage(stage), do: @stages[stage] || stage

  @doc "Where an object's previews go: `.clay/out/curve_split/<object>`."
  @spec dir(Project.t(), String.t()) :: Path.t()
  def dir(%Project{} = project, object_id), do: Path.join([project.dir, @out, object_id])

  @doc """
  The CLI's request for object `id`: its rendered STL, the folder, the
  part's name (refusals name it), the plugin `params`, the printer's `fit`
  and the `printer` (whose room the pieces are checked against).
  """
  @spec request(Project.t(), String.t(), map(), keyword()) :: map()
  def request(%Project{} = project, id, params, opts \\ []) do
    %{
      "stl" => Assembly.stl_path(project, id),
      "object_id" => id,
      "out_dir" => dir(project, id),
      "name" => opts[:name] || id,
      "params" => params,
      "fit" => opts[:fit] || Clay.Settings.default_fit(),
      "printer" => opts[:printer] || %{}
    }
  end

  @doc """
  Runs Generating for object `id` with curve_split `params` and waits. The
  calling process is the job's waiter: stopping it (as `cancel_async/2`
  does) cancels the job.

  Options: `name`, `fit` and `printer` (as `request/4`) and `timeout` (ms,
  2 minutes by default).

  Returns `{:ok, %{base, result, request}}`, where `result` is the CLI's
  result (a refusal is `ok: false` in it) and `request` the `params`; or
  `{:error, message}`.
  """
  @spec run(Project.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(%Project{} = project, id, params, opts \\ []) do
    req = request(project, id, params, opts)

    with :ok <- Clay.Hosted.local_only(),
         true <-
           File.regular?(req["stl"]) ||
             {:error, "#{req["name"]} hasn't rendered yet: split it once it has."},
         :ok <- inside(project, id) do
      ref = make_ref()
      start_job(project, req, opts, self(), ref)

      with {:ok, result} <- await(ref) do
        {:ok, %{base: base_url(project, result["dir"]), result: result, request: params}}
      end
    end
  end

  # The CLI writes and prunes the folder: a symlink on the way there would take both out
  # of the project.
  defp inside(project, id) do
    case Clay.SafePath.resolve(project.dir, Path.join(@out, id)) do
      {:ok, _} -> :ok
      :error -> {:error, "#{id}'s preview folder leads out of the project."}
    end
  end

  defp start_job(project, req, opts, waiter, ref) do
    timeout = opts[:timeout] || to_timeout(minute: 2)

    Jobs.start(Project.key(project), @kind, fn update ->
      send(waiter, {ref, {:started, self()}})
      result = generate(project, req, opts, waiter, update, timeout)
      send(waiter, {ref, {:done, result}})
      update.(dismissed: true)

      case result do
        {:ok, %{"ok" => true}} -> {:ok, "Generated the cut"}
        {:ok, %{"refusal" => %{"text" => text}}} -> {:ok, text}
        {:ok, _} -> {:ok, "Generated"}
        {:error, :cancelled} -> {:ok, "Cancelled"}
        {:error, msg} -> {:error, msg}
      end
    end)
  end

  # A waiter already gone when the job starts (Cancel while it queued) cancels it at once,
  # and Python never runs. Its :DOWN can lag its exit, so it is asked directly.
  defp generate(project, req, opts, waiter, update, timeout) do
    watch = Process.monitor(waiter)

    try do
      if Process.alive?(waiter),
        do: cli(project, req, opts, watch, update, timeout),
        else: {:error, :cancelled}
    after
      Process.demonitor(watch, [:flush])
    end
  end

  # The CLI runs in a task, so the waiter going can stop it; the task's port closing stops
  # Python.
  defp cli(project, req, opts, watch, update, timeout) do
    update.(stage: stage("seam"), fraction: 0.0)
    {:ok, out_dir} = Clay.Projects.safe_path(project, req["out_dir"])
    req = Map.put(req, "out_dir", out_dir)
    spec = Path.join(req["out_dir"], ".request-#{System.unique_integer([:positive])}.json")
    File.mkdir_p!(req["out_dir"])
    attempt = Run.cut_attempt(project)
    deadline = System.monotonic_time(:millisecond) + timeout

    on_event = fn
      %{"event" => "progress", "stage" => s} = e ->
        update.(stage: stage(s), fraction: e["fraction"])

      _ ->
        :ok
    end

    %Task{ref: task_ref} =
      task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        with {:ok, plan} <-
               Run.plan(project, %{
                 "plugin" => "curve_split",
                 "inputs" => %{"object" => req["object_id"]},
                 "params" => req["params"],
                 "plan" => true
               }),
             {:ok, capture} <-
               Run.capture_cut(project, plan,
                 attempt: attempt,
                 deadline: deadline,
                 printer: opts[:printer],
                 fit: opts[:fit]
               ),
             true <-
               System.monotonic_time(:millisecond) < deadline ||
                 {:error, "Cut capture exhausted the preview deadline."} do
          manifest = plan.m

          request =
            put_in(
              capture.request,
              ["context", "cut_candidate", "remaining_ms"],
              max(0, deadline - System.monotonic_time(:millisecond))
            )

          entry = Path.join(manifest["dir"], manifest["runtime"]["entry"])
          sdk = Path.join(Runner.sdk_dir(), "clay_plugin.py")

          producer = %{
            "request" => request,
            "entry" => entry,
            "entry_sha256" => Runs.sha256(entry),
            "manifest_sha256" => manifest["sha256"],
            "sdk" => sdk,
            "sdk_sha256" => Runs.sha256(sdk)
          }

          File.write!(spec, Jason.encode!(Map.put(req, "producer", producer)))

          Cli.py(["curve-split", "--spec", spec],
            on_event: on_event,
            timeout: max(1, deadline - System.monotonic_time(:millisecond)),
            env: Runner.env()
          )
        end
      end)

    try do
      receive do
        {^task_ref, result} ->
          Process.demonitor(task_ref, [:flush])
          done(result)

        {:DOWN, ^task_ref, :process, _pid, reason} ->
          {:error, "Generating stopped: #{inspect(reason)}"}

        {:DOWN, ^watch, :process, _pid, _reason} ->
          Task.shutdown(task, :brutal_kill)
          {:error, :cancelled}
      end
    after
      File.rm(spec)
      File.rm_rf(attempt)
    end
  end

  defp done({:ok, %{"event" => "done"} = done}),
    do: {:ok, Map.drop(done, ["event", "elapsed_s"])}

  defp done({:error, msg}) do
    if is_binary(msg) and
         String.match?(msg, ~r/not a closed solid|Error\.NotManifold|NotManifold/i) do
      {:error, Clay.CurveSplit.flat_piece_error()}
    else
      clean = if is_binary(msg), do: String.replace_prefix(msg, "ValueError: ", ""), else: msg
      {:error, "Couldn't find the cut: #{clean}"}
    end
  end

  # Once the job has started its process is watched; a queue that never gets to it is given
  # up on after a minute, and the job then finds its waiter gone.
  defp await(ref) do
    receive do
      {^ref, {:started, pid}} ->
        monitor = Process.monitor(pid)

        receive do
          {^ref, {:done, result}} ->
            Process.demonitor(monitor, [:flush])
            result

          {:DOWN, ^monitor, :process, _pid, reason} ->
            {:error, "Generating stopped: #{inspect(reason)}"}
        end
    after
      to_timeout(minute: 1) -> {:error, "Generating didn't start"}
    end
  end

  @doc "Whether part `id`'s render is still the STL `preview` was made from."
  @spec current?(Project.t(), String.t(), map()) :: boolean()
  def current?(%Project{} = project, id, %{result: %{"sha256" => sha}}) when is_binary(sha) do
    case File.read(Assembly.stl_path(project, id)) do
      {:ok, stl} -> Base.encode16(:crypto.hash(:sha256, stl), case: :lower) == sha
      {:error, _} -> false
    end
  end

  def current?(_project, _id, _preview), do: false

  @doc """
  The URL of a preview folder on the project's file route, ending in "/":
  the viewer adds `piece.bin`, `caps.bin` and `field.bin`. Its name is the
  key, so a changed preview is a new URL.
  """
  @spec base_url(Project.t(), Path.t()) :: String.t() | nil
  def base_url(%Project{} = project, abs_dir) when is_binary(abs_dir) do
    with {:ok, rel} <- Clay.Projects.relative_path(project, abs_dir) do
      path =
        rel
        |> String.split("/")
        |> Enum.map_join("/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))

      "/files/#{Project.key(project)}/#{path}/"
    else
      _ -> nil
    end
  end

  def base_url(_project, _dir), do: nil
end
