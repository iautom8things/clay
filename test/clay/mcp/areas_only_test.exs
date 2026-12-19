defmodule Clay.MCP.AreasOnlyTest do
  # shared: application config hosted, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :mcp

  alias Clay.{History, Project, Projects, Scene}
  alias Clay.MCP.{DraftCalls, LocalActor, Tools, WorkerActor}
  alias Clay.Workpad.Drafts
  import Phoenix.LiveViewTest
  import Phoenix.ConnTest
  @endpoint ClayWeb.Endpoint

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay-areas-only-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    dir = Path.join(tmp, "zt_areas_only")
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, "box.scad"), "width = 10; // [5:20]\ncube(width);\n")
    project = Projects.get!("zt_areas_only") |> Projects.ensure_clay_dir!()

    :ok =
      Scene.save(
        project,
        Scene.from_map(%{
          "objects" => [
            %{
              "id" => "box",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "box.scad"}
            }
          ]
        })
      )

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      History.settle()
      File.rm_rf(tmp)
    end)

    %{project: project, actor: %LocalActor{project_id: project.id, tenant_id: project.tenant_id}}
  end

  @tag spec: "clay.drafting_rule.design_tools_refused_on_main"
  test "design tools resolve directly to main in owner mode without requiring a draft", %{
    project: p,
    actor: actor
  } do
    before = hashes(p)

    for name <- DraftCalls.design_tools(), blank <- [nil, "", "null"] do
      args = if name == "print_orientation", do: %{"rotate" => [90, 0, 0]}, else: %{}
      args = Map.put(args, "draft", blank)
      assert {:ok, ^p, stripped, nil} = DraftCalls.target(name, args, p, actor), name
      refute Map.has_key?(stripped, "draft")
      assert hashes(p) == before, name
    end

    for args <- [%{"auto" => true}, %{"auto" => false}] do
      assert {:ok, ^p, ^args, nil} = DraftCalls.target("print_orientation", args, p, actor)
      assert hashes(p) == before
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_rule.reads_still_work_on_main"
  test "main reads still run and print orientation without arguments stays a read", %{
    project: p,
    actor: actor
  } do
    for name <- DraftCalls.read_tools() ++ ["print_orientation"] do
      args =
        if name == "post_note",
          do: %{"kind" => "measurement", "text" => "The main box is 10 mm wide."},
          else: %{}

      result = read_tool(name, args, p, actor)
      refute hd(result.content).text =~ "main design is read-only", name
    end

    assert Scene.get(Scene.load(p), "box").print == nil
  end

  defp read_tool("export_print", args, project, actor) do
    result =
      Clay.ExportFixtures.run_export(project, fn ->
        Tools.call("export_print", Map.put(args, "slice", false), project.id, actor)
      end)

    refute result.isError
    result
  end

  defp read_tool(name, args, project, actor), do: Tools.call(name, args, project.id, actor)

  @tag spec: "clay.drafting_rule.others_unaffected"
  test "Scope, worker and hosted actors still change main", %{project: p, actor: actor} do
    for caller <- [Projects.local_scope(), %WorkerActor{project: p}] do
      assert %{isError: false} =
               Tools.call(
                 "set_params",
                 %{"object" => "box", "values" => %{"width" => 12}, "render" => false},
                 Project.key(p),
                 caller
               )

      assert File.read!(Path.join(p.dir, "box.scad")) =~ "width = 12"
    end

    hosted = Application.fetch_env(:clay, :hosted)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env(%{hosted: hosted}) end)
    now = DateTime.utc_now()
    Clay.Usage.configure_account(p.tenant_id, :credits, now, DateTime.shift(now, month: 1))
    Application.put_env(:clay, :hosted, true)

    assert %{isError: false} =
             Tools.call(
               "set_params",
               %{"object" => "box", "values" => %{"width" => 14}, "render" => false},
               p.id,
               actor
             )

    assert File.read!(Path.join(p.dir, "box.scad")) =~ "width = 14"
  end

  @tag spec: "clay.drafting_rule.design_tools_refused_on_main"
  test "the same local actor changes a draft without changing main", %{project: p, actor: actor} do
    {:ok, meta} = Drafts.open(p, "Box adjustment")
    draft = Drafts.project(p, meta)
    before = Drafts.main_hashes(p)

    assert %{isError: false} =
             Tools.call(
               "add_object",
               %{
                 "draft" => meta["id"],
                 "id" => "lid",
                 "role" => "part",
                 "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 2]},
                 "render" => false
               },
               p.id,
               actor
             )

    assert Scene.get(Scene.load(draft), "lid")
    assert Drafts.main_hashes(p) == before
  end

  @tag spec: "clay.drafting_rule.exceptions_by_ruling"
  test "the seven exceptions resolve to main and plugins say to copy first", %{
    project: p,
    actor: actor
  } do
    for name <-
          ~w(plugin_run restore guide edit_guide build_reference rescale_reference laser_materials) do
      assert {:ok, ^p, %{}, nil} = DraftCalls.target(name, %{}, p, actor)
    end

    {:ok, meta} = Drafts.open(p, "Lid")

    assert %{isError: true} =
             result = Tools.call("plugin_run", %{"draft" => meta["id"]}, p.id, actor)

    assert hd(result.content).text =~ "Copy the object there first, then run it"
  end

  @tag :openscad
  @tag spec: "clay.drafting_rule.exceptions_by_ruling"
  test "removal reaches Main through a copy and visibility stays a direct view toggle", %{
    project: p,
    actor: actor
  } do
    File.write!(Path.join(p.dir, "lid.scad"), "cube([10, 10, 2]);\n")
    box = hd(Scene.load(p).objects)
    lid = %{box | id: "lid", source: %{"type" => "scad", "file" => "lid.scad"}}

    original = %{
      Scene.load(p)
      | objects: [box, lid],
        joints: [
          %{"id" => "j1", "type" => "glue", "a" => "lid", "b" => "box", "purpose" => "Hold lid"}
        ]
    }

    assert :ok = Scene.save(p, original)
    assert {:ok, before} = History.checkpoint(p, "Before removal", "user")

    for {name, args} <- [
          {"remove_object", %{"id" => "lid"}},
          {"joint", %{"id" => "j1", "remove" => true}},
          {"update_object", %{"id" => "lid", "visible" => false}}
        ] do
      args = Map.put(args, "render", false)

      assert %{isError: false} = Tools.call(name, args, p.id, actor)
      assert_main_edit(name, Scene.load(p))
      assert {:ok, _} = History.restore(p, before["n"])

      {:ok, meta} = Drafts.open(p, "Draft #{name}", objects: ["box", "lid"])
      assert %{isError: false} = Tools.call(name, Map.put(args, "draft", meta["id"]), p.id, actor)
      assert_main_edit(name, Scene.load(Drafts.project(p, meta)))
      assert Scene.load(p) == original

      if name == "remove_object" do
        assert Drafts.reminder_line(p) =~ "Main still has lid"
        assert Drafts.reminder_line(p) =~ "copy_objects with remove"
      end

      unless name == "update_object" do
        remove = if name == "joint", do: ["j1"], else: ["lid"]

        assert %{isError: false} =
                 result =
                 Tools.call(
                   "copy_objects",
                   %{
                     "from" => meta["id"],
                     "to" => "main",
                     "objects" => [],
                     "remove" => remove,
                     "render" => false
                   },
                   p.id,
                   actor
                 )

        assert hd(result.content).text =~ "Removed"
        assert_main_edit(name, Scene.load(p))
        assert Drafts.uncopied(p, nil) == []
        assert {:ok, _} = History.restore(p, before["n"])
      end
    end

    assert %{isError: false} =
             Tools.call(
               "update_object",
               %{
                 "id" => "box",
                 "visible" => false,
                 "transform" => %{"translate" => [1, 0, 0]},
                 "render" => false
               },
               p.id,
               actor
             )

    assert Scene.get(Scene.load(p), "box").transform["translate"] == [1, 0, 0]
    assert {:ok, _} = History.restore(p, before["n"])
  end

  defp assert_main_edit("remove_object", scene), do: assert(is_nil(Scene.get(scene, "lid")))
  defp assert_main_edit("joint", scene), do: assert(scene.joints == [])
  defp assert_main_edit("update_object", scene), do: refute(Scene.get(scene, "lid").visible)

  @tag :openscad
  @tag spec: "clay.drafting_rule.exceptions_by_ruling"
  test "a local restore and guide still write main directly", %{project: p, actor: actor} do
    {:ok, before} = History.checkpoint(p, "Original box", "user")
    File.write!(Path.join(p.dir, "box.scad"), "width = 14; // [5:20]\ncube(width);\n")

    assert %{isError: false} =
             Tools.call("restore", %{"n" => before["n"], "render" => false}, p.id, actor)

    assert File.read!(Path.join(p.dir, "box.scad")) =~ "width = 10"
    assert Jason.decode!(File.read!(Project.path(p, "drafts/main.json"))) == Drafts.main_hashes(p)
    assert %{isError: false} = Tools.call("guide", %{}, p.id, actor)
    assert File.regular?(Project.path(p, "guide.json"))
  end

  @tag :openscad
  @tag spec: "clay.drafting_rule.others_unaffected"
  test "the person's slider, inspector and viewer edits change main during a running turn", %{
    project: p
  } do
    assert {:ok, _} = Clay.Assembly.render(p, views: false)

    conn =
      Phoenix.ConnTest.build_conn() |> ClayWeb.ConnCase.log_in_user(Clay.Accounts.local_owner!())

    {:ok, view, _} = live(conn, "/p/#{p.id}")
    assert has_element?(view, "#viewer")
    send(view.pid, {:agent, :running})
    Clay.Chat.subscribe(p.id)
    view |> element("#command-tune") |> render_click()
    view |> form("#tune-tab form", width: "12") |> render_change(%{"_target" => ["width"]})
    assert File.read!(Path.join(p.dir, "box.scad")) =~ "width = 12"
    assert_receive {:viewer, :scene, _}, 15_000

    view |> element("#command-parts") |> render_click()
    view |> element("#row-box [phx-click=select]") |> render_click()
    view |> form("#object-form-box", name: "Main box") |> render_change(%{"_target" => ["name"]})

    assert Scene.get(Scene.load(p), "box").name == "Main box"
    assert_receive {:viewer, :scene, _}, 15_000
    matrix = Clay.Scene.Math.from_transform(%{"translate" => [8, 0, 0]})
    render_hook(view, "viewer:moved", %{"id" => "box", "matrix" => matrix})
    assert Scene.get(Scene.load(p), "box").transform["translate"] == [8, 0, 0]
    assert_receive {:viewer, :scene, _}, 15_000
  end

  defp hashes(p) do
    Path.wildcard(Path.join(p.dir, "**/*"), match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Map.new(&{Path.relative_to(&1, p.dir), :crypto.hash(:sha256, File.read!(&1))})
  end
end
