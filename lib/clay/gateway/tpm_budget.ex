defmodule Clay.Gateway.TPMBudget do
  @moduledoc "Shares a rolling-minute token budget across gateway sessions in FIFO order."
  use GenServer

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Waits until the full conservative input and maximum output allowance fits."
  def acquire(tokens, server \\ __MODULE__) when is_integer(tokens) and tokens > 0,
    do: call(server, {:acquire, tokens}, :infinity)

  @doc "Checks that the grant still belongs to the live budget before dispatch."
  def valid?({server, ref}), do: call(server, {:valid?, ref}) == true

  @doc "Retains capacity for a full minute after dispatch finishes or fails."
  def complete({server, ref}), do: call(server, {:complete, ref})

  @doc """
  Takes `owner` out of the queue: its waiting `acquire/1`, or one that arrives
  later, returns `{:error, :cancelled}` with nothing charged. A grant it holds
  or has held stays.
  """
  def withdraw(owner, server \\ __MODULE__), do: GenServer.cast(server, {:withdraw, owner})

  @doc """
  Whether `owner` waits for the budget or has yet to ask: false once a grant or
  a withdraw has answered it, a withdraw waits for its `acquire/1`, or it was
  running when the budget restarted and has not asked since.
  """
  def queued?(owner, server \\ __MODULE__), do: call(server, {:queued?, owner}) == true

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def check(tokens, server \\ __MODULE__), do: call(server, {:check, tokens})

  defp call(server, message, timeout \\ to_timeout(second: 5)) do
    GenServer.call(server, message, timeout)
  catch
    :exit, _ -> {:error, :budget_unavailable}
  end

  @impl GenServer
  def init(opts) do
    limit =
      Keyword.get_lazy(opts, :limit, fn ->
        Application.get_env(:clay, :gateway_tpm_budget, 1_000_000)
      end)

    window = Keyword.get(opts, :window, to_timeout(minute: 1))
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)

    delay =
      Keyword.get(opts, :startup_delay, Application.get_env(:clay, :gateway_tpm_startup_delay, 0))

    if is_integer(limit) and limit > 0 and is_integer(window) and window > 0 do
      supervisor =
        GenServer.whereis(Keyword.get(opts, :stream_supervisor, Clay.Gateway.StreamSupervisor))

      recovery = recovery_monitors(supervisor, MapSet.new())
      blocked? = delay > 0 or map_size(recovery) > 0

      {:ok,
       %{
         limit: limit,
         window: window,
         used: if(blocked?, do: limit, else: 0),
         charges:
           if(delay > 0 and map_size(recovery) == 0,
             do: :queue.from_list([{clock.() + delay, limit}]),
             else: :queue.new()
           ),
         recovery: recovery,
         recovery_delay: max(delay, window),
         stream_supervisor: supervisor,
         waiting: :queue.new(),
         grants: %{},
         withdrawn: %{},
         answered: %{},
         timer: nil,
         clock: clock
       }}
    else
      {:stop, :invalid_tpm_budget}
    end
  end

  @impl GenServer
  def handle_call({:valid?, ref}, _from, state),
    do: {:reply, Map.has_key?(state.grants, ref), state}

  def handle_call({:complete, ref}, _from, state),
    do: {:reply, :ok, dispatch(finish(state, ref))}

  def handle_call({:check, tokens}, _from, state) do
    result = if tokens <= state.limit, do: :ok, else: {:error, :request_exceeds_tpm_budget}
    {:reply, result, state}
  end

  def handle_call({:acquire, _tokens}, {pid, _}, state) when is_map_key(state.withdrawn, pid) do
    {monitor, withdrawn} = Map.pop(state.withdrawn, pid)
    state = %{state | withdrawn: withdrawn, answered: Map.put(state.answered, pid, monitor)}
    {:reply, {:error, :cancelled}, state |> recovered(pid) |> dispatch()}
  end

  def handle_call({:acquire, tokens}, _from, state) when tokens > state.limit,
    do: {:reply, {:error, :request_exceeds_tpm_budget}, state}

  def handle_call({:acquire, tokens}, {pid, _} = from, state) do
    waiter = %{from: from, tokens: tokens, monitor: Process.monitor(pid)}
    state = %{state | waiting: :queue.in(waiter, state.waiting)}
    state = state |> recovered(pid) |> dispatch()

    if not :queue.is_empty(state.waiting) do
      :telemetry.execute(
        [:clay, :gateway, :tpm, :queued],
        %{tokens: tokens, queued: :queue.len(state.waiting)},
        %{owner: pid}
      )
    end

    {:noreply, state}
  end

  # An owner that outlived the previous budget without asking this one was
  # answered by it: granted, or refused when it exited.
  def handle_call({:queued?, owner}, _from, state) do
    answered? =
      is_map_key(state.answered, owner) or is_map_key(state.withdrawn, owner) or
        Enum.any?(state.recovery, fn {_ref, pid} -> pid == owner end)

    {:reply, not answered?, state}
  end

  def handle_call(:status, _from, state) do
    state = dispatch(state)
    {:reply, %{limit: state.limit, used: state.used, queued: :queue.len(state.waiting)}, state}
  end

  # An owner a grant or an earlier withdraw has answered keeps that answer.
  @impl GenServer
  def handle_cast({:withdraw, owner}, state) when is_map_key(state.answered, owner),
    do: {:noreply, state}

  # The cut and the owner's own acquire come from different processes, so the
  # withdraw may arrive first. The owner is then remembered until it acquires
  # or exits.
  def handle_cast({:withdraw, owner}, state) do
    case Enum.split_with(:queue.to_list(state.waiting), &match?(%{from: {^owner, _}}, &1)) do
      {[], _waiting} ->
        withdrawn = Map.put_new_lazy(state.withdrawn, owner, fn -> Process.monitor(owner) end)
        {:noreply, %{state | withdrawn: withdrawn}}

      {withdrawn, waiting} ->
        answered =
          for waiter <- withdrawn, into: state.answered do
            GenServer.reply(waiter.from, {:error, :cancelled})
            {owner, waiter.monitor}
          end

        {:noreply, dispatch(%{state | waiting: :queue.from_list(waiting), answered: answered})}
    end
  end

  @impl GenServer
  def handle_info(:wake, state), do: {:noreply, dispatch(%{state | timer: nil})}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    waiting = :queue.filter(fn waiter -> waiter.monitor != ref end, state.waiting)
    withdrawn = Map.delete(state.withdrawn, pid)
    answered = Map.delete(state.answered, pid)

    state =
      %{state | waiting: waiting, withdrawn: withdrawn, answered: answered}
      |> recover(ref)
      |> finish(ref)
      |> dispatch()

    {:noreply, state}
  end

  defp recovery_monitors(nil, _known), do: %{}

  defp recovery_monitors(supervisor, known) do
    supervisor
    |> Task.Supervisor.children()
    |> Enum.reject(&MapSet.member?(known, &1))
    |> Map.new(fn owner -> {Process.monitor(owner), owner} end)
  end

  # Owners this budget queues or has answered are accounted for. While it
  # recovers it grants nothing, so those it has answered were withdrawn.
  defp known_owners(state) do
    state.waiting
    |> :queue.to_list()
    |> MapSet.new(fn %{from: {owner, _}} -> owner end)
    |> MapSet.union(MapSet.new(Map.keys(state.answered)))
  end

  # An owner that survived a restart stops blocking the budget once it asks.
  defp recovered(state, owner) do
    case Enum.find(state.recovery, fn {_ref, pid} -> pid == owner end) do
      nil ->
        state

      {ref, _} ->
        Process.demonitor(ref, [:flush])
        recover(state, ref)
    end
  end

  defp recover(state, ref) do
    case Map.pop(state.recovery, ref) do
      {nil, _} ->
        state

      {_owner, recovery} when map_size(recovery) == 0 ->
        recovery = recovery_monitors(state.stream_supervisor, known_owners(state))

        if map_size(recovery) == 0 do
          expires = state.clock.() + state.recovery_delay
          charges = :queue.in({expires, state.limit}, state.charges)
          :telemetry.execute([:clay, :gateway, :tpm, :recovered], %{}, %{})
          %{state | recovery: recovery, charges: charges}
        else
          %{state | recovery: recovery}
        end

      {_owner, recovery} ->
        %{state | recovery: recovery}
    end
  end

  defp finish(state, ref) do
    case Map.pop(state.grants, ref) do
      {nil, _} ->
        state

      {tokens, grants} ->
        charges = :queue.in({state.clock.() + state.window, tokens}, state.charges)
        %{state | grants: grants, charges: charges}
    end
  end

  defp dispatch(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    now = state.clock.()
    state = state |> Map.put(:timer, nil) |> expire(now) |> grant()

    case {:queue.is_empty(state.waiting), :queue.peek(state.charges)} do
      {false, {:value, {expires, _tokens}}} ->
        %{state | timer: Process.send_after(self(), :wake, max(expires - now, 1))}

      _ ->
        state
    end
  end

  defp expire(state, now) do
    case :queue.out(state.charges) do
      {{:value, {expires, tokens}}, charges} when expires <= now ->
        expire(%{state | charges: charges, used: state.used - tokens}, now)

      _ ->
        state
    end
  end

  defp grant(state) do
    case :queue.out(state.waiting) do
      {{:value, %{from: {owner, _}} = waiter}, waiting}
      when state.used + waiter.tokens <= state.limit ->
        GenServer.reply(waiter.from, {:ok, {self(), waiter.monitor}})
        grants = Map.put(state.grants, waiter.monitor, waiter.tokens)
        answered = Map.put(state.answered, owner, waiter.monitor)

        grant(%{
          state
          | waiting: waiting,
            grants: grants,
            answered: answered,
            used: state.used + waiter.tokens
        })

      _ ->
        state
    end
  end
end
