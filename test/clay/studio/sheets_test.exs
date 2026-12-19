defmodule Clay.Studio.SheetsTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :history
  @moduletag :integration

  alias Clay.{Chat, History, Projects}
  alias Clay.Accounts.Scope
  alias Clay.MCP.{LocalActor, Tools}
  alias Clay.Studio.Cues

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    scope = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, project} = Projects.create(scope, "Structured sheet")
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, project.id}, "sheet-turn")
    {:ok, ref} = Cues.subscribe(scope, project.id)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, workspace)
    end)

    %{
      project: project,
      ref: ref,
      actor: %LocalActor{tenant_id: project.tenant_id, project_id: project.id}
    }
  end

  @tag :clay_py
  @tag spec: [
         "clay.studio_sheets.registration",
         "clay.drafting_sheets.contract",
         "clay.drafting_sheets.agent_sees_it",
         "clay.drafting_pictures.recorded_on_take",
         "clay.drafting_notes.bounded",
         "clay.studio_cues.per_object"
       ]
  test "the real tool retains its PNG result and publishes owned structured data after writing",
       ctx do
    fingerprint = History.fingerprint(ctx.project)

    assert %{isError: false, content: [%{text: text}, %{type: "image", data: bytes}]} =
             Tools.call("draw_sheet", args(), ctx.project.id, ctx.actor)

    assert text =~ "Dimensions: 66 mm"
    cue = await_sheet(ctx.ref)
    assert [picture] = cue.result.pictures
    assert File.regular?(Path.join(ctx.project.dir, picture))
    assert cue.kind == :sheet
    assert cue.feed_id == "main"
    prefix = "/files/#{ctx.project.id}/"
    assert String.starts_with?(cue.result[:sheet], prefix)
    uri = URI.parse(cue.result[:sheet])
    rel = String.replace_prefix(uri.path, prefix, "")
    data = ctx.project.dir |> Path.join(rel) |> File.read!() |> Jason.decode!()
    assert hd(data["views"])["origin"] == [0.0, 0.0, 0.0]
    assert hd(data["views"])["body_bounds"] == [0.0, 0.0, 66.0, 44.0]
    image = URI.parse(cue.result[:image]).path |> String.replace_prefix(prefix, "")
    assert File.read!(Path.join(ctx.project.dir, image)) == Base.decode64!(bytes)
    assert [%{"source" => "draw_sheet", "pictures" => [saved]}] = Chat.history(ctx.project)
    assert File.read!(Path.join(ctx.project.dir, saved)) == Base.decode64!(bytes)
    assert Chat.note_count(ctx.project, ~w(measurement decision assumption problem)) == 0
    assert History.fingerprint(ctx.project) == fingerprint
    export_browser_fixture(ctx.project, data, bytes)
  end

  @tag :clay_py
  @tag spec: "clay.drafting_sheets.contract"
  test "bad origins and nonorthogonal axes refuse without drawing output or a sheet cue", ctx do
    for placement <- [
          %{"origin" => [10_001, 0, 0]},
          %{"origin" => [0, 0]},
          %{"plane" => %{"u" => [1, 0, 0], "v" => [1, 0, 0]}}
        ] do
      spec = args()
      spec = Map.put(spec, "views", [Map.merge(hd(spec["views"]), placement)])
      assert %{isError: true} = Tools.call("draw_sheet", spec, ctx.project.id, ctx.actor)
    end

    assert Chat.history(ctx.project) == []
    assert Path.wildcard(Path.join(ctx.project.dir, ".clay/out/sheets/*")) == []
    {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id)
    assert_receive {:studio_cues, ^ref, page}, 2000
    refute Enum.any?(page.cues, &(&1.kind == :sheet))
  end

  @tag spec: ["clay.studio_sheets.registration", "clay.studio_sheets.fallback"]
  test "production registration preserves millimeters and refuses both mismatch thresholds" do
    script = """
    import assert from 'node:assert/strict'
    import {Box3, Matrix4, Vector3} from './assets/node_modules/three/build/three.module.js'
    import {registration, validateSheet} from './assets/js/studio/sheets.js'
    const view = {origin:[0,0,0], plane:{u:[1,0,0],v:[0,1,0]}, body_bounds:[0,0,100,40], crop:[0,0,1200,600], pixel_origin:[10,590]}
    const box = (x,y,w,h) => new Box3(new Vector3(x,y,0),new Vector3(x+w,y+h,20))
    assert.equal(registration(view, box(0,0,100,40)).ok, true)
    assert.equal(registration({...view, origin:[0,0,100]}, box(0,0,100,40)).ok, false)
    assert.equal(registration(view, box(3,0,100,40)).ok, true)
    assert.equal(registration(view, box(3.01,0,100,40)).ok, false)
    assert.equal(registration(view, box(0,0,100,42)).ok, true)
    assert.equal(registration(view, box(0,0,100,42.01)).ok, false)
    assert.equal(registration(view, box(0,0,104,40)).ok, false)
    const rotated = {...view, origin:[7,8,9], plane:{u:[0,1,0],v:[0,0,1]}}
    const real = new Box3(new Vector3(7,8,9),new Vector3(20,108,49))
    assert.equal(registration(rotated, real).ok,true)
    const c = Math.SQRT1_2
    const diagonal = {...view, plane:{u:[c,c,0],v:[-c,c,0]}}
    assert.equal(registration(diagonal, box(0,0,100,40), new Matrix4().makeRotationZ(Math.PI/4)).ok,true)
    const before = real.clone()
    registration(rotated, real)
    assert.deepEqual(real,before)
    assert.throws(() => validateSheet({version:1, scale_px_per_mm:5,views:[{...view,origin:[Infinity,0,0]}]}))
    assert.throws(() => validateSheet({version:1, scale_px_per_mm:5,views:[{...view,plane:{u:[1,0,0],v:[1,0,0]}}]}))
    """

    {output, rc} =
      System.cmd("node", ["--input-type=module", "-e", script], stderr_to_stdout: true)

    assert rc == 0, output
  end

  defp await_sheet(ref) do
    assert_receive {:studio_cues, ^ref, page}, 5000
    :ok = Cues.ack(ref, page.turn_id, page.through_seq)
    Enum.find(page.cues, &(&1.kind == :sheet and &1.result[:sheet])) || await_sheet(ref)
  end

  defp export_browser_fixture(project, sheet, image) do
    if dir = System.get_env("CLAY_SHEETS_FIXTURES") do
      scene =
        Clay.Scene.from_map(%{
          "version" => 1,
          "objects" => [
            %{
              "id" => "base",
              "name" => "Base",
              "role" => "part",
              "transform" => %{"translate" => [33, 22, 0]},
              "source" => %{"type" => "primitive", "shape" => "box", "size" => [66, 44, 20]}
            }
          ]
        })

      assert :ok = Clay.Scene.save(project, scene)
      assert {:ok, result} = Clay.Assembly.render(project, views: false, broadcast: false)
      row = Enum.find(result.manifest["objects"], &(&1["id"] == "base"))
      manifest = %{result.manifest | "objects" => [Map.put(row, "url", "/files/g1/g1.stl")]}
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "g1.sheet"), Jason.encode!(sheet))
      File.write!(Path.join(dir, "g1.png"), Base.decode64!(image))
      File.cp!(Clay.Assembly.stl_path(project, "base"), Path.join(dir, "g1.stl"))
      File.write!(Path.join(dir, "g1.json"), Jason.encode!(manifest))
    end
  end

  defp args do
    %{
      "title" => "Hinged case, measured in mm",
      "views" => [
        %{
          "name" => "Plan",
          "shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [66, 44], "label" => "Base"}],
          "dims" => [%{"from" => [0, 0], "to" => [66, 0], "offset" => -6}]
        },
        %{
          "name" => "Side",
          "shapes" => [
            %{"type" => "rect", "at" => [0, 0], "size" => [66, 20], "label" => "Base"},
            %{
              "type" => "sweep",
              "pivot" => [66, 20],
              "outline" => [[0, 20], [66, 20], [66, 23], [0, 23]],
              "angle" => [0, 110],
              "label" => "Lid"
            }
          ],
          "dims" => [%{"from" => [0, 0], "to" => [0, 20], "offset" => 8}]
        }
      ]
    }
  end
end
