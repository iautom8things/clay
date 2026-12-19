defmodule Clay.Gateway.Drain do
  @moduledoc "Tracks settlement and screening owners independently of the Streams manager."
  use GenServer, restart: :temporary

  def start_link(opts), do: GenServer.start_link(__MODULE__, nil, opts)

  def open(server \\ __MODULE__), do: call(server, {:open, self()})
  def settled(lease, server \\ __MODULE__), do: call(server, {:settled, lease})
  def resume(server \\ __MODULE__), do: call(server, :resume)
  def status(server \\ __MODULE__), do: call(server, :status)

  def own(pid, capability, reservation),
    do: call(__MODULE__, {:own, pid, capability, reservation})

  def finished(lease, result), do: call(__MODULE__, {:finished, lease, result})

  def drain(timeout \\ to_timeout(minute: 10), server \\ __MODULE__) do
    call(server, {:drain, timeout}, :infinity)
  end

  defp call(server, message, timeout \\ to_timeout(second: 5)) do
    GenServer.call(server, message, timeout)
  catch
    :exit, _ -> {:error, :recovery_required}
  end

  @impl GenServer
  def init(_), do: {:ok, %{streams: %{}, owners: %{}, draining: false, waiter: nil}}

  @impl GenServer
  def handle_call({:open, pid}, _from, %{draining: false} = state) do
    lease = Process.monitor(pid)
    {:reply, {:ok, lease}, %{state | streams: Map.put(state.streams, lease, :active)}}
  end

  def handle_call({:open, _}, _from, state), do: {:reply, {:error, :draining}, state}

  def handle_call({:own, pid, capability, reservation}, _from, %{draining: false} = state) do
    lease = Process.monitor(pid)
    owner = %{pid: pid, capability: capability, reservation: reservation, outcome: :active}
    {:reply, {:ok, lease}, %{state | owners: Map.put(state.owners, lease, owner)}}
  end

  def handle_call({:own, _, _, _}, _from, state), do: {:reply, {:error, :draining}, state}

  def handle_call({:finished, lease, result}, {pid, _}, state) do
    case state.owners[lease] do
      %{pid: ^pid} = owner ->
        Process.demonitor(lease, [:flush])

        owners =
          if result == :ok,
            do: Map.delete(state.owners, lease),
            else: Map.put(state.owners, lease, %{owner | outcome: result})

        {:reply, :ok, %{state | owners: owners} |> complete()}

      _ ->
        {:reply, {:error, :unknown_stream}, state}
    end
  end

  def handle_call({:settled, lease}, _from, state) do
    if Map.has_key?(state.streams, lease) do
      Process.demonitor(lease, [:flush])
      state = %{state | streams: Map.delete(state.streams, lease)} |> complete()
      {:reply, :ok, state}
    else
      {:reply, {:error, :unknown_stream}, state}
    end
  end

  def handle_call({:drain, _}, _from, %{waiter: waiter} = state) when waiter != nil,
    do: {:reply, {:error, :already_draining}, state}

  def handle_call({:drain, timeout}, from, state) do
    token = make_ref()
    timer = Process.send_after(self(), {:drain_timeout, token}, timeout)
    {:noreply, %{state | draining: true, waiter: {from, timer, token}} |> complete()}
  end

  def handle_call(:resume, _from, %{waiter: nil} = state) do
    if failed?(state),
      do: {:reply, {:error, :settlement_failed}, state},
      else: {:reply, :ok, %{state | draining: false}}
  end

  def handle_call(:resume, _from, state), do: {:reply, {:error, :already_draining}, state}

  def handle_call(:status, _from, state) do
    {:reply, Map.take(state, [:draining, :streams, :owners]), state}
  end

  @impl GenServer
  def handle_info({:DOWN, lease, :process, _pid, reason}, state) do
    # An owner exit is not proof that the ledger committed settlement.
    streams =
      if Map.has_key?(state.streams, lease),
        do: Map.put(state.streams, lease, :unsettled),
        else: state.streams

    owners =
      case state.owners[lease] do
        nil -> state.owners
        owner -> Map.put(state.owners, lease, %{owner | outcome: {:error, {:owner_exit, reason}}})
      end

    {:noreply, %{state | streams: streams, owners: owners} |> complete()}
  end

  def handle_info({:drain_timeout, token}, %{waiter: {from, _, token}} = state) do
    GenServer.reply(from, {:error, :unsettled_streams})
    {:noreply, %{state | waiter: nil, draining: false}}
  end

  def handle_info({:drain_timeout, _}, state), do: {:noreply, state}

  defp complete(%{waiter: {from, timer, _token}} = state) do
    result =
      cond do
        failed?(state) -> {:error, :settlement_failed}
        map_size(state.streams) == 0 and map_size(state.owners) == 0 -> :ok
        true -> nil
      end

    if result do
      Process.cancel_timer(timer)
      GenServer.reply(from, result)
      %{state | waiter: nil}
    else
      state
    end
  end

  defp complete(state), do: state

  defp failed?(state), do: Enum.any?(state.owners, fn {_, owner} -> owner.outcome != :active end)
end
