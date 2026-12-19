defmodule Clay.Workpad.DraftsUncopiedTest do
  use Clay.TestCase, async: true
  @moduletag area: :history

  alias Clay.{Project, Scene}
  alias Clay.Workpad.Drafts

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-uncopied-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    p = %Project{dir: dir, slug: "zt_uncopied", main: nil}
    since = DateTime.utc_now()
    {:ok, meta} = Drafts.open(p, "Sliding lid")
    draft = Drafts.project(p, meta)

    :ok =
      Scene.save(
        draft,
        Scene.from_map(%{
          "objects" => [
            %{
              "id" => "lid",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "lid.scad"}
            }
          ]
        })
      )

    File.write!(Path.join(draft.dir, "lid.scad"), "width = 10;\ncube(width);\n")
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{project: p, draft: draft, meta: meta, since: since}
  end

  @tag spec: "clay.print_flow.pending_work"
  test "changed and new objects count, pulled unchanged objects and context do not", ctx do
    assert [%{"name" => "Sliding lid", "objects" => ["lid"]}] =
             Drafts.uncopied(ctx.project, ctx.since)

    clean = Drafts.work_hashes(ctx.draft)
    metadata(ctx, %{"clean" => clean, "pulled" => %{"lid" => %{"hash" => clean["lid"]}}})
    assert Drafts.uncopied(ctx.project, ctx.since) == []
    File.write!(Path.join(ctx.draft.dir, "lid.scad"), "width = 12;\ncube(width);\n")
    assert [%{"objects" => ["lid"]}] = Drafts.uncopied(ctx.project, ctx.since)
    metadata(ctx, %{"context" => %{"lid" => true}})
    assert Drafts.uncopied(ctx.project, ctx.since) == []
  end

  @tag spec: "clay.print_flow.pending_work"
  test "a copied object is clean and an untouched older draft stays out", ctx do
    metadata(ctx, %{"clean" => Drafts.work_hashes(ctx.draft)})
    assert Drafts.uncopied(ctx.project, ctx.since) == []

    metadata(ctx, %{
      "clean" => %{},
      "at" => DateTime.to_iso8601(DateTime.shift(ctx.since, minute: -1))
    })

    old = ctx.since |> DateTime.shift(minute: -1) |> DateTime.to_unix()
    File.touch!(Path.join(ctx.draft.dir, "lid.scad"), old)
    File.touch!(Scene.path(ctx.draft), old)

    assert Drafts.uncopied(ctx.project, ctx.since) == []
    assert :ok = Drafts.touch(ctx.project, ctx.meta)
    assert [%{"objects" => ["lid"]}] = Drafts.uncopied(ctx.project, ctx.since)
  end

  @tag spec: "clay.print_flow.pending_work"
  test "copying new work between drafts keeps it pending in the destination", ctx do
    {:ok, target} = Drafts.open(ctx.project, "Other lid")

    assert {:ok, _} =
             Clay.Workpad.Drafts.Copy.copy(ctx.project, ctx.meta["id"], target["id"], ["lid"], [])

    assert [%{"id" => id, "objects" => ["lid"]}] = Drafts.uncopied(ctx.project, ctx.since)
    assert id == target["id"]
  end

  @tag spec: "clay.print_flow.pending_work"
  test "direct source edits in an older draft count across turn snapshots", ctx do
    metadata(ctx, %{
      "clean" => Drafts.work_hashes(ctx.draft),
      "at" => DateTime.to_iso8601(DateTime.shift(ctx.since, minute: -1))
    })

    Drafts.save_turn(ctx.project, ctx.since)
    assert Drafts.uncopied(ctx.project, ctx.since) == []
    File.write!(Path.join(ctx.draft.dir, "lid.scad"), "width = 12;\ncube(width);\n")
    Drafts.save_turn(ctx.project, ctx.since)
    assert [%{"objects" => ["lid"]}] = Drafts.uncopied(ctx.project, ctx.since)
  end

  @tag spec: "clay.print_flow.pending_work"
  test "malformed drafts do not block turn snapshots or hide healthy pending work", ctx do
    Drafts.save_turn(ctx.project, ctx.since)
    File.write!(Path.join(ctx.draft.dir, "lid.scad"), "cube(12);\n")

    for {object, index} <-
          Enum.with_index([
            %{"id" => "x", "role" => "part", "source" => "abc"},
            %{"id" => %{"bad" => 1}, "role" => "part", "source" => %{}}
          ]) do
      {:ok, meta} = Drafts.open(ctx.project, "Bad #{index}")
      draft = Drafts.project(ctx.project, meta)
      File.write!(Scene.path(draft), Jason.encode!(%{version: 1, objects: [object]}))

      Drafts.save_turn(ctx.project, ctx.since)
      assert [%{"objects" => ["lid"]}] = Drafts.uncopied(ctx.project, ctx.since)
      assert Drafts.reminder_line(ctx.project) =~ "won't load"
      assert :ok = Drafts.discard(ctx.project, meta["id"])
    end
  end

  @tag spec: "clay.print_flow.pending_work"
  test "a joint-only change is work left in the draft", ctx do
    box = %{
      "id" => "box",
      "role" => "part",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 2]}
    }

    {:ok, _} = Scene.add_objects(ctx.draft, [box])
    metadata(ctx, %{"clean" => Drafts.work_hashes(ctx.draft)})
    assert Drafts.uncopied(ctx.project, ctx.since) == []
    scene = Scene.load(ctx.draft)
    interference = Drafts.object_hashes(ctx.draft)
    replace_before = Drafts.object_hash(ctx.draft, scene, "box")["hash"]

    joint = %{
      "id" => "lid_on",
      "type" => "glue",
      "a" => "lid",
      "b" => "box",
      "purpose" => "Hold the lid on."
    }

    :ok = Scene.save(ctx.draft, %{scene | joints: [joint]})
    assert Drafts.object_hashes(ctx.draft) == interference
    refute Drafts.object_hash(ctx.draft, Scene.load(ctx.draft), "box")["hash"] == replace_before

    assert Enum.map(Clay.Workpad.Drafts.Copy.family(Scene.load(ctx.draft), ["lid"]), & &1.id) == [
             "lid"
           ]

    assert [%{"objects" => ["lid", "box"]}] = Drafts.uncopied(ctx.project, ctx.since)
  end

  @tag spec: "clay.print_flow.pending_work"
  test "reference studies, plugin sources and context never count as pending copies", ctx do
    for role <- ~w(reference source context) do
      scene = Scene.load(ctx.draft)
      study = %{hd(scene.objects) | id: "study", role: role}
      assert :ok = Scene.save(ctx.draft, %{scene | objects: [study]})
      assert Drafts.uncopied(ctx.project, ctx.since) == []
    end
  end

  @tag spec: "clay.print_flow.pending_work"
  test "an unrelated edit does not mark an unchanged option pending", ctx do
    base = %{
      "id" => "base",
      "role" => "part",
      "source" => %{"type" => "scad", "file" => "base.scad"}
    }

    assert {:ok, _} = Scene.add_objects(ctx.draft, [base])
    File.write!(Path.join(ctx.draft.dir, "base.scad"), "cube(30);\n")
    next_turn = DateTime.shift(ctx.since, second: 1)
    Drafts.save_turn(ctx.project, next_turn)
    assert :ok = Drafts.touch(ctx.project, ctx.meta)
    assert Drafts.uncopied(ctx.project, next_turn) == []
    File.write!(Path.join(ctx.draft.dir, "lid.scad"), "cube(2.8);\n")
    assert [%{"objects" => ["lid"]}] = Drafts.uncopied(ctx.project, next_turn)

    File.write!(Path.join(ctx.draft.dir, "base.scad"), "cube(31);\n")
    assert [%{"objects" => objects}] = Drafts.uncopied(ctx.project, next_turn)
    assert Enum.sort(objects) == ~w(base lid)
  end

  defp metadata(ctx, values) do
    file = Project.path(ctx.draft, "draft.json")
    meta = file |> File.read!() |> Jason.decode!() |> Map.merge(values)
    File.write!(file, Jason.encode!(meta))
  end
end
