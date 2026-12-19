defmodule ClayGateway.RunnerLimitsTest do
  # shared: application config session_signing_key is global
  use Clay.GatewayCase, async: false
  @moduletag area: :runner
  alias Clay.Gateway.{Limits, Streams}
  alias ClayGateway.{RunnerChannel, RunnerSocket}

  setup do
    start_supervised!({Limits, clock: fn -> 0 end})
    start_supervised!({Task.Supervisor, name: Clay.Gateway.StreamSupervisor})
    start_supervised!(Streams)
    start_supervised!({Clay.Gateway.Drain, name: Clay.Gateway.Drain})
    start_supervised!(ClayGateway.Endpoint)
    previous = Application.fetch_env(:clay, :session_signing_key)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      case previous do
        {:ok, key} -> Application.put_env(:clay, :session_signing_key, key)
        :error -> Application.delete_env(:clay, :session_signing_key)
      end
    end)

    session =
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Clay.Repo, fn ->
        Clay.RunnerFixtures.session_fixture()
      end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Clay.Repo, fn -> Clay.Repo.delete!(session) end)
    end)

    {:ok, token} = Clay.Sessions.Capability.mint(session)

    handler = "gateway-refusals-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :metric],
      fn _, counts, metadata, owner ->
        if metadata.metric == :gateway_rejections,
          do: send(owner, {:rejection, counts.value, metadata.reason})
      end,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    %{
      params: %{"capability" => token},
      peer: %{peer_data: %{address: {127, 0, 0, 1}}},
      session: session
    }
  end

  test "reconnects with the same signed capability share a limit and draining rejects new connections",
       %{params: params, peer: peer} do
    for _ <- 1..12, do: assert({:ok, _} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer))
    assert :error = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    assert_received {:rejection, 1, :rate_limited}
    assert :ok = Streams.drain()
    assert :error = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    assert_received {:rejection, 1, :draining}
    refute_received {:rejection, _, _}
  end

  test "rate-denied reconnects never query Postgres", %{params: params, peer: peer} do
    queries = observe_queries()

    for _ <- 1..12 do
      assert {:ok, _} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
      assert_receive {^queries, %{query: query}}
      assert query =~ "session_state"
    end

    for _ <- 1..100, do: assert(:error = RunnerSocket.connect(params, %Phoenix.Socket{}, peer))
    refute_received {^queries, _}
  end

  test "oversized messages close before JSON decoding or database work", %{
    params: params,
    peer: peer
  } do
    assert {:ok, socket} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    transport = {%{channels: %{}}, %{socket | serializer: Phoenix.Socket.V2.JSONSerializer}}
    queries = observe_queries()

    assert {:stop, :normal, 1009, ^transport} =
             RunnerSocket.handle_in({String.duplicate("x", 131_073), opcode: :text}, transport)

    refute_received {^queries, _}
    assert_received {:rejection, 1, :frame_too_large}
    refute_received {:rejection, _, _}
  end

  test "draining rejects channel joins", %{params: params, peer: peer} do
    assert {:ok, socket} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    topic = "runner:" <> socket.assigns.session["session_id"]
    assert :ok = Streams.drain()
    assert {:error, %{reason: "draining"}} = RunnerChannel.join(topic, %{}, socket)
    assert_received {:rejection, 1, :draining}
    refute_received {:rejection, _, _}
  end

  test "each denied ingress records one fixed reason and auth polling records none", %{
    params: params,
    peer: peer,
    session: session
  } do
    assert :error =
             RunnerSocket.connect(
               %{"capability" => "invalid private capability"},
               %Phoenix.Socket{},
               peer
             )

    assert :error = RunnerSocket.connect(%{}, %Phoenix.Socket{}, peer)
    assert_received {:rejection, 1, :unauthorized}
    assert_received {:rejection, 1, :unauthorized}
    assert {:ok, socket} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    topic = "runner:" <> session.id
    assert {:error, %{reason: "invalid_join"}} = RunnerChannel.join(topic, %{}, socket)

    assert {:error, %{reason: "invalid_resume"}} =
             RunnerChannel.join(topic, %{"event_ack" => 1}, socket)

    assert {:reply, {:error, %{reason: "invalid_message"}}, ^socket} =
             RunnerChannel.handle_in("unknown", %{}, socket)

    assert {:reply, {:error, %{reason: "invalid_event"}}, ^socket} =
             RunnerChannel.handle_in(
               "event",
               %{"seq" => 1, "kind" => "unsupported", "payload" => %{}},
               socket
             )

    assert {:reply, {:error, %{reason: "invalid_payload"}}, ^socket} =
             RunnerChannel.handle_in(
               "event",
               %{
                 "seq" => 1,
                 "kind" => "progress",
                 "payload" => %{"text" => String.duplicate("\n", 32_763)}
               },
               socket
             )

    assert {:reply, {:error, %{reason: "sequence_gap"}}, ^socket} =
             RunnerChannel.handle_in(
               "event",
               %{"seq" => 2, "kind" => "progress", "payload" => %{}},
               socket
             )

    for reason <- [
          :invalid_join,
          :invalid_resume,
          :invalid_message,
          :invalid_event,
          :invalid_payload,
          :sequence_gap
        ] do
      assert_received {:rejection, 1, ^reason}
    end

    revoked = Phoenix.Socket.assign(socket, :token, "revoked private capability")

    assert {:reply, {:error, %{reason: "unauthorized"}}, ^revoked} =
             RunnerChannel.handle_in(
               "event",
               %{"seq" => 1, "kind" => "progress", "payload" => %{}},
               revoked
             )

    assert_received {:rejection, 1, :unauthorized}
    assert {:stop, :normal, ^revoked} = RunnerChannel.handle_info(:replay, revoked)
    refute_received {:rejection, _, _}
  end

  test "framework channel limits count without reaching channel admission", %{
    params: params,
    peer: peer,
    session: session
  } do
    assert {:ok, socket} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    socket = %{socket | serializer: Phoenix.Socket.V2.JSONSerializer, handler: RunnerSocket}
    transport = {%{channels: %{}, max_channels_per_transport: 0}, socket}
    message = Jason.encode!([nil, "1", "runner:" <> session.id, "phx_join", %{"event_ack" => 0}])

    assert {:reply, :error, {:text, reply}, ^transport} =
             RunnerSocket.handle_in({message, opcode: :text}, transport)

    assert [nil, "1", _, "phx_reply", %{"response" => %{"reason" => "too many channels joined"}}] =
             Jason.decode!(IO.iodata_to_binary(reply))

    assert_received {:rejection, 1, :other}
    refute_received {:rejection, _, _}
  end

  test "pipelined socket floods across a joined reconnect leave the control consumer drained and bounded",
       %{params: params, session: session} do
    consumer = start_supervised!({Clay.Test.RunnerConsumer, session.id})
    bridge = Process.whereis(Clay.Runner.Notifications)
    first = websocket(params)
    topic = "runner:" <> session.id
    join_socket(first, topic, 0)
    payload = %{"text" => String.duplicate("x", 8_000)}
    assert :ok = :gen_tcp.send(first, event_frame(topic, 1, payload))
    assert {1, reply} = recv_frame(first)

    assert [
             "join",
             "1",
             ^topic,
             "phx_reply",
             %{"status" => "ok", "response" => %{"event_ack" => 1}}
           ] = Jason.decode!(reply)

    assert %{cursor: 1, consumed: 1, wakeups: 1} = Clay.Test.RunnerConsumer.await(consumer, 1, 1)
    before = control_memory(consumer)
    bridge_before = control_memory(bridge)

    assert :ok = :gen_tcp.send(first, Enum.map(2..51, &event_frame(topic, &1, payload)))

    replies =
      for _ <- 2..51 do
        assert {1, reply} = recv_frame(first)
        assert ["join", _, ^topic, "phx_reply", result] = Jason.decode!(reply)
        result
      end

    assert for(%{"status" => "ok", "response" => %{"event_ack" => seq}} <- replies, do: seq) ==
             Enum.to_list(2..30)

    assert Enum.count(
             replies,
             &(&1 == %{"status" => "error", "response" => %{"reason" => "rate_limited"}})
           ) == 21

    assert %{cursor: 30, consumed: 30, wakeups: 30} =
             Clay.Test.RunnerConsumer.await(consumer, 30, 30)

    assert :ok = :gen_tcp.close(first)

    reconnected = websocket(params)
    join_socket(reconnected, topic, 30)
    assert :ok = :gen_tcp.send(reconnected, event_frame(topic, 31, payload))
    assert {1, reply} = recv_frame(reconnected)

    assert [
             "join",
             "31",
             ^topic,
             "phx_reply",
             %{"status" => "error", "response" => %{"reason" => "rate_limited"}}
           ] = Jason.decode!(reply)

    assert :ok = :gen_tcp.send(reconnected, List.duplicate(event_frame(topic, 31, payload), 100))
    assert {denied, 1008} = drain_denied_frames(reconnected, topic, 0)
    # Closing the transport can discard channel replies still queued behind the flood.
    assert denied in 0..66

    assert %{cursor: 30, consumed: 30, wakeups: 30} = Clay.Test.RunnerConsumer.drain(consumer)
    after_flood = control_memory(consumer)
    bridge_after = control_memory(bridge)
    assert after_flood.mailbox == 0
    assert bridge_after.mailbox == 0
    assert after_flood.bytes <= before.bytes + 65_536
    assert bridge_after.bytes <= bridge_before.bytes + 65_536

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Clay.Repo, fn ->
      assert {:ok, events} = Clay.Runner.events(session.id)
      assert Enum.map(events, & &1["seq"]) == Enum.to_list(1..30)
    end)
  end

  test "byte budgets reject large events before database work", %{params: params, peer: peer} do
    assert {:ok, socket} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    payload = %{"text" => String.duplicate("x", 65_525)}

    for seq <- 1..4 do
      event = %{"seq" => seq, "kind" => "chat", "payload" => payload}

      assert {:reply, {:ok, %{event_ack: ^seq}}, ^socket} =
               RunnerChannel.handle_in("event", event, socket)
    end

    queries = observe_queries()
    event = %{"seq" => 5, "kind" => "chat", "payload" => payload}

    assert {:reply, {:error, %{reason: "rate_limited"}}, ^socket} =
             RunnerChannel.handle_in("event", event, socket)

    refute_received {^queries, _}
  end

  test "malformed envelopes and joins never reach Postgres", %{
    params: params,
    peer: peer,
    session: session
  } do
    assert {:ok, socket} = RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    queries = observe_queries()
    topic = "runner:" <> session.id

    assert {:error, %{reason: "invalid_join"}} =
             RunnerChannel.join(topic, %{"event_ack" => 0, "extra" => true}, socket)

    for event <- [
          %{"seq" => 1, "kind" => "chat", "payload" => %{"text" => 123}},
          %{"seq" => 1, "kind" => "usage", "payload" => %{"credits" => 0}},
          %{"seq" => 1, "kind" => "turn_completed", "payload" => %{"usage" => %{"credits" => 0}}},
          %{"seq" => 1, "kind" => "chat", "payload" => %{"text" => "hello"}, "extra" => true}
        ] do
      assert {:reply, {:error, %{reason: "invalid_event"}}, ^socket} =
               RunnerChannel.handle_in("event", event, socket)
    end

    refute_received {^queries, _}
  end

  @tag capture_log: true
  test "Bandit rejects oversized fragments before the final fragment arrives", %{params: params} do
    socket = websocket(params)
    payload = heartbeat(2_000)
    <<first::binary-size(1_000), last::binary>> = payload
    assert :ok = :gen_tcp.send(socket, frame(first, false, 1))
    assert :ok = :gen_tcp.send(socket, frame(last, true, 0))
    assert {1, reply} = recv_frame(socket)
    assert [nil, "1", "phoenix", "phx_reply", %{"status" => "ok"}] = Jason.decode!(reply)
    queries = observe_queries()

    fragment = String.duplicate("x", 100_000)
    assert :ok = :gen_tcp.send(socket, frame(fragment, false, 1))
    assert :ok = :gen_tcp.send(socket, frame(fragment, false, 0))
    assert {8, <<1009::16>>} = recv_frame(socket)
    assert_receive {:rejection, 1, :frame_too_large}
    refute_received {:rejection, _, _}
    refute_received {^queries, _}
  end

  @tag capture_log: true
  test "decode exceptions record one protocol refusal and preserve the wire close", %{
    params: params
  } do
    for {payload, opcode} <- [{"invalid JSON", 1}, {"{}", 1}, {"[]", 1}, {<<255>>, 2}] do
      socket = websocket(params)
      queries = observe_queries()
      assert :ok = :gen_tcp.send(socket, frame(payload, true, opcode))
      assert {8, <<1011::16>>} = recv_frame(socket)
      assert_receive {:rejection, 1, :protocol_error}
      refute_received {:rejection, _, _}
      refute_received {^queries, _}
    end
  end

  @tag capture_log: true
  test "Bandit size and protocol failures reach termination before frame dispatch", %{
    params: params
  } do
    for {payload, opcode, code, reason} <- [
          {String.duplicate("x", 131_073), 1, 1009, :frame_too_large},
          {"orphan continuation", 0, 1002, :protocol_error},
          {<<255>>, 1, 1007, :protocol_error}
        ] do
      socket = websocket(params)
      queries = observe_queries()
      assert :ok = :gen_tcp.send(socket, frame(payload, true, opcode))
      assert {8, <<^code::16>>} = recv_frame(socket)
      assert_receive {:rejection, 1, ^reason}
      refute_received {:rejection, _, _}
      refute_received {^queries, _}
    end
  end

  test "heartbeats, unknown topics and malformed joins share a transport budget across reconnects",
       %{
         params: params,
         session: session
       } do
    first = websocket(params)
    second = websocket(params)
    queries = observe_queries()

    for _ <- 1..60 do
      assert :ok = :gen_tcp.send(first, frame(heartbeat(0), true, 1))
      assert {1, reply} = recv_frame(first)
      assert [nil, "1", "phoenix", "phx_reply", %{"status" => "ok"}] = Jason.decode!(reply)
    end

    refute_received {:rejection, _, _}

    for number <- 1..60 do
      {topic, event} =
        if rem(number, 2) == 0,
          do: {"runner:" <> session.id, "phx_join"},
          else: {"unknown", "arbitrary"}

      message = Jason.encode!([nil, "1", topic, event, %{}])
      assert :ok = :gen_tcp.send(second, frame(message, true, 1))
      assert {1, reply} = recv_frame(second)
      assert [nil, "1", ^topic, "phx_reply", %{"status" => "error"}] = Jason.decode!(reply)
    end

    for _ <- 1..30 do
      assert_received {:rejection, 1, :other}
      assert_received {:rejection, 1, :invalid_join}
    end

    refute_received {:rejection, _, _}

    assert :ok = :gen_tcp.send(first, frame(heartbeat(0), true, 1))
    assert {8, <<1008::16>>} = recv_frame(first)
    assert :ok = :gen_tcp.send(second, frame("invalid JSON", true, 1))
    assert {8, <<1008::16>>} = recv_frame(second)
    assert_received {:rejection, 1, :rate_limited}
    assert_received {:rejection, 1, :rate_limited}
    refute_received {:rejection, _, _}
    refute_received {^queries, _}
  end

  defp join_socket(socket, topic, ack) do
    join = Jason.encode!(["join", "join", topic, "phx_join", %{"event_ack" => ack}])
    assert :ok = :gen_tcp.send(socket, frame(join, true, 1))
    assert {1, reply} = recv_frame(socket)

    assert [
             "join",
             "join",
             ^topic,
             "phx_reply",
             %{"status" => "ok", "response" => %{"event_ack" => ^ack}}
           ] = Jason.decode!(reply)
  end

  defp event_frame(topic, seq, payload) do
    event = %{"seq" => seq, "kind" => "chat", "payload" => payload}
    frame(Jason.encode!(["join", to_string(seq), topic, "event", event]), true, 1)
  end

  defp drain_denied_frames(socket, topic, count) do
    case recv_frame(socket) do
      {1, reply} ->
        assert [
                 "join",
                 _,
                 ^topic,
                 "phx_reply",
                 %{"status" => "error", "response" => %{"reason" => "rate_limited"}}
               ] = Jason.decode!(reply)

        drain_denied_frames(socket, topic, count + 1)

      {8, <<code::16>>} ->
        {count, code}
    end
  end

  defp control_memory(pid) do
    :erlang.garbage_collect(pid)
    info = Process.info(pid, [:memory, :binary, :message_queue_len])
    binary_bytes = Enum.sum(for {_reference, size, _references} <- info[:binary], do: size)
    %{bytes: info[:memory] + binary_bytes, mailbox: info[:message_queue_len]}
  end

  defp observe_queries do
    handler = "gateway-queries-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :gateway, :repo, :query],
      fn _, _, metadata, {owner, handler} -> send(owner, {handler, metadata}) end,
      {self(), handler}
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  defp websocket(params) do
    listener =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: ClayGateway.Endpoint,
           ip: {127, 0, 0, 1},
           port: 0,
           websocket_options: Clay.Gates.TLS.production_https()[:websocket_options]},
          id: make_ref()
        )
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(socket) end)
    query = URI.encode_query(Map.put(params, "vsn", "2.0.0"))

    assert :ok =
             :gen_tcp.send(socket, [
               "GET /runner/websocket?#{query} HTTP/1.1\r\n",
               "Host: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n",
               "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
             ])

    assert {:ok, headers} = :gen_tcp.recv(socket, 0, to_timeout(second: 5))
    assert headers =~ "101 Switching Protocols"
    socket
  end

  defp heartbeat(padding),
    do:
      Jason.encode!([
        nil,
        "1",
        "phoenix",
        "heartbeat",
        %{"padding" => String.duplicate("x", padding)}
      ])

  defp frame(bytes, fin, opcode) do
    fin = if fin, do: 1, else: 0
    size = byte_size(bytes)

    header =
      cond do
        size < 126 -> <<fin::1, 0::3, opcode::4, 1::1, size::7>>
        size < 65_536 -> <<fin::1, 0::3, opcode::4, 1::1, 126::7, size::16>>
        true -> <<fin::1, 0::3, opcode::4, 1::1, 127::7, size::64>>
      end

    [header, <<0::32>>, bytes]
  end

  defp recv_frame(socket) do
    assert {:ok, <<1::1, 0::3, opcode::4, 0::1, size::7>>} =
             :gen_tcp.recv(socket, 2, to_timeout(second: 5))

    size =
      case size do
        126 ->
          assert {:ok, <<size::16>>} = :gen_tcp.recv(socket, 2, to_timeout(second: 5))
          size

        127 ->
          assert {:ok, <<size::64>>} = :gen_tcp.recv(socket, 8, to_timeout(second: 5))
          size

        size ->
          size
      end

    assert {:ok, payload} = :gen_tcp.recv(socket, size, to_timeout(second: 5))
    {opcode, payload}
  end
end
