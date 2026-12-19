defmodule Clay.Agent.SeenTest do
  # shared: run_plugin spawns a TaskSup child that needs shared SQL sandbox ownership
  use Clay.DataCase, async: false
  @moduletag area: :agent
  import Clay.PluginFixtures, only: [run_plugin: 2]
  import ExUnit.CaptureLog

  alias Clay.{History, Project, Scene, Studio}
  alias Clay.Agent.Seen
  alias Clay.Plugins.Place

  @opening "[Clay: since you last looked, the user changed the scene in the app: "
  @closing ". Their changes are their design: keep them, and call scene before changing those.]"

  @box %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}
  @stand "width = 80; // [40:200]\nhollow = false;\ncube([width, 40, 10]);\n"

  @scene %{
    "version" => 1,
    "objects" => [
      %{
        "id" => "stand",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "stand.scad"}
      },
      %{
        "id" => "shelf",
        "role" => "part",
        "source" => %{
          "type" => "scad",
          "file" => "shelf.scad",
          "defines" => %{"depth" => 40, "feet" => [10, 10]}
        }
      },
      %{"id" => "block", "role" => "part", "source" => @box},
      %{"id" => "lid", "role" => "part", "source" => %{@box | "size" => [20, 20, 3]}},
      %{"id" => "tape", "role" => "fixture", "source" => %{@box | "size" => [10, 10, 10]}}
    ]
  }

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-seen-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, "stand.scad"), @stand)
    File.write!(Path.join(dir, "shelf.scad"), "depth = 30; // [10:100]\ncube([60, depth, 4]);\n")
    project = %Project{slug: "zt_seen", dir: dir, title: "Stand", main: "stand.scad"}
    :ok = Scene.save(project, Scene.from_map(@scene))

    on_exit(fn ->
      History.settle()
      File.rm_rf(dir)
    end)

    assert heard(project) == []
    %{project: project}
  end

  # What the agent's next turn opens with, as a list of changes; the turn then
  # opens, so what it heard is the new baseline.
  defp heard(project) do
    note = Seen.note(project)
    :ok = Seen.commit(project, note)

    case note.text do
      nil ->
        []

      @opening <> rest ->
        assert String.ends_with?(rest, @closing)
        rest |> String.replace_suffix(@closing, "") |> String.split("; ")
    end
  end

  # The agent's own turn: its tool calls see the scene, its CLI's exit the files.
  defp agent(project, change) do
    change.()
    :ok = Seen.saw_scene(project)
    :ok = Seen.port_closed(project)
  end

  defp edit(project, id, attrs), do: {:ok, _} = Scene.update_object(project, id, attrs)

  # A plugin run as Clay.Plugins.Place leaves it: the object is the run's mesh,
  # and what it was moves to a hidden source object.
  defp derive(project, id, plugin) do
    {:ok, _} =
      Scene.change(project, fn scene ->
        o = Scene.get(scene, id)
        from = if Scene.get(scene, "#{id}_src"), do: "#{id}_src_2", else: "#{id}_src"
        src = %{o | id: from, role: "source", parent: id, visible: false}
        derived = %{"from" => from, "plugin" => plugin, "run" => from, "output" => "mesh"}
        o = %{o | source: %{"type" => "mesh", "file" => "#{id}.stl"}, derived: derived}
        objects = Enum.map(scene.objects, &if(&1.id == id, do: o, else: &1))
        {:ok, %{scene | objects: objects ++ [src]}, nil}
      end)
  end

  # Clay.Plugins.Run saves the files before a run or a Remove from the app, and after.
  defp from_app(project, label, change) do
    _ = History.checkpoint(project, "Before #{label}", "user")
    change.()
    {:ok, _} = History.checkpoint(project, label, "user")
  end

  test "a change in the app is heard once; no change, no line", %{project: p} do
    edit(p, "block", %{"transform" => %{"translate" => [30, 0, 0]}})

    note = Seen.note(p)
    assert note.text == @opening <> "moved block" <> @closing
    :ok = Seen.commit(p, note)

    assert Seen.note(p).text == nil
  end

  test "each kind of change reads as what the user did", %{project: p} do
    rounds = [
      {fn -> edit(p, "lid", %{"parent" => "block"}) end, ["pinned lid to block"]},
      {fn -> edit(p, "lid", %{"anchor" => "top"}) end, ["pinned lid to block's top"]},
      {fn -> edit(p, "lid", %{"transform" => %{"translate" => [0, 0, 2]}}) end, ["moved lid"]},
      {fn -> edit(p, "lid", %{"parent" => nil, "anchor" => nil}) end, ["unpinned lid"]},
      {fn -> edit(p, "block", %{"source" => %{"size" => [30, 20, 20]}}) end, ["resized block"]},
      {fn ->
         edit(p, "block", %{
           "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 20, "h" => 5}
         })
       end, ["changed block's source"]},
      {fn -> edit(p, "lid", %{"name" => "Top"}) end, ["renamed lid to Top"]},
      {fn -> edit(p, "tape", %{"visible" => false}) end, ["hid tape"]},
      {fn -> edit(p, "tape", %{"visible" => true}) end, ["showed tape"]},
      {fn -> edit(p, "tape", %{"clearance" => 0.6}) end, ["changed tape's clearance 0.4 → 0.6"]},
      {fn -> edit(p, "tape", %{"role" => "context"}) end,
       ["changed tape's role fixture → context", "changed tape's color #60a5fa → #a8a29e"]},
      {fn -> edit(p, "stand", %{"print" => %{"material" => "petg"}}) end,
       ["changed stand's print"]},
      {fn ->
         {:ok, _} = Scene.put_object(p, %{"id" => "foot", "role" => "part", "source" => @box})
       end, ["added foot"]},
      {fn -> {:ok, _} = Scene.remove_object(p, "foot") end, ["removed foot"]}
    ]

    for {change, items} <- rounds do
      change.()
      assert heard(p) == items
    end
  end

  test "a joint added, changed and removed", %{project: p} do
    joint = %{
      "id" => "lid_on",
      "type" => "glue",
      "a" => "lid",
      "b" => "block",
      "purpose" => "Glued."
    }

    {:ok, _} = Scene.change_joints(p, &{:ok, &1 ++ [joint]})
    assert heard(p) == ["joined lid to block"]

    {:ok, _} =
      Scene.change_joints(p, fn [j] -> {:ok, [%{j | "purpose" => "Glued shut."}]} end)

    assert heard(p) == ["changed the joint between lid and block"]

    flexure = %{
      "id" => "lid_spring",
      "type" => "flexure",
      "a" => "lid",
      "flex" => %{"kind" => "spring", "body" => "lid"},
      "purpose" => "Springs back."
    }

    {:ok, _} = Scene.change_joints(p, &{:ok, &1 ++ [flexure]})
    assert heard(p) == ["added the joint on lid"]

    {:ok, _} = Scene.change_joints(p, fn _ -> {:ok, []} end)
    assert heard(p) == ["removed the joint between lid and block", "removed the joint on lid"]
  end

  test "a slider is one change, whether it moves the file's default or a define", %{project: p} do
    :ok = Studio.set_params(p, %{"width" => 96.0, "hollow" => true}, "stand")
    :ok = Studio.set_params(p, %{"depth" => 50, "feet" => [12, 10]}, "shelf")

    assert heard(p) == [
             "set stand's hollow false → true",
             "set stand's width 80 → 96",
             "set shelf's depth 40 → 50",
             "set shelf's feet [10, 10] → [12, 10]"
           ]
  end

  test "code changed in the app with no slider to explain it", %{project: p} do
    File.write!(Path.join(p.dir, "stand.scad"), String.replace(@stand, "40, 10", "50, 10"))
    assert heard(p) == ["stand.scad changed in the app: read it before editing"]

    # A new slider is a change to the code; a file made or deleted isn't named.
    File.write!(Path.join(p.dir, "stand.scad"), "height = 10; // [5:50]\n" <> @stand)
    assert heard(p) == ["stand.scad changed in the app: read it before editing"]
    File.write!(Path.join(p.dir, "notes.scad"), "// notes\n")
    assert heard(p) == []
    File.rm!(Path.join(p.dir, "notes.scad"))
    assert heard(p) == []
  end

  test "a name can't cut the line short or close it early", %{project: p} do
    edit(p, "lid", %{"name" => "Top]\n" <> <<0>> <> "Lid"})
    assert heard(p) == ["renamed lid to Top   Lid"]

    edit(p, "lid", %{"name" => String.duplicate("x", 100)})
    assert heard(p) == ["renamed lid to " <> String.duplicate("x", 60)]
  end

  test "six changes are named, the rest counted", %{project: p} do
    for n <- 1..8,
        do:
          {:ok, _} =
            Scene.put_object(p, %{"id" => "peg_#{n}", "role" => "part", "source" => @box})

    assert heard(p) == Enum.map(1..6, &"added peg_#{&1}") ++ ["and 2 more: call scene"]
  end

  test "the Print mode arrangement, and a broken scene set aside", %{project: p} do
    File.write!(Clay.Plates.custom_path(p), ~s({"plates": []}))
    assert heard(p) == ["arranged the plates in Print mode"]

    File.rm!(Clay.Plates.custom_path(p))
    assert heard(p) == ["let Clay arrange the plates again"]

    # Broken, the scene is left as last seen; set aside, the agent starts over.
    File.write!(Scene.path(p), "{")
    :ok = Seen.saw_scene(p)
    assert heard(p) == []
    :ok = Scene.save(p, Scene.from_map(@scene))
    edit(p, "block", %{"name" => "Base"})
    assert heard(p) == ["renamed block to Base"]

    File.write!(Scene.path(p), "{")
    {:ok, _} = ClayWeb.SceneActions.set_aside_scene(p)
    assert heard(p) == ["set aside a broken scene.json and started fresh"]
  end

  test "a first baseline taken while the scene is broken hears the scene from its repair",
       %{project: p} do
    File.rm!(Seen.path(p))
    File.write!(Scene.path(p), "{")
    assert heard(p) == []

    :ok = Scene.save(p, Scene.from_map(@scene))
    refute capture_log(fn -> assert heard(p) == [] end) =~ "[warning]"
    edit(p, "block", %{"name" => "Base"})
    assert heard(p) == ["renamed block to Base"]
  end

  test "the agent's own changes are never heard", %{project: p} do
    agent(p, fn ->
      edit(p, "block", %{"transform" => %{"translate" => [5, 0, 0]}})
      :ok = Studio.set_params(p, %{"width" => 120}, "stand")
      :ok = Studio.set_params(p, %{"depth" => 60}, "shelf")

      File.write!(
        Path.join(p.dir, "shelf.scad"),
        "depth = 30; // [10:100]\ncube([70, depth, 4]);\n"
      )

      File.write!(Clay.Plates.custom_path(p), ~s({"plates": []}))
    end)

    assert heard(p) == []
  end

  test "a restore past the agent's rewrite is named first; Undo after an edit is no restore",
       %{project: p} do
    {:ok, %{"n" => 1}} = History.checkpoint(p, "Before edits (09:00)", "user")
    assert heard(p) == []

    # The agent's turn rewrites stand and moves block, and is saved as version 2.
    agent(p, fn ->
      :ok = Studio.set_params(p, %{"width" => 120}, "stand")
      edit(p, "block", %{"transform" => %{"translate" => [5, 0, 0]}})
    end)

    {:ok, %{"n" => 2}} = History.checkpoint(p, "Made the stand wider.", "agent")

    # Undo on the turn's card goes back to version 1.
    {:ok, _} = History.restore(p, 1)
    assert heard(p) == ["restored version 1", "moved block", "set stand's width 120 → 80"]

    # Duplicate, then Undo: back to the version saved just before, so nothing.
    {:ok, %{"n" => 3}} = History.checkpoint(p, "Before duplicating Block", "user")
    {:ok, _} = Scene.put_object(p, %{"id" => "block_2", "role" => "part", "source" => @box})
    {:ok, %{"before" => 4}} = History.restore(p, 3)
    assert heard(p) == []

    # The same with nothing changed since the last version: Undo goes back to
    # the very version the agent last saw, so only an edit after it is heard.
    {:ok, %{"n" => n}} = History.checkpoint(p, "Saved from the phone", "user")
    assert heard(p) == []
    {:ok, _} = Scene.put_object(p, %{"id" => "block_2", "role" => "part", "source" => @box})
    {:ok, _} = History.restore(p, n)
    edit(p, "lid", %{"name" => "Cap"})
    assert heard(p) == ["renamed lid to Cap"]

    # After an edit, Duplicate saves a version and Undo restores it: only the edit.
    edit(p, "lid", %{"name" => "Top"})
    {:ok, %{"n" => u}} = History.checkpoint(p, "Before duplicating Block", "user")
    {:ok, _} = Scene.put_object(p, %{"id" => "block_2", "role" => "part", "source" => @box})
    {:ok, _} = History.restore(p, u)
    assert heard(p) == ["renamed lid to Top"]

    # A restore, then an edit, still names the restore: by its "Before restoring"
    # version, or by the "Before edits" one that holds its files.
    edit(p, "tape", %{"name" => "Tape"})
    {:ok, _} = History.restore(p, 1)
    edit(p, "lid", %{"name" => "Lid"})
    assert heard(p) == ["restored version 1", "renamed lid to Lid"]

    {:ok, _} = History.restore(p, 2)
    {:ok, _} = History.checkpoint(p, "Before edits (09:10)", "user")
    edit(p, "lid", %{"name" => "Top"})

    assert heard(p) == [
             "restored version 2",
             "moved block",
             "renamed lid to Top",
             "set stand's width 80 → 120"
           ]
  end

  defp finished_turn_after(p, mode) do
    if mode == :mid_turn do
      assert {:ok, _} = History.checkpoint(p, "Saved from the phone", "user")
      assert heard(p) == []
      baseline = History.snapshot(p)

      agent(p, fn ->
        :ok = Studio.set_params(p, %{"width" => 100}, "stand")
        assert {:ok, _} = History.checkpoint(p, "Before Texture on lid", "user")
        :ok = Studio.set_params(p, %{"width" => 110}, "stand")
        assert {:ok, _} = History.checkpoint(p, "Textured the lid.", "agent")
      end)

      assert {:ok, _} = History.checkpoint_turn(p, baseline, "Finished")
    else
      for width <- [100, 110] do
        assert heard(p) == []
        baseline = History.snapshot(p)
        agent(p, fn -> :ok = Studio.set_params(p, %{"width" => width}, "stand") end)
        assert {:ok, _} = History.checkpoint_turn(p, baseline, "Width #{width}")
      end

      if mode == :history_restore,
        do: assert(:ok = Studio.set_params(p, %{"width" => 115}, "stand"))

      assert {:ok, _} = History.restore(p, 2)
      assert "restored version 2" in heard(p)
      baseline = History.snapshot(p)
      agent(p, fn -> :ok = Studio.set_params(p, %{"width" => 110}, "stand") end)
      assert {:ok, _} = History.checkpoint_turn(p, baseline, "Repeat width 110")
    end
  end

  for mode <- [:undo, :history_restore, :mid_turn] do
    @tag :openscad
    @tag spec: "clay.drafting_rule.new_project_stays_empty_until_a_copy"
    test "a late Before this turn snapshot is not a user restore after #{mode}", %{project: p} do
      finished_turn_after(p, unquote(mode))

      assert :ok = Studio.set_params(p, %{"width" => 120}, "stand")

      File.write!(
        Path.join(p.dir, "shelf.scad"),
        "depth = 30; // [10:100]\ncube([70, depth, 4]);\n"
      )

      items = heard(p)
      refute Enum.any?(items, &String.starts_with?(&1, "restored version"))
      assert "set stand's width 110 → 120" in items
      assert "shelf.scad changed in the app: read it before editing" in items
      assert {:ok, _} = History.restore(p, 1)
      assert Enum.any?(heard(p), &String.starts_with?(&1, "restored version "))
    end
  end

  test "a restore explains the code it put back", %{project: p} do
    {:ok, %{"n" => 1}} = History.checkpoint(p, "Before edits (09:00)", "user")
    assert heard(p) == []

    agent(p, fn ->
      File.write!(Path.join(p.dir, "stand.scad"), String.replace(@stand, "40, 10", "50, 10"))
    end)

    {:ok, %{"n" => 2}} = History.checkpoint(p, "Made the stand deeper.", "agent")
    {:ok, _} = History.restore(p, 1)
    assert heard(p) == ["restored version 1"]
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 5)
  test "a plugin run from the app is one change, and so is removing it", %{project: p} do
    run = %{
      "plugin" => "texture",
      "inputs" => %{"object" => "stand"},
      "params" => %{"pattern" => "knurl"}
    }

    before = History.fingerprint(p)
    assert {:ok, %{"status" => "ok"}} = run_plugin(p, run)
    assert heard(p) == ["ran Surface texture on stand"]

    # Remove puts back the very files of the version saved before the run: no restore.
    assert {:ok, %{"reverted" => "stand"}} = run_plugin(p, %{"revert" => "stand"})
    assert History.fingerprint(p) == before
    assert heard(p) == ["undid Surface texture on stand"]
  end

  test "a plugin run from the app is one change, and so is its Remove, stacked or not",
       %{project: p} do
    File.write!(Path.join(p.dir, "stand.stl"), "solid stand\nendsolid stand\n")

    from_app(p, "Surface texture on stand", fn -> derive(p, "stand", "texture") end)
    assert heard(p) == ["ran Surface texture on stand"]

    # A plugin that is no longer installed is named by its id.
    from_app(p, "gone on stand", fn -> derive(p, "stand", "gone") end)
    assert heard(p) == ["ran gone on stand"]

    # Remove takes the newest run out, back to files saved since the agent's
    # last look but from before it: no restore.
    from_app(p, "removing gone from stand", fn -> {:ok, _} = Place.revert(p, "stand", nil) end)
    assert heard(p) == ["undid gone on stand"]

    from_app(p, "removing Surface texture from stand", fn ->
      {:ok, _} = Place.revert(p, "stand", nil)
    end)

    assert heard(p) == ["undid Surface texture on stand"]
  end

  test "a baseline Clay can't read or write costs the line, never the turn", %{project: p} do
    File.write!(Seen.path(p), Jason.encode!(%{"scene" => [], "order" => []}))
    edit(p, "block", %{"name" => "Base"})

    assert capture_log(fn -> assert heard(p) == [] end) =~ "[warning]"
    edit(p, "block", %{"name" => "Plinth"})
    assert heard(p) == ["renamed block to Plinth"]

    File.rm_rf!(Path.dirname(Seen.path(p)))
    File.write!(Path.dirname(Seen.path(p)), "")
    assert capture_log(fn -> assert heard(p) == [] end) =~ "[warning]"
  end

  test "the first turn writes a baseline and hears nothing; halves need one", %{project: p} do
    File.rm!(Seen.path(p))
    edit(p, "block", %{"name" => "Base"})

    :ok = Seen.saw_scene(p)
    :ok = Seen.port_closed(p)
    refute File.exists?(Seen.path(p))

    assert heard(p) == []
    assert File.regular?(Seen.path(p))
    edit(p, "block", %{"name" => "Plinth"})
    assert heard(p) == ["renamed block to Plinth"]
  end

  test "reports added and edited print/support zone volumes clearly", %{project: p} do
    {:ok, _} =
      Scene.put_object(p, %{
        "id" => "stand_stronger",
        "name" => "Stronger here",
        "role" => "volume",
        "volume" => %{"kind" => "settings", "settings" => %{"wall_loops" => 6}},
        "parent" => "stand",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      })

    assert heard(p) == ["added stand_stronger (prints differently on stand: box 10 x 10 x 10)"]

    edit(p, "stand_stronger", %{"volume" => %{"settings" => %{"sparse_infill_density" => 100}}})
    assert heard(p) == ["changed how stand_stronger prints"]

    edit(p, "stand_stronger", %{"volume" => %{"kind" => "supports"}})
    assert heard(p) == ["made stand_stronger enforce supports"]

    edit(p, "stand_stronger", %{"volume" => %{"kind" => "no_supports"}})
    assert heard(p) == ["made stand_stronger block supports"]
  end
end
