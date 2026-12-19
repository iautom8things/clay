defmodule ClayWeb.ProjectCompositionTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest

  alias Clay.{Chat, Projects, Scene}
  alias ClayWeb.Project.{Stage, Talk, Parts, PrintSheet, Overlays}
  alias ClayWeb.Project.Checks, as: CheckPanel

  alias ClayWeb.Project.Live.{
    Checks,
    Conversation,
    Editing,
    Feeds,
    Media,
    Plugins,
    Shared,
    ToolPanels
  }

  setup :register_and_log_in_local_owner

  setup do
    previous = Application.fetch_env!(:clay, :workspace)

    root =
      Path.join(
        System.tmp_dir!(),
        "clay-composition-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    Application.put_env(:clay, :workspace, root)
    dir = Path.join(root, "zt_composition")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "width = 30; // [10:1:80]\ncube(width);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: [], negatives: [], collisions: []})
    )

    project = Projects.get!("zt_composition")

    on_exit(fn ->
      Clay.History.settle()
      Application.put_env(:clay, :workspace, previous)
      File.rm_rf!(root)
    end)

    %{project: project}
  end

  @tag spec: "clay.studio_composition.feature_ownership"
  test "routed modes retain their controls and keep the Talk stream mounted", %{
    conn: conn,
    project: project
  } do
    reply = Chat.reply(project, "The saved reply")
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#project > #viewer[phx-hook=ModelViewer][phx-update=ignore]")

    assert has_element?(
             view,
             "#project-sheet #chat-entries[phx-update=stream] #chat-#{reply["id"]}"
           )

    assert has_element?(view, "#project > #chat-image-sheet")
    refute has_element?(view, "#project-sheet #chat-image-sheet")

    for {tab, panel} <- [{"objects", "objects-tab"}, {"tune", "tune-tab"}, {"media", "media-tab"}] do
      view |> element("#tab-#{tab}") |> render_click()
      assert has_element?(view, "#project-sheet ##{panel}")
      assert has_element?(view, "#chat-panel.hidden #chat-#{reply["id"]}")
    end

    # Legacy assembly destination remains reachable through its old URL.
    render_patch(view, ~p"/p/#{project.id}?tab=assemble")
    assert has_element?(view, "#project-sheet #assemble #guide-done")
    assert_push_event(view, "viewer:guide", %{on: false})
    view |> element("#guide-done") |> render_click()
    view |> element("#tab-chat") |> render_click()
    assert_push_event(view, "viewer:guide", %{on: false})
    assert has_element?(view, "#tab-chat[aria-selected=true]")

    Chat.reply(project, "A reply after switching")
    assert has_element?(view, "#chat-entries", "A reply after switching")
    assert has_element?(view, "#chat-#{reply["id"]}", "The saved reply")
  end

  @tag spec: "clay.studio_composition.feature_ownership"
  test "feature refreshes load production state without resetting the selected mode", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=media")
    File.mkdir_p!(Clay.Project.media_dir(project))

    File.write!(
      Path.join(Clay.Project.media_dir(project), "new.png"),
      <<0x89, "PNG", "\r\n", 0x1A, "\n">>
    )

    {:ok, _} = Scene.update_object(project, "main", %{"name" => "Changed part"})
    send(view.pid, {:project, :changed})
    assert has_element?(view, "#media-photos img")

    socket = :sys.get_state(view.pid).socket

    refreshed =
      socket
      |> Shared.refresh()
      |> Editing.refresh()
      |> Media.refresh()
      |> Checks.refresh()
      |> Feeds.refresh()
      |> ToolPanels.refresh()

    assert refreshed.assigns.tab == "media"
    assert [%{name: "Changed part"}] = refreshed.assigns.objects
    assert refreshed.assigns.media == Media.photos(project)
    assert refreshed.assigns.fit_claims == Checks.fit_claims(project, refreshed.assigns.allowance)
    assert refreshed.assigns.library == socket.assigns.library
    assert refreshed.assigns.uploads.attach.ref == socket.assigns.uploads.attach.ref

    Chat.reply(project, "Recovered by the feature")

    refreshed =
      refreshed
      |> Phoenix.Component.assign(compare_error: "Keep the open request")
      |> Conversation.refresh()

    assert refreshed.assigns.compare_error == "Keep the open request"
    assert refreshed.assigns.tab == "media"
    assert %Phoenix.LiveView.LiveStream{} = refreshed.assigns.streams.chat

    assert refreshed.assigns.last_reply == "Recovered by the feature"

    view |> element("#menu-plugins") |> render_click()
    render_async(view)
    assert has_element?(view, "#project > #plugins-sheet")
    assert :sys.get_state(view.pid).socket.assigns.plugin_data.ok?
    assert Plugins.refresh(refreshed, %{kind: "render", status: :done}) == refreshed
  end

  @tag spec: "clay.studio_composition.feature_ownership"
  test "activity bursts replace the current cue and leave chat history in a stream", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    before = :sys.get_state(view.pid).socket.assigns
    since = System.system_time(:millisecond)

    for n <- 1..100 do
      activity = %Clay.Agent.Activity{
        phase: :running,
        since: since,
        tool: "scene",
        target: "Part #{n}"
      }

      send(view.pid, {:agent_activity, Clay.Agent.Activity.view(activity)})
    end

    after_burst = :sys.get_state(view.pid).socket.assigns
    assert after_burst.activity["target"] == "Part 100"
    assert Map.keys(after_burst) == Map.keys(before)
    assert %Phoenix.LiveView.LiveStream{} = after_burst.streams.chat
    refute Map.has_key?(after_burst, :cue_history)
    assert after_burst.history.result == []
  end

  @tag spec: "clay.studio_composition.feature_ownership"
  test "presentation functions render with only their declared feature inputs", %{
    conn: conn,
    project: project
  } do
    Chat.reply(project, "An independent transcript")
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    socket = :sys.get_state(view.pid).socket |> Conversation.refresh()

    stage = render_component(&Stage.stage/1, feature_inputs(Stage, :stage, socket))
    assert selected?(stage, "#viewer[phx-hook=ModelViewer][phx-update=ignore]")
    assert selected?(stage, "#project-menu")

    talk = render_component(&Talk.panel/1, feature_inputs(Talk, :panel, socket))
    assert selected?(talk, "#chat-entries[phx-update=stream]")
    assert selected?(talk, "#composer-form")

    assert talk
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#chat-entries")
           |> LazyHTML.text()
           |> String.trim() ==
             "An independent transcript"

    parts = feature_inputs(Parts, :panel, socket) |> Map.put(:tab, "objects")
    assert selected?(render_component(&Parts.panel/1, parts), "#objects-tab #outliner")
    tabs = render_component(&Parts.tabs/1, feature_inputs(Parts, :tabs, socket))
    assert selected?(tabs, "#tab-chat[aria-selected=true]")
    tools = render_component(&Parts.tools/1, feature_inputs(Parts, :tools, socket))
    refute selected?(tools, "#texture-panel, #color-panel, #curve-split-panel")

    socket = socket |> Phoenix.Component.assign(tab: "assemble") |> Checks.load_guide()
    checks = render_component(&CheckPanel.panel/1, feature_inputs(CheckPanel, :panel, socket))
    assert selected?(checks, "#assemble #guide-done")

    print_sheet =
      render_component(&PrintSheet.panel/1, feature_inputs(PrintSheet, :panel, socket))

    refute selected?(print_sheet, "#print")

    overlays = render_component(&Overlays.sheets/1, feature_inputs(Overlays, :sheets, socket))
    assert selected?(overlays, "#chat-image-sheet #chat-image-zoom[phx-update=ignore]")
    refute selected?(overlays, "#project-sheet")

    view |> element("#print-button") |> render_click()
    assert has_element?(view, "#print #export-body")
    assert has_element?(view, "#print-done")
  end

  defp feature_inputs(module, function, socket) do
    for %{name: name} <- module.__components__()[function].attrs, into: %{} do
      value =
        case name do
          :can_undo -> socket.assigns.undo_stack != []
          :can_redo -> socket.assigns.redo_stack != []
          :restoring -> socket.assigns.restoring != nil
          :fit_running -> socket.assigns.fit == :running
          :loading -> socket.assigns.checks_loading
          :choice_data -> socket.assigns.agent_choice_data
          :comparison_main_moved -> socket.assigns.comparison_main.moved?
          :chat -> socket.assigns.streams.chat
          :pad_items -> socket.assigns.streams.pad_items
          :attach_upload -> socket.assigns.uploads.attach
          :media_upload -> socket.assigns.uploads.media
          :object_mesh_upload -> socket.assigns.uploads.object_mesh
          :trace_upload -> socket.assigns.uploads.trace
          :fit_photo_upload -> socket.assigns.uploads.fit_photo
          :texture_image_upload -> socket.assigns.uploads.texture_image
          _ -> Map.fetch!(socket.assigns, name)
        end

      {name, value}
    end
  end

  defp selected?(html, selector) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.to_tree() != []
  end
end
