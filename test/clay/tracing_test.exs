defmodule Clay.TracingTest do
  use Clay.TestCase, async: true
  @moduletag area: :print
  @moduletag :integration

  alias Clay.{Project, Scene, Tracing}
  alias Clay.Scene.Object

  @outlines ".clay/traces/1700000000000/outlines.json"

  # Other agents run tests concurrently in this checkout, so each test gets its own directory.
  setup do
    unique = "#{System.pid()}-#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "clay-tracing-test-#{unique}")
    File.mkdir_p!(Path.join(dir, Path.dirname(@outlines)))
    File.write!(Path.join(dir, "board.scad"), "cube(10);\n")
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)

    traced = %{
      "paper" => "letter",
      "px_per_mm" => 10,
      "objects" => [
        %{
          "id" => "t1",
          "points" => [[-60.123456, -8], [60, -8], [60, 8], [-60, 8]],
          "holes" => [],
          "centroid" => [-40.5, 70.25],
          "bbox_mm" => [120.1, 16],
          "area_mm2" => 1921.0,
          "touches_edge" => false
        },
        %{
          "id" => "t2",
          "points" => [[-20, -50], [20, -50], [20, 50], [-20, 50]],
          "holes" => [[[-5, -10], [-5, 10], [5, 10], [5, -10]]],
          "centroid" => [60, -30],
          "bbox_mm" => [40, 100],
          "area_mm2" => 3800.0,
          "touches_edge" => false
        }
      ]
    }

    File.write!(Path.join(dir, @outlines), Jason.encode!(traced))
    %{project: %Project{slug: "zt_tracing_test", dir: dir, title: "Board", main: "board.scad"}}
  end

  describe "parallax" do
    # The phone 300 mm above the mat, straight above the page's centre.
    setup %{project: p} do
      path = Path.join(p.dir, @outlines)
      traced = Jason.decode!(File.read!(path))
      camera = %{"height_mm" => 300.0, "tilt_deg" => 0.0, "nadir" => [0.0, 0.0]}
      File.write!(path, Jason.encode!(Map.put(traced, "camera", camera)))
      %{camera: camera, objects: traced["objects"]}
    end

    test "a traced fixture carries the camera in its own frame, and sides take the parallax out",
         %{project: p, camera: camera, objects: [_, t2]} do
      picks = [
        %{"id" => "t2", "name" => "Block", "thickness" => 36, "sides" => "straight"},
        %{"id" => "t2", "name" => "Pen", "thickness" => 36, "sides" => "round"},
        %{"id" => "t2", "name" => "Chisel", "thickness" => 36, "sides" => "uneven"},
        %{"id" => "t2", "name" => "Plate", "thickness" => 36}
      ]

      assert {:ok, [block, pen, chisel, plate]} = Tracing.add_objects(p, @outlines, picks)
      # t2 lay at [60, -30]: the point under the lens is at [-60, 30] from its centroid.
      assert block.source["camera"] == %{"height" => 300.0, "nadir" => [-60.0, 30.0]}
      assert {block.source["sides"], chisel.source["sides"]} == {"straight", "uneven"}
      refute Map.has_key?(plate.source, "sides")

      # Its far corner, [80, -80] on the mat, is 113 mm from the nadir: 36 mm up traces
      # 113 * 36 / 264 mm further out.
      reach = :math.sqrt(80 * 80 + 80 * 80)
      assert_in_delta Tracing.parallax_mm(camera, t2, 36), reach * 36 / 264, 1.0e-6

      # Straight sides take the far side back by the parallax of two thirds of the
      # thickness, round ones by half of it; an uneven tool's far side stays as traced.
      assert %{grow: grow, taken: taken} = Tracing.parallax(block.source)
      assert_in_delta grow, reach * 36 / 264, 1.0e-3
      assert_in_delta taken, reach * 24 / 300, 1.0e-3
      assert_in_delta Tracing.parallax(pen.source).taken, reach * 18 / 300, 1.0e-3
      assert %{grow: ^grow, taken: +0.0} = Tracing.parallax(chisel.source)
      assert %{grow: ^grow, taken: +0.0} = Tracing.parallax(plate.source)
    end

    test "a pick's sides must be straight, round or uneven", %{project: p} do
      assert {:error, msg} =
               Tracing.add_objects(p, @outlines, [%{"id" => "t1", "sides" => "wobbly"}])

      assert msg =~ "sides of t1 must be straight, round or uneven, or left out"
      refute File.exists?(Scene.path(p))
    end
  end

  describe "parallax_scale/1" do
    # clay_py.trace.SIDES: how far up a tool's near sides (facing the point under the lens)
    # and its far sides are seen, as shares of its thickness. 36 mm thick, 300 mm below the lens.
    @source %{"thickness" => 36, "camera" => %{"height" => 300, "nadir" => [-60, 30]}}

    defp scale(sides, extra \\ %{}),
      do: Tracing.parallax_scale(Map.merge(@source, Map.put(extra, "sides", sides)))

    test "straight sides are seen a third and two thirds of the way up" do
      assert {near, far, [-60, 30]} = scale("straight")
      assert_in_delta near, (300 - 12) / 300, 1.0e-12
      assert_in_delta far, (300 - 24) / 300, 1.0e-12
    end

    test "round sides are both seen halfway up, so one scale takes them back" do
      assert {k, k, [-60, 30]} = scale("round")
      assert_in_delta k, (300 - 18) / 300, 1.0e-12
    end

    test "an uneven tool's near sides are seen halfway up, and its far sides stay" do
      assert {near, 1.0, [-60, 30]} = scale("uneven")
      assert_in_delta near, (300 - 18) / 300, 1.0e-12
    end

    test "no side scales by less than a half, however thick the tool" do
      assert {near, 0.5, _} = scale("straight", %{"thickness" => 240})
      assert_in_delta near, (300 - 80) / 300, 1.0e-12
      assert {0.5, 1.0, _} = scale("uneven", %{"thickness" => 900})
      assert {0.5, 0.5, _} = scale("round", %{"thickness" => 900})
    end

    test "a flat tool, or a trace without a camera, stays as traced" do
      assert scale(nil) == nil
      assert scale("wobbly") == nil
      assert Tracing.parallax_scale(%{"thickness" => 36, "sides" => "straight"}) == nil
      assert Tracing.parallax(%{"points" => [[0, 0], [1, 0], [0, 1]], "sides" => "round"}) == nil
    end
  end

  describe "outline renders" do
    # OpenSCAD renders each outline, and clay-py measures it against trace.footprint.
    @describetag :openscad

    # A 40 x 20 mm outline of a 30 mm thick tool, the lens 200 mm up and 100 mm to its left:
    # its near (-X) side is 80 mm from the point under the lens, its far (+X) side 120 mm.
    @box [[-20, -10], [20, -10], [20, 10], [-20, 10]]
    @camera %{"height" => 200, "nadir" => [-100, 0]}

    test "each sides moves the near and far sides by the parallax of its share of the thickness",
         %{project: p} do
      render!(p, every_sides(%{"points" => @box, "thickness" => 30, "camera" => @camera}))

      # Straight: the near side comes 80 * 10 / 200 = 4 mm toward the lens, the far side
      # 120 * 20 / 200 = 12 mm back: the intersection of the copies scaled by 0.95 and 0.9.
      assert_shape(p, "straight", {[-24, -9, 0], [8, 9, 30]}, 32 * 18 * 30)
      # Round: both at 15 mm up, one copy scaled by 0.925.
      assert_shape(p, "round", {[-26, -9.25, 0], [11, 9.25, 30]}, 37 * 18.5 * 30)
      # Uneven: the near side comes 6 mm toward the lens and the far side stays: the union
      # of the copy scaled by 0.925 and the outline as traced.
      assert_shape(p, "uneven", {[-26, -10, 0], [20, 10, 30]}, (800 + 6 * 18.5) * 30)
      assert_shape(p, "flat", {[-20, -10, 0], [20, 10, 30]}, 800 * 30)
    end

    test "the render takes out what clay_py.trace.footprint does", %{project: p} do
      # An L with a hole, off to the side of a lens 250 mm up, for every sides.
      points = [[-30, -25], [45, -25], [45, 0], [5, 0], [5, 35], [-30, 35]]
      holes = [[[-20, -15], [-20, 20], [-5, 20], [-5, -15]]]
      camera = %{"height" => 250, "nadir" => [-140.5, 92.25]}

      fixtures =
        every_sides(%{
          "points" => points,
          "holes" => holes,
          "thickness" => 22,
          "camera" => camera
        })

      render!(p, fixtures)

      spec =
        for %{"id" => id, "source" => s} <- fixtures,
            do: Map.put(s, "stl", Clay.Assembly.stl_path(p, id))

      path = Path.join(p.dir, "footprints.json")
      File.write!(path, Jason.encode!(spec))

      # Each rendered tool's top face, against trace.footprint of the same outline: the
      # distance between their outlines and holes, and their areas.
      line =
        python!(
          """
          import json, sys
          import trimesh
          from shapely.geometry import Polygon
          from shapely.ops import unary_union
          from clay_py import synth, trace
          out = []
          for s in json.load(open(sys.argv[1])):
              mesh = trimesh.load(s["stl"], force="mesh")
              top = unary_union([Polygon(t) for t in mesh.triangles[mesh.face_normals[:, 2] > 0.5][:, :, :2]])
              cam = {"height_mm": s["camera"]["height"], "nadir": s["camera"]["nadir"]}
              want = trace.footprint(Polygon(s["points"], s["holes"]), cam, s["thickness"], s.get("sides"))
              out.append([synth.hausdorff(top, want), top.area, want.area, len(top.interiors)])
          print(json.dumps(out))
          """,
          [path]
        )
        |> String.split("\n", trim: true)
        |> List.last()

      for {[apart, area, want, holes], %{"id" => id}} <- Enum.zip(Jason.decode!(line), fixtures) do
        assert apart < 0.01, "#{id}: #{apart} mm from trace.footprint"
        assert_in_delta area, want, 0.05, id
        assert holes == 1, id
      end
    end

    # A fixture of the same outline for each sides, named after it.
    defp every_sides(source) do
      for sides <- ["straight", "round", "uneven", nil] do
        source = if sides, do: Map.put(source, "sides", sides), else: source

        %{
          "id" => sides || "flat",
          "role" => "fixture",
          "source" => Map.put(source, "type", "outline")
        }
      end
    end

    defp render!(p, fixtures) do
      assert {:ok, _} = Scene.add_objects(p, fixtures)
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
    end

    defp assert_shape(p, id, {min, max}, volume) do
      stats = Clay.Assembly.Stl.stats(Clay.Assembly.stl_path(p, id))
      off = Enum.zip_with(stats.bbox.min ++ stats.bbox.max, min ++ max, &abs(&1 - &2))
      assert Enum.max(off) < 1.0e-3, "#{id}: #{inspect(stats.bbox)}"
      assert_in_delta stats.volume_mm3, volume, 0.5, id
    end
  end

  describe "add_objects/4" do
    test "adds fixtures that stand where the tools lay, named and sized by the picks", %{
      project: p
    } do
      picks = [%{"id" => "t1", "name" => "Chisel", "thickness" => 22}, %{"id" => "t2"}]
      assert {:ok, [chisel, tool]} = Tracing.add_objects(p, @outlines, picks)

      assert %Object{id: "chisel", name: "Chisel", role: "fixture", clearance: 0.5} = chisel
      assert %Object{parent: nil, anchor: nil, motion: nil} = chisel
      assert chisel.transform == %{"translate" => [-40.5, 70.25, 0], "rotate" => [0, 0, 0]}

      assert chisel.source == %{
               "type" => "outline",
               "points" => [[-60.123, -8.0], [60.0, -8.0], [60.0, 8.0], [-60.0, 8.0]],
               "thickness" => 22
             }

      assert %Object{id: "tool_2", name: "Tool 2"} = tool
      assert tool.source["thickness"] == 10
      assert tool.source["holes"] == [[[-5.0, -10.0], [-5.0, 10.0], [5.0, 10.0], [5.0, -10.0]]]

      # Written to scene.json, which still loads.
      assert {:ok, scene} = Scene.read(p)
      assert ["main", "chisel", "tool_2"] = Enum.map(scene.objects, & &1.id)
    end

    test "takes a parent, anchor, clearance and motion, and keeps ids unique", %{project: p} do
      assert {:ok, [_]} = Tracing.add_objects(p, @outlines, [%{"id" => "t1", "name" => "Chisel"}])
      lift = %{"path" => [%{"translate" => [0, 0, 30]}]}

      assert {:ok, [again, other]} =
               Tracing.add_objects(
                 p,
                 Path.join(p.dir, @outlines),
                 [%{id: "t1", name: "Chisel", thickness: "18.5"}, %{id: "t2", name: "Chisel"}],
                 parent: "main",
                 anchor: "pocket",
                 clearance: 1,
                 motion: lift
               )

      assert %Object{id: "chisel_2", parent: "main", anchor: "pocket", clearance: 1} = again
      assert again.motion == lift
      assert again.source["thickness"] == 18.5
      assert %Object{id: "chisel_3"} = other
    end

    test "says what's wrong and changes nothing", %{project: p} do
      assert {:error, msg} = Tracing.add_objects(p, @outlines, [%{"id" => "t1"}, %{"id" => "t9"}])
      assert msg == ~s[no traced object "t9" (traced: t1, t2)]

      assert {:error, msg} =
               Tracing.add_objects(p, @outlines, [%{"id" => "t1", "thickness" => -2}])

      assert msg =~ "thickness of t1 must be a number of mm above 0"

      assert {:error, "pick at least one traced object"} = Tracing.add_objects(p, @outlines, [])

      assert {:error, msg} = Tracing.add_objects(p, @outlines, [%{"id" => "t1"}], parent: "wall")
      assert msg =~ ~s(parent "wall" doesn't exist)

      assert {:error, msg} = Tracing.add_objects(p, nil, [%{"id" => "t1"}])
      assert msg =~ "nothing is traced yet"

      assert {:error, "can't read traced outlines from ../../outlines.json"} =
               Tracing.add_objects(p, "../../outlines.json", [%{"id" => "t1"}])

      refute File.exists?(Scene.path(p))
    end
  end

  describe "run/3" do
    # Needs clay-py, like the renders.
    @describetag :openscad

    test "traces a photo of the mat into fixtures that render at true size", %{project: p} do
      # A straight-on "photo": the mat's own 300 dpi preview with a 90 x 24 mm
      # tool drawn at page (70, 110) mm, which is (-37.95, 29.7) in the scene.
      mat = Path.join(p.dir, "mat.pdf")
      assert {:ok, %{"preview" => page}} = Clay.Cli.py(["mat", "--out", mat, "--paper", "letter"])
      photo = Path.join(p.dir, ".clay/media/photo.png")
      File.mkdir_p!(Path.dirname(photo))

      python!(
        """
        import cv2, sys
        page = cv2.imread(sys.argv[1]); ppm = page.shape[1] / 215.9
        cv2.rectangle(page, (round(25 * ppm), round(98 * ppm)), (round(115 * ppm), round(122 * ppm)), (50, 50, 50), -1)
        cv2.imwrite(sys.argv[2], page)
        """,
        [page, photo]
      )

      assert {:ok, traced} = Tracing.run(p, ".clay/media/photo.png")
      assert %{paper: "letter", outlines: outlines, preview: preview, warnings: warnings} = traced
      assert is_list(warnings)
      assert outlines == Tracing.latest(p)
      assert File.regular?(Path.join(p.dir, preview))

      assert [%{"id" => "t1", "bbox_mm" => [w, h], "centroid" => [cx, cy]}] = traced.objects
      assert_in_delta w, 90, 0.5
      assert_in_delta h, 24, 0.5
      assert_in_delta cx, -37.95, 0.5
      assert_in_delta cy, 29.7, 0.5

      assert {:ok, [%{id: "spacer"}]} =
               Tracing.add_objects(p, outlines, [
                 %{"id" => "t1", "name" => "Spacer", "thickness" => 8}
               ])

      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      bbox = Clay.Assembly.Stl.stats(Clay.Assembly.stl_path(p, "spacer")).bbox
      assert_in_delta Enum.at(bbox.size, 0), 90, 0.5
      assert_in_delta Enum.at(bbox.size, 1), 24, 0.5
      assert Enum.at(bbox.size, 2) == 8.0
    end

    test "a photo without the mat says what to do, and leaves no trace behind", %{project: p} do
      photo = Path.join(p.dir, ".clay/media/blank.png")
      File.mkdir_p!(Path.dirname(photo))

      python!(
        "import cv2, numpy, sys; cv2.imwrite(sys.argv[1], numpy.full((800, 600, 3), 255, numpy.uint8))",
        [photo]
      )

      assert {:error, msg} = Tracing.run(p, ".clay/media/blank.png")
      assert msg =~ "marker"
      assert Tracing.latest(p) == @outlines
      assert length(Path.wildcard(Path.join(p.dir, ".clay/traces/*"))) == 1

      assert {:error, "no photo" <> _} = Tracing.run(p, "../elsewhere.jpg")
    end
  end

  defp python!(code, args) do
    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
    py = Application.fetch_env!(:clay, :py_project)

    {out, status} =
      System.cmd(uv, ["run", "--quiet", "--project", py, "python", "-c", code | args],
        stderr_to_stdout: true
      )

    assert status == 0, out
    out
  end

  test "latest/1 is the newest trace that finished", %{project: p} do
    assert Tracing.latest(p) == @outlines

    # A trace still running has no outlines.json yet.
    File.mkdir_p!(Path.join(p.dir, ".clay/traces/1800000000000"))
    assert Tracing.latest(p) == @outlines

    newer = ".clay/traces/1900000000000/outlines.json"
    File.mkdir_p!(Path.join(p.dir, Path.dirname(newer)))
    File.write!(Path.join(p.dir, newer), ~s({"objects": []}))
    assert Tracing.latest(p) == newer

    assert Tracing.latest(%{p | dir: Path.join(p.dir, "nowhere")}) == nil
  end
end
