defmodule ClayWeb.ProjectMultiPartTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag spec: "clay.studio_shell.multi_part_tools"
  @moduletag :tmp_dir

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{Assembly, History, Project, Projects, Scene}

  setup %{tmp_dir: tmp, scope: scope} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    dir = Path.join(tmp, "mp_proj")
    File.mkdir_p!(Path.join(dir, ".clay/out/objects"))
    File.write!(Path.join(dir, ".clay/scene.json"), ~s({"version": 1, "objects": []}))

    project = Projects.get!("mp_proj")

    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "box_a",
          "name" => "Box A",
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]},
          "transform" => %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]}
        },
        %{
          "id" => "box_b",
          "name" => "Box B",
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]},
          "transform" => %{"translate" => [30, 20, 10], "rotate" => [0, 0, 0]}
        },
        %{
          "id" => "box_c",
          "name" => "Box C",
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]},
          "transform" => %{"translate" => [100, 80, 0], "rotate" => [0, 0, 0]}
        }
      ])

    write_manifest!(project)
    {:ok, scoped} = Projects.get(scope, "mp_proj")
    %{project: scoped}
  end

  defp write_manifest!(project) do
    scene = Scene.load(project)

    rows =
      for o <- scene.objects do
        %{
          "id" => o.id,
          "name" => o.name,
          "role" => o.role,
          "visible" => true,
          "url" => "/project-assets/#{project.id}/.clay/out/objects/#{o.id}.stl?v=1",
          "bbox" => %{"min" => [-10, -10, 0], "max" => [10, 10, 20], "size" => [20, 20, 20]},
          "matrix" => Scene.world_matrix(scene, o.id, %{}, 0),
          "anchors" => %{}
        }
      end

    File.write!(
      Project.path(project, "out/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => rows, "negatives" => [], "collisions" => []})
    )
  end

  test "Shift+click multi-selection highlights rows, shows N parts selected bar, and clears cleanly",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/mp_proj?tab=objects")

    render_hook(view, "select", %{"id" => "box_a", "shift" => true})
    render_hook(view, "select", %{"id" => "box_b", "shift" => true})

    assert has_element?(view, "#multi-select-bar", "2 parts selected")
    assert has_element?(view, "#row-box_a[data-selected]")
    assert has_element?(view, "#row-box_b[data-selected]")
    refute has_element?(view, "#row-box_c[data-selected]")
    assert has_element?(view, "#boolean-union")
    assert has_element?(view, "#boolean-subtract")
    refute has_element?(view, "#distribute-x")

    assert_push_event(view, "viewer:select", %{id: "box_a", ids: ["box_a", "box_b"]})

    # Adding a third part reveals Distribute X / Y and hides 2-part Booleans
    render_hook(view, "select", %{"id" => "box_c", "shift" => true})
    assert has_element?(view, "#multi-select-bar", "3 parts selected")
    assert has_element?(view, "#distribute-x")
    assert has_element?(view, "#distribute-y")
    refute has_element?(view, "#boolean-union")

    # Clear button clears selection
    view |> element("#multi-select-clear") |> render_click()
    refute has_element?(view, "#multi-select-bar")
    assert_push_event(view, "viewer:select", %{id: nil, ids: []})
  end

  test "Align & Distribute sync transforms immediately to scene.json and manifest with Cmd-Z undo",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/p/mp_proj?tab=objects")

    render_hook(view, "viewer:selected", %{"id" => "box_a", "ids" => ["box_a", "box_b", "box_c"]})
    assert has_element?(view, "#multi-select-bar", "3 parts selected")

    # Align Z Bottom -> box_b moves from z=10 to z=0 without triggering OpenSCAD render
    view |> element("#align-z-min") |> render_click()

    scene = Scene.load(project)
    assert Scene.get(scene, "box_b").transform["translate"] == [30, 20, 0]

    # Manifest matrix was updated immediately by fast transform sync
    manifest = Assembly.manifest(project)
    row_b = Enum.find(manifest["objects"], &(&1["id"] == "box_b"))
    assert Enum.at(row_b["matrix"], 11) == 0.0

    # Distribute X -> box_b centers halfway between box_a (0) and box_c (100) => x = 50
    view |> element("#distribute-x") |> render_click()
    scene2 = Scene.load(project)
    assert Scene.get(scene2, "box_b").transform["translate"] == [50, 20, 0]

    # Cmd-Z undo reverts Distribute back to x = 30
    render_hook(view, "undo", %{})
    render_async(view, 15_000)
    scene3 = Scene.load(project)
    assert Scene.get(scene3, "box_b").transform["translate"] == [30, 20, 0]
  end

  test "Snap Face-to-Face seats moving part flush against target face with fast sync and undo",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/p/mp_proj?tab=objects")

    render_hook(view, "viewer:snap_face", %{
      "source_id" => "box_a",
      "target_id" => "box_b",
      "source_point" => [10, 0, 10],
      "source_normal" => [1, 0, 0],
      "target_point" => [20, 20, 20],
      "target_normal" => [-1, 0, 0]
    })

    scene = Scene.load(project)
    assert Scene.get(scene, "box_a").transform["translate"] == [10, 20, 10]

    manifest = Assembly.manifest(project)
    row_a = Enum.find(manifest["objects"], &(&1["id"] == "box_a"))
    assert Enum.at(row_a["matrix"], 3) == 10.0
    assert Enum.at(row_a["matrix"], 7) == 20.0
    assert Enum.at(row_a["matrix"], 11) == 10.0

    # Undo restores original position [0, 0, 0]
    render_hook(view, "undo", %{})
    render_async(view, 15_000)
    assert Scene.get(Scene.load(project), "box_a").transform["translate"] == [0, 0, 0]
  end

  @tag spec: "clay.studio_shell.multi_part_tools"
  test "Parts list Shift+click toggles multi-selection in place without jumping into single-part inspector",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/mp_proj?tab=objects")
    assert has_element?(view, "#outliner")

    # First Shift+click selects box_a while keeping the Parts list open (not jumping to inspector).
    render_hook(view, "select", %{"id" => "box_a", "shift" => true})
    assert has_element?(view, "#outliner")
    refute has_element?(view, "#panel-box_a")
    assert_push_event(view, "viewer:select", %{id: "box_a", ids: ["box_a"]})

    # Second Shift+click adds box_b and reveals the multi-select bar.
    render_hook(view, "select", %{"id" => "box_b", "shift" => true})
    assert has_element?(view, "#outliner")
    assert has_element?(view, "#multi-select-bar")
    assert_push_event(view, "viewer:select", %{id: "box_a", ids: ["box_a", "box_b"]})

    # Normal click (without Shift) opens the single-part inspector cleanly.
    render_hook(view, "select", %{"id" => "box_a"})
    assert has_element?(view, "#panel-box_a")
  end

  @tag :clay_py
  test "Direct Union and Subtract booleans produce a clean part with Cmd-Z undo in LiveView",
       %{conn: conn, project: project} do
    # Place box_b overlapping box_a and write watertight STLs
    {:ok, _} =
      Scene.update_object(project, "box_b", %{"transform" => %{"translate" => [10, 0, 0]}})

    write_box_stl!(Project.path(project, "out/objects/box_a.stl"), -10, 10, -10, 10, 0, 20)
    write_box_stl!(Project.path(project, "out/objects/box_b.stl"), -10, 10, -10, 10, 0, 20)
    write_manifest!(project)

    {:ok, view, _html} = live(conn, ~p"/p/mp_proj?tab=objects")
    render_hook(view, "viewer:selected", %{"id" => "box_a", "ids" => ["box_a", "box_b"]})

    view |> element("#boolean-union") |> render_click()
    render_async(view, 15_000)

    scene = Scene.load(project)
    merged = Enum.find(scene.objects, &(&1.name == "Box A + Box B"))

    assert merged,
           "expected merged part, flash=#{inspect(render(view) |> LazyHTML.from_fragment() |> LazyHTML.query("#flash-error") |> LazyHTML.text())}"

    refute Scene.get(scene, "box_a")
    refute Scene.get(scene, "box_b")

    # Cmd-Z undo restores both original boxes
    render_hook(view, "undo", %{})
    render_async(view, 15_000)
    restored = Scene.load(project)
    assert Scene.get(restored, "box_a")
    assert Scene.get(restored, "box_b")
  end

  defp write_box_stl!(path, x0, x1, y0, y1, z0, z1) do
    v = {
      {x0, y0, z0},
      {x1, y0, z0},
      {x1, y1, z0},
      {x0, y1, z0},
      {x0, y0, z1},
      {x1, y0, z1},
      {x1, y1, z1},
      {x0, y1, z1}
    }

    tris = [
      {{0, 0, -1}, 0, 2, 1},
      {{0, 0, -1}, 0, 3, 2},
      {{0, 0, 1}, 4, 5, 6},
      {{0, 0, 1}, 4, 6, 7},
      {{0, -1, 0}, 0, 1, 5},
      {{0, -1, 0}, 0, 5, 4},
      {{0, 1, 0}, 2, 3, 7},
      {{0, 1, 0}, 2, 7, 6},
      {{-1, 0, 0}, 0, 4, 7},
      {{-1, 0, 0}, 0, 7, 3},
      {{1, 0, 0}, 1, 2, 6},
      {{1, 0, 0}, 1, 6, 5}
    ]

    header = String.pad_trailing("test box stl", 80, " ")

    body =
      for {{nx, ny, nz}, a, b, c} <- tris, into: <<>> do
        {ax, ay, az} = elem(v, a)
        {bx, by, bz} = elem(v, b)
        {cx, cy, cz} = elem(v, c)

        <<nx::float-little-32, ny::float-little-32, nz::float-little-32, ax::float-little-32,
          ay::float-little-32, az::float-little-32, bx::float-little-32, by::float-little-32,
          bz::float-little-32, cx::float-little-32, cy::float-little-32, cz::float-little-32,
          0::unsigned-little-16>>
      end

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, <<header::binary-80, length(tris)::unsigned-little-32, body::binary>>)
  end
end
