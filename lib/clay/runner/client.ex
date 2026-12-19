defmodule Clay.Runner.Client do
  @moduledoc "Worker channel client with a disk outbox and replay after gateway reconnect."
  use GenServer

  alias Clay.Runner.{Outbox, Payload, Protocol}

  @events ~w(progress chat artifact fit_claim fit_claim_refused checkpoint turn_completed stopped command_ack)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Queues an event on disk. The owner receives runner_event_ack only after the database commits."
  def emit(client, kind, payload),
    do: GenServer.call(client, {:emit, kind, payload}, to_timeout(minute: 1))

  @doc "Acknowledges a completed command. Command effects must tolerate replay until this event commits."
  def acknowledge(client, seq), do: emit(client, "command_ack", %{"command_seq" => seq})

  def reconnect(client), do: GenServer.cast(client, :reconnect)

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    path = Keyword.fetch!(opts, :outbox_path)
    uri = URI.parse(Keyword.fetch!(opts, :url))
    unless uri.scheme == "wss", do: raise("Runner URL must use wss")

    state = %{
      uri: uri,
      token: Keyword.fetch!(opts, :capability),
      owner: Keyword.get(opts, :owner),
      path: path,
      outbox: Outbox.load(path, session_id),
      topic: "runner:" <> session_id,
      transport_opts: Keyword.get(opts, :transport_opts, []),
      conn: nil,
      ws: nil,
      ws_ref: nil,
      status: nil,
      headers: [],
      join_ref: nil,
      event_ref: nil,
      event_sent_seq: nil,
      event_sent_at: nil,
      counter: 0,
      ready?: false,
      delivered: MapSet.new(),
      seen_at: now(),
      ping_at: now(),
      retry: to_timeout(second: 1),
      retry_timer: nil
    }

    send(self(), :connect)
    Process.send_after(self(), :tick, to_timeout(second: 1))
    {:ok, state}
  end

  @impl GenServer
  def handle_call({:emit, kind, payload}, _from, state)
      when kind in @events and is_map(payload) do
    case Payload.encode(kind, payload) do
      {:ok, _body} ->
        seq = state.outbox["next_seq"]
        event = %{"seq" => seq, "kind" => kind, "payload" => payload}

        outbox =
          state.outbox
          |> Map.put("next_seq", seq + 1)
          |> Map.update!("pending", &(&1 ++ [event]))

        outbox = Outbox.save(state.path, outbox)
        {:reply, {:ok, seq}, flush(%{state | outbox: outbox})}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:emit, _, _}, _from, state), do: {:reply, {:error, :invalid_event}, state}

  @impl GenServer
  def handle_cast(:reconnect, state), do: {:noreply, disconnect(state)}

  @impl GenServer
  def handle_info(:connect, %{conn: conn} = state) when not is_nil(conn),
    do: {:noreply, state}

  def handle_info(:connect, state) do
    if state.retry_timer, do: Process.cancel_timer(state.retry_timer)
    uri = state.uri
    query = URI.encode_query(%{"vsn" => "2.0.0", "capability" => state.token})
    path = (uri.path || "/runner/websocket") <> "?" <> query
    transport_opts = Keyword.put_new(state.transport_opts, :timeout, to_timeout(second: 2))
    opts = [protocols: [:http1], transport_opts: transport_opts]

    case Mint.HTTP.connect(:https, uri.host, uri.port || 444, opts) do
      {:ok, conn} ->
        case Mint.WebSocket.upgrade(:wss, conn, path, []) do
          {:ok, conn, ref} ->
            {:noreply, %{state | conn: conn, ws_ref: ref, seen_at: now(), retry_timer: nil}}

          {:error, conn, _} ->
            {:noreply, disconnect(%{state | conn: conn})}
        end

      {:error, _} ->
        {:noreply, disconnect(state)}
    end
  end

  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, to_timeout(second: 1))

    state =
      cond do
        state.conn && now() - state.seen_at > to_timeout(second: 30) ->
          disconnect(state)

        state.event_ref && now() - state.event_sent_at > to_timeout(second: 30) ->
          disconnect(state)

        state.ready? && now() - state.ping_at > to_timeout(second: 10) ->
          {ref, state} = next_ref(state)
          send_json(%{state | ping_at: now()}, [nil, ref, "phoenix", "heartbeat", %{}])

        true ->
          state
      end

    {:noreply, state}
  end

  def handle_info(message, %{conn: nil} = state) when is_tuple(message), do: {:noreply, state}

  def handle_info(message, state) do
    case Mint.WebSocket.stream(state.conn, message) do
      {:ok, conn, responses} ->
        state = %{state | conn: conn, seen_at: now()}
        {:noreply, Enum.reduce(responses, state, &response/2)}

      {:error, conn, _, _} ->
        {:noreply, disconnect(%{state | conn: conn})}

      :unknown ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    if state.conn, do: Mint.HTTP.close(state.conn)
    :ok
  end

  @impl GenServer
  def format_status(%{state: state} = status) do
    %{status | state: %{state | token: "[FILTERED]", conn: nil, ws: nil}}
  end

  defp response({:status, _, status}, state), do: %{state | status: status}
  defp response({:headers, _, headers}, state), do: %{state | headers: headers}

  defp response({:done, ref}, %{ws_ref: ref} = state) do
    case Mint.WebSocket.new(state.conn, ref, state.status, state.headers) do
      {:ok, conn, ws} ->
        {join_ref, state} = next_ref(%{state | conn: conn, ws: ws})

        send_json(%{state | join_ref: join_ref}, [
          join_ref,
          join_ref,
          state.topic,
          "phx_join",
          %{"event_ack" => state.outbox["event_ack"]}
        ])

      {:error, conn, _} ->
        disconnect(%{state | conn: conn})
    end
  end

  defp response({:data, _, data}, %{ws: ws} = state) when not is_nil(ws) do
    case Mint.WebSocket.decode(ws, data) do
      {:ok, ws, frames} -> Enum.reduce(frames, %{state | ws: ws}, &frame/2)
      {:error, ws, _} -> disconnect(%{state | ws: ws})
    end
  end

  defp response(_, state), do: state

  defp frame({:text, json}, state) do
    case Jason.decode(json) do
      {:ok, [join, ref, topic, "phx_reply", %{"status" => "ok", "response" => reply}]}
      when join == state.join_ref and ref == state.join_ref and topic == state.topic ->
        ack = reply["event_ack"]

        if Protocol.resume(reply) == :ok and ack >= state.outbox["event_ack"] and
             ack < state.outbox["next_seq"] do
          state = acknowledge_events(%{state | ready?: true, retry: to_timeout(second: 1)}, ack)
          notify(state, {:runner_ready, self(), reply})
          flush(state)
        else
          notify(state, {:runner_error, self(), :outbox_lost})
          disconnect(state)
        end

      {:ok, [join, ref, topic, "phx_reply", %{"status" => "ok", "response" => reply}]}
      when join == state.join_ref and ref == state.event_ref and topic == state.topic and
             not is_nil(state.event_ref) ->
        case Outbox.acknowledge(state.outbox, reply, state.event_sent_seq) do
          {:ok, outbox} ->
            outbox = Outbox.save(state.path, outbox)
            notify(state, {:runner_event_ack, self(), outbox["event_ack"]})

            flush(%{
              state
              | outbox: outbox,
                event_ref: nil,
                event_sent_seq: nil,
                event_sent_at: nil
            })

          {:error, reason} ->
            notify(state, {:runner_error, self(), reason})
            disconnect(state)
        end

      {:ok, [_, _, topic, "command", command]} when topic == state.topic and is_map(command) ->
        seq = command["seq"]

        cond do
          Protocol.command(command) != :ok ->
            disconnect(state)

          MapSet.member?(state.delivered, seq) ->
            state

          true ->
            notify(state, {:runner_command, self(), command})
            %{state | delivered: MapSet.put(state.delivered, seq)}
        end

      {:ok, [_, _, _, event, _]} when event in ["phx_error", "phx_close"] ->
        disconnect(state)

      {:ok, [_, _, _, "phx_reply", %{"status" => "error", "response" => error}]} ->
        notify(state, {:runner_error, self(), error})
        disconnect(state)

      _ ->
        state
    end
  end

  defp frame({:ping, data}, state), do: send_frame(state, {:pong, data})
  defp frame({:close, _, _}, state), do: disconnect(state)
  defp frame({:error, _}, state), do: disconnect(state)
  defp frame(_, state), do: state

  defp acknowledge_events(state, ack) do
    outbox =
      state.outbox
      |> Map.put("event_ack", ack)
      |> Map.update!("pending", &Enum.reject(&1, fn event -> event["seq"] <= ack end))

    outbox = Outbox.save(state.path, outbox)
    notify(state, {:runner_event_ack, self(), ack})
    %{state | outbox: outbox}
  end

  defp flush(%{ready?: true, event_ref: nil, outbox: %{"pending" => [event | _]}} = state) do
    {ref, state} = next_ref(state)

    send_json(%{state | event_ref: ref, event_sent_seq: event["seq"], event_sent_at: now()}, [
      state.join_ref,
      ref,
      state.topic,
      "event",
      event
    ])
  end

  defp flush(state), do: state

  defp send_json(state, payload), do: send_frame(state, {:text, Jason.encode!(payload)})

  defp send_frame(state, frame) do
    with {:ok, ws, data} <- Mint.WebSocket.encode(state.ws, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ws_ref, data) do
      %{state | ws: ws, conn: conn}
    else
      _ -> disconnect(state)
    end
  end

  defp disconnect(state) do
    if state.conn, do: Mint.HTTP.close(state.conn)
    if state.retry_timer, do: Process.cancel_timer(state.retry_timer)
    notify(state, {:runner_disconnected, self()})
    timer = Process.send_after(self(), :connect, state.retry)

    %{
      state
      | conn: nil,
        ws: nil,
        ws_ref: nil,
        status: nil,
        headers: [],
        ready?: false,
        join_ref: nil,
        event_ref: nil,
        event_sent_seq: nil,
        event_sent_at: nil,
        retry_timer: timer,
        retry: min(state.retry * 2, to_timeout(second: 10))
    }
  end

  defp notify(%{owner: owner}, message) when is_pid(owner), do: send(owner, message)
  defp notify(state, message), do: Phoenix.PubSub.broadcast(Clay.PubSub, state.topic, message)

  defp next_ref(state),
    do: {Integer.to_string(state.counter + 1), %{state | counter: state.counter + 1}}

  defp now, do: System.monotonic_time(:millisecond)
end
