defmodule Clay.Gateway.BootstrapAdmission do
  @moduledoc "Bounds unauthenticated bootstrap traffic before it can acquire a database connection."
  use GenServer, restart: :temporary

  alias Clay.Sessions.Session

  @period to_timeout(minute: 1)
  @peer_capacity 12
  @global_capacity 60

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def admit(peer, server \\ __MODULE__) do
    with {:ok, ip} <- Session.normalize_ip(peer), do: GenServer.call(server, {:admit, ip})
  catch
    :exit, _ -> {:error, :overloaded}
  end

  def release(lease, server \\ __MODULE__),
    do: GenServer.cast(server, {:release, lease, self()})

  @impl GenServer
  def init(opts) do
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    Process.send_after(self(), :sweep, @period)

    {:ok,
     %{
       clock: clock,
       peers: %{},
       max_peers: Keyword.get(opts, :max_peers, 1024),
       global: {@global_capacity * @period, clock.()},
       leases: %{}
     }}
  end

  @impl GenServer
  def handle_call({:admit, ip}, {caller, _}, state) do
    now = state.clock.()

    with true <- map_size(state.leases) == 0,
         true <- Map.has_key?(state.peers, ip) or map_size(state.peers) < state.max_peers,
         {:ok, peer} <- charge(Map.get(state.peers, ip), @peer_capacity, now),
         {:ok, global} <- charge(state.global, @global_capacity, now) do
      lease = Process.monitor(caller)

      {:reply, {:ok, lease},
       %{
         state
         | peers: Map.put(state.peers, ip, peer),
           global: global,
           leases: %{lease => caller}
       }}
    else
      false -> {:reply, {:error, :overloaded}, state}
      error -> {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_cast({:release, lease, caller}, state) do
    if state.leases[lease] == caller do
      Process.demonitor(lease, [:flush])
      {:noreply, %{state | leases: Map.delete(state.leases, lease)}}
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, lease, :process, _caller, _reason}, state),
    do: {:noreply, %{state | leases: Map.delete(state.leases, lease)}}

  def handle_info(:sweep, state) do
    cutoff = state.clock.() - to_timeout(minute: 2)
    Process.send_after(self(), :sweep, @period)
    {:noreply, %{state | peers: Map.reject(state.peers, fn {_, {_, last}} -> last <= cutoff end)}}
  end

  defp charge(nil, capacity, now), do: charge({capacity * @period, now}, capacity, now)

  defp charge({tokens, last}, capacity, now) do
    tokens = min(capacity * @period, tokens + max(now - last, 0) * capacity)

    if tokens >= @period,
      do: {:ok, {tokens - @period, now}},
      else: {:error, :rate_limited}
  end
end
