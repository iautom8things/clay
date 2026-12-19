defmodule ClayWeb.SteeringQueueLiveTest do
  # shared: application config claude, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  import Phoenix.LiveViewTest
  alias Clay.{Agent, Chat, History, Projects}

  setup :register_and_log_in_local_owner
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous_ws = Application.fetch_env!(:clay, :workspace)
    previous_claude = Application.fetch_env!(:clay, :claude)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous_ws)
      Application.put_env(:clay, :claude, previous_claude)
      History.settle()
    end)

    dir = Path.join(tmp, "zt_queue")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_queue.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: [], negatives: [], collisions: []})
    )

    %{project: Projects.get!("zt_queue"), tmp: tmp}
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "pending queue supports inline edit, cancel, and one-at-a-time FIFO without silent concatenation",
       %{conn: conn, project: project, tmp: tmp} do
    prompts_dir = Path.join(tmp, "prompts")
    File.mkdir_p!(prompts_dir)
    gate1 = Path.join(tmp, "gate1")
    gate2 = Path.join(tmp, "gate2")
    gate3 = Path.join(tmp, "gate3")
    for g <- [gate1, gate2, gate3], do: blocked_file(g)

    counter = Path.join(tmp, "turn_count")

    Clay.FakeAgentCLI.fake_claude(
      tmp,
      """
      n=0
      if [ -f '#{counter}' ]; then n=$(cat '#{counter}'); fi
      n=$((n + 1))
      printf '%s' "$n" > '#{counter}'
      printf '%s' "$2" > '#{prompts_dir}/turn_'"$n"'.txt'
      echo '{"type":"system","subtype":"init","session_id":"queue-fifo"}'
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Started turn '"$n"'."}]}}'
      if [ "$n" = "1" ]; then read _ < '#{gate1}'; fi
      if [ "$n" = "2" ]; then read _ < '#{gate2}'; fi
      if [ "$n" = "3" ]; then read _ < '#{gate3}'; fi
      """,
      [%{"type" => "result", "is_error" => false}]
    )

    start_supervised!({Agent, project.id})
    Chat.subscribe(project.id)

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")

    view |> form("#composer-form", %{"text" => "First turn"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Started turn 1."}}, 10_000

    # Queue three follow-ups while turn 1 runs.
    view |> form("#composer-form", %{"text" => "Follow up A"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "user", "text" => "Follow up A", "id" => id_a}}, 5_000

    view |> form("#composer-form", %{"text" => "Withdraw me"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "user", "text" => "Withdraw me", "id" => id_b}}, 5_000

    view |> form("#composer-form", %{"text" => "Follow up C"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "user", "text" => "Follow up C", "id" => id_c}}, 5_000

    assert has_element?(view, "#pending-queue")
    assert has_element?(view, "#queued-item-#{id_a}", "Follow up A")
    assert has_element?(view, "#queued-item-#{id_b}", "Withdraw me")
    assert has_element?(view, "#queued-item-#{id_c}", "Follow up C")

    # Edit Follow up A inline.
    view |> element("#queued-edit-#{id_a}") |> render_click()
    assert has_element?(view, "#queued-edit-form-#{id_a}")

    view
    |> form("#queued-edit-form-#{id_a}", %{"text" => "Follow up A edited"})
    |> render_submit()

    assert has_element?(view, "#queued-item-#{id_a}", "Follow up A edited")
    assert has_element?(view, "#chat-#{id_a} .kc-bubble", "Follow up A edited")

    # Cancel Withdraw me.
    view |> element("#queued-cancel-#{id_b}") |> render_click()
    refute has_element?(view, "#queued-item-#{id_b}")
    assert has_element?(view, "#chat-#{id_b} .kc-user-note", "Cancelled")

    # Reload preserves edited text and cancelled state.
    {:ok, reloaded, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(reloaded, "#queued-item-#{id_a}", "Follow up A edited")
    refute has_element?(reloaded, "#queued-item-#{id_b}")
    assert has_element?(reloaded, "#chat-#{id_b} .kc-user-note", "Cancelled")
    assert has_element?(reloaded, "#queued-item-#{id_c}", "Follow up C")

    # Release turn 1 naturally: ONLY Follow up A edited runs next (NO silent concatenation with C!).
    release_file(gate1, "go")
    assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^id_a]}}, 10_000
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Started turn 2."}}, 10_000

    # Follow up C remains visible, editable, and cancellable while turn 2 runs.
    refute has_element?(view, "#queued-item-#{id_a}")
    assert has_element?(view, "#queued-item-#{id_c}", "Follow up C")
    assert has_element?(view, "#chat-#{id_a} .kc-user-note", "Started next turn")

    # Release turn 2 naturally: Follow up C starts turn 3 on its own.
    release_file(gate2, "go")
    assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^id_c]}}, 10_000
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Started turn 3."}}, 10_000

    release_file(gate3, "go")
    assert_receive {:agent, :idle}, 10_000

    t1 = File.read!(Path.join(prompts_dir, "turn_1.txt"))
    t2 = File.read!(Path.join(prompts_dir, "turn_2.txt"))
    t3 = File.read!(Path.join(prompts_dir, "turn_3.txt"))
    assert t1 =~ "First turn"
    assert t2 =~ "Follow up A edited"
    refute t2 =~ "Follow up C"
    refute t2 =~ "Withdraw me"
    assert t3 =~ "Follow up C"
    refute t3 =~ "Withdraw me"
  end

  @tag spec: ["clay.agent_runtime.stop", "clay.agent_runtime.mid_turn_input"]
  test "plain Stop never auto-restarts queued work, while queued Interrupt & send is atomic",
       %{conn: conn, project: project, tmp: tmp} do
    prompts_log = Path.join(tmp, "atomic_prompts.log")
    gate1 = Path.join(tmp, "agate1")
    blocked_file(gate1)
    first_marker = Path.join(tmp, "first_ran")

    Clay.FakeAgentCLI.fake_claude(
      tmp,
      """
      printf 'PROMPT:%s\\n' "$*" >> '#{prompts_log}'
      echo '{"type":"system","subtype":"init","session_id":"atomic-stop"}'
      if [ ! -e '#{first_marker}' ]; then
        : > '#{first_marker}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Working turn 1."}]}}'
        read _ < '#{gate1}'
      else
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Done chosen turn."}]}}'
      fi
      """,
      [%{"type" => "result", "is_error" => false}]
    )

    start_supervised!({Agent, project.id})
    Chat.subscribe(project.id)

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> form("#composer-form", %{"text" => "Turn one"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "turn_start"}}, 10_000
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Working turn 1."}}, 10_000

    # Queue two follow-up messages.
    view |> form("#composer-form", %{"text" => "Paused item 1"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "user", "text" => "Paused item 1", "id" => id1}}, 5_000

    view |> form("#composer-form", %{"text" => "Paused item 2"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "user", "text" => "Paused item 2", "id" => id2}}, 5_000

    # Press plain Stop: settles to idle immediately and NEVER starts queued items automatically.
    view |> element("#composer-stop") |> render_click()
    assert_receive {:agent, :idle}, 3_000
    assert_receive {:chat, %{"kind" => "status", "text" => "Stopped."}}, 3_000
    refute_receive {:chat, %{"kind" => "turn_start"}}, 300

    assert has_element?(view, "#pending-queue", "Paused after Stop")
    assert has_element?(view, "#queued-item-#{id1}")
    assert has_element?(view, "#queued-item-#{id2}")
    assert has_element?(view, "#queued-send-now-#{id2}", "Send now")

    # Send ONLY item 2 explicitly; item 1 stays paused in the queue.
    view |> element("#queued-send-now-#{id2}") |> render_click()
    assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^id2]}}, 10_000
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Done chosen turn."}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    assert has_element?(view, "#queued-item-#{id1}")
    refute has_element?(view, "#queued-item-#{id2}")
    assert [%{id: ^id1, paused: true}] = Agent.pending_queue(project.id)
    assert File.read!(prompts_log) =~ "Paused item 2"
    refute File.read!(prompts_log) =~ "Paused item 1"
  end

  @tag spec: "clay.agent_runtime.stop"
  test "Stop immediately rejects late MCP tool writes carrying the cancelled turn ID",
       %{project: project, tmp: tmp} do
    gate = Path.join(tmp, "late_write_gate")
    blocked_file(gate)

    Clay.FakeAgentCLI.fake_claude(
      tmp,
      """
      trap '' INT TERM
      echo '{"type":"system","subtype":"init","session_id":"late-write"}'
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Holding."}]}}'
      read _ < '#{gate}'
      """,
      [%{"type" => "result", "is_error" => false}]
    )

    start_supervised!({Agent, project.id})
    Chat.subscribe(project.id)

    :ok = Agent.send_message(project.id, "Hold open")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Holding."}}, 10_000

    cancelled_turn_id = Agent.turn(project.id)
    assert is_binary(cancelled_turn_id)

    token = Clay.MCP.Auth.token_for_turn!(project, cancelled_turn_id)
    assert {:ok, actor} = Clay.MCP.Auth.verify_project(token)
    assert Clay.MCP.LocalActor.turn_bound?(actor)
    assert actor.turn_id == cancelled_turn_id

    # While live, a call with this turn's actor succeeds.
    assert %{isError: false} = Clay.MCP.Tools.call("scene", %{}, project.id, actor)

    # Stop immediately invalidates the turn ID even while the CLI is still blocked on the FIFO.
    Agent.stop_turn(project.id)
    assert_receive {:agent, :idle}, 2_000
    assert Agent.turn(project.id) == nil
    refute Agent.turn_live?(project.id, cancelled_turn_id)

    # Late write from the cancelled turn ID is rejected immediately.
    result =
      Clay.MCP.Tools.call(
        "post_note",
        %{"note" => "progress", "text" => "Late write from dead turn"},
        project.id,
        actor
      )

    assert result.isError == true
    assert Enum.any?(result.content, &String.contains?(&1.text, "This turn was stopped."))
    release_file(gate, "done")
  end

  defp blocked_file(fifo) do
    File.mkdir_p!(Path.dirname(fifo))
    assert {_, 0} = System.cmd("mkfifo", [fifo])

    on_exit(fn ->
      run_port("/usr/bin/env", [
        "python3",
        "-c",
        "import os,sys; fd=os.open(sys.argv[1], os.O_RDWR | os.O_NONBLOCK); os.write(fd, b'x\\n'); os.close(fd)",
        fifo
      ])
    end)
  end

  defp release_file(fifo, value) do
    start_supervised!(
      {Task,
       fn ->
         run_port("/bin/sh", ["-c", ~S(printf '%s\n' "$2" > "$1"), "queue-test", fifo, value])
       end},
      id: make_ref()
    )
  end

  defp run_port(executable, args) do
    port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, args: args])
    assert_receive {^port, {:exit_status, 0}}, 5_000
  end
end
