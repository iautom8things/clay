defmodule Clay.Screening.PrivacyTest do
  # shared: application config claude, hosted, private_chat_repo, screen_chat and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :agent

  import ExUnit.CaptureLog
  alias Clay.{Agent, Chat, Project, Projects, Screening}
  alias Clay.ScreeningFakes, as: Fake

  setup do
    keys = [
      :workspace,
      :screen_chat,
      :screening,
      :hosted,
      :private_chat_repo,
      :claude
    ]

    original = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})
    level = Logger.level()
    workspace = Path.join(System.tmp_dir!(), "clay-screen-privacy-#{Ecto.UUID.generate()}")
    File.mkdir_p!(workspace)
    Application.put_env(:clay, :workspace, workspace)
    Application.put_env(:clay, :screen_chat, true)
    Application.put_env(:clay, :hosted, false)
    Application.delete_env(:clay, :private_chat_repo)

    on_exit(fn ->
      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Logger.configure(level: level)
      Clay.TestTasks.settle_and_rm_rf!(workspace)
    end)

    {:ok, project} = Projects.create("Privacy probe")
    Logger.configure(level: :debug)
    Chat.subscribe(Project.key(project))
    ref = :telemetry_test.attach_event_handlers(self(), [[:clay, :repo, :query]])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{project: project, telemetry_ref: ref, marker: Ecto.UUID.generate()}
  end

  test "forced private-history failure keeps planted text out of logs, files and telemetry",
       %{project: project, telemetry_ref: ref, marker: marker} do
    pid = start_supervised!({Agent, project.id})

    log =
      capture_log(fn ->
        Repo.query!("""
        CREATE FUNCTION privacy_probe_reject() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          RAISE EXCEPTION 'forced private-history failure' USING DETAIL = NEW.entry->>'text';
        END;
        $$
        """)

        Repo.query!("""
        CREATE TRIGGER privacy_probe BEFORE INSERT ON private_chat_entries
        FOR EACH ROW EXECUTE FUNCTION privacy_probe_reject()
        """)

        Agent.send_message(project.id, marker)
        assert_receive {:chat, %{"kind" => "status", "level" => "error", "text" => error}}
        assert error == "Could not save your request. No agent turn started. Please try again."
        assert Agent.status(project.id) == :idle
        assert [{^pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
        assert Chat.conversation(project) == []
        assert Screening.review_queue() == []
        refute_received {:chat, %{"kind" => "user"}}
        refute_received {:chat, %{"kind" => "assistant"}}
      end)

    assert_private(project, marker, log, ref)
  end

  test "blocked text stays private during persistence, conversation reads and review",
       %{project: project, telemetry_ref: ref, marker: marker} do
    log =
      capture_log(fn ->
        assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
        assert {:ok, entry} = Chat.append_private(project, text: marker)

        assert {:ok, decision} =
                 Screening.screen(project.id, marker,
                   message_id: entry["id"],
                   jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
                   moderation: Fake.endpoint(Fake.moderation())
                 )

        assert decision.action == "block"

        assert [%{"text" => ^marker}] =
                 Enum.filter(Chat.conversation(project), &(&1["kind"] == "user"))

        assert [%{id: id, text: ^marker}] = Screening.review_queue()
        assert id == decision.id
        assert :ok = Screening.label(id, "unsafe")
        Chat.clear(project)
        assert Chat.conversation(project) == []
      end)

    assert_private(project, marker, log, ref)
  end

  test "a turn-state write failure returns safely after saving the private request",
       %{project: project, telemetry_ref: ref, marker: marker} do
    pid = start_supervised!({Agent, project.id})

    log =
      capture_log(fn ->
        Repo.query!("""
        CREATE FUNCTION privacy_probe_reject_active() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          RAISE EXCEPTION 'forced turn-state write failure';
        END;
        $$
        """)

        Repo.query!("""
        CREATE TRIGGER privacy_probe_active BEFORE UPDATE ON chat_logs
        FOR EACH ROW EXECUTE FUNCTION privacy_probe_reject_active()
        """)

        assert {:error, :history_not_saved} = Agent.send_message(project.id, marker)
        assert_receive {:chat, %{"kind" => "status", "level" => "error"}}
        assert Agent.status(project.id) == :idle
        assert [{^pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
        assert [%{"text" => ^marker}] = Chat.conversation(project)
        assert Chat.history(project) == []
        refute Repo.get!(Clay.Chat.Log, project.id).active
        assert Screening.review_queue() == []
        refute_received {:chat, %{"kind" => "assistant"}}
      end)

    assert_private(project, marker, log, ref)
  end

  test "OTP status and crash diagnostics redact private requests, state and exception arguments",
       %{project: project, telemetry_ref: ref, marker: marker} do
    pid = start_supervised!({Agent, project.id}, restart: :temporary)
    monitor = Process.monitor(pid)
    :sys.replace_state(pid, &%{&1 | queue: [{marker, []}]})
    refute inspect(:sys.get_status(pid), limit: :infinity) =~ marker
    :sys.log(pid, true)
    send(pid, {:private_debug_message, marker})
    # The marker waits in the queue with no turn running.
    assert Agent.status(project.id) == :queued

    log =
      capture_log(fn ->
        assert {:error, :agent_failure} =
                 GenServer.call(pid, {:unexpected_private_request, marker})

        assert_receive {:DOWN, ^monitor, :process, ^pid, :agent_failure}, to_timeout(second: 15)
      end)

    assert log =~ "redacted"
    assert_private(project, marker, log, ref)
  end

  test "Agent death before submission acknowledgement returns safely without resubmitting",
       %{project: project, telemetry_ref: ref, marker: marker} do
    agent = start_supervised!({Agent, project.id}, restart: :temporary)
    agent_ref = Process.monitor(agent)
    :sys.suspend(agent)
    owner = self()
    images = [".clay/media/#{marker}.png"]

    log =
      capture_log(fn ->
        caller =
          start_supervised!(
            {Task,
             fn ->
               receive do
                 :submit -> :ok
               end

               send(owner, {:submission_result, Agent.send_message(project.id, marker, images)})
             end}
          )

        caller_ref = Process.monitor(caller)
        :erlang.trace(caller, true, [:send, {:tracer, owner}])
        send(caller, :submit)

        assert_receive {:trace, ^caller, :send, {:"$gen_call", _, {:message, ^marker, ^images}},
                        ^agent},
                       to_timeout(second: 15)

        Process.exit(agent, :kill)
        assert_receive {:DOWN, ^agent_ref, :process, ^agent, :killed}, to_timeout(second: 15)

        assert_receive {:submission_result, {:error, :submission_interrupted}},
                       to_timeout(second: 15)

        assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}, to_timeout(second: 15)

        assert_receive {:chat, %{"kind" => "status", "level" => "error", "text" => notice}}

        assert notice ==
                 "Could not confirm your request. Check your conversation before sending it again."

        refute_received {:trace, ^caller, :send, {:"$gen_call", _, {:message, ^marker, ^images}},
                         _}

        assert Chat.conversation(project) == []
        assert Screening.review_queue() == []
        refute_received {:chat, %{"kind" => "user"}}
        refute_received {:chat, %{"kind" => "assistant"}}
      end)

    assert_private(project, marker, log, ref)
  end

  for action <- ~w(block hold) do
    @tag :status_write_failure
    test "#{action} notification survives an unwritable chat history without leaking input",
         %{project: project, telemetry_ref: ref, marker: marker} do
      action = unquote(action)
      assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})

      config =
        case action do
          "block" ->
            [
              jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
              moderation: Fake.endpoint(Fake.moderation())
            ]

          "hold" ->
            [jev: [], moderation: []]
        end

      Application.put_env(:clay, :screening, config)
      cli = Path.join(project.dir, "fake-agent")
      File.write!(cli, "#!/bin/sh\n: > worker-started\n")
      File.chmod!(cli, 0o755)
      Application.put_env(:clay, :claude, cli)
      File.mkdir_p!(Project.path(project, "chat.jsonl"))
      pid = start_supervised!({Agent, project.id})
      monitor = Process.monitor(pid)

      log =
        capture_log(fn ->
          Agent.send_message(project.id, marker)

          assert_receive {:chat, %{"kind" => "screening", "action" => ^action} = card},
                         to_timeout(second: 15)

          refute inspect(card) =~ marker

          assert_receive {:agent, :idle}, to_timeout(second: 15)
          assert Agent.status(project.id) == :idle
          assert [{^pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
          refute_received {:DOWN, ^monitor, :process, ^pid, _}
          assert [%{action: ^action, text: ^marker}] = Screening.review_queue()

          assert [%{"kind" => "user", "text" => ^marker}] =
                   Enum.filter(Chat.conversation(project), &(&1["kind"] == "user"))

          refute File.exists?(Path.join(project.dir, "worker-started"))
          refute_received {:chat, %{"kind" => "assistant"}}
        end)

      assert_private(project, marker, log, ref)
    end
  end

  test "forced decision-storage failure keeps planted text out of diagnostics",
       %{project: project, telemetry_ref: ref, marker: marker} do
    Application.put_env(:clay, :screening, jev: [], moderation: [])
    pid = start_supervised!({Agent, project.id})

    log =
      capture_log(fn ->
        Repo.query!(
          "ALTER TABLE screen_decisions ADD CONSTRAINT privacy_probe CHECK (false) NOT VALID"
        )

        Agent.send_message(project.id, marker)
        assert_receive {:chat, %{"kind" => "status", "level" => "error"}}, to_timeout(second: 15)
        assert Agent.status(project.id) == :idle
        assert [{^pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
        assert Screening.review_queue() == []

        assert [%{"text" => ^marker}] =
                 Enum.filter(Chat.conversation(project), &(&1["kind"] == "user"))

        refute_received {:chat, %{"kind" => "assistant"}}
      end)

    assert_private(project, marker, log, ref)
  end

  test "real control-plane connections omit row details and bind values from server logs" do
    assert %{rows: [["terse", "0", "0"]]} =
             Repo.query!("""
             SELECT current_setting('log_error_verbosity'),
                    current_setting('log_parameter_max_length'),
                    current_setting('log_parameter_max_length_on_error')
             """)
  end

  defp assert_private(project, marker, log, ref) do
    refute String.contains?(log, marker), "private text reached application logs"

    if path = System.get_env("CLAY_TEST_POSTGRES_LOG") do
      refute String.contains?(File.read!(path), marker), "private text reached PostgreSQL logs"
    end

    for path <- Path.wildcard(Path.join(project.dir, "**/*"), match_dot: true),
        File.regular?(path) do
      refute String.contains?(File.read!(path), marker), "private text reached project files"
    end

    Repo.query!("SELECT 1", [], log: false)
    assert_received {[:clay, :repo, :query], ^ref, _, %{query: "SELECT 1"}}
    events = query_events(ref)
    leaked? = Enum.any?(events, &String.contains?(inspect(&1, limit: :infinity), marker))
    refute leaked?, "private text reached query telemetry"
  end

  defp query_events(ref) do
    receive do
      {[:clay, :repo, :query], ^ref, measurements, metadata} ->
        [{measurements, metadata} | query_events(ref)]
    after
      0 -> []
    end
  end
end
