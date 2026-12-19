defmodule ClayWeb.StagePolishTest do
  # shared: workspace and settings are global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest

  alias Clay.{Assembly, History, Projects, Scene, Settings}
  alias Clay.Accounts.Scope

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp, conn: conn} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    user = Clay.AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    {:ok, project} = Projects.create(scope, "Stage Polish")
    _ = Scene.remove_object(project, "main")

    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "base",
          "name" => "Base",
          "role" => "part",
          "color" => "#336699",
          "visible" => true,
          "transform" => %{"translate" => [95, 0, 10], "rotate" => [0, 0, 0]},
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [60, 50, 20]}
        },
        %{
          "id" => "lid",
          "name" => "Lid",
          "role" => "part",
          "color" => "#61a6a6",
          "visible" => true,
          "transform" => %{"translate" => [95, 0, 30], "rotate" => [0, 0, 0]},
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [60, 50, 12]}
        }
      ])

    File.mkdir_p!(Path.join(project.dir, ".clay/out/objects"))
    File.write!(Path.join(project.dir, ".clay/out/objects/base.stl"), "solid b\nendsolid b\n")
    File.write!(Path.join(project.dir, ".clay/out/objects/lid.stl"), "solid l\nendsolid l\n")

    manifest = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "base",
          "name" => "Base",
          "role" => "part",
          "color" => "#336699",
          "visible" => true,
          "url" => "/files/#{project.id}/.clay/out/objects/base.stl?v=1",
          "bbox" => %{"min" => [-30, -25, 0], "max" => [30, 25, 20], "size" => [60, 50, 20]},
          "matrix" => [1, 0, 0, 95, 0, 1, 0, 0, 0, 0, 1, 10, 0, 0, 0, 1]
        },
        %{
          "id" => "lid",
          "name" => "Lid",
          "role" => "part",
          "color" => "#61a6a6",
          "visible" => true,
          "url" => "/files/#{project.id}/.clay/out/objects/lid.stl?v=1",
          "bbox" => %{"min" => [-30, -25, 0], "max" => [30, 25, 12], "size" => [60, 50, 12]},
          "matrix" => [1, 0, 0, 95, 0, 1, 0, 0, 0, 0, 1, 30, 0, 0, 0, 1]
        }
      ]
    }

    File.write!(Assembly.manifest_path(project), Jason.encode!(manifest))
    %{conn: log_in_user(conn, user), user: user, scope: scope, project: project}
  end

  @tag spec: ["clay.studio_feedback.hot_path_reads"]
  test "quick_color swatch repaints part instantly without OpenSCAD render and renders swatch bar in inspector",
       %{conn: conn, project: project} do
    assert length(Clay.Filaments.popular()) >= 8
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=base")
    render_async(view)

    assert has_element?(view, "#quick-swatches-base")
    assert has_element?(view, "#swatch-base-ff6a13")

    view |> element("#swatch-base-ff6a13") |> render_click()

    assert_push_event(view, "viewer:scene", %{
      "objects" => [%{"id" => "base", "color" => "#ff6a13"}, %{"id" => "lid"}]
    })

    refute :sys.get_state(view.pid).socket.assigns.rendering
    assert Scene.get(Scene.load(project), "base").color == "#ff6a13"

    manifest_base =
      Assembly.manifest(project)["objects"] |> Enum.find(&(&1["id"] == "base"))

    assert manifest_base["color"] == "#ff6a13"
  end

  @tag spec: ["clay.studio_composition.event_contract"]
  test "viewer exposes active printer dims and stage_printer switches active printer live",
       %{conn: conn, scope: scope, project: project} do
    {:ok, view, html} = live(conn, ~p"/p/#{project.id}")
    render_async(view)

    assert html =~ "Bambu Lab X1C"
    assert has_element?(view, "#viewer[data-printer]")

    render_hook(view, "stage_printer", %{"printer" => "a1mini"})

    assert_push_event(view, "viewer:printer", %{
      printer: %{"id" => "a1mini", "bed" => [180, 180, 180]}
    })

    assert Settings.default_printer(scope) == "a1mini"
    assert :sys.get_state(view.pid).socket.assigns.stage_printer["id"] == "a1mini"
  end

  @tag spec: ["clay.studio_composition.event_contract", "clay.history.async_sheet"]
  test "auto_arrange lays all printable parts flat and non-overlapping on bed with instant patch and Cmd-Z undo",
       %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_async(view)

    before_base = Scene.get(Scene.load(project), "base").transform["translate"]
    assert before_base == [95, 0, 10]

    render_hook(view, "auto_arrange", %{})

    assert_push_event(view, "viewer:scene", %{
      "objects" => [%{"id" => "base"}, %{"id" => "lid"}]
    })

    refute :sys.get_state(view.pid).socket.assigns.rendering

    after_scene = Scene.load(project)
    [bx, by, bz] = Scene.get(after_scene, "base").transform["translate"]
    [lx, ly, lz] = Scene.get(after_scene, "lid").transform["translate"]
    assert bz == 0.0
    assert lz == 0.0
    assert abs(bx - lx) >= 67.9 or abs(by - ly) >= 57.9

    # Per-gesture undo checkpoint pushed on undo_stack.
    assert [%{} | _] = :sys.get_state(view.pid).socket.assigns.undo_stack

    # Undo restores the exact pre-arrange scene.
    render_hook(view, "undo", %{})
    render_async(view, 10_000)
    assert Scene.get(Scene.load(project), "base").transform["translate"] == [95, 0, 10]
  end

  @tag spec: ["clay.studio_composition.event_contract"]
  test "fit_to_bed pulls an overhanging part inside the active A1 mini bed with undo",
       %{conn: conn, scope: scope, project: project} do
    :ok = Settings.put_preferences(scope, %{"printer" => "a1mini"})
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_async(view)

    # Base is at x=95 (width 60 -> [65, 125]), exceeding A1 mini's ±90 mm edge.
    render_hook(view, "fit_to_bed", %{"id" => "base"})

    assert_push_event(view, "viewer:scene", %{"objects" => _})

    [bx, _by, bz] = Scene.get(Scene.load(project), "base").transform["translate"]
    # Fits cleanly inside [-90, +90] (with width 60 -> center <= 60).
    assert bx <= 60.0 and bx >= -60.0
    assert bz == 0.0
    assert [%{} | _] = :sys.get_state(view.pid).socket.assigns.undo_stack
  end
end
