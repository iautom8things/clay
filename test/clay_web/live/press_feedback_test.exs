defmodule ClayWeb.PressFeedbackTest do
  # shared: application config claude, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  import Phoenix.LiveViewTest
  alias Clay.{History, Project, Projects}

  setup :register_and_log_in_local_owner
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      History.settle()
    end)

    dir = Path.join(tmp, "zt_presses")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_presses.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: [], negatives: [], collisions: []})
    )

    %{project: Projects.get!("zt_presses")}
  end

  @tag spec: "clay.agent_runtime.stopping_feedback"
  test "local Stop cancels immediately across tabs and reloads without blocking on a wedged CLI",
       %{
         conn: conn,
         project: project,
         tmp_dir: tmp
       } do
    previous = Application.fetch_env!(:clay, :claude)
    on_exit(fn -> Application.put_env(:clay, :claude, previous) end)
    fifo = Path.join(tmp, "finish-turn")
    blocked_file(fifo)

    Clay.FakeAgentCLI.fake_claude(
      tmp,
      """
      trap '' INT TERM
      echo '{"type":"system","subtype":"init","session_id":"press-feedback"}'
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Waiting."}]}}'
      read finish < '#{fifo}'
      """,
      [%{"type" => "result", "is_error" => false}]
    )

    start_supervised!({Clay.Agent, project.id})
    Clay.Chat.subscribe(project.id)

    {:ok, first, _} = live(conn, ~p"/p/#{project.id}")
    {:ok, second, _} = live(conn, ~p"/p/#{project.id}")
    first |> form("#composer-form", %{"text" => "Wait"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Waiting."}}, 10_000
    assert has_element?(first, "#composer-stop[aria-label=Stop]")

    click =
      first
      |> element("#composer-stop")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#composer-stop")
      |> LazyHTML.attribute("phx-click")
      |> List.first()
      |> Jason.decode!()

    assert [["set_attr", %{"attr" => ["data-stopping", ""]} = marker] | _] = click
    assert marker["to"] == "#composer-form"
    assert ["push", %{"event" => "stop"}] = List.last(click)

    # Even while the CLI ignores INT/TERM and blocks on the FIFO, Stop settles the UI immediately.
    started_at = System.monotonic_time(:millisecond)
    first |> element("#composer-stop") |> render_click()
    assert_receive {:agent, :idle}, 2_000
    assert System.monotonic_time(:millisecond) - started_at < 2_000
    assert Clay.Agent.status(project.id) == :idle

    {:ok, reloaded, _} = live(conn, ~p"/p/#{project.id}")

    for view <- [first, second, reloaded] do
      refute has_element?(view, "#composer-stop")
      refute has_element?(view, "#composer-form[data-agent-stopping]")
      refute has_element?(view, "#shell-stopping")
      assert has_element?(view, "#chat-entries", "Stopped.")
    end

    assert_push_event(first, "composer:idle", %{})
    assert_push_event(second, "composer:idle", %{})
    release_file(fifo, "finish")
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "Stop and send stops a turn that cannot take the message and sends it as the next turn",
       %{conn: conn, project: project, tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :claude)
    on_exit(fn -> Application.put_env(:clay, :claude, previous) end)
    fifo = Path.join(tmp, "never-finishes")
    blocked_file(fifo)
    first = Path.join(tmp, "first-turn-ran")

    # The first turn waits until Stop interrupts it; the turn the message starts answers.
    Clay.FakeAgentCLI.fake_claude(
      tmp,
      """
      if [ ! -e '#{first}' ]; then
        : > '#{first}'
        echo '{"type":"system","subtype":"init","session_id":"stop-and-send"}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Waiting."}]}}'
        read finish < '#{fifo}'
      fi
      """,
      [Clay.FakeAgentCLI.said("Flat it is."), %{"type" => "result", "is_error" => false}]
    )

    refute Clay.Agent.steers?(project)
    start_supervised!({Clay.Agent, project.id})
    Clay.Chat.subscribe(project.id)
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> form("#composer-form", %{"text" => "Build a handle"}) |> render_submit()
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Waiting."}}, 10_000

    view
    |> form("#composer-form", %{"text" => "Make it flat"})
    |> put_submitter("#composer-stop-send")
    |> render_submit()

    assert_receive {:chat, %{"kind" => "user", "text" => "Make it flat", "id" => id}}
    assert_receive {:chat, %{"kind" => "status", "text" => "Stopped."}}, 10_000
    assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^id]}}, 10_000
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Flat it is."}}, 10_000
  end

  @tag spec: "clay.history.async_sheet"
  test "History opens with loading feedback before its file read finishes", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    fifo = Project.path(project, "history/0001/meta.json")
    blocked_file(fifo)
    view |> element("#menu-history") |> render_click()
    assert has_element?(view, "#history-sheet[data-show=true][role=region]:not([hidden])")
    assert has_element?(view, "#history-loading[role=status][data-detail-loading]:not([hidden])")
    refute has_element?(view, "#history-sheet #revision-1")
    refute has_element?(view, "#history-empty")
    refute has_element?(view, "#history-list")

    release_file(fifo, %{
      "n" => 1,
      "files" => [],
      "label" => "First try",
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "source" => "user"
    })

    render_async(view, 5_000)
    assert has_element?(view, "#revision-1", "First try")
    assert has_element?(view, "#history-loading[hidden]")
  end

  @tag spec: "clay.plugins.async_sheet"
  test "Plugins opens before data and refreshes on completion instead of ticks", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    id = Clay.Plugins.Runs.create(project, "mirror")
    fifo = Path.join(Clay.Plugins.Runs.dir(project, id), "run.json")
    blocked_file(fifo)
    view |> element("#menu-plugins") |> render_click()
    assert has_element?(view, "#plugins-sheet[data-show=true] .k-sheet-skeleton")
    assert has_element?(view, "#plugins-sheet .k-sheet-content:not(:has(*))")
    refute has_element?(view, "#plugins-available")

    run = %{
      "id" => id,
      "title" => "Mirror",
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "status" => "ok",
      "plugin" => "mirror"
    }

    release_file(fifo, run)
    render_async(view, 5_000)
    assert has_element?(view, "#plugin-run-#{id}", "Mirror")
    File.rm!(fifo)
    blocked_file(fifo)

    job = %{
      id: "tick",
      kind: "plugin",
      status: :running,
      stage: "Mirror: Running",
      fraction: 0.5,
      message: nil
    }

    send(view.pid, {:job, job})
    assert has_element?(view, "#plugin-run-#{id}")
    send(view.pid, {:job, %{job | status: :done, fraction: 1.0}})
    refute has_element?(view, "#plugins-available")
    release_file(fifo, Map.put(run, "title", "Refreshed Mirror"))
    render_async(view, 5_000)
    assert has_element?(view, "#plugin-run-#{id}", "Refreshed Mirror")
  end

  @tag spec: "clay.plugins.chat_handoff"
  test "a plugin example explains the handoff and focuses the composer", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#menu-plugins") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#plugin-grow .k-row-sub", "Opens in the chat")
    view |> element("#plugin-grow") |> render_click()
    assert_push_event(view, "composer:focus", %{detent: "medium"})
    assert has_element?(view, "#toast", "Edit and send to run Grow")
    assert has_element?(view, "#composer", "make the knob")
    assert has_element?(view, "#plugins-sheet[data-show=false]")
    refute Enum.any?(Clay.Jobs.list(project.id), &(&1.kind == "plugin"))
  end

  # A real blocked filesystem read makes the loading assertions independent of timing.
  defp blocked_file(fifo) do
    File.mkdir_p!(Path.dirname(fifo))
    assert {_, 0} = System.cmd("mkfifo", [fifo])

    on_exit(fn ->
      run_port("/usr/bin/env", [
        "python3",
        "-c",
        "import os,sys; fd=os.open(sys.argv[1], os.O_RDWR | os.O_NONBLOCK); os.write(fd, b'{}\\n'); os.close(fd)",
        fifo
      ])
    end)
  end

  defp release_file(fifo, value) do
    start_supervised!(
      {Task,
       fn ->
         run_port("/bin/sh", [
           "-c",
           ~S(printf '%s\n' "$2" > "$1"),
           "press-feedback",
           fifo,
           Jason.encode!(value)
         ])
       end},
      id: make_ref()
    )
  end

  defp run_port(executable, args) do
    port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, args: args])
    assert_receive {^port, {:exit_status, 0}}, 5_000
  end
end
