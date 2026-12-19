defmodule Clay.AgentHostedTest do
  # Hosted control with the test as the worker: it appends the worker's
  # events and runs the chat consumer, which ends each turn.
  # shared: application config agent_turn_timeout, sandbox, Clay.Runner.Turn is global
  use Clay.DataCase, async: false
  @moduletag area: :agent

  alias Clay.{Chat, History, Projects, Runner}
  alias Clay.Runner.Replies
  alias Clay.Sandbox.Launcher
  alias Clay.ScreeningFakes, as: Fake

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:clay, :repo, :query],
        fn _, _, metadata, _ ->
          if String.starts_with?(metadata.query, "INSERT INTO worker_commands"),
            do: send(owner, :commands_written)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {key, value} <- [
          hosted: true,
          session_signing_key: :crypto.strong_rand_bytes(32),
          screening: [
            jev: Fake.endpoint(Fake.jev()),
            moderation: Fake.endpoint(Fake.moderation())
          ],
          sandbox: nil,
          agent_turn_timeout: nil,
          "Elixir.Clay.Runner.Turn": [poll: 50, interval: 20, catch_up: 300]
        ] do
      previous = Application.fetch_env(:clay, key)
      if value, do: Application.put_env(:clay, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:clay, key, old)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    {state, config} = Clay.SandboxAPI.start()
    Application.put_env(:clay, :sandbox, config)
    {scope, project} = Clay.SandboxAPI.paid_project()
    dir = Path.join(tmp, "project")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "box.scad"), "cube(7);\n")
    Repo.update_all(from(p in Clay.Projects.Record, where: p.id == ^project.id), set: [dir: dir])

    # The design session is up before the first message.
    {:ok, attempt} = Launcher.design(scope, project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    task = Agent.get(state, & &1.tasks["clay-" <> attempt.id])

    "CLAY_BOOTSTRAP_TOKEN=" <> token =
      Enum.find(task["Config"]["Env"], &String.starts_with?(&1, "CLAY_BOOTSTRAP_TOKEN="))

    {:ok, %{session_id: session_id}} = Launcher.exchange(token, "127.0.0.1")

    agent = start_supervised!({Clay.Agent, project.id})
    Chat.subscribe(project.id)
    %{project: Projects.get!(project.id), session: session_id, agent: agent}
  end

  defp emit(session_id, kind, payload) do
    seq =
      Repo.one!(
        from s in "sessions",
          where: s.id == type(^session_id, Ecto.UUID),
          select: s.worker_event_seq
      ) + 1

    {:ok, ^seq} = Runner.append(Repo, session_id, seq, kind, payload)
    seq
  end

  # As the driver does: a turn's acknowledgement, and every later one, after it ends.
  defp complete(session_id, reply) do
    if reply, do: emit(session_id, "chat", %{"text" => reply})
    emit(session_id, "turn_completed", %{})
    ack(session_id)
  end

  defp ack(session_id) do
    %{acked: acked, latest: latest} =
      Repo.one!(
        from s in "sessions",
          where: s.id == type(^session_id, Ecto.UUID),
          select: %{acked: s.worker_command_ack, latest: s.worker_command_seq}
      )

    for seq <- (acked + 1)..latest//1,
        do: emit(session_id, "command_ack", %{"command_seq" => seq})
  end

  defp commands(session_id) do
    {:ok, commands} = Runner.commands(Repo, session_id, 0)
    Enum.map(commands, &{&1["kind"], &1["payload"]})
  end

  # The session's commands once there are `count` of them.
  defp await_commands(session_id, count) do
    await_commands_until(session_id, count, System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_commands_until(session_id, count, deadline) do
    case commands(session_id) do
      commands when length(commands) >= count ->
        commands

      commands ->
        receive do
          :commands_written -> await_commands_until(session_id, count, deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) ->
            flunk("#{count} commands expected, got #{inspect(commands)}")
        end
    end
  end

  defp send_message(project, text) do
    :ok = Clay.Agent.send_message(project.id, text)
    assert_receive {:agent, :running}, 5_000
  end

  defp statuses(project),
    do: for(%{"kind" => "status", "text" => text} <- Chat.history(project), do: text)

  test "a message is a turn on the worker, and the agent goes idle once its reply is in the chat",
       %{project: project, session: session, agent: agent} do
    send_message(project, "Make a cube")

    assert [{"restore", %{"version" => 0, "source" => "cube(7);\n"}}, {"turn", turn}] =
             await_commands(session, 2)

    assert turn["text"] =~ "Make a cube"
    assert turn["fresh"] == true
    assert is_pid(:sys.get_state(agent).port)

    # The restore's acknowledgement isn't the turn's; written events aren't folded ones.
    emit(session, "command_ack", %{"command_seq" => 1})
    :ok = Replies.consume(session)
    complete(session, "Made a 7 mm cube.")
    refute_receive {:agent, :idle}, 300

    :ok = Replies.consume(session)
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a 7 mm cube."}}
    assert_receive {:agent, :idle}, 5_000
    assert Projects.get!(project.id).agent_sessions["codex"] == "worker"
    assert History.list(project) == []

    # The next turn resumes the thread, and an earlier turn's end doesn't end it.
    send_message(project, "Make it bigger")
    assert {"turn", turn} = List.last(await_commands(session, 3))
    refute Map.has_key?(turn, "fresh")
    emit(session, "turn_completed", %{})
    :ok = Replies.consume(session)
    refute_receive {:agent, :idle}, 300

    complete(session, "Bigger.")
    :ok = Replies.consume(session)
    assert_receive {:agent, :idle}, 5_000
  end

  @tag spec: "clay.agent_runtime.stopping_feedback"
  test "stop broadcasts Stopping and keeps it until the worker ends the turn",
       %{project: project, session: session} do
    send_message(project, "Make a cube")
    await_commands(session, 2)
    :ok = Clay.Agent.stop_turn(project.id)

    assert {"stop", %{}} = List.last(await_commands(session, 3))
    assert_receive {:agent, :stopping}
    assert Clay.Agent.status(project.id) == :stopping
    :ok = Clay.Agent.stop_turn(project.id)
    refute_receive {:agent, :stopping}
    assert length(await_commands(session, 3)) == 3
    refute_receive {:agent, :idle}, 300

    complete(session, nil)
    :ok = Replies.consume(session)
    assert_receive {:agent, :idle}, 5_000
    assert Clay.Agent.status(project.id) == :idle
    assert "Stopped." in statuses(project)
  end

  test "the deadline writes stop, then pauses the allowance without a History revision",
       %{project: project, session: session} do
    Application.put_env(:clay, :agent_turn_timeout, 300)
    send_message(project, "Make a cube")
    assert {"stop", %{}} = List.last(await_commands(session, 3))
    assert Clay.Agent.status(project.id) == :running

    complete(session, "Half a cube.")
    :ok = Replies.consume(session)
    assert_receive {:agent, :idle}, 5_000

    assert %{"reason" => "wall_time", "hosted" => true, "revision" => nil, "prompt" => prompt} =
             Projects.get!(project.id).allowance_pause

    assert prompt =~ "Make a cube"
    assert History.list(project) == []
    refute "Stopped." in statuses(project)

    # Continuing names no revision: the worker's checkpoint holds the files.
    Application.put_env(:clay, :agent_turn_timeout, nil)
    :ok = Clay.Agent.continue(project.id)
    assert {"turn", %{"text" => text}} = List.last(await_commands(session, 4))
    assert text =~ "Continue this change from where the last turn left the files:"
    refute text =~ "revision"
  end

  test "a deadline after the worker acknowledged the turn writes no stop and pauses nothing",
       %{project: project, session: session, agent: agent} do
    send_message(project, "Make a cube")
    await_commands(session, 2)
    turn = :sys.get_state(agent).port
    complete(session, "A cube.")

    # The deadline fires between the worker's acknowledgement and its fold.
    send(turn, :deadline)
    :ok = Replies.consume(session)
    assert_receive {:agent, :idle}, 5_000

    assert [{"restore", _}, {"turn", _}] = commands(session)
    assert Projects.get!(project.id).allowance_pause == nil
  end

  test "after a deadline that found the turn acknowledged, a fold that never comes is waited on for the stop grace only",
       %{project: project, session: session, agent: agent} do
    Application.put_env(:clay, Clay.Runner.Turn, poll: 50, interval: 20, stop_grace: 300)
    send_message(project, "Make a cube")
    await_commands(session, 2)
    turn = :sys.get_state(agent).port
    complete(session, "A cube.")

    # No consumer folds the acknowledgement, and the session stays active.
    send(turn, :deadline)
    assert_receive {:agent, :idle}, 5_000

    assert [{"restore", _}, {"turn", _}] = commands(session)
    assert Projects.get!(project.id).allowance_pause == nil

    assert "The design session didn't confirm that this turn ended" <> _ =
             List.last(statuses(project))
  end

  test "a deadline the session's lease set pauses as the lease's",
       %{project: project, session: session} do
    lease = Repo.get!(Clay.Sessions.Session, session).lease_expires_at
    margin = DateTime.diff(lease, DateTime.utc_now(), :millisecond) - 300
    Application.put_env(:clay, Clay.Runner.Turn, poll: 50, interval: 20, lease_margin: margin)
    send_message(project, "Make a cube")
    assert {"stop", %{}} = List.last(await_commands(session, 3))

    complete(session, nil)
    :ok = Replies.consume(session)
    assert_receive {:agent, :idle}, 5_000

    assert %{"reason" => "session_lease", "hosted" => true} =
             Projects.get!(project.id).allowance_pause
  end

  test "a session that ends mid-turn ends the turn with Clay's copy",
       %{project: project, session: session} do
    send_message(project, "Make a cube")
    await_commands(session, 2)
    {:ok, _} = Clay.Sessions.set_state(session, :stopped)

    assert_receive {:agent, :idle}, 5_000

    assert "The design session closed before this turn finished." <> _ =
             List.last(statuses(project))
  end

  test "reset drops the running turn and the next one starts a fresh thread",
       %{project: project, session: session} do
    send_message(project, "Make a cube")
    await_commands(session, 2)
    complete(session, "Cube.")
    :ok = Replies.consume(session)
    assert_receive {:agent, :idle}, 5_000

    send_message(project, "Make it red")
    await_commands(session, 3)
    :ok = Clay.Agent.reset(project.id)
    assert_receive {:agent, :idle}, 5_000
    assert {"stop", %{}} = List.last(await_commands(session, 4))
    # The user talks to Clay, so the status names no agent.
    assert "Started a new conversation." in statuses(project)
    assert Projects.get!(project.id).agent_sessions == %{}

    send_message(project, "Start over")
    assert {"turn", %{"fresh" => true} = turn} = List.last(await_commands(session, 5))
    assert turn["text"] =~ "Start over"
    complete(session, "Fresh start.")
    :ok = Replies.consume(session)
    assert_receive {:agent, :idle}, 5_000
  end
end
