defmodule Clay.Export.PrintJob do
  @moduledoc """
  One cancellable print chain per parent and source/scope/printer selection.
  Oban owns admission and durable progress. This coordinator joins requests,
  retains only the latest successor and serializes publication with cancellation.
  Runtime callbacks never replay after a restart.
  """
  use GenServer
  alias Clay.{Export, Jobs, Project}

  @timeout to_timeout(minute: 35)

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def start(project, opts \\ []) do
    case GenServer.call(__MODULE__, {:request, project, opts}, @timeout) do
      {:join, id} ->
        GenServer.call(__MODULE__, {:ready, id}, @timeout)
        id

      {:new, id} ->
        try do
          Jobs.start(
            Project.screen_key(project),
            "export",
            fn update ->
              case GenServer.call(__MODULE__, {:execute, id, update}, @timeout) do
                {:ok, report} -> {:ok, Export.summary(report)}
                error -> error
              end
            end,
            id: id,
            queue: :exports
          )

          GenServer.call(__MODULE__, {:registered, id})
          id
        catch
          kind, reason ->
            GenServer.call(__MODULE__, {:failed, id})
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
    end
  end

  def run(project, opts \\ []), do: await(start(project, opts))
  def await(id), do: GenServer.call(__MODULE__, {:await, id}, @timeout)

  @doc false
  def source(id), do: GenServer.call(__MODULE__, {:source, id})

  def cancel(project, id) do
    with :ok <- GenServer.call(__MODULE__, {:cancel, Project.screen_key(project), id}, @timeout) do
      await(id)
      :ok
    end
  end

  def invalidate(project),
    do: GenServer.call(__MODULE__, {:invalidate, Project.key(project)}, @timeout)

  # Hashing and the small-file digest cache live here, never on a LiveView heap.
  def input_hash(project, objects, printer),
    do: GenServer.call(__MODULE__, {:hash, project, objects, printer}, @timeout)

  @doc false
  def command(port) do
    if owner = command_owner() do
      {server, id} = owner
      {:os_pid, pid} = Port.info(port, :os_pid)
      GenServer.call(server, {:command, id, pid})
    end

    :ok
  end

  defp command_owner do
    Process.get(:clay_print_job) ||
      Enum.find_value(Process.get(:"$callers", []), fn pid ->
        case Process.info(pid, :dictionary) do
          {:dictionary, entries} -> Keyword.get(entries, :clay_print_job)
          _ -> nil
        end
      end)
  end

  @doc false
  def staging(path) do
    if owner = Process.get(:clay_print_job) do
      {server, id} = owner
      GenServer.call(server, {:staging, id, path})
    end

    :ok
  end

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, %{jobs: %{}, groups: %{}, tasks: %{}, executors: %{}}}
  end

  @impl true
  def handle_call({:source, id}, _from, state) do
    source =
      case state.jobs[id] do
        nil -> nil
        job -> job.opts[:source] || "main"
      end

    {:reply, source, state}
  end

  def handle_call({:hash, project, objects, printer}, _from, state),
    do: {:reply, Export.compute_input_hash(project, objects, printer), state}

  def handle_call({:request, project, opts}, _from, state) do
    state = prune(state)
    opts = Keyword.put(opts, :printer, opts[:printer] || Clay.Settings.default_printer(project))
    opts = if opts[:objects], do: Keyword.update!(opts, :objects, &Enum.sort/1), else: opts

    group =
      {Project.screen_key(project), Project.key(project), opts[:printer], opts[:objects],
       scope(opts)}

    plan = plan(project, opts)
    ids = Map.get(state.groups, group, [])

    existing =
      Enum.find(ids, fn id -> state.jobs[id].plan == plan and not state.jobs[id].cancelled end)

    if existing do
      {:reply, {:join, existing}, state}
    else
      state = Enum.reduce(ids, state, &stop(&2, &1))
      id = Ecto.UUID.generate()

      job = %{
        id: id,
        project: project,
        opts: opts,
        group: group,
        plan: plan,
        cancelled: false,
        task: nil,
        ports: [],
        executor: nil,
        executor_ref: nil,
        waiters: [],
        result: nil,
        ready: false,
        registrations: [],
        staging: nil
      }

      state = put_in(state.jobs[id], job)
      state = put_in(state.groups[group], Enum.filter(ids, &state.jobs[&1].task) ++ [id])
      {:reply, {:new, id}, state}
    end
  end

  def handle_call({:ready, id}, from, state) do
    if is_nil(state.jobs[id]) or state.jobs[id].ready,
      do: {:reply, :ok, state},
      else: {:noreply, update_in(state.jobs[id].registrations, &[from | &1])}
  end

  def handle_call({:registered, id}, _from, state) when not is_map_key(state.jobs, id),
    do: {:reply, :ok, state}

  def handle_call({:registered, id}, _from, state) do
    Enum.each(state.jobs[id].registrations, &GenServer.reply(&1, :ok))
    state = put_in(state.jobs[id].ready, true)

    if state.jobs[id].cancelled do
      Jobs.update(id,
        status: :error,
        stage: "cancelled",
        message: "Print job cancelled. Retry the requested scope."
      )
    end

    {:reply, :ok, put_in(state.jobs[id].registrations, [])}
  end

  def handle_call({:staging, id, path}, _from, state),
    do: {:reply, :ok, put_in(state.jobs[id].staging, path)}

  def handle_call({:execute, id, update}, from, state) do
    case state.jobs[id] do
      %{cancelled: false, result: nil} ->
        ref = Process.monitor(elem(from, 0))
        state = put_in(state.jobs[id].executor, {from, update})
        state = put_in(state.jobs[id].executor_ref, ref)
        state = put_in(state.executors[ref], id)
        {:noreply, launch(state, id)}

      _ ->
        {:reply, {:error, "Print job cancelled or interrupted. Retry the requested scope."},
         state}
    end
  end

  def handle_call({:await, id}, from, state) do
    case state.jobs[id] do
      nil -> {:reply, {:error, "Print job interrupted. Retry the requested scope."}, state}
      %{result: nil} -> {:noreply, update_in(state.jobs[id].waiters, &[from | &1])}
      %{result: result} -> {:reply, result, state}
    end
  end

  def handle_call({:command, id, pid}, _from, state) do
    {:reply, :ok, update_in(state.jobs[id].ports, &[pid | &1])}
  end

  def handle_call({:publish, id, publish}, _from, state) do
    job = state.jobs[id]

    if not job.cancelled do
      plan_changed? = job.plan != plan(job.project, job.opts)

      result =
        case publish.() do
          {:ok, report} when plan_changed? -> {:ok, Map.put(report, "stale", true)}
          other -> other
        end

      {:reply, result, state}
    else
      {:reply, {:error, "Print job cancelled. Retry the requested scope."}, state}
    end
  end

  def handle_call({:cancel, parent, id}, _from, state) do
    case state.jobs[id] do
      %{project: project} ->
        if Project.screen_key(project) == parent,
          do: {:reply, :ok, stop(state, id)},
          else: {:reply, {:error, :unknown}, state}

      _ ->
        {:reply, {:error, :unknown}, state}
    end
  end

  def handle_call({:invalidate, source}, _from, state) do
    ids =
      for {id, job} <- state.jobs,
          Project.key(job.project) == source and is_nil(job.result),
          do: id

    {:reply, :ok, Enum.reduce(ids, state, &stop(&2, &1))}
  end

  def handle_call({:failed, id}, _from, state) when not is_map_key(state.jobs, id),
    do: {:reply, :ok, state}

  def handle_call({:failed, id}, _from, state) do
    state = stop(state, id)
    Enum.each(state.jobs[id].registrations, &GenServer.reply(&1, :ok))
    state = put_in(state.jobs[id].ready, true)
    {:reply, :ok, put_in(state.jobs[id].registrations, [])}
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case state.tasks[ref] do
      nil ->
        {:noreply, state}

      id ->
        Process.demonitor(ref, [:flush])

        if result == :cleanup_pending,
          do: {:noreply, cleanup(state, id)},
          else: {:noreply, finish(state, id, result)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    cond do
      id = state.tasks[ref] -> {:noreply, cleanup(state, id)}
      id = state.executors[ref] -> {:noreply, stop(state, id)}
      true -> {:noreply, state}
    end
  end

  def handle_info({:interrupted, id}, state) do
    if state.jobs[id], do: {:noreply, stop(state, id)}, else: {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  defp launch(state, id) do
    job = state.jobs[id]

    busy =
      Enum.any?(Map.get(state.groups, job.group, []), fn other ->
        state.jobs[other].task != nil
      end)

    if job.executor && not job.cancelled && not busy do
      {_from, update} = job.executor
      server = self()

      task =
        Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
          Process.link(server)
          Process.put(:clay_print_job, {server, id})

          progress = fn stage, fraction ->
            update.(stage: stage, fraction: fraction)
            if job.opts[:on_progress], do: job.opts[:on_progress].(stage, fraction)
          end

          publish = fn fun -> GenServer.call(server, {:publish, id, fun}, @timeout) end

          opts = Keyword.merge(job.opts, on_progress: progress, publish: publish, job_id: id)

          if predecessor = job.opts[:predecessor],
            do: Export.again(job.project, predecessor, opts),
            else: Export.run(job.project, opts)
        end)

      state |> put_in([:jobs, id, :task], task) |> put_in([:tasks, task.ref], id)
    else
      state
    end
  end

  defp stop(state, id) do
    job = state.jobs[id]

    if job.result || job.cancelled do
      state
    else
      state = put_in(state.jobs[id].cancelled, true)

      if job.task do
        Process.exit(job.task.pid, :kill)
        state
      else
        finish(state, id, {:error, "Print job cancelled. Retry the requested scope."})
      end
    end
  end

  # A dead BEAM task closes its ports. Wait for their supervisors to reap the
  # entire OS groups before admitting the latest successor.
  defp cleanup(state, id) do
    job = state.jobs[id]
    old_ref = job.task.ref

    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        result =
          case Clay.Process.await_exit(job.ports, to_timeout(second: 10)) do
            :ok ->
              {:error, "Print job cancelled or interrupted. Retry the requested scope."}

            {:error, _} ->
              :cleanup_pending
          end

        if result != :cleanup_pending and job.staging, do: File.rm_rf(job.staging)
        result
      end)

    state = %{state | tasks: Map.delete(state.tasks, old_ref)}
    state |> put_in([:jobs, id, :task], task) |> put_in([:tasks, task.ref], id)
  end

  defp finish(state, id, result) do
    job = state.jobs[id]

    result =
      if job.cancelled,
        do: {:error, "Print job cancelled. Retry the requested scope."},
        else: result

    Enum.each(job.waiters, &GenServer.reply(&1, result))
    if job.executor, do: GenServer.reply(elem(job.executor, 0), result)

    if job.cancelled and job.ready,
      do: Jobs.update(id, status: :error, stage: "cancelled", message: elem(result, 1))

    if job.executor_ref, do: Process.demonitor(job.executor_ref, [:flush])
    state = %{state | executors: Map.delete(state.executors, job.executor_ref)}
    if job.task, do: Process.demonitor(job.task.ref, [:flush])
    tasks = if job.task, do: Map.delete(state.tasks, job.task.ref), else: state.tasks
    state = %{state | tasks: tasks}

    state =
      put_in(state.jobs[id], %{
        job
        | result: result,
          task: nil,
          executor: nil,
          executor_ref: nil,
          waiters: [],
          ports: []
      })

    remaining = Enum.reject(Map.get(state.groups, job.group, []), &(&1 == id))
    state = put_in(state.groups[job.group], remaining)
    Enum.reduce(remaining, state, &launch(&2, &1))
  end

  defp prune(state) do
    completed = for {id, job} <- state.jobs, job.ready and job.result != nil, do: id
    drop = Enum.take(completed, max(length(completed) - 64, 0))
    %{state | jobs: Map.drop(state.jobs, drop)}
  end

  defp scope(opts) do
    case opts[:replacement] do
      nil ->
        if opts[:predecessor],
          do: {:package, opts[:predecessor]},
          else: {:source, opts[:source] || "main"}

      stored ->
        {:replacement, stored.object.id}
    end
  end

  defp plan(project, opts) do
    # Source hashes are needed before rendering: an edited SCAD file can still
    # have yesterday's rendered STL. Output digests belong to publication checks.
    source =
      case Export.source(project, opts[:source]) do
        {:ok, target, _} -> target
        _ -> project
      end

    {Clay.History.fingerprint(source), File.read(Clay.Plates.custom_path(source)),
     opts[:slice] != false, opts[:without_extras] == true, opts[:predecessor], scope(opts),
     Clay.Settings.printer(project, opts[:printer]), Application.get_env(:clay, :bambu_cli),
     Application.get_env(:clay, :bambu_profiles_root), Application.get_env(:clay, :bambu_version)}
  end
end
