defmodule Clay.Studio.CheckCuesTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :history

  alias Clay.{Assembly, Mechanics, Projects, Scene}
  alias Clay.Accounts.Scope
  alias Clay.Scene.Math
  alias Clay.Studio.{Cues, ReelRetention}

  @moduletag :tmp_dir
  @moduletag :openscad
  @moduletag :clay_py
  @moduletag timeout: 180_000

  setup %{tmp_dir: tmp} do
    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    scope = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, project} = Projects.create(scope, "Checked inputs")

    {:ok, _} =
      Registry.register(Clay.AgentRegistry, {:studio_turn, project.id}, Ecto.UUID.generate())

    {:ok, ref} = Cues.subscribe(scope, project.id)

    on_exit(fn ->
      Clay.History.settle()
      Application.put_env(:clay, :workspace, workspace)
    end)

    %{project: project, scope: scope, ref: ref}
  end

  @tag spec: ["clay.studio_sheets.check_replay", "clay.scene.motion_frames"]
  test "a fit check along a tilted anchor publishes a replay that validates", ctx do
    File.write!(Path.join(ctx.project.dir, "stand.scad"), """
    include <.clay/clay.scad>
    clay_anchor("rest", [0, 0, 20], [15, 0, 0]);
    translate([-20, -20, 0]) cube([40, 40, 10]);
    """)

    stand = %{
      "id" => "stand",
      "role" => "part",
      "source" => %{"type" => "scad", "file" => "stand.scad"}
    }

    phone =
      box("phone", [10, 10, 30], %{
        "role" => "fixture",
        "parent" => "stand",
        "anchor" => "rest",
        "motion" => %{"path" => [%{"translate" => [0, 0, 60]}]}
      })

    save(ctx.project, [stand, phone])
    assert {:ok, result} = Assembly.check_fit(ctx.project)
    data = fetch_json(ctx, result["replay_url"])
    assert data["state"] == "measured"
    assert :ok = Assembly.validate_check(ctx.project, data)
  end

  @tag spec: ["clay.studio_sheets.check_replay"]
  test "a fit check with nothing to check publishes no replay", ctx do
    save(ctx.project, [box("base", [20, 20, 20]), box("lid", [20, 20, 2])])
    assert {:ok, result} = Assembly.check_fit(ctx.project)
    assert result["pairs"] == []
    refute Map.has_key?(result, "replay_url")
  end

  @tag spec: [
         "clay.studio_sheets.check_replay",
         "clay.studio_cues.per_object",
         "clay.scene.motion_frames"
       ]
  test "real fit cues bind exact meshes, frames, joint range and immutable collision bytes",
       ctx do
    mover =
      box("tool", [10, 10, 10], %{
        "role" => "fixture",
        "transform" => %{"translate" => [30, 0, 0]},
        "motion" => %{"path" => [%{"translate" => [-25, 0, 0]}]}
      })

    joints = [
      %{
        "id" => "slide",
        "type" => "slide",
        "a" => "tool",
        "b" => "base",
        "axis" => [-1, 0, 0],
        "travel" => [0, 25],
        "retained_by" => "none",
        "purpose" => "The tool slides out along the rail."
      }
    ]

    save(ctx.project, [box("base", [20, 20, 20]), mover], joints)
    assert {:ok, result} = Assembly.check_fit(ctx.project)
    data = fetch_json(ctx, result["replay_url"])
    assert data["state"] == "measured"
    assert :ok = Assembly.validate_check(ctx.project, data)

    assert {:ok, _} =
             Scene.update_object(ctx.project, "base", %{
               "motion" => %{"path" => [%{"translate" => [0, 100, 0]}]}
             })

    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, data)
    current = Assembly.replay_motion(Scene.load(ctx.project), ~w(base tool))

    assert {:error, :unmeasured_or_stale} =
             Assembly.validate_check(ctx.project, Map.put(data, "motion", current))

    assert {:ok, _} = Scene.update_object(ctx.project, "base", %{"motion" => nil})

    # The old sample matrices stay identical along this subdivided straight path.
    assert {:ok, _} =
             Scene.update_object(ctx.project, "tool", %{
               "motion" => %{
                 "path" => for(x <- [-5, -10, -15, -20, -25], do: %{"translate" => [x, 0, 0]})
               }
             })

    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, data)
    current = Assembly.replay_motion(Scene.load(ctx.project), ~w(base tool))

    assert {:error, :unmeasured_or_stale} =
             Assembly.validate_check(ctx.project, Map.put(data, "motion", current))

    assert {:ok, _} = Scene.update_object(ctx.project, "tool", %{"motion" => mover["motion"]})
    [pair] = data["pairs"]
    assert pair["status"] == "interferes"
    assert pair["worst_t"] == result["pairs"] |> hd() |> Map.fetch!("worst_t")
    assert Enum.sort(Map.keys(pair["worst_frames"])) == ~w(base tool)
    [joint] = data["joints"]
    assert joint["travel"] == [0, 25]
    assert joint["axis_w"] == [-1.0, 0.0, 0.0]
    assert length(data["times"]) > 2

    checked = Enum.find(data["objects"], &(&1["id"] == "tool"))
    scene = Scene.load(ctx.project)

    assert checked["frames"] ==
             Enum.map(data["times"], &Scene.world_matrix(scene, "tool", %{}, &1))

    assert checked["h"] == digest(File.read!(Assembly.stl_path(ctx.project, "tool")))
    collision = pair["collision"]
    bytes = fetch(ctx, collision["url"])
    assert digest(bytes) == collision["h"]
    assert get_in(data, ["pairs", Access.at(0), "collision", "path"]) =~ ".clay/out/checks/"
    cue = await_check(ctx.ref, "fit")
    assert cue.result["replay_url"] == result["replay_url"]
    assert byte_size(Jason.encode!(cue.result)) < 8192

    other = Clay.AccountsFixtures.user_fixture()
    assert build_conn() |> log_in_user(other) |> get(collision["url"]) |> response(404)
    assert build_conn() |> log_in_user(other) |> get(result["replay_url"]) |> response(404)
    assert Assembly.check_asset(ctx.project, "/etc/hosts") == nil

    broken =
      put_in(data, ["pairs", Access.at(0), "collision", "url"], "/files/foreign/private.stl")

    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, broken)
    missing = put_in(data, ["pairs", Access.at(0), "collision"], nil)
    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, missing)

    assert {:ok, _} =
             Scene.update_object(ctx.project, "tool", %{
               "transform" => %{"translate" => [100, 0, 0]},
               "motion" => nil
             })

    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, data)
    assert {:ok, clean} = Assembly.check_fit(ctx.project)
    fresh = fetch_json(ctx, clean["replay_url"])
    assert :ok = Assembly.validate_check(ctx.project, fresh)
    assert [%{"status" => "ok", "collision" => nil}] = fresh["pairs"]
    assert fetch(ctx, collision["url"]) == bytes
    complete_turn(ctx)
    assert {:ok, %{bytes: 0, turns: 0}} = Clay.Studio.ReelRetention.sweep(max_bytes: 0)
    refute File.regular?(Path.join(ctx.project.dir, collision["path"]))

    assert build_conn()
           |> log_in_user(ctx.scope.user)
           |> get(result["replay_url"])
           |> response(404)
  end

  @tag spec: [
         "clay.studio_sheets.facet_mask",
         "clay.studio_cues.per_object",
         "clay.print_export.printability_results"
       ]
  test "actual rotated printability mask refuses changed hash or print orientation", ctx do
    save(ctx.project, [box("base", [9, 17, 23])])
    assert {:ok, _} = Assembly.render(ctx.project, views: false)
    rotate = [31, -17, 23]
    assert {:ok, report} = Assembly.printability(ctx.project, "base", rotate)
    cue = await_check(ctx.ref, "printability")
    data = fetch_json(ctx, cue.result["replay_url"])
    mask = data["facet_mask"]
    assert mask["mesh_h"] == report["facet_mask"]["mesh_h"]
    assert mask["facets"] != []
    assert mask["mesh_h"] == digest(File.read!(Assembly.stl_path(ctx.project, "base")))

    assert :ok =
             Assembly.validate_check(ctx.project, data,
               rotate: rotate,
               print_transform: mask["print_transform"]
             )

    assert {:error, :unmeasured_or_stale} =
             Assembly.validate_check(ctx.project, data, rotate: [0, 0, 0])

    assert {:error, :unmeasured_or_stale} =
             Assembly.validate_check(ctx.project, data, print_transform: Math.identity())

    assert File.regular?(report["image"])
    assert {:ok, _} = Map.fetch(Assembly.printability_results(ctx.project), "base")

    for invalid <- [
          put_in(data, ["objects", Access.at(0), "h"], String.duplicate("0", 64)),
          put_in(data, ["facet_mask", "facets"], [-1]),
          put_in(data, ["facet_mask", "normals"], [[0, 0, 2]]),
          put_in(data, ["facet_mask", "print_transform"], List.duplicate(0, 16)),
          put_in(data, ["facet_mask", "rotate"], [0, "NaN", 0])
        ] do
      assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, invalid)
    end

    File.write!(Assembly.stl_path(ctx.project, "base"), "changed geometry")
    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, data)
    url = Assembly.publish_check(ctx.project, "printability", Map.delete(data, "state"))
    assert %{"state" => "unknown"} = fetch_json(ctx, url)
    complete_turn(ctx)
    assert {:ok, %{turns: 0, bytes: remaining}} = Clay.Studio.ReelRetention.sweep(max_turns: 0)
    assert remaining == File.stat!(report["facet_mask"]["path"]).size
    assert File.regular?(report["facet_mask"]["path"])
    File.rm!(Path.join(ctx.project.dir, ".clay/out/objects/base.json"))
    assert {:ok, %{bytes: 0, turns: 0}} = Clay.Studio.ReelRetention.sweep(max_bytes: 0)
    refute File.exists?(report["facet_mask"]["path"])
  end

  @tag spec: [
         "clay.studio_sheets.check_replay",
         "clay.studio_cues.per_object",
         "clay.scene.world_transform_chain"
       ]
  test "mechanics preserves measured assembly order and poses without inventing collision motion",
       ctx do
    save(
      ctx.project,
      [
        box("base", [40, 40, 10]),
        box("block", [10, 10, 10], %{"transform" => %{"translate" => [0, 0, 10]}})
      ],
      [
        %{
          "id" => "sits",
          "type" => "rests",
          "a" => "block",
          "b" => "base",
          "purpose" => "The block rests on the base."
        }
      ]
    )

    assert {:ok, report} = Mechanics.check(ctx.project)
    data = fetch_json(ctx, report["replay_url"])
    assert :ok = Assembly.validate_check(ctx.project, data)
    assert data["sequence"] == report["sequence"]
    assert data["sequence"]["ok"]
    assert data["sequence"]["steps"] != []
    block = Enum.find(data["objects"], &(&1["id"] == "block"))
    assert block["copies"] == Scene.instance_matrices(Scene.load(ctx.project), "block", %{}, 0)
    assert data["worst_t"] == nil
    assert data["collision"] == nil
    assert {:ok, %{"cached" => true, "replay_url" => url}} = Mechanics.check(ctx.project)
    assert url == report["replay_url"]
    cue = await_check(ctx.ref, "assembly")
    assert cue.result["replay_url"] == url

    assert {:ok, _} =
             Scene.update_object(ctx.project, "block", %{
               "motion" => %{"path" => [%{"translate" => [0, 100, 0]}]}
             })

    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, data)
    current = Assembly.replay_motion(Scene.load(ctx.project), ~w(base block))

    assert {:error, :unmeasured_or_stale} =
             Assembly.validate_check(ctx.project, Map.put(data, "motion", current))

    malformed = Map.put(data, "frames", %{"block" => %{"times" => [0], "matrices" => [["NaN"]]}})
    assert {:error, :unmeasured_or_stale} = Assembly.validate_check(ctx.project, malformed)
  end

  @tag spec: [
         "clay.studio_sheets.check_replay",
         "clay.drafting_areas.context_is_frozen",
         "clay.studio_cues.owner_bridge",
         "clay.studio_reel.budget"
       ]
  test "draft context checks expose owned parent routes for JSON and collision artifacts", ctx do
    {:ok, meta} = Clay.Workpad.Drafts.open(ctx.project, "Context check")
    draft = Clay.Workpad.Drafts.project(ctx.project, meta)
    save(draft, [box("base", [20, 20, 20]), box("context", [10, 10, 10], %{"role" => "context"})])
    assert {:ok, result} = Assembly.check_fit(draft)
    data = fetch_json(ctx, result["replay_url"])
    assert :ok = Assembly.validate_check(draft, data)
    [pair] = data["pairs"]
    assert pair["other"] == "context"
    assert pair["status"] == "interferes"
    prefix = "/files/#{ctx.project.id}/.clay/drafts/#{meta["id"]}/"
    assert String.starts_with?(result["replay_url"], prefix)
    assert String.starts_with?(pair["collision"]["url"], prefix)
    collision = pair["collision"]
    bytes = fetch(ctx, collision["url"])
    assert digest(bytes) == collision["h"]
    shown = Clay.Workpad.Drafts.viewer_manifest(ctx.project, meta["id"])
    assert [%{"url" => shown_url}] = shown["collisions"]
    assert shown_url == collision["url"]
    assert fetch(ctx, shown_url) == bytes
    assert URI.parse(shown_url).path == prefix <> collision["path"]

    other = Clay.AccountsFixtures.user_fixture()
    assert build_conn() |> log_in_user(other) |> get(shown_url) |> response(404)
    complete_turn(ctx)
    assert {:ok, %{turns: 0}} = ReelRetention.sweep(max_turns: 0)
    assert [%{"url" => url}] = Assembly.manifest(draft)["collisions"]
    assert url == collision["url"]
    assert fetch(ctx, url) == bytes
    assert File.regular?(Path.join(draft.dir, collision["path"]))

    manifest = Assembly.manifest(draft) |> Map.put("collisions", [])
    File.write!(Assembly.manifest_path(draft), Jason.encode!(manifest))
    assert {:ok, %{bytes: 0, turns: 0}} = ReelRetention.sweep(max_turns: 0)
    refute File.exists?(Path.join(draft.dir, collision["path"]))
    assert build_conn() |> log_in_user(ctx.scope.user) |> get(url) |> response(404)
  end

  @tag spec: ["clay.studio_sheets.check_replay", "clay.studio_reel.budget"]
  test "current draft mechanics replay survives turn eviction until its report drops it", ctx do
    {:ok, meta} = Clay.Workpad.Drafts.open(ctx.project, "Mechanics retention")
    draft = Clay.Workpad.Drafts.project(ctx.project, meta)

    save(
      draft,
      [
        box("base", [40, 40, 10]),
        box("block", [10, 10, 10], %{"transform" => %{"translate" => [0, 0, 10]}})
      ],
      [
        %{
          "id" => "sits",
          "type" => "rests",
          "a" => "block",
          "b" => "base",
          "purpose" => "The block rests on the base."
        }
      ]
    )

    assert {:ok, report} = Mechanics.check(draft)
    data = fetch_json(ctx, report["replay_url"])
    assert data["state"] == "measured"
    assert :ok = Assembly.validate_check(draft, data)
    complete_turn(ctx)
    assert {:ok, %{turns: 0}} = ReelRetention.sweep(max_turns: 0)
    report_path = Clay.Project.path(draft, "out/mechanics/report.json")
    current = File.read!(report_path) |> Jason.decode!()
    assert current["replay_url"] == report["replay_url"]
    assert fetch_json(ctx, current["replay_url"]) == data
    assert :ok = Assembly.validate_check(draft, data)

    File.write!(report_path, Jason.encode!(Map.delete(current, "replay_url")))
    assert {:ok, %{bytes: 0, turns: 0}} = ReelRetention.sweep(max_turns: 0)

    assert build_conn()
           |> log_in_user(ctx.scope.user)
           |> get(report["replay_url"])
           |> response(404)
  end

  @tag spec: ["clay.studio_sheets.check_replay", "clay.studio_cues.envelope"]
  test "unknown inputs keep their initiating call and cannot join a later turn", ctx do
    origin =
      Clay.Workpad.studio_context(ctx.project) |> Map.put(:tool_call_id, Ecto.UUID.generate())

    captured =
      Clay.Workpad.with_studio_tool(origin, fn -> Assembly.check_context(ctx.project) end)

    assert captured.tool_call_id == origin.tool_call_id
    url = Assembly.publish_check(ctx.project, "fit", %{}, nil, captured)
    assert %{"state" => "unknown"} = fetch_json(ctx, url)
    cue = await_check(ctx.ref, "fit")
    assert cue.tool_call_id == origin.tool_call_id
    assert cue.result[:check] == nil
    assert cue.result["state"] == "unknown"
    next = Ecto.UUID.generate()
    Registry.update_value(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, fn _ -> next end)
    Assembly.emit_check(ctx.project, captured, %{"kind" => "fit", "replay_url" => url})
    assert {:ok, nil} = Cues.resume(ctx.ref, nil)
    ref = ctx.ref
    assert_receive {:studio_cues, ^ref, page}
    refute Enum.any?(page.cues ++ page.chapter_cues, &(&1.turn_id == next))
  end

  @tag spec: ["clay.studio_sheets.check_replay", "clay.studio_reel.budget"]
  test "retiring a check turn reclaims its replay sidecar", ctx do
    origin = Assembly.check_context(ctx.project)
    url = Assembly.publish_check(ctx.project, "fit", %{}, nil, origin)
    assert %{"state" => "unknown"} = fetch_json(ctx, url)
    await_check(ctx.ref, "fit")
    complete_turn(ctx)

    rel = URI.parse(url).path |> String.replace_prefix("/files/#{ctx.project.id}/", "")
    path = Path.join(ctx.project.dir, rel)
    assert Clay.Studio.ReelRetention.usage().bytes >= File.stat!(path).size
    assert {:ok, %{bytes: 0, turns: 0}} = Clay.Studio.ReelRetention.sweep(max_bytes: 0)
    refute File.regular?(path)
  end

  @tag spec: "clay.studio_reel.budget"
  test "current report masks count against check admission across projects", ctx do
    alias Clay.Studio.ReelRetention
    bytes = String.duplicate("m", 600)

    assert {:ok, file, _} =
             ReelRetention.store_check(ctx.project, bytes, ".json", max_bytes: 1000)

    report = Path.join(ctx.project.dir, ".clay/out/objects/base.json")
    File.mkdir_p!(Path.dirname(report))

    File.write!(
      report,
      Jason.encode!(%{
        "printability" => %{"facet_mask" => %{"path" => Path.relative_to(file, ctx.project.dir)}}
      })
    )

    assert :ok = ReelRetention.release_check(file)
    assert ReelRetention.usage().bytes == 600
    legacy = Path.join(ctx.project.dir, ".clay/out/printability/base/mask-legacy.json")
    File.mkdir_p!(Path.dirname(legacy))
    File.write!(legacy, "retired mask")
    assert ReelRetention.usage().bytes == 612
    assert {:ok, %{bytes: 600}} = ReelRetention.sweep(max_bytes: 1000)
    refute File.exists?(legacy)
    assert {:ok, second} = Projects.create(ctx.scope, "Other check")

    assert {:error, :busy} =
             ReelRetention.store_check(second, String.duplicate("c", 600), ".stl",
               max_bytes: 1000
             )

    assert File.read!(file) == bytes
    assert Path.wildcard(Path.join(second.dir, ".clay/out/checks/*"), match_dot: true) == []
    File.rm!(report)
    assert {:ok, %{bytes: 0, turns: 0}} = ReelRetention.sweep(max_bytes: 0)
    refute File.exists?(file)
  end

  defp complete_turn(ctx) do
    origin = Assembly.check_context(ctx.project)

    assert {:ok, _} =
             Cues.publish(ctx.scope, ctx.project.id, %{
               turn_id: origin.turn_id,
               feed_id: origin.feed_id,
               generation: origin.generation,
               kind: :turn_completed,
               targets: [],
               result: %{}
             })

    # The writer records the turn's end; retention reads it from disk.
    assert :ok = Clay.Studio.ReelWriter.sync()
  end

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

  defp save(project, objects, joints \\ []),
    do:
      assert(
        :ok == Scene.save(project, Scene.from_map(%{"objects" => objects, "joints" => joints}))
      )

  defp fetch(ctx, url),
    do: build_conn() |> log_in_user(ctx.scope.user) |> get(url) |> response(200)

  defp fetch_json(ctx, url), do: ctx |> fetch(url) |> Jason.decode!()
  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp await_check(ref, kind) do
    assert_receive {:studio_cues, ^ref, page}, 30_000
    assert :ok = Cues.ack(ref, page.turn_id, page.through_seq)

    case Enum.find(page.cues, &(&1.kind == :check and &1.result["kind"] == kind)) do
      nil -> await_check(ref, kind)
      cue -> cue
    end
  end
end
