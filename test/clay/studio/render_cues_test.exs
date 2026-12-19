defmodule Clay.Studio.RenderCuesTest do
  # shared: application config claude, openscad, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :history
  @moduletag :integration
  import Phoenix.LiveViewTest

  alias Clay.{Assembly, Chat, History, Project, Projects, Scene, Workpad}
  alias Clay.Accounts.Scope
  alias Clay.MCP.{LocalActor, Tools}
  alias Clay.Studio.Cues
  alias Clay.Workpad.Drafts

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    workspace = Application.fetch_env!(:clay, :workspace)
    openscad = Application.fetch_env!(:clay, :openscad)
    claude = Application.fetch_env!(:clay, :claude)

    on_exit(fn ->
      Application.put_env(:clay, :openscad, openscad)
      Application.put_env(:clay, :claude, claude)
      Application.put_env(:clay, :workspace, workspace)
      History.settle()
    end)

    Application.put_env(:clay, :workspace, tmp)
    scope = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, project} = Projects.create(scope, "Render cues")

    {:ok, _} =
      Registry.register(Clay.AgentRegistry, {:studio_turn, project.id}, Ecto.UUID.generate())

    {:ok, ref} = Cues.subscribe(scope, project.id)
    Chat.subscribe(project.id)
    supervisor = start_supervised!({Task.Supervisor, name: nil})

    %{
      project: project,
      scope: scope,
      ref: ref,
      supervisor: supervisor,
      tmp: tmp,
      openscad: openscad,
      actor: %LocalActor{tenant_id: project.tenant_id, project_id: project.id}
    }
  end

  @tag :openscad
  @tag spec: ["clay.studio_cues.per_object", "clay.studio_cues.envelope"]
  test "three real objects publish out of order before final geometry and PNG", ctx do
    {:ok, _} = Assembly.render(ctx.project, views: false, broadcast: false)
    active_cli(ctx)
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.scope.user), ~p"/p/#{ctx.project.id}")
    gates = gate(ctx, ~w(slow middle))
    scene(ctx.project, Enum.map(~w(slow fast middle), &part/1))
    task = Task.Supervisor.async_nolink(ctx.supervisor, fn -> Assembly.render(ctx.project) end)
    {fast, rows} = await(ctx.ref, :part_completed, ["fast"])
    assert_push_event(view, "viewer:scene", %{"rendering" => true}, 5000)
    assert fast.result["h"] == digest(File.read!(Assembly.stl_path(ctx.project, "fast")))
    refute File.exists?(Assembly.stl_path(ctx.project, "slow"))
    refute File.exists?(Project.views_png(ctx.project))
    refute Enum.any?(rows, &(&1.kind == :render_completed))
    assert row(Assembly.manifest(ctx.project), "fast")["url"]
    assert row(Assembly.manifest(ctx.project), "slow")["ghost"]
    {:ok, reloaded, _} = live(log_in_user(ctx.conn, ctx.scope.user), ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#viewer[data-rendering=true]")
    assert has_element?(reloaded, "#viewer[data-rendering=true]")

    File.write!(gates["middle"], "go\n")
    {_, rows} = await(ctx.ref, :part_completed, ["middle"], rows)
    refute File.exists?(Assembly.stl_path(ctx.project, "slow"))
    File.write!(gates["slow"], "go\n")
    {_, rows} = await(ctx.ref, :render_completed, [], rows)
    assert {:ok, result} = Task.await(task, 60_000)
    version = result.manifest["version"]
    assert_push_event(view, "viewer:scene", %{"version" => ^version}, 5000)
    assert_push_event(reloaded, "viewer:scene", %{"version" => ^version}, 5000)
    assert has_element?(view, "#viewer[data-rendering=false]")
    assert has_element?(reloaded, "#viewer[data-rendering=false]")
    assert File.regular?(result.views)

    assert Enum.map(Enum.filter(rows, &(&1.kind == :part_completed)), & &1.targets) ==
             [["fast"], ["middle"], ["slow"]]

    assert Enum.map(rows, & &1.seq) == Enum.sort(Enum.map(rows, & &1.seq))

    for id <- ~w(slow fast middle) do
      raw = File.read!(Assembly.stl_path(ctx.project, id))
      assert :zlib.gunzip(File.read!(Assembly.stl_path(ctx.project, id) <> ".gz")) == raw
      assert row(result.manifest, id)["h"] == digest(raw)
    end
  end

  @tag :openscad
  @tag spec: "clay.studio_cues.per_object"
  test "a warm render reports every part without replaying the scene for each cache hit", ctx do
    ids = ~w(base knob lid)
    scene(ctx.project, Enum.map(ids, &part/1))
    assert {:ok, initial} = Assembly.render(ctx.project, views: false, broadcast: false)

    assert {:ok, %{manifest: manifest}} = Assembly.render(ctx.project, views: false)
    {_, cues} = await(ctx.ref, :render_completed, [])
    completed = for %{kind: :part_completed, targets: [id]} <- cues, do: id
    assert Enum.sort(completed) == ids

    for %{kind: :part_completed, targets: [id], result: result} <- cues do
      assert result["h"] == digest(File.read!(Assembly.stl_path(ctx.project, id)))
      assert result["url"] == row(initial.manifest, id)["url"]
    end

    assert_received {:viewer, :scene, ^manifest}
    refute_received {:viewer, :scene, _}
  end

  @tag :openscad
  @tag spec: "clay.studio_cues.per_object"
  test "cached siblings keep the edited scene recoverable until a changed part is ready", ctx do
    parts = Enum.map(~w(fast middle slow), &part/1)
    scene(ctx.project, parts)
    assert {:ok, before} = Assembly.render(ctx.project, views: false, broadcast: false)
    gates = gate(ctx, ~w(middle slow))
    scene(ctx.project, parts, %{"middle" => "cube(6);", "slow" => "cube(7);"})

    task =
      Task.Supervisor.async_nolink(ctx.supervisor, fn ->
        Assembly.render(ctx.project, views: false)
      end)

    {fast, cues} = await(ctx.ref, :part_completed, ["fast"])
    assert fast.result["h"] == row(before.manifest, "fast")["h"]
    assert Assembly.manifest(ctx.project)["rendering"]
    refute_received {:viewer, :scene, _}

    File.write!(gates["middle"], "go\n")
    {middle, _} = await(ctx.ref, :part_completed, ["middle"], cues)
    assert_received {:viewer, :scene, %{"rendering" => true} = partial}
    refute row(partial, "fast")["ghost"]
    assert row(partial, "middle")["h"] == middle.result["h"]
    refute middle.result["h"] == row(before.manifest, "middle")["h"]
    assert row(partial, "slow")["ghost"]
    assert row(partial, "slow")["h"] == row(before.manifest, "slow")["h"]

    File.write!(gates["slow"], "go\n")
    assert {:ok, %{manifest: final}} = Task.await(task, 60_000)
    assert_received {:viewer, :scene, ^final}
    refute_received {:viewer, :scene, _}
    refute Assembly.manifest(ctx.project)["rendering"]
    refute row(final, "slow")["h"] == row(before.manifest, "slow")["h"]
  end

  @tag :openscad
  @tag spec: [
         "clay.studio_cues.per_object",
         "clay.drafting_views.live_updates",
         "clay.drafting_areas.isolated_from_main",
         "clay.studio_cues.owner_bridge"
       ]
  test "a draft streams only labelled parent notifications and owner-rebased cues", ctx do
    {:ok, _} = Assembly.render(ctx.project, views: false, broadcast: false)
    main_manifest = Assembly.manifest(ctx.project)
    active_cli(ctx)
    {:ok, meta} = Drafts.open(ctx.project, "Blue lid")
    draft = Drafts.project(ctx.project, meta)
    {:ok, initial} = Assembly.render(draft, views: false, broadcast: false)
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.scope.user), ~p"/p/#{ctx.project.id}")
    view |> element("#area-#{meta["id"]}") |> render_click()
    initial_version = initial.manifest["version"]
    assert_push_event(view, "viewer:scene", %{"version" => ^initial_version})
    gates = gate(ctx, ["slow"])
    scene(draft, Enum.map(~w(slow fast), &part/1))
    baseline = History.fingerprint(ctx.project)

    task =
      Task.Supervisor.async_nolink(ctx.supervisor, fn -> Assembly.render(draft, views: false) end)

    {fast, rows} = await(ctx.ref, :part_completed, ["fast"])
    assert fast.feed_id == "draft:#{meta["id"]}"
    assert fast.project_id == ctx.project.id
    assert fast.result["url"] =~ "/files/#{ctx.project.id}/.clay/drafts/#{meta["id"]}/"
    refute fast.result["url"] =~ Project.key(draft)
    assert_receive {:area, :rendered, id}, 2000
    assert id == meta["id"]
    refute_receive {:viewer, :scene, _}
    assert Assembly.manifest(ctx.project) == main_manifest
    assert History.fingerprint(ctx.project) == baseline
    assert_push_event(view, "viewer:scene", %{"rendering" => true}, 5000)
    assert has_element?(view, "#viewer[data-rendering=true]")
    File.write!(gates["slow"], "go\n")
    await(ctx.ref, :render_completed, [], rows)
    assert {:ok, final} = Task.await(task, 30_000)
    version = final.manifest["version"]
    assert_push_event(view, "viewer:scene", %{"version" => ^version}, 5000)
    assert has_element?(view, "#viewer[data-rendering=false]")

    foreign = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    assert {:error, :forbidden} = Cues.subscribe(foreign, ctx.project.id)
    assert Workpad.studio_context(%{draft | dir: ctx.project.dir}) == nil
    assert Workpad.studio_context(%{draft | tenant_id: foreign.tenant_id}) == nil
  end

  @tag :openscad
  @tag spec: "clay.studio_cues.per_object"
  test "box-derived anchored objects publish only their settled transform", ctx do
    corner = """
    include <.clay/clay.scad>
    b = clay_box("tool");
    clay_anchor("corner", is_undef(b) ? [0,0,0] : [b[1][0],b[1][1],0]);
    cube([10,10,2]);
    """

    objects = [
      part("frame"),
      box("tool", [20, 10, 5], %{"transform" => %{"translate" => [30, 40, 0]}}),
      box("flag", [2, 2, 2], %{"parent" => "frame", "anchor" => "corner"})
    ]

    scene(ctx.project, objects, %{"frame" => corner})
    assert {:ok, result} = Assembly.render(ctx.project, views: false)
    {_, rows} = await(ctx.ref, :render_completed, [])
    flag = Enum.filter(rows, &(&1.targets == ["flag"]))
    assert [cue] = flag
    assert Enum.at(cue.result["matrix"], 3) == 40.0
    assert Enum.at(cue.result["matrix"], 7) == 45.0
    assert cue.result == row(result.manifest, "flag")
    assert_received {:viewer, :scene, %{"rendering" => true} = partial}
    assert %{"ghost" => true, "url" => nil} = ghost = row(partial, "flag")
    assert Map.take(ghost, ~w(matrix anchors frames times)) == %{}
  end

  @tag :openscad
  @tag spec: "clay.studio_cues.per_object"
  test "an anchor that never settles stays a ghost", ctx do
    scene(
      ctx.project,
      [part("frame"), box("tool", [20, 10, 5], %{"parent" => "frame", "anchor" => "corner"})],
      %{
        "frame" => """
        include <.clay/clay.scad>
        b = clay_box("tool");
        clay_anchor("corner", is_undef(b) ? [0,0,0] : [b[1][0],b[1][1],0]);
        cube([10,10,2]);
        """
      }
    )

    assert {:ok, result} = Assembly.render(ctx.project, views: false)
    {_, rows} = await(ctx.ref, :render_failed, [])
    assert row(result.manifest, "tool")["ghost"]
    refute row(result.manifest, "tool")["url"]
    refute Enum.any?(rows, &(&1.kind == :part_completed and &1.targets == ["tool"]))
  end

  @tag :openscad
  @tag spec: ["clay.studio_cues.per_object", "clay.studio_cues.recovery"]
  test "failed settlement preserves the previous mesh and pose through reload", ctx do
    scene(ctx.project, [
      box("frame", [5, 5, 2]),
      box("tool", [20, 10, 5], %{"transform" => %{"translate" => [70, 40, 0]}})
    ])

    assert {:ok, good} = Assembly.render(ctx.project, views: false, broadcast: false)
    old_frame = row(good.manifest, "frame")
    old_tool = row(good.manifest, "tool")
    frame_path = Clay.Assembly.Stl.asset(Assembly.stl_path(ctx.project, "frame"), old_frame["h"])
    bytes = File.read!(frame_path)
    # Exercise the transition from a pre-hash manifest and mutable URLs too.
    legacy =
      Map.update!(good.manifest, "objects", fn rows ->
        Enum.map(rows, fn row ->
          path = Clay.Assembly.Stl.asset(Assembly.stl_path(ctx.project, row["id"]), row["h"])
          File.rm!(path)
          File.rm!(path <> ".gz")

          row
          |> Map.delete("h")
          |> Map.update!("url", &String.replace(&1, ".#{row["h"]}.stl", ".stl"))
        end)
      end)

    File.write!(Assembly.manifest_path(ctx.project), Jason.encode!(legacy))

    scene(
      ctx.project,
      [part("frame"), box("tool", [20, 10, 5], %{"parent" => "frame", "anchor" => "corner"})],
      %{
        "frame" => """
        include <.clay/clay.scad>
        b = clay_box("tool");
        clay_anchor("corner", is_undef(b) ? [0,0,0] : [b[1][0],b[1][1],0]);
        cube([10,10,2]);
        """
      }
    )

    assert {:ok, result} = Assembly.render(ctx.project, views: false)
    {_, cues} = await(ctx.ref, :render_failed, [])

    for {id, previous} <- [{"frame", old_frame}, {"tool", old_tool}] do
      failed = row(result.manifest, id)
      assert failed["ghost"]
      assert failed["error"] =~ "Anchors did not settle"
      assert Map.take(failed, ~w(url h matrix)) == Map.take(previous, ~w(url h matrix))
      assert row(Assembly.manifest(ctx.project), id) == failed

      assert Enum.any?(
               cues,
               &(&1.kind == :part_failed and &1.targets == [id] and &1.result == failed)
             )
    end

    assert File.read!(frame_path) == bytes
  end

  @tag :openscad
  @tag spec: ["clay.studio_cues.per_object", "clay.studio_cues.recovery"]
  test "a failed object retains labelled last-good bytes in live and reload state", ctx do
    scene(ctx.project, [part("lid")])
    assert {:ok, first} = Assembly.render(ctx.project, views: false)
    await(ctx.ref, :render_completed, [])
    bytes = File.read!(Assembly.stl_path(ctx.project, "lid"))
    File.write!(Path.join(ctx.project.dir, "lid.scad"), "not valid SCAD !!")
    assert {:error, %{"lid" => reason} = failures} = Assembly.render(ctx.project, views: false)
    assert map_size(failures) == 1
    assert reason =~ "ERROR: Parser error: syntax error in file "
    assert reason =~ "lid.scad, line 1"
    assert reason =~ "Can't parse file '#{Path.join(ctx.project.dir, "lid.scad")}'!"
    {failed, _rows} = await(ctx.ref, :part_failed, ["lid"])
    assert failed.result["error"]
    assert failed.result["h"] == row(first.manifest, "lid")["h"]
    assert failed.result["url"] == row(first.manifest, "lid")["url"]
    assert File.read!(Assembly.stl_path(ctx.project, "lid")) == bytes
    assert failed.result == row(Assembly.manifest(ctx.project), "lid")
    {:ok, reconnect} = Cues.subscribe(ctx.scope, ctx.project.id)
    {replayed, _} = await(reconnect, :part_failed, ["lid"])
    assert replayed == failed
  end

  @tag spec: [
         "clay.drafting_notes.post_note_contract",
         "clay.drafting_notes.not_a_step",
         "clay.studio_cues.owner_bridge"
       ]
  test "notes validate an owned feed anchor without adding a tool step", ctx do
    scene(ctx.project, [box("base", [5, 5, 5])])
    {:ok, meta} = Drafts.open(ctx.project, "Lid")
    draft = Drafts.project(ctx.project, meta)
    scene(draft, [box("lid", [2, 2, 2])])

    args = %{
      "kind" => "measurement",
      "text" => "Lid: 2 mm",
      "draft" => meta["id"],
      "anchor" => %{"object" => "lid", "point" => [0, 0, 1]}
    }

    assert %{isError: false, content: [%{text: posted}]} =
             Tools.call("post_note", args, ctx.project.id, ctx.actor)

    assert String.ends_with?(posted, "Posted.")

    {note, rows} = await(ctx.ref, :note, ["lid"])
    assert note.feed_id == "draft:#{meta["id"]}"
    assert note.result.anchor == args["anchor"]
    refute Enum.any?(rows, &(&1.kind in [:tool_started, :tool_completed]))

    assert [%{"anchor" => anchor}] =
             Enum.filter(Chat.history(ctx.project), &(&1["source"] == "post_note"))

    assert anchor == args["anchor"]

    for invalid <- [
          %{"object" => "base"},
          %{"object" => "lid", "point" => [0]},
          %{"object" => "lid", "feed" => "main"}
        ] do
      assert %{isError: true} =
               Tools.call("post_note", %{args | "anchor" => invalid}, ctx.project.id, ctx.actor)

      assert %{isError: true} =
               Clay.MCP.Tools.Workpad.run("post_note", %{args | "anchor" => invalid}, ctx.project)
    end

    assert Enum.count(Chat.history(ctx.project), &(&1["source"] == "post_note")) == 1
  end

  @tag spec: "clay.studio_cues.envelope"
  test "tool success and error are real calls and hosted profiles keep local cues private", ctx do
    assert %{isError: false} = Tools.call("scene", %{}, ctx.project.id, ctx.actor)
    {_, rows} = await(ctx.ref, :tool_completed, [])
    assert Enum.map(rows, & &1.kind) == [:tool_started, :tool_completed]
    assert [call] = rows |> Enum.map(& &1.tool_call_id) |> Enum.uniq()
    assert is_binary(call)

    assert %{isError: true} =
             Tools.call("measure", %{"id" => "missing"}, ctx.project.id, ctx.actor)

    {failed, rows} = await(ctx.ref, :tool_failed, ["missing"])
    assert failed.result.error
    assert Enum.map(rows, & &1.kind) == [:tool_started, :tool_failed]
    assert [failed_call] = rows |> Enum.map(& &1.tool_call_id) |> Enum.uniq()
    assert is_binary(failed_call) and failed_call != call
    refute "post_note" in Tools.worker_profile()
    local = Enum.find(Tools.definitions(), &(&1.name == "post_note"))
    assert local.inputSchema.properties.anchor
  end

  @tag :openscad
  @tag :clay_py
  @tag spec: ["clay.studio_cues.per_object", "clay.studio_cues.envelope"]
  test "a real render carries its initiating call past an interleaved scene tool", ctx do
    scene(ctx.project, [part("lid")])
    gates = gate(ctx, ["lid"])

    task =
      Task.Supervisor.async_nolink(ctx.supervisor, fn ->
        Tools.call("render", %{}, ctx.project.id, ctx.actor)
      end)

    {render, rows} = await(ctx.ref, :render_started, [])
    assert %{isError: false} = Tools.call("scene", %{}, ctx.project.id, ctx.actor)
    {read, rows} = await(ctx.ref, :tool_completed, [], rows)
    assert read.result.tool == "scene"
    assert is_binary(render.tool_call_id)
    assert read.tool_call_id != render.tool_call_id
    File.write!(gates["lid"], "go\n")
    assert %{isError: false} = Task.await(task, 60_000)
    {completed, rows} = await(ctx.ref, :tool_completed, [], rows)
    assert completed.result.tool == "render"

    render_rows = Enum.reject(rows, &(&1.result[:tool] == "scene"))
    assert Enum.any?(render_rows, &(&1.kind == :part_completed))
    assert Enum.any?(render_rows, &(&1.kind == :render_completed))
    assert Enum.all?(render_rows, &(&1.tool_call_id == render.tool_call_id))

    assert {:ok, _} = Assembly.render(ctx.project, views: false)
    {standalone, _} = await(ctx.ref, :render_started, [])
    assert standalone.tool_call_id == nil
  end

  @tag :openscad
  @tag :clay_py
  @tag spec: ["clay.studio_cues.envelope", "clay.studio_reel.cue_chapters"]
  test "pin discovers an uncached anchor and renders the change in one chapter at every reload split",
       ctx do
    {:ok, meta} = Drafts.open(ctx.project, "Pinned lid")
    draft = Drafts.project(ctx.project, meta)

    scene(draft, [part("base"), box("lid", [2, 2, 2])], %{
      "base" => """
      include <.clay/clay.scad>
      clay_anchor("pocket", [0,0,5]);
      cube([10,10,5]);
      """
    })

    refute get_in(Scene.cached_anchors(draft), ["base", "pocket"])

    assert %{isError: false} =
             Tools.call(
               "pin",
               %{"draft" => meta["id"], "id" => "lid", "to" => "base", "anchor" => "pocket"},
               ctx.project.id,
               ctx.actor
             )

    pages = await_tool_pages(ctx.ref)
    rows = Enum.flat_map(pages, &Enum.sort_by(&1.cues ++ &1.chapter_cues, fn row -> row.seq end))
    completed = List.last(rows)
    assert completed.result.tool == "pin"
    assert Enum.count(rows, &(&1.kind == :tool_started)) == 1
    assert Enum.count(rows, &(&1.kind == :tool_completed)) == 1
    renders = Enum.filter(rows, &(&1.kind == :render_started))
    assert length(renders) == 2
    assert renders |> Enum.map(& &1.generation) |> Enum.uniq() |> length() == 2
    assert Enum.count(rows, &(&1.kind == :render_completed)) == 2
    assert Enum.all?(rows, &(&1.feed_id == "draft:#{meta["id"]}"))
    assert is_binary(completed.tool_call_id)
    assert Enum.all?(rows, &(&1.tool_call_id == completed.tool_call_id))

    journal = Path.join(ctx.tmp, "pin-cues.json")
    File.write!(journal, Jason.encode!(%{rows: rows, pages: pages}))

    script = """
    import assert from 'node:assert/strict'
    import {readFileSync} from 'node:fs'
    import {TurnCard} from './assets/js/studio/turn_card.js'
    const {rows, pages} = JSON.parse(readFileSync(process.argv[1], 'utf8'))
    const {project_id: project, turn_id: turn} = rows[0]
    const latest = rows.at(-1).generation
    const page = cues => ({project_id: project, turn_id: turn, from_seq: cues[0].seq, cues})
    const summary = card => ({count: card.count, chapters: card.chapters, active: card.active})
    const live = new TurnCard(project, turn)
    const prefixes = []
    for (const row of rows) {
      live.page(page([row]))
      assert.equal(live.count, 1, `live ${row.kind} generation ${row.generation}`)
      assert.equal(live.chapters[0].tool, 'pin')
      prefixes.push(structuredClone(summary(live)))
    }
    assert.equal(live.chapters[0].state, 'done')
    assert.equal(live.chapters[0].parts, rows.filter(row => row.kind === 'part_completed').length)
    const delivered = new TurnCard(project, turn)
    for (const envelope of pages) {
      delivered.page(envelope)
      assert.equal(delivered.count, 1)
    }
    assert.deepEqual(summary(delivered), summary(live))
    for (let split = 1; split <= rows.length; split++) {
      const reload = new TurnCard(project, turn)
      const head = rows.slice(0, split)
      reload.page({...page(head), snapshot: true,
        cues: head.filter(row => row.generation === latest),
        chapter_cues: head.filter(row => row.generation !== latest)})
      assert.deepEqual(summary(reload), prefixes[split - 1], `snapshot split ${split}`)
      for (const row of rows.slice(split)) {
        reload.page(page([row]))
        reload.page(page([row]))
        assert.deepEqual(summary(reload), prefixes[row.seq - rows[0].seq], `continuation ${row.seq}`)
      }
    }
    """

    assert {_, 0} = System.cmd("node", ["--input-type=module", "-e", script, journal])
  end

  @tag spec: "clay.studio_cues.envelope"
  test "producer scope restores after an exception and cannot cross feeds or turns", ctx do
    started = Workpad.studio_tool(ctx.project, "render", %{}, :start, nil)

    assert_raise RuntimeError, "failed call", fn ->
      Workpad.with_studio_tool(started, fn ->
        assert Workpad.studio_render(ctx.project).tool_call_id == started.tool_call_id
        other_feed = %{started | feed_id: "draft:foreign"}

        Workpad.with_studio_tool(other_feed, fn ->
          refute Map.has_key?(Workpad.studio_render(ctx.project), :tool_call_id)
        end)

        assert Workpad.studio_render(ctx.project).tool_call_id == started.tool_call_id
        raise "failed call"
      end)
    end

    refute Map.has_key?(Workpad.studio_render(ctx.project), :tool_call_id)
    Registry.update_value(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, fn _ -> "next" end)

    Workpad.with_studio_tool(started, fn ->
      refute Map.has_key?(Workpad.studio_render(ctx.project), :tool_call_id)
    end)
  end

  @tag spec: ["clay.studio_cues.envelope", "clay.studio_cues.bounded"]
  test "late tool completion cannot join a newer turn and refused rows are explicit", ctx do
    started = Workpad.studio_tool(ctx.project, "scene", %{}, :start, nil)
    await(ctx.ref, :tool_started, [])
    next_turn = Ecto.UUID.generate()

    Registry.update_value(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, fn _ ->
      next_turn
    end)

    assert Workpad.studio_tool(
             ctx.project,
             "scene",
             %{},
             :end,
             %{isError: false, content: []},
             started
           ) == nil

    assert %{isError: false} = Tools.call("scene", %{}, ctx.project.id, ctx.actor)
    {completed, rows} = await(ctx.ref, :tool_completed, [])
    assert completed.turn_id == next_turn
    assert Enum.all?(rows, &(&1.turn_id == next_turn))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :invalid_cue} =
                 Workpad.studio_emit(
                   Workpad.studio_context(ctx.project),
                   :check,
                   [],
                   String.duplicate("x", 9000)
                 )
      end)

    assert log =~ "[warning]"
  end

  @tag :openscad
  @tag :clay_py
  @tag spec: ["clay.studio_cues.per_object", "clay.studio_cues.owner_bridge"]
  test "real checks, copies and questions emit their actual result and destination", ctx do
    fixture = box("tool", [2, 2, 2]) |> Map.put("role", "fixture")
    scene(ctx.project, [box("base", [10, 10, 10]), fixture])
    assert %{isError: false} = Tools.call("check_fit", %{}, ctx.project.id, ctx.actor)
    {check, _} = await(ctx.ref, :check, [])
    assert check.result.check["label"]

    for picture <- check.result.pictures,
        do: assert(File.regular?(Path.join(ctx.project.dir, picture)))

    {:ok, meta} = Drafts.open(ctx.project, "New lid")
    draft = Drafts.project(ctx.project, meta)
    scene(draft, [box("lid", [5, 5, 2])])

    assert %{isError: false} =
             Tools.call(
               "copy_objects",
               %{"from" => meta["id"], "to" => "main", "objects" => ["lid"]},
               ctx.project.id,
               ctx.actor
             )

    {copied, _} = await(ctx.ref, :copy, ["lid"])
    assert copied.feed_id == "main"
    assert copied.result["from"] == meta["id"]
    assert {:ok, scene} = Scene.read(ctx.project)
    assert Scene.get(scene, "lid")

    question = "Keep this lid?"

    assert %{isError: false} =
             Tools.call(
               "ask_user",
               %{
                 "question" => question,
                 "options" => [%{"label" => "Keep"}, %{"label" => "Change"}]
               },
               ctx.project.id,
               ctx.actor
             )

    {asked, _} = await(ctx.ref, :ask, [])
    assert asked.result["question"] == question

    assert Enum.any?(
             Chat.history(ctx.project),
             &(&1["kind"] == "question" and &1["text"] == question)
           )
  end

  @tag spec: "clay.studio_cues.per_object"
  test "both local CLI protocols emit real turn phase, reply and stop boundaries", ctx do
    import Clay.FakeAgentCLI
    originals = for key <- [:claude, :codex], do: {key, Application.fetch_env(:clay, key)}
    on_exit(fn -> restore_env(originals) end)
    Registry.unregister(Clay.AgentRegistry, {:studio_turn, ctx.project.id})
    pid = start_supervised!({Clay.Agent, ctx.project.id})

    for backend <- ["claude", "codex"] do
      directory = Path.join(ctx.tmp, backend)
      File.mkdir_p!(directory)
      start_comment_turn(ctx.project, directory, backend)
      comment_end(directory, 1, backend)
      assert_receive {:agent, :idle}, 10_000
      {terminal, rows} = await(ctx.ref, :turn_completed, [])
      assert Enum.any?(rows, &(&1.kind == :reply))
      assert Enum.any?(rows, &(&1.kind == :phase))
      assert Enum.all?(rows, &(&1.turn_id == terminal.turn_id))
      assert :ok = Clay.Agent.send_message(ctx.project.id, "Keep working")
      comment_ready()
      Clay.Agent.stop_turn(ctx.project.id)
      assert_receive {:agent, :idle}, 10_000
      await(ctx.ref, :turn_stopped, [])
    end

    assert GenServer.call(pid, :status) == :idle
    assert Workpad.studio_context(ctx.project) == nil
  end

  defp gate(ctx, ids) do
    gates =
      Map.new(ids, fn id ->
        fifo = Path.join(ctx.tmp, "#{id}.fifo")
        {_, 0} = System.cmd("mkfifo", [fifo])
        {id, fifo}
      end)

    cases =
      Enum.map_join(gates, "\n", fn {id, fifo} -> "*#{id}.scad*) read -r token < '#{fifo}' ;;" end)

    wrapper = Path.join(ctx.tmp, "openscad-gated")

    File.write!(wrapper, """
    #!/bin/sh
    case " $* " in
      *--export-format=echo*) exec '#{ctx.openscad}' "$@" ;;
    esac
    case " $* " in
    #{cases}
    esac
    exec '#{ctx.openscad}' "$@"
    """)

    File.chmod!(wrapper, 0o755)
    Application.put_env(:clay, :openscad, wrapper)
    gates
  end

  defp active_cli(ctx) do
    Registry.unregister(Clay.AgentRegistry, {:studio_turn, ctx.project.id})
    start_supervised!({Clay.Agent, ctx.project.id})
    Clay.FakeAgentCLI.start_comment_turn(ctx.project, ctx.tmp)
  end

  defp await(ref, kind, targets, collected \\ []) do
    assert_receive {:studio_cues, ^ref, page}, 30_000
    assert :ok = Cues.ack(ref, page.turn_id, page.through_seq)
    rows = collected ++ page.cues

    case Enum.find(page.cues, &(&1.kind == kind and &1.targets == targets)) do
      nil -> await(ref, kind, targets, rows)
      cue -> {cue, rows}
    end
  end

  defp await_tool_pages(ref, collected \\ []) do
    assert_receive {:studio_cues, ^ref, page}, 30_000
    assert :ok = Cues.ack(ref, page.turn_id, page.through_seq)
    pages = [page | collected]

    if Enum.any?(page.cues ++ page.chapter_cues, &(&1.kind == :tool_completed)),
      do: Enum.reverse(pages),
      else: await_tool_pages(ref, pages)
  end

  defp part(id),
    do: %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => "#{id}.scad"}}

  defp box(id, size, extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => id,
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => size}
        },
        extra
      )

  defp scene(project, objects, sources \\ %{}) do
    for o <- objects,
        o["source"]["type"] == "scad",
        do:
          File.write!(
            Path.join(project.dir, o["source"]["file"]),
            sources[o["id"]] || "cube([5, 5, 5]);"
          )

    Scene.save(project, Scene.from_map(%{"objects" => objects}))
  end

  defp row(manifest, id), do: Enum.find(manifest["objects"], &(&1["id"] == id))
  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
