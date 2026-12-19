defmodule ClayWeb.StudioTurnTest do
  # shared: application config claude, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  alias Clay.{Agent, Chat, History, Projects, Workpad}
  alias ClayWeb.Project.Live.Checks

  setup :register_and_log_in_local_owner
  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    previous =
      for key <- [:workspace, :claude], into: %{}, do: {key, Application.fetch_env!(:clay, key)}

    Application.put_env(:clay, :workspace, tmp)
    dir = Path.join(tmp, "d4_turn")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: [], negatives: [], collisions: []})
    )

    project = Projects.get!("d4_turn")
    fifo = Path.join(tmp, "cli-gate")
    assert {_, 0} = System.cmd("mkfifo", [fifo])
    cli = Path.join(tmp, "cli")
    File.write!(cli, "#!/bin/sh\nread line < '#{fifo}'\n")
    File.chmod!(cli, 0o755)
    Application.put_env(:clay, :claude, cli)
    Projects.update(project, agent_backend: "claude")
    start_supervised!({Agent, project.id})
    Chat.subscribe(project.id)
    assert :ok = Agent.send_message(project.id, "Inspect this design")
    assert_receive {:agent, :running}, 5_000
    context = Workpad.studio_context(project)

    assert context.turn_id ==
             Enum.find(Chat.history(project), &(&1["kind"] == "turn_start"))["id"]

    on_exit(fn ->
      for {key, value} <- previous, do: Application.put_env(:clay, key, value)
      History.settle()
    end)

    %{project: project, context: context}
  end

  defp await_tool_inserts(previous_at, previous_count, total) do
    assert_receive {:trace_ts, _, :call, {Phoenix.LiveView, :stream_insert, [_, :chat, turn, _]},
                    at},
                   3_000

    count = length(turn["tools"])
    assert count > previous_count
    assert count <= total
    assert System.convert_time_unit(at - previous_at, :native, :millisecond) >= 1_000
    if count < total, do: await_tool_inserts(at, count, total)
  end

  # bounded_updates explicitly limits Phoenix stream inserts, including their cadence.
  # Observe this library boundary while the tests retain every tool and rendered chapter.
  defp trace(view) do
    :erlang.trace_pattern({Phoenix.LiveView, :stream_insert, 4}, true, [:local])
    :erlang.trace(view.pid, true, [:call, :monotonic_timestamp])

    on_exit(fn ->
      :erlang.trace_pattern({Phoenix.LiveView, :stream_insert, 4}, false, [:local])
    end)
  end

  @tag spec: ["clay.studio_feedback.bounded_updates", "clay.studio_reel.cue_chapters"]
  test "100 real phase publications and activity ticks never reinsert a turn", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    trace(view)

    for n <- 1..100 do
      Workpad.studio_emit(ctx.context, :phase, [], %{phase: "thinking", tokens: n})

      send(
        view.pid,
        {:agent_activity,
         %{"phase" => "thinking", "tokens" => n, "turn_id" => ctx.context.turn_id}}
      )
    end

    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.activity["tokens"] == 100
    assert assigns.turn["live"]["tokens"] == 100
    assert assigns.turn_stream_timer == nil
    refute_receive {:trace_ts, _, :call, {Phoenix.LiveView, :stream_insert, _}, _}
    refute Map.has_key?(assigns, :studio_history)
    refute Map.has_key?(assigns, :studio_cues)
  end

  @tag spec: "clay.studio_feedback.bounded_updates"
  test "a tool burst retains every tool with inserts at least one second apart", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    trace(view)
    Chat.append(ctx.project, :tool, name: "render", summary: "lid")

    assert_receive {:trace_ts, _, :call, {Phoenix.LiveView, :stream_insert, [_, :chat, first, _]},
                    at},
                   2_000

    assert first["tools"] |> length() == 1

    for _ <- 1..100, do: Chat.append(ctx.project, :tool, name: "render", summary: "lid")
    # A slow producer can span several flushes. Observe all of them through the
    # final tool, and check the cadence of each adjacent pair.
    _ = :sys.get_state(view.pid)
    await_tool_inserts(at, 1, 101)
    assert :sys.get_state(view.pid).socket.assigns.turn_stream_timer == nil
    refute_receive {:trace_ts, _, :call, {Phoenix.LiveView, :stream_insert, _}, _}
  end

  @tag spec: ["clay.studio_reel.cue_chapters", "clay.studio_reel.turn_summary"]
  test "real Workpad failure and retry replay the same pages in a second view and retain picture detail",
       ctx do
    {:ok, first, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    args = %{"id" => "lid"}
    started = Workpad.studio_tool(ctx.project, "render", args, :start, nil)

    Workpad.studio_tool(
      ctx.project,
      "render",
      args,
      :end,
      %{isError: true, content: [%{type: "text", text: "Bad source"}]},
      started
    )

    # A real render generation advances between the failure and its retry.
    Workpad.studio_render(ctx.project)
    started = Workpad.studio_tool(ctx.project, "render", args, :start, nil)

    Workpad.studio_tool(
      ctx.project,
      "render",
      args,
      :end,
      %{isError: false, content: []},
      started
    )

    Chat.append(ctx.project, :tool, name: "render", summary: "lid")

    Chat.append(ctx.project, :pad_item,
      source: "look",
      summary: "lid",
      pictures: [%{path: ".clay/workpad/missing.png", caption: "Retained picture"}]
    )

    Agent.stop_turn(ctx.project.id)
    assert_receive {:agent, :idle}, 5_000
    {:ok, second, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    assert_push_event(
      second,
      "studio:cues",
      %{snapshot: true, cues: current, chapter_cues: historical},
      3_000
    )

    assert Enum.map(historical, & &1.kind) == [:tool_started, :tool_failed]
    cues = Enum.sort_by(current ++ historical, & &1.seq)

    render_hook(first, "studio_resume", %{})

    assert_push_event(
      first,
      "studio:cues",
      %{snapshot: true, cues: ^current, chapter_cues: ^historical},
      3_000
    )

    assert Enum.map(Enum.take(cues, 4), & &1.kind) == [
             :tool_started,
             :tool_failed,
             :tool_started,
             :tool_completed
           ]

    assert Enum.at(cues, 1).result[:error] == "Bad source"
    assert hd(cues).turn_id == ctx.context.turn_id

    assert has_element?(
             first,
             "#chapters-activity-#{ctx.context.turn_id}[data-cue-turn='#{ctx.context.turn_id}']"
           )

    assert has_element?(
             second,
             "#chapters-activity-#{ctx.context.turn_id}[data-cue-turn='#{ctx.context.turn_id}']"
           )

    assert has_element?(second, ".kc-rawlog-name", "render")
    assert has_element?(second, "#pad-row-activity-#{ctx.context.turn_id}")
  end

  @tag spec: "clay.studio_shell.checked_targets"
  test "a checked action binds feed, hash and pose and stale reports cannot produce actions",
       ctx do
    row = %{"id" => "lid", "h" => "sha256", "url" => "/files/lid.sha256.stl", "matrix" => [1, 0]}
    report = %{"input_hash" => "measured", "issues" => [%{"objects" => ["lid"]}]}
    main = Checks.target(ctx.project, "main", [row], report, "lid")
    draft = Checks.target(ctx.project, "draft:d", [row], report, "lid")
    assert main["feed"] == "main"
    assert draft["feed"] == "draft:d"
    assert main["checked_hash"] == "measured"
    assert main["h"] == row["h"]
    assert main["matrix"] == row["matrix"]
    assert Checks.target(ctx.project, "main", [row], Map.put(report, "stale", true), "lid") == nil
    assert Checks.target(ctx.project, "main", [Map.put(row, "ghost", true)], report, "lid") == nil
    assert Checks.target(ctx.project, "main", [row], %{}, "lid") == nil
    assert Checks.target(ctx.project, "main", [row], report, "unknown") == nil
  end

  @tag spec: "clay.studio_shell.checked_targets"
  test "a stale or unmeasured fit pair cannot move the viewer", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    socket = :sys.get_state(view.pid).socket
    pair = %{"other" => "base", "part" => "lid"}
    params = %{"id" => "base", "part" => "lid", "t" => "1"}

    for basis <- [nil, {["old geometry"], []}] do
      stale = Phoenix.Component.assign(socket, fit: %{"pairs" => [pair]}, fit_basis: basis)
      assert {:noreply, ^stale} = Checks.handle_project_event("fit_pair", params, stale)
    end

    assert {:noreply, ^socket} = Checks.handle_project_event("fit_pair", params, socket)
  end

  @tag spec: ["clay.studio_feedback.bounded_updates", "clay.studio_feedback.queued_turn"]
  test "queuing another request preserves the pending tool update", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    trace(view)
    Chat.append(ctx.project, :tool, name: "render", summary: "lid")

    assert_receive {:trace_ts, _, :call,
                    {Phoenix.LiveView, :stream_insert, [_, :chat, %{"tools" => [_]}, _]}, _},
                   2_000

    Chat.append(ctx.project, :tool, name: "look", summary: "lid")
    view |> form("#composer-form", text: "Inspect the base next") |> render_submit()

    assert_receive {:trace_ts, _, :call,
                    {Phoenix.LiveView, :stream_insert, [_, :chat, %{"tools" => tools}, _]}, _},
                   3_000

    assert length(tools) == 2
    assert List.last(tools)["name"] == "look"
    assert :sys.get_state(view.pid).socket.assigns.turn_stream_timer == nil
  end

  @tag spec: ["clay.studio_cues.per_object", "clay.studio_reel.cue_chapters"]
  test "a reused draft advances its saved generation after a fresh runtime counter", ctx do
    {:ok, meta} = Clay.Workpad.Drafts.open(ctx.project, "Saved generation")
    draft = Clay.Workpad.Drafts.project(ctx.project, meta)
    file = Clay.Project.path(draft, "out/studio-generation")
    File.mkdir_p!(Path.dirname(file))
    # Simulate a previous runtime's saved counter exceeding this runtime's counter.
    previous = 8_000_000_000_000_000
    File.write!(file, Integer.to_string(previous))
    old = Workpad.studio_context(draft)
    assert old.turn_id == ctx.context.turn_id
    assert old.feed_id == "draft:" <> meta["id"]
    Workpad.studio_emit(old, :tool_started, ["lid"], %{tool: "render"})
    current = Workpad.studio_render(draft)
    assert current.generation > previous
    assert :ok = Workpad.studio_emit(current, :render_started, ["lid"], %{})
    assert Workpad.studio_context(draft).generation == current.generation
  end

  @tag spec: ["clay.studio_feedback.bounded_updates", "clay.drafting_rule.thinking_progress"]
  test "a requested turn reports its long thinking milestone without a turn reinsert", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    trace(view)
    since = System.system_time(:millisecond) - 91_000

    send(
      view.pid,
      {:agent_activity,
       %{
         "phase" => "thinking",
         "since" => since,
         "tokens" => 32_400,
         "turn_id" => ctx.context.turn_id
       }}
    )

    send(view.pid, {:thinking_due, since})

    assert_push_event(view, "turn:activity", %{
      long: true,
      label: "Working out the design",
      detail: ["Thinking it through · 32k tokens", ^since]
    })

    refute_receive {:trace_ts, _, :call, {Phoenix.LiveView, :stream_insert, _}, _}
  end
end
