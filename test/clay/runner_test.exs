defmodule Clay.RunnerTest do
  use Clay.DataCase, async: true
  @moduletag area: :runner

  alias Clay.Runner
  alias Clay.Runner.{Client, Outbox}
  import Clay.RunnerFixtures

  test "state reads refuse a malformed session identifier" do
    assert {:error, :invalid_session} = Runner.session_state(Repo, "not-a-uuid")
  end

  test "restore, turn, stage, checkpoint and stop commands remain ordered until acknowledged" do
    session = session_fixture()

    commands = [
      {"restore", %{"version" => 0, "slug" => "box", "main" => "box.scad", "source" => ""}},
      {"turn", %{"text" => "Make a box"}},
      {"stage", %{"url" => "https://bucket.test/", "fields" => "{}"}},
      {"checkpoint", %{"version" => 1}},
      {"stop", %{}}
    ]

    for {{kind, payload}, seq} <- Enum.with_index(commands, 1) do
      assert {:ok, ^seq} = Runner.command(session.id, kind, payload)
    end

    assert {:ok, commands} = Runner.commands(Repo, session.id, 0)

    assert Enum.map(commands, &{&1["seq"], &1["kind"]}) == [
             {1, "restore"},
             {2, "turn"},
             {3, "stage"},
             {4, "checkpoint"},
             {5, "stop"}
           ]

    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "command_ack", %{"command_seq" => 1})
    assert {:ok, %{"command_ack" => 1, "event_seq" => 1}} = Runner.session_state(Repo, session.id)
    assert {:ok, [%{"seq" => 2} | _]} = Runner.commands(Repo, session.id, 1)
    assert {:error, :invalid_payload} = Runner.command(session.id, "turn", %{})
  end

  test "events replay after a consumer cursor and identical retries create one row" do
    session = session_fixture()
    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "progress", %{"text" => "working"})
    assert {:ok, 2} = Runner.append(Repo, session.id, 2, "turn_completed", %{})
    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "progress", %{"text" => "working"})
    assert {:ok, [%{"seq" => 2, "kind" => "turn_completed"}]} = Runner.events(session.id, 1)
    assert {:ok, events} = Runner.events(session.id)
    assert length(events) == 2
  end

  test "gaps and conflicting retries do not advance the committed cursor" do
    session = session_fixture()

    assert {:error, "sequence_gap"} =
             Runner.append(Repo, session.id, 2, "chat", %{"text" => "hello"})

    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "chat", %{"text" => "hello"})

    assert {:error, "sequence_conflict"} =
             Runner.append(Repo, session.id, 1, "chat", %{"text" => "changed"})

    assert {:ok, %{"event_seq" => 1}} = Runner.session_state(Repo, session.id)
  end

  test "a command acknowledgement cannot skip or invent a command" do
    session = session_fixture()

    assert {:error, "invalid_command_ack"} =
             Runner.append(Repo, session.id, 1, "command_ack", %{"command_seq" => 1})

    assert {:ok, 1} = Runner.command(session.id, "turn", %{"text" => "go"})
    assert {:ok, 2} = Runner.command(session.id, "stop", %{})

    assert {:error, "invalid_command_ack"} =
             Runner.append(Repo, session.id, 1, "command_ack", %{"command_seq" => 2})

    assert {:error, :invalid_payload} =
             Runner.append(Repo, session.id, 1, "command_ack", %{"command_seq" => 1.5})

    assert {:ok, %{"command_ack" => 0, "event_seq" => 0}} = Runner.session_state(Repo, session.id)
  end

  test "inactive or expired sessions reject new commands, state reads and events" do
    Ecto.Adapters.SQL.query!(Repo, "SET LOCAL TIME ZONE 'America/New_York'")

    for attrs <- [
          %{},
          %{
            lease_expires_at: DateTime.utc_now() |> DateTime.add(-1) |> DateTime.truncate(:second)
          }
        ] do
      session = session_fixture(attrs)
      if attrs == %{}, do: assert({:ok, _} = Clay.Sessions.set_state(session.id, :stopped))
      assert {:error, :inactive_session} = Runner.command(session.id, "turn", %{"text" => "go"})
      assert {:error, :inactive_session} = Runner.session_state(Repo, session.id)

      assert {:error, "inactive_session"} =
               Runner.append(Repo, session.id, 1, "chat", %{"text" => "hello"})
    end
  end

  test "gateway grants allow state and append functions without direct table access" do
    session = session_fixture()
    assert {:ok, 1} = Runner.command(session.id, "turn", %{"text" => "go"})
    role = "runner_permissions_" <> Integer.to_string(System.unique_integer([:positive]))
    Ecto.Adapters.SQL.query!(Repo, "CREATE ROLE #{role} NOLOGIN")

    grants = File.read!("infra/runner/grants.sql") |> String.replace("clay_gateway", role)
    for grant <- String.split(grants, ";", trim: true), do: Ecto.Adapters.SQL.query!(Repo, grant)
    Ecto.Adapters.SQL.query!(Repo, "SET LOCAL ROLE #{role}")

    assert {:ok, %{"event_seq" => 0}} = Runner.session_state(Repo, session.id)
    assert {:ok, [%{"seq" => 1}]} = Runner.commands(Repo, session.id, 0)
    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "progress", %{})

    for table <- ~w(sessions users worker_events) do
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               Ecto.Adapters.SQL.query(Repo, "SELECT * FROM #{table} LIMIT 0")
    end

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             Ecto.Adapters.SQL.query(Repo, "UPDATE worker_commands SET kind = 'stop'")

    Ecto.Adapters.SQL.query!(Repo, "RESET ROLE")
    assert {:ok, [%{"seq" => 1}]} = Runner.events(session.id)
  end

  test "invalid event types, sequences and oversized payloads are rejected" do
    session = session_fixture()

    for seq <- [0, -1, "1", 9_223_372_036_854_775_808] do
      assert {:error, :invalid_event} = Runner.append(Repo, session.id, seq, "chat", %{})
    end

    assert {:error, :invalid_event} = Runner.append(Repo, session.id, 1, "usage", %{})

    assert {:error, :invalid_payload} =
             Runner.append(Repo, session.id, 1, "chat", %{"text" => String.duplicate("x", 65_536)})

    assert {:error, :invalid_command} = Runner.command(session.id, "shell", %{})
    assert {:ok, []} = Runner.events(session.id)
  end

  @tag :tmp_dir
  test "client boundary payloads append without blocking the following event", %{tmp_dir: tmp} do
    session = session_fixture()
    path = Path.join(tmp, "outbox.json")

    client = offline_client(session.id, path)

    payloads = [
      %{"text" => String.duplicate("x", 65_525)},
      %{"text" => String.duplicate("é", 32_762) <> "x"},
      %{"text" => String.duplicate("\n", 32_762) <> "x"}
    ]

    for {payload, seq} <- Enum.with_index(payloads, 1) do
      assert byte_size(Jason.encode!(payload)) == 65_536
      assert {:ok, ^seq} = Client.emit(client, "chat", payload)

      assert {:error, :invalid_payload} =
               Client.emit(client, "chat", Map.update!(payload, "text", &(&1 <> "x")))
    end

    assert {:ok, 4} = Client.emit(client, "turn_completed", %{})
    assert %{"next_seq" => 5, "pending" => pending} = Outbox.load(path, session.id)

    for %{"seq" => seq, "kind" => kind, "payload" => payload} <- pending do
      assert {:ok, ^seq} = Runner.append(Repo, session.id, seq, kind, payload)
    end

    assert {:ok, events} = Runner.events(session.id)
    assert events == pending
    assert {:ok, %{"event_seq" => 4}} = Runner.session_state(Repo, session.id)
  end

  test "append function rejects JSON one byte over the limit without advancing the cursor" do
    session = session_fixture()
    body = Jason.encode!(%{"text" => String.duplicate("x", 65_526)})
    assert byte_size(body) == 65_537

    assert {:error,
            %Postgrex.Error{postgres: %{code: :raise_exception, message: "invalid_payload"}}} =
             Ecto.Adapters.SQL.query(Repo, "SELECT public.append_worker_event($1, $2, $3, $4)", [
               Ecto.UUID.dump!(session.id),
               1,
               "chat",
               body
             ])

    assert {:ok, %{"event_seq" => 0}} = Runner.session_state(Repo, session.id)
    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "turn_completed", %{})
  end

  @tag :tmp_dir
  test "NUL values and keys are rejected before sequencing and later events commit", %{
    tmp_dir: tmp
  } do
    session = session_fixture()
    path = Path.join(tmp, "outbox.json")
    client = offline_client(session.id, path)

    for payload <- [
          %{"text" => <<0>>},
          %{("bad" <> <<0>>) => "value"},
          %{"nested" => %{"text" => <<0>>}},
          %{"nested" => [%{("bad" <> <<0>>) => "value"}]},
          %{"nested" => [["tool" <> <<0>> <> "output"]]},
          %{:text => <<0>>, "text" => "valid"},
          %{"nested" => Jason.OrderedObject.new([{"text", <<0>>}, {"text", "valid"}])}
        ] do
      assert {:error, :invalid_payload} = Client.emit(client, "chat", payload)
      assert {:error, :invalid_payload} = Runner.append(Repo, session.id, 1, "chat", payload)
    end

    assert %{"next_seq" => 1, "pending" => []} = Outbox.load(path, session.id)
    valid = %{"text" => "literal \\u0000 and \n\t"}
    assert {:ok, 1} = Client.emit(client, "chat", valid)
    assert {:ok, 2} = Client.emit(client, "turn_completed", %{})
    assert %{"next_seq" => 3, "pending" => pending} = Outbox.load(path, session.id)

    for %{"seq" => seq, "kind" => kind, "payload" => payload} <- pending do
      assert {:ok, ^seq} = Runner.append(Repo, session.id, seq, kind, payload)
    end

    assert {:ok, ^pending} = Runner.events(session.id)
    assert {:ok, %{"event_seq" => 2}} = Runner.session_state(Repo, session.id)
  end

  test "database JSON conversion failures are payload errors and leave the cursor intact" do
    session = session_fixture()

    for body <- [
          Jason.encode!(%{"text" => <<0>>}),
          Jason.encode!(%{"nested" => [%{("bad" <> <<0>>) => "value"}]}),
          "not json"
        ] do
      assert {:error,
              %Postgrex.Error{postgres: %{code: :raise_exception, message: "invalid_payload"}}} =
               Ecto.Adapters.SQL.query(
                 Repo,
                 "SELECT public.append_worker_event($1, $2, $3, $4)",
                 [
                   Ecto.UUID.dump!(session.id),
                   1,
                   "chat",
                   body
                 ]
               )
    end

    assert {:ok, %{"event_seq" => 0}} = Runner.session_state(Repo, session.id)
    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "turn_completed", %{})
  end

  defp offline_client(session_id, path) do
    start_supervised!(
      {Client,
       url: "wss://127.0.0.1:1/runner/websocket",
       capability: "offline",
       session_id: session_id,
       outbox_path: path,
       owner: self(),
       transport_opts: [cacerts: []]}
    )
  end
end
