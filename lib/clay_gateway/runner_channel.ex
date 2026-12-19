defmodule ClayGateway.RunnerChannel do
  use Phoenix.Channel

  alias Clay.{Gateway.RunnerAuth, Runner}
  alias Clay.Gateway.Repo
  alias Clay.Runner.{Payload, Protocol}

  @impl Phoenix.Channel
  def join(topic, message, socket) do
    result =
      if Clay.Gateway.Streams.accepting?() do
        join_runner(topic, message, socket)
      else
        {:error, %{reason: "draining"}}
      end

    if match?({:error, _}, result), do: Clay.Observability.rejection(elem(result, 1).reason)
    result
  end

  defp join_runner("runner:" <> session_id, %{"event_ack" => ack} = message, socket)
       when is_integer(ack) and ack >= 0 and map_size(message) == 1 do
    with true <- session_id == socket.assigns.session["session_id"],
         :ok <- Protocol.join(message),
         {:ok, state} <- RunnerAuth.verify(socket.assigns.token, socket.assigns.peer),
         true <- ack <= state["event_seq"] do
      Runner.subscribe(session_id)
      send(self(), :replay)
      Process.send_after(self(), :poll, to_timeout(second: 5))

      {:ok, %{"event_ack" => state["event_seq"], "command_ack" => state["command_ack"]},
       assign(socket, :sent_seq, state["command_ack"])}
    else
      _ -> {:error, %{reason: "invalid_resume"}}
    end
  end

  defp join_runner(_, _, _), do: {:error, %{reason: "invalid_join"}}

  @impl Phoenix.Channel
  def handle_in(event, message, socket) do
    result =
      with :ok <- Clay.Gateway.Limits.check(socket.assigns.session["session_id"], :event) do
        append_event(event, message, socket)
      else
        {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
      end

    case result do
      {:reply, {:error, %{reason: reason}}, _} -> Clay.Observability.rejection(reason)
      _ -> :ok
    end

    result
  end

  defp append_event(
         "event",
         %{"seq" => seq, "kind" => kind, "payload" => payload} = message,
         socket
       ) do
    with :ok <- Protocol.event(message),
         {:ok, body} <- Payload.encode(kind, payload),
         :ok <-
           Clay.Gateway.Limits.event(socket.assigns.session["session_id"], byte_size(body), kind),
         {:ok, state} <- RunnerAuth.verify(socket.assigns.token, socket.assigns.peer),
         {:ok, ack} <- Runner.append(Repo, state["session_id"], seq, kind, payload) do
      send(self(), :replay)
      {:reply, {:ok, %{event_ack: ack}}, socket}
    else
      {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  defp append_event(_, _, socket), do: {:reply, {:error, %{reason: "invalid_message"}}, socket}

  @impl Phoenix.Channel
  def handle_info({:runner_wakeup, "worker_commands"}, socket), do: handle_info(:replay, socket)

  def handle_info({:runner_wakeup, "worker_events"}, socket), do: {:noreply, socket}

  def handle_info(:poll, socket) do
    Process.send_after(self(), :poll, to_timeout(second: 5))
    handle_info(:replay, socket)
  end

  def handle_info(:replay, socket) do
    with {:ok, state} <- RunnerAuth.verify(socket.assigns.token, socket.assigns.peer),
         {:ok, commands} <- Runner.commands(Repo, state["session_id"], socket.assigns.sent_seq) do
      for command <- commands, do: push(socket, "command", command)
      seq = Enum.reduce(commands, socket.assigns.sent_seq, fn command, _ -> command["seq"] end)
      if commands != [], do: send(self(), :replay)
      {:noreply, assign(socket, :sent_seq, seq)}
    else
      {:error, :unauthorized} -> {:stop, :normal, socket}
      {:error, _} -> {:noreply, socket}
    end
  end
end
