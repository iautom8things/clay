defmodule ClayWeb.ProjectCadErgonomicsTest do
  # Direct CAD studio ergonomics: Drop to Bed, Center on Bed, Duplicate,
  # Mirror X/Y/Z, Flatten Bottom, and the ? Keyboard Shortcut cheatsheet modal.
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{History, Projects, Scene}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp, scope: scope} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    dir = Path.join(tmp, "cad_ergo")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, ".clay/scene.json"), ~s({"version": 1, "objects": []}))

    File.write!(
      Path.join(dir, "scan.stl"),
      "solid scan\nendsolid scan\n"
    )

    {:ok, _} =
      Scene.add_objects(Projects.get!("cad_ergo"), [
        %{
          "id" => "block",
          "name" => "Block",
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 20, 10]},
          "transform" => %{"translate" => [25, -18, 12], "rotate" => [0, 0, 0]}
        },
        %{
          "id" => "scan",
          "name" => "Scan",
          "role" => "part",
          "source" => %{"type" => "mesh", "file" => "scan.stl"},
          "transform" => %{"translate" => [0, 0, 5], "rotate" => [0, 0, 0]}
        }
      ])

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "block",
            "bbox" => %{"min" => [-20, -10, 0], "max" => [20, 10, 10], "size" => [40, 20, 10]}
          },
          %{
            "id" => "scan",
            "bbox" => %{"min" => [-15, -15, 0], "max" => [15, 15, 20], "size" => [30, 30, 20]}
          }
        ],
        "negatives" => [],
        "collisions" => []
      })
    )

    {:ok, project} = Projects.get(scope, "cad_ergo")
    %{project: project}
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "inspector shows Quick actions (Drop to bed, Center, Duplicate, Mirror X/Y/Z) and Flatten base only for mesh parts",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/cad_ergo?tab=objects&sel=block")

    assert has_element?(view, "#quick-actions-block")
    assert has_element?(view, "#drop-to-bed-block")
    assert has_element?(view, "#center-on-bed-block")
    assert has_element?(view, "#duplicate-quick-block")
    assert has_element?(view, "#mirror-x-block")
    assert has_element?(view, "#mirror-y-block")
    assert has_element?(view, "#mirror-z-block")
    refute has_element?(view, "#flatten-bottom-block")

    # Switching to the mesh part exposes Flatten base.
    {:ok, view_scan, _html} = live(conn, ~p"/p/cad_ergo?tab=objects&sel=scan")
    assert has_element?(view_scan, "#flatten-bottom-scan")
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "Drop to bed seats lowest point at Z = 0, updates scene.json, records undo checkpoint, and no-ops when already on bed",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/p/cad_ergo?tab=objects&sel=block")

    view |> element("#drop-to-bed-block") |> render_click()

    block = Scene.get(Scene.load(project), "block")
    assert block.transform["translate"] == [25, -18, 0]
    assert has_element?(view, "#toast", "Dropped Block to bed")
    assert has_element?(view, "#undo-button:not([disabled])")

    # Second click is a friendly no-op.
    view |> element("#drop-to-bed-block") |> render_click()
    assert has_element?(view, "#toast", "Block is already on the bed")

    # Undo restores the floating Z = 12 position.
    view |> element("#undo-button") |> render_click()
    render_async(view, 15_000)

    restored = Scene.get(Scene.load(project), "block")
    assert restored.transform["translate"] == [25, -18, 12]
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "Center on bed moves X=0, Y=0 with Z grounded and records undo checkpoint", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/cad_ergo?tab=objects&sel=block")

    view |> element("#center-on-bed-block") |> render_click()

    block = Scene.get(Scene.load(project), "block")
    assert block.transform["translate"] == [0, 0, 0]
    assert has_element?(view, "#toast", "Centered Block on bed")
    assert has_element?(view, "#undo-button:not([disabled])")

    view |> element("#center-on-bed-block") |> render_click()
    assert has_element?(view, "#toast", "Block is already centered on the bed")
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "Duplicate quick action clones part cleanly offset beside original and records undo", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/cad_ergo?tab=objects&sel=block")

    view |> element("#duplicate-quick-block") |> render_click()

    copy = Scene.get(Scene.load(project), "block_2")
    assert copy != nil
    assert copy.name == "Block copy"
    # Original at X=25 with width 40 -> offset by 40 + 10 = 50 -> X=75 (no overlap).
    assert copy.transform["translate"] == [75, -18, 12]
    assert has_element?(view, "#undo-button:not([disabled])")
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "Flatten bottom rejects non-mesh parts gracefully", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/cad_ergo?tab=objects&sel=block")
    render_hook(view, "flatten_bottom", %{"id" => "block"})
    assert has_element?(view, "#toast", "Flatten bottom works on mesh parts and scans.")
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "Keyboard shortcuts modal (?) renders all grouped sections and header trigger", %{
    conn: conn
  } do
    assert Enum.map(ClayWeb.Project.Shortcuts.groups(false), & &1.id) ==
             ~w(cad transform camera selection multicam)

    assert Enum.map(ClayWeb.Project.Shortcuts.groups(true), & &1.id) ==
             ~w(transform camera selection)

    {:ok, view, _html} = live(conn, ~p"/p/cad_ergo")

    assert has_element?(view, "#shortcuts-button[popovertarget='shortcuts-modal']")
    assert has_element?(view, "#menu-shortcuts[data-opens='shortcuts-modal']")
    assert has_element?(view, "#shortcuts-modal[popover='auto']")
    assert has_element?(view, "#shortcuts-group-cad")
    assert has_element?(view, "#shortcuts-group-transform")
    assert has_element?(view, "#shortcuts-group-camera")
    assert has_element?(view, "#shortcuts-group-selection")
    assert has_element?(view, "#shortcuts-group-multicam")
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "project rename updates page_title live on {:project, :changed}, {:project, :agent_changed}, and {:agent, :idle}",
       %{
         conn: conn,
         project: project
       } do
    {:ok, view, _html} = live(conn, ~p"/p/cad_ergo")
    assert page_title(view) =~ project.title

    Clay.Projects.update(project, title: "Renamed Live Box")
    send(view.pid, {:project, :changed})
    _ = render(view)
    assert page_title(view) =~ "Renamed Live Box"

    # Direct project.json edit by an agent syncs both the header pill and page_title on turn idle.
    project_json = Clay.Project.path(project, "project.json")

    project_json
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("title", "Agent Edited Box")
    |> Jason.encode!(pretty: true)
    |> then(&File.write!(project_json, &1))

    send(view.pid, {:agent, :idle})
    _ = render(view)
    assert has_element?(view, ".shell-title-name", "Agent Edited Box")
    assert page_title(view) =~ "Agent Edited Box"

    # Reloads via {:project, :agent_changed} also keep page_title in sync with project.title.
    project_json
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("title", "Switched Agent Box")
    |> Jason.encode!(pretty: true)
    |> then(&File.write!(project_json, &1))

    send(view.pid, {:project, :agent_changed})
    _ = render(view)
    assert has_element?(view, ".shell-title-name", "Switched Agent Box")
    assert page_title(view) =~ "Switched Agent Box"
  end
end
