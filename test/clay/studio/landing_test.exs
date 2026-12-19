defmodule Clay.Studio.LandingTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :history
  @moduletag :openscad
  import Phoenix.LiveViewTest

  alias Clay.{Assembly, Chat, History, Project, Projects, Scene}
  alias Clay.Scene.Object
  alias Clay.Studio.Landing
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy
  alias Clay.MCP.{LocalActor, Tools}

  setup :register_and_log_in_local_owner

  setup do
    workspace = Application.fetch_env!(:clay, :workspace)
    dir = Path.join(System.tmp_dir!(), "clay-landing-#{System.unique_integer([:positive])}")
    Application.put_env(:clay, :workspace, dir)
    File.mkdir_p!(Path.join(dir, "zt_landing/.clay"))
    project = Projects.get!("zt_landing")
    :ok = Scene.save(project, %Scene{objects: [part("base")]})
    {:ok, meta} = Drafts.open(project, "Finished lid")
    draft = Drafts.project(project, meta)
    :ok = Scene.save(draft, %Scene{objects: [part("lid")]})

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, workspace)
      File.rm_rf(dir)
    end)

    %{
      project: project,
      draft: draft,
      feed: "draft:" <> meta["id"],
      actor: %LocalActor{tenant_id: project.tenant_id, project_id: project.id}
    }
  end

  defp part(id, size \\ 4) do
    Object.from_map(%{
      "id" => id,
      "name" => String.capitalize(id),
      "role" => "part",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [size, 4, 4]}
    })
  end

  defp take(ctx, ids \\ ["lid"]) do
    assert {:ok, preview} = Landing.preview(ctx.actor, ctx.project, ctx.feed, ids)
    assert {:ok, report} = Landing.take(ctx.actor, ctx.project, preview)
    report
  end

  @tag spec: [
         "clay.studio_landing.take",
         "clay.studio_landing.baseline",
         "clay.drafting_areas.copy_into_main_is_a_normal_edit"
       ]
  test "Take advances copy and Main watch baselines, reports once, then allows agent replacement",
       c do
    Drafts.save_main(c.project)
    report = take(c)
    assert report.copied == ["lid"]
    {:ok, meta} = Drafts.get(c.project, "finished-lid")
    assert meta["pulled"]["lid"]["from"] == "main"
    assert meta["clean"]["lid"] == Drafts.work_hashes(c.draft)["lid"]

    assert Jason.decode!(File.read!(Project.path(c.project, "drafts/main.json"))) ==
             Drafts.main_hashes(c.project)

    assert Drafts.origin_changes(c.project, meta) == %{}
    result = Tools.call("scene", %{}, c.project.id, c.actor)

    assert Enum.any?(
             result.content,
             &(&1[:text] && String.contains?(&1.text, "The person took lid"))
           )

    result = Tools.call("scene", %{}, c.project.id, c.actor)

    refute Enum.any?(
             result.content,
             &(&1[:text] && String.contains?(&1.text, "The person took lid"))
           )

    :ok = Scene.save(c.draft, %Scene{objects: [part("lid", 7)]})
    revisions = History.list(c.project)
    assert {:ok, _} = Copy.copy(c.project, "finished-lid", "main", ["lid"], replace: true)
    assert Scene.get(Scene.load(c.project), "lid").source["size"] == [7, 4, 4]
    assert History.list(c.project) == revisions

    assert Jason.decode!(File.read!(Project.path(c.project, "drafts/main.json"))) ==
             Drafts.main_hashes(c.project)

    # An edit to the landed object must still refuse the agent's replacement.
    assert {:ok, _} = Scene.update_object(c.project, "lid", %{"name" => "My lid"})

    assert {:error, message} =
             Copy.copy(c.project, "finished-lid", "main", ["lid"], replace: true)

    assert message =~ "changed in main"
    assert Scene.get(Scene.load(c.project), "lid").name == "My lid"
  end

  @tag spec: "clay.studio_landing.take"
  test "preview names the transitive family and omitted joint before copying", c do
    volume =
      Object.from_map(%{
        "id" => "tab",
        "role" => "volume",
        "parent" => "lid",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 2]},
        "volume" => %{"kind" => "add"}
      })

    joint = %{"id" => "glued", "type" => "glue", "a" => "lid", "b" => "mate", "purpose" => "Join"}

    :ok =
      Scene.save(c.draft, %Scene{objects: [part("lid"), volume, part("mate")], joints: [joint]})

    assert {:ok, preview} = Landing.preview(c.actor, c.project, c.feed, ["lid"])
    assert Enum.sort(preview.copied) == ~w(lid tab)
    assert Enum.any?(preview.notices, &String.contains?(&1, "Left out joint glued"))
    refute Scene.get(Scene.load(c.project), "lid")
    assert {:ok, report} = Landing.take(c.actor, c.project, preview)
    assert Enum.sort(report.copied) == ~w(lid tab)
    assert Scene.get(Scene.load(c.project), "tab").parent == "lid"
    assert Scene.load(c.project).joints == []
  end

  @tag spec: ["clay.studio_landing.take", "clay.studio_landing.baseline"]
  test "immutable preview refuses changed source bytes or unrelated Main edits without writing",
       c do
    for changed <- [:source, :main] do
      assert {:ok, preview} = Landing.preview(c.actor, c.project, c.feed, ["lid"])

      case changed do
        :source -> :ok = Scene.save(c.draft, %Scene{objects: [part("lid", 6)]})
        :main -> assert {:ok, _} = Scene.update_object(c.project, "base", %{"name" => "My base"})
      end

      before = History.fingerprint(c.project)
      revisions = History.list(c.project)
      assert {:error, message} = Landing.take(c.actor, c.project, preview)
      assert message =~ "changed"
      assert History.fingerprint(c.project) == before
      assert History.list(c.project) == revisions
    end
  end

  @tag spec: [
         "clay.studio_landing.undo",
         "clay.studio_landing.baseline",
         "clay.history.restore_and_undo"
       ]
  test "consecutive Take revisions Undo to the actual before state and allow recopy with adoption",
       c do
    assert {:ok, baseline} = History.checkpoint(c.project, "Baseline", "user")
    first = take(c)
    assert first.before_revision == baseline["n"]
    [landed, _] = History.list(c.project)
    assert landed["source"] == "user"
    :ok = Scene.save(c.draft, %Scene{objects: [part("lid", 8)]})
    second = take(c)
    assert second.before_revision == landed["n"]
    assert length(History.list(c.project)) == 3
    assert {:ok, _} = History.restore(c.project, second.before_revision)
    assert Scene.get(Scene.load(c.project), "lid").source["size"] == [4, 4, 4]
    {:ok, meta} = Drafts.get(c.project, "finished-lid")
    assert Drafts.origin_changes(c.project, meta) == %{}
    assert {:ok, _} = Copy.copy(c.project, "finished-lid", "main", ["lid"], replace: true)
    assert {:ok, _} = Assembly.render(c.project, views: false)
    assert Scene.get(Scene.load(c.project), "lid").source["size"] == [8, 4, 4]
    assert File.regular?(Assembly.stl_path(c.project, "lid"))
  end

  @tag spec: ["clay.studio_landing.take", "clay.studio_landing.discard"]
  test "foreign, Main and contender feeds refuse without changing Main or draft", c do
    for actor <- [
          nil,
          %LocalActor{project_id: Ecto.UUID.generate(), tenant_id: c.project.tenant_id}
        ] do
      assert {:error, "This project is not yours."} =
               Landing.preview(actor, c.project, c.feed, ["lid"])

      assert {:error, "This project is not yours."} = Landing.discard(actor, c.project, c.feed)
    end

    for {feed, reason} <- [
          {"main", "Choose an owned draft first."},
          {"proposal-forged", "Choose an owned draft first."},
          {"draft:../escape", ~s(No open draft "../escape". Use list_drafts to see open drafts.)},
          {"draft:missing", ~s(No open draft "missing". Use list_drafts to see open drafts.)}
        ] do
      assert {:error, ^reason} = Landing.preview(c.actor, c.project, feed, ["lid"])
      assert {:error, ^reason} = Landing.discard(c.actor, c.project, feed)
    end

    assert Scene.get(Scene.load(c.project), "base")
    assert {:ok, _} = Drafts.get(c.project, "finished-lid")
  end

  @tag spec: ["clay.studio_landing.take", "clay.studio_landing.undo"]
  test "Parts Take offers an explicit closure and one Undo without creating a camera hold", c do
    assert {:ok, _} = Assembly.render(c.draft, views: false)
    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")
    view |> element("#area-finished-lid") |> render_click()
    render_click(element(view, "#tab-objects"))
    assert has_element?(view, "#take-part-lid")
    send(view.pid, {:agent, :running})
    render(view)

    render_hook(view, "release", %{
      "project_id" => c.project.id,
      "turn_id" => nil,
      "feed_id" => c.feed
    })

    refute :sys.get_state(view.pid).socket.assigns.area_by_hand
    render_click(element(view, "#take-part-lid"))
    assert has_element?(view, "#take-preview-parts", "Lid")
    render_click(element(view, "#take-confirm"))
    assert Scene.get(Scene.load(c.project), "lid")
    assert has_element?(view, "#viewer:not([data-area])")
    refute has_element?(view, "#draft-actions")
    refute :sys.get_state(view.pid).socket.assigns.area_by_hand
    assert has_element?(view, "#toast-undo[phx-click=undo]")
  end

  @tag spec: "clay.studio_landing.discard"
  test "discard selected draft cancels page render and ignores stale arrivals, retaining chat and replay",
       c do
    Chat.append(c.project, :message, text: "Keep this conversation", role: "user")
    replay = Project.path(c.project, "reels/retained.jsonl")
    File.mkdir_p!(Path.dirname(replay))
    File.write!(replay, "retained replay bytes\n")
    history = Chat.history(c.project)
    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")
    view |> element("#area-finished-lid") |> render_click()
    render_click(element(view, "#tab-objects"))
    render_click(element(view, "#draft-discard"))

    assert {:error, "No open draft \"finished-lid\". Use list_drafts to see open drafts."} =
             Drafts.get(c.project, "finished-lid")

    assert has_element?(view, "#viewer:not([data-area])")
    refute has_element?(view, "#draft-actions")
    send(view.pid, {:area, :rendered, "finished-lid"})
    send(view.pid, {:area, :updated, "finished-lid"})
    render(view)
    assert has_element?(view, "#viewer:not([data-area])")
    refute has_element?(view, "#draft-actions")
    refute File.exists?(c.draft.dir)
    assert File.read!(replay) == "retained replay bytes\n"
    assert Chat.history(c.project) == history
    assert Scene.get(Scene.load(c.project), "base")
  end
end
