defmodule Clay.Workpad.DraftsCopyTest do
  use Clay.TestCase, async: true
  @moduletag area: :history

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Scene.Object
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-copy-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    p = %Project{dir: dir, slug: "copy", title: "Copy"}
    :ok = Scene.save(p, %Scene{})
    %{p: p}
  end

  defp obj(id, extra \\ %{}) do
    Object.from_map(
      Map.merge(
        %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => "#{id}.scad"}},
        extra
      )
    )
  end

  defp save(p, objects, joints \\ []) do
    :ok = Scene.save(p, %Scene{objects: objects, joints: joints})
  end

  defp file(p, rel, text) do
    path = Path.join(p.dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp draft(p, name) do
    {:ok, meta} = Drafts.open(p, name)
    {Drafts.project(p, meta), meta["id"]}
  end

  defp prepared(p, src, id, ids) do
    {:ok, plan} = Copy.plan(src, ids, [])
    {:ok, meta} = Drafts.get(p, id)
    Map.merge(plan, %{from: id, to: "main", meta: meta})
  end

  defp merge(p, src, id, ids, opts \\ [replace: true]) do
    plan = prepared(p, src, id, ids)

    Scene.change(p, fn scene ->
      with {:ok, merged, report} <- Copy.merge(scene, plan, p, opts),
           :ok <- Scene.validate(merged),
           :ok <- Copy.write_files(p, report.files) do
        {:ok, merged, report}
      end
    end)
  end

  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "a pull brings volumes, plugin sources, hardware and used fixtures", %{p: p} do
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}

    objects = [
      obj("part", %{
        "source" => source,
        "derived" => %{"from" => "part_src", "plugin" => "test", "run" => "r"}
      }),
      obj("part_src", %{"role" => "source", "source" => source}),
      obj("carve", %{
        "role" => "volume",
        "parent" => "part",
        "source" => source,
        "volume" => %{"kind" => "carve"}
      }),
      obj("src_carve", %{
        "role" => "volume",
        "parent" => "part_src",
        "source" => source,
        "volume" => %{"kind" => "carve"}
      }),
      obj("pin", %{
        "role" => "hardware",
        "parent" => "part",
        "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 12}
      }),
      obj("tape", %{"role" => "fixture", "source" => source})
    ]

    save(p, objects)
    file(p, ".clay/plugins/runs/r/result.json", "{}")
    file(p, ".clay/out/objects/part.eval.json", Jason.encode!(%{uses: [["negative", "tape"]]}))
    {a, id} = draft(p, "A")
    assert {:ok, report} = Copy.copy(p, "main", id, ["part"], [])
    assert Enum.sort(report.family) == ~w(carve part_src pin src_carve tape)

    assert Enum.sort(Enum.map(Scene.load(a).objects, & &1.id)) ==
             ~w(carve part part_src pin src_carve tape)

    assert File.read!(Path.join(a.dir, ".clay/plugins/runs/r/result.json")) == "{}"
    refute File.exists?(Project.path(a, "out"))
  end

  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "a pull brings include, use, import, surface, mesh siblings and a plugin run", %{p: p} do
    save(p, [obj("part"), obj("mesh", %{"source" => %{"type" => "mesh", "file" => "mesh.stl"}})])

    for {rel, text} <- [
          {"part.scad",
           "use <sub/code.scad>\ninclude <sub/shape.scad>\nimport(\"mesh.stl\");\nsurface(file=\"height.dat\");"},
          {"sub/code.scad", "cube(2);"},
          {"sub/shape.scad", "cube(3);"},
          {"mesh.stl", "solid mesh\nendsolid mesh"},
          {"mesh.glb", "glb"},
          {"height.dat", "1 1"}
        ],
        do: file(p, rel, text)

    {a, id} = draft(p, "A")
    assert {:ok, report} = Copy.copy(p, "main", id, ["part", "mesh"], [])

    assert Enum.sort(Map.keys(report.files)) == [
             "height.dat",
             "mesh.glb",
             "mesh.stl",
             "part.scad",
             "sub/code.scad",
             "sub/shape.scad"
           ]

    assert File.read!(Path.join(a.dir, "part.scad")) == File.read!(Path.join(p.dir, "part.scad"))
  end

  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "reused uploads rebase absolute paths in both directions and survive discard", %{p: p} do
    file(p, ".clay/media/upload.stl", "uploaded mesh")
    file(p, "part.scad", "import(#{Jason.encode!(Project.path(p, "media/upload.stl"))});\n")
    save(p, [obj("part")])
    {a, id} = draft(p, "A")
    expected = "import(\".clay/media/upload.stl\");\n"

    assert {:ok, report} = Copy.copy(p, "main", id, ["part"], [])
    assert File.read!(Path.join(a.dir, "part.scad")) == expected
    refute Map.has_key?(report.files, ".clay/media/upload.stl")

    file(a, "part.scad", "import(#{Jason.encode!(Project.path(a, "media/upload.stl"))});\n")
    assert {:ok, report} = merge(p, a, id, ["part"])
    assert File.read!(Path.join(p.dir, "part.scad")) == expected
    refute Map.has_key?(report.files, ".clay/media/upload.stl")
    assert :ok = Drafts.discard(p, id)
    assert File.read!(Project.path(p, "media/upload.stl")) == "uploaded mesh"
  end

  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "relative includes and uses keep resolving to their shared library after copying", %{p: p} do
    library = Path.wildcard(Path.join(Clay.Assembly.Sources.library_dir(), "*.scad")) |> hd()
    {a, id} = draft(p, "A")

    for kind <- ~w(include use) do
      name = "#{kind}_part"
      source = Path.join(a.dir, "#{name}.scad")

      text =
        Clay.Assembly.Sources.rewrite_paths(
          "#{kind} <#{library}>\ncube(1);\n",
          source,
          %{library => library}
        )

      file(a, "#{name}.scad", text)
      save(a, [obj(name)])
      assert {:ok, report} = merge(p, a, id, [name])
      assert Map.keys(report.files) == ["#{name}.scad"]
      copied = Path.join(p.dir, "#{name}.scad")

      assert Enum.any?(
               Clay.Assembly.Sources.deps(copied, Clay.ScadLib.path(p)),
               fn {file, _} -> file == library end
             )
    end
  end

  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "two parts copied together or apart share identical source bytes", %{p: p} do
    save(p, [
      obj("box", %{
        "source" => %{"type" => "scad", "file" => "box.scad", "defines" => %{"part" => "box"}}
      }),
      obj("lid", %{
        "source" => %{"type" => "scad", "file" => "box.scad", "defines" => %{"part" => "lid"}}
      })
    ])

    file(p, "box.scad", "cube(part == \"box\" ? 10 : 5);")

    for together <- [true, false] do
      {a, id} = draft(p, if(together, do: "Together", else: "Apart"))

      if together do
        assert {:ok, _} = Copy.copy(p, "main", id, ~w(box lid), [])
      else
        assert {:ok, _} = Copy.copy(p, "main", id, ["box"], [])
        assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
      end

      assert Enum.all?(Scene.load(a).objects, &(&1.source["file"] == "box.scad"))
      assert File.ls!(a.dir) |> Enum.sort() == [".clay", "box.scad"]
    end
  end

  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "a changed shared dependency renames both it and a file that uses it", %{p: p} do
    save(p, [obj("box"), obj("lid")])
    file(p, "box.scad", "use <shared.scad>\nshape();")
    file(p, "lid.scad", "use <shared.scad>\nshape();")
    file(p, "shared.scad", "module shape() { cube(5); }")
    before = Drafts.object_hash(p, Scene.load(p), "box")
    {a, id} = draft(p, "Sliding lid")
    assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
    file(a, "shared.scad", "module shape() { cube(7); }")
    assert {:ok, report} = merge(p, a, id, ["lid"])
    assert report.renamed["shared.scad"] == "shared_sliding_lid.scad"
    assert File.read!(Path.join(p.dir, "lid.scad")) =~ "use <shared_sliding_lid.scad>"
    assert Drafts.object_hash(p, Scene.load(p), "box") == before
    assert File.read!(Path.join(p.dir, "shared.scad")) == "module shape() { cube(5); }"
  end

  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "a rewritten file shared by another part also receives a new name", %{p: p} do
    save(p, [
      obj("box", %{
        "source" => %{"type" => "scad", "file" => "box.scad", "defines" => %{"part" => "box"}}
      }),
      obj("lid", %{
        "source" => %{"type" => "scad", "file" => "box.scad", "defines" => %{"part" => "lid"}}
      })
    ])

    file(p, "box.scad", "use <shape.scad>\nshape();")
    file(p, "shape.scad", "module shape() { cube(5); }")
    {a, id} = draft(p, "Sliding lid")
    assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
    file(a, "shape.scad", "module shape() { cube(8); }")
    assert {:ok, _} = merge(p, a, id, ["lid"])
    lid = Scene.get(Scene.load(p), "lid")
    assert lid.source["file"] == "box_sliding_lid.scad"
    assert File.read!(Path.join(p.dir, lid.source["file"])) =~ "shape_sliding_lid.scad"
    assert File.read!(Path.join(p.dir, "box.scad")) == "use <shape.scad>\nshape();"
  end

  @tag spec: "clay.drafting_areas.clash_rules"
  test "id clashes and absent parents refuse before any destination file changes", %{p: p} do
    save(p, [obj("lid")])
    file(p, "lid.scad", "cube(5);")
    {a, id} = draft(p, "A")
    assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
    original = File.read!(Scene.path(a))
    assert {:error, message} = Copy.copy(p, "main", id, ["lid"], [])
    assert message =~ "replace: true"
    assert File.read!(Scene.path(a)) == original
    save(p, [obj("lid", %{"parent" => "box"}), obj("box")])
    file(p, "box.scad", "cube(10);")
    {b, other} = draft(p, "B")
    assert {:error, message} = Copy.copy(p, "main", other, ["lid"], [])
    assert message =~ "box"
    assert Scene.load(b).objects == []
    refute File.exists?(Path.join(b.dir, "lid.scad"))
  end

  @tag spec: "clay.drafting_areas.replace_refuses_a_moved_object"
  test "a slider, nudge or source edit blocks replace, while another part and visibility do not",
       %{p: p} do
    for change <- ~w(slider nudge source other hidden) do
      save(p, [obj("lid"), obj("box")])
      file(p, "lid.scad", "cube(5);")
      file(p, "box.scad", "cube(10);")
      {a, id} = draft(p, "Check #{change}")
      assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
      file(a, "lid.scad", "cube(7);")

      case change do
        "slider" ->
          assert {:ok, _} =
                   Scene.update_object(p, "lid", %{"source" => %{"defines" => %{"wall" => 3}}})

        "nudge" ->
          assert {:ok, _} =
                   Scene.update_object(p, "lid", %{"transform" => %{"translate" => [1, 0, 0]}})

        "source" ->
          file(p, "lid.scad", "cube(6);")

        "other" ->
          assert {:ok, _} =
                   Scene.update_object(p, "box", %{"transform" => %{"translate" => [1, 0, 0]}})

        "hidden" ->
          assert {:ok, _} = Scene.update_object(p, "lid", %{"visible" => false})
      end

      before = File.read!(Scene.path(p))

      if change in ~w(other hidden) do
        assert {:ok, _} = merge(p, a, id, ["lid"])
        assert File.read!(Path.join(p.dir, "lid.scad")) == "cube(7);"
        if change == "hidden", do: refute(Scene.get(Scene.load(p), "lid").visible)
      else
        assert {:error, message} = merge(p, a, id, ["lid"])

        assert message =~
                 if(change == "source",
                   do: "lid.scad",
                   else: if(change == "nudge", do: "transform", else: "source")
                 )

        assert File.read!(Scene.path(p)) == before
        refute File.read!(Path.join(p.dir, "lid.scad")) == "cube(7);"
      end
    end
  end

  @tag spec: "clay.drafting_areas.replace_refuses_a_moved_object"
  test "a pull through a second area still checks main", %{p: p} do
    save(p, [obj("lid")])
    file(p, "lid.scad", "cube(5);")
    {_a, first} = draft(p, "A")
    {b, second} = draft(p, "B")
    assert {:ok, _} = Copy.copy(p, "main", first, ["lid"], [])
    assert {:ok, _} = Copy.copy(p, first, second, ["lid"], [])
    assert {:ok, _} = Scene.update_object(p, "lid", %{"transform" => %{"translate" => [1, 0, 0]}})
    assert {:error, message} = merge(p, b, second, ["lid"])
    assert message =~ "changed in main"
  end

  @tag spec: "clay.drafting_areas.clash_rules"
  test "a replacement removes old carves and keeps shared hardware", %{p: p} do
    primitive = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}

    save(p, [
      obj("lid", %{"source" => primitive}),
      obj("box", %{"source" => primitive}),
      obj("cut", %{
        "role" => "volume",
        "parent" => "lid",
        "source" => primitive,
        "volume" => %{"kind" => "carve"}
      })
    ])

    {a, id} = draft(p, "A")
    assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
    assert {:ok, _} = Scene.remove_object(a, "cut")
    assert {:ok, _} = merge(p, a, id, ["lid"])
    assert Scene.get(Scene.load(p), "cut") == nil
  end

  @tag spec: "clay.drafting_areas.clash_rules"
  test "joints copy only when valid and preserve an unrelated destination joint", %{p: p} do
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
    objects = Enum.map(~w(box lid other), &obj(&1, %{"source" => source}))

    joint = %{
      "id" => "lid_join",
      "type" => "glue",
      "a" => "lid",
      "b" => "box",
      "purpose" => "Hold lid on box."
    }

    save(p, objects, [joint])
    {_a, id} = draft(p, "A")
    assert {:ok, report} = Copy.copy(p, "main", id, ["lid"], [])
    assert Enum.any?(report.notices, &String.contains?(&1, "Left out joint lid_join"))
    assert {:ok, report} = Copy.copy(p, "main", id, ["box"], [])
    assert report.notices == []
    {:ok, a} = Drafts.project(p, id)
    assert Scene.load(a).joints == [joint]
  end

  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "a retained joint copies after its retainer in either source order", %{p: p} do
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
    objects = Enum.map(~w(box lid), &obj(&1, %{"source" => source}))

    retainer = %{
      "id" => "catch",
      "type" => "glue",
      "a" => "lid",
      "b" => "box",
      "purpose" => "Hold lid"
    }

    hinge = %{
      "id" => "hinge",
      "type" => "hinge",
      "a" => "lid",
      "b" => "box",
      "purpose" => "Swing lid",
      "axis" => [1, 0, 0],
      "origin" => [0, 0, 0],
      "retained_by" => "catch"
    }

    for {joints, name} <- [{[hinge, retainer], "Hinge first"}, {[retainer, hinge], "Catch first"}] do
      save(p, objects, joints)
      {a, id} = draft(p, name)
      assert {:ok, report} = Copy.copy(p, "main", id, ~w(box lid), [])
      assert report.notices == []
      assert Enum.sort_by(Scene.load(a).joints, & &1["id"]) == Enum.sort_by(joints, & &1["id"])
    end
  end

  @tag spec: "clay.drafting_areas.replace_refuses_a_moved_object"
  test "rendered uses and joint order do not change authored hashes", %{p: p} do
    file(p, "lid.scad", "cube(1);")

    save(p, [
      obj("lid"),
      obj("fixture", %{
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 2]}
      })
    ])

    scene = Scene.load(p)
    before = Drafts.object_hash(p, scene, "lid")
    file(p, ".clay/out/objects/lid.eval.json", Jason.encode!(%{uses: [["negative", "fixture"]]}))
    assert Drafts.object_hash(p, scene, "lid") == before
    {a, id} = draft(p, "Pulled")
    assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
    file(p, ".clay/out/objects/lid.eval.json", Jason.encode!(%{uses: []}))
    assert {:ok, _} = merge(p, a, id, ["lid"])
  end

  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "copy removals refuse bad ids atomically and remove only named joints", %{p: p} do
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}

    joint = %{
      "id" => "glued",
      "type" => "glue",
      "a" => "lid",
      "b" => "box",
      "purpose" => "Hold lid"
    }

    save(p, Enum.map(~w(box lid other), &obj(&1, %{"source" => source})), [joint])
    {a, id} = draft(p, "Changed")
    assert {:ok, _} = Copy.copy(p, "main", id, ~w(box lid), [])
    assert :ok = Clay.Mechanics.Joints.remove(a, "glued")
    before = Scene.load(p)

    for {remove, reason} <- [
          {["missing"], "No object or joint missing in the destination."},
          {["../box"], "remove must name distinct object or joint ids."},
          {["other", "other"], "remove must name distinct object or joint ids."},
          {"other", "remove must name distinct object or joint ids."},
          {[nil], "remove must name distinct object or joint ids."}
        ] do
      assert {:error, ^reason} =
               Copy.copy(p, id, "main", ~w(box lid), replace: true, remove: remove)

      assert Scene.load(p) == before
    end

    assert {:ok, report} =
             Copy.copy(p, id, "main", ~w(box lid), replace: true, remove: ["other", "glued"])

    assert report.removed == ["other", "glued"]
    assert Enum.map(Scene.load(p).objects, & &1.id) == ~w(box lid)
    assert Scene.load(p).joints == []
  end

  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "a partial pull never gives a replace copy permission to delete Main's omitted joint", %{
    p: p
  } do
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
    objects = Enum.map(~w(base lid latch), &obj(&1, %{"source" => source}))

    catch_joint = %{
      "id" => "lid_catch",
      "type" => "glue",
      "a" => "lid",
      "b" => "latch",
      "purpose" => "Hold lid"
    }

    root = %{
      "id" => "latch_root",
      "type" => "glue",
      "a" => "latch",
      "b" => "base",
      "purpose" => "Hold latch"
    }

    hinge = %{
      "id" => "lid_hinge",
      "type" => "hinge",
      "a" => "lid",
      "b" => "base",
      "purpose" => "Swing lid",
      "axis" => [1, 0, 0],
      "origin" => [0, 0, 0],
      "retained_by" => "lid_catch"
    }

    joints = [hinge, catch_joint, root]
    save(p, objects, joints)
    assert {:ok, meta} = Drafts.open(p, "Partial", objects: ~w(base lid))
    a = Drafts.project(p, meta)
    assert Scene.load(a).joints == []
    assert Enum.any?(meta["notices"] || [], &String.contains?(&1, "lid_hinge"))

    for remove <- [[], ["lid_hinge"]] do
      save(p, objects, joints)
      assert {:ok, report} = merge(p, a, meta["id"], ~w(base lid), replace: true, remove: remove)

      if remove == [] do
        assert [notice] = report.notices
        assert notice =~ "Main keeps joint lid_hinge"
        assert notice =~ ~s(Pass remove: ["lid_hinge"] to delete it.)
      else
        assert report.notices == []
      end

      assert Enum.sort(Enum.map(Scene.load(p).joints, & &1["id"])) ==
               Enum.sort(~w(lid_hinge lid_catch latch_root) -- remove)
    end
  end

  @tag spec: "clay.drafting_areas.replace_refuses_a_moved_object"
  test "legacy pulled hashes still accept an unchanged Main and refuse a real edit", %{p: p} do
    fixture =
      obj("fixture", %{
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 2]}
      })

    for changed <- [false, true] do
      save(p, [obj("lid"), fixture])
      file(p, "lid.scad", "cube(1);")

      file(
        p,
        ".clay/out/objects/lid.eval.json",
        Jason.encode!(%{uses: [["negative", "fixture"]]})
      )

      legacy =
        Drafts.object_hash(p, Scene.load(p), "lid", owned: false)
        |> Map.delete("owned")
        |> Map.put("from", "main")

      assert Map.has_key?(legacy["family"], "fixture")

      {a, id} = draft(p, "Legacy #{changed}")
      assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
      {:ok, meta} = Drafts.get(p, id)
      assert meta["pulled"]["lid"]["owned"] == true
      meta = put_in(meta, ["pulled", "lid"], legacy)
      File.write!(Project.path(a, "draft.json"), Jason.encode!(meta))
      file(a, "lid.scad", "cube(7);")
      if changed, do: file(p, "lid.scad", "cube(9);")

      if changed do
        assert {:error, message} = merge(p, a, id, ["lid"])
        assert message =~ "changed in main"
      else
        assert Drafts.origin_changes(p, meta) == %{}
        assert {:ok, _} = merge(p, a, id, ["lid"])
        assert File.read!(Path.join(p.dir, "lid.scad")) == "cube(7);"
      end
    end
  end

  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "a copied removal retires its pull so the draft can add that id again", %{p: p} do
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
    latch = obj("latch", %{"source" => source})
    save(p, [obj("base", %{"source" => source}), latch])
    assert {:ok, meta} = Drafts.open(p, "Latch", objects: ["latch"])
    a = Drafts.project(p, meta)
    assert {:ok, _} = Scene.remove_object(a, "latch")
    assert {:ok, _} = Copy.copy(p, meta["id"], "main", [], remove: ["latch"])
    refute Drafts.reminder_line(p) =~ "moved on main"
    assert {:ok, _} = Scene.add_objects(a, [Object.to_map(latch)])
    assert {:ok, _} = merge(p, a, meta["id"], ["latch"])
    assert Scene.get(Scene.load(p), "latch")
  end

  @tag spec: "clay.drafting_areas.clash_rules"
  test "default colours are picked again, chosen colours and destination visibility stay", %{p: p} do
    for id <- ~w(one two three), do: file(p, "#{id}.scad", "cube(5);")
    save(p, [obj("one"), obj("two"), obj("three", %{"color" => "#123456"})])
    {a, id} = draft(p, "A")
    assert {:ok, _} = Copy.copy(p, "main", id, ~w(one two three), [])
    scene = Scene.load(a)
    assert Scene.get(scene, "one").color != Scene.get(scene, "two").color
    assert Scene.get(scene, "three").color == "#123456"
  end

  @tag spec: "clay.drafting_areas.clash_rules"
  test "outside paths, draft paths, symlink inputs and malformed ids refuse without writing", %{
    p: p
  } do
    {a, id} = draft(p, "A")

    for {path, reason} <- [
          {"../outside.scad", "../outside.scad doesn't exist. Copy needs all of its files."},
          {".clay/drafts/b/y.stl",
           ".clay/drafts/b/y.stl doesn't exist. Copy needs all of its files."},
          {".clay/scene.json",
           "#{Path.join(p.dir, ".clay/scene.json")} is Clay's state, so it can't be a copied input."}
        ] do
      o = obj("bad", %{"source" => %{"type" => "scad", "file" => "bad.scad"}})
      save(p, [o])
      file(p, "bad.scad", "import(\"#{path}\");")
      assert {:error, ^reason} = Copy.copy(p, "main", id, ["bad"], [])
      assert Scene.load(a).objects == []
      refute File.exists?(Path.join(a.dir, "bad.scad"))
    end

    file(p, "real.scad", "cube(3);")
    File.ln_s!("real.scad", Path.join(p.dir, "linked.scad"))
    save(p, [obj("bad", %{"source" => %{"type" => "scad", "file" => "linked.scad"}})])

    assert {:error,
            "linked.scad points outside the source or through a symlink. Files must stay inside the source."} =
             Copy.copy(p, "main", id, ["bad"], [])

    for {ids, reason} <- [
          {[], "Name at least one object in objects, or an id in remove."},
          {nil, "Name at least one object in objects."},
          {["../bad"], "objects must name distinct object ids."},
          {["bad", "bad"], "objects must name distinct object ids."},
          {[12], "objects must name distinct object ids."}
        ] do
      assert {:error, ^reason} = Copy.copy(p, "main", id, ids, [])
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "a reworked lid from box.scad renders without changing main's box, and a second copy works",
       %{p: p} do
    save(
      p,
      Enum.map(~w(box lid), fn id ->
        obj(id, %{
          "source" => %{
            "type" => "scad",
            "file" => "box.scad",
            "defines" => %{"lid" => id == "lid"}
          }
        })
      end)
    )

    file(p, "box.scad", "cube(lid ? 5 : 10);")
    {a, id} = draft(p, "Sliding lid")
    assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
    box = Drafts.object_hash(p, Scene.load(p), "box")
    file(a, "box.scad", "cube(lid ? 7 : 10);")
    file(p, ".clay/drafts/copies.jsonl", String.duplicate("{}\n", 199))
    assert {:ok, _} = Copy.copy(p, id, "main", ["lid"], replace: true)
    assert Drafts.object_hash(p, Scene.load(p), "box") == box
    assert Scene.get(Scene.load(p), "lid").source["file"] == "box_sliding_lid.scad"
    assert File.read!(Path.join(p.dir, "box.scad")) == "cube(lid ? 5 : 10);"
    file(a, "box.scad", "cube(lid ? 8 : 10);")
    assert {:ok, _} = Copy.copy(p, id, "main", ["lid"], replace: true)
    assert {:ok, _} = Assembly.render(p, views: false, broadcast: false)
    assert File.regular?(Assembly.stl_path(p, "lid"))

    entries =
      Project.path(p, "drafts/copies.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    assert length(entries) == 200
    assert Enum.all?(Enum.take(entries, -2), &(&1["before"]["box"] == &1["after"]["box"]))
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.clash_rules"
  test "failed draft renders refuse but broken main sources can be pulled for repair", %{p: p} do
    save(p, [obj("lid")])
    file(p, "lid.scad", "this is not OpenSCAD;")
    {a, id} = draft(p, "Repair")
    assert {:ok, _} = Copy.copy(p, "main", id, ["lid"], [])
    before = File.read!(Scene.path(p))
    assert {:error, message} = Copy.copy(p, id, "main", ["lid"], replace: true)
    assert message =~ "doesn't render"
    assert File.read!(Scene.path(p)) == before
    assert File.read!(Path.join(a.dir, "lid.scad")) == "this is not OpenSCAD;"
  end
end
