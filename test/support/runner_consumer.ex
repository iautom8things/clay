defmodule Clay.Test.RunnerConsumer do
  @moduledoc false
  use GenServer

  alias Clay.{Repo, Runner}
  alias Ecto.Adapters.SQL.Sandbox

  def start_link(session_id), do: GenServer.start_link(__MODULE__, session_id)

  def await(consumer, cursor, wakeups),
    do: GenServer.call(consumer, {:await, cursor, wakeups}, to_timeout(second: 10))

  def drain(consumer), do: GenServer.call(consumer, :drain, to_timeout(second: 10))

  @impl GenServer
  def init(session_id) do
    :ok = Runner.subscribe(session_id)
    {:ok, %{session_id: session_id, cursor: 0, consumed: 0, wakeups: 0, waiter: nil}}
  end

  @impl GenServer
  def handle_call({:await, cursor, wakeups}, from, state) do
    if state.cursor >= cursor and state.wakeups >= wakeups do
      {:reply, summary(state), state}
    else
      {:noreply, %{state | waiter: {from, cursor, wakeups}}}
    end
  end

  def handle_call(:drain, _from, state) do
    state = replay(state)
    {:reply, summary(state), state}
  end

  @impl GenServer
  def handle_info({:runner_wakeup, "worker_events"}, state) do
    state = replay(%{state | wakeups: state.wakeups + 1})

    case state.waiter do
      {from, cursor, wakeups} when state.cursor >= cursor and state.wakeups >= wakeups ->
        GenServer.reply(from, summary(state))
        {:noreply, %{state | waiter: nil}}

      _ ->
        {:noreply, state}
    end
  end

  defp replay(state) do
    Sandbox.unboxed_run(Repo, fn -> read_pages(state) end)
  end

  defp read_pages(state) do
    {:ok, page} = Runner.events(state.session_id, state.cursor)

    case page do
      [] ->
        state

      _ ->
        read_pages(%{
          state
          | cursor: List.last(page)["seq"],
            consumed: state.consumed + length(page)
        })
    end
  end

  defp summary(state), do: Map.take(state, [:cursor, :consumed, :wakeups])
end
