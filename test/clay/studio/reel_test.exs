defmodule Clay.Studio.ReelTest do
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :history
  alias Clay.{Assembly, Projects}
  alias Clay.Accounts.Scope
  alias Clay.Studio.{Cue, Cues, Reel, ReelRetention}

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    actor = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, project} = Projects.create(actor, "Reel")
    server = start_supervised!({Cues, name: nil})
    %{actor: actor, project: project, server: server}
  end

  defp mesh(project, bytes \\ "old mesh") do
    file = Assembly.stl_path(project, "lid")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file <> ".next", bytes)
    File.rename!(file <> ".next", file)
    %{"h" => h} = Assembly.Stl.publish(file, %{})
    immutable = Assembly.Stl.asset(file, h)

    {immutable,
     %{"id" => "lid", "url" => Clay.Project.url(project, immutable), "h" => h, "matrix" => [1]}}
  end

  defp attrs(row, extra) do
    Map.merge(
      %{
        turn_id: "turn-1",
        feed_id: "main",
        generation: 1,
        kind: :part_completed,
        targets: ["lid"],
        result: row
      },
      extra
    )
  end

  # Recording is queued behind admission. Wait for it, so the direct disk and
  # retention reads below see the cue.
  defp publish(ctx, row, extra \\ %{}) do
    result = Cues.publish(ctx.actor, ctx.project.id, attrs(row, extra), ctx.server)
    :ok = Clay.Studio.ReelWriter.sync()
    result
  end

  defp retained(project, object) do
    relative = object["url"] |> URI.parse() |> Map.fetch!(:path) |> URI.decode()

    {:ok, file} =
      Projects.safe_path(project, String.replace_prefix(relative, "/files/#{project.id}/", ""))

    file
  end

  @triangle """
  solid lid
  facet normal 0 0 1
  outer loop
  vertex 0 0 0
  vertex 1 0 0
  vertex 0 1 0
  endloop
  endfacet
  endsolid lid
  """

  defp sha(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp expire_leases(project) do
    for entry <- ReelRetention.entries(project) do
      :ok =
        ReelRetention.write_json(
          Path.join(entry.dir, "meta.json"),
          Map.put(entry.meta, "lease_until", 0)
        )
    end
  end

  @tag :openscad
  @tag spec: "clay.studio_reel.record"
  test "real draft renders record immutable chapters and settled poses without design revisions",
       ctx do
    turn = "real-draft"
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, turn)
    {:ok, meta} = Clay.Workpad.Drafts.open(ctx.project, "Replay draft")
    draft = Clay.Workpad.Drafts.project(ctx.project, meta)

    scene =
      Clay.Scene.from_map(%{
        "objects" => [
          %{
            "id" => "lid",
            "role" => "part",
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [5, 5, 2]},
            "transform" => %{"translate" => [30, 40, 0]}
          }
        ]
      })

    :ok = Clay.Scene.save(draft, scene)
    baseline = Clay.History.fingerprint(ctx.project)
    assert {:ok, rendered} = Assembly.render(draft, views: false)
    assert {:ok, %{cues: rows}} = Reel.turn(ctx.project, turn)
    part = Enum.find(rows, &(&1["kind"] == "part_completed"))
    assert part["feed_id"] == "draft:#{meta["id"]}"
    assert Enum.any?(rows, &(&1["kind"] == "render_completed"))

    assert {:ok, %{"objects" => [object], "settled" => true}} =
             Reel.frame(ctx.project, turn, part["seq"])

    assert object["matrix"] == hd(rendered.manifest["objects"])["matrix"]
    original = File.read!(retained(ctx.project, object))
    assert object["h"] == Base.encode16(:crypto.hash(:sha256, original), case: :lower)

    [lid] = scene.objects

    :ok =
      Clay.Scene.save(draft, %{
        scene
        | objects: [%{lid | source: Map.put(lid.source, "size", [10, 10, 4])}]
      })

    assert {:ok, _} = Assembly.render(draft, views: false)
    assert {:ok, %{"objects" => [old]}} = Reel.frame(ctx.project, turn, part["seq"])
    assert File.read!(retained(ctx.project, old)) == original

    # The first render_started comes before the draft has any manifest, so its
    # frame is rightly unavailable. The second render's frames show a scene.
    assert {:ok, %{cues: rows}} = Reel.turn(ctx.project, turn)

    for kind <- ["render_started", "render_completed"] do
      %{"seq" => seq} = rows |> Enum.filter(&(&1["kind"] == kind)) |> List.last()
      assert {:ok, %{"objects" => [_ | _]}} = Reel.frame(ctx.project, turn, seq)
    end

    assert Clay.History.fingerprint(ctx.project) == baseline
    refute File.exists?(Path.join(ctx.project.dir, ".clay/history"))
    Registry.unregister(Clay.AgentRegistry, {:studio_turn, ctx.project.id})
    expire_leases(ctx.project)
    assert {:ok, %{turns: 0}} = ReelRetention.sweep(max_bytes: 0)
  end

  @tag spec: "clay.studio_reel.record"
  test "producer pins a part before delivery and settles its matrices after original replacement",
       ctx do
    {source, row} = mesh(ctx.project)
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert {:ok, %{seq: 1, result: ^row}} = publish(ctx, row)
    assert_receive {:studio_cues, ^ref, %{cues: [%{seq: 1}]}}

    assert {:ok, %{"objects" => [object], "settled" => false}} =
             Reel.frame(ctx.project, "turn-1", 1)

    linked = retained(ctx.project, object)
    assert File.stat!(linked).inode == File.stat!(source).inode
    assert File.read!(linked) == "old mesh"

    duplicate =
      struct!(Cue, Map.merge(attrs(row, %{}), %{project_id: ctx.project.id, seq: 1, at_ms: 0}))

    assert {:error, :stale_sequence} = Reel.record(ctx.project, duplicate)
    assert File.read!(linked) == "old mesh"

    final_row = Map.put(row, "matrix", [42])
    manifest = %{version: 2, objects: [final_row]}
    File.write!(Assembly.manifest_path(ctx.project), Jason.encode!(manifest))
    assert {:ok, _} = publish(ctx, %{version: 2}, %{kind: :render_completed})
    assert {:ok, _} = publish(ctx, %{}, %{kind: :turn_completed})
    mesh(ctx.project, "new mesh")
    File.rm!(source)

    assert {:ok, %{"objects" => [%{"matrix" => [42]}], "settled" => true}} =
             Reel.frame(ctx.project, "turn-1", 1)

    assert File.read!(linked) == "old mesh"
    assert {:ok, %{cues: rows}} = Reel.turn(ctx.project, "turn-1")
    assert Enum.map(rows, & &1["seq"]) == [1, 2, 3]

    assert Enum.map(rows, & &1["kind"]) == [
             "part_completed",
             "render_completed",
             "turn_completed"
           ]

    assert {:ok, %{turns: [%{"closed" => true, "started" => started, "accessed" => accessed}]}} =
             Reel.index(ctx.project)

    # Reading the turn above touched `accessed`; the label time stays where recording began.
    assert started < accessed
    expire_leases(ctx.project)
    assert {:ok, %{turns: 0}} = ReelRetention.sweep(max_bytes: 0)
    assert {:error, :unavailable} = Reel.frame(ctx.project, "turn-1", 1)
    refute File.exists?(linked)
  end

  @tag spec: "clay.studio_reel.record"
  test "settlement cannot replace an earlier generation's pose", ctx do
    {_file, row} = mesh(ctx.project)
    assert {:ok, _} = publish(ctx, row)

    File.write!(
      Assembly.manifest_path(ctx.project),
      Jason.encode!(%{version: 7, objects: [Map.put(row, "matrix", [99])]})
    )

    assert {:ok, _} = publish(ctx, %{version: 7}, %{kind: :render_completed, generation: 2})
    assert {:ok, %{"objects" => [%{"matrix" => [99]}]}} = Reel.frame(ctx.project, "turn-1", 2)

    assert {:ok, %{"objects" => [%{"matrix" => [1]}], "settled" => false}} =
             Reel.frame(ctx.project, "turn-1", 1)
  end

  @tag spec: "clay.studio_reel.record"
  test "a real render's start and completion frames show the manifests their cues name", ctx do
    turn = "real-main"
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, turn)
    {_file, row} = mesh(ctx.project)
    File.write!(Assembly.manifest_path(ctx.project), Jason.encode!(%{version: 5, objects: [row]}))

    # A scene that cannot be read stops the render after its start cue, so the
    # manifest that cue names is still there when the writer reaches it.
    File.write!(Clay.Scene.path(ctx.project), "{")
    assert {:error, %{"scene" => _}} = Assembly.render(ctx.project, views: false)
    :ok = Clay.Studio.ReelWriter.sync()

    # A mesh part renders without OpenSCAD, and nothing writes the manifest
    # after the completion cue.
    File.write!(Path.join(ctx.project.dir, "lid.stl"), @triangle)
    lid = %{"id" => "lid", "role" => "part", "source" => %{"type" => "mesh", "file" => "lid.stl"}}
    :ok = Clay.Scene.save(ctx.project, Clay.Scene.from_map(%{"objects" => [lid]}))
    assert {:ok, _} = Assembly.render(ctx.project, views: false)
    :ok = Clay.Studio.ReelWriter.sync()
    assert {:ok, %{cues: rows}} = Reel.turn(ctx.project, turn)

    for kind <- ["render_started", "render_completed"] do
      %{"seq" => seq} = Enum.find(rows, &(&1["kind"] == kind))
      assert {:ok, %{"objects" => [%{"id" => "lid"}]}} = Reel.frame(ctx.project, turn, seq)
    end
  end

  @tag spec: "clay.studio_reel.record"
  test "a render frame recorded after a later render replaced its manifest is unavailable",
       ctx do
    {_file, row} = mesh(ctx.project)
    assert {:ok, _} = publish(ctx, row)

    # The next render's manifest is on disk before the writer records this one.
    File.write!(
      Assembly.manifest_path(ctx.project),
      Jason.encode!(%{version: 3, objects: [Map.put(row, "matrix", [99])]})
    )

    for {kind, seq} <- [render_completed: 2, render_started: 3] do
      assert {:ok, _} = publish(ctx, %{version: 2}, %{kind: kind})
      assert {:error, :unavailable} = Reel.frame(ctx.project, "turn-1", seq)
    end

    assert {:ok, %{"objects" => [%{"matrix" => [1]}]}} = Reel.frame(ctx.project, "turn-1", 1)
  end

  @tag spec: "clay.studio_reel.record"
  test "link refusal and disk-full recording leave the producer's result and delivery intact",
       ctx do
    {_file, row} = mesh(ctx.project)

    for reason <- [:enospc, :eperm] do
      server =
        start_supervised!({Cues, name: nil, reel_opts: [link: fn _, _ -> {:error, reason} end]},
          id: reason
        )

      turn = Atom.to_string(reason)

      assert {:ok, %{result: ^row}} =
               Cues.publish(ctx.actor, ctx.project.id, attrs(row, %{turn_id: turn}), server)

      assert {:ok, %{cues: [%{"objects" => [%{"available" => false, "url" => nil}]}]}} =
               Reel.turn(ctx.project, turn)

      assert {:error, :unavailable} = Reel.frame(ctx.project, turn, 1)
      assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)
      assert_receive {:studio_cues, ^ref, %{cues: [%{result: ^row}]}}
    end

    full =
      start_supervised!(
        {Cues, name: nil, reel_opts: [append: fn _, _ -> {:error, :enospc} end]},
        id: :full_journal
      )

    assert {:ok, %{result: ^row}} =
             Cues.publish(ctx.actor, ctx.project.id, attrs(row, %{turn_id: "full-journal"}), full)

    assert {:error, :unavailable} = Reel.turn(ctx.project, "full-journal")
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], full)
    assert_receive {:studio_cues, ^ref, %{cues: [%{result: ^row}]}}

    # A blocked archive root exercises a real filesystem publication failure.
    File.rm_rf!(Path.join(ctx.project.dir, ".clay/reel"))
    File.write!(Path.join(ctx.project.dir, ".clay/reel"), "blocked")
    assert {:ok, %{result: ^row}} = publish(ctx, row)
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert_receive {:studio_cues, ^ref, %{cues: [%{result: ^row}]}}
  end

  @tag spec: "clay.studio_reel.record"
  test "a partially written disk-full row cannot corrupt the next recorded cue", ctx do
    {_file, row} = mesh(ctx.project)

    append = fn file, bytes ->
      if String.contains?(bytes, "\"seq\":2") do
        File.write!(file, "{\"partial", [:append])
        {:error, :enospc}
      else
        File.write(file, bytes, [:append])
      end
    end

    server = start_supervised!({Cues, name: nil, reel_opts: [append: append]}, id: :partial)
    ctx = %{ctx | server: server}
    assert {:ok, %{seq: 1}} = publish(ctx, row)
    assert {:ok, %{seq: 2, result: ^row}} = publish(ctx, row)
    assert {:ok, %{seq: 3}} = publish(ctx, %{}, %{kind: :turn_completed})
    assert {:ok, %{cues: rows}} = Reel.turn(ctx.project, "turn-1")
    assert Enum.map(rows, & &1["seq"]) == [1, 3]
    assert {:ok, %{"objects" => [object]}} = Reel.frame(ctx.project, "turn-1", 1)
    assert File.read!(retained(ctx.project, object)) == "old mesh"
  end

  @tag spec: "clay.studio_reel.budget"
  test "an active turn truncates at the byte budget while later cues keep their results", ctx do
    limit = 32_000

    server =
      start_supervised!({Cues, name: nil, reel_opts: [sweep_every: 0, rest: 0, max_bytes: limit]},
        id: :bounded
      )

    ctx = %{ctx | server: server}
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, "turn-1")
    {source, row} = mesh(ctx.project)
    assert {:ok, %{seq: 1, result: ^row}} = publish(ctx, row)
    assert {:ok, %{"objects" => [object]}} = Reel.frame(ctx.project, "turn-1", 1)
    file = retained(ctx.project, object)
    inode = File.stat!(file).inode
    File.rm!(source)
    result = %{"text" => String.duplicate("x", 7_000)}

    stopped_bytes =
      Enum.reduce(2..10, nil, fn seq, stopped_bytes ->
        assert {:ok, %{seq: ^seq, result: ^result}} =
                 publish(ctx, result, %{kind: :tool_completed, targets: []})

        bytes = ReelRetention.usage().bytes
        assert bytes <= limit
        if stopped_bytes, do: assert(bytes == stopped_bytes)
        [entry] = ReelRetention.entries(ctx.project)
        if entry.meta["truncated"], do: bytes, else: stopped_bytes
      end)

    assert is_integer(stopped_bytes)

    assert {:ok, %{truncated: true, through_seq: through, cues: rows}} =
             Reel.turn(ctx.project, "turn-1")

    assert through > 1 and through < 10
    assert Enum.map(rows, & &1["seq"]) == Enum.to_list(1..through)
    assert {:ok, %{turns: [%{"truncated" => true}]}} = Reel.index(ctx.project)
    assert {:ok, %{"objects" => [^object]}} = Reel.frame(ctx.project, "turn-1", 1)
    assert File.stat!(file).inode == inode
    assert File.read!(file) == "old mesh"
    assert ReelRetention.usage().bytes == stopped_bytes
    assert {:error, :busy} = ReelRetention.sweep(max_bytes: 0)

    assert {:ok, %{seq: 11, result: %{}}} = publish(ctx, %{}, %{kind: :turn_completed})
    assert {:ok, %{turns: [%{"closed" => true, "truncated" => true}]}} = Reel.index(ctx.project)
    assert {:ok, %{truncated: true, through_seq: ^through}} = Reel.turn(ctx.project, "turn-1")
    Registry.unregister(Clay.AgentRegistry, {:studio_turn, ctx.project.id})
    expire_leases(ctx.project)
    assert {:ok, %{bytes: 0, turns: 0}} = ReelRetention.sweep(max_bytes: 0)
  end

  @tag spec: "clay.studio_reel.budget"
  test "an existing turn reclaims eligible older replay before truncating", ctx do
    server =
      start_supervised!(
        {Cues, name: nil, reel_opts: [sweep_every: 0, rest: 0, max_bytes: 12_000]},
        id: :reclaim
      )

    ctx = %{ctx | server: server}
    extra = %{kind: :tool_completed, targets: [], turn_id: "older"}
    result = %{"text" => String.duplicate("x", 7_000)}
    assert {:ok, _} = publish(ctx, result, extra)
    assert {:ok, _} = publish(ctx, %{}, %{extra | kind: :turn_completed})
    extra = %{extra | turn_id: "turn-1"}
    assert {:ok, _} = publish(ctx, %{"text" => String.duplicate("y", 1_000)}, extra)
    assert length(ReelRetention.entries(ctx.project)) == 2
    assert {:ok, %{seq: 2, result: ^result}} = publish(ctx, result, extra)
    assert {:ok, %{truncated: false, through_seq: 2}} = Reel.turn(ctx.project, "turn-1")
    assert {:error, :unavailable} = Reel.turn(ctx.project, "older")
    assert ReelRetention.usage().bytes <= 12_000
  end

  @tag spec: "clay.studio_reel.budget"
  test "admission includes metadata growth for an existing turn", ctx do
    cue =
      struct!(
        Cue,
        Map.merge(attrs(%{}, %{kind: :tool_completed, targets: []}), %{
          project_id: ctx.project.id,
          seq: 9,
          at_ms: 0
        })
      )

    assert :ok = Reel.record(ctx.project, cue)
    next = %{cue | seq: 10}
    row = next |> Jason.encode!() |> Jason.decode!() |> Map.put("objects", [])
    limit = ReelRetention.usage().bytes + byte_size(Jason.encode!(row)) + 1

    assert {:error, :busy} =
             Reel.record(ctx.project, next, max_bytes: limit, sweep_every: 0, rest: 0)

    assert {:ok, %{truncated: true, through_seq: 9, cues: [%{"seq" => 9}]}} =
             Reel.turn(ctx.project, "turn-1")

    assert ReelRetention.usage().bytes <= limit
  end

  @tag spec: "clay.studio_reel.budget"
  test "an active turn reserves newly retained mesh bytes before accepting another frame", ctx do
    server =
      start_supervised!(
        {Cues, name: nil, reel_opts: [sweep_every: 0, rest: 0, max_bytes: 32_000]},
        id: :mesh_budget
      )

    ctx = %{ctx | server: server}
    {source, row} = mesh(ctx.project, String.duplicate("x", 5_000))
    assert {:ok, %{result: ^row}} = publish(ctx, row)
    assert {:ok, %{"objects" => [object]}} = Reel.frame(ctx.project, "turn-1", 1)
    file = retained(ctx.project, object)
    File.rm!(source)
    {large_source, large_row} = mesh(ctx.project, String.duplicate("y", 40_000))
    links = File.stat!(large_source).links

    assert {:ok, %{seq: 2, result: ^large_row}} = publish(ctx, large_row)
    assert File.stat!(large_source).links == links
    assert File.read!(file) == String.duplicate("x", 5_000)
    assert {:ok, %{truncated: true, through_seq: 1}} = Reel.turn(ctx.project, "turn-1")
    assert {:ok, %{"objects" => [^object]}} = Reel.frame(ctx.project, "turn-1", 1)
    assert {:error, :unavailable} = Reel.frame(ctx.project, "turn-1", 2)
    assert ReelRetention.usage().bytes <= 32_000
  end

  @tag spec: "clay.studio_reel.budget"
  test "draft report JSON retains routed and report-local dependencies transitively", ctx do
    {:ok, meta} = Clay.Workpad.Drafts.open(ctx.project, "Check dependencies")
    draft = Clay.Workpad.Drafts.project(ctx.project, meta)
    {:ok, mask, _} = ReelRetention.store_check(draft, ~s({"facets":[1]}), ".json")
    {:ok, collision, _} = ReelRetention.store_check(draft, "collision mesh", ".stl")
    prefix = "/files/#{ctx.project.id}/.clay/drafts/#{meta["id"]}/.clay/out/checks/"

    nested = %{
      "facet_mask" => %{"path" => Path.relative_to(mask, draft.dir)},
      "collision" => %{"url" => prefix <> Path.basename(collision)}
    }

    {:ok, child, _} = ReelRetention.store_check(draft, Jason.encode!(nested), ".json")
    child_url = prefix <> Path.basename(child)

    {:ok, replay, _} =
      ReelRetention.store_check(
        draft,
        Jason.encode!(%{"first" => %{"url" => child_url}, "replay_url" => child_url}),
        ".json"
      )

    report = Clay.Project.path(draft, "out/mechanics/report.json")
    File.mkdir_p!(Path.dirname(report))
    File.write!(report, Jason.encode!(%{"replay_url" => prefix <> Path.basename(replay)}))
    artifacts = [mask, collision, child, replay]
    for file <- artifacts, do: ReelRetention.release_check(file)
    assert {:ok, %{turns: 0}} = ReelRetention.sweep(max_turns: 0)
    assert Enum.all?(artifacts, &File.regular?/1)
    assert {:error, :busy} = ReelRetention.sweep(max_bytes: 0)

    File.write!(report, "{}")
    assert {:ok, %{turns: 0, bytes: 0}} = ReelRetention.sweep(max_turns: 0)
    refute Enum.any?(artifacts, &File.exists?/1)
  end

  @tag spec: "clay.studio_reel.budget"
  test "report URLs cannot retain foreign, traversing or symlinked check files", ctx do
    {:ok, meta} = Clay.Workpad.Drafts.open(ctx.project, "Unsafe references")
    draft = Clay.Workpad.Drafts.project(ctx.project, meta)
    other_actor = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, foreign} = Projects.create(other_actor, "Foreign checks")
    {:ok, own_file, _} = ReelRetention.store_check(ctx.project, "own mesh", ".stl")
    {:ok, foreign_file, _} = ReelRetention.store_check(foreign, "foreign mesh", ".stl")
    own_relative = Path.relative_to(own_file, ctx.project.dir)
    foreign_relative = Path.relative_to(foreign_file, foreign.dir)
    link = Clay.Project.path(draft, "out/checks/linked.stl")
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(own_file, link)

    urls = [
      "/files/#{foreign.id}/#{foreign_relative}",
      "/files/#{foreign.id}/#{own_relative}",
      "https://example.com/files/#{ctx.project.id}/#{own_relative}",
      "//example.com/files/#{ctx.project.id}/#{own_relative}",
      "/files/#{ctx.project.id}/%2e%2e/#{foreign.slug}/#{foreign_relative}",
      "/files/#{ctx.project.id}/.clay/drafts/#{meta["id"]}/.clay/out/checks/linked.stl"
    ]

    report = Clay.Project.path(draft, "out/scene.json")
    File.mkdir_p!(Path.dirname(report))
    File.write!(report, Jason.encode!(%{"references" => Enum.map(urls, &%{"url" => &1})}))
    # A forged owner must not pin an unrelated artifact in Main either.
    main_report = Clay.Project.path(ctx.project, "out/scene.json")
    File.mkdir_p!(Path.dirname(main_report))
    File.write!(main_report, Jason.encode!(%{"url" => "/files/#{foreign.id}/#{own_relative}"}))
    for file <- [own_file, foreign_file], do: ReelRetention.release_check(file)
    assert {:ok, %{turns: 0, bytes: 0}} = ReelRetention.sweep(max_turns: 0)
    refute File.exists?(own_file)
    refute File.exists?(foreign_file)
  end

  @tag spec: [
         "clay.studio_reel.record",
         "clay.studio_reel.budget",
         "clay.studio_reel.scenario.draft_checks"
       ]
  test "staging a printability mask releases its pin without waiting on the writer, reel lock or sweep",
       ctx do
    {:ok, target} = Projects.create(ctx.actor, "Copy target")
    mesh = "solid lid"
    mask = ~s({"facets":[1,2,3]})
    checked = Clay.Project.path(ctx.project, "out/checks/mask.json")
    File.mkdir_p!(Path.dirname(checked))
    File.write!(checked, mask)
    staged = Clay.Project.path(target, "out/adopt/lid")
    File.mkdir_p!(Path.dirname(staged))
    File.write!(staged <> ".stl", mesh)

    File.write!(
      staged <> ".json",
      Jason.encode!(%{
        "printability" => %{
          "facet_mask" => %{
            "path" => Path.relative_to(checked, ctx.project.dir),
            "h" => sha(mask),
            "mesh_h" => sha(mesh)
          }
        }
      })
    )

    test_pid = self()
    handler = "stage-mask-no-sweep-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :studio, :reel_sweep],
      fn _, _, _, _ -> send(test_pid, :unexpected_sweep) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    writer = Process.whereis(Clay.Studio.ReelWriter)
    :ok = :sys.suspend(writer)
    on_exit(fn -> :sys.resume(writer) end)

    holder =
      start_supervised!(
        {Task,
         fn ->
           ReelRetention.locked(fn ->
             send(test_pid, :reel_lock_held)

             receive do
               :release -> :ok
             end
           end)
         end},
        id: :reel_lock_holder
      )

    assert_receive :reel_lock_held, 5_000

    # A copy stages the mask under the render lock. It must not wait for the writer,
    # the node-wide reel lock, or trigger a sweep.
    task = Task.async(fn -> Assembly.stage_printability_mask(ctx.project, target, "lid") end)
    assert :ok = Task.await(task, 2_000)
    refute_received :unexpected_sweep

    send(holder, :release)
    :ok = :sys.resume(writer)

    checks = Clay.Project.path(target, "out/checks")
    assert [stored] = File.ls!(checks)

    assert %{"printability" => %{"facet_mask" => %{"path" => path}}} =
             Jason.decode!(File.read!(staged <> ".json"))

    assert Path.join(target.dir, path) == Path.join(checks, stored)

    # The staged report owns the check, so it outlives the pin.
    assert {:ok, _} = ReelRetention.sweep()
    assert File.read!(Path.join(checks, stored)) == mask
  end

  @tag spec: "clay.history.settle"
  test "settle waits for queued replay cues to reach disk" do
    # No picture is drawing, so any wait comes from the reel writer.
    assert Task.Supervisor.children(Clay.ThumbSup) == []
    writer = Process.whereis(Clay.Studio.ReelWriter)
    :ok = :sys.suspend(writer)
    on_exit(fn -> :sys.resume(writer) end)

    task = Task.async(fn -> Clay.History.settle() end)
    assert Task.yield(task, 100) == nil

    :ok = :sys.resume(writer)
    assert :ok = Task.await(task)
  end

  @tag spec: ["clay.studio_reel.record", "clay.studio_reel.scenario.draft_checks"]
  test "a published check keeps its pins until the writer has recorded its cue", ctx do
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, "turn-1")
    {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id)
    origin = Assembly.check_context(ctx.project)
    writer = Process.whereis(Clay.Studio.ReelWriter)
    :ok = :sys.suspend(writer)
    on_exit(fn -> :sys.resume(writer) end)

    # Pins belong to the process that stored the check, as in a real fit check.
    task =
      Task.async(fn ->
        {:ok, collision, _} = ReelRetention.store_check(ctx.project, "collision mesh", ".stl")
        inputs = %{"collision" => %{"path" => Path.relative_to(collision, ctx.project.dir)}}
        Assembly.publish_check(ctx.project, "fit", inputs, nil, origin)
      end)

    assert_receive {:studio_cues, ^ref, %{cues: [%{kind: :check}]}}, 2_000
    checks = Clay.Project.path(ctx.project, "out/checks")
    pins = Path.wildcard(Path.join(checks, "*.pin-*"))
    assert length(pins) == 2
    assert {:ok, _} = ReelRetention.sweep()
    assert Enum.all?(pins, &File.exists?/1)

    :ok = :sys.resume(writer)
    url = Task.await(task)
    assert is_binary(url)
    assert Path.wildcard(Path.join(checks, "*.pin-*")) == []
    assert {:ok, %{cues: [row]}} = Reel.turn(ctx.project, "turn-1")
    assert row["result"]["replay_url"] == url

    # The recorded cue owns the check JSON now.
    [json] = Path.wildcard(Path.join(checks, "*.json"))
    assert {:ok, _} = ReelRetention.sweep()
    assert File.exists?(json)
  end

  @tag spec: "clay.studio_reel.budget"
  test "global sweep counts shared exclusively retained inodes once and preserves other artifacts",
       ctx do
    projects =
      for n <- 1..3 do
        {:ok, project} = Projects.create(ctx.actor, "Budget #{n}")
        project
      end

    source = Path.join(ctx.project.dir, "shared.stl")
    File.write!(source, :binary.copy("x", 16_000))
    h = Base.encode16(:crypto.hash(:sha256, File.read!(source)), case: :lower)

    for {project, index} <- Enum.with_index(projects) do
      default? = index == 0
      opts = if default?, do: [], else: [max_turns: 3, sweep_every: to_timeout(minute: 10)]
      alias_file = Path.join(project.dir, "shared.stl")
      File.ln!(source, alias_file)
      row = %{"id" => "shared", "h" => h, "url" => Clay.Project.url(project, alias_file)}

      for n <- 1..if(default?, do: 21, else: 4) do
        cue =
          struct!(
            Cue,
            Map.merge(attrs(row, %{turn_id: "t-#{n}"}), %{
              project_id: project.id,
              seq: 1,
              at_ms: 0
            })
          )

        assert :ok = Reel.record(project, cue, opts)

        assert :ok =
                 Reel.record(project, %{cue | kind: :turn_completed, seq: 2, result: %{}}, opts)
      end

      assert length(ReelRetention.entries(project)) == if(default?, do: 20, else: 3)
      assert {:error, :unavailable} = Reel.frame(project, "t-1", 1)
      File.rm!(alias_file)
    end

    before = ReelRetention.usage().bytes
    File.rm!(source)
    assert ReelRetention.usage().bytes - before == 16_000
    # Each project keeps its own turn limit.
    assert ReelRetention.usage().turns == 26

    protected =
      for relative <- [
            "design.scad",
            ".clay/history/1/source.scad",
            "export/part.stl",
            "connectors/key.stl"
          ] do
        file = Path.join(ctx.project.dir, relative)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, "preserve")
        file
      end

    assert {:ok, %{bytes: bytes, turns: turns}} = ReelRetention.sweep(max_bytes: 17_000)
    assert bytes <= 17_000
    assert turns < 26
    assert Enum.all?(protected, &(File.read!(&1) == "preserve"))
    assert {:ok, %{turns: 0, bytes: 0}} = ReelRetention.sweep(max_bytes: 0)
    assert Enum.all?(protected, &File.regular?/1)
  end

  @tag spec: "clay.studio_reel.budget"
  test "LRU respects reads, leases and active recordings during concurrent prune and source rename",
       ctx do
    {source, row} = mesh(ctx.project)

    for turn <- ["older", "newer"] do
      assert {:ok, _} = publish(ctx, row, %{turn_id: turn})
      assert {:ok, _} = publish(ctx, %{}, %{turn_id: turn, kind: :turn_completed})
    end

    assert {:ok, _} = Reel.frame(ctx.project, "older", 1)
    expire_leases(ctx.project)
    assert {:ok, %{turns: 1}} = ReelRetention.sweep(max_turns: 1)
    assert {:error, :unavailable} = Reel.frame(ctx.project, "newer", 1)

    parent = self()
    supervisor = start_supervised!({Task.Supervisor, name: nil})

    read =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Reel.with_frame(ctx.project, "older", 1, fn frame ->
          send(parent, :reading)
          receive do: (:release -> frame)
        end)
      end)

    assert_receive :reading
    prune = Task.Supervisor.async_nolink(supervisor, fn -> ReelRetention.sweep(max_bytes: 0) end)
    prune_ref = prune.ref
    refute_receive {^prune_ref, _}, 30
    File.rename!(source, source <> ".renamed")
    send(read.pid, :release)
    assert {:ok, %{"objects" => [object]}} = Task.await(read)
    assert {:error, :busy} = Task.await(prune)
    assert File.read!(retained(ctx.project, object)) == "old mesh"
    expire_leases(ctx.project)
    assert {:ok, %{turns: 0}} = ReelRetention.sweep(max_bytes: 0)

    assert {:ok, _} = publish(ctx, row, %{turn_id: "active"})
    assert {:error, :busy} = ReelRetention.sweep(max_bytes: 0)
    assert {:ok, _} = publish(ctx, row, %{turn_id: "refused"})
    # With the default budget there is room; a lowered admission watermark
    # refuses a new recording rather than evict the active turn.
    cue =
      struct!(
        Cue,
        Map.merge(attrs(row, %{turn_id: "no-room"}), %{
          project_id: ctx.project.id,
          seq: 1,
          at_ms: 0
        })
      )

    assert {:error, :busy} = Reel.record(ctx.project, cue, max_turns: 1)
    assert {:error, :unavailable} = Reel.turn(ctx.project, "no-room")
  end

  test "append failures report recording_unavailable and a truncated turn stays refused", ctx do
    cue =
      struct!(
        Cue,
        Map.merge(attrs(%{}, %{kind: :tool_completed, targets: []}), %{
          project_id: ctx.project.id,
          seq: 1,
          at_ms: 0
        })
      )

    assert {:error, :recording_unavailable} =
             Reel.record(ctx.project, cue, append: fn _, _ -> raise "cannot append" end)

    assert :ok = Reel.record(ctx.project, cue)

    assert {:error, :busy} =
             Reel.record(ctx.project, %{cue | seq: 2}, max_bytes: 0, sweep_every: 0, rest: 0)

    assert {:error, :truncated} = Reel.record(ctx.project, %{cue | seq: 3})
  end
end
