defmodule Clay.AgentProbe do
  @moduledoc false
  use GenServer

  # Options: `slug`, `owner` (gets each message as {:agent_request, text, images}),
  # and `decline`, what an answer or a declined template offer gets (default `:ok`).
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts,
      name: {:via, Registry, {Clay.AgentRegistry, Keyword.fetch!(opts, :slug)}}
    )
  end

  @impl GenServer
  def init(opts),
    do: {:ok, %{owner: Keyword.fetch!(opts, :owner), decline: Keyword.get(opts, :decline, :ok)}}

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, :idle, state}

  def handle_call({:message, text, images}, _from, state) do
    send(state.owner, {:agent_request, text, images})
    {:reply, :ok, state}
  end

  def handle_call({:decline_template, _offer_id}, _from, state),
    do: {:reply, state.decline, state}

  def handle_call({:answer, _text, _repick}, _from, state), do: {:reply, state.decline, state}
end
