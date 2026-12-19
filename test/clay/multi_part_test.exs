defmodule Clay.MultiPartTest do
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry
  @moduletag spec: "clay.studio_shell.multi_part_tools"
  @moduletag :tmp_dir

  alias Clay.{History, MultiPart, Project, Projects, Scene}
  alias Clay.Scene.{Math, Object}

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    {:ok, project} = Projects.create("MultiPart")
    File.mkdir_p!(Project.path(project, "out/objects"))
    %{project: project}
  end

  defp box_obj(id, translate, size \\ [20, 20, 20], opts \\ []) do
    Object.from_map(%{
      "id" => id,
      "name" => Keyword.get(opts, :name, String.upcase(id)),
      "role" => Keyword.get(opts, :role, "part"),
      "parent" => Keyword.get(opts, :parent),
      "source" => %{"type" => "primitive", "shape" => "box", "size" => size},
      "transform" => %{
        "translate" => translate,
        "rotate" => Keyword.get(opts, :rotate, [0, 0, 0])
      }
    })
  end

  defp apply_updates(scene, updates) do
    map = Map.new(updates)

    objects =
      Enum.map(scene.objects, fn o ->
        case map[o.id] do
          %{"transform" => t} -> %{o | transform: Map.merge(o.transform, t)}
          _ -> o
        end
      end)

    %{scene | objects: objects}
  end

  describe "align/6" do
    test "aligns 2+ parts along X (left/center/right), Y (front/center/back), and Z (bottom/center/top)" do
      scene = %Scene{
        objects: [
          box_obj("a", [0, 0, 0], [20, 20, 10]),
          box_obj("b", [50, 40, 30], [40, 10, 20])
        ]
      }

      # A spans X [-10, 10], Y [-10, 10], Z [0, 10]
      # B spans X [30, 70], Y [35, 45], Z [30, 50]

      # Align X Left -> group min = -10, B shifts -40 (translate X = 10, spans [-10, 30])
      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "x", "min")
      after_x_min = apply_updates(scene, updates)

      assert_in_delta MultiPart.world_bbox(after_x_min, Scene.get(after_x_min, "a")).min |> hd(),
                      -10.0,
                      0.02

      assert_in_delta MultiPart.world_bbox(after_x_min, Scene.get(after_x_min, "b")).min |> hd(),
                      -10.0,
                      0.02

      # Align X Center -> group span [-10, 70], center = 30
      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "x", "center")
      after_x_c = apply_updates(scene, updates)

      for id <- ["a", "b"] do
        box = MultiPart.world_bbox(after_x_c, Scene.get(after_x_c, id))
        assert_in_delta (hd(box.min) + hd(box.max)) / 2, 30.0, 0.02
      end

      # Align X Right -> group max = 70
      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "x", "max")
      after_x_max = apply_updates(scene, updates)

      assert_in_delta MultiPart.world_bbox(after_x_max, Scene.get(after_x_max, "a")).max |> hd(),
                      70.0,
                      0.02

      assert_in_delta MultiPart.world_bbox(after_x_max, Scene.get(after_x_max, "b")).max |> hd(),
                      70.0,
                      0.02

      # Align Y Front (min = -10) and Back (max = 45)
      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "y", "min")
      after_y_min = apply_updates(scene, updates)

      assert_in_delta Enum.at(
                        MultiPart.world_bbox(after_y_min, Scene.get(after_y_min, "b")).min,
                        1
                      ),
                      -10.0,
                      0.02

      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "y", "max")
      after_y_max = apply_updates(scene, updates)

      assert_in_delta Enum.at(
                        MultiPart.world_bbox(after_y_max, Scene.get(after_y_max, "a")).max,
                        1
                      ),
                      45.0,
                      0.02

      # Align Z Bottom (min = 0), Center (25), Top (max = 50)
      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "z", "min")
      after_z_min = apply_updates(scene, updates)

      assert_in_delta Enum.at(
                        MultiPart.world_bbox(after_z_min, Scene.get(after_z_min, "b")).min,
                        2
                      ),
                      0.0,
                      0.02

      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "z", "center")
      after_z_c = apply_updates(scene, updates)

      for id <- ["a", "b"] do
        box = MultiPart.world_bbox(after_z_c, Scene.get(after_z_c, id))
        assert_in_delta (Enum.at(box.min, 2) + Enum.at(box.max, 2)) / 2, 25.0, 0.02
      end

      assert {:ok, updates} = MultiPart.align(scene, ["a", "b"], "z", "max")
      after_z_max = apply_updates(scene, updates)

      assert_in_delta Enum.at(
                        MultiPart.world_bbox(after_z_max, Scene.get(after_z_max, "a")).max,
                        2
                      ),
                      50.0,
                      0.02
    end

    test "skips child objects whose parent is also selected so they are not double-translated" do
      scene = %Scene{
        objects: [
          box_obj("parent", [40, 0, 0], [20, 20, 20]),
          box_obj("child", [0, 0, 20], [10, 10, 10], parent: "parent"),
          box_obj("other", [0, 0, 0], [20, 20, 20])
        ]
      }

      assert {:ok, updates} = MultiPart.align(scene, ["parent", "child", "other"], "x", "min")
      ids = Enum.map(updates, &elem(&1, 0))
      refute "child" in ids
      assert "parent" in ids
    end

    test "returns an error when fewer than 2 movable parts are selected" do
      scene = %Scene{objects: [box_obj("a", [0, 0, 0])]}
      assert {:error, _} = MultiPart.align(scene, ["a"], "x", "center")
    end
  end

  describe "distribute/5" do
    test "distributes 3+ parts with equal clear gaps along X and Y" do
      scene = %Scene{
        objects: [
          box_obj("a", [0, 0, 0], [20, 20, 20]),
          box_obj("b", [25, 10, 0], [10, 20, 20]),
          box_obj("c", [100, 90, 0], [20, 20, 20])
        ]
      }

      # Along X: A max = 10, C min = 90, available = 80, B width = 10 => gap = (80 - 10) / 2 = 35
      # B new min = 10 + 35 = 45, max = 55, center = 50
      assert {:ok, updates} = MultiPart.distribute(scene, ["a", "b", "c"], "x")
      assert Enum.map(updates, &elem(&1, 0)) == ["b"]
      after_x = apply_updates(scene, updates)
      box_b = MultiPart.world_bbox(after_x, Scene.get(after_x, "b"))
      assert_in_delta hd(box_b.min), 45.0, 0.02
      assert_in_delta hd(box_b.max), 55.0, 0.02

      # Along Y: A max = 10, C min = 80, available = 70, B depth = 20 => gap = 25
      # B new min = 35, max = 55, center = 45
      assert {:ok, updates_y} = MultiPart.distribute(scene, ["a", "b", "c"], "y")
      after_y = apply_updates(scene, updates_y)
      box_by = MultiPart.world_bbox(after_y, Scene.get(after_y, "b"))
      assert_in_delta Enum.at(box_by.min, 1), 35.0, 0.02
      assert_in_delta Enum.at(box_by.max, 1), 55.0, 0.02
    end

    test "requires at least 3 parts and only supports X or Y" do
      scene = %Scene{
        objects: [
          box_obj("a", [0, 0, 0]),
          box_obj("b", [40, 0, 0]),
          box_obj("c", [80, 0, 0])
        ]
      }

      assert {:error, _} = MultiPart.distribute(scene, ["a", "b"], "x")
      assert {:error, _} = MultiPart.distribute(scene, ["a", "b", "c"], "z")
    end
  end

  describe "snap_face/6" do
    test "seats a face flush with opposing normals for opposing, orthogonal, and same-direction faces" do
      scene = %Scene{
        objects: [
          box_obj("mover", [0, 0, 0], [20, 20, 20]),
          box_obj("target", [60, 0, 0], [20, 20, 30])
        ]
      }

      # 1. Mover right face (+X at [10, 0, 10]) -> Target left face (-X at [50, 0, 10])
      assert {:ok, {"mover", %{"transform" => t1}}} =
               MultiPart.snap_face(
                 scene,
                 "mover",
                 %{"point" => [10, 0, 10], "normal" => [1, 0, 0]},
                 "target",
                 %{"point" => [50, 0, 10], "normal" => [-1, 0, 0]}
               )

      assert t1["translate"] == [40, 0, 0]
      assert t1["rotate"] == [0, 0, 0]

      # 2. Mover right face (+X at [10, 0, 10]) -> Target top face (+Z at [60, 0, 30])
      assert {:ok, {"mover", %{"transform" => t2}}} =
               MultiPart.snap_face(
                 scene,
                 "mover",
                 %{"point" => [10, 0, 10], "normal" => [1, 0, 0]},
                 "target",
                 %{"point" => [60, 0, 30], "normal" => [0, 0, 1]}
               )

      m2 = Math.from_transform(t2)
      snapped_p = Math.transform_point(m2, [10, 0, 10])
      assert_in_delta Enum.at(snapped_p, 0), 60.0, 0.05
      assert_in_delta Enum.at(snapped_p, 1), 0.0, 0.05
      assert_in_delta Enum.at(snapped_p, 2), 30.0, 0.05

      # 3. Same-direction normals (+Z onto +Z) -> 180-degree flip
      assert {:ok, {"mover", %{"transform" => t3}}} =
               MultiPart.snap_face(
                 scene,
                 "mover",
                 %{"point" => [0, 0, 20], "normal" => [0, 0, 1]},
                 "target",
                 %{"point" => [60, 0, 30], "normal" => [0, 0, 1]}
               )

      m3 = Math.from_transform(t3)
      snapped_p3 = Math.transform_point(m3, [0, 0, 20])
      assert_in_delta Enum.at(snapped_p3, 0), 60.0, 0.05
      assert_in_delta Enum.at(snapped_p3, 2), 30.0, 0.05

      # 4. Rejects snapping a part to itself
      assert {:error, _} =
               MultiPart.snap_face(
                 scene,
                 "mover",
                 %{"point" => [0, 0, 20], "normal" => [0, 0, 1]},
                 "mover",
                 %{"point" => [0, 0, 0], "normal" => [0, 0, -1]}
               )
    end
  end

  describe "boolean/5 via clay-py compose" do
    @tag :clay_py
    test "union merges two overlapping boxes and subtract cuts second from first with Cmd-Z undo",
         %{
           project: project
         } do
      # Write two watertight binary box STLs directly (no OpenSCAD dependency needed)
      write_box_stl!(Project.path(project, "out/objects/box_a.stl"), -10, 10, -10, 10, 0, 20)
      write_box_stl!(Project.path(project, "out/objects/box_b.stl"), -10, 10, -10, 10, 0, 20)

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
            "transform" => %{"translate" => [10, 0, 0], "rotate" => [0, 0, 0]}
          }
        ])

      # Union: two 20x20x20 boxes overlapping by 10x20x20 -> total volume = 8000 + 8000 - 4000 = 12000 mm3
      assert {:ok, %{object: merged, undo: undo_n}} =
               MultiPart.boolean(project, "union", "box_a", "box_b", render: false)

      assert merged.name == "Box A + Box B"
      assert merged.source["type"] == "mesh"
      assert is_integer(undo_n)

      merged_stl = Path.join(project.dir, merged.source["file"])
      assert File.regular?(merged_stl)
      stats = Clay.Assembly.Stl.stats(merged_stl)
      assert_in_delta stats.volume_mm3, 12_000.0, 20.0

      scene_after = Scene.load(project)
      assert Scene.get(scene_after, merged.id)
      refute Scene.get(scene_after, "box_a")
      refute Scene.get(scene_after, "box_b")

      # Restore checkpoint -> both original parts come back
      assert {:ok, _} = History.restore(project, undo_n)
      restored = Scene.load(project)
      assert Scene.get(restored, "box_a")
      assert Scene.get(restored, "box_b")
      refute Scene.get(restored, merged.id)

      # Re-write cached STLs and test Subtract: 8000 - 4000 = 4000 mm3
      write_box_stl!(Project.path(project, "out/objects/box_a.stl"), -10, 10, -10, 10, 0, 20)
      write_box_stl!(Project.path(project, "out/objects/box_b.stl"), -10, 10, -10, 10, 0, 20)

      assert {:ok, %{object: cut, undo: cut_undo}} =
               MultiPart.boolean(project, "subtract", "box_a", "box_b", render: false)

      assert cut.name == "Box A (cut)"
      assert is_integer(cut_undo)
      cut_stl = Path.join(project.dir, cut.source["file"])
      cut_stats = Clay.Assembly.Stl.stats(cut_stl)
      assert_in_delta cut_stats.volume_mm3, 4_000.0, 20.0
    end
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
      # bottom (-Z)
      {{0, 0, -1}, 0, 2, 1},
      {{0, 0, -1}, 0, 3, 2},
      # top (+Z)
      {{0, 0, 1}, 4, 5, 6},
      {{0, 0, 1}, 4, 6, 7},
      # front (-Y)
      {{0, -1, 0}, 0, 1, 5},
      {{0, -1, 0}, 0, 5, 4},
      # back (+Y)
      {{0, 1, 0}, 2, 3, 7},
      {{0, 1, 0}, 2, 7, 6},
      # left (-X)
      {{-1, 0, 0}, 0, 4, 7},
      {{-1, 0, 0}, 0, 7, 3},
      # right (+X)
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
