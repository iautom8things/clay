defmodule Clay.Downloads.Preparation do
  @moduledoc "Admission before file reads, held until the preparation worker exits."

  use GenServer

  @max_bytes 300_000_001
  @max_jobs 4

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def run(tenant, bytes, fun, server \\ __MODULE__, mode \\ :download) do
    callers = [self() | Process.get(:"$callers", [])]
    GenServer.call(server, {:run, tenant, bytes, fun, callers, mode}, :infinity)
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       jobs: %{},
       pending: [],
       max_bytes: Keyword.get(opts, :max_bytes, @max_bytes),
       max_jobs: Keyword.get(opts, :max_jobs, @max_jobs),
       max_fetch_jobs: Keyword.get(opts, :max_fetch_jobs, 8),
       max_fetch_per_tenant: Keyword.get(opts, :max_fetch_per_tenant, 4),
       max_pending: Keyword.get(opts, :max_pending, 64),
       timeout: Keyword.get(opts, :timeout, to_timeout(minute: 2))
     }}
  end

  @impl GenServer
  def handle_call({:run, tenant, bytes, fun, callers, mode}, from, state) do
    job = %{tenant: tenant, bytes: bytes, fun: fun, callers: callers, from: from, mode: mode}

    cond do
      bytes <= 0 or bytes > state.max_bytes ->
        {:reply, {:error, :busy}, state}

      admissible?(state, job) ->
        {:noreply, start_job(state, track(job, state.timeout))}

      mode == :fetch and length(state.pending) < state.max_pending ->
        {:noreply, %{state | pending: state.pending ++ [track(job, state.timeout)]}}

      true ->
        {:reply, {:error, :busy}, state}
    end
  end

  defp admissible?(state, job) do
    jobs = Map.values(state.jobs)
    used = Enum.sum(Enum.map(jobs, & &1.bytes))
    same_mode = Enum.filter(jobs, &(&1.mode == job.mode))

    {max_jobs, per_tenant} =
      case job.mode do
        :download -> {state.max_jobs, 1}
        :fetch -> {state.max_fetch_jobs, state.max_fetch_per_tenant}
      end

    used + job.bytes <= state.max_bytes and length(same_mode) < max_jobs and
      Enum.count(same_mode, &(&1.tenant == job.tenant)) < per_tenant
  end

  defp track(job, timeout) do
    id = make_ref()

    Map.merge(job, %{
      id: id,
      caller: Process.monitor(elem(job.from, 0)),
      timer: Process.send_after(self(), {:timeout, id}, timeout),
      result: {:error, :preparation_failed}
    })
  end

  defp start_job(state, job) do
    task =
      Task.Supervisor.async(Clay.TaskSup, fn ->
        Process.put(:"$callers", job.callers)
        job.fun.()
      end)

    job = job |> Map.drop([:fun, :callers]) |> Map.put(:task, task)
    %{state | jobs: Map.put(state.jobs, task.ref, job)}
  end

  defp dispatch(state) do
    case Enum.find_index(state.pending, &admissible?(state, &1)) do
      nil ->
        state

      index ->
        {job, pending} = List.pop_at(state.pending, index)
        state |> Map.put(:pending, pending) |> start_job(job) |> dispatch()
    end
  end

  defp release(job) do
    Process.cancel_timer(job.timer)
    Process.demonitor(job.caller, [:flush])
  end

  @impl GenServer
  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.fetch(state.jobs, ref) do
      {:ok, job} -> {:noreply, %{state | jobs: Map.put(state.jobs, ref, %{job | result: result})}}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.jobs, ref) do
      {nil, _} ->
        for job <- Map.values(state.jobs),
            job.caller == ref,
            do: Process.exit(job.task.pid, :kill)

        {cancelled, pending} = Enum.split_with(state.pending, &(&1.caller == ref))
        Enum.each(cancelled, &release/1)
        {:noreply, %{state | pending: pending}}

      {job, jobs} ->
        release(job)
        GenServer.reply(job.from, job.result)
        {:noreply, dispatch(%{state | jobs: jobs})}
    end
  end

  def handle_info({:timeout, id}, state) do
    for job <- Map.values(state.jobs), job.id == id, do: Process.exit(job.task.pid, :kill)
    {expired, pending} = Enum.split_with(state.pending, &(&1.id == id))

    for job <- expired do
      release(job)
      GenServer.reply(job.from, job.result)
    end

    {:noreply, %{state | pending: pending}}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    for job <- Map.values(state.jobs), do: Process.exit(job.task.pid, :kill)
    :ok
  end
end
