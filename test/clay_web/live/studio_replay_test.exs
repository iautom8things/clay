defmodule ClayWeb.StudioReplayTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  alias Clay.{Chat, History, Projects}

  setup :register_and_log_in_local_owner
  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    dir = Path.join(tmp, "h2_replay")
    File.mkdir_p!(Path.join(dir, ".clay/workpad"))
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: [], negatives: [], collisions: []})
    )

    File.write!(
      Path.join(dir, ".clay/workpad/kept.png"),
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
      )
    )

    project = Projects.get!("h2_replay")

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    %{project: project, dir: dir}
  end

  @tag spec: [
         "clay.studio_reel.legacy",
         "clay.drafting_pictures.bounded_page",
         "clay.drafting_pictures.outlives_looks",
         "clay.drafting_notes.visible_in_strip",
         "clay.drafting_areas.parameterized_options",
         "clay.drafting_areas.tells_drafts_apart"
       ]
  test "a 200-item old turn keeps all material in lazy nonmodal detail and routes its comment",
       ctx do
    Chat.append(ctx.project, :user, text: "Compare walls")
    turn = Chat.append(ctx.project, :turn_start, backend: "claude")

    question =
      Chat.append(ctx.project, :question,
        text: "Which wall?",
        options: [
          %{label: "Thin wall", image: ".clay/workpad/kept.png"},
          %{label: "Thick wall", image: ".clay/workpad/missing.png"}
        ]
      )

    items =
      for n <- 1..200 do
        Chat.append(ctx.project, :pad_item, %{
          "source" => "variants",
          "summary" => "lid",
          "pictures" => [".clay/workpad/kept.png", ".clay/workpad/missing.png"],
          "area_id" => "old-lid",
          "area_name" => "Old lid",
          "note" => "problem",
          "text" => "Keep the rim clear #{n}",
          "check" => %{"tone" => "warn", "label" => "1 warning"},
          "options" => [
            %{"label" => "Thin", "values" => %{"wall" => 2}, "picture" => 0},
            %{"label" => "Thick", "values" => %{"wall" => 4}, "picture" => 1},
            %{"label" => "Failed", "values" => %{"wall" => 6}, "error" => "Could not build"}
          ]
        })
      end

    Chat.append(ctx.project, :turn_end, turn_id: turn["id"])

    old_comment =
      Chat.append(ctx.project, :pad_comment,
        item: hd(items)["id"],
        text: "Keep the rim",
        state: "received",
        area_name: "Old lid"
      )

    previous_cli = Application.fetch_env(:clay, :claude)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:claude, previous_cli}]) end)
    start_supervised!({Clay.Agent, ctx.project.id})
    Chat.subscribe(ctx.project.id)
    Clay.FakeAgentCLI.start_comment_turn(ctx.project, ctx.dir, "claude", "Keep inspecting")
    before = History.fingerprint(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#talk-history-open")
    assert has_element?(view, "[id^=pad-row-]")
    refute has_element?(view, ".k-activity-tray img")
    refute has_element?(view, "#pad-sheet[role=dialog]")
    refute has_element?(view, "#pad-sheet[data-show=true]")
    view |> element("[id^=pad-row-]") |> render_click()
    assert has_element?(view, "#pad-sheet[role=region][data-show=true]")
    for item <- items, do: assert(has_element?(view, "#pad-item-#{item["id"]}"))
    assigns = :sys.get_state(view.pid).socket.assigns
    refute Map.has_key?(assigns.pad, :items)
    assert assigns.pad.selected["id"] == List.last(items)["id"]
    assert has_element?(view, "#pad-option-#{List.last(items)["id"]}-0", "Thin: wall 2")

    assert has_element?(
             view,
             "#pad-option-#{List.last(items)["id"]}-1 .k-empty",
             "This picture is no longer kept"
           )

    assert has_element?(view, "#pad-option-#{List.last(items)["id"]}-2", "Could not build")
    assert has_element?(view, "#pad-hero .kc-pad-note", "Keep the rim clear 200")
    assert has_element?(view, "#pad-option-#{List.last(items)["id"]}-0-picture[phx-click]")
    assert has_element?(view, "#chapter-question-#{question["id"]}", "Which wall?")
    assert has_element?(view, "#chapter-questions button", "Enlarge question picture")
    assert has_element?(view, "#chapter-questions", "This picture is no longer kept")
    view |> element("#pad-item-#{hd(items)["id"]}-pick") |> render_click()
    assert has_element?(view, "#chapter-comment-#{old_comment["id"]}", "Keep the rim")

    view
    |> form("#pad-comment-form", %{"comment" => %{"text" => "Use the thin wall"}})
    |> render_submit()

    assert Enum.any?(
             Chat.pad_comment_history(ctx.project),
             &(&1["item"] == hd(items)["id"] && &1["text"] == "Use the thin wall")
           )

    assert History.fingerprint(ctx.project) == before
    assert History.list(ctx.project) == []
    view |> element("#chapter-detail-close") |> render_click()
    refute has_element?(view, "#pad-sheet[data-show=true]")
  end

  @tag spec: [
         "clay.drafting_pictures.one_turn_line",
         "clay.drafting_pictures.appears_unprompted",
         "clay.drafting_notes.visible_in_strip"
       ]
  test "the first live note appears as a named chapter and survives Stop without a PNG modal",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    send(view.pid, {:agent, :running})
    start = Chat.append(ctx.project, :turn_start, backend: "claude")

    item =
      Chat.append(ctx.project, :pad_item,
        source: "post_note",
        note: "problem",
        text: "The rim needs space",
        pictures: [],
        area_id: "lid",
        area_name: "Wide lid"
      )

    item_id = item["id"]

    Clay.TestTasks.await_state(view.pid, fn state ->
      match?(%{"pad" => %{"first" => ^item_id}}, state.socket.assigns.turn) and
        is_nil(state.socket.assigns.turn_stream_timer)
    end)

    assert has_element?(view, "#pad-tile-#{item_id}", "Wide lid")
    assert has_element?(view, "#pad-tile-#{item_id}", "Problem")

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#pad-tile-#{item_id}")
           |> LazyHTML.to_tree()
           |> length() == 1

    refute has_element?(view, "#pad-tile-#{item_id} img")
    # The same card retains its material when the requested turn ends.
    send(view.pid, {:chat, %{"kind" => "turn_end", "id" => "end", "turn_id" => start["id"]}})
    assert has_element?(view, "#pad-row-activity-#{start["id"]}", "1 problem")
    view |> element("#pad-row-activity-#{start["id"]}") |> render_click()
    assert has_element?(view, "#pad-hero .kc-pad-note", "The rim needs space")
    assert has_element?(view, "#pad-view-lid", "Wide lid")
    assert has_element?(view, "#pad-item-#{item["id"]}")
    refute has_element?(view, "#pad-sheet .k-sheet-backdrop")
  end

  @tag spec: [
         "clay.studio_reel.history",
         "clay.studio_shell.lazy_history",
         "clay.studio_shell.url_compatibility"
       ]
  test "Talk loads real History only on request and an old deep link keeps explicit restore and Undo",
       ctx do
    assert {:ok, _} = History.checkpoint(ctx.project, "Original cube", "user")
    File.write!(Path.join(ctx.dir, "main.scad"), "cube(20);\n")
    assert {:ok, _} = History.checkpoint(ctx.project, "Bigger cube", "user")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    refute has_element?(view, "[id^=revision-]")
    view |> element("#talk-history-open") |> render_click()
    render_async(view)
    assert has_element?(view, "#revision-1")
    view |> element("#revision-1 [phx-click=history_pick]") |> render_click()
    assert has_element?(view, "#history-restore")
    assert File.read!(Path.join(ctx.dir, "main.scad")) == "cube(20);\n"
    view |> element("#history-restore") |> render_click()
    refute has_element?(view, "#history-confirm")
    render_async(view, 30_000)
    assert File.read!(Path.join(ctx.dir, "main.scad")) == "cube(10);\n"
    assert has_element?(view, "#toast-undo")
    {:ok, linked, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?sheet=history")
    render_async(linked)
    assert has_element?(linked, "#history-sheet[data-show=true] #revision-1")
  end

  @tag spec: ["clay.studio_reel.seek", "clay.studio_reel.chapters", "clay.studio_reel.hover"]
  test "production replay keeps live arrivals, read-only drawing and hover separate from seeking" do
    script = ~S"""
    import assert from "node:assert/strict"
    import {Replay} from "./assets/js/studio/replay.js"
    const old = {objects: [{id: "lid", h: "old", url: "/old.stl"}]}
    const current = {objects: [{id: "lid", h: "current", url: "/current.stl"}]}
    const newest = {objects: [{id: "lid", h: "newest", url: "/newest.stl"}]}
    const viewer = {manifest: current, readOnly: false, state: {selected: null},
      stage: {visible: ["main"], async showFeeds() {}},
      setReadOnly(value) { this.readOnly = value },
      async setScene(value) { this.manifest = value },
      select(id) { this.state.selected = id }}
    const sends = []
    const hook = {viewer, el: {dataset: {}},
      director: {state: {project_id: "owner", feed_id: "main"}, generations: new Map([["main", 1]]), hold() { sends.push("hold") }},
      sheets: {records: new Map(), refresh() {}},}
    const replay = Object.assign(Object.create(Replay.prototype), {hook, viewer,
      epoch: 0, queue: Promise.resolve(), cards: new Map(), targets: new Map(),
      pill: {}, status: {}, slider: {}, adapt() {}})
    const cues = [
      {seq: 1, kind: "tool_started", result: {tool: "render"}},
      {seq: 2, kind: "part_completed", targets: ["lid"], objects: old.objects, result: {h: "current"}},
      {seq: 3, kind: "render_completed", objects: old.objects},
      {seq: 4, kind: "tool_completed", result: {tool: "render"}},
      {seq: 5, kind: "tool_started", result: {tool: "check_fit"}},
      {seq: 6, kind: "tool_failed", result: {tool: "check_fit", error: "No result"}},
      {seq: 7, kind: "tool_started", result: {tool: "check_fit"}},
      {seq: 8, kind: "tool_completed", result: {tool: "check_fit"}},
    ].map(c => ({project_id: "owner", turn_id: "turn", feed_id: "main", generation: 1, result: {}, ...c}))
    replay.json = async url => url.includes("?after=") ? {cues} : {objects: old.objects}
    replay.page({project_id: "owner", turn_id: "turn", cues})
    assert.deepEqual(replay.cards.get("turn").chapters.map(c => c.state), ["done", "failed", "done"])
    const el = {dataset: {replayTurn: "turn", replaySeq: "1"}}
    replay.playhead = 77
    replay.highlight(el)
    assert.equal(viewer.state.selected, "lid")
    assert.equal(replay.playhead, 77)
    replay.clearHighlight()
    assert.equal(viewer.state.selected, null)
    hook.director.generations.clear()
    replay.highlight(el)
    assert.equal(viewer.state.selected, "lid", "completion does not retire unchanged mesh identities")
    replay.clearHighlight()
    viewer.manifest = newest
    replay.highlight(el)
    assert.equal(viewer.state.selected, null, "same ID with different hash cannot highlight")
    viewer.manifest = current
    hook.director.state.feed_id = "draft:other"
    replay.highlight(el)
    assert.equal(viewer.state.selected, null, "same ID from another feed cannot highlight")
    hook.director.state.feed_id = "main"
    await replay.open("turn", 1, "main")
    assert.equal(viewer.readOnly, true)
    assert.deepEqual(viewer.manifest.objects, old.objects)
    assert.equal(replay.pill.hidden, false)
    await replay.live(current)
    await replay.live(newest)
    assert.deepEqual(viewer.manifest.objects, old.objects)
    await replay.back()
    assert.deepEqual(viewer.manifest, newest)
    assert.equal(viewer.readOnly, false)
    assert.equal(replay.pill.hidden, true)
    assert.deepEqual(sends, ["hold"], "replay only holds the director; no server edit or restore")
    await replay.open("turn", 1, "main")
    let release, began
    const gate = new Promise(resolve => release = resolve)
    const started = new Promise(resolve => began = resolve)
    const setScene = viewer.setScene
    viewer.setScene = async value => { viewer.manifest = value; began(); await gate }
    const returning = replay.back()
    await started
    assert.equal(viewer.readOnly, true, "returning keeps old geometry read-only until the newest scene is drawn")
    const arrival = {objects: [{id: "lid", h: "arrived-during-return", url: "/latest.stl"}]}
    await replay.live(arrival)
    release()
    await returning
    assert.deepEqual(viewer.manifest, arrival, "a part arriving during Back to live also wins")
    assert.equal(viewer.readOnly, false)
    viewer.setScene = setScene
    await replay.live(newest)
    replay.json = async () => { throw new Error("Replay is no longer kept") }
    await replay.open("pruned")
    assert.match(replay.status.textContent, /no longer kept/)
    await replay.back()
    assert.deepEqual(viewer.manifest, newest)
    console.log("Replay invariants passed")
    """

    {output, rc} =
      System.cmd(
        "node",
        ["--input-type=module", "-e", script],
        stderr_to_stdout: true
      )

    assert rc == 0, output
    assert output =~ "Replay invariants passed"
  end
end
