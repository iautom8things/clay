defmodule Clay.Runner.ClientTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Runner.{Client, Outbox}

  @tag :tmp_dir
  test "an offline client persists events before sending and reloads them after process restart",
       %{tmp_dir: tmp} do
    path = Path.join(tmp, "outbox.json")
    session_id = Ecto.UUID.generate()

    opts = [
      url: "wss://127.0.0.1:1/runner/websocket",
      capability: "offline",
      session_id: session_id,
      outbox_path: path,
      owner: self(),
      transport_opts: [cacerts: []]
    ]

    client = start_supervised!({Client, opts})
    assert {:ok, 1} = Client.emit(client, "progress", %{"text" => "working"})
    assert {:ok, 2} = Client.emit(client, "turn_completed", %{})
    assert {:error, :invalid_event} = Client.emit(client, "usage", %{})

    assert {:error, :invalid_payload} =
             Client.emit(client, "chat", %{"text" => String.duplicate("x", 65_536)})

    ref = Process.monitor(client)
    stop_supervised!(Client)
    assert_receive {:DOWN, ^ref, :process, ^client, :shutdown}
    restored = start_supervised!({Client, opts})
    assert {:ok, 3} = Client.acknowledge(restored, 1)

    assert %{"next_seq" => 4, "event_ack" => 0, "pending" => pending} =
             Outbox.load(path, session_id)

    assert Enum.map(pending, & &1["kind"]) == ["progress", "turn_completed", "command_ack"]
  end

  @tag :tmp_dir
  test "outboxes cannot be reused by another session", %{tmp_dir: tmp} do
    path = Path.join(tmp, "outbox.json")
    id = Ecto.UUID.generate()
    Outbox.save(path, Outbox.load(path, id))

    assert_raise RuntimeError, "Runner outbox belongs to a different session", fn ->
      Outbox.load(path, Ecto.UUID.generate())
    end
  end
end
