defmodule Clay.HistoryTest do
  # The checkpoint regression suspends the shared thumbnail supervisor.
  # shared: the thumbnail supervisor suspended by the checkpoint regression
  use Clay.TestCase, async: false
  @moduletag area: :history

  alias Clay.{Chat, History, Project}

  # Other agents run tests concurrently in this checkout: a directory and a
  # PubSub topic of our own for every test.
  setup do
    unique = "#{System.pid()}_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "clay-history-test-#{unique}")
    File.mkdir_p!(Path.join(dir, ".clay"))

    on_exit(fn ->
      Clay.History.settle()
      File.rm_rf(dir)
    end)

    project = %Project{
      slug: "zt_history_#{unique}",
      dir: dir,
      title: "Holder",
      main: "holder.scad"
    }

    Chat.subscribe(Clay.Project.key(project))
    %{project: project, dir: dir}
  end

  defp put(dir, rel, text), do: File.write!(Path.join(dir, rel), text)

  # Whether another process could take the lock on `key` right now.
  defp free?(key) do
    id = {key, self()}
    taken = :global.set_lock(id, [node()], 0)
    if taken, do: :global.del_lock(id, [node()])
    taken
  end

  defp rev(dir, n, file), do: Path.join([dir, ".clay/history", n, file])

  # Saves revision 1 with the thumbnail supervisor suspended, runs `meanwhile` once the
  # revision's folder is in place and before its picture draws, then waits for the picture.
  defp checkpoint_before_thumbnail(p, meanwhile) do
    Clay.Test.Hosted.put_env(:history_thumbnails, true)
    History.settle()
    thumb_sup = Process.whereis(Clay.ThumbSup)
    :ok = :sys.suspend(thumb_sup)
    on_exit(fn -> :sys.resume(thumb_sup) end)
    :erlang.trace(thumb_sup, true, [:receive])
    parent = self()

    saver =
      start_supervised!(
        {Task, fn -> send(parent, {:saved, History.checkpoint(p, "Before edits", "user")}) end},
        id: make_ref()
      )

    assert_receive {:trace, ^thumb_sup, :receive, {:"$gen_call", {^saver, _}, _}}, 10_000
    :erlang.trace(thumb_sup, false, [:receive])
    meanwhile.()
    :ok = :sys.resume(thumb_sup)
    assert_receive {:saved, {:ok, %{"n" => 1}}}, 10_000
    History.settle()
  end

  defp edit(_dir, nil), do: :ok
  defp edit(dir, text), do: put(dir, "holder.scad", text)

  # Waits until the delete has removed a subfolder of `folder`, then swaps every one still
  # there for a link to its twin outside. Returns how many it swapped.
  defp swap_once_started(dir, folder, outside, names, deadline) do
    cond do
      Enum.any?(names, &(not File.dir?(Path.join(folder, &1), [:raw]))) ->
        Enum.count(names, &swap(dir, folder, outside, &1))

      System.monotonic_time(:millisecond) > deadline ->
        0

      true ->
        swap_once_started(dir, folder, outside, names, deadline)
    end
  end

  defp swap(dir, folder, outside, name) do
    path = Path.join(folder, name)

    with {:ok, %{type: :directory}} <- File.lstat(path, [:raw]),
         :ok <- File.rename(path, Path.join(dir, ".clay/aside-" <> name)),
         :ok <- File.ln_s(Path.join(outside, name), path) do
      true
    else
      _ -> false
    end
  end

  defp waiting_restore(project) do
    parent = self()

    caller =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :restore -> send(parent, {:restore_result, History.restore(project, 1)})
           end
         end},
        id: make_ref()
      )

    :erlang.trace(caller, true, [:send])
    send(caller, :restore)
    dir = project.dir

    assert_receive {:trace, ^caller, :send,
                    {:"$gen_call", _, {:set_lock, {{History, ^dir}, ^caller}}}, _},
                   10_000

    :erlang.trace(caller, false, [:send])
    caller
  end

  # Pause the detached restore after validation and Before publication, before
  # replacement. Losing its caller must not release either writer lock.
  defp checkpoint_barrier(p) do
    Clay.Test.Hosted.put_env(:history_thumbnails, true)
    History.settle()
    thumb_sup = Process.whereis(Clay.ThumbSup)
    :ok = :sys.suspend(thumb_sup)
    on_exit(fn -> :sys.resume(thumb_sup) end)
    :erlang.trace(thumb_sup, true, [:receive])
    caller = start_supervised!({Task, fn -> History.restore(p, 1) end}, id: make_ref())
    assert_receive {:trace, ^thumb_sup, :receive, {:"$gen_call", {restore, _}, _}}, 10_000
    :erlang.trace(thumb_sup, false, [:receive])
    restore_ref = Process.monitor(restore)
    caller_ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}
    refute free?({History, p.dir})
    refute free?({Clay.Scene, p.dir})
    {thumb_sup, restore, restore_ref}
  end

  defp queued_writer(p, fun) do
    parent = self()

    writer =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :write -> send(parent, {:write_result, fun.()})
           end
         end},
        id: make_ref()
      )

    :erlang.trace(writer, true, [:send])
    send(writer, :write)
    dir = p.dir

    assert_receive {:trace, ^writer, :send,
                    {:"$gen_call", _, {:set_lock, {{History, ^dir}, ^writer}}}, _},
                   30_000

    :erlang.trace(writer, false, [:send])
    refute_received {:write_result, _}
    writer
  end

  defp mesh_upload(p, width, name) do
    put(p.dir, "holder.scad", "cube([#{width},16,8]);\n")
    dest = Path.join(p.dir, name)
    File.write!(dest, box_stl(width * 1.0, 16.0, 8.0))
    dest
  end

  defp box_stl(w, d, h) do
    tris = [
      {{0.0, 0.0, -1.0}, {0.0, 0.0, 0.0}, {0.0, d, 0.0}, {w, d, 0.0}},
      {{0.0, 0.0, -1.0}, {0.0, 0.0, 0.0}, {w, d, 0.0}, {w, 0.0, 0.0}},
      {{0.0, 0.0, 1.0}, {0.0, 0.0, h}, {w, 0.0, h}, {w, d, h}},
      {{0.0, 0.0, 1.0}, {0.0, 0.0, h}, {w, d, h}, {0.0, d, h}},
      {{0.0, -1.0, 0.0}, {0.0, 0.0, 0.0}, {w, 0.0, 0.0}, {w, 0.0, h}},
      {{0.0, -1.0, 0.0}, {0.0, 0.0, 0.0}, {w, 0.0, h}, {0.0, 0.0, h}},
      {{0.0, 1.0, 0.0}, {0.0, d, 0.0}, {0.0, d, h}, {w, d, h}},
      {{0.0, 1.0, 0.0}, {0.0, d, 0.0}, {w, d, h}, {w, d, 0.0}},
      {{-1.0, 0.0, 0.0}, {0.0, 0.0, 0.0}, {0.0, 0.0, h}, {0.0, d, h}},
      {{-1.0, 0.0, 0.0}, {0.0, 0.0, 0.0}, {0.0, d, h}, {0.0, d, 0.0}},
      {{1.0, 0.0, 0.0}, {w, 0.0, 0.0}, {w, d, 0.0}, {w, d, h}},
      {{1.0, 0.0, 0.0}, {w, 0.0, 0.0}, {w, d, h}, {w, 0.0, h}}
    ]

    body =
      for {{nx, ny, nz}, {x1, y1, z1}, {x2, y2, z2}, {x3, y3, z3}} <- tris, into: <<>> do
        <<nx::little-float-32, ny::little-float-32, nz::little-float-32, x1::little-float-32,
          y1::little-float-32, z1::little-float-32, x2::little-float-32, y2::little-float-32,
          z2::little-float-32, x3::little-float-32, y3::little-float-32, z3::little-float-32,
          0::little-16>>
      end

    <<0::640, 12::little-32, body::binary>>
  end

  @tag spec: "clay.drafting_rule.turn_end_check"
  test "each changed turn keeps its starting files, after Undo or a hand edit too", %{
    project: p,
    dir: dir
  } do
    for {mode, width} <- [{:fresh, 10}, {:latest, 12}, {:undo, 10}, {:hand_edit, 13}] do
      File.rm_rf!(History.dir(p))
      put(dir, "holder.scad", "cube(10);\n")

      unless mode == :fresh do
        assert {:ok, _} = History.checkpoint(p, "Ten", "user")
        put(dir, "holder.scad", "cube(12);\n")
        assert {:ok, _} = History.checkpoint(p, "Twelve", "user")
      end

      if mode == :undo, do: assert({:ok, _} = History.restore(p, 1))
      if mode == :hand_edit, do: put(dir, "holder.scad", "cube(13);\n")
      baseline = History.snapshot(p)
      assert :unchanged = History.checkpoint_turn(p, baseline, "Unchanged")
      count = length(History.list(p))
      put(dir, "holder.scad", "cube(14);\n")
      assert {:ok, revision} = History.checkpoint_turn(p, baseline, "Fourteen")
      assert length(History.list(p)) == count + if(mode == :latest, do: 1, else: 2)
      [card] = ClayWeb.ChatComponents.revision_cards(History.list(p))
      assert card["before"] == revision["n"] - 1
      assert {:ok, _} = History.restore(p, card["before"])
      assert File.read!(Path.join(dir, "holder.scad")) == "cube(#{width});\n"
      History.settle()
    end
  end

  @tag spec: "clay.drafting_areas.replace_refuses_a_moved_object"
  test "reordering joints changes neither History nor the Main baseline", %{project: p} do
    source = %{"type" => "primitive", "shape" => "box", "size" => [1, 1, 1]}
    objects = for id <- ~w(box lid), do: %{"id" => id, "role" => "part", "source" => source}

    joints =
      for id <- ~w(first second),
          do: %{"id" => id, "type" => "glue", "a" => "lid", "b" => "box", "purpose" => "Hold lid"}

    scene = Clay.Scene.from_map(%{"objects" => objects, "joints" => joints})
    assert :ok = Clay.Scene.save(p, scene)
    before = History.fingerprint(p)
    main = Clay.Workpad.Drafts.main_hashes(p)
    work = Clay.Workpad.Drafts.work_hashes(p)
    mechanics = Clay.Mechanics.Spec.input_hash(p, scene, %{}, [])
    export = Clay.Export.input_hash(p)
    laser = Clay.Laser.Export.input_hash(p)
    assert :ok = Clay.Scene.save(p, %{scene | joints: Enum.reverse(joints)})
    assert History.fingerprint(p) == before
    assert Clay.Workpad.Drafts.main_hashes(p) == main
    assert Clay.Workpad.Drafts.work_hashes(p) == work
    assert Clay.Mechanics.Spec.input_hash(p, Clay.Scene.load(p), %{}, []) == mechanics
    assert Clay.Export.input_hash(p) == export
    assert Clay.Laser.Export.input_hash(p) == laser
  end

  describe "checkpoint/3" do
    @tag spec: "clay.drafting_rule.turn_end_check"
    test "nested sources and includes have revisions and restore without touching neighbours", %{
      project: p,
      dir: dir
    } do
      File.mkdir_p!(Path.join(dir, "parts"))
      put(dir, "holder.scad", "cube(1);\n")
      put(dir, "parts/lid.scad", "include <common.scad>\ncube(width);\n")
      put(dir, "parts/common.scad", "width = 5;\n")
      put(dir, "parts/unrelated.scad", "cube(99);\n")

      :ok =
        Clay.Scene.save(
          p,
          Clay.Scene.from_map(%{
            "objects" => [
              %{
                "id" => "lid",
                "role" => "part",
                "source" => %{"type" => "scad", "file" => "parts/lid.scad"}
              }
            ]
          })
        )

      before = History.fingerprint(p)
      assert {:ok, %{"n" => 1, "files" => files}} = History.checkpoint(p, "Original lid", "user")
      assert "parts/common.scad" in files
      refute "parts/unrelated.scad" in files
      put(dir, "parts/common.scad", "width = 6;\n")
      refute History.fingerprint(p) == before
      assert {:ok, %{"n" => 2}} = History.checkpoint(p, "Wider lid", "agent")
      assert History.diff(p, 1) =~ "+width = 6"
      assert {:ok, _} = History.restore(p, 1)
      assert File.read!(Path.join(dir, "parts/common.scad")) == "width = 5;\n"
      assert File.read!(Path.join(dir, "parts/unrelated.scad")) == "cube(99);\n"
    end

    @tag spec: "clay.drafting_rule.turn_end_check"
    test "scratch revision inputs never write through nested source or plugin links", %{
      project: p,
      dir: dir
    } do
      File.mkdir_p!(Path.join(dir, "parts"))
      File.mkdir_p!(Path.join(dir, ".clay/plugins/runs/one"))
      put(dir, "holder.scad", "cube(1);\n")
      put(dir, "parts/lid.scad", "cube(9);\n")
      put(dir, "parts/read-only.dat", "neighbour")
      put(dir, ".clay/plugins/runs/one/mesh.stl", "current mesh")
      File.mkdir_p!(Path.join(dir, ".clay/out/negative"))
      put(dir, ".clay/out/negative/tool__key.stl", "current negative")

      files = [
        {"holder.scad", "cube(1);\n"},
        {"parts/lid.scad", "cube(3);\n"},
        {".clay/plugins/runs/one/mesh.stl", "old mesh"},
        {".clay/out/negative/tool__key.stl", "old negative"}
      ]

      work = Path.join(dir, ".clay/out/revision-scratch")
      scratch = Clay.Projects.scratch(p, work, files)
      assert File.read!(Path.join(scratch.dir, "parts/lid.scad")) == "cube(3);\n"
      assert File.read!(Path.join(scratch.dir, ".clay/plugins/runs/one/mesh.stl")) == "old mesh"

      assert File.read!(Path.join(scratch.dir, ".clay/out/negative/tool__key.stl")) ==
               "old negative"

      assert File.read!(Path.join(dir, "parts/lid.scad")) == "cube(9);\n"
      assert File.read!(Path.join(dir, ".clay/plugins/runs/one/mesh.stl")) == "current mesh"
      assert File.lstat!(Path.join(scratch.dir, "parts/lid.scad")).type == :regular
      assert File.read!(Path.join(scratch.dir, "parts/read-only.dat")) == "neighbour"
    end

    @tag spec: "clay.drafting_rule.turn_end_check"
    test "snapshot and destination symlinks cannot redirect a nested restore", %{
      project: p,
      dir: dir
    } do
      File.mkdir_p!(Path.join(dir, "parts"))
      put(dir, "holder.scad", "cube(1);\n")
      put(dir, "parts/lid.scad", "cube(3);\n")

      :ok =
        Clay.Scene.save(
          p,
          Clay.Scene.from_map(%{
            "objects" => [
              %{
                "id" => "lid",
                "role" => "part",
                "source" => %{"type" => "scad", "file" => "parts/lid.scad"}
              }
            ]
          })
        )

      assert {:ok, _} = History.checkpoint(p, "Original", "user")
      outside = dir <> "-outside"
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "lid.scad"), "cube(99);\n")
      on_exit(fn -> File.rm_rf(outside) end)
      saved = rev(dir, "0001", "inputs/parts/lid.scad")
      File.rm!(saved)
      File.ln_s!(Path.join(outside, "lid.scad"), saved)
      File.write!(Path.join(outside, "lid.scad"), "cube(3);\n")
      put(dir, "holder.scad", "cube(2);\n")

      assert {:error, "the revision lists a file outside the project root: \"parts/lid.scad\""} =
               History.restore(p, 1)

      assert File.read!(Path.join(dir, "holder.scad")) == "cube(2);\n"
      assert File.lstat!(rev(dir, "0002", "inputs/parts/lid.scad")).type == :regular
      File.write!(Path.join(outside, "lid.scad"), "cube(99);\n")
      assert File.read!(rev(dir, "0002", "inputs/parts/lid.scad")) == "cube(3);\n"
      File.rm!(saved)
      File.write!(saved, "cube(3);\n")
      File.rm_rf!(Path.join(dir, "parts"))
      File.ln_s!(outside, Path.join(dir, "parts"))

      assert {:error, "the revision lists a file outside the project root: \"parts/lid.scad\""} =
               History.restore(p, 1)

      assert File.read!(Path.join(outside, "lid.scad")) == "cube(99);\n"
    end

    @tag :clay_py
    @tag spec: "clay.drafting_rule.turn_end_check"
    test "mesh inputs restore and unchanged snapshots share only immutable files", %{
      project: p,
      dir: dir
    } do
      input = ".clay/plugins/runs/one/mesh.stl"
      File.mkdir_p!(Path.dirname(Path.join(dir, input)))
      put(dir, "holder.scad", "cube(1);\n")
      first_mesh = File.read!(Path.expand("test/fixtures/cut_connectors/canonical/key.stl"))
      next_mesh = File.read!(Path.expand("test/fixtures/cut_connectors/canonical/cavity.stl"))
      put(dir, input, first_mesh)

      :ok =
        Clay.Scene.save(
          p,
          Clay.Scene.from_map(%{
            "objects" => [
              %{"id" => "lid", "role" => "part", "source" => %{"type" => "mesh", "file" => input}}
            ]
          })
        )

      assert {:ok, _} = History.checkpoint(p, "First mesh", "user")
      before = History.fingerprint(p)
      put(dir, input, next_mesh)
      refute History.fingerprint(p) == before
      assert {:ok, _} = History.checkpoint(p, "Second mesh", "agent")
      put(dir, "holder.scad", "cube(2);\n")
      assert {:ok, _} = History.checkpoint(p, "Changed code", "agent")
      stored2 = rev(dir, "0002", "inputs/" <> input)
      stored3 = rev(dir, "0003", "inputs/" <> input)
      assert File.stat!(stored2).inode == File.stat!(stored3).inode
      refute File.stat!(stored3).inode == File.stat!(Path.join(dir, input)).inode
      assert {:ok, _} = History.restore(p, 1)
      assert File.read!(Path.join(dir, input)) == first_mesh
      assert File.read!(stored2) == next_mesh
    end

    test "keeps the assembly guide's edits, and a restore puts them back or removes them", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, %{"n" => 1}} = History.checkpoint(p, "No guide yet", "agent")

      put(dir, ".clay/guide.json", ~s({"version": 1, "steps": []}\n))

      assert {:ok, %{"files" => ["holder.scad", ".clay/guide.json"]}} =
               History.checkpoint(p, "Made the guide", "agent")

      assert File.read!(rev(dir, "0002", "guide.json")) =~ "steps"

      put(dir, ".clay/guide.json", ~s({"version": 1, "steps": [{"title": "Edited"}]}\n))
      assert {:ok, _} = History.restore(p, 2)
      refute File.read!(Path.join(dir, ".clay/guide.json")) =~ "Edited"
      assert {:ok, _} = History.restore(p, 1)
      refute File.exists?(Path.join(dir, ".clay/guide.json"))
    end

    test "copies views.png as the thumbnail only while it shows the saved files", %{
      project: p,
      dir: dir
    } do
      File.mkdir_p!(Path.join(dir, ".clay/out"))
      put(dir, "holder.scad", "cube(1);\n")
      put(dir, ".clay/out/views.png", "png")
      drawn = System.os_time(:second)
      File.touch!(Path.join(dir, ".clay/out/views.png"), drawn)
      File.touch!(Path.join(dir, "holder.scad"), drawn - 1)

      assert {:ok, %{"thumb_url" => "/files/" <> _ = url}} =
               History.checkpoint(p, "drawn", "user")

      assert url =~ ".clay/history/0001/thumb.png?v="
      assert File.read!(rev(dir, "0001", "thumb.png")) == "png"

      # Edited in the second the picture was drawn, and never rendered since:
      # no thumbnail rather than maybe the old picture.
      put(dir, "holder.scad", "cube(2);\n")
      File.touch!(Path.join(dir, "holder.scad"), drawn)
      assert {:ok, %{"n" => 2, "thumb_url" => nil}} = History.checkpoint(p, "edited", "user")
    end

    test "a fit check rewriting the manifest leaves the picture current; new geometry doesn't", %{
      project: p,
      dir: dir
    } do
      File.mkdir_p!(Path.join(dir, ".clay/out/objects"))
      put(dir, "holder.scad", "cube(1);\n")
      put(dir, ".clay/out/objects/holder.stl", "solid")
      put(dir, ".clay/out/views.png", "png")
      put(dir, ".clay/out/scene.json", "{}")
      drawn = System.os_time(:second)
      File.touch!(Path.join(dir, "holder.scad"), drawn - 2)
      File.touch!(Path.join(dir, ".clay/out/objects/holder.stl"), drawn - 1)
      File.touch!(Path.join(dir, ".clay/out/views.png"), drawn)
      File.touch!(Path.join(dir, ".clay/out/scene.json"), drawn + 5)

      assert {:ok, %{"thumb_url" => "/files/" <> _}} =
               History.checkpoint(p, "fit checked", "user")

      put(dir, "holder.scad", "cube(2);\n")
      File.touch!(Path.join(dir, "holder.scad"), drawn - 2)
      File.touch!(Path.join(dir, ".clay/out/objects/holder.stl"), drawn + 5)
      assert {:ok, %{"n" => 2, "thumb_url" => nil}} = History.checkpoint(p, "rendered", "user")
    end
  end

  describe "hold/3" do
    @describetag spec: "clay.cut_plans.atomic_commit"

    test "saves inside the lock without letting it go until the outer call returns", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      free? = fn -> Task.await(Task.async(fn -> free?({History, dir}) end)) end

      assert {:ok, %{"n" => 1}, %{"n" => 2}, false} =
               History.hold(p, "user", fn save ->
                 {:ok, first} = save.("Before")
                 put(dir, "holder.scad", "cube(11);\n")
                 {:ok, second} = save.("After")
                 {:ok, first, second, free?.()}
               end)

      assert free?.()
      assert :unchanged = History.hold(p, "user", fn save -> save.("Again") end)

      assert {:error, "nothing to save: the project has no .scad files and no scene"} =
               History.hold(%{p | dir: dir <> "-none"}, "agent", & &1.("Empty"))
    end

    # The reason hold/3 exists: a :global.trans nested on the same id drops the outer
    # lock when it returns (OTP 28, global.erl).
    test "a nested :global.trans on the same id releases the outer lock", %{dir: dir} do
      id = {{History, dir}, self()}

      released =
        :global.trans(
          id,
          fn ->
            :global.trans(id, fn -> :ok end, [node()])
            Task.await(Task.async(fn -> free?({History, dir}) end))
          end,
          [node()]
        )

      assert released
    end
  end

  describe "restore/2" do
    @describetag :openscad

    for mode <- [:edit, :generate] do
      @tag writer_mode: mode
      @tag spec: "clay.history.restore_and_undo"
      test "guide #{mode} waits for the Before checkpoint and survives caller loss", %{
        project: p,
        dir: dir,
        writer_mode: mode
      } do
        put(dir, "holder.scad", "cube([10,16,8]);\n")

        original = %{
          "version" => 1,
          "intro" => "Original instructions",
          "intro_edited" => true,
          "steps" => []
        }

        put(dir, ".clay/guide.json", Jason.encode!(original))
        File.mkdir_p!(Project.path(p, "out/mechanics"))

        report = %{
          "input_hash" => "original",
          "sequence" => %{
            "ok" => true,
            "steps" => [
              %{
                "objects" => ["main"],
                "action" => "place",
                "base" => true,
                "joints" => [],
                "distance_mm" => 0
              }
            ]
          }
        }

        put(dir, ".clay/out/mechanics/report.json", Jason.encode!(report))
        assert {:ok, _} = History.checkpoint(p, "Ten", "user")
        put(dir, "holder.scad", "cube([29,16,8]);\n")
        put(dir, ".clay/guide.json", Jason.encode!(%{original | "intro" => "Before restore"}))
        assert {:ok, _} = Clay.Assembly.render(p, views: false)
        {thumb_sup, restore, restore_ref} = checkpoint_barrier(p)

        queued_writer(p, fn ->
          case mode do
            :edit ->
              Clay.MCP.Tools.call(
                "edit_guide",
                %{"step" => "intro", "notes" => "Later successful edit"},
                Project.key(p),
                %Clay.MCP.WorkerActor{project: p}
              )

            :generate ->
              Clay.Guide.generate(p, check: false)
          end
        end)

        assert Clay.Guide.load(p)["intro"] == "Before restore"
        :ok = :sys.resume(thumb_sup)

        case mode do
          :edit -> assert_receive {:write_result, %{isError: false}}, 30_000
          :generate -> assert_receive {:write_result, {:ok, _}}, 30_000
        end

        assert_receive {:DOWN, ^restore_ref, :process, ^restore, :normal}, 30_000
        expected = if mode == :edit, do: "Later successful edit", else: "Original instructions"
        assert Clay.Guide.load(p)["intro"] == expected
        assert length(History.list(p)) == 2

        assert Jason.decode!(File.read!(rev(dir, "0002", "guide.json")))["intro"] ==
                 "Before restore"

        if mode == :generate, do: assert(length(Clay.Guide.load(p)["steps"]) == 1)
      end
    end

    @tag :clay_py
    @tag spec: "clay.history.restore_and_undo"
    test "reference rescale waits for the Before checkpoint and retains its real mesh", %{
      project: p,
      dir: dir
    } do
      upload = mesh_upload(p, 10, "reference-upload.stl")
      assert {:ok, _} = Clay.Studio.normalize_reference(p, upload)
      original = File.read!(Project.reference_stl(p))
      assert {:ok, %{"files" => files}} = History.checkpoint(p, "Ten", "user")
      assert ".clay/reference.stl" in files
      put(dir, "holder.scad", "cube([29,16,8]);\n")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      {thumb_sup, restore, restore_ref} = checkpoint_barrier(p)

      queued_writer(p, fn -> Clay.Studio.rescale_reference(p, "x", 37) end)

      assert File.read!(Project.reference_stl(p)) == original
      :ok = :sys.resume(thumb_sup)
      assert_receive {:write_result, {:ok, %{"bbox_mm" => [37.0, _, _]}}}, 60_000
      assert_receive {:DOWN, ^restore_ref, :process, ^restore, :normal}, 30_000

      for {actual, expected} <-
            Enum.zip(Clay.Assembly.Stl.stats(Project.reference_stl(p)).bbox.size, [
              37.0,
              59.2,
              29.6
            ]) do
        assert_in_delta actual, expected, 0.00001
      end

      assert {:ok, meta} = Clay.Studio.reference_meta(p)
      assert meta["normalize"]["stl"] == Project.reference_stl(p)
      assert File.regular?(meta["normalize"]["glb"])
      assert {:ok, analysis} = Clay.Studio.reference_summary(p)
      assert File.stat!(analysis["mesh"]).inode == File.stat!(Project.reference_stl(p)).inode
      assert Enum.all?(analysis["images"], &File.regular?/1)
      assert File.read!(rev(dir, "0001", "inputs/.clay/reference.stl")) == original
      assert File.read!(rev(dir, "0002", "inputs/.clay/reference.stl")) == original
      assert Path.wildcard(Project.path(p, "out/reference-*")) == []
    end

    @tag :clay_py
    @tag spec: "clay.history.restore_and_undo"
    test "mesh import chooses its name and publishes its mesh after restore replacement", %{
      project: p,
      dir: dir
    } do
      upload = mesh_upload(p, 37, "upload.stl")
      old = mesh_upload(p, 10, "old.stl")
      File.mkdir_p!(Project.path(p, "objects"))
      File.cp!(old, Project.path(p, "objects/bracket.stl"))

      assert {:ok, _} =
               Clay.Scene.put_object(p, %{
                 "id" => "bracket",
                 "role" => "part",
                 "source" => %{"type" => "mesh", "file" => ".clay/objects/bracket.stl"}
               })

      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      assert {:ok, _} = Clay.Scene.remove_object(p, "bracket")
      File.rm!(Project.path(p, "objects/bracket.stl"))
      put(dir, "holder.scad", "cube([29,16,8]);\n")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      {thumb_sup, restore, restore_ref} = checkpoint_barrier(p)

      queued_writer(p, fn ->
        ClayWeb.SceneActions.import_mesh(
          p,
          Clay.Scene.load(p).objects,
          upload,
          %{"name" => "Bracket", "role" => "part"},
          fn _ -> :ok end
        )
      end)

      refute File.exists?(Project.path(p, "objects/bracket.stl"))
      :ok = :sys.resume(thumb_sup)
      assert_receive {:write_result, {:ok, object, %{"bbox_mm" => [37.0, 16.0, 8.0]}}}, 30_000
      assert_receive {:DOWN, ^restore_ref, :process, ^restore, :normal}, 30_000
      assert object.id == "bracket_2"
      assert Clay.Scene.get(Clay.Scene.load(p), object.id) == object

      assert Clay.Assembly.Stl.stats(Path.join(dir, object.source["file"])).bbox.size == [
               37.0,
               16.0,
               8.0
             ]

      assert Clay.Assembly.Stl.stats(Project.path(p, "objects/bracket.stl")).bbox.size == [
               10.0,
               16.0,
               8.0
             ]

      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      imported = Enum.find(Clay.Assembly.manifest(p)["objects"], &(&1["id"] == object.id))
      assert imported["bbox"]["size"] == [37.0, 16.0, 8.0]
      assert Path.wildcard(Project.path(p, "out/import-*")) == []
      assert length(History.list(p)) == 2
    end

    @tag :clay_py
    @tag spec: "clay.history.restore_and_undo"
    test "a slow reference normalization releases writer locks and refuses stale publication",
         %{project: p, dir: dir} do
      upload = mesh_upload(p, 10, "reference-upload.stl")
      assert {:ok, _} = Clay.Studio.normalize_reference(p, upload)
      original = File.read!(Project.reference_stl(p))
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube([29,16,8]);\n")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      History.settle()
      parent = self()
      command_id = make_ref()

      start_supervised!({Task,
       fn ->
         # Clay.Process registers each actual Python command with its owning job.
         # Delay that acknowledgement while restore runs, without mocking Python.
         Process.put(:clay_print_job, {parent, command_id})
         send(parent, {:write_result, Clay.Studio.rescale_reference(p, "x", 37)})
       end})

      assert_receive {:"$gen_call", from, {:command, ^command_id, _os_pid}}, 10_000
      assert free?({History, dir})
      assert free?({Clay.Scene, dir})
      assert File.read!(Project.reference_stl(p)) == original
      assert {:ok, %{"before" => 2}} = History.restore(p, 1)
      # Normalization and then analysis complete, but their stale result cannot
      # overwrite the restored reference or publish new metadata.
      GenServer.reply(from, :ok)
      assert_receive {:"$gen_call", analysis_from, {:command, ^command_id, _}}, 10_000
      GenServer.reply(analysis_from, :ok)
      assert_receive {:write_result, {:error, message}}, 30_000
      assert message == "Main changed while preparing the reference. Try again."
      assert File.read!(Project.reference_stl(p)) == original
      assert {:ok, meta} = Clay.Studio.reference_meta(p)
      assert meta["args"] == []
      assert Path.wildcard(Project.path(p, "out/reference-*")) == []
    end

    @tag :clay_py
    @tag spec: "clay.history.restore_and_undo"
    test "a slow import lets restore finish before publishing the uploaded mesh", %{
      project: p,
      dir: dir
    } do
      upload = mesh_upload(p, 37, "upload.stl")
      put(dir, "holder.scad", "cube([10,16,8]);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube([29,16,8]);\n")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      History.settle()
      parent = self()

      command_id = make_ref()

      start_supervised!(
        {Task,
         fn ->
           Process.put(:clay_print_job, {parent, command_id})

           result =
             ClayWeb.SceneActions.import_mesh(
               p,
               [],
               upload,
               %{"name" => "Bracket", "role" => "part"},
               fn _ -> :ok end
             )

           send(parent, {:write_result, result})
         end}
      )

      assert_receive {:"$gen_call", from, {:command, ^command_id, _os_pid}}, 10_000
      assert free?({History, dir})
      assert free?({Clay.Scene, dir})
      assert {:ok, %{"before" => 2}} = History.restore(p, 1)
      GenServer.reply(from, :ok)
      assert_receive {:write_result, {:ok, object, _}}, 30_000

      assert Clay.Assembly.Stl.stats(Path.join(dir, object.source["file"])).bbox.size == [
               37.0,
               16.0,
               8.0
             ]

      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      imported = Enum.find(Clay.Assembly.manifest(p)["objects"], &(&1["id"] == object.id))
      assert imported["bbox"]["size"] == [37.0, 16.0, 8.0]
    end

    @tag spec: "clay.history.restore_and_undo"
    test "MCP mixed parameters wait for restore and survive caller loss", %{
      project: p,
      dir: dir
    } do
      values = %{"holds" => ["chisel"], "width" => 37, "depth" => 23}

      source = fn width ->
        "holds = [];\nwidth = #{width}; // [5:50]\ndepth = 16; // [5:50]\n" <>
          "difference() { cube([width, depth, 8]);\n" <>
          "if (len(holds) > 0) translate([2, 2, -1]) cube([2, 2, 10]); }\n"
      end

      put(dir, "holder.scad", source.(10))

      assert {:ok, _} =
               Clay.Scene.update_object(p, "main", %{
                 "source" => %{"defines" => %{"depth" => 16}}
               })

      assert {:ok, _} =
               Clay.Scene.add_objects(p, [
                 %{
                   "id" => "chisel",
                   "role" => "fixture",
                   "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 10]}
                 }
               ])

      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", source.(29))
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      Clay.Test.Hosted.put_env(:history_thumbnails, true)
      History.settle()

      thumb_sup = Process.whereis(Clay.ThumbSup)
      :ok = :sys.suspend(thumb_sup)
      on_exit(fn -> :sys.resume(thumb_sup) end)
      :erlang.trace(thumb_sup, true, [:receive])

      caller = start_supervised!({Task, fn -> History.restore(p, 1) end}, id: :restore_caller)

      assert_receive {:trace, ^thumb_sup, :receive, {:"$gen_call", {restore, _}, _}}, 10_000
      :erlang.trace(thumb_sup, false, [:receive])
      restore_ref = Process.monitor(restore)
      caller_ref = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}
      refute free?({History, dir})
      refute free?({Clay.Scene, dir})
      assert File.read!(rev(dir, "0002", "holder.scad")) == source.(29)
      parent = self()

      editor =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :edit ->
                 result =
                   Clay.MCP.Tools.call(
                     "set_params",
                     %{"object" => "main", "values" => values, "render" => false},
                     Project.key(p),
                     %Clay.MCP.WorkerActor{project: p}
                   )

                 send(parent, {:edit_result, result})
             end
           end},
          id: :mcp_editor
        )

      :erlang.trace(editor, true, [:send])
      send(editor, :edit)

      assert_receive {:trace, ^editor, :send,
                      {:"$gen_call", _, {:set_lock, {{History, ^dir}, ^editor}}}, _},
                     10_000

      :erlang.trace(editor, false, [:send])
      assert File.read!(Path.join(dir, "holder.scad")) == source.(29)
      assert Clay.Scene.get(Clay.Scene.load(p), "main").source["defines"] == %{"depth" => 16}
      refute_received {:edit_result, _}
      :ok = :sys.resume(thumb_sup)

      assert_receive {:edit_result, %{isError: false}}, 30_000
      assert_receive {:DOWN, ^restore_ref, :process, ^restore, :normal}, 30_000
      expected = String.replace(source.(37), "holds = [];", ~s(holds = ["chisel"];))
      assert File.read!(Path.join(dir, "holder.scad")) == expected
      assert Clay.Scene.get(Clay.Scene.load(p), "main").source["defines"] == %{"depth" => 23}
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      main = Enum.find(Clay.Assembly.manifest(p)["objects"], &(&1["id"] == "main"))
      assert main["bbox"]["size"] == [37.0, 23.0, 8.0]
      assert length(History.list(p)) == 2
      assert File.read!(rev(dir, "0001", "holder.scad")) == source.(10)
      assert File.read!(rev(dir, "0002", "holder.scad")) == source.(29)
    end

    @tag spec: "clay.history.restore_and_undo"
    test "Tune waits for a committed restore checkpoint and its edit survives caller loss", %{
      project: p,
      dir: dir
    } do
      source = fn width -> "width = #{width}; // [5:50]\ncube([width, 16, 8]);\n" end
      put(dir, "holder.scad", source.(10))
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", source.(29))
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      Clay.Test.Hosted.put_env(:history_thumbnails, true)
      History.settle()

      thumb_sup = Process.whereis(Clay.ThumbSup)
      :ok = :sys.suspend(thumb_sup)
      on_exit(fn -> :sys.resume(thumb_sup) end)
      :erlang.trace(thumb_sup, true, [:receive])
      parent = self()

      caller =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :restore -> History.restore(p, 1)
             end
           end},
          id: :restore_caller
        )

      send(caller, :restore)

      # The installed Before revision is waiting for ThumbSup, after the
      # fingerprint check and before replacement of Main's inputs.
      assert_receive {:trace, ^thumb_sup, :receive, {:"$gen_call", {restore, _}, _}}, 10_000
      :erlang.trace(thumb_sup, false, [:receive])
      restore_ref = Process.monitor(restore)
      caller_ref = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}
      refute free?({History, dir})
      refute free?({Clay.Scene, dir})
      assert File.read!(rev(dir, "0002", "holder.scad")) == source.(29)

      tune =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :tune -> send(parent, {:tune_result, Clay.Studio.set_params(p, %{"width" => 37})})
             end
           end},
          id: :tune_caller
        )

      :erlang.trace(tune, true, [:send])
      send(tune, :tune)

      assert_receive {:trace, ^tune, :send,
                      {:"$gen_call", _, {:set_lock, {{History, ^dir}, ^tune}}}, _},
                     10_000

      :erlang.trace(tune, false, [:send])
      assert File.read!(Path.join(dir, "holder.scad")) == source.(29)
      refute_received {:tune_result, _}
      :ok = :sys.resume(thumb_sup)

      assert_receive {:tune_result, :ok}, 30_000
      assert_receive {:DOWN, ^restore_ref, :process, ^restore, :normal}, 30_000
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      assert File.read!(Path.join(dir, "holder.scad")) == source.(37)
      assert hd(Clay.Assembly.manifest(p)["objects"])["bbox"]["size"] == [37.0, 16.0, 8.0]
      assert length(History.list(p)) == 2
      assert File.read!(rev(dir, "0002", "holder.scad")) == source.(29)
    end

    @tag spec: "clay.history.restore_and_undo"
    test "queued parameter edits resolve the current source and overrides after History releases",
         %{
           project: p,
           dir: dir
         } do
      source = "width = 10; // [5:50]\ndepth = 16; // [5:50]\ncube([width, depth, 8]);\n"
      put(dir, "holder.scad", source)
      put(dir, "replacement.scad", source)
      parent = self()

      History.hold(p, "user", fn _save ->
        tune =
          start_supervised!(
            {Task,
             fn ->
               receive do
                 :tune ->
                   result = Clay.Studio.set_params(p, %{"width" => 37, "depth" => 23}, "main")
                   send(parent, {:tune_result, result})
               end
             end}
          )

        :erlang.trace(tune, true, [:send])
        send(tune, :tune)

        assert_receive {:trace, ^tune, :send,
                        {:"$gen_call", _, {:set_lock, {{History, ^dir}, ^tune}}}, _},
                       10_000

        :erlang.trace(tune, false, [:send])

        assert {:ok, _} =
                 Clay.Scene.update_object(p, "main", %{
                   "source" => %{"file" => "replacement.scad", "defines" => %{"depth" => 19}}
                 })
      end)

      assert_receive {:tune_result, :ok}, 10_000
      assert File.read!(Path.join(dir, "holder.scad")) == source

      assert File.read!(Path.join(dir, "replacement.scad")) ==
               String.replace(source, "width = 10;", "width = 37;")

      assert Clay.Scene.get(Clay.Scene.load(p), "main").source["defines"] == %{"depth" => 23}
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      holder = Enum.find(Clay.Assembly.manifest(p)["objects"], &(&1["id"] == "main"))
      assert holder["bbox"]["size"] == [37.0, 23.0, 8.0]
    end

    @tag spec: "clay.history.restore_and_undo"
    test "an overlapping restore refuses before History contention can hide the active claim", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube(29);\n")
      assembly_lock = {{Clay.Assembly, dir}, self()}
      history_lock = {{History, dir}, self()}
      assert :global.set_lock(assembly_lock, [node()], 0)
      on_exit(fn -> :global.del_lock(assembly_lock, [node()]) end)
      on_exit(fn -> :global.del_lock(history_lock, [node()]) end)
      parent = self()

      start_supervised!(
        {Task, fn -> send(parent, {:restore_a, History.restore(p, 1)}) end},
        id: :restore_a
      )

      assert_receive {:project, :changed}, 10_000
      assert :global.set_lock(history_lock, [node()], 0)
      record = File.read!(Project.path(p, "history/restored.json"))

      start_supervised!(
        {Task, fn -> send(parent, {:restore_b, History.restore(p, 1)}) end},
        id: :restore_b
      )

      # The second request must answer while A renders and History stays held.
      assert_receive {:restore_b, {:error, message}}, 10_000
      assert message =~ "A restore is already running"
      :global.del_lock(assembly_lock, [node()])
      assert_receive {:restore_a, {:ok, %{"n" => 1, "before" => 2}}}, 30_000
      :global.del_lock(history_lock, [node()])

      assert File.read!(Project.path(p, "history/restored.json")) == record
      assert length(History.list(p)) == 2
      assert File.read!(rev(dir, "0002", "holder.scad")) == "cube(29);\n"

      # Undo target (#2) remains intact after the overlapping restore was refused.
      assert {:ok, %{"n" => 2}} = History.restore(p, 2)
      assert File.read!(Path.join(dir, "holder.scad")) == "cube(29);\n"
    end

    @tag spec: "clay.history.restore_and_undo"
    test "caller loss while awaiting admission cannot overwrite a later Main edit", %{project: p} do
      scene =
        Clay.Scene.from_map(%{
          "objects" => [
            %{
              "id" => "box",
              "role" => "part",
              "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 16, 8]}
            }
          ]
        })

      assert :ok = Clay.Scene.save(p, scene)
      assert {:ok, _} = History.checkpoint(p, "Twenty", "user")

      assert {:ok, _} =
               Clay.Scene.update_object(p, "box", %{"source" => %{"size" => [29, 16, 8]}})

      lock = {{History, p.dir}, self()}
      assert :global.set_lock(lock, [node()], 0)
      on_exit(fn -> :global.del_lock(lock, [node()]) end)
      caller = waiting_restore(p)
      ref = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}

      assert {:ok, _} =
               Clay.Scene.update_object(p, "box", %{"source" => %{"size" => [37, 16, 8]}})

      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      :global.del_lock(lock, [node()])

      assert :ok = History.hold(p, "user", fn _ -> :ok end)
      assert hd(Clay.Scene.load(p).objects).source["size"] == [37, 16, 8]
      assert hd(Clay.Assembly.manifest(p)["objects"])["bbox"]["size"] == [37.0, 16.0, 8.0]
      refute File.exists?(Project.path(p, "history/restored.json"))
      assert length(History.list(p)) == 1
    end

    @tag spec: "clay.history.restore_and_undo"
    test "a queued restore refuses a later Main edit before making a Before revision", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube(20);\n")
      lock = {{History, p.dir}, self()}
      assert :global.set_lock(lock, [node()], 0)
      on_exit(fn -> :global.del_lock(lock, [node()]) end)
      waiting_restore(p)
      [main] = Clay.Scene.load(p).objects
      assert {:ok, _} = Clay.Scene.update_object(p, main.id, %{"visible" => false})
      before = History.snapshot(p)
      :global.del_lock(lock, [node()])

      assert_receive {:restore_result, {:error, message}}, 10_000
      assert message =~ "Main changed after you asked to restore"
      assert History.snapshot(p) == before
      assert length(History.list(p)) == 1
      refute File.exists?(Project.path(p, "history/restored.json"))
    end

    @tag spec: "clay.history.restore_and_undo"
    test "a queued restore refuses a newer revision even when Main returns to the same bytes", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube(20);\n")

      History.hold(p, "user", fn save ->
        waiting_restore(p)
        put(dir, "holder.scad", "cube(30);\n")
        assert {:ok, _} = save.("Thirty")
        put(dir, "holder.scad", "cube(20);\n")
        assert {:ok, _} = save.("Twenty")
      end)

      assert_receive {:restore_result, {:error, message}}, 10_000
      assert message =~ "Main changed after you asked to restore"
      assert File.read!(Path.join(dir, "holder.scad")) == "cube(20);\n"
      assert length(History.list(p)) == 3
      refute File.exists?(Project.path(p, "history/restored.json"))
    end

    @tag spec: "clay.history.restore_and_undo"
    test "finishes rendering after the caller exits following the restore broadcast", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube(20);\n")
      assert {:ok, _} = History.checkpoint(p, "Twenty", "user")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      History.settle()
      lock = {{Clay.Assembly, p.dir}, self()}
      assert :global.set_lock(lock, [node()], 0)
      on_exit(fn -> :global.del_lock(lock, [node()]) end)
      caller = start_supervised!({Task, fn -> History.restore(p, 1) end})

      assert_receive {:project, :changed}, 30_000
      assert File.read!(Path.join(dir, "holder.scad")) == "cube(10);\n"
      assert hd(Clay.Assembly.manifest(p)["objects"])["bbox"]["size"] == [20.0, 20.0, 20.0]
      ref = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
      assert {:error, message} = History.restore(p, 1)
      assert message =~ "A restore is already running"
      :global.del_lock(lock, [node()])

      assert_receive {:viewer, :scene,
                      %{"objects" => [%{"bbox" => %{"size" => [10.0, 10.0, 10.0]}}]}},
                     30_000

      assert :ok = Clay.Assembly.while_idle(p, fn -> :ok end)
      assert hd(Clay.Assembly.manifest(p)["objects"])["bbox"]["size"] == [10.0, 10.0, 10.0]
      assert File.read!(Path.join(dir, "holder.scad")) == "cube(10);\n"
    end

    @tag spec: "agents.proposals.pick"
    test "the restored revision survives edits and checkpoints and changes on Redo", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube(20);\n")
      assert {:ok, _} = History.checkpoint(p, "Twenty", "user")
      since = DateTime.utc_now()
      refute History.restored_to?(p, 1, since)
      assert {:ok, _} = History.restore(p, 1)
      put(dir, "holder.scad", "cube(30);\n")
      assert {:ok, _} = History.checkpoint(p, "My edit", "user")
      assert History.restored_to?(p, 1, since)
      refute History.restored_to?(p, 2, since)
      refute History.restored_to?(p, 1, DateTime.add(DateTime.utc_now(), 1, :second))
      assert {:ok, _} = History.restore(p, 2)
      refute History.restored_to?(p, 1, since)
      assert History.restored_to?(p, 2, since)

      for data <- [%{"n" => 2, "at" => nil}, %{"n" => 2, "at" => "bad date"}] do
        File.write!(Project.path(p, "history/restored.json"), Jason.encode!(data))
        refute History.restored_to?(p, 2, since)
      end
    end

    @tag spec: "agents.proposals.pick"
    test "unsafe or unwritable restore records refuse and keep the current design", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      put(dir, "holder.scad", "cube(20);\n")
      assert {:ok, _} = History.checkpoint(p, "Twenty", "user")
      before = History.fingerprint(p)
      outside = Path.join(System.tmp_dir!(), "clay-history-record-#{Ecto.UUID.generate()}")
      File.write!(outside, "leave this file alone")
      on_exit(fn -> File.rm(outside) end)
      File.ln_s!(outside, Project.path(p, "history/restored.json"))

      assert {:error,
              "History's restore record could not be opened safely. Your design is unchanged."} =
               History.restore(p, 1)

      assert History.fingerprint(p) == before
      assert File.read!(outside) == "leave this file alone"

      File.rm!(Project.path(p, "history/restored.json"))
      File.mkdir!(Project.path(p, "history/restored.json"))

      assert {:error, "History could not record the restore. Your design was put back."} =
               History.restore(p, 1)

      assert History.fingerprint(p) == before
    end

    @tag spec: ["clay.history.restore_and_undo"]
    test "puts a revision back after saving the current state, and the undo restores that", %{
      project: p,
      dir: dir
    } do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, %{"n" => 1}} = History.checkpoint(p, "Plain cube", "agent")

      put(dir, "holder.scad", "cube(20);\n")
      put(dir, "clip.scad", "cube(3);\n")

      scene =
        ~s({"version": 1, "objects": [{"id": "main", "role": "part", "source": {"type": "scad", "file": "holder.scad"}}]}\n)

      put(dir, ".clay/scene.json", scene)

      assert {:ok, restored} = History.restore(p, 1)
      assert %{"n" => 1, "label" => "Plain cube", "before" => 2} = restored
      refute Map.has_key?(restored, "render_error")

      assert File.read!(Path.join(dir, "holder.scad")) == "cube(10);\n"
      refute File.exists?(Path.join(dir, "clip.scad")), "a file the revision doesn't have stays"
      refute File.exists?(Path.join(dir, ".clay/scene.json")), "the revision's scene was implicit"
      assert Clay.Assembly.Stl.stats(Project.model_stl(p)).bbox.size == [10.0, 10.0, 10.0]

      assert %{"source" => "restore", "label" => "Before restoring #1"} = History.get(p, 2)
      assert_received {:history, :changed}

      # Undo: the "before" revision brings everything back.
      assert {:ok, %{"n" => 2, "before" => 3}} = History.restore(p, restored["before"])
      assert File.read!(Path.join(dir, "clip.scad")) == "cube(3);\n"
      assert File.read!(Path.join(dir, ".clay/scene.json")) == scene
      assert Clay.Assembly.Stl.stats(Project.model_stl(p)).bbox.size == [20.0, 20.0, 20.0]
    end

    @tag spec: ["clay.history.restore_and_undo"]
    test "an unchanged project needs no new \"before\" revision", %{project: p, dir: dir} do
      put(dir, "holder.scad", "cube(10);\n")
      History.checkpoint(p, "v1", "user")
      put(dir, "holder.scad", "cube(11);\n")
      History.checkpoint(p, "v2", "user")

      assert {:ok, %{"n" => 1, "before" => 2}} = History.restore(p, 1)
      assert length(History.list(p)) == 2
      assert {:error, "no revision #5"} = History.restore(p, 5)
    end
  end

  describe "thumbnails" do
    @describetag :openscad

    setup do
      Clay.Test.Hosted.put_env(:history_thumbnails, true)
      :ok
    end

    test "a revision the files moved on from is drawn from its own files", %{project: p, dir: dir} do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)

      # "Before edits": nothing drew views.png, and the edit lands right away.
      assert {:ok, %{"n" => 1, "thumb_url" => nil}} =
               History.checkpoint(p, "Before edits", "user")

      assert_received {:history, :changed}
      put(dir, "holder.scad", "cube(40);\n")

      assert_receive {:history, :changed}, to_timeout(minute: 2)
      assert %{"thumb_url" => "/files/" <> _} = History.get(p, 1)
      assert File.read!(Path.join(dir, "holder.scad")) == "cube(40);\n"
      assert Path.wildcard(Path.join(dir, ".clay/out/thumbs/*")) == []
    end
  end

  describe "a scratch thumbnail" do
    # The edit lands while the thumbnail supervisor is suspended, so the thumbnail comes
    # from a scratch copy under .clay/out/thumbs. A file written or deleted in the outside
    # folder would move its mtime.
    @tag :tmp_dir
    @tag spec: "clay.drafting_areas.render_stays_inside"
    test "writes nothing through a linked .clay/out/thumbs", %{project: p, dir: dir, tmp_dir: tmp} do
      Clay.Test.Hosted.put_env(:history_thumbnails, true)
      outside = Path.join(tmp, "outside")
      File.mkdir_p!(outside)
      File.mkdir_p!(Path.join(dir, ".clay/out"))
      File.ln_s!(outside, Path.join(dir, ".clay/out/thumbs"))
      File.write!(Path.join(dir, ".clay/out/scene.json"), ~s({"objects": {}}))
      put(dir, "holder.scad", "cube(10);\n")
      File.touch!(outside, 946_684_800)

      History.settle()
      thumb_sup = Process.whereis(Clay.ThumbSup)
      :ok = :sys.suspend(thumb_sup)
      on_exit(fn -> :sys.resume(thumb_sup) end)
      :erlang.trace(thumb_sup, true, [:receive])
      parent = self()

      saver =
        start_supervised!(
          {Task, fn -> send(parent, {:saved, History.checkpoint(p, "Before edits", "user")}) end},
          id: make_ref()
        )

      assert_receive {:trace, ^thumb_sup, :receive, {:"$gen_call", {^saver, _}, _}}, 10_000
      :erlang.trace(thumb_sup, false, [:receive])
      put(dir, "holder.scad", "cube(40);\n")
      :ok = :sys.resume(thumb_sup)

      assert_receive {:saved, {:ok, %{"n" => 1}}}, 10_000
      History.settle()
      assert File.ls!(outside) == []
      assert File.stat!(outside, time: :posix).mtime == 946_684_800
    end
  end

  describe "a revision thumbnail" do
    @describetag :openscad
    @describetag :tmp_dir

    setup %{project: p, dir: dir} do
      put(dir, "holder.scad", "cube(10);\n")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      :ok
    end

    # The agent can predict the revision's number and plant thumb.png as a link while the
    # picture draws. An edit made meanwhile sends the drawing to a scratch copy.
    for {from, edit} <- [{"the live files", nil}, {"a scratch copy", "cube(40);\n"}] do
      @tag spec: "clay.history.never_follows_links"
      test "drawn from #{from} replaces a link at thumb.png instead of writing through it", %{
        project: p,
        dir: dir,
        tmp_dir: tmp
      } do
        target = Path.join(tmp, "target")
        File.write!(target, "outside")
        thumb = rev(dir, "0001", "thumb.png")

        checkpoint_before_thumbnail(p, fn ->
          File.ln_s!(target, thumb)
          edit(dir, unquote(edit))
        end)

        assert File.read!(target) == "outside"
        assert {:ok, %{type: :regular}} = File.lstat(thumb)
      end
    end

    @tag spec: "clay.history.never_follows_links"
    test "drawn for a revision folder swapped for a link writes nothing through it", %{
      project: p,
      dir: dir,
      tmp_dir: tmp
    } do
      outside = Path.join(tmp, "outside")
      File.mkdir_p!(outside)
      folder = Path.join(dir, ".clay/history/0001")

      checkpoint_before_thumbnail(p, fn ->
        File.rename!(folder, Path.join(tmp, "aside"))
        File.ln_s!(outside, folder)
      end)

      assert File.ls!(outside) == []
    end
  end

  describe "deleting a revision folder" do
    @describetag :tmp_dir

    # Once the delete has emptied a subfolder, every one still there is swapped for a link
    # to a twin outside holding the same file names. File.rm_rf/1 went on deleting by path
    # in the subfolder it had started, so through the link.
    for {what, folder, keep, n} <- [
          {"a half-written revision", ".tmp-evil", 100, 1},
          {"a pruned revision", "0001", 1, 2}
        ] do
      @tag spec: "clay.history.never_follows_links"
      test "follows no link swapped in while it deletes #{what}", %{
        project: p,
        dir: dir,
        tmp_dir: tmp
      } do
        history = Path.join(dir, ".clay/history")
        target = Path.join(history, unquote(folder))
        outside = Path.join(tmp, "outside")
        names = for i <- 1..10, do: "s#{i}"
        files = for i <- 1..100, do: "f#{i}"

        for name <- names do
          File.mkdir_p!(Path.join(target, name))
          File.mkdir_p!(Path.join(outside, name))

          for file <- files do
            File.write!(Path.join([target, name, file]), "inside")
            File.write!(Path.join([outside, name, file]), "outside")
          end
        end

        put(dir, "holder.scad", "cube(10);\n")
        deadline = System.monotonic_time(:millisecond) + 10_000
        parent = self()

        start_supervised!(
          {Task,
           fn ->
             send(parent, {:swapped, swap_once_started(dir, target, outside, names, deadline)})
           end}
        )

        assert {:ok, %{"n" => unquote(n)}} =
                 History.hold(p, "user", fn save -> save.(nil) end, keep: unquote(keep))

        assert_receive {:swapped, swapped}, 15_000
        assert swapped > 0, "the delete finished before any swap"

        lost =
          for name <- names,
              file <- files,
              not File.exists?(Path.join([outside, name, file])),
              do: {name, file}

        assert lost == [], "the delete followed links to #{length(lost)} files outside"
      end
    end
  end

  describe "settle/1" do
    # On control, Clay.Thumbnails draws other projects' cards under
    # Clay.ThumbSup too; only the hosted worker stops what is still drawing.
    @tag spec: "clay.history.settle"
    test "waits for the thumbnails still drawing and stops none" do
      {:ok, drawing} =
        Task.Supervisor.start_child(Clay.ThumbSup, fn ->
          receive do
            :done -> :ok
          end
        end)

      ref = Process.monitor(drawing)
      started = System.monotonic_time(:millisecond)
      assert :ok = History.settle(100)
      assert System.monotonic_time(:millisecond) - started >= 100
      refute_received {:DOWN, ^ref, _, _, _}

      send(drawing, :done)
      assert_receive {:DOWN, ^ref, :process, ^drawing, :normal}
    end
  end
end
