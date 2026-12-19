defmodule Clay.Runner.OutboxTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Runner.Outbox

  @tag :tmp_dir
  test "acknowledgements reject unknown fields, invalid cursors and events not yet sent without changing disk",
       %{tmp_dir: tmp} do
    path = Path.join(tmp, "outbox.json")
    session_id = Ecto.UUID.generate()

    pending =
      Enum.map(2..3, &%{"seq" => &1, "kind" => "chat", "payload" => %{"text" => "pending"}})

    original = %{
      "session_id" => session_id,
      "next_seq" => 4,
      "event_ack" => 1,
      "pending" => pending
    }

    Outbox.save(path, original)

    replies = Enum.map(["bogus", 999, 1.5, -1, 0, 1, 3, nil, true], &%{"event_ack" => &1})

    for reply <- replies ++ [%{"event_ack" => 2, "extra" => true}, %{}, []] do
      assert {:error, :invalid_acknowledgement} = Outbox.acknowledge(original, reply, 2)
      assert Outbox.load(path, session_id) == original
    end

    assert {:error, :invalid_acknowledgement} =
             Outbox.acknowledge(original, %{"event_ack" => 2}, nil)

    assert {:ok, accepted} = Outbox.acknowledge(original, %{"event_ack" => 2}, 2)
    Outbox.save(path, accepted)
    assert %{"event_ack" => 2, "pending" => [%{"seq" => 3}]} = Outbox.load(path, session_id)

    assert {:error, :invalid_acknowledgement} =
             Outbox.acknowledge(accepted, %{"event_ack" => 2}, 2)
  end
end
