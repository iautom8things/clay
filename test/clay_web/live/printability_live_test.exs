defmodule ClayWeb.PrintabilityLiveTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest

  alias Clay.{Assembly, Project, Projects, Scene}
  alias Clay.MCP.{LocalActor, Tools}

  setup :register_and_log_in_local_owner

  setup do
    workspace = Application.fetch_env!(:clay, :workspace)
    dir = Path.join(System.tmp_dir!(), "clay-printability-live-#{Ecto.UUID.generate()}")
    File.mkdir_p!(dir)
    Application.put_env(:clay, :workspace, dir)
    {:ok, project} = Projects.create("Printability review")
    project = Projects.update(project, auto_title: false, move_folder: false)
    :ok = Scene.save(project, %Scene{})

    {:ok, _} =
      Scene.put_object(project, %{
        "id" => "box",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 15, 10]}
      })

    on_exit(fn ->
      Clay.History.settle()
      Application.put_env(:clay, :workspace, workspace)
      File.rm_rf(dir)
    end)

    %{project: project}
  end

  @tag :openscad
  @tag spec: ["clay.print_export.printability_results", "clay.drafting_pictures.check_badges"]
  test "a rotated agent check notifies the page and keeps its checked pose after remount",
       %{conn: conn, project: project} do
    assert {:ok, _} = Assembly.render(project, views: false)
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=box")
    assert has_element?(view, "#printability-box", "Printability not checked")
    Clay.Chat.subscribe(project.id)
    actor = %LocalActor{tenant_id: project.tenant_id, project_id: project.id}

    result =
      Tools.call("printability", %{"id" => "box", "rotate" => [90, 0, 0]}, project.id, actor)

    refute result.isError, inspect(result)
    assert_received {:printability, :updated}

    assert_received {:chat,
                     %{"kind" => "pad_item", "check" => %{"label" => "Prints in checked pose"}}}

    assert {:ok, saved} = Assembly.printability_results(project)["box"]
    assert saved["rotate"] == [90, 0, 0]
    assert File.regular?(saved["image"])
    metadata = project |> Project.path("out/objects/box.json") |> File.read!() |> Jason.decode!()
    assert saved["render_key"] == metadata["key"]
    assert has_element?(view, "#printability-box", "Prints in checked pose")
    assert has_element?(view, "#printability-box", "X 90° · Y 0° · Z 0°")
    refute has_element?(view, "#printability-box", "Prints as it is")

    {:ok, reloaded, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=box")
    assert has_element?(reloaded, "#printability-box", "Prints in checked pose")
    assert has_element?(reloaded, "#printability-box", "X 90° · Y 0° · Z 0°")
    refute has_element?(reloaded, "#printability-box", "Prints as it is")
    assert {:ok, _} = Assembly.render(project, views: false)
    assert has_element?(reloaded, "#printability-box", "X 90° · Y 0° · Z 0°")

    mismatched = put_in(metadata, ["printability", "render_key"], "another-render")
    File.write!(Project.path(project, "out/objects/box.json"), Jason.encode!(mismatched))
    assert Assembly.printability_results(project) == %{}
    {:ok, mismatched_view, _} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=box")
    assert has_element?(mismatched_view, "#printability-box", "Printability not checked")

    result = Tools.call("printability", %{"id" => "box"}, project.id, actor)
    refute result.isError, inspect(result)
    assert has_element?(reloaded, "#printability-box", "Prints as it is")
    refute has_element?(reloaded, "#printability-box", "X 90°")
    assert {:ok, original_pose} = Assembly.printability_results(project)["box"]
    assert original_pose["rotate"] == [0, 0, 0]

    {:ok, _} = Scene.update_object(project, "box", %{"source" => %{"size" => [30, 15, 10]}})
    assert {:ok, _} = Assembly.render(project, views: false)
    assert has_element?(reloaded, "#printability-box", "Printability not checked")
    assert Assembly.printability_results(project) == %{}
    File.write!(Project.path(project, "out/objects/box.json"), "broken")
    assert Assembly.printability_results(project) == %{}
  end

  @tag :openscad
  @tag spec: "clay.print_export.printability_results"
  test "the inspector identifies the rotated pose when the native check has issues", %{
    project: project
  } do
    assert {:ok, _} = Scene.update_object(project, "box", %{"source" => %{"size" => [1, 15, 10]}})
    assert {:ok, _} = Assembly.render(project, views: false)
    assert {:ok, report} = Assembly.printability(project, "box", [0, 0, 90])
    assert report["issues"] != []

    html =
      render_component(&ClayWeb.SceneComponents.objects_tab/1,
        objects: Scene.load(project).objects,
        selected: "box",
        scene_error: nil,
        anchors: %{},
        bboxes: %{},
        library: [],
        fit: nil,
        fit_stale: false,
        fit_focus: 0,
        fit_pick: nil,
        printability: %{"box" => {:ok, report}},
        project: project,
        frames: nil,
        fit_claims: nil,
        issues: %{},
        gaps: %{}
      )

    row =
      html |> LazyHTML.from_fragment() |> LazyHTML.query("#printability-box") |> LazyHTML.text()

    assert row =~ "to look at"
    assert row =~ "X 0° · Y 0° · Z 90°"
    refute row =~ "Prints as it is"
  end
end
