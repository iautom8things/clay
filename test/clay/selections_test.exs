defmodule Clay.SelectionsTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Project, Selections}

  setup do
    dir = Path.join(System.tmp_dir!(), "clay-selections-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, ".clay"))

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      ~s({"version": 1, "objects": [{"id": "knob", "role": "part", "source": {"type": "scad", "file": "knob.scad"}}]})
    )

    project = %Project{slug: "zt_selections", dir: dir, title: "t"}
    stl = Assembly.stl_path(project, "knob")
    File.mkdir_p!(Path.dirname(stl))
    # A binary STL of 3 facets: the header says how many.
    File.write!(stl, [String.duplicate(" ", 80), <<3::little-32>>, String.duplicate(<<0>>, 150)])
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{project: project, stl: stl}
  end

  test "saves the faces with the render's hash, and the note names them", %{project: p, stl: stl} do
    assert {:ok, sel} = Selections.save(p, "knob", [2, 0, 2])
    assert %{"object" => "knob", "triangles" => [0, 2]} = sel

    assert sel["stl_sha256"] ==
             :crypto.hash(:sha256, File.read!(stl)) |> Base.encode16(case: :lower)

    assert Jason.decode!(File.read!(Selections.path(p, sel["id"]))) == sel
    assert Selections.note(sel) == "selected surface: #{sel["id"]} (2 faces on knob)"

    assert Selections.note(%{sel | "triangles" => Enum.to_list(1..1204)}) =~
             "(1,204 faces on knob)"

    # Two in the same second get their own files.
    assert {:ok, again} = Selections.save(p, "knob", [1])
    assert again["id"] != sel["id"]
  end

  test "refuses faces the render doesn't have, unknown objects and nothing", %{project: p} do
    assert {:error, "the selection doesn't fit knob's current render: select it again"} =
             Selections.save(p, "knob", [3])

    assert {:error, "there is no object lid"} = Selections.save(p, "lid", [0])
    assert {:error, "no faces selected"} = Selections.save(p, "knob", [])
  end

  test "on a part a plugin made, base: true names the faces of its source's render, with strokes",
       %{project: p} do
    File.write!(
      Project.path(p, "scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "knob",
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => "t.stl"},
            "derived" => %{
              "from" => "knob_src",
              "plugin" => "texture",
              "run" => "r1",
              "output" => "mesh"
            }
          },
          %{
            "id" => "knob_src",
            "role" => "source",
            "parent" => "knob",
            "source" => %{"type" => "scad", "file" => "knob.scad"}
          }
        ]
      })
    )

    src = Assembly.stl_path(p, "knob_src")
    File.write!(src, [String.duplicate(" ", 80), <<5::little-32>>, String.duplicate(<<1>>, 250)])

    strokes = [
      %{"add" => true, "dabs" => [[1, 2, 3, 2.5, 0, -1, 0]]},
      %{"add" => false, "faces" => [4]}
    ]

    assert {:ok, sel} = Selections.save(p, "knob", [4], base: true, strokes: strokes)
    assert %{"object" => "knob", "triangles" => [4], "strokes" => ^strokes} = sel

    assert sel["stl_sha256"] ==
             :crypto.hash(:sha256, File.read!(src)) |> Base.encode16(case: :lower)

    # the textured render has only 3 faces; without base the index doesn't fit it
    assert {:error, "the selection doesn't fit knob's current render: select it again"} =
             Selections.save(p, "knob", [4])

    # strokes that aren't the panel's shape are dropped, the faces kept
    assert {:ok, plain} = Selections.save(p, "knob", [4], base: true, strokes: [%{"add" => true}])
    refute Map.has_key?(plain, "strokes")
  end
end
