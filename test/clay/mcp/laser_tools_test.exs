defmodule Clay.MCP.LaserToolsTest do
  # shared: application config settings_file, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :mcp

  alias Clay.{Chat, Laser, Projects, Scene}
  alias Clay.MCP.Tools

  @sign """
  include <.clay/clay.scad>
  $fs = 0.3; $fa = 3;
  clay_cut() difference() {
    offset(r = 4) square([112, 42], center = true);
    translate([-50, 0]) circle(d = 4);
  }
  clay_engrave() text("MAPLE", size = 18, halign = "center", valign = "center");
  clay_score() offset(delta = -4) square([112, 42], center = true);
  """

  setup do
    tmp = Path.join(System.tmp_dir!(), "clay_laser_tools_#{System.unique_integer([:positive])}")
    workspace = Application.fetch_env!(:clay, :workspace)
    settings = Application.get_env(:clay, :settings_file)
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :settings_file, Path.join(tmp, "settings.json"))

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)
      Application.put_env(:clay, :settings_file, settings)
      Clay.History.settle()
      File.rm_rf(tmp)
    end)

    File.mkdir_p!(Path.join(tmp, "zt_laser/.clay/out"))
    File.write!(Path.join(tmp, "zt_laser/zt_laser.scad"), "cube(10);\n")
    %{project: Projects.get!("zt_laser")}
  end

  defp call(name, args), do: Tools.call(name, args, "zt_laser")
  defp text(%{content: [%{text: text} | _]}), do: text

  # The project's implicit main part goes, so the sign is the only part.
  defp sign!(extra \\ %{}) do
    call("remove_object", %{"id" => "main", "render" => false})

    result =
      call(
        "add_object",
        Map.merge(
          %{
            "id" => "sign",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "sign.scad"},
            "code" => @sign,
            "laser" => %{"material" => "basswood_3"},
            "render" => false
          },
          extra
        )
      )

    refute result.isError, text(result)
  end

  test "laser_materials lists the catalog and refuses PVC by name" do
    listing = text(call("laser_materials", %{}))
    assert listing =~ "xTool P3"
    assert listing =~ "basswood_3"
    assert listing =~ "pvc: PVC, vinyl or pleather"
    assert listing =~ "engrave and score only"
  end

  test "laser_materials records the sheet the user measured", %{project: project} do
    sign!()

    result =
      call("laser_materials", %{"material" => "basswood_3", "thickness" => 2.8, "length" => 99.97})

    refute result.isError, text(result)
    assert text(result) =~ "2.8 mm thick, kerf 0.16 mm"
    assert %{"thickness" => 2.8, "source" => "measured"} = Laser.sheet(project, "basswood_3")
  end

  @tag :openscad
  test "laser_check reports a clean part, and printability on a laser part does the same", %{
    project: project
  } do
    sign!()
    result = call("laser_check", %{})
    refute result.isError, text(result)
    assert text(result) =~ "Cuts and engraves cleanly"
    assert [_, %{type: "image"}] = result.content

    assert text(call("printability", %{"id" => "sign"})) =~ "Cuts and engraves cleanly"
    assert Scene.get(Scene.load(project), "sign").laser["material"] == "basswood_3"
  end

  @tag :openscad
  test "export_laser writes clean SVG sheets, the settings and a chat card", %{project: project} do
    sign!()

    call("add_object", %{
      "id" => "test_tag",
      "role" => "part",
      "source" => %{"type" => "scad", "file" => "tag.scad"},
      "code" => "include <.clay/clay.scad>\nclay_cut() square([40, 15]);\n",
      "laser" => %{"material" => "basswood_3", "test" => true},
      "render" => false
    })

    result = call("export_laser", %{})
    refute result.isError, text(result)
    body = text(result)
    assert body =~ "2 sheets of 3 mm basswood plywood"
    assert body =~ "1. Test cuts (cut first)"
    assert body =~ "Kerf offset stays 0"

    report = Laser.Export.last(project)
    refute report["stale"]

    assert [%{"parts" => [%{"id" => "test_tag"}]}, %{"parts" => [%{"id" => "sign"}]}] =
             report["sheets"]

    for sheet <- report["sheets"] do
      svg = File.read!(Path.join(project.dir, sheet["file"]))
      assert svg =~ ~s(width="300mm" height="300mm" viewBox="0 0 300 300")
      refute svg =~ "<text"
    end

    settings = File.read!(Path.join(project.dir, report["settings"]))
    assert settings =~ "red #ff0000 to Cut"
    assert settings =~ "Leave Kerf offset at 0"

    assert %{"kind" => "files", "open" => "laser"} = List.last(Chat.history(project))

    # A change to the part makes the export stale.
    File.write!(Path.join(project.dir, "sign.scad"), String.replace(@sign, "MAPLE", "OTTER"))
    Clay.Assembly.render(project, views: false)
    assert Laser.Export.last(project)["stale"]
  end

  @tag :openscad
  test "new_part makes a finger-jointed box: a glued panel per part whose fingers interlock", %{
    project: project
  } do
    call("remove_object", %{"id" => "main", "render" => false})

    result =
      call("new_part", %{
        "id" => "box",
        "template" => "laser_box",
        "params" => %{"width" => 120, "depth" => 80, "height" => 60, "lid_text" => "MAPLE"}
      })

    refute result.isError, text(result)
    assert text(result) =~ "box_bottom and box_front"

    scene = Scene.load(project)
    panels = ~w(box_bottom box_front box_back box_left box_right box_lid)
    assert Enum.map(scene.objects, & &1.id) == panels
    assert Enum.all?(scene.objects, &(&1.laser == %{"material" => "basswood_3"}))
    assert Enum.all?(scene.objects, &(&1.color == Laser.material("basswood_3")["color"]))
    assert Scene.get(scene, "box_front").parent == "box_bottom"

    assert Enum.map(scene.joints, &{&1["a"], &1["type"]}) |> Enum.sort() ==
             [
               {"box_back", "glue"},
               {"box_front", "glue"},
               {"box_left", "glue"},
               {"box_lid", "rests"},
               {"box_right", "glue"}
             ]

    # Each corner belongs to one panel, so they fill the box's outline without a collision.
    assert {:ok, %{"pairs" => pairs}} = Clay.Assembly.check_fit(project)
    assert length(pairs) == 15

    assert Enum.all?(pairs, &(&1["status"] == "ok")),
           inspect(Enum.reject(pairs, &(&1["status"] == "ok")))

    manifest = Clay.Assembly.manifest(project)
    {lo, hi} = world_box(manifest, project)
    assert_in_delta hd(hi) - hd(lo), 120, 0.01
    assert_in_delta Enum.at(hi, 2) - Enum.at(lo, 2), 60, 0.01

    assert text(call("laser_check", %{"id" => "box_lid"})) =~ "Cuts and engraves cleanly"
  end

  # The box around every object's STL placed by its world matrix.
  defp world_box(manifest, project) do
    points =
      for o <- manifest["objects"],
          %{bbox: %{min: mn, max: mx}} <- [
            Clay.Assembly.Stl.stats(Clay.Assembly.stl_path(project, o["id"]))
          ],
          x <- [Enum.at(mn, 0), Enum.at(mx, 0)],
          y <- [Enum.at(mn, 1), Enum.at(mx, 1)],
          z <- [Enum.at(mn, 2), Enum.at(mx, 2)],
          do: Clay.Scene.Math.transform_point(o["matrix"], [x, y, z])

    lo = for i <- 0..2, do: points |> Enum.map(&Enum.at(&1, i)) |> Enum.min()
    hi = for i <- 0..2, do: points |> Enum.map(&Enum.at(&1, i)) |> Enum.max()
    {lo, hi}
  end

  @tag :openscad
  test "export_print leaves laser parts to export_laser", %{project: project} do
    sign!()

    result =
      Clay.ExportFixtures.run_export(project, fn -> call("export_print", %{"slice" => false}) end)

    assert result.isError
    assert text(result) =~ "export_laser"
  end

  test "a scene with a laser part repeats the laser rules every turn", %{project: project} do
    refute Clay.Agent.Prompt.reminder(project) =~ "laser_check"
    sign!()

    assert Clay.Agent.Prompt.reminder(project) =~
             "laser_check after your last change, export_laser"

    refute Clay.Agent.Prompt.reminder(project, :worker) =~ "export_laser"
  end
end
