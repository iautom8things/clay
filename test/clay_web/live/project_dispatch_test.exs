defmodule ClayWeb.ProjectDispatchTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest

  alias Clay.{Assembly, History, Jobs, Project, Projects}
  alias ClayWeb.ProjectLive
  alias ClayWeb.Project.Comparison

  alias ClayWeb.Project.Live.{
    Checks,
    Conversation,
    Editing,
    Feeds,
    Media,
    Plugins,
    Printing,
    Shared,
    ToolPanels
  }

  setup :register_and_log_in_local_owner

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    {:ok, project} = Projects.create("Dispatch")
    File.mkdir_p!(Project.path(project, "out"))

    File.write!(
      Project.path(project, "out/scene.json"),
      Jason.encode!(%{version: "main", objects: []})
    )

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, workspace)
    end)

    %{project: project}
  end

  @tag spec: "clay.studio_composition.event_contract"
  test "every pre-extraction event retains its explicit feature owner" do
    source = File.read!("lib/clay_web/live/project_live.ex") |> Code.string_to_quoted!()

    {_ast, forwards} =
      Macro.prewalk(source, %{}, fn
        {:defp, _, [{:handle_project_event, _, [event, _, _]}, [do: body]]} = node, acc
        when is_binary(event) ->
          call =
            case body do
              {:noreply, call} -> call
              call -> call
            end

          {{:., _, [owner, callback]}, _, [^event, _, _]} = call
          assert callback in [:event, :handle_project_event]
          {node, Map.put(acc, event, Macro.expand(owner, __ENV__))}

        node, acc ->
          {node, acc}
      end)

    inventory = [
      {Comparison,
       ~w(compare_request compare_close compare_change compare_add compare_remove compare_start compare_open compare_board_close compare_end compare_stop compare_pick compare_pick_close compare_confirm compare_replace compare_origin_pick compare_image_remove compare_file_remove compare_repick compare_eval_open compare_eval_close compare_eval_save)},
      {Feeds, ~w(area_pick sandbox_keystroke)},
      {Conversation,
       ~w(allowance_cancel allowance_confirm allowance_continue pad_open pad_view pad_pick pad_close pad_comment send send_when_attached held_retry held_send held_missing answer dismiss_question quick stop queue_edit queue_cancel_edit queue_save queue_cancel queue_steer queue_send_now backend agent_model agent_effort agent_switch_next agent_switch_interrupt reset_chat template_use template_decline screening_review)},
      {Shared, ~w(tab sheet toast_close)},
      {Checks,
       ~w(guide_step guide_replay viewer:guide_tap guide_check guide_make guide_ask printability fit_claim_open fit_claim_pick_photo fit_claim_remove_photo fit_claim_describe check_fit fit_close viewer:alerts fit_pair fit_ask)},
      {Editing,
       ~w(param tune_pick dismiss_job render dismiss_render_error select viewer:selected toggle_visible quick_color stage_printer auto_arrange fit_to_bed object_change motion_preset motion_add motion_remove duplicate delete drop_to_bed center_on_bed mirror_object flatten_bottom tune_object add_mode add_shape library_filter library_pick add_library template_pick add_template add_primitive add_part add_mesh volume_add quick_add history_pick history_confirm history_save history_restore undo redo viewer:moved viewer:resized align_parts distribute_parts viewer:snap_face boolean_parts scene_fix scene_reset)},
      {Printing,
       ~w(slicer export_open export_unsliced print_source plates_pick plates_place plates_arrange plates_undo plates_retry plates_printer plates_dismiss laser_open)},
      {Media,
       ~w(validate_media upload_media rescale cancel_upload trace_show trace_pick_photo trace_remove_photo trace_picks trace_add viewer:snapshot viewer:selection remove_snapshot media_file_use media_file_remove)},
      {Plugins,
       ~w(plugin_open plugin_details plugin_pick plugin_confirm plugin_rerun plugin_revert plugin_example plugin_cancel)},
      {ToolPanels,
       ~w(texture_open texture_close texture_form texture_pick texture_pick_image texture_remove_image texture_category texture_tool texture_erase texture_paint texture_rules_clear viewer:texture_paint texture_apply color_open color_close color_pick color_page color_recolor color_tab color_search color_hex color_show color_clear color_simplify_form color_clean_specks color_simplify viewer:color_strokes color_apply curve_split_open curve_split_close curve_split_inspection curve_split_inspection_loaded curve_split_inspection_accept curve_split_exterior_off curve_split_back curve_split_form curve_split_reset curve_split_command curve_split_continue curve_split_cancel curve_split_apply viewer:curve_split_mark viewer:curve_split_flip)}
    ]

    events =
      for {owner, events} <- inventory, event <- events do
        assert ProjectLive.event_owner(event) == owner, event
        assert forwards[event] == owner, event
        event
      end

    assert length(events) == map_size(forwards)
    assert length(events) == length(Enum.uniq(events))
    assert ProjectLive.event_owner("future_edit") == nil
  end

  @tag spec: "clay.studio_composition.event_contract"
  test "routed conversation, plugin and media events preserve their effects", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    trace_dispatch(view)

    view |> form("#composer-form", text: " ") |> render_submit()
    assert_push_event(view, "composer:not_sent", %{})
    assert_dispatched(view, Conversation, "send")

    # Fake an arbitrary example payload. The launcher only sends its bundled first example.
    render_hook(view, "plugin_example", %{"say" => "Repair this part", "plugin" => "repair"})
    assert_push_event(view, "composer:focus", %{detent: "medium"})
    assert has_element?(view, "#composer-form textarea", "Repair this part")
    assert_dispatched(view, Plugins, "plugin_example")

    before = snapshot(ctx.project)
    render_hook(view, "viewer:snapshot", %{"png" => "not a PNG"})
    assert has_element?(view, "#flash-error", "That view couldn't be saved.")
    assert_dispatched(view, Media, "viewer:snapshot")
    assert snapshot(ctx.project) == before
  end

  @tag spec: "clay.studio_composition.event_contract"
  test "area_pick keeps scene, selection and camera pushes and Main restores its manifest", ctx do
    {id, manifest} = draft(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    trace_dispatch(view)

    view |> element("#area-#{id}") |> render_click()
    assert has_element?(view, "#viewer[data-area='#{id}']")
    assert_push_event(view, "viewer:scene", ^manifest)
    assert_push_event(view, "viewer:select", %{id: nil})
    assert_push_event(view, "viewer:camera", %{view: "fit"})
    assert_dispatched(view, Feeds, "area_pick")

    view |> element("#area-main") |> render_click()
    assert has_element?(view, "#viewer:not([data-area])")
    assert_push_event(view, "viewer:scene", %{"version" => "main"})
  end

  @tag spec: "clay.studio_composition.guard_order"
  test "draft refuses every mutating owner before allowance and dispatch", ctx do
    {id, manifest} = draft(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#area-#{id}") |> render_click()
    render_async(view)
    trace_dispatch(view)
    trace_queries(view)
    before = snapshot(ctx.project)
    jobs = Jobs.list(ctx.project.id)
    fingerprint = History.fingerprint(ctx.project)

    for event <- ~w(scene_reset history_save plugin_rerun texture_apply guide_make render
                     viewer:moved plates_arrange trace_add future_mutation) do
      render_hook(view, event, %{"id" => "box", "n" => "1"})
      assert has_element?(view, "#flash-info", "Edit in Main"), event
    end

    assert_push_event(view, "viewer:scene", ^manifest)
    assert snapshot(ctx.project) == before
    assert History.fingerprint(ctx.project) == fingerprint
    assert Jobs.list(ctx.project.id) == jobs
    refute_dispatched(view)
    refute_received {:guard_query, _}
  end

  @tag spec: "clay.studio_composition.guard_order"
  test "hosted refusal precedes the selected draft and allowance guards", ctx do
    {id, _} = draft(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#area-#{id}") |> render_click()
    render_async(view)
    Clay.Test.Hosted.put_env(:hosted, true)
    trace_dispatch(view)
    trace_queries(view)
    before = snapshot(ctx.project)
    jobs = Jobs.list(ctx.project.id)

    for event <- ProjectLive.hosted_refused() do
      if has_element?(view, "#flash-info button[aria-label=Dismiss]"),
        do: view |> element("#flash-info button[aria-label=Dismiss]") |> render_click()

      refute has_element?(view, "#flash-info"), event
      render_hook(view, event, %{"id" => "box", "n" => "1"})
      assert has_element?(view, "#flash-info", ClayWeb.ChatOnly.hint()), event
    end

    assert snapshot(ctx.project) == before
    assert Jobs.list(ctx.project.id) == jobs
    refute_dispatched(view)
    refute_received {:guard_query, _}
  end

  @tag spec: "clay.studio_composition.guard_order"
  test "foreign writes fail before hosted and draft handling", ctx do
    {id, _} = draft(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#area-#{id}") |> render_click()
    render_async(view)
    trace_dispatch(view)
    before = snapshot(ctx.project)
    jobs = Jobs.list(ctx.project.id)
    stranger = Clay.AccountsFixtures.user_fixture()
    record = Clay.Repo.get!(Clay.Projects.Record, ctx.project.id)
    record |> Ecto.Changeset.change(tenant_id: stranger.tenant_id) |> Clay.Repo.update!()
    Clay.Test.Hosted.put_env(:hosted, true)

    assert {:error, {:redirect, %{to: "/"}}} = render_hook(view, "scene_reset", %{})
    assert snapshot(ctx.project) == before
    assert Jobs.list(ctx.project.id) == jobs
    pid = view.pid

    refute_receive {:trace, ^pid, :call, {_, :event, _}}
    refute_receive {:trace, ^pid, :call, {_, :handle_project_event, _}}
  end

  @tag spec: "clay.studio_composition.event_contract"
  test "info and async dispatch preserve socket results and mismatched notifications", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_async(view)
    socket = :sys.get_state(view.pid).socket

    assert {:noreply, changed} =
             ProjectLive.handle_async(:mats, {:ok, %{"a4" => "/mat.pdf"}}, socket)

    assert changed.assigns.mats == %{"a4" => "/mat.pdf"}

    assert {:noreply, changed} =
             ProjectLive.handle_async({:printability, "box"}, {:ok, {:ok, %{ok: true}}}, socket)

    assert changed.assigns.printability["box"] == {:ok, %{"ok" => true}}
    assert {:noreply, changed} = ProjectLive.handle_info({:viewer, :model, "/model.stl"}, socket)
    assert changed.assigns.model_url == "/model.stl"

    assert {:noreply, changed} =
             ProjectLive.handle_async({:plugin, "Applied"}, {:ok, {:error, "Kept error"}}, socket)

    assert Phoenix.Flash.get(changed.assigns.flash, :error) == "Kept error"
    assert {:noreply, ^socket} = ProjectLive.handle_info({:cut_plan_revoked, make_ref()}, socket)
    assert {:noreply, ^socket} = ProjectLive.handle_info({:unknown, :message}, socket)
  end

  @tag spec: "clay.studio_composition.event_contract"
  test "each feature produces the same state and pushes through ProjectLive", ctx do
    {id, _} = draft(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_async(view)
    base = :sys.get_state(view.pid).socket
    params = %{"area" => id}

    cases = [
      {"allowance_cancel", %{}, base,
       fn s -> Conversation.handle_project_event("allowance_cancel", %{}, s) end,
       :allowance_pending, nil},
      {"area_pick", params, base, fn s -> Feeds.handle_project_event("area_pick", params, s) end,
       :area, :draft},
      {"plates_pick", %{"n" => 2, "viewer" => true}, base,
       fn s -> Printing.handle_project_event("plates_pick", %{"n" => 2, "viewer" => true}, s) end,
       :plate, 2},
      {"fit_close", %{}, Phoenix.Component.assign(base, fit: %{pairs: []}),
       fn s -> Checks.handle_project_event("fit_close", %{}, s) end, :fit, nil},
      {"select", %{"id" => "main"}, base,
       fn s -> Editing.handle_project_event("select", %{"id" => "main"}, s) end, :selected,
       "main"},
      {"viewer:snapshot", %{"png" => "invalid"}, base,
       fn s -> Media.handle_project_event("viewer:snapshot", %{"png" => "invalid"}, s) end,
       :flash, %{"error" => "That view couldn't be saved."}},
      {"plugin_example", %{"say" => "Repair this part"}, base,
       fn s ->
         Plugins.handle_project_event("plugin_example", %{"say" => "Repair this part"}, s)
       end, :tab, "chat"},
      {"texture_close", %{}, Phoenix.Component.assign(base, texture: %{}),
       fn s -> ToolPanels.handle_project_event("texture_close", %{}, s) end, :texture, nil},
      {"tab", %{"tab" => "media"}, base,
       fn s -> Shared.handle_project_event("tab", %{"tab" => "media"}, s) end, :tab, "media"},
      {"compare_close", %{}, base,
       fn s -> {:noreply, Comparison.event("compare_close", %{}, s)} end, :compare_request, nil}
    ]

    before = snapshot(ctx.project)

    for {event, params, socket, direct, field, expected} <- cases do
      assert {:noreply, owned} = direct.(socket)
      assert {:noreply, routed} = ProjectLive.handle_event(event, params, socket)
      assert routed.assigns[field] == owned.assigns[field], event

      if expected == :draft,
        do: assert(routed.assigns.area.id == id),
        else: assert(routed.assigns[field] == expected, event)

      assert routed.private.live_temp[:push_events] == owned.private.live_temp[:push_events],
             event
    end

    assert_raise FunctionClauseError, ~r/ClayWeb\.ProjectLive\.handle_project_event\/3/, fn ->
      ProjectLive.handle_event("future_mutation", %{}, base)
    end

    assert snapshot(ctx.project) == before
  end

  defp draft(project) do
    {:ok, meta} = Clay.Workpad.Drafts.open(project, "Safe")
    draft = Clay.Workpad.Drafts.project(project, meta)
    manifest = %{"version" => "draft", "objects" => [], "negatives" => [], "collisions" => []}
    File.mkdir_p!(Project.path(draft, "out"))
    File.write!(Assembly.manifest_path(draft), Jason.encode!(manifest))
    {meta["id"], Clay.Workpad.Drafts.viewer_manifest(project, meta["id"])}
  end

  defp snapshot(project) do
    for file <- Path.wildcard(Path.join(project.dir, "**/*"), match_dot: true),
        File.regular?(file),
        into: %{},
        do: {file, :crypto.hash(:sha256, File.read!(file))}
  end

  # Architecture contract: guards must run before any feature owner. Each test also checks effects.
  defp trace_dispatch(view) do
    for owner <- [
          Conversation,
          Feeds,
          Printing,
          Checks,
          Editing,
          Media,
          Plugins,
          ToolPanels,
          Shared,
          Comparison
        ] do
      callback = if owner == Comparison, do: :event, else: :handle_project_event
      :erlang.trace_pattern({owner, callback, 3}, true, [:local])
      on_exit(fn -> :erlang.trace_pattern({owner, callback, 3}, false, [:local]) end)
    end

    :erlang.trace(view.pid, true, [:call, {:tracer, self()}])
  end

  defp trace_queries(view) do
    test = self()
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:clay, :repo, :query],
        fn _, _, meta, _ ->
          if self() == view.pid and String.contains?(meta.query, "usage_"),
            do: send(test, {:guard_query, handler})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp assert_dispatched(view, owner, event) do
    pid = view.pid
    assert_receive {:trace, ^pid, :call, {^owner, :handle_project_event, [^event, _, _]}}
  end

  defp refute_dispatched(view) do
    pid = view.pid
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}

    refute_receive {:trace, ^pid, :call, {_, :event, _}}
    refute_receive {:trace, ^pid, :call, {_, :handle_project_event, _}}
  end
end
