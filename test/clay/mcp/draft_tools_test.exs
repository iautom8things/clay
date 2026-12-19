defmodule Clay.MCP.DraftToolsTest do
  # shared: application config hosted, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :mcp
  import Ecto.Query
  require Phoenix.LiveViewTest

  alias Clay.{Chat, History, Project, Projects}
  alias Clay.Agent.Seen
  alias Clay.MCP.{DraftCalls, LocalActor, Tools, WorkerActor}
  alias Clay.Workpad.Drafts

  @stl """
  solid t
  facet normal 0 0 1
  outer loop
  vertex 0 0 0
  vertex 10 0 0
  vertex 0 10 0
  endloop
  endfacet
  facet normal 0 0 -1
  outer loop
  vertex 0 0 0
  vertex 0 10 0
  vertex 0 0 10
  endloop
  endfacet
  facet normal 0 -1 0
  outer loop
  vertex 0 0 0
  vertex 0 0 10
  vertex 10 0 0
  endloop
  endfacet
  facet normal 1 1 1
  outer loop
  vertex 10 0 0
  vertex 0 0 10
  vertex 0 10 0
  endloop
  endfacet
  endsolid t
  """

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_draft_tools_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    dir = Path.join(tmp, "zt_drafts")
    File.mkdir_p!(Path.join(dir, ".clay/media"))
    File.mkdir_p!(Path.join(dir, "parts"))
    File.mkdir_p!(Path.join(dir, ".clay/plugins/runs/one"))
    File.write!(Path.join(dir, "main.scad"), "cube(7);\n")

    File.write!(
      Path.join(dir, "parts/lid.scad"),
      "width = 20; // [10:40]\ncube([width, 10, 3]);\n"
    )

    File.write!(Path.join(dir, ".clay/guide.json"), "{}")
    File.write!(Path.join(dir, ".clay/media/input.png"), "input")
    File.write!(Path.join(dir, ".clay/plugins/runs/one/run.json"), "{}")
    project = Projects.get!("zt_drafts") |> Projects.ensure_clay_dir!()

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      History.settle()
      File.rm_rf(tmp)
    end)

    :ok = Seen.commit(project, Seen.note(project))

    areas =
      for name <- ["Sliding lid", "Hinged lid"] do
        {:ok, meta} = Drafts.open(project, name)
        p = Drafts.project(project, meta)

        File.write!(
          Path.join(p.dir, "part.scad"),
          "width = 20; // [10:40]\ncube([width,10,3]);\n"
        )

        File.write!(
          Project.path(p, "scene.json"),
          Jason.encode!(%{
            version: 1,
            objects: [
              %{id: "lid", role: "part", source: %{type: "scad", file: "part.scad"}}
            ]
          })
        )

        meta
      end

    %{project: project, areas: areas}
  end

  defp call(p, name, args),
    do: Tools.call(name, args, p.id, %LocalActor{project_id: p.id, tenant_id: p.tenant_id})

  defp text(result),
    do: result.content |> Enum.filter(&(&1.type == "text")) |> Enum.map_join("\n", & &1.text)

  @tag spec: [
         "agents.proposals.isolation",
         "clay.drafting_areas.copy_changes_only_what_it_names"
       ]
  test "copy_objects to Main lands and warns the agent while a comparison is open", %{
    project: p,
    areas: [a, b]
  } do
    args = %{"to" => "main", "objects" => ["lid"], "replace" => true, "render" => false}

    quiet = call(p, "copy_objects", Map.put(args, "from", a["id"]))
    refute quiet.isError, text(quiet)
    refute text(quiet) =~ "comparison"

    round = Clay.Repo.insert!(%Clay.Proposals.Round{project_id: p.id, request: "A lid"})
    warned = call(p, "copy_objects", Map.put(args, "from", b["id"]))
    refute warned.isError, text(warned)
    assert Clay.Scene.get(Clay.Scene.load(p), "lid")
    assert text(warned) =~ "A comparison is open on this project"
    assert text(warned) =~ "Take refuses a proposal that also changed lid"
    assert text(warned) =~ "unless the person chooses sources by part"

    Clay.Repo.update!(Ecto.Changeset.change(round, cancelled_at: DateTime.utc_now()))
    closed = call(p, "copy_objects", Map.put(args, "from", a["id"]))
    refute text(closed) =~ "comparison"
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "agents.proposals.waits"]
  test "copy_objects writes nothing when its turn ends while it waits on a render", %{
    project: p,
    areas: [a, b]
  } do
    test = self()
    from = a["id"]
    target = Drafts.project(p, b)
    before = File.read!(Project.path(target, "scene.json"))
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:agent_calls, p.id}, "turn-1")

    render =
      start_supervised!(
        {Task,
         fn ->
           Clay.Assembly.while_idle(target, fn ->
             send(test, :render_locked)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :render_locked

    copy =
      Task.async(fn ->
        receive do
          :go -> :ok
        end

        args = %{"from" => from, "to" => b["id"], "objects" => ["lid"], "replace" => true}
        call(p, "copy_objects", args)
      end)

    dst = target.dir
    wait = {Clay.Assembly, :while_idle, 3}
    :erlang.trace_pattern(wait, true, [:local])
    :erlang.trace(copy.pid, true, [:call])

    try do
      send(copy.pid, :go)
      # The turn ends only once the copy waits on the destination's render lock.
      assert_receive {:trace, _, :call, {Clay.Assembly, :while_idle, [%{dir: ^dst}, _, _]}}, 5_000
      :ok = Registry.unregister(Clay.AgentRegistry, {:agent_calls, p.id})
      send(render, :release)
    after
      :erlang.trace_pattern(wait, false, [:local])
    end

    result = Task.await(copy)
    assert result.isError
    assert text(result) == Clay.Workpad.Drafts.Copy.ended()
    assert File.read!(Project.path(target, "scene.json")) == before
  end

  @tag :openscad
  @tag spec: "clay.drafting_rule.new_project_stays_empty_until_a_copy"
  test "first landing replaces a retitled starter, Undo works and the draft can land again", %{
    project: p,
    areas: [a, b]
  } do
    File.write!(Path.join(p.dir, p.main), Projects.starter_scad(p.title))
    assert :ok = Clay.Scene.replace_file(p, nil)
    p = Projects.update(p, title: "Six vial case")
    baseline = History.snapshot(p)
    Chat.append(p, :tool, name: "copy_objects", summary: "lid")

    result =
      call(p, "copy_objects", %{
        "from" => a["id"],
        "to" => "main",
        "objects" => ["lid"],
        "render" => false
      })

    refute result.isError, text(result)
    assert Enum.map(Clay.Scene.load(p).objects, & &1.id) == ["lid"]

    [copy] =
      Enum.filter(Chat.history(p), &(&1["kind"] == "pad_item" and is_binary(&1["copy_summary"])))

    assert copy["copy_summary"] == "Copied the parts and removed the starter box"
    [turn] = ClayWeb.Chat.Turn.group(Chat.history(p))
    assert ClayWeb.Chat.Turn.label(turn) =~ "removed the starter box"
    assert {:ok, %{"n" => 2}} = History.checkpoint_turn(p, baseline, "Added the lid")
    assert {:ok, _} = History.restore(p, 1)
    assert Projects.placeholder?(p, p.main)
    refute Clay.Scene.get(Clay.Scene.load(p), "lid")
    refute Drafts.reminder_line(p) =~ "moved on main"
    refute text(call(p, "list_drafts", %{})) =~ "Changed in main: lid"

    for draft <- [a, a, b] do
      result =
        call(p, "copy_objects", %{
          "from" => draft["id"],
          "to" => "main",
          "objects" => ["lid"],
          "replace" => true,
          "render" => false
        })

      refute result.isError, text(result)
      assert Clay.Scene.get(Clay.Scene.load(p), "lid")
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_rule.new_project_stays_empty_until_a_copy"
  test "an undone replacement can land again, while a different Main edit still refuses", %{
    project: p
  } do
    alias Clay.Scene
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 2]}

    objects =
      Enum.map(
        ~w(base lid),
        &Scene.Object.from_map(%{"id" => &1, "role" => "part", "source" => source})
      )

    joint = %{
      "id" => "lid_glue",
      "type" => "glue",
      "a" => "lid",
      "b" => "base",
      "purpose" => "Hold lid"
    }

    assert :ok = Scene.save(p, %Scene{objects: objects, joints: [joint]})
    baseline = History.snapshot(p)
    refute call(p, "open_draft", %{"name" => "Thicker lid", "objects" => ["lid"]}).isError
    since = DateTime.utc_now()
    Drafts.save_turn(p, since)

    args = %{
      "from" => "thicker-lid",
      "to" => "main",
      "objects" => ["lid"],
      "replace" => true,
      "render" => false
    }

    for height <- [4, 5] do
      refute call(p, "update_object", %{
               "draft" => "thicker-lid",
               "id" => "lid",
               "source" => Map.put(source, "size", [10, 10, height]),
               "render" => false
             }).isError

      result = call(p, "copy_objects", args)
      refute result.isError, text(result)
      assert Drafts.uncopied(p, since) == []
    end

    assert {:ok, %{"n" => 2}} = History.checkpoint_turn(p, baseline, "Thickened the lid")
    assert {:ok, _} = History.restore(p, 1)
    assert Scene.get(Scene.load(p), "lid").source == source
    refute Drafts.reminder_line(p) =~ "moved on main"
    refute text(call(p, "list_drafts", %{})) =~ "Changed in main: lid"

    result = call(p, "copy_objects", args)
    refute result.isError, text(result)
    assert Scene.get(Scene.load(p), "lid").source == Map.put(source, "size", [10, 10, 5])
    assert Scene.load(p).joints == [joint]

    for height <- [4, 6] do
      different = Map.put(source, "size", [10, 10, height])
      assert {:ok, _} = Scene.update_object(p, "lid", %{"source" => different})
      assert call(p, "copy_objects", args).isError
      assert Scene.get(Scene.load(p), "lid").source == different
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_changes_only_what_it_names"
  test "a replacement reports a missing draft joint without removing it from Main", %{project: p} do
    alias Clay.Scene
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 2]}

    objects =
      for {id, name} <- [{"base", "Six-vial tray"}, {"lid", "Captive lid"}],
          do:
            Scene.Object.from_map(%{
              "id" => id,
              "name" => name,
              "role" => "part",
              "source" => source
            })

    hinge = %{
      "id" => "lid_hinge",
      "type" => "hinge",
      "a" => "lid",
      "b" => "base",
      "purpose" => "Swing lid",
      "axis" => [1, 0, 0],
      "origin" => [0, 0, 0]
    }

    for {mode, pull, copied} <- [
          {"context", %{"objects" => ["lid"], "context" => ["base"]}, ["lid"]},
          {"both", %{"objects" => ~w(base lid)}, ~w(base lid)},
          {"partial", %{"objects" => ["lid"]}, ["lid"]}
        ] do
      assert :ok = Scene.save(p, %Scene{objects: objects, joints: [hinge]})
      if mode == "context", do: assert({:ok, _} = Clay.Assembly.render(p, views: false))
      id = "glued-#{mode}"
      result = call(p, "open_draft", Map.put(pull, "name", "Glued #{mode}"))
      refute result.isError, text(result)

      if mode != "partial" do
        refute call(p, "joint", %{"draft" => id, "id" => "lid_hinge", "remove" => true}).isError

        refute call(p, "joint", %{
                 "draft" => id,
                 "id" => "lid_glue",
                 "type" => "glue",
                 "a" => "lid",
                 "b" => "base",
                 "purpose" => "Hold lid"
               }).isError
      end

      args = %{
        "from" => id,
        "to" => "main",
        "objects" => copied,
        "replace" => true,
        "render" => false
      }

      result = call(p, "copy_objects", args)
      refute result.isError, text(result)

      if mode == "partial" do
        refute text(result) =~ "Main keeps joint"
        assert Enum.map(Scene.load(p).joints, & &1["id"]) == ["lid_hinge"]
      else
        assert text(result) =~ "Main keeps joint lid_hinge between Captive lid and Six-vial tray"
        assert text(result) =~ ~s(Pass remove: ["lid_hinge"] to delete it.)
        assert Enum.sort(Enum.map(Scene.load(p).joints, & &1["id"])) == ~w(lid_glue lid_hinge)
      end

      if mode == "both" do
        result = call(p, "copy_objects", Map.put(args, "remove", ["lid_hinge"]))
        refute result.isError, text(result)
        refute text(result) =~ "Main keeps joint"
        assert Enum.map(Scene.load(p).joints, & &1["id"]) == ["lid_glue"]
      end
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_rule.new_project_stays_empty_until_a_copy"
  test "replacing the named starter reports a replacement rather than a removal", %{project: p} do
    File.write!(Path.join(p.dir, p.main), Projects.starter_scad(p.title))
    assert :ok = Clay.Scene.replace_file(p, nil)
    assert {:ok, meta} = Drafts.open(p, "Reshaped starter", objects: ["main"])
    draft = Drafts.project(p, meta)
    File.write!(Path.join(draft.dir, "main.scad"), "cube(20);\n")

    result =
      call(p, "copy_objects", %{
        "from" => meta["id"],
        "to" => "main",
        "objects" => ["main"],
        "replace" => true,
        "render" => false
      })

    refute result.isError, text(result)
    refute text(result) =~ "Removed"
    assert Clay.Scene.get(Clay.Scene.load(p), "main")
    assert File.read!(Path.join(p.dir, p.main)) == "cube(20);\n"
    refute Enum.any?(Chat.history(p), &String.contains?(&1["copy_summary"] || "", "removed"))
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "copy warnings stay in one activity row and partial pulls stay quiet", %{
    project: p,
    areas: [a | _]
  } do
    alias Clay.Scene
    alias ClayWeb.Chat.Turn
    draft = Drafts.project(p, a)
    source = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 2]}

    objects =
      for {id, name} <- [{"lid", "Captive hinged lid"}, {"base", "Six-vial tray"}],
          do:
            Clay.Scene.Object.from_map(%{
              "id" => id,
              "name" => name,
              "role" => "part",
              "source" => source
            })

    joint = %{
      "id" => "lid_hinge",
      "type" => "glue",
      "a" => "lid",
      "b" => "base",
      "purpose" => "Hold lid"
    }

    full = %Scene{objects: objects, joints: [joint]}

    for direction <- [:landing, :pull] do
      if direction == :landing do
        assert :ok = Scene.save(draft, full)
        assert :ok = Scene.save(p, %Scene{})
      else
        assert :ok = Scene.save(p, full)
        assert :ok = Scene.save(draft, %Scene{objects: [hd(objects)]})
      end

      {from, to} = if direction == :landing, do: {a["id"], "main"}, else: {"main", a["id"]}
      Chat.append(p, :narration, text: "Working on the lid")
      Chat.append(p, :tool, name: "copy_objects", summary: "lid")

      result =
        call(p, "copy_objects", %{
          "from" => from,
          "to" => to,
          "objects" => ["lid"],
          "replace" => true,
          "render" => false
        })

      refute result.isError, text(result)
      assert text(result) |> String.split("\n") |> hd() =~ "Left out joint lid_hinge"
      refute Enum.any?(Chat.history(p), &(&1["kind"] == "status"))
      [turn] = Turn.group(Chat.history(p), running: true)

      document =
        Phoenix.LiveViewTest.render_component(&Turn.line/1, turn: turn, project: p)
        |> LazyHTML.from_fragment()

      warning =
        LazyHTML.query(
          document,
          "#turn-#{turn["id"]} + #turn-#{turn["id"]}-tray #turn-#{turn["id"]}-copy-warning-0"
        )

      assert String.trim(LazyHTML.text(warning)) ==
               "Left out the joint between Captive hinged lid and Six-vial tray."

      assert Enum.count(LazyHTML.query(document, "[id*='-copy-warning-']")) == 1
    end

    Chat.append(p, :tool, name: "copy_objects", summary: "lid_hinge")

    result =
      call(p, "copy_objects", %{
        "from" => a["id"],
        "to" => "main",
        "objects" => [],
        "remove" => ["lid_hinge"],
        "render" => false
      })

    refute result.isError, text(result)
    last = Chat.history(p) |> Enum.filter(&is_binary(&1["copy_summary"])) |> List.last()

    assert last["copy_summary"] ==
             "Removed the joint between Captive hinged lid and Six-vial tray"

    assert Scene.load(p).joints == []

    for key <- ["from", "to"], bad <- [%{"id" => %{}}, nil] do
      args = Map.put(%{"from" => a["id"], "to" => "main", "objects" => ["lid"]}, key, bad)
      assert call(p, "copy_objects", args).isError
    end
  end

  defp hashes(dir) do
    Path.wildcard(Path.join(dir, "**/*"), match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.reject(
      &(String.contains?(&1, "/.clay/out/") or String.contains?(&1, "/.clay/drafts/") or
          String.contains?(&1, "/.clay/workpad/"))
    )
    |> Map.new(&{Path.relative_to(&1, dir), :crypto.hash(:sha256, File.read!(&1))})
  end

  @tag spec: "clay.drafting_areas.tool_lists"
  test "every tool belongs to exactly one list and only draft-capable tools have the draft argument" do
    lists = [
      DraftCalls.design_tools(),
      DraftCalls.read_tools(),
      DraftCalls.main_tools(),
      DraftCalls.ignored_tools(),
      DraftCalls.admin_tools()
    ]

    for tool <- Tools.definitions() do
      assert Enum.count(lists, &(tool.name in &1)) == 1, tool.name

      assert Map.has_key?(tool.inputSchema.properties, :draft) ==
               (DraftCalls.area_tool?(tool.name) or tool.name == "discard_draft")
    end

    assert length(DraftCalls.design_tools() ++ DraftCalls.read_tools()) == 27

    for tool <- Tools.definitions(:worker) do
      refute Map.has_key?(tool.inputSchema.properties, :draft)
      refute tool.name in DraftCalls.admin_tools()
    end
  end

  @tag spec: "clay.drafting_areas.tool_lists"
  test "every main-only tool refuses before it can run", %{project: p, areas: [a | _]} do
    before = hashes(p.dir)

    for name <- DraftCalls.main_tools() do
      result = call(p, name, %{"draft" => a["id"]})
      assert result.isError, name
      assert text(result) =~ ~r/draft|main design|reference|account/
    end

    assert hashes(p.dir) == before
  end

  @tag spec: [
         "clay.drafting_areas.isolated_from_main",
         "clay.drafting_areas.isolated_from_other_drafts"
       ]
  test "editing a draft changes no main file, scene, History or other draft", %{
    project: p,
    areas: [a, b]
  } do
    before = hashes(p.dir)
    other = hashes(Drafts.project(p, b).dir)
    fingerprint = History.fingerprint(p)
    revisions = History.list(p)
    Chat.subscribe(p.id)

    result =
      call(p, "set_params", %{
        "draft" => a["id"],
        "object" => "lid",
        "values" => %{"width" => 26},
        "render" => false
      })

    refute result.isError, text(result)
    assert File.read!(Path.join(Drafts.project(p, a).dir, "part.scad")) =~ "width = 26"
    assert hashes(p.dir) == before
    assert hashes(Drafts.project(p, b).dir) == other
    assert History.fingerprint(p) == fingerprint
    assert History.list(p) == revisions
    refute_received {:viewer, _, _}
    refute_received {:render_error, _}
    refute_received {:mechanics, _}
    refute_received {:project, :changed}
    refute_received {:history, :changed}
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "naming a subfolder scad copies its includes and set_params cannot write through", %{
    project: p,
    areas: [a | _]
  } do
    File.write!(Path.join(p.dir, "parts/base.scad"), "module base() { cube(2); }")
    file = Path.join(p.dir, "parts/lid.scad")
    File.write!(file, "use <base.scad>\nwidth = 20; // [10:40]\ncube([width,10,3]);\n")
    before = File.read!(file)

    result =
      call(p, "add_object", %{
        "draft" => a["id"],
        "id" => "from_root",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "parts/lid.scad"},
        "render" => false
      })

    refute result.isError, text(result)
    target = Drafts.project(p, a)

    assert File.read!(Path.join(target.dir, "parts/base.scad")) ==
             File.read!(Path.join(p.dir, "parts/base.scad"))

    refute File.stat!(file).inode == File.stat!(Path.join(target.dir, "parts/lid.scad")).inode

    result =
      call(p, "set_params", %{
        "draft" => a["id"],
        "object" => "from_root",
        "values" => %{"width" => 29},
        "render" => false
      })

    refute result.isError, text(result)
    assert File.read!(file) == before
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "an outside path refuses and a root mesh has an independent sibling", %{
    project: p,
    areas: [a | _]
  } do
    File.mkdir_p!(Path.join(p.dir, "reference"))
    for ext <- ~w(stl glb), do: File.write!(Path.join(p.dir, "reference/x.#{ext}"), ext)
    assert :ok = Drafts.bring_named(p, a, %{"file" => "reference/x.stl"})
    target = Drafts.project(p, a)

    refute File.stat!(Path.join(p.dir, "reference/x.stl")).inode ==
             File.stat!(Path.join(target.dir, "reference/x.stl")).inode

    assert File.exists?(Path.join(target.dir, "reference/x.glb"))

    assert {:error, "Input \"/etc/hosts\" must stay inside this draft, without symlinks."} =
             Drafts.bring_named(p, a, %{"file" => "/etc/hosts"})
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "bring_named refuses symlinks in draft paths", %{project: p, areas: [a | _]} do
    target = Drafts.project(p, a)
    out = Project.path(target, "out")
    File.rm_rf!(out)
    File.ln_s!(p.dir, out)

    assert {:error, "Draft files must stay inside the draft, without symlinks."} =
             Drafts.bring_named(p, a, %{})
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "bring_named refuses an unreadable draft scene", %{project: p, areas: [a | _]} do
    target = Drafts.project(p, a)
    File.write!(Project.path(target, "scene.json"), ~s({"version":2,"objects":[]}))

    assert {:error,
            "This draft won't load: .clay/scene.json: unsupported version 2. Fix its scene or discard_draft."} =
             Drafts.bring_named(p, a, %{})
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "bring_named checks the draft scene's sources", %{project: p, areas: [a | _]} do
    target = Drafts.project(p, a)
    file = Project.path(target, "scene.json")
    scene = Jason.decode!(File.read!(file))
    [object] = scene["objects"]
    object = put_in(object, ["source", "file"], "alias.scad")
    File.write!(file, Jason.encode!(%{scene | "objects" => [object]}))
    File.ln_s!(Path.join(p.dir, "main.scad"), Path.join(target.dir, "alias.scad"))

    assert {:error, "Input \"alias.scad\" must stay inside this draft, without symlinks."} =
             Drafts.bring_named(p, a, %{})
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "bring_named refuses inputs from another draft or proposal", %{
    project: p,
    areas: [a, b]
  } do
    for value <- [".clay/drafts/#{b["id"]}/part.scad", ".clay/proposals/other/part.stl"] do
      reason = "Name an input in the project or this draft, not another draft: #{value}."
      assert {:error, ^reason} = Drafts.bring_named(p, a, %{"file" => value})
    end
  end

  @tag spec: "clay.drafting_areas.material_reaches_the_chat"
  test "post_note names its draft on the real chat and unknown drafts post nothing", %{
    project: p,
    areas: [a | _]
  } do
    Chat.subscribe(p.id)

    result =
      call(p, "post_note", %{"draft" => a["id"], "kind" => "decision", "text" => "A thicker lid."})

    refute result.isError, text(result)
    assert_receive {:chat, %{"kind" => "pad_item", "area_id" => id, "area_name" => name}}
    assert id == a["id"] and name == a["name"]

    assert call(p, "post_note", %{"draft" => "missing", "kind" => "decision", "text" => "No."}).isError

    refute_received {:chat, %{"kind" => "pad_item"}}
  end

  @tag spec: "clay.drafting_areas.local_only"
  test "external owner Scope can use drafts and workpad tools while worker and hosted stay refused",
       %{
         project: p,
         areas: [a | _]
       } do
    # External owner MCP token (local_scope) can use drafts, workpad tools, and direct Main edits.
    owner_scene = Tools.call("scene", %{"draft" => a["id"]}, p.id, Projects.local_scope())
    refute owner_scene.isError, text(owner_scene)

    owner_note =
      Tools.call(
        "post_note",
        %{"kind" => "decision", "text" => "External owner note."},
        p.id,
        Projects.local_scope()
      )

    refute owner_note.isError, text(owner_note)

    direct_main =
      call(p, "add_object", %{
        "id" => "direct_box",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [8, 8, 4]},
        "render" => false
      })

    refute direct_main.isError, text(direct_main)
    assert Clay.Scene.get(Clay.Scene.load(p), "direct_box")

    # WorkerActor still cannot access drafts.
    assert %{isError: true} =
             Tools.call("scene", %{"draft" => a["id"]}, Project.key(p), %WorkerActor{project: p})
  end

  @tag spec: "clay.drafting_areas.tool_lists"
  test "blank values read main and catalog tools ignore draft", %{project: p, areas: [a | _]} do
    for id <- [nil, "", "null"] do
      result = call(p, "scene", %{"draft" => id})
      refute result.isError, text(result)
      refute text(result) =~ "[Draft"
    end

    refute call(p, "hardware_catalog", %{"draft" => a["id"]}).isError
  end

  @tag :openscad
  @tag spec: [
         "clay.drafting_areas.material_reaches_the_chat",
         "clay.drafting_areas.isolated_from_main"
       ]
  test "look keeps its picture and whole paths on the real project", %{project: p, areas: [a | _]} do
    File.write!(Path.join(p.dir, "main.scad"), "cube(77);\n")
    Chat.subscribe(p.id)
    result = call(p, "look", %{"draft" => a["id"]})
    refute result.isError, text(result)
    assert_receive {:chat, %{"kind" => "pad_item", "area_id" => id, "pictures" => [kept | _]}}
    assert id == a["id"]
    picture = Enum.find(result.content, &(&1.type == "image"))
    assert File.read!(Path.join(p.dir, kept)) == Base.decode64!(picture.data)
    assert text(result) =~ "Kept: #{kept}"
    assert text(result) =~ "[Draft #{a["id"]}."

    for [_, saved] <- Regex.scan(~r/Saved: (\S+)/, text(result)) do
      assert File.regular?(Path.join(p.dir, saved))
    end

    refute_received {:viewer, _, _}
    refute_received {:render_error, _}
    refute_received {:mechanics, _}
    refute_received {:project, :changed}
    refute_received {:history, :changed}

    assert Seen.note(p).text =~ "main.scad"
    assert_no_orphans(Drafts.project(p, a))
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "draft calls send working and updated to the real project, never its scene", %{
    project: p,
    areas: [a | _]
  } do
    Chat.subscribe(Project.key(p))
    result = call(p, "scene", %{"draft" => a["id"]})
    refute result.isError
    id = a["id"]
    assert_receive {:area, :working, ^id}
    assert_receive {:area, :updated, ^id}
    refute_received {:viewer, _, _}
    assert "show_user" in DraftCalls.read_tools()
    refute "show_user" in DraftCalls.main_tools()
  end

  @tag spec: "clay.print_flow.pending_work"
  @tag :openscad
  test "look and show_user leave held work out of a read-only turn, while edits still count", %{
    project: p,
    areas: [a | _] = areas
  } do
    old = DateTime.utc_now() |> DateTime.shift(minute: -1)
    old_text = DateTime.to_iso8601(old)

    for meta <- areas do
      draft = Drafts.project(p, meta)
      file = Project.path(draft, "draft.json")

      saved =
        file
        |> File.read!()
        |> Jason.decode!()
        |> Map.merge(%{"at" => old_text, "touched" => old_text})

      File.write!(file, Jason.encode!(saved))
      File.touch!(Clay.Scene.path(draft), DateTime.to_unix(old))
      File.touch!(Path.join(draft.dir, "part.scad"), DateTime.to_unix(old))
    end

    owner = self()

    start_supervised!(
      {Task,
       fn ->
         Chat.subscribe(Project.key(p))
         send(owner, :view_ready)

         respond = fn respond ->
           receive do
             {:show_user, _payload, caller, ref} ->
               send(caller, {:shown, ref})
               respond.(respond)
           end
         end

         respond.(respond)
       end}
    )

    assert_receive :view_ready
    since = DateTime.utc_now()
    Drafts.save_turn(p, since)
    draft = Drafts.project(p, a)

    for name <- ["look", "show_user"] do
      result = call(p, name, %{"draft" => a["id"], "view" => "iso"})
      refute result.isError, text(result)
      File.touch!(Project.path(draft, "out/scene.json"), DateTime.to_unix(since) + 5)
      assert {:ok, %{"touched" => ^old_text}} = Drafts.get(p, a["id"])
      assert Drafts.uncopied(p, since) == []
    end

    result =
      call(p, "set_params", %{
        "draft" => a["id"],
        "object" => "lid",
        "values" => %{"width" => 24},
        "render" => false
      })

    refute result.isError, text(result)
    assert {:ok, %{"touched" => changed}} = Drafts.get(p, a["id"])
    assert changed != old_text

    for name <- ["look", "show_user"] do
      refute call(p, name, %{"draft" => a["id"], "view" => "iso"}).isError
      assert {:ok, %{"touched" => ^changed}} = Drafts.get(p, a["id"])
    end

    assert [%{"name" => "Sliding lid", "objects" => ["lid"]}] = Drafts.uncopied(p, since)
  end

  @tag spec: "clay.drafting_areas.opens_empty_or_with_objects"
  test "open_draft pulls objects without rendering and a bad name leaves an empty draft", %{
    project: p
  } do
    result = call(p, "open_draft", %{"name" => "Pulled", "objects" => "[\"main\"]"})
    refute result.isError, text(result)
    {:ok, meta} = Drafts.get(p, "pulled")
    target = Drafts.project(p, meta)
    assert Clay.Scene.get(Clay.Scene.load(target), "main")

    assert File.read!(Path.join(target.dir, "main.scad")) ==
             File.read!(Path.join(p.dir, "main.scad"))

    refute File.exists?(Project.path(target, "out"))
    result = call(p, "open_draft", %{"name" => "Missing", "objects" => ["main", "ghost"]})
    refute result.isError, text(result)
    assert text(result) =~ "ghost"
    {:ok, missing} = Drafts.project(p, "missing")
    assert Clay.Scene.load(missing).objects == []
    refute File.exists?(Path.join(missing.dir, "main.scad"))
  end

  @tag spec: "clay.drafting_areas.tool_lists"
  test "joint receives no draft argument", %{project: p, areas: [a | _]} do
    result =
      call(p, "add_object", %{
        "draft" => a["id"],
        "id" => "base",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [4, 4, 4]},
        "render" => false
      })

    refute result.isError, text(result)

    result =
      call(p, "joint", %{
        "draft" => a["id"],
        "id" => "glued",
        "type" => "glue",
        "a" => "lid",
        "b" => "base",
        "purpose" => "The lid is glued on.",
        "render" => false
      })

    refute result.isError, text(result)
    assert [%{"id" => "glued"}] = Clay.Scene.load(Drafts.project(p, a)).joints
  end

  @tag spec: "clay.drafting_areas.isolated_from_main"
  test "a JSON encoded source and traversal path cannot escape the draft", %{
    project: p,
    areas: [a | _]
  } do
    before = hashes(p.dir)

    for file <- ["../../../main.scad", Path.join(p.dir, ".clay/drafts/hinged-lid/part.scad")] do
      result =
        call(p, "add_object", %{
          "draft" => a["id"],
          "id" => "bad",
          "role" => "part",
          "source" => Jason.encode!(%{"type" => "scad", "file" => file}),
          "code" => "cube(88);",
          "render" => false
        })

      assert result.isError, text(result)
      assert hashes(p.dir) == before
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.parameterized_options"
  test "variants keep labelled options together with failures and change no draft sources", %{
    project: p,
    areas: [a | _]
  } do
    target = Drafts.project(p, a)
    before = hashes(target.dir)
    Chat.subscribe(p.id)

    options = [
      %{"label" => "Small", "params" => %{"width" => 12}},
      %{"label" => "Missing parameter", "params" => %{"ghost" => 3}},
      %{"label" => "Large", "params" => %{"width" => 30}}
    ]

    result = call(p, "variants", %{"draft" => a["id"], "object" => "lid", "options" => options})
    refute result.isError, text(result)
    refute Map.has_key?(result, :options)

    assert_receive {:chat,
                    %{
                      "kind" => "pad_item",
                      "pictures" => pictures,
                      "options" => [small, failed, large],
                      "area_id" => id
                    }}

    assert id == a["id"] and length(pictures) == 2
    assert small == %{"label" => "Small", "values" => %{"width" => 12}, "picture" => 0}
    assert large == %{"label" => "Large", "values" => %{"width" => 30}, "picture" => 1}
    assert failed["error"] =~ "ghost"
    refute Map.has_key?(failed, "picture")
    assert hashes(target.dir) == before
    assert Path.wildcard(Project.path(p, "out/variants/*")) == []
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.material_reaches_the_chat"
  test "every draft tool leaves no orphan chat or job rows", %{project: p, areas: [a | _]} do
    target = Drafts.project(p, a)
    key = Project.key(target)

    for name <- (DraftCalls.design_tools() ++ DraftCalls.read_tools()) -- ~w(look export_print) do
      args = %{"draft" => a["id"], "object" => "lid", "render" => false, "slice" => false}

      result =
        if name == "export_print",
          do: Clay.ExportFixtures.run_export(p, fn -> call(p, name, args) end),
          else: call(p, name, args)

      if name == "project_status", do: refute(result.isError, text(result))
      assert is_nil(Clay.Repo.get(Clay.Chat.Log, key)), name
      refute Clay.Repo.exists?(from e in Clay.Chat.Event, where: e.project_id == ^key), name
      assert Clay.Jobs.list(key) == [], name
    end
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 3)
  @tag spec: "clay.drafting_areas.isolated_from_other_drafts"
  test "two drafts rendered in parallel keep their own geometry", %{project: p, areas: [a, b]} do
    fingerprint = History.fingerprint(p)

    for {meta, width} <- [{a, 17}, {b, 33}] do
      File.write!(Path.join(Drafts.project(p, meta).dir, "part.scad"), "cube([#{width},10,3]);\n")
    end

    tasks =
      for meta <- [a, b], do: Task.async(fn -> call(p, "look", %{"draft" => meta["id"]}) end)

    for result <- Task.await_many(tasks, to_timeout(minute: 2)),
        do: refute(result.isError, text(result))

    for {meta, width} <- [{a, 17}, {b, 33}] do
      target = Drafts.project(p, meta)
      manifest = Clay.Assembly.manifest(target)
      object = Enum.find(manifest["objects"], &(&1["id"] == "lid"))
      assert object["bbox"]["size"] == [width, 10, 3]
      assert File.read!(Path.join(target.dir, "part.scad")) == "cube([#{width},10,3]);\n"
    end

    assert History.fingerprint(p) == fingerprint
  end

  @tag spec: "clay.drafting_areas.local_only"
  test "hosted calls refuse drafts and discover no draft schemas or tools", %{
    project: p,
    areas: [a | _]
  } do
    previous = Application.fetch_env!(:clay, :hosted)
    on_exit(fn -> Application.put_env(:clay, :hosted, previous) end)
    Application.put_env(:clay, :hosted, true)
    result = call(p, "look", %{"draft" => a["id"]})
    assert result.isError
    assert text(result) == Clay.Hosted.message()

    for definition <- Tools.definitions() do
      refute definition.name in DraftCalls.admin_tools()
      refute Map.has_key?(definition.inputSchema.properties, :draft)
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.parameterized_options"
  test "all failed variants return a tool error and post no option set", %{
    project: p,
    areas: [a | _]
  } do
    Chat.subscribe(p.id)

    options =
      for label <- ["First", "Second"], do: %{"label" => label, "params" => %{"ghost" => 3}}

    result = call(p, "variants", %{"draft" => a["id"], "object" => "lid", "options" => options})
    assert result.isError
    refute Map.has_key?(result, :options)
    assert text(result) =~ "ghost"
    refute_received {:chat, %{"kind" => "pad_item"}}
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.opens_empty_or_with_objects"
  test "open_draft pulls a part and its frozen neighbour in one call", %{project: p} do
    scene = %{
      version: 1,
      objects: [
        %{
          id: "box",
          role: "part",
          source: %{type: "primitive", shape: "box", size: [20, 20, 10]}
        },
        %{
          id: "lid",
          role: "part",
          parent: "box",
          source: %{type: "primitive", shape: "box", size: [20, 20, 2]}
        }
      ]
    }

    File.write!(Project.path(p, "scene.json"), Jason.encode!(scene))
    assert {:ok, _} = Clay.Assembly.render(p, views: false, broadcast: false)

    result =
      call(p, "open_draft", %{"name" => "Fit lid", "objects" => ["lid"], "context" => ["box"]})

    refute result.isError, text(result)
    refute text(result) =~ "Nothing was brought in"
    {:ok, meta} = Drafts.get(p, "fit-lid")
    target = Drafts.project(p, meta)
    scene = Clay.Scene.load(target)
    assert Clay.Scene.get(scene, "box").role == "context"
    assert Clay.Scene.get(scene, "lid").parent == "box"
    assert meta["context"]["box"]["from"] == "main"
    assert meta["pulled"]["lid"]["from"] == "main"
    assert File.regular?(Project.path(target, "out/adopt/lid.stl"))
    refute File.exists?(Project.path(target, "out/adopt/box.stl"))
    refute File.exists?(Project.path(target, "out/objects/lid.stl"))
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "copying into a draft notifies its viewers without pushing Main's scene", %{
    project: p,
    areas: [a | _]
  } do
    Chat.subscribe(Project.key(p))
    result = call(p, "copy_objects", %{"from" => "main", "to" => a["id"], "objects" => ["main"]})
    refute result.isError, text(result)
    id = a["id"]
    assert_receive {:area, :updated, ^id, :pull}
    refute_received {:viewer, _, _}
  end

  @tag :draft_paths
  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "an absolute canonical path to this draft stays inside this draft", %{
    project: p,
    areas: [a | _]
  } do
    target = Drafts.project(p, a)
    {:ok, file} = Projects.safe_path(target, "part.scad")
    before = hashes(p.dir)

    result =
      call(p, "add_object", %{
        "draft" => a["id"],
        "id" => "same_file",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => file},
        "render" => false
      })

    refute result.isError, text(result)
    assert Clay.Scene.get(Clay.Scene.load(target), "same_file").source["file"] == "part.scad"
    assert hashes(p.dir) == before
  end

  @tag :draft_paths
  @tag spec: "clay.drafting_areas.material_reaches_the_chat"
  test "framing leaves already qualified and absolute draft output paths whole", %{
    project: p,
    areas: [a | _]
  } do
    prefix = ".clay/drafts/#{a["id"]}/"

    for {input, expected} <- [
          {".clay/out/proof.png", prefix <> ".clay/out/proof.png"},
          {prefix <> ".clay/out/proof.png", prefix <> ".clay/out/proof.png"},
          {Path.join(p.dir, prefix <> ".clay/out/proof.png"),
           Path.join(p.dir, prefix <> ".clay/out/proof.png")},
          {".clay/workpad/proof.png", ".clay/workpad/proof.png"}
        ] do
      result = DraftCalls.framed(Clay.MCP.ToolGroup.text("Saved: " <> input), a)

      assert text(result) ==
               "[Draft #{a["id"]}. Bare file names here are under #{prefix}.]\nSaved: #{expected}"
    end
  end

  @tag :generated_library
  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "a draft part using its project's generated library copies into Main without the library",
       %{
         project: p
       } do
    assert :ok = Clay.ScadLib.write(p)
    {:ok, library} = Projects.safe_path(p, Clay.ScadLib.path(p))

    for {name, reference} <- [
          {"absolute", library},
          {"relative", "../../../.clay/clay.scad"}
        ] do
      assert {:ok, meta} = Drafts.open(p, "Library #{name}")
      id = "library_#{name}"

      result =
        call(p, "add_object", %{
          "draft" => meta["id"],
          "id" => id,
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "#{id}.scad"},
          "code" => "include <#{reference}>\ncube([10 + clay_fit(\"press\"), 10, 3]);\n",
          "render" => false
        })

      refute result.isError, text(result)

      result =
        call(p, "copy_objects", %{"from" => meta["id"], "to" => "main", "objects" => [id]})

      refute result.isError, text(result)
      assert hd(String.split(text(result), "\n")) == "Copied #{id} into main. Files: #{id}.scad."
      assert Clay.Scene.get(Clay.Scene.load(p), id).source["file"] == "#{id}.scad"
      assert File.regular?(Clay.Assembly.stl_path(p, id))
    end
  end

  @tag :generated_library
  @tag spec: "clay.drafting_areas.clash_rules"
  test "library recognition still refuses outside inputs and symlinks without changing Main", %{
    project: p
  } do
    outside = Path.join(Path.dirname(p.dir), "outside.scad")
    File.write!(outside, "cube(4);\n")
    File.write!(Project.path(p, "other.scad"), "cube(5);\n")
    assert :ok = Clay.ScadLib.write(p)

    for kind <- ~w(outside linked other_library linked_library) do
      assert {:ok, meta} = Drafts.open(p, "Refuse #{kind}")
      target = Drafts.project(p, meta)

      reference =
        case kind do
          "outside" ->
            outside

          "linked" ->
            File.ln_s!(outside, Path.join(target.dir, "linked.scad"))
            "linked.scad"

          "other_library" ->
            Project.path(p, "other.scad")

          "linked_library" ->
            File.rm!(Clay.ScadLib.path(p))
            File.ln_s!(outside, Clay.ScadLib.path(p))
            Clay.ScadLib.path(p)
        end

      result =
        call(p, "add_object", %{
          "draft" => meta["id"],
          "id" => "blocked",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "blocked.scad"},
          "code" => "include <#{reference}>\ncube(4);\n",
          "render" => false
        })

      refute result.isError, text(result)
      before = hashes(p.dir)

      result =
        call(p, "copy_objects", %{
          "from" => meta["id"],
          "to" => "main",
          "objects" => ["blocked"]
        })

      assert result.isError, text(result)
      assert text(result) =~ "outside the source or through a symlink"
      assert hashes(p.dir) == before
    end
  end

  defp assert_no_orphans(target) do
    key = Project.key(target)
    assert is_nil(Clay.Repo.get(Clay.Chat.Log, key))
    refute Clay.Repo.exists?(from e in Clay.Chat.Event, where: e.project_id == ^key)
    assert Clay.Jobs.list(key) == []
  end

  @tag :fix1
  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "T2 identical uploaded meshes enter and leave drafts, missing or changed inputs refuse", %{
    project: p,
    areas: [a, b]
  } do
    assert :ok = Drafts.save_main(p)
    upload = Project.path(p, "media/upload.stl")
    File.write!(upload, @stl)

    result =
      call(p, "add_object", %{
        "draft" => a["id"],
        "id" => "uploaded",
        "render" => false,
        "role" => "part",
        "source" => %{"type" => "mesh", "file" => ".clay/media/upload.stl"}
      })

    refute result.isError, text(result)

    result =
      call(p, "copy_objects", %{
        "from" => a["id"],
        "to" => "main",
        "objects" => ["uploaded"],
        "render" => false
      })

    refute result.isError, text(result)
    assert File.read!(upload) == @stl
    assert Jason.decode!(File.read!(Project.path(p, "drafts/main.json"))) == Drafts.main_hashes(p)

    assert Clay.Scene.get(Clay.Scene.load(p), "uploaded").source["file"] ==
             ".clay/media/upload.stl"

    result = call(p, "open_draft", %{"name" => "Pulled upload", "objects" => ["uploaded"]})
    refute result.isError, text(result)
    refute text(result) =~ "Nothing was brought in"
    {:ok, pulled} = Drafts.project(p, "pulled-upload")
    assert Clay.Scene.get(Clay.Scene.load(pulled), "uploaded")

    for state <- [:missing, :changed] do
      assert :ok = Drafts.refresh_links(p, b)
      target = Drafts.project(p, b)
      path = Project.path(target, "media/upload.stl")

      case state do
        :missing -> File.rm!(path)
        :changed -> File.write!(path, "changed input")
      end

      before = hashes(target.dir)

      result =
        call(p, "copy_objects", %{"from" => "main", "to" => b["id"], "objects" => ["uploaded"]})

      assert result.isError, text(result)
      assert text(result) =~ "uploaded input"
      assert hashes(target.dir) == before
    end
  end

  @tag :fix1
  @tag spec: "clay.drafting_areas.safe_names"
  test "T14 Null gets a usable draft id and never targets Main", %{project: p} do
    before = hashes(p.dir)
    result = call(p, "open_draft", %{"name" => "Null"})
    refute result.isError, text(result)
    meta = Enum.find(Drafts.list(p), &(&1["name"] == "Null"))
    refute meta["id"] in [nil, "", "null", "main"]
    refute Drafts.valid_id?("null")

    result =
      call(p, "add_object", %{
        "draft" => meta["id"],
        "id" => "only_here",
        "role" => "part",
        "source" => %{"type" => "scad"},
        "code" => "cube(1);",
        "render" => false
      })

    refute result.isError, text(result)
    assert hashes(p.dir) == before
    assert Clay.Scene.get(Clay.Scene.load(Drafts.project(p, meta)), "only_here")
  end

  @tag :fix1
  @tag :openscad
  @tag spec: "clay.drafting_areas.replace_refuses_a_moved_object"
  test "T17 copying a deleted original back refuses without reviving it", %{project: p} do
    result = call(p, "open_draft", %{"name" => "Pulled main", "objects" => ["main"]})
    refute result.isError, text(result)
    assert {:ok, _} = Clay.Scene.remove_object(p, "main")
    before = hashes(p.dir)

    for replace <- [false, true] do
      result =
        call(p, "copy_objects", %{
          "from" => "pulled-main",
          "to" => "main",
          "objects" => ["main"],
          "replace" => replace
        })

      assert result.isError, text(result)
      assert text(result) =~ "changed in main since you pulled it"
      assert text(result) =~ "deleted"
      assert hashes(p.dir) == before
      assert is_nil(Clay.Scene.get(Clay.Scene.load(p), "main"))
    end
  end

  @tag :fix1
  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "a pull stays clean through its first look and later joint pulls without hiding edits", %{
    project: p,
    areas: areas
  } do
    Enum.each(areas, fn meta -> assert :ok = Drafts.discard(p, meta["id"]) end)
    since = DateTime.utc_now()

    for mode <- [:uses, :joint, :dirty_joint] do
      code =
        if mode == :uses do
          """
          include <.clay/clay.scad>
          b = clay_box("box");
          if (is_undef(b)) cube(1); else cube([b[1][0] + 2, b[1][1] + 2, 2]);
          """
        else
          "cube([12, 12, 2]);\n"
        end

      File.write!(Path.join(p.dir, "lid.scad"), code)

      scene =
        Clay.Scene.from_map(%{
          "objects" => [
            %{
              "id" => "lid",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "lid.scad"}
            },
            %{
              "id" => "box",
              "role" => "part",
              "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
            }
          ],
          "joints" =>
            if(mode == :uses,
              do: [],
              else: [
                %{
                  "id" => "j1",
                  "type" => "glue",
                  "a" => "lid",
                  "b" => "box",
                  "purpose" => "Hold lid"
                }
              ]
            )
        })

      assert :ok = Clay.Scene.save(p, scene)
      File.rm_rf!(Project.path(p, "out"))
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      name = "Look #{mode}" |> String.replace("_", " ")
      result = call(p, "open_draft", %{"name" => name, "objects" => ["lid"]})
      refute result.isError, text(result)
      meta = Enum.find(Drafts.list(p), &(&1["name"] == name))
      id = meta["id"]
      draft = Drafts.project(p, meta)
      assert Drafts.uncopied(p, since) == []

      for clear? <- [false, true] do
        if clear?, do: File.rm_rf!(Project.path(draft, "out"))
        result = call(p, "look", %{"draft" => id})
        refute result.isError, text(result)
        assert Drafts.uncopied(p, since) == []
      end

      if mode == :uses do
        result =
          call(p, "update_object", %{
            "draft" => id,
            "id" => "box",
            "transform" => %{"translate" => [2, 0, 0]},
            "render" => false
          })

        refute result.isError, text(result)

        result =
          call(p, "copy_objects", %{
            "from" => id,
            "to" => "main",
            "objects" => ["lid"],
            "replace" => true
          })

        refute result.isError, text(result)
        assert [%{"objects" => ["box"]}] = Drafts.uncopied(p, since)
      else
        if mode == :dirty_joint,
          do: File.write!(Path.join(draft.dir, "lid.scad"), "cube([14, 12, 2]);\n")

        result = call(p, "copy_objects", %{"from" => "main", "to" => id, "objects" => ["box"]})
        refute result.isError, text(result)
        assert length(Clay.Scene.load(draft).joints) == 1

        if mode == :dirty_joint,
          do: assert([%{"objects" => ["lid"]}] = Drafts.uncopied(p, since)),
          else: assert(Drafts.uncopied(p, since) == [])
      end

      assert :ok = Drafts.discard(p, id)
    end
  end

  @tag :fix1
  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_brings_the_family"
  test "fix2 compliant and shipped library includes stay available across copies and pulls", %{
    project: p,
    areas: [a, b]
  } do
    previous = System.get_env("OPENSCADPATH")

    on_exit(fn ->
      if previous,
        do: System.put_env("OPENSCADPATH", previous),
        else: System.delete_env("OPENSCADPATH")
    end)

    roots =
      for plugin <- ~w(compliant bosl2 gridfinity threadlib threads_scad),
          do: Path.join([Clay.Plugins.Registry.bundled_dir(), plugin, "lib"])

    System.put_env("OPENSCADPATH", Enum.join(Enum.reject([previous | roots], &is_nil/1), ":"))
    hardware = Path.wildcard(Application.app_dir(:clay, "priv/hardware/*.scad")) |> hd()
    library = Path.wildcard(Path.join(Clay.Assembly.Sources.library_dir(), "*.scad")) |> hd()

    code = """
    include <compliant/compliant.scad>
    include <.clay/clay.scad>
    cp_hook(cp_hook());
    """

    result =
      call(p, "add_object", %{
        "draft" => a["id"],
        "id" => "latch",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "latch.scad"},
        "code" => code,
        "render" => false
      })

    refute result.isError, text(result)

    result =
      call(p, "copy_objects", %{
        "from" => a["id"],
        "to" => b["id"],
        "objects" => ["latch"],
        "render" => false
      })

    refute result.isError, text(result)
    result = call(p, "copy_objects", %{"from" => b["id"], "to" => "main", "objects" => ["latch"]})
    refute result.isError, text(result)
    result = call(p, "open_draft", %{"name" => "Pulled latch", "objects" => ["latch"]})
    refute result.isError, text(result)
    refute text(result) =~ "Nothing was brought in"
    {:ok, pulled} = Drafts.project(p, "pulled-latch")
    result = call(p, "look", %{"draft" => "pulled-latch"})
    refute result.isError, text(result)

    source = Drafts.project(p, a)

    assert {:ok, _} =
             Clay.Scene.put_object(source, %{
               "id" => "probe",
               "role" => "part",
               "source" => %{"type" => "scad", "file" => "probe.scad"}
             })

    for ref <- [
          "BOSL2/std.scad",
          "gridflock/gridflock.scad",
          "threadlib/threadlib.scad",
          "threads_scad/threads.scad",
          hardware,
          library
        ] do
      File.write!(Path.join(source.dir, "probe.scad"), "use <#{ref}>\ncube(1);")
      assert {:ok, plan} = Clay.Workpad.Drafts.Copy.plan(source, ["probe"], [])
      assert Map.keys(plan.files) == [Path.join(source.dir, "probe.scad")]
    end

    for target <- [p, Drafts.project(p, a), Drafts.project(p, b), pulled] do
      assert File.read!(Path.join(target.dir, "latch.scad")) =~
               "include <compliant/compliant.scad>"

      refute File.exists?(Path.join(target.dir, "compliant"))
      refute File.exists?(Path.join(target.dir, "BOSL2"))
    end
  end
end
