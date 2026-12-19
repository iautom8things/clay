defmodule Clay.AssemblyTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Project, Scene, Studio}
  alias Clay.Assembly.{Echo, Stl}

  # Other agents run these tests concurrently in the same checkout, so each run gets its own directory.
  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-assembly-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

    on_exit(fn ->
      Clay.History.settle()
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  describe "Echo.parse/1" do
    test "reads anchors as matrices, and what a part uses or misses" do
      parsed =
        Echo.parse([
          ~s(ECHO: clay_anchor = ["pocket", [0, 0, 2.4], [0, 0, 90]]),
          ~s(ECHO: clay_uses = ["negative", "tape"]),
          ~s(ECHO: clay_uses = ["negative", "tape"]),
          ~s(ECHO: clay_missing_negative = "tape"),
          ~s(ECHO: clay_anchor = ["bad", [0, 0], undef]),
          ~s(ECHO: "unrelated")
        ])

      # A quarter turn about Z, lifted 2.4 mm: row-major, so x' = -y and y' = x.
      expected = [0, -1, 0, 0, 1, 0, 0, 0, 0, 0, 1, 2.4, 0, 0, 0, 1]

      for {got, want} <- Enum.zip(parsed.anchors["pocket"], expected),
          do: assert_in_delta(got, want, 1.0e-9)

      assert parsed.uses == [{"negative", "tape"}]
      assert parsed.missing == [{"negative", "tape"}]
      assert [problem] = parsed.problems
      assert problem =~ "bad"
    end
  end

  describe "Sources.prepare/2" do
    test "a part that includes the generated library can publish anchors from a library module",
         %{dir: dir} do
      # The anchors come from a module on OPENSCADPATH; this file never says clay_.
      project =
        scene!(
          dir,
          "include <compliant/compliant.scad>\ninclude <.clay/clay.scad>\ncp_snap_pin_part();\n",
          [part("plate")]
        )

      plate = Enum.find(Scene.load(project).objects, &(&1.id == "plate"))
      assert {:ok, %{clay?: true}} = Clay.Assembly.Sources.prepare(project, plate)

      File.write!(Path.join(dir, "part.scad"), "cube(5);\n")
      assert {:ok, %{clay?: false}} = Clay.Assembly.Sources.prepare(project, plate)
    end

    test "refuses sources it cannot render, naming what is wrong", %{dir: dir} do
      project = scene!(dir, "cube(5);\n", [part("plate")])
      prepare = &Clay.Assembly.Sources.prepare(project, %Clay.Scene.Object{id: "x", source: &1})

      assert {:error, "gone.scad doesn't exist"} =
               prepare.(%{"type" => "scad", "file" => "gone.scad"})

      assert {:error, "no library model \"no-such-model\"; available: " <> _} =
               prepare.(%{"type" => "library", "name" => "no-such-model"})

      assert {:error, reason} = prepare.(%{"type" => "mesh", "file" => "gone.stl"})
      assert reason == "#{Path.join(dir, "gone.stl")} doesn't exist"

      assert {:error, ~s(unsupported source %{"type" => "clay"})} = prepare.(%{"type" => "clay"})

      assert {:error, ~s(no hardware item "no-such-item" in the catalog)} =
               prepare.(%{"type" => "hardware", "item" => "no-such-item"})

      assert {:error, "primitive needs box size [x, y, z], cylinder d and h, or sphere d"} =
               prepare.(%{"type" => "primitive", "shape" => "box"})
    end
  end

  describe "Stl.stats/1" do
    test "measures binary and ASCII STLs", %{dir: dir} do
      tris = cube_triangles(10.0)

      binary = Path.join(dir, "cube.stl")

      File.write!(binary, [
        <<0::size(80 * 8), length(tris)::little-32>> | Enum.map(tris, &binary_triangle/1)
      ])

      ascii = Path.join(dir, "ascii.stl")
      File.write!(ascii, ["solid cube\n", Enum.map(tris, &ascii_triangle/1), "endsolid cube\n"])

      for path <- [binary, ascii] do
        stats = Stl.stats(path)
        assert stats.bbox.min == [0.0, 0.0, 0.0]
        assert stats.bbox.size == [10.0, 10.0, 10.0]
        assert stats.volume_mm3 == 1000.0
        assert stats.triangles == 12
      end

      File.write!(Path.join(dir, "junk.stl"), "not a mesh")
      assert Stl.stats(Path.join(dir, "junk.stl")) == nil
    end
  end

  # From here on, tests need openscad and clay-py, like the app itself.

  describe "render/2" do
    @describetag :openscad

    test "a single-file project renders its main file, as before", %{dir: dir} do
      File.write!(Path.join(dir, "box.scad"), "w = 20; // [5:50]\ncube([w, 10, 5]);\n")
      project = project(dir, "box.scad")

      assert {:ok, result} = Studio.render(project, views: false)
      assert result.bbox.size == [20.0, 10.0, 5.0]

      assert File.read!(Project.model_stl(project)) ==
               File.read!(Path.join(dir, ".clay/out/objects/main.stl"))

      assert [%{name: "w", value: 20}] = Studio.params(project)
    end

    test "a scene emptied of its last object renders to an empty manifest, which clears viewers",
         %{dir: dir} do
      File.write!(Path.join(dir, "box.scad"), "cube(5);\n")
      # A topic of its own: other tests broadcast manifests too.
      slug = "zt_assembly_empty_#{System.unique_integer([:positive])}"
      project = %{project(dir, "box.scad") | slug: slug}
      assert {:ok, _} = Assembly.render(project, views: false)

      assert {:ok, _} = Scene.remove_object(project, "main")
      Clay.Chat.subscribe(Clay.Project.key(project))
      assert {:ok, %{manifest: %{"objects" => []}}} = Assembly.render(project)
      assert_received {:viewer, :scene, %{"objects" => []}}
      refute File.exists?(Project.model_stl(project)), "no part, so no model to download"
      refute File.exists?(Project.views_png(project))
    end

    test "a part carves the swept negative of a fixture pinned to its anchor, which follows a slider",
         %{dir: dir} do
      project =
        scene!(
          dir,
          """
          include <.clay/clay.scad>
          floor_t = 3; // [1:10]
          clay_anchor("pocket", [0, 0, floor_t]);
          difference() {
            translate([-30, -20, 0]) cube([60, 40, 30]);
            clay_negative("tape");
          }
          """,
          [part("holder"), box("tape", [40, 20, 50], pinned_lifting_out())]
        )

      assert {:ok, first} = Assembly.render(project, views: false)

      # The pocket is the tape plus 0.5 mm all round, from 0.5 mm under the
      # tape's base straight up through the top: 41 x 21 x 27.5 mm.
      assert_in_delta volume(project, "holder"), 60 * 40 * 30 - 41 * 21 * 27.5, 300

      tape = object(first.manifest, "tape")
      assert Enum.at(tape["matrix"], 11) == 3.0
      assert length(tape["frames"]) == 25
      assert Enum.at(List.last(tape["frames"]), 11) == 103.0
      assert first.anchors["holder"]["pocket"] |> Enum.at(11) == 3.0

      inode = File.stat!(Assembly.manifest(project) |> object("holder") |> stl(dir)).inode
      assert {:ok, _} = Assembly.render(project, views: false)

      assert File.stat!(Path.join(dir, ".clay/out/objects/holder.stl")).inode == inode,
             "an unchanged part renders again"

      # A thicker floor moves the anchor; the pinned tape and its pocket follow.
      assert :ok = Studio.set_params(project, %{"floor_t" => 6})
      assert {:ok, second} = Assembly.render(project, views: false)
      assert Enum.at(object(second.manifest, "tape")["matrix"], 11) == 6.0
      assert_in_delta volume(project, "holder"), 60 * 40 * 30 - 41 * 21 * 24.5, 300
    end
  end

  describe "negative space" do
    @describetag :openscad

    test "is swept along the motion, so a fixture that slides out sideways cuts through the wall",
         %{dir: dir} do
      project =
        scene!(
          dir,
          """
          include <.clay/clay.scad>
          difference() {
            translate([-30, -20, 0]) cube([60, 40, 30]);
            clay_negative("ruler");
          }
          """,
          [
            part("block"),
            box("ruler", [20, 10, 10], %{
              "parent" => "block",
              "transform" => %{"translate" => [0, 0, 10]},
              "motion" => %{"path" => [%{"translate" => [60, 0, 0]}]}
            })
          ]
        )

      assert {:ok, _} = Assembly.render(project, views: false)

      # Swept: a 21 x 11 x 11 mm slot from x = -10.5 out through the wall at x = 30.
      # Not swept, it would be a closed 21 mm pocket, 2359 mm³ smaller.
      assert_in_delta volume(project, "block"), 60 * 40 * 30 - 40.5 * 11 * 11, 300
    end

    test "is cut in the part's own frame, and moving the part moves the cut without sweeping again",
         %{dir: dir} do
      # A quarter turn points the block's +X along world +Y. The cutter is a
      # free object over that end, 30 mm out along the block's X.
      project =
        scene!(
          dir,
          """
          include <.clay/clay.scad>
          difference() {
            translate([-30, -15, 0]) cube([60, 30, 20]);
            clay_negative("cutter");
          }
          """,
          [
            part("block", %{"transform" => %{"translate" => [100, 50, 0], "rotate" => [0, 0, 90]}}),
            box("cutter", [20, 100, 100], %{
              "transform" => %{"translate" => [100, 80, 0], "rotate" => [0, 0, 90]}
            })
          ]
        )

      assert {:ok, _} = Assembly.render(project, views: false)

      # The block's +X end is cut back to x = 19.5. A wrong frame misses the
      # block, or cuts its -X end instead.
      assert_bbox(project, "block", [-30, -15, 0], [19.5, 15, 20])
      [negative] = Path.wildcard(Path.join(dir, ".clay/out/negative/*.stl"))
      inode = File.stat!(negative).inode

      # 10 mm along world +Y is 10 mm along the block's +X, so the cut moves 10 mm back.
      assert {:ok, _} =
               Scene.update_object(project, "block", %{
                 "transform" => %{"translate" => [100, 60, 0]}
               })

      assert {:ok, _} = Assembly.render(project, views: false)
      assert_bbox(project, "block", [-30, -15, 0], [9.5, 15, 20])
      assert Path.wildcard(Path.join(dir, ".clay/out/negative/*.stl")) == [negative]
      assert File.stat!(negative).inode == inode, "the negative was swept again"
    end

    test "tells the carving part how its pocket was changed, fresh and cached", %{dir: dir} do
      # A scan with a hole: a 10 mm cube missing its top face.
      open = cube_triangles(10.0) |> List.delete_at(3) |> List.delete_at(2)

      File.write!(Path.join(dir, "scan.stl"), [
        "solid scan\n",
        Enum.map(open, &ascii_triangle/1),
        "endsolid scan\n"
      ])

      project =
        scene!(
          dir,
          """
          include <.clay/clay.scad>
          difference() {
            cube([30, 30, 20]);
            clay_negative("scan");
          }
          """,
          [
            part("block"),
            %{
              "id" => "scan",
              "role" => "fixture",
              "source" => %{"type" => "mesh", "file" => "scan.stl"},
              "transform" => %{"translate" => [10, 10, 5]}
            }
          ]
        )

      for _fresh_then_cached <- 1..2 do
        assert {:ok, result} = Assembly.render(project, views: false)
        assert [note] = Enum.filter(result.objects["block"].warnings, &(&1 =~ "scan's pocket: "))
        assert note =~ "hole"
        assert note in object(result.manifest, "block")["warnings"]
      end
    end
  end

  describe "a part's paint" do
    test "reaches the viewer while it fits the render", %{dir: dir} do
      File.write!(Path.join(dir, "tetra.stl"), tetrahedron())

      paint = fn sha ->
        %{
          "extras" => %{
            "print_extras" => %{
              "mesh_sha256" => sha,
              "view" => %{"file" => "paint.bin", "colors" => [nil, "#f7e6de"]}
            }
          }
        }
      end

      mesh = %{"type" => "mesh", "file" => "tetra.stl"}
      project = scene!(dir, "", [part("doll", %{"source" => mesh, "print" => paint.("old")})])
      File.write!(Path.join(dir, "paint.bin"), <<2, 0, 0, 2>>)

      assert {:ok, first} = Assembly.render(project, views: false)
      refute object(first.manifest, "doll")["paint"], "paint made on another render isn't drawn"

      sha =
        Base.encode16(:crypto.hash(:sha256, File.read!(stl(object(first.manifest, "doll"), dir))),
          case: :lower
        )

      scene!(dir, "", [part("doll", %{"source" => mesh, "print" => paint.(sha)})])
      assert {:ok, second} = Assembly.render(project, views: false)
      # Entry 1 is an eraser, which owns no face; entry 2 owns the painted ones.
      assert %{"url" => url, "colors" => [nil, "#f7e6de"]} =
               object(second.manifest, "doll")["paint"]

      assert URI.parse(url).path =~ ~r{/paint\.bin$}
    end
  end

  describe "outline sources and clay_box" do
    @describetag :openscad

    test "a traced outline with the trace's camera and sides loses the parallax of its height",
         %{dir: dir} do
      # A 40 x 20 mm outline traced 20 mm tall with the lens 200 mm up, 100 mm to its left.
      # "straight" scales it toward the nadir for a third of its height on the near sides
      # (k = 29/30) and two thirds on the far sides (k = 14/15), and keeps the intersection.
      project =
        scene!(dir, "cube(1);\n", [
          part("frame"),
          %{
            "id" => "tool",
            "role" => "fixture",
            "source" => %{
              "type" => "outline",
              "points" => [[-20, -10], [20, -10], [20, 10], [-20, 10]],
              "thickness" => 20,
              "camera" => %{"height" => 200, "nadir" => [-100, 0]},
              "sides" => "straight"
            }
          }
        ])

      assert {:ok, _} = Assembly.render(project, views: false)
      tool = Stl.stats(Path.join(dir, ".clay/out/objects/tool.stl"))

      assert Enum.zip_with(tool.bbox.min, [-68 / 3, -28 / 3, 0], &abs(&1 - &2)) |> Enum.max() <
               1.0e-3

      assert Enum.zip_with(tool.bbox.max, [12, 28 / 3, 20], &abs(&1 - &2)) |> Enum.max() < 1.0e-3
    end

    test "clay_clearance gives a held fixture's clearance, so a part can find its pocket floor",
         %{dir: dir} do
      project =
        scene!(
          dir,
          """
          include <.clay/clay.scad>
          c = clay_clearance("tool");
          cube([1, 1, is_undef(c) ? 1 : 100 * c]);
          """,
          [
            part("frame"),
            %{
              "id" => "tool",
              "role" => "fixture",
              "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 5]},
              "clearance" => 0.7
            }
          ]
        )

      assert {:ok, _} = Assembly.render(project, views: false)
      assert_bbox(project, "frame", [0, 0, 0], [1, 1, 70])
    end

    test "a traced outline stands on z = 0 with its hole, and a part sizes itself around it",
         %{dir: dir} do
      # A 40 x 20 mm tool with a 10 mm square hole, turned a quarter turn: it
      # covers x 20 to 40 and y 20 to 60 in the frame's frame. The frame is a
      # plate 5 mm bigger all round.
      project =
        scene!(
          dir,
          """
          include <.clay/clay.scad>
          m = 5;
          b = clay_box("tool");
          if (is_undef(b)) cube(1);
          else translate([b[0][0] - m, b[0][1] - m, 0])
            cube([b[1][0] - b[0][0] + 2 * m, b[1][1] - b[0][1] + 2 * m, 2]);
          """,
          [
            part("frame"),
            %{
              "id" => "tool",
              "role" => "fixture",
              "source" => %{
                "type" => "outline",
                "points" => [[-20, -10], [20, -10], [20, 10], [-20, 10]],
                "holes" => [[[-5, -5], [-5, 5], [5, 5], [5, -5]]],
                "thickness" => 6
              },
              "transform" => %{"translate" => [30, 40, 0], "rotate" => [0, 0, 90]}
            }
          ]
        )

      assert {:ok, _} = Assembly.render(project, views: false)

      tool = Stl.stats(Path.join(dir, ".clay/out/objects/tool.stl"))
      assert tool.bbox.min == [-20.0, -10.0, 0.0] and tool.bbox.max == [20.0, 10.0, 6.0]
      assert_in_delta tool.volume_mm3, (40 * 20 - 10 * 10) * 6, 0.1

      assert_bbox(project, "frame", [15, 15, 0], [45, 65, 2])

      # The row carries the tool's clearance too (0.4, the default), for clay_clearance.
      assert File.read!(Path.join(dir, ".clay/clay.scad")) =~
               ~s(["frame", "tool", [[20.0, 20.0, 0], [40.0, 60.0, 6.0]], 0.4])

      # The box is part of the frame's cache key: moving the tool moves the frame.
      assert {:ok, _} =
               Scene.update_object(project, "tool", %{
                 "transform" => %{"translate" => [30, 50, 0]}
               })

      assert {:ok, _} = Assembly.render(project, views: false)
      assert_bbox(project, "frame", [15, 25, 0], [45, 75, 2])
    end
  end

  describe "anchors made from clay_box" do
    @describetag :openscad

    @corner """
    include <.clay/clay.scad>
    b = clay_box("tool");
    clay_anchor("corner", is_undef(b) ? [0, 0, 0] : [b[1][0], b[1][1], 0]);
    cube([10, 10, 2]);
    """

    test "say so when what they carry is what they measure", %{dir: dir} do
      # The tool sits on the corner of its own box: every render moves it on.
      project =
        scene!(dir, @corner, [
          part("frame"),
          box("tool", [20, 10, 5], %{"parent" => "frame", "anchor" => "corner"})
        ])

      assert {:ok, result} = Assembly.render(project, views: false)
      assert Enum.any?(result.objects["frame"].warnings, &(&1 =~ "move on every render"))
    end
  end

  describe "check_fit/1" do
    test "reports a scene that cannot be read", %{dir: dir} do
      project = scene!(dir, "cube(1);", [])
      File.rm!(Scene.path(project))
      File.mkdir!(Scene.path(project))

      assert {:error, ".clay/scene.json: illegal operation on a directory"} =
               Assembly.check_fit(project)
    end

    test "reports a missing part source before checking fit", %{dir: dir} do
      project = scene!(dir, "cube(1);", [part("holder")])
      File.rm!(Path.join(dir, "part.scad"))
      assert {:error, "fix the render first:\n" <> reason} = Assembly.check_fit(project)
      assert reason =~ "holder:"
      assert reason =~ "part.scad"
    end

    @tag :openscad
    test "passes a pocket with clearance, and finds the rim lip the fixture hits on its way out",
         %{dir: dir} do
      # The tape (z 3 to 23) sits below a rim that a slider can narrow.
      project =
        scene!(
          dir,
          """
          include <.clay/clay.scad>
          lip = 0; // [0:5]
          clay_anchor("pocket", [0, 0, 3]);
          difference() {
            translate([-30, -20, 0]) cube([60, 40, 30]);
            clay_negative("tape");
          }
          if (lip > 0)
            translate([0, 0, 28]) linear_extrude(2) difference() {
              square([60, 40], center = true);
              square([41 - 2 * lip, 21 - 2 * lip], center = true);
            }
          """,
          [part("holder"), box("tape", [40, 20, 20], pinned_lifting_out())]
        )

      assert {:ok, %{"pairs" => [pair], "collisions" => []}} = Assembly.check_fit(project)
      assert %{"other" => "tape", "part" => "holder", "status" => "ok"} = pair
      assert_in_delta pair["min_clearance_mm"], 0.5, 0.05

      assert :ok = Studio.set_params(project, %{"lip" => 2})

      assert {:ok, %{"pairs" => [pair], "collisions" => [collision]}} =
               Assembly.check_fit(project)

      assert %{"status" => "interferes", "worst_t" => worst_t} = pair
      assert worst_t > 0, "the tape sits clear of the rim and hits it on the way out"

      # The overlap is the rim's 2 mm inside the tape's outline, in the world frame.
      assert %{bbox: %{min: [_, _, 28.0], max: [_, _, 30.0]}} = Stl.stats(pair["collision_stl"])
      assert collision["id"] == "tape__holder"
      assert Assembly.manifest(project)["collisions"] == [collision]
    end
  end

  defp project(dir, main),
    do: %Project{slug: "zt_assembly_test", dir: dir, title: "test", main: main}

  # Writes the parts' source, part.scad, and `.clay/scene.json`.
  defp scene!(dir, scad, objects) do
    File.write!(Path.join(dir, "part.scad"), scad)
    File.mkdir_p!(Path.join(dir, ".clay"))
    scene = %{"version" => 1, "objects" => objects}
    File.write!(Path.join(dir, ".clay/scene.json"), Jason.encode!(scene))
    project(dir, "part.scad")
  end

  defp part(id, attrs \\ %{}) do
    source = %{"type" => "scad", "file" => "part.scad"}
    Map.merge(%{"id" => id, "role" => "part", "source" => source}, attrs)
  end

  defp box(id, size, attrs) do
    source = %{"type" => "primitive", "shape" => "box", "size" => size}
    Map.merge(%{"id" => id, "role" => "fixture", "source" => source, "clearance" => 0.5}, attrs)
  end

  defp pinned_lifting_out,
    do: %{
      "parent" => "holder",
      "anchor" => "pocket",
      "motion" => %{"path" => [%{"translate" => [0, 0, 100]}]}
    }

  defp object(manifest, id), do: Enum.find(manifest["objects"], &(&1["id"] == id))

  # A binary STL of a closed 10 mm tetrahedron, four facets.
  defp tetrahedron do
    [a, b, c, d] = [{0.0, 0.0, 0.0}, {10.0, 0.0, 0.0}, {0.0, 10.0, 0.0}, {0.0, 0.0, 10.0}]

    facets =
      for tri <- [[a, c, b], [a, b, d], [a, d, c], [b, c, d]], into: <<>> do
        points =
          for {x, y, z} <- tri,
              into: <<>>,
              do: <<x::little-float-32, y::little-float-32, z::little-float-32>>

        <<0::size(96), points::binary, 0::little-16>>
      end

    [String.duplicate(" ", 80), <<4::little-32>>, facets]
  end

  # x and y of the frame's corner anchor, or of a world matrix.

  # "/files/<slug>/<path>?v=..." is <path> in the project.
  defp stl(%{"url" => url}, dir) do
    ["", "files", _slug, path] = String.split(URI.parse(url).path, "/", parts: 4)
    Path.join(dir, path)
  end

  defp volume(project, id),
    do: Stl.stats(Path.join(project.dir, ".clay/out/objects/#{id}.stl")).volume_mm3

  defp assert_bbox(project, id, min, max) do
    %{bbox: bbox} = Stl.stats(Path.join(project.dir, ".clay/out/objects/#{id}.stl"))

    for {got, want} <- Enum.zip(bbox.min ++ bbox.max, min ++ max),
        do: assert_in_delta(got, want, 0.05)
  end

  defp cube_triangles(s) do
    v = fn x, y, z -> [x * s, y * s, z * s] end

    quads = [
      {v.(0, 0, 0), v.(0, 1, 0), v.(1, 1, 0), v.(1, 0, 0)},
      {v.(0, 0, 1), v.(1, 0, 1), v.(1, 1, 1), v.(0, 1, 1)},
      {v.(0, 0, 0), v.(1, 0, 0), v.(1, 0, 1), v.(0, 0, 1)},
      {v.(0, 1, 0), v.(0, 1, 1), v.(1, 1, 1), v.(1, 1, 0)},
      {v.(0, 0, 0), v.(0, 0, 1), v.(0, 1, 1), v.(0, 1, 0)},
      {v.(1, 0, 0), v.(1, 1, 0), v.(1, 1, 1), v.(1, 0, 1)}
    ]

    Enum.flat_map(quads, fn {a, b, c, d} -> [{a, b, c}, {a, c, d}] end)
  end

  defp binary_triangle({a, b, c}) do
    floats = for x <- [0.0, 0.0, 0.0 | a ++ b ++ c], into: <<>>, do: <<x::little-float-32>>
    [floats, <<0::little-16>>]
  end

  defp ascii_triangle({a, b, c}) do
    verts = Enum.map_join([a, b, c], "", fn [x, y, z] -> "vertex #{x} #{y} #{z}\n" end)
    "facet normal 0 0 0\nouter loop\n#{verts}endloop\nendfacet\n"
  end

  @tag :tmp_dir
  test "an occupied render lock returns render_busy without running the callback", %{tmp_dir: dir} do
    project = %Clay.Project{slug: "busy", dir: dir}
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Assembly.while_idle(
          project,
          fn ->
            send(owner, :render_locked)
            receive do: (:release_render -> :ok)
          end,
          0
        )
      end)

    assert_receive :render_locked, 5_000

    try do
      assert {:error, :render_busy} =
               Assembly.while_idle(project, fn -> flunk("entered an occupied render") end, 0)
    after
      send(task.pid, :release_render)
      assert :ok = Task.await(task)
    end

    assert :ok = Assembly.while_idle(project, fn -> :ok end, 0)
  end

  @tag :tmp_dir
  test "busy? sees the render lock and never releases it", %{tmp_dir: dir} do
    project = %Clay.Project{slug: "busy", dir: dir}
    refute Assembly.busy?(project)
    elsewhere = fn -> Task.await(Task.async(fn -> Assembly.busy?(project) end)) end

    # A holder that asks keeps its lock: another process still sees it held.
    assert {true, true} =
             Assembly.while_idle(project, fn ->
               held = Assembly.busy?(project)
               {held, elsewhere.()}
             end)

    refute Assembly.busy?(project)
  end

  @tag :tmp_dir
  @tag spec: "clay.drafting_areas.bounded_render_lock"
  test "a render lock taken again inside its holder stays held until the outer call ends",
       %{tmp_dir: dir} do
    project = %Clay.Project{slug: "nested", dir: dir}
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    holder =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Assembly.while_idle(project, fn ->
          :inner = Assembly.while_idle(project, fn -> :inner end)
          :inner = Assembly.while_idle(project, fn -> :inner end, 0)
          send(owner, :nested_done)
          receive do: (:release_render -> :outer)
        end)
      end)

    assert_receive :nested_done, 5_000

    try do
      assert {:error, :render_busy} =
               Assembly.while_idle(project, fn -> flunk("entered a held render") end, 0)
    after
      send(holder.pid, :release_render)
    end

    assert :outer = Task.await(holder)
    assert :free = Assembly.while_idle(project, fn -> :free end, 0)
  end

  describe "a link where a render writes" do
    setup %{dir: dir} do
      outside = dir <> "-outside"

      for {rel, text} <- [
            {"adopt/keep", "adopt"},
            {"objects/zzz.stl", "mesh"},
            {"box.scad", "mine"}
          ] do
        File.mkdir_p!(Path.dirname(Path.join(outside, rel)))
        File.write!(Path.join(outside, rel), text)
      end

      on_exit(fn -> File.rm_rf(outside) end)
      %{outside: outside, project: %Project{slug: "linked", dir: dir}}
    end

    defp tree(dir) do
      for file <- Path.wildcard(Path.join(dir, "**"), match_dot: true), into: %{} do
        {Path.relative_to(file, dir), if(File.regular?(file), do: File.read!(file), else: :dir)}
      end
    end

    defp refused?({:error, %{"scene" => text}}), do: text =~ "must stay inside the project"
    defp refused?({:error, text}) when is_binary(text), do: text =~ "must stay inside the project"
    defp refused?(_), do: false

    @tag spec: "clay.drafting_areas.render_stays_inside"
    test "Main's render, look and checks refuse a linked .clay/out", ctx do
      %{project: p, outside: outside} = ctx
      :ok = Scene.save(p, %Scene{objects: []})
      before = tree(outside)
      File.ln_s!(outside, Project.path(p, "out"))

      assert refused?(Assembly.render(p, views: false, broadcast: false))
      assert refused?(Assembly.check_fit(p))
      assert refused?(Assembly.look(p))
      assert refused?(Assembly.printability(p))
      assert tree(outside) == before
    end

    @tag spec: "clay.drafting_areas.render_stays_inside"
    test "a draft's render refuses a linked .clay/out", %{project: p, outside: outside} do
      {:ok, meta} = Clay.Workpad.Drafts.open(p, "Second")
      draft = Clay.Workpad.Drafts.project(p, meta)
      before = tree(outside)
      File.ln_s!(outside, Project.path(draft, "out"))

      assert refused?(Assembly.render(draft, views: false, broadcast: false))
      assert tree(outside) == before
    end

    # A primitive's generated SCAD is written by name before OpenSCAD runs.
    @tag spec: "clay.drafting_areas.render_stays_inside"
    test "a render refuses a link inside a folder it writes", %{project: p, outside: outside} do
      box =
        Scene.Object.from_map(%{
          "id" => "box",
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
        })

      :ok = Scene.save(p, %Scene{objects: [box]})
      File.mkdir_p!(Project.path(p, "out/gen"))
      File.ln_s!(Path.join(outside, "box.scad"), Project.path(p, "out/gen/box.scad"))
      before = tree(outside)

      assert refused?(Assembly.render(p, views: false, broadcast: false))
      assert tree(outside) == before
    end

    # Mechanics pictures, variants and history thumbs tell look where to write.
    @tag spec: "clay.drafting_areas.render_stays_inside"
    test "a look refuses a linked folder it is told to write into", ctx do
      %{project: p, outside: outside} = ctx
      :ok = Scene.save(p, %Scene{objects: []})
      File.mkdir_p!(Project.path(p, "out"))
      File.write!(Assembly.manifest_path(p), ~s({"objects": []}))
      before = tree(outside)

      for folder <- ["mechanics", "variants"] do
        link = Project.path(p, "out/" <> folder)
        File.ln_s!(outside, link)
        assert refused?(Assembly.look(p, out: Path.join(link, "x.png")))
        File.rm!(link)
      end

      assert tree(outside) == before
    end

    @tag spec: "clay.drafting_areas.render_stays_inside"
    test "a laser check refuses a linked .clay/out/laser", %{project: p, outside: outside} do
      File.write!(Path.join(p.dir, "plate.scad"), "square(10);")

      plate =
        Scene.Object.from_map(%{
          "id" => "plate",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "plate.scad"},
          "laser" => %{"material" => "basswood_3"}
        })

      :ok = Scene.save(p, %Scene{objects: [plate]})
      # Rendered layers, so the check doesn't render first.
      File.mkdir_p!(Project.path(p, "out/objects"))
      File.write!(Clay.Laser.layers_path(p, "plate"), "{}")
      File.ln_s!(outside, Project.path(p, "out/laser"))
      before = tree(outside)

      assert refused?(Clay.Laser.check(p, "plate"))
      assert tree(outside) == before
    end
  end
end
