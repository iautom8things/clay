defmodule Clay.ProposalsCopyTest do
  # Checkpoint and journal writes saturated the VM's shared file server during async runs.
  # shared: checkpoint writes saturate the VM file server during async runs
  use Clay.TestCase, async: false
  @moduletag area: :history
  alias Clay.{History, Project, Scene}
  alias Clay.Proposals.PickJournal
  alias Clay.Workpad.Drafts.Copy

  setup do
    root =
      Path.join(System.tmp_dir!(), "clay-proposal-copy-#{Ecto.UUID.generate()}")

    File.mkdir_p!(root)
    {:ok, root} = Clay.SafePath.resolve(root, ".")
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(root) end)
    source = %Project{slug: "source", dir: Path.join(root, "source"), title: "Source"}
    main = %Project{slug: "main", dir: Path.join(root, "main"), title: "Main"}
    for p <- [source, main], do: File.mkdir_p!(Project.clay_dir(p))
    %{source: source, main: main}
  end

  @tag spec: "agents.proposals.pick"
  test "a new proposal upload can be picked but conflicting upload bytes cannot", %{
    source: source,
    main: main
  } do
    bytes = "solid upload\nendsolid upload\n"
    File.mkdir_p!(Project.media_dir(source))
    File.write!(Project.path(source, "media/upload.stl"), bytes)
    uploaded = %{part("upload") | source: %{"type" => "mesh", "file" => ".clay/media/upload.stl"}}
    :ok = Scene.save(source, %Scene{objects: [uploaded]})
    :ok = Scene.save(main, %Scene{})
    assert {:ok, prepared} = Copy.preview_project(source, main, %{})
    assert prepared.report.files[".clay/media/upload.stl"] == bytes

    assert :ok =
             PickJournal.run(main, prepared, 1, fn _ -> :unchanged end, fn _ -> :ok end, fn _ ->
               :ok
             end)

    assert File.read!(Project.path(main, "media/upload.stl")) == bytes
    :ok = Scene.save(main, %Scene{})
    File.write!(Project.path(main, "media/upload.stl"), "different upload")
    before = History.fingerprint(main)
    assert {:error, reason} = Copy.preview_project(source, main, %{})
    assert reason =~ "uploaded input"
    assert History.fingerprint(main) == before
  end

  @tag spec: "agents.proposals.pick"
  test "a plan that would drop a joint refuses without touching Main or History", %{
    source: source,
    main: main
  } do
    hardware = %{
      part("fastener")
      | role: "hardware",
        parent: "a",
        anchor: "center",
        source: %{"type" => "hardware", "item" => "m3_shcs", "length" => 12}
    }

    objects = [part("a"), part("b"), hardware]
    :ok = Scene.save(main, %Scene{objects: objects})
    assert {:ok, baseline} = Copy.project_hashes(main)

    joint = %{
      "id" => "joined",
      "type" => "screw",
      "a" => "a",
      "b" => "b",
      "hardware" => ["fastener"],
      "purpose" => "Hold the two parts together."
    }

    :ok = Scene.save(source, %Scene{objects: objects, joints: [joint]})

    :ok =
      Scene.save(main, %Scene{objects: [part("a"), part("b"), %{part("fastener") | parent: "a"}]})

    before = History.fingerprint(main)
    assert {:error, reason} = Copy.preview_project(source, main, baseline)
    assert reason =~ "Left out joint joined"
    assert History.fingerprint(main) == before
    assert History.list(main) == []
  end

  @tag spec: "agents.proposals.pick"
  test "a failed verdict restores overwritten inputs, new inputs and the scene", %{main: main} do
    :ok = Scene.save(main, %Scene{objects: [part("before")]})
    File.write!(Path.join(main.dir, "existing.scad"), "cube(8);")
    File.write!(Path.join(main.dir, "removed.scad"), "sphere(2);")
    scene = File.read!(Scene.path(main))

    prepared = %{
      scene: %Scene{objects: [part("after")]},
      report: %{
        files: %{
          "existing.scad" => "cube(12);",
          "removed.scad" => nil,
          "new.scad" => "sphere(6);"
        }
      }
    }

    assert {:error, "Could not record the verdict"} =
             PickJournal.run(main, prepared, 1, fn _ -> :unchanged end, fn _ -> :ok end, fn _ ->
               {:error, "Could not record the verdict"}
             end)

    assert File.read!(Path.join(main.dir, "existing.scad")) == "cube(8);"
    refute File.exists?(Path.join(main.dir, "new.scad"))
    assert File.read!(Path.join(main.dir, "removed.scad")) == "sphere(2);"
    assert File.read!(Scene.path(main)) == scene
  end

  @tag spec: "agents.proposals.copies"
  test "reordering joints does not change portable object hashes", %{main: main} do
    joints =
      for {id, other} <- [{"first", "b"}, {"second", "c"}],
          do: %{
            "id" => id,
            "type" => "glue",
            "a" => "a",
            "b" => other,
            "purpose" => "Hold the parts together."
          }

    scene = %Scene{objects: Enum.map(~w(a b c), &part/1), joints: joints}
    :ok = Scene.save(main, scene)
    assert {:ok, hashes} = Copy.project_hashes(main)
    :ok = Scene.save(main, %{scene | joints: Enum.reverse(joints)})
    assert Copy.project_hashes(main) == {:ok, hashes}
  end

  @tag spec: "agents.proposals.pick"
  test "a replacement plans saved absolute inputs without writing Main", %{
    main: main,
    source: source
  } do
    file = Path.join(main.dir, "shape.scad")
    dependency = Path.join(main.dir, "dependency.scad")
    File.write!(dependency, "cube(10);")
    File.write!(file, "include <#{dependency}>\n")
    original = %{part("shape") | source: %{"type" => "scad", "file" => "shape.scad"}}
    :ok = Scene.save(main, %Scene{objects: [original]})
    assert {:ok, baseline} = Copy.project_hashes(main)
    assert {:ok, revision} = History.checkpoint(main, "Before pick", "user")
    :ok = Scene.save(main, %Scene{objects: [original, part("only_first")]})
    File.write!(Path.join(main.dir, "only_first.scad"), "cube(12);")
    # The replacement changes another object and keeps the saved absolute source.
    File.write!(Path.join(source.dir, "dependency.scad"), "cube(10);")
    File.write!(Path.join(source.dir, "shape.scad"), "include <dependency.scad>\n")
    in_source = %{original | source: %{"type" => "scad", "file" => "shape.scad"}}
    :ok = Scene.save(source, %Scene{objects: [in_source, part("only_second")]})
    before = History.fingerprint(main)

    assert {:ok, prepared} =
             Copy.preview_project(source, main, baseline, restore_revision: revision["n"])

    assert History.fingerprint(main) == before
    refute Scene.get(prepared.scene, "only_first")
    assert Scene.get(prepared.scene, "only_second")
    assert prepared.report.files["only_first.scad"] == nil

    assert :ok =
             PickJournal.run(
               main,
               prepared,
               revision["n"],
               fn _ -> :unchanged end,
               fn _ -> :ok end,
               fn _ -> :ok end
             )

    refute File.exists?(Path.join(main.dir, "only_first.scad"))
    assert File.read!(dependency) == "cube(10);"
    refute File.read!(file) =~ "preview-"
    assert {:ok, _} = Copy.project_hashes(main)
  end

  defp part(id) do
    Clay.Scene.Object.with_defaults(%Clay.Scene.Object{
      id: id,
      name: id,
      role: "part",
      source: %{"type" => "primitive", "shape" => "box", "size" => [12, 10, 10]}
    })
  end
end
