defmodule ClayWeb.ProjectHostedTest do
  # Hosted, a project page shows control's mirror of the promoted checkpoint
  # (Clay.Storage.Mirror): it refuses its own edits, renders nothing and asks
  # for changes in the chat.
  # shared: application hosted role config changed through Clay.Test.Hosted
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  use Oban.Testing, repo: Clay.Repo

  import Clay.Test.Hosted
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Clay.{Chat, Projects, Thumbnails}
  alias Clay.Projects.Record
  alias Clay.Storage.Mirror
  alias ClayWeb.{ChatOnly, ProjectLive}

  @moduletag :tmp_dir

  # ProjectLive's events that may run hosted: they read, open and close
  # things, talk to the agent, or change only control's own state (the chat,
  # staged uploads). Every other event is in ProjectLive.hosted_refused/0.
  @allowed ~w(compare_request compare_close compare_change compare_add compare_remove compare_start
              compare_open compare_board_close compare_end compare_stop compare_pick compare_pick_close compare_confirm
              compare_replace compare_origin_pick compare_image_remove compare_file_remove compare_repick compare_eval_open compare_eval_close
              compare_eval_save add_mode add_shape allowance_cancel allowance_confirm allowance_continue answer dismiss_question
              cancel_upload color_clean_specks color_clear color_close color_hex color_open color_page color_pick
              color_recolor color_search color_show color_simplify color_simplify_form color_tab curve_split_back curve_split_cancel
              curve_split_close curve_split_command curve_split_exterior_off curve_split_form
              curve_split_inspection curve_split_inspection_accept curve_split_inspection_loaded
              curve_split_open curve_split_reset dismiss_job dismiss_render_error
              fit_ask fit_claim_describe fit_claim_open fit_close fit_pair guide_ask guide_replay
              guide_step held_missing held_retry held_send history_confirm history_pick library_filter library_pick plugin_cancel
              plugin_details plugin_example plugin_open plugin_pick queue_cancel queue_cancel_edit
              queue_edit queue_save queue_send_now queue_steer quick reset_chat
              sandbox_keystroke scene_fix screening_review select send send_when_attached sheet
              stop studio_ack studio_resume tab template_decline template_pick template_use texture_category texture_close
              texture_form texture_paint texture_pick texture_pick_image texture_remove_image texture_open texture_rules_clear
              texture_tool toast_close trace_picks trace_show tune_object tune_pick upload_media
              validate_media viewer:color_strokes viewer:curve_split_flip viewer:curve_split_mark
              viewer:guide_tap viewer:selected)

  setup %{conn: conn, tmp_dir: tmp} do
    # Any OpenSCAD run leaves a mark; none may happen on hosted control.
    openscad = Path.join(tmp, "openscad")
    File.write!(openscad, "#!/bin/sh\necho \"$@\" >> \"#{tmp}/openscad.log\"\nexit 1\n")
    File.chmod!(openscad, 0o755)

    for {key, value} <- [
          workspace: Path.join(tmp, "workspace"),
          hosted: true,
          openscad: openscad
        ],
        do: put_env(key, value)

    user = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(user)
    allowance(scope)

    {:ok, project} = Projects.create(scope, "Box")

    %{
      conn: log_in_user(conn, user),
      project: project,
      log: Path.join(tmp, "openscad.log")
    }
  end

  # What a mirror leaves: a source with a slider, its scene and render, and
  # the version it mirrored.
  defp mirrored(project, version) do
    id = project.id

    files = %{
      project.main => "width = 40; // [10:1:200]\ncube(width);\n",
      ".clay/scene.json" =>
        Jason.encode!(%{
          "version" => 1,
          "objects" => [
            %{
              "id" => "box",
              "name" => "Box",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => project.main}
            }
          ]
        }),
      ".clay/out/scene.json" =>
        Jason.encode!(%{
          "version" => 1_791_000_000_000,
          "objects" => [
            %{
              "id" => "box",
              "role" => "part",
              "url" => "/project-assets/#{id}/.clay/out/objects/box.stl?v=0123456789ab"
            }
          ],
          "negatives" => [],
          "collisions" => []
        }),
      ".clay/out/objects/box.stl" => "solid box",
      ".clay/mirror.json" => Jason.encode!(%{"version" => version, "skipped" => []})
    }

    for {rel, body} <- files do
      path = Path.join(project.dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
    end

    Clay.Repo.update_all(from(p in Record, where: p.id == ^id), set: [storage_version: version])
  end

  # A reload: the page it replaces closes, as a browser's does, so the
  # account stays under ClayWeb.OpenPages' cap.
  defp reload(view, conn, path) do
    {_ref, _topic, proxy} = view.proxy
    ref = Process.monitor(view.pid)
    Process.unlink(proxy)
    Process.exit(proxy, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    live(conn, path)
  end

  # A revision the worker saved after the first message, as History lists it.
  defp revision(project, n) do
    at = DateTime.utc_now() |> DateTime.add(n) |> DateTime.to_iso8601()
    dir = Path.join(project.dir, ".clay/history/#{String.pad_leading("#{n}", 4, "0")}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, project.main), "cube(#{n});\n")

    meta = %{"n" => n, "files" => [project.main], "label" => "Made #{n}.", "at" => at}
    File.write!(Path.join(dir, "meta.json"), Jason.encode!(Map.put(meta, "source", "agent")))
  end

  # Every file in the project and its bytes.
  defp snapshot(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, dir), File.read!(path)}
  end

  test "every ProjectLive event is refused hosted or allowed" do
    source = File.read!("lib/clay_web/live/project_live.ex")

    events =
      for [_, e] <-
            Regex.scan(~r/def event_owner\(event\)\s+when event in ~w\(([^)]+)\)/s, source),
          event <- String.split(e),
          uniq: true,
          do: event

    refused = ProjectLive.hosted_refused()

    assert length(events) > 80
    assert Enum.reject(events, &(&1 in refused or &1 in @allowed)) == []
    assert Enum.filter(@allowed, &(&1 in refused)) == []
    assert @allowed -- events == []
  end

  @tag spec: "clay.studio_shell.hosted"
  test "mounts the mirror's manifest, and a mount behind the promoted version queues a run",
       %{conn: conn, project: project} do
    mirrored(project, 2)
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")

    assert view
           |> element(
             "#viewer[data-scene-url^='/project-assets/#{project.id}/.clay/out/scene.json?v=']"
           )
           |> has_element?()

    assert has_element?(view, "#project-sheet #tab-chat")
    assert has_element?(view, "#tab-checks")
    assert has_element?(view, "#command-history")

    refute has_element?(
             view,
             "#area-switcher, #agent-choice, #command-print, #command-comparisons, #command-model"
           )

    refute_enqueued(worker: Mirror)

    Clay.Repo.update_all(from(p in Record, where: p.id == ^project.id), set: [storage_version: 3])
    {:ok, _view, _html} = live(conn, ~p"/p/#{project.id}")
    assert_enqueued(worker: Mirror, args: %{project_id: project.id})
  end

  test "every refused event leaves the files as they were and shows the hint",
       %{conn: conn, project: project} do
    mirrored(project, 1)
    before = snapshot(project.dir)
    # The page's own route to Print is refused too.
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?sheet=export")
    refute has_element?(view, "#export-print")
    assert Clay.Jobs.list(project.id) == []
    assert snapshot(project.dir) == before

    # And so is the URL's Print mode.
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=print")
    refute has_element?(view, "#print")
    assert Clay.Jobs.list(project.id) == []
    assert snapshot(project.dir) == before
  end

  test "renders nothing: not on mount, not for an edit, not for a project card",
       %{conn: conn, project: project, log: log} do
    # A scene with no manifest: a local mount would render it.
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    # Hosted mode has no enabled Render control. Fake its event to prove refusal.
    refute has_element?(view, "#menu-render:not([disabled])")
    render_hook(view, "render", %{})
    render_async(view)

    {:ok, _projects, _html} = live(conn, ~p"/")
    _ = :sys.get_state(Thumbnails)
    assert Thumbnails.pending() == MapSet.new()
    refute File.exists?(log)
  end

  test "the controls that edit show disabled, with the hint", %{conn: conn, project: project} do
    mirrored(project, 1)

    # The mirror has no model.stl, so Print shows only beside one that
    # control rendered before it stopped rendering, and then disabled.
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    refute has_element?(view, "#print-button")
    File.write!(Path.join(project.dir, ".clay/out/model.stl"), "solid old")

    {:ok, view, _html} = reload(view, conn, ~p"/p/#{project.id}?tab=tune")
    assert has_element?(view, "#print-button[disabled][title='#{ChatOnly.hint()}']")
    assert has_element?(view, "#tune-chat-only", ChatOnly.hint())
    assert has_element?(view, "fieldset[disabled] #param-width-input")

    {:ok, view, _html} = reload(view, conn, ~p"/p/#{project.id}?tab=objects")
    assert has_element?(view, "#objects-chat-only", ChatOnly.hint())
    assert has_element?(view, "#add-object[disabled]")
    assert has_element?(view, "#row-box button.obj-eye[disabled]")

    {:ok, view, _html} = reload(view, conn, ~p"/p/#{project.id}?tab=objects&sel=box")
    assert has_element?(view, "#inspector-chat-only-box", ChatOnly.hint())
    assert has_element?(view, "#object-form-box input.obj-name[disabled]")
    assert has_element?(view, "#object-form-box fieldset[disabled] select[name=role]")

    {:ok, view, _html} = reload(view, conn, ~p"/p/#{project.id}?sheet=history")
    render_async(view)
    refute has_element?(view, "#history-chat-only")
    refute has_element?(view, "#history-sheet form[phx-submit=history_save]")
    assert has_element?(view, "#history-empty", "Clay saves one after each change it makes.")
    refute has_element?(view, "#history-empty", "before you edit")
  end

  test "a version's chat card and the History sheet say to ask in the chat, in words a phone shows",
       %{conn: conn, project: project} do
    mirrored(project, 2)
    Chat.append(project, :user, text: "Make a box")
    for n <- 1..2, do: revision(project, n)

    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#chat-revision-2 .k-card-meta", "To undo, ask Clay in the chat.")
    refute has_element?(view, "#chat-revision-2 button[phx-click=undo]")

    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?sheet=history")
    render_async(view, 5_000)

    assert has_element?(
             view,
             "#history-chat-only",
             "To go back to a version, ask Clay in the chat."
           )

    view |> element("#revision-1 [phx-click=history_pick]") |> render_click()
    assert has_element?(view, "#history-restore[disabled]")
    assert has_element?(view, "#revision-detail-1", "Saved by Clay")

    assert has_element?(
             view,
             "#history-restore-chat-only",
             "To go back to this version, ask Clay in the chat."
           )
  end

  test "the viewer says a mirrored version without a render isn't drawn, and a new project has no model yet",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    refute has_element?(view, "#viewer[data-undrawn]")

    mirrored(project, 1)
    File.rm!(Path.join(project.dir, ".clay/out/scene.json"))
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#viewer[data-undrawn=true]")

    # The next version's render lands.
    mirrored(project, 2)
    send(view.pid, {:viewer, :scene, Clay.Assembly.manifest(project)})
    _ = render(view)
    refute has_element?(view, "#viewer[data-undrawn]")
  end

  test "the ⋯ menu offers no agent to pick, and the page never names Claude",
       %{conn: conn, project: project} do
    mirrored(project, 1)
    {:ok, view, html} = live(conn, ~p"/p/#{project.id}")

    assert has_element?(view, "#project-menu #menu-new-chat")
    refute has_element?(view, "#menu-agent-claude, #menu-agent-codex")
    refute html =~ "Claude"

    # A crafted push picks none either.
    render_hook(view, "backend", %{"backend" => "codex"})
    assert has_element?(view, "#flash-info", ChatOnly.hint())
    assert Projects.get!(project.id).agent_backend == "claude"
    refute Enum.any?(Chat.history(project), &(&1["text"] =~ "Switched the agent"))
  end

  test "a broken scene's Ask Clay to fix it still asks, in the chat",
       %{conn: conn, project: project} do
    mirrored(project, 1)
    File.write!(Path.join(project.dir, ".clay/scene.json"), "{broken")
    start_supervised!({Clay.AgentProbe, slug: project.id, owner: self()}, id: project.id)

    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=objects")
    refute has_element?(view, "#scene-fix[disabled]")
    refute has_element?(view, "#scene-reset")

    view |> element("#scene-fix") |> render_click()
    refute has_element?(view, "#flash-info", ChatOnly.hint())
    assert_receive {:agent_request, "Clay can't load .clay/scene.json" <> _, _images}
  end

  test "a mirrored version without a render empties the open viewer",
       %{conn: conn, project: project} do
    mirrored(project, 1)
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")

    File.rm!(Path.join(project.dir, ".clay/out/scene.json"))
    send(view.pid, {:viewer, :scene, nil})
    # The view handles the message before it answers the render, so its push
    # is here by then, however long the handling took.
    render(view)
    assert_push_event(view, "viewer:scene", %{objects: []})
  end

  test "a mount reads the manifest once, and every open page takes a new version's from the mirror",
       %{conn: conn, project: project} do
    mirrored(project, 1)
    Code.ensure_loaded!(:file)
    :erlang.trace_pattern({:file, :read_file, 1}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({:file, :read_file, 1}, false, [:local]) end)

    # The dead render mounts in this process.
    assert [_once] =
             manifest_reads(self(), project, fn ->
               assert html_response(get(conn, ~p"/p/#{project.id}"), 200) =~
                        "/.clay/out/scene.json?v="
             end)

    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    manifest = %{Clay.Assembly.manifest(project) | "version" => 1_791_000_000_001}

    assert [] =
             manifest_reads(view.pid, project, fn ->
               send(view.pid, {:viewer, :scene, manifest})
               render(view)
             end)

    assert_push_event(view, "viewer:scene", %{"version" => 1_791_000_000_001})
    assert render(view) =~ "/.clay/out/scene.json?v=1791000000001"
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "hosted renders Carve or add menu disabled with hint, refuses volume_add/quick_add/viewer:resized/redo, and hides header CAD controls",
       %{conn: conn, project: project} do
    mirrored(project, 1)
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}?tab=objects&sel=box")

    refute has_element?(view, "#undo-button")
    refute has_element?(view, "#redo-button")
    refute has_element?(view, "#quick-add-menu")
    assert has_element?(view, "#volume-add-menu-box", ChatOnly.hint())
    assert has_element?(view, "#volume-add-box-carve[disabled]")
    assert has_element?(view, "#volume-add-box-add[disabled]")
    assert has_element?(view, "#volume-add-box-settings[disabled]")
    assert has_element?(view, "#volume-add-box-supports[disabled]")
    assert has_element?(view, "#volume-add-box-no_supports[disabled]")

    for {event, params} <- [
          {"volume_add", %{"parent" => "box", "kind" => "carve"}},
          {"volume_add", %{"parent" => "box", "kind" => "settings"}},
          {"volume_add", %{"parent" => "box", "kind" => "supports"}},
          {"volume_add", %{"parent" => "box", "kind" => "no_supports"}},
          {"quick_add", %{"shape" => "box"}},
          {"viewer:resized", %{"id" => "box", "size" => [50, 50, 50]}},
          {"redo", %{}}
        ] do
      render_hook(view, event, params)
      assert has_element?(view, "#flash-info", ChatOnly.hint())
    end
  end

  # The project's manifest reads that `pid` makes while `fun` runs.
  defp manifest_reads(pid, project, fun) do
    manifest_path = Clay.Assembly.manifest_path(project)
    test = self()
    forwarder = spawn_link(fn -> forward(test) end)
    :erlang.trace(pid, true, [:call, {:tracer, forwarder}])
    fun.()
    :erlang.trace(pid, false, [:call])
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
    send(forwarder, :done)
    traced([], manifest_path)
  end

  defp traced(reads, manifest_path) do
    receive do
      {:traced, {:trace, _, :call, {:file, :read_file, [^manifest_path]}}} ->
        traced([:read | reads], manifest_path)

      {:traced, _call} ->
        traced(reads, manifest_path)

      :done ->
        reads
    end
  end

  defp forward(test) do
    receive do
      :done ->
        send(test, :done)

      message ->
        send(test, {:traced, message})
        forward(test)
    end
  end
end
