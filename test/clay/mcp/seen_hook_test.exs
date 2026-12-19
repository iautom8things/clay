defmodule Clay.MCP.SeenHookTest do
  # The workspace is app config, and the agent's plugin run is a queued job.
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :mcp

  alias Clay.{Chat, History, Projects, Scene}
  alias Clay.Agent.Seen
  alias Clay.MCP.{DraftCalls, LocalActor, Tools}
  alias Clay.Workpad.Drafts

  @box %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_seen_hook_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)
      History.settle()
      File.rm_rf(tmp)
    end)

    slug = "zt_seen_hook_#{System.unique_integer([:positive])}"
    dir = Path.join(tmp, slug)
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, "stand.scad"), "width = 80; // [40:200]\ncube([width, 40, 10]);\n")

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "stand",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "stand.scad"}
          },
          %{"id" => "peg", "role" => "part", "source" => @box}
        ]
      })
    )

    project = Projects.get!(slug)
    :ok = Seen.commit(project, Seen.note(project))
    {:ok, meta} = Drafts.open(project, "Working parts")
    draft = Drafts.project(project, meta)
    File.cp!(Path.join(project.dir, "stand.scad"), Path.join(draft.dir, "stand.scad"))
    :ok = Scene.save(draft, Scene.load(project))
    %{project: project, draft: draft}
  end

  # A call from the project's own agent, which holds the project's MCP token.
  defp agent_call(project, name, args) do
    actor = %LocalActor{tenant_id: project.tenant_id, project_id: project.id}

    args =
      if name in DraftCalls.design_tools(),
        do: Map.put(args, "draft", "working-parts"),
        else: args

    Tools.call(name, args, project.id, actor)
  end

  # plugin_run waits for its job; this queue runs it, as Clay.PluginFixtures does.
  defp agent_plugin_run(project, args) do
    Chat.subscribe(Clay.Project.key(project))
    call = Task.async(fn -> agent_call(project, "plugin_run", args) end)
    assert_receive {:job, %{kind: "plugin", status: :running}}, to_timeout(minute: 1)
    Oban.drain_queue(queue: :pipeline)
    Task.await(call, :infinity)
  end

  defp heard(project), do: Seen.note(project).text

  # Checked after each call: the scene a later call saw would cover for a call
  # that saw nothing.
  defp unheard(project, name, result) do
    assert %{isError: false} = result, name
    :ok = Seen.port_closed(project)
    assert heard(project) == nil, "#{name} was heard as the user's"
  end

  test "what the agent changes with its tools is never heard as the user's", %{
    project: p,
    draft: draft
  } do
    calls = [
      {"add_object", %{"id" => "lid", "role" => "part", "source" => @box, "render" => false}},
      {"joint",
       %{
         "id" => "lid_on",
         "type" => "glue",
         "a" => "lid",
         "b" => "stand",
         "purpose" => "The lid is glued on.",
         "render" => false
       }},
      {"add_hardware",
       %{
         "id" => "screw",
         "item" => "m3_shcs",
         "length" => 10,
         "parent" => "stand",
         "holes" => %{"stand" => "tap", "lid" => "clearance"},
         "render" => false
       }},
      {"set_params", %{"object" => "stand", "values" => %{"width" => 96}, "render" => false}}
    ]

    for {name, args} <- calls, do: unheard(p, name, agent_call(p, name, args))

    scene = Scene.load(draft)
    assert Scene.get(scene, "lid") && Scene.get(scene, "screw")
    assert [%{"id" => "lid_on"}] = scene.joints
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 5)
  test "nor what it changes with the tools that render", %{project: p, draft: draft} do
    args = %{"object" => "peg", "rotate" => [90, 0, 0]}
    unheard(p, "print_orientation", agent_call(p, "print_orientation", args))
    assert Scene.get(Scene.load(draft), "peg").print["rotate"] == [90, 0, 0]

    run = %{
      "plugin" => "texture",
      "inputs" => %{"object" => "stand"},
      "params" => %{"pattern" => "knurl"}
    }

    unheard(p, "plugin_run", agent_plugin_run(p, run))
    assert Scene.get(Scene.load(p), "stand_src")

    assert Jason.decode!(File.read!(Clay.Project.path(p, "drafts/main.json"))) ==
             Drafts.main_hashes(p)
  end

  test "another MCP client's change is the user's to hear", %{project: p} do
    args = %{"id" => "lid", "role" => "part", "source" => @box, "render" => false}
    assert %{isError: false} = Tools.call("add_object", args, p.id, Projects.local_scope())
    :ok = Seen.port_closed(p)
    assert heard(p) =~ "the user changed the scene in the app: added lid."
  end

  test "a read-only call leaves the user's change to hear, and scene shows it all", %{
    project: p
  } do
    {:ok, _} = Scene.update_object(p, "peg", %{"name" => "Pin"})

    assert %{isError: false} = agent_call(p, "project_status", %{})
    assert heard(p) =~ "renamed peg to Pin"

    assert %{isError: false} = agent_call(p, "scene", %{})
    assert heard(p) == nil
  end
end
