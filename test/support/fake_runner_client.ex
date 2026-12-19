defmodule Clay.Test.FakeRunnerClient do
  @moduledoc """
  Stands in for `Clay.Runner.Client` in driver tests: validates each event as
  the real client does, sends it to the test as `{:event, seq, kind, payload}`
  and acknowledges it to the owner at once. Stops when its owner does.
  """

  use GenServer

  alias Clay.Runner.Payload

  @doc "Starts a client for `opts` (the driver's `start_client/1` options) reporting to `test`."
  def start(opts, test) do
    GenServer.start(__MODULE__, {Keyword.fetch!(opts, :owner), test},
      name: Keyword.fetch!(opts, :name)
    )
  end

  @impl GenServer
  def init({owner, test}) do
    Process.monitor(owner)
    {:ok, %{owner: owner, test: test, seq: 0}}
  end

  @impl GenServer
  def handle_call({:emit, kind, payload}, _from, state) do
    case Payload.encode(kind, payload) do
      {:ok, _body} ->
        seq = state.seq + 1
        send(state.test, {:event, seq, kind, payload})
        send(state.owner, {:runner_event_ack, self(), seq})
        {:reply, {:ok, seq}, %{state | seq: seq}}

      error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}
end
