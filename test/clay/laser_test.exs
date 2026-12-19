defmodule Clay.LaserTest do
  # The settings file is the test run's own (config/test.exs); some tests change it.
  # shared: application config settings_file is global
  use Clay.DataCase, async: false
  @moduletag area: :print

  alias Clay.{Assembly, Laser, Project, Scene, Settings}

  setup do
    dir = Path.join(System.tmp_dir!(), "clay-laser-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    previous = Application.get_env(:clay, :settings_file)
    settings = Path.join(dir, "settings.json")
    Application.put_env(:clay, :settings_file, settings)

    on_exit(fn ->
      Application.put_env(:clay, :settings_file, previous)
      Clay.History.settle()
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  @coaster """
  include <.clay/clay.scad>
  $fs = 0.3; $fa = 3;
  clay_cut() difference() { circle(d = 80); translate([0, -25]) circle(d = 10); }
  clay_engrave() text("OTTER", size = 10, halign = "center", valign = "center");
  """

  describe "rendering a laser part" do
    @describetag :openscad

    test "its layers become a flat part as thick as the sheet, and laser.json", %{dir: dir} do
      project = scene!(dir, @coaster, [part("coaster")])

      assert {:ok, %{manifest: manifest}} = Assembly.render(project, views: false)
      coaster = Enum.find(manifest["objects"], &(&1["id"] == "coaster"))
      assert [80.0, 80.0, 3.0] == Enum.map(coaster["bbox"]["size"], &Float.round(&1 * 1.0, 2))

      layers = Jason.decode!(File.read!(Laser.layers_path(project, "coaster")))
      assert layers["thickness"] == 3.0
      assert [%{"holes" => [_hole]}] = layers["cut"]
      assert layers["engrave"] != []
      assert layers["score"] == []
      assert layers["stats"]["pieces"] == 1
    end

    test "the measured thickness extrudes it and reaches clay_sheet and clay_slot", %{dir: dir} do
      scad = """
      include <.clay/clay.scad>
      clay_cut() difference() { square([60, 30]); translate([10, 10]) square([clay_slot("press"), 10]); }
      echo(sheet = clay_sheet());
      """

      project = scene!(dir, scad, [part("tab")])
      assert {:ok, _} = Laser.put_sheet(project, "basswood_3", %{thickness: 2.8})
      assert {:ok, %{objects: %{"tab" => tab}}} = Assembly.render(project, views: false)
      assert_in_delta Enum.at(tab.bbox.size, 2), 2.8, 1.0e-6
      assert Enum.any?(tab.echo, &(&1 =~ "sheet = 2.8"))

      [%{"holes" => [slot]}] = Jason.decode!(File.read!(Laser.layers_path(project, "tab")))["cut"]
      xs = Enum.map(slot, &hd/1)
      assert_in_delta Enum.max(xs) - Enum.min(xs), 2.8, 1.0e-3
    end

    test "a shape on no layer is an error", %{dir: dir} do
      project =
        scene!(dir, "include <.clay/clay.scad>\nclay_cut() square(20);\nsquare(5);\n", [part("p")])

      assert {:error, %{"p" => msg}} = Assembly.render(project, views: false)
      assert msg =~ "outside clay_cut()"
    end

    test "a layer holding 3D shapes is an error that says to draw in 2D", %{dir: dir} do
      project = scene!(dir, "include <.clay/clay.scad>\nclay_cut() cube(20);\n", [part("p")])

      assert {:error, %{"p" => msg}} = Assembly.render(project, views: false)
      assert msg =~ "2D"
    end
  end

  describe "the cuttability check" do
    @describetag :openscad

    test "finds the middle of a cut-through O and a hole too small to cut", %{dir: dir} do
      scad = """
      include <.clay/clay.scad>
      $fs = 0.3; $fa = 3;
      clay_cut() difference() {
        square([80, 40]);
        translate([20, 20]) difference() { circle(d = 20); circle(d = 12); }
        translate([60, 20]) circle(d = 0.8);
      }
      """

      project = scene!(dir, scad, [part("sign")])
      assert {:ok, report} = Laser.check(project, "sign")
      kinds = Enum.map(report["issues"], & &1["kind"])
      assert "drop_out" in kinds
      assert "small_hole" in kinds
      assert report["laser"]
      assert File.exists?(report["image"])
      assert report["summary"] =~ "Every path is closed"
    end

    test "a clean part has no issues", %{dir: dir} do
      project = scene!(dir, @coaster, [part("coaster")])
      assert {:ok, %{"issues" => []}} = Laser.check(project, "coaster")
    end
  end

  describe "the scene's laser field" do
    test "only a part takes it, never with print, and never a forbidden material", %{dir: dir} do
      project = scene!(dir, @coaster, [part("coaster")])

      assert {:error, msg} =
               Scene.update_object(project, "coaster", %{"laser" => %{"material" => "pvc"}})

      assert msg =~ "chlorine"

      assert {:error, msg} =
               Scene.update_object(project, "coaster", %{"print" => %{"material" => "pla"}})

      assert msg =~ "not both"

      assert {:error, msg} =
               Scene.update_object(project, "coaster", %{
                 "laser" => %{"material" => "basswood_3", "grain" => "x"}
               })

      assert msg =~ "doesn't take grain"
    end
  end

  describe "the user's sheet" do
    test "defaults to the catalog, and a coupon's strip gives the kerf", %{dir: _dir} do
      assert %{"thickness" => 3.0, "kerf" => 0.13, "source" => "default"} =
               Laser.sheet(nil, "basswood_3")

      # Cut with 0.13 mm of compensation, the 100 mm strip came out 99.98: the beam takes 0.15.
      assert {:ok, sheet} = Laser.put_sheet(nil, "basswood_3", %{length: 99.98, thickness: 2.85})
      assert_in_delta sheet["kerf"], 0.15, 1.0e-9
      assert sheet["thickness"] == 2.85
      assert sheet["source"] == "measured"
      assert Settings.laser(nil, "basswood_3")["measured_at"]
    end

    test "refuses numbers that can't be a measurement" do
      assert {:error, msg} = Laser.put_sheet(nil, "basswood_3", %{thickness: 30})
      assert msg =~ "calipers"
      assert {:error, msg} = Laser.put_sheet(nil, "slate", %{kerf: 0.1})
      assert msg =~ "isn't cut"
    end
  end

  defp project(dir, main),
    do: %Project{slug: "zt_laser_test", dir: dir, title: "test", main: main}

  defp scene!(dir, scad, objects) do
    File.write!(Path.join(dir, "part.scad"), scad)
    File.mkdir_p!(Path.join(dir, ".clay"))

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => objects})
    )

    project(dir, "part.scad")
  end

  defp part(id, laser \\ %{"material" => "basswood_3"}) do
    %{
      "id" => id,
      "role" => "part",
      "source" => %{"type" => "scad", "file" => "part.scad"},
      "laser" => laser
    }
  end
end
