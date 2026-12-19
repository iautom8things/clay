defmodule Clay.Gateway.Limits do
  @moduledoc """
  Bounded token buckets shared across gateway connections, keyed by session
  capability, or by tenant for `:byo_screening` and `:withdraw`.
  """
  use GenServer

  @max_frame_bytes 131_072
  @policies %{
    connect: {12, to_timeout(minute: 1)},
    frame: {120, to_timeout(second: 1)},
    event: {30, to_timeout(second: 1)},
    event_bytes: {262_144, to_timeout(second: 1)},
    artifact: {6, to_timeout(minute: 1)},
    model: {60, to_timeout(minute: 1)},
    byo_screening: {300, to_timeout(hour: 1)},
    withdraw: {60, to_timeout(hour: 1)}
  }

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def message(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_frame_bytes, do: :ok

  def message(_) do
    {:error, :frame_too_large}
  end

  def check(capability, action, server \\ __MODULE__) when is_map_key(@policies, action) do
    charge(capability, action, 1, server)
  end

  def event(capability, bytes, kind, server \\ __MODULE__) do
    with :ok <- charge(capability, :event_bytes, bytes, server) do
      if kind in ~w(artifact fit_claim fit_claim_refused checkpoint),
        do: check(capability, :artifact, server),
        else: :ok
    end
  end

  defp charge(capability, action, cost, server) do
    GenServer.call(server, {:check, capability, action, cost})
  catch
    :exit, _ -> {:error, :rate_limited}
  end

  @impl GenServer
  def init(opts) do
    Process.send_after(self(), :sweep, to_timeout(minute: 1))

    {:ok,
     %{
       buckets: %{},
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
       max_buckets: Keyword.get(opts, :max_buckets, 10_000)
     }}
  end

  @impl GenServer
  def handle_call({:check, capability, action, cost}, _from, state) do
    now = state.clock.()
    {capacity, period} = Map.fetch!(@policies, action)
    key = {capability, action}
    {tokens, last} = Map.get(state.buckets, key, {capacity * period, now})
    tokens = min(capacity * period, tokens + max(now - last, 0) * capacity)

    if tokens >= period * cost and
         (Map.has_key?(state.buckets, key) or map_size(state.buckets) < state.max_buckets) do
      {:reply, :ok,
       %{state | buckets: Map.put(state.buckets, key, {tokens - period * cost, now})}}
    else
      {:reply, {:error, :rate_limited}, state}
    end
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    now = state.clock.()
    Process.send_after(self(), :sweep, to_timeout(minute: 1))

    # Only a refilled bucket may go, or dropping it would hand back a fresh allowance.
    full? = fn {{_, action}, {_, last}} -> now - last >= elem(@policies[action], 1) end
    {:noreply, %{state | buckets: Map.reject(state.buckets, full?)}}
  end
end
