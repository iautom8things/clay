defmodule Clay.Proposals.Queue do
  @moduledoc "Admission for eight proposal turns. Waiting agents keep their ordinary message queues."
  use GenServer
  require Logger

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def admit(project) do
    cond do
      Clay.Proposals.picking?(project) -> false
      project.parent_id -> GenServer.call(__MODULE__, {:admit, project.id}, to_timeout(minute: 1))
      true -> true
    end
  end

  def retire(ids), do: GenServer.call(__MODULE__, {:retire, ids}, to_timeout(minute: 1))
  def finish_retiring(ids), do: GenServer.cast(__MODULE__, {:retired, ids})

  def watch_pick(pid, id), do: GenServer.call(__MODULE__, {:watch_pick, pid, id})

  def release(id), do: GenServer.cast(__MODULE__, {:release, id})

  def render(project, contender?),
    do: GenServer.call(__MODULE__, {:render, project, contender?}, :infinity)

  def render_done(token), do: GenServer.call(__MODULE__, {:render_done, token})
  def render_state, do: GenServer.call(__MODULE__, :render_state)
  def copied(project, generation), do: GenServer.cast(__MODULE__, {:copied, project, generation})

  @doc "Total concurrent draft/proposal render slots (scaled to cores in owner mode, 3 in hosted)."
  def render_slots do
    Application.get_env(:clay, :render_slots) ||
      if Clay.Hosted.owner_mode?(),
        do: max(System.schedulers_online() - 2, 4),
        else: 3
  end

  @doc "Max render slots held by proposal contenders at once (leaves 1 for ordinary projects)."
  def contender_render_slots do
    Application.get_env(:clay, :contender_render_slots) ||
      if Clay.Hosted.owner_mode?(),
        do: max(render_slots() - 1, 2),
        else: 2
  end

  @impl GenServer
  def init(_) do
    :ets.new(Clay.Proposals.Readiness, [:named_table, :public, read_concurrency: true])

    if Application.get_env(:clay, :proposal_recovery, true),
      do: Process.send_after(self(), :sweep, to_timeout(hour: 1))

    {:ok,
     %{
       running: %{},
       waiting: [],
       retiring: MapSet.new(),
       picks: %{},
       renders: [],
       render_waiting: [],
       copy_checks: %{}
     }}
  end

  @impl GenServer
  def handle_call({:admit, id}, {pid, _}, state) do
    cond do
      MapSet.member?(state.retiring, id) ->
        {:reply, {:error, :expired}, state}

      Map.has_key?(state.running, id) ->
        {:reply, true, state}

      map_size(state.running) < 8 ->
        ref = Process.monitor(pid)
        {:reply, true, %{state | running: Map.put(state.running, id, {pid, ref})}}

      Enum.any?(state.waiting, fn {other, _, _} -> other == id end) ->
        {:reply, false, state}

      true ->
        ref = Process.monitor(pid)
        {:reply, false, %{state | waiting: state.waiting ++ [{id, pid, ref}]}}
    end
  end

  def handle_call({:render, project, contender?}, {pid, _} = from, state) do
    token = Process.monitor(pid)
    timer = Process.send_after(self(), {:render_timeout, token}, to_timeout(minute: 10))
    warning = Process.send_after(self(), {:render_warning, token}, to_timeout(second: 60))

    entry = %{
      token: token,
      from: from,
      project: project,
      contender?: contender?,
      timer: timer,
      warning: warning
    }

    state = %{state | render_waiting: state.render_waiting ++ [entry]} |> promote_renders()
    {:noreply, state}
  end

  def handle_call({:render_done, token}, _from, state),
    do: {:reply, :ok, drop_render(state, token)}

  def handle_call(:render_state, _from, state),
    do: {:reply, render_positions(state), state}

  def handle_call({:watch_pick, pid, id}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :ok, %{state | picks: Map.put(state.picks, ref, id)}}
  end

  def handle_call({:retire, ids}, _from, state) do
    active? =
      Enum.any?(ids, fn id ->
        Map.has_key?(state.running, id) or Enum.any?(state.waiting, &(elem(&1, 0) == id))
      end)

    if active?,
      do: {:reply, :busy, state},
      else: {:reply, :ok, %{state | retiring: MapSet.union(state.retiring, MapSet.new(ids))}}
  end

  @impl GenServer
  def handle_cast({:copied, project, generation}, state) do
    if previous = state.copy_checks[project.id], do: Process.cancel_timer(previous)
    timer = Process.send_after(self(), {:copy_check, project, generation}, 300)
    {:noreply, put_in(state.copy_checks[project.id], timer)}
  end

  def handle_cast({:release, id}, state), do: {:noreply, release_slot(state, id)}

  def handle_cast({:retired, ids}, state),
    do: {:noreply, %{state | retiring: MapSet.difference(state.retiring, MapSet.new(ids))}}

  @impl GenServer
  def handle_info({:copy_check, project, generation}, state) do
    Task.Supervisor.start_child(Clay.TaskSup, fn ->
      Clay.Proposals.check_copy(project, generation)
    end)

    {:noreply, %{state | copy_checks: Map.delete(state.copy_checks, project.id)}}
  end

  def handle_info({:render_timeout, token}, state) do
    if entry = Enum.find(state.render_waiting, &(&1.token == token)) do
      GenServer.reply(entry.from, {:error, :timeout})
      {:noreply, drop_render(state, token)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:render_warning, token}, state) do
    if Enum.any?(state.render_waiting, &(&1.token == token)),
      do: Logger.warning("A draft call waited over 60 seconds for a render slot.")

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    if id = state.picks[ref] do
      Task.Supervisor.start_child(Clay.TaskSup, fn -> Clay.Proposals.recover_pick(id) end)
    end

    state = %{state | picks: Map.delete(state.picks, ref)} |> drop_render(ref)
    ids = for {id, {_, monitor}} <- state.running, monitor == ref, do: id
    ids = ids ++ for {id, _, monitor} <- state.waiting, monitor == ref, do: id

    for id <- ids do
      Task.Supervisor.start_child(Clay.TaskSup, fn ->
        Logger.warning("Proposal agent stopped: #{inspect(reason)}")

        Clay.Proposals.interrupted(
          id,
          "The agent stopped before it finished. Open the proposal to continue."
        )
      end)
    end

    {:noreply, Enum.reduce(ids, state, &release_slot(&2, &1))}
  end

  def handle_info(:sweep, state) do
    Task.Supervisor.start_child(Clay.TaskSup, &Clay.Proposals.sweep/0)
    Process.send_after(self(), :sweep, to_timeout(hour: 1))
    {:noreply, state}
  end

  defp release_slot(state, id) do
    if entry = state.running[id], do: Process.demonitor(elem(entry, 1), [:flush])
    for {other, _, ref} <- state.waiting, other == id, do: Process.demonitor(ref, [:flush])

    state = %{
      state
      | running: Map.delete(state.running, id),
        waiting: Enum.reject(state.waiting, &(elem(&1, 0) == id))
    }

    promote(state)
  end

  defp promote(%{waiting: [{id, pid, ref} | rest]} = state) when map_size(state.running) < 8 do
    GenServer.cast(pid, :proposal_ready)
    promote(%{state | waiting: rest, running: Map.put(state.running, id, {pid, ref})})
  end

  defp promote(state), do: state

  defp promote_renders(state) do
    total = render_slots()
    contender_cap = contender_render_slots()
    contenders = Enum.count(state.renders, & &1.contender?)
    next = Enum.find(state.render_waiting, &(not &1.contender? or contenders < contender_cap))

    if length(state.renders) < total and next do
      Process.cancel_timer(next.timer)
      Process.cancel_timer(next.warning)
      GenServer.reply(next.from, {:ok, next.token})

      %{
        state
        | renders: state.renders ++ [next],
          render_waiting: Enum.reject(state.render_waiting, &(&1.token == next.token))
      }
      |> promote_renders()
    else
      for row <- render_positions(state), row.project do
        Clay.Proposals.progress(row.project, :render, Map.drop(row, [:project]))
      end

      state
    end
  end

  defp render_positions(state) do
    Enum.map(state.renders, &%{project: &1.project, state: :running, position: nil}) ++
      (state.render_waiting
       |> Enum.with_index(1)
       |> Enum.map(fn {entry, position} ->
         %{project: entry.project, state: :waiting, position: position}
       end))
  end

  defp drop_render(state, token) do
    entries = state.renders ++ state.render_waiting

    for entry <- entries, entry.token == token do
      Process.demonitor(token, [:flush])
      Process.cancel_timer(entry.timer)
      Process.cancel_timer(entry.warning)
      if entry.project, do: Clay.Proposals.progress(entry.project, :render, nil)
    end

    %{
      state
      | renders: Enum.reject(state.renders, &(&1.token == token)),
        render_waiting: Enum.reject(state.render_waiting, &(&1.token == token))
    }
    |> promote_renders()
  end
end
