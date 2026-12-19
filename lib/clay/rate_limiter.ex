defmodule Clay.RateLimiter do
  @moduledoc "Atomic per-account and per-IP token buckets for the single control-plane node."
  use GenServer

  # Each window is a token bucket: `capacity` requests, refilled over `period`.
  @policies %{
    auth: [account: {5, to_timeout(minute: 1)}, ip: {20, to_timeout(minute: 1)}],
    email_links: [account: {5, to_timeout(minute: 1)}],
    login_emails: [account: {10, to_timeout(hour: 1)}, account: {20, to_timeout(day: 1)}],
    exports: [account: {3, to_timeout(hour: 1)}],
    uploads: [account: {20, to_timeout(minute: 1)}, ip: {60, to_timeout(minute: 1)}],
    turns: [account: {6, to_timeout(minute: 1)}, ip: {30, to_timeout(minute: 1)}],
    checkout: [account: {3, to_timeout(minute: 5)}, ip: {10, to_timeout(minute: 5)}]
  }
  @sweep to_timeout(minute: 1)
  @max_buckets 100_000
  @ip_actions ~w(auth uploads turns checkout)a

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def check(action, account, ip, server \\ __MODULE__) when action in @ip_actions do
    identities = [{:ip, ip_identity(ip)}] ++ if(account, do: [{:account, account}], else: [])
    check_buckets(action, identities, server)
  end

  def check_ip(action, ip, server \\ __MODULE__) when action in @ip_actions,
    do: check_buckets(action, [{:ip, ip_identity(ip)}], server)

  def check_account(action, account, server \\ __MODULE__) when is_map_key(@policies, action),
    do: check_buckets(action, if(account, do: [{:account, account}], else: []), server)

  # One IPv6 subscriber usually holds a whole /64, so the /64 shares a bucket.
  defp ip_identity({a, b, c, d, _, _, _, _}), do: {a, b, c, d, 0, 0, 0, 0}
  defp ip_identity(nil), do: :unknown
  defp ip_identity(ip), do: ip

  defp check_buckets(action, identities, server) do
    GenServer.call(server, {:check, action, identities}, to_timeout(second: 5))
  catch
    :exit, _ -> {:error, {:rate_limited, 60}}
  end

  @impl GenServer
  def init(opts) do
    schedule_sweep()

    {:ok,
     %{
       buckets: %{},
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
       max_buckets: Keyword.get(opts, :max_buckets, @max_buckets)
     }}
  end

  # Buckets are grouped by action and the key cap applies per action, so a
  # flood of one action's keys cannot lock every other action out.
  @impl GenServer
  def handle_call({:check, action, identities}, _from, state) do
    now = state.clock.()
    existing = Map.get(state.buckets, action, %{})

    buckets =
      for {kind, identity} <- identities,
          {^kind, {capacity, period} = window} <- Map.fetch!(@policies, action) do
        key = {kind, window, identity}
        {tokens, last} = Map.get(existing, key, {capacity * period, now})
        {key, refill(tokens, last, now, capacity, period), capacity, period}
      end

    retry =
      Enum.reduce(buckets, 0, fn {_, tokens, capacity, period}, retry ->
        if tokens < period,
          do: max(retry, div(period - tokens + capacity * 1000 - 1, capacity * 1000)),
          else: retry
      end)

    new_count = Enum.count(buckets, fn {key, _, _, _} -> not Map.has_key?(existing, key) end)

    cond do
      retry > 0 ->
        {:reply, {:error, {:rate_limited, retry}}, state}

      map_size(existing) + new_count > state.max_buckets ->
        {:reply, {:error, {:rate_limited, 60}}, state}

      true ->
        updated =
          Enum.reduce(buckets, existing, fn {key, tokens, _, period}, acc ->
            Map.put(acc, key, {tokens - period, now})
          end)

        {:reply, :ok, %{state | buckets: Map.put(state.buckets, action, updated)}}
    end
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    now = state.clock.()

    buckets =
      for {action, keys} <- state.buckets,
          keys = Map.reject(keys, &full?(&1, now)),
          keys != %{},
          into: %{},
          do: {action, keys}

    schedule_sweep()
    {:noreply, %{state | buckets: buckets}}
  end

  # A refilled bucket behaves exactly like a missing one, so it can go.
  defp full?({{_kind, {capacity, period}, _identity}, {tokens, last}}, now),
    do: refill(tokens, last, now, capacity, period) == capacity * period

  defp refill(tokens, last, now, capacity, period),
    do: min(capacity * period, tokens + max(now - last, 0) * capacity)

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep)
end
