defmodule Clay.RuntimeRecovery do
  @moduledoc false
  use GenServer
  require Logger

  @ready_names [__MODULE__]

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def reset do
    Enum.each(@ready_names, &status(&1, :ready))
  end

  def pending? do
    Enum.any?(@ready_names, fn name ->
      :persistent_term.get({__MODULE__, name}, :ready) == :pending
    end)
  end

  def await(timeout \\ to_timeout(second: 30)) do
    for name <- @ready_names, pid = Process.whereis(name) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc] -> :ok
        {:DOWN, ^ref, :process, ^pid, _reason} -> raise "Runtime recovery failed"
      after
        timeout ->
          Process.demonitor(ref, [:flush])
          raise "Runtime recovery timed out"
      end
    end

    if pending?(), do: raise("Runtime recovery failed"), else: :ok
  end

  def recoveries(booted_at) do
    steps = [
      {Clay.Jobs, :recover, [booted_at]},
      {Clay.Sandbox.Launcher, :recover, []},
      {Clay.FitClaims.PhotoJob, :recover, [booted_at]}
    ]

    steps ++ Clay.Proposals.Recovery.steps(booted_at)
  end

  @impl GenServer
  def init(opts) do
    ready_name = Keyword.get(opts, :name)
    status(ready_name, :pending)

    recoveries =
      Keyword.get_lazy(opts, :recoveries, fn ->
        booted_at = Keyword.fetch!(opts, :booted_at)

        recoveries(booted_at)
      end)

    {:ok,
     %{
       recoveries: recoveries,
       ready_name: ready_name,
       retry_ms: Keyword.get(opts, :retry_ms, to_timeout(second: 5))
     }, {:continue, :recover}}
  end

  @impl GenServer
  def handle_continue(:recover, state), do: recover(state)

  @impl GenServer
  def handle_info(:recover, state), do: recover(state)

  defp recover(%{recoveries: []} = state) do
    status(state.ready_name, :ready)
    {:stop, :normal, state}
  end

  defp recover(%{recoveries: [{module, function, args} | rest]} = state) do
    result =
      try do
        apply(module, function, args)
        :ok
      rescue
        _error in [DBConnection.ConnectionError, Postgrex.Error] -> :retry
      end

    case result do
      :ok ->
        recover(%{state | recoveries: rest})

      :retry ->
        Logger.warning("Runtime recovery #{inspect(module)} waiting for the database")
        Process.send_after(self(), :recover, state.retry_ms)
        {:noreply, state}
    end
  end

  defp status(name, value) when name in @ready_names,
    do: :persistent_term.put({__MODULE__, name}, value)

  defp status(_name, _value), do: :ok
end
