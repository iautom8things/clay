defmodule Clay.Workpad.DraftsContextTest do
  use Clay.TestCase, async: true
  @moduletag area: :history

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Scene.{Math, Object}
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-context-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    p = %Project{dir: dir, slug: "context", title: "Context"}
    :ok = Scene.save(p, %Scene{})
    {:ok, meta} = Drafts.open(p, "Fit lid")
    %{p: p, a: Drafts.project(p, meta), id: meta["id"]}
  end

  defp obj(id, extra \\ %{}) do
    Object.from_map(
      Map.merge(
        %{
          "id" => id,
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
        },
        extra
      )
    )
  end

  defp file(p, rel, bytes) do
    path = Path.join(p.dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
  end

  @tag spec: "clay.drafting_areas.context_is_frozen"
  test "context freezes rendered bytes at the world pose with anchors and no sources or volumes",
       %{p: p, a: a, id: id} do
    objects = [
      obj("base", %{"transform" => %{"translate" => [20, 3, 1], "rotate" => [0, 0, 90]}}),
      obj("box", %{
        "parent" => "base",
        "anchor" => "top",
        "transform" => %{"translate" => [1, 2, 3]},
        "motion" => %{"path" => [%{"translate" => [0, 0, 30]}]}
      }),
      obj("cut", %{"role" => "volume", "parent" => "box", "volume" => %{"kind" => "carve"}})
    ]

    scene = %Scene{objects: objects}
    :ok = Scene.save(p, scene)

    anchors = %{
      "base" => %{"top" => Math.from_transform(%{"translate" => [0, 0, 5]})},
      "box" => %{"lid" => Math.from_transform(%{"translate" => [0, 0, 10]})}
    }

    file(p, ".clay/out/objects/box.stl", "frozen rendered mesh, including carve")

    file(
      p,
      ".clay/out/scene.json",
      Jason.encode!(%{objects: Enum.map(anchors, fn {id, a} -> %{id: id, anchors: a} end)})
    )

    assert {:ok, _} = Copy.copy(p, "main", id, ["box"], as: "context")
    assert [frozen] = Scene.load(a).objects
    assert frozen.id == "box" and frozen.role == "context"
    assert frozen.parent == nil and frozen.motion == nil and frozen.derived == nil
    assert frozen.source == %{"type" => "mesh", "file" => ".clay/context/box.stl"}

    assert Math.close?(
             Math.from_transform(frozen.transform),
             Scene.world_matrix(scene, "box", anchors, 0)
           )

    assert File.read!(Path.join(a.dir, ".clay/context/box.stl")) ==
             "frozen rendered mesh, including carve"

    assert Path.join(a.dir, ".clay/context/box.anchors.json") |> File.read!() |> Jason.decode!() ==
             anchors["box"]

    refute File.exists?(Project.path(a, "out"))
    assert {:ok, meta} = Drafts.get(p, id)
    assert meta["context"]["box"]["hash"] == Drafts.object_hash(p, scene, "box")["hash"]
  end

  @tag spec: "clay.drafting_areas.context_is_frozen"
  test "context cannot leave a draft even after its role changes", %{p: p, a: a, id: id} do
    :ok = Scene.save(p, %Scene{objects: [obj("box")]})
    file(p, ".clay/out/objects/box.stl", "frozen mesh")
    assert {:ok, _} = Copy.copy(p, "main", id, ["box"], as: "context")
    assert {:error, message} = Copy.copy(p, id, "main", ["box"], replace: true)
    assert message =~ "context"
    assert {:ok, _} = Scene.update_object(a, "box", %{"role" => "part"})
    assert {:error, message} = Copy.copy(p, id, "main", ["box"], replace: true)
    assert message =~ "context"
  end

  @tag spec: "clay.drafting_areas.context_is_frozen"
  test "unsupported roles and an object without a render give actionable errors", %{p: p, id: id} do
    objects = [
      obj("box"),
      obj("volume", %{"role" => "volume", "parent" => "box", "volume" => %{"kind" => "carve"}}),
      obj("hardware", %{
        "role" => "hardware",
        "parent" => "box",
        "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 12}
      }),
      obj("reference", %{"role" => "reference"})
    ]

    :ok = Scene.save(p, %Scene{objects: objects})

    for object <- ~w(volume hardware reference) do
      assert {:error, message} = Copy.copy(p, "main", id, [object], as: "context")
      assert message =~ "Only parts, fixtures and context"
    end

    assert {:error, message} = Copy.copy(p, "main", id, ["box"], as: "context")
    assert message =~ "Call look first"

    assert {:error, "Frozen context can only go into a draft."} =
             Copy.copy(p, id, "main", ["box"], as: "context")
  end

  @tag spec: "clay.drafting_areas.context_is_frozen"
  test "replace refreshes frozen bytes and the recorded source hash", %{p: p, a: a, id: id} do
    :ok = Scene.save(p, %Scene{objects: [obj("box")]})
    file(p, ".clay/out/objects/box.stl", "first mesh")
    assert {:ok, _} = Copy.copy(p, "main", id, ["box"], as: "context")
    {:ok, old} = Drafts.get(p, id)
    assert {:ok, _} = Scene.update_object(p, "box", %{"transform" => %{"translate" => [2, 0, 0]}})
    file(p, ".clay/out/objects/box.stl", "new mesh")

    assert {:error, "box is already in fit-lid. Pass replace: true to replace it."} =
             Copy.copy(p, "main", id, ["box"], as: "context")

    assert {:ok, _} = Copy.copy(p, "main", id, ["box"], as: "context", replace: true)
    assert File.read!(Path.join(a.dir, ".clay/context/box.stl")) == "new mesh"
    assert Scene.get(Scene.load(a), "box").transform["translate"] == [2.0, 0.0, 0.0]
    {:ok, new} = Drafts.get(p, id)
    refute new["context"]["box"]["hash"] == old["context"]["box"]["hash"]
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.context_is_frozen"
  test "frozen context anchors pin a part that copies onto main's object", %{p: p, a: a, id: id} do
    box =
      obj("box", %{
        "source" => %{"type" => "scad", "file" => "box.scad"},
        "transform" => %{"translate" => [20, 0, 0]}
      })

    :ok = Scene.save(p, %Scene{objects: [box]})

    file(
      p,
      "box.scad",
      "include <.clay/clay.scad>\nclay_anchor(\"lid\", [0, 0, 10]);\ncube([10,10,10], center=true);"
    )

    assert {:ok, _} = Assembly.render(p, views: false, broadcast: false)
    assert {:ok, _} = Copy.copy(p, "main", id, ["box"], as: "context")

    assert {:ok, _} =
             Scene.put_object(a, %{
               "id" => "lid",
               "role" => "part",
               "parent" => "box",
               "anchor" => "lid",
               "source" => %{"type" => "primitive", "shape" => "box", "size" => [5, 5, 2]}
             })

    assert {:ok, result} = Assembly.render(a, views: false, broadcast: false)
    assert result.anchors["box"]["lid"] == Scene.cached_anchors(p)["box"]["lid"]
    pose = Scene.world_matrix(Scene.load(a), "lid", result.anchors, 0)
    assert {:ok, _} = Copy.copy(p, id, "main", ["lid"], [])
    assert Math.close?(pose, Scene.world_matrix(Scene.load(p), "lid", Scene.cached_anchors(p), 0))
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.context_is_frozen"
  test "check_fit sees a part colliding with frozen context", %{p: p, a: a, id: id} do
    :ok = Scene.save(p, %Scene{objects: [obj("box")]})
    assert {:ok, _} = Assembly.render(p, views: false, broadcast: false)
    assert {:ok, _} = Copy.copy(p, "main", id, ["box"], as: "context")
    assert {:ok, _} = Scene.put_object(a, Object.to_map(obj("lid")))
    assert {:ok, report} = Assembly.check_fit(a)
    assert report["collisions"] != []
  end
end
