defmodule Clay.AuthzTracer do
  @moduledoc false
  use GenServer

  def start_link(recipient), do: GenServer.start_link(__MODULE__, recipient)

  @impl GenServer
  def init(recipient), do: {:ok, recipient}

  @impl GenServer
  def handle_info({:trace, _pid, :call, {Clay.Authz, :authorize, args}}, recipient) do
    send(recipient, {:authorization, args})
    {:noreply, recipient}
  end

  def handle_info(_message, recipient), do: {:noreply, recipient}
end
