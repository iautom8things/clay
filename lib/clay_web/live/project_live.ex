defmodule ClayWeb.ProjectLive do
  use ClayWeb, :live_view
  alias Clay.History
  alias Clay.Projects
  alias Clay.Proposals
  alias ClayWeb.ChatOnly
  alias ClayWeb.Project.Comparison
  alias Clay.Storage.Mirror
  alias ClayWeb.Project.Shell, as: ProjectShell
  alias ClayWeb.Project.Live.Cues
  alias ClayWeb.Project.Live.Conversation
  alias ClayWeb.Project.Live.Feeds
  alias ClayWeb.Project.Live.Printing
  alias ClayWeb.Project.Live.Checks
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.HeldRequest
  alias ClayWeb.Project.Live.Media
  alias ClayWeb.Project.Live.Plugins
  alias ClayWeb.Project.Live.ToolPanels
  alias ClayWeb.Project.Live.Shared
  alias ClayWeb.Project.{Stage, Talk, Parts, PrintSheet, Overlays}
  alias ClayWeb.Project.Checks, as: CheckPanel

  @edit_coalesce_ms to_timeout(second: 2)
  @edits ~w(param toggle_visible quick_color object_change nudge motion_preset motion_add motion_remove duplicate delete
            drop_to_bed center_on_bed mirror_object flatten_bottom
            add_library add_primitive add_part add_mesh add_template trace_add volume_add quick_add auto_arrange fit_to_bed viewer:moved viewer:resized
            align_parts distribute_parts viewer:snap_face boolean_parts)
  @self_checkpointed_edits ~w(duplicate delete drop_to_bed center_on_bed mirror_object flatten_bottom
                              add_library add_primitive add_part volume_add quick_add auto_arrange fit_to_bed viewer:moved viewer:resized
                              align_parts distribute_parts viewer:snap_face boolean_parts)
  @area_main_edits @edits ++
                     ~w(rescale history_restore undo redo scene_reset plugin_rerun plugin_revert
                        texture_apply texture_erase color_apply curve_split_apply
                        plates_place plates_arrange plates_printer stage_printer plates_undo)
  @hosted_refused @edits ++
                    ~w(render check_fit printability rescale history_save history_restore undo redo
                       plugin_confirm plugin_rerun plugin_revert scene_reset guide_make
                       guide_check export_open export_unsliced print_source laser_open slicer texture_apply texture_erase color_apply
                       curve_split_continue curve_split_apply
                       viewer:texture_paint viewer:selection viewer:snapshot viewer:alerts
                       remove_snapshot media_file_use media_file_remove backend agent_model agent_effort agent_switch_next agent_switch_interrupt plates_pick plates_place plates_arrange plates_printer stage_printer
                       plates_retry plates_undo plates_dismiss area_pick feed_pick hold release take_parts draft_discard pad_open pad_pick pad_close pad_comment pad_view
                       trace_pick_photo trace_remove_photo fit_claim_pick_photo fit_claim_remove_photo)
  @area_allowed ~w(studio_ack studio_resume export_open export_unsliced print_source plates_retry send send_when_attached held_retry held_send held_missing answer quick stop queue_edit queue_cancel_edit queue_save queue_cancel queue_steer queue_send_now reset_chat backend agent_model agent_effort agent_switch_next agent_switch_interrupt upload_media
                   validate_media cancel_upload sandbox_keystroke remove_snapshot pad_open pad_pick
                   pad_close pad_comment pad_view allowance_cancel allowance_confirm allowance_continue
                   dismiss_job dismiss_render_error toast_close lv:clear-flash screening_review area_pick feed_pick hold release take_parts draft_discard tune_pick
                   compare_request compare_close compare_change compare_add compare_remove compare_start
                   compare_open compare_board_close compare_end compare_stop compare_pick compare_pick_close compare_confirm
                   compare_replace compare_origin_pick compare_image_remove compare_file_remove compare_repick
                   compare_eval_open compare_eval_close compare_eval_save)
  @allowance_read_events ~w(studio_ack studio_resume area_pick feed_pick hold release tune_pick pad_open pad_pick pad_close pad_view tab sheet history_pick history_close export_open laser_open plates_pick plates_dismiss guide_step guide_replay viewer:guide_tap fit_close fit_pair plugin_open plugin_details add_mode select viewer:selected toast_close cancel_upload allowance_cancel allowance_confirm allowance_continue stop queue_edit queue_cancel_edit queue_save queue_cancel)
  @allowance_agent_events ~w(send quick answer fit_ask scene_fix render_fix guide_ask template_decline queue_steer queue_send_now)

  # Hosted, an account loads only so many pages at once (ClayWeb.PageLoads).
  @impl Phoenix.LiveView
  def mount(%{"slug" => slug}, session, socket) do
    socket = socket |> ToolPanels.init() |> ToolPanels.load(session)

    ClayWeb.PageLoads.mount(socket, ~p"/p/#{slug}", fn -> load(slug, socket) end)
  end

  defp load(slug, socket) do
    case mounted_project(socket, slug) do
      {:ok, project} ->
        project =
          if connected?(socket) or not File.dir?(Clay.Project.clay_dir(project)),
            do: Projects.ensure_clay_dir!(project),
            else: project

        if connected?(socket) and Clay.Hosted.enabled?(), do: Mirror.ensure(project)

        socket =
          socket
          |> Shared.put_project(project)
          |> Shared.init()
          |> Conversation.init()
          |> Feeds.init()
          |> Cues.init()
          |> Editing.init()
          |> Printing.init()
          |> Checks.init()
          |> Media.init()
          |> Plugins.init()
          |> Shared.load()
          |> Conversation.load()
          |> Editing.load()
          |> Checks.load()
          |> Media.load()
          |> Feeds.load()
          |> attach_hook(:hosted, :handle_event, &hosted_event/3)
          |> attach_hook(:area, :handle_event, &area_event/3)
          |> attach_hook(:allowance, :handle_event, &allowance_event/3)
          |> attach_hook(:paused_edits, :handle_event, &pause_edits/3)
          |> attach_hook(:url_state, :after_render, &Shared.sync_url/1)
          |> Editing.render_missing()
          |> refresh_card(project)

        {:ok, socket}

      _ ->
        {:ok, socket |> put_flash(:error, "No project #{slug}") |> push_navigate(to: ~p"/")}
    end
  end

  defp mounted_project(%{assigns: %{authorized_resource: %Clay.Project{} = project}}, slug)
       when project.id == slug or project.slug == slug,
       do: {:ok, project}

  defp mounted_project(socket, slug),
    do: Projects.get(socket.assigns.current_scope, slug)

  # ---- events --------------------------------------------------------------

  # The tab, the selection and the open sheet live in the URL (DESIGN.md 4.1), so a reload,
  # a reconnect or the back button lands where you were. Screen state changes first; the
  # after_render hook then patches the URL to match (sync_url/1).
  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    socket =
      if is_binary(params["round"]),
        do: Comparison.event("compare_open", %{"id" => params["round"]}, socket),
        else: socket

    wanted = Shared.url_state(params)

    socket =
      if socket.assigns.area && wanted != socket.assigns.url_state &&
           wanted["tab"] not in ["area", "print"],
         do: socket |> Feeds.area_by_hand() |> Feeds.show_main(),
         else: socket

    socket = socket |> assign(url_state: wanted) |> Printing.restore_source(wanted)
    current = Shared.url_state(socket.assigns)

    socket =
      if wanted["tab"] != current["tab"],
        do: Shared.set_tab(socket, wanted["tab"] || "chat"),
        else: socket

    socket =
      if wanted["sel"] != current["sel"],
        do: socket |> Editing.select(wanted["sel"]) |> Editing.push_selection(),
        else: socket

    socket =
      if wanted["sheet"] != current["sheet"] and connected?(socket),
        do: Shared.open_sheet(socket, wanted["sheet"]),
        else: socket

    socket =
      if socket.assigns.area_resume_pending,
        do: socket |> assign(area_resume_pending: false) |> Feeds.resume_area(),
        else: socket

    socket =
      if connected?(socket) and is_binary(params["picked"]) do
        socket =
          case Proposals.round(socket.assigns.project, params["picked"]) do
            %{picked_at: at} = round when not is_nil(at) ->
              Comparison.show_pick_toast(socket, round)

            _ ->
              socket
          end

        push_patch(socket,
          to: Shared.project_path(socket, Shared.url_state(socket.assigns)),
          replace: true
        )
      else
        socket
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event(event, params, socket) do
    {event_authorized?, socket} = pop_event_authorized(socket)

    cond do
      not event_authorized? and
          Clay.Authz.authorize(socket.assigns.current_scope, :write, socket.assigns.project) !=
            :ok ->
        {:noreply, redirect(socket, to: ~p"/")}

      # An event the page sends itself (the URL's Print sheet, the collision warning).
      hosted_refused?(event) ->
        {:noreply, refuse_hosted(socket, event, params)}

      true ->
        handle_project_event(event, params, socket)
    end
  end

  defp pop_event_authorized(%{private: %{clay_event_authorized: true} = private} = socket),
    do: {true, %{socket | private: Map.delete(private, :clay_event_authorized)}}

  defp pop_event_authorized(socket), do: {false, socket}

  @doc false
  def event_owner(event)
      when event in ~w(compare_request compare_close compare_change compare_add compare_remove compare_start compare_open compare_board_close compare_end compare_stop compare_pick compare_pick_close compare_confirm compare_replace compare_origin_pick compare_image_remove compare_file_remove compare_repick compare_eval_open compare_eval_close compare_eval_save),
      do: Comparison

  def event_owner(event)
      when event in ~w(area_pick feed_pick hold release take_parts draft_discard sandbox_keystroke),
      do: Feeds

  def event_owner(event)
      when event in ~w(allowance_cancel allowance_confirm allowance_continue pad_open pad_view pad_pick pad_close pad_comment send send_when_attached held_retry held_send held_missing answer dismiss_question quick stop queue_edit queue_cancel_edit queue_save queue_cancel queue_steer queue_send_now backend agent_model agent_effort agent_switch_next agent_switch_interrupt reset_chat template_use template_decline screening_review),
      do: Conversation

  def event_owner(event) when event in ~w(tab sheet toast_close), do: Shared

  def event_owner(event)
      when event in ~w(guide_step guide_replay viewer:guide_tap guide_check guide_make guide_ask printability fit_claim_open fit_claim_pick_photo fit_claim_remove_photo fit_claim_describe check_fit fit_close viewer:alerts fit_pair fit_ask),
      do: Checks

  def event_owner(event)
      when event in ~w(param tune_pick dismiss_job render dismiss_render_error select viewer:selected toggle_visible quick_color stage_printer auto_arrange fit_to_bed object_change motion_preset motion_add motion_remove duplicate delete drop_to_bed center_on_bed mirror_object flatten_bottom tune_object add_mode add_shape library_filter library_pick add_library template_pick add_template add_primitive add_part add_mesh volume_add quick_add history_pick history_confirm history_save history_restore undo redo viewer:moved viewer:resized align_parts distribute_parts viewer:snap_face boolean_parts scene_fix scene_reset),
      do: Editing

  def event_owner(event)
      when event in ~w(slicer export_open export_unsliced print_source plates_pick plates_place plates_arrange plates_undo plates_retry plates_printer plates_dismiss laser_open),
      do: Printing

  def event_owner(event)
      when event in ~w(validate_media upload_media rescale cancel_upload trace_show trace_pick_photo trace_remove_photo trace_picks trace_add viewer:snapshot viewer:selection remove_snapshot media_file_use media_file_remove),
      do: Media

  def event_owner(event)
      when event in ~w(plugin_open plugin_details plugin_pick plugin_confirm plugin_rerun plugin_revert plugin_example plugin_cancel),
      do: Plugins

  def event_owner(event)
      when event in ~w(texture_open texture_close texture_form texture_pick texture_pick_image texture_remove_image texture_category texture_tool texture_erase texture_paint texture_rules_clear viewer:texture_paint texture_apply color_open color_close color_pick color_page color_recolor color_tab color_search color_hex color_show color_clear color_simplify_form color_clean_specks color_simplify viewer:color_strokes color_apply curve_split_open curve_split_close curve_split_inspection curve_split_inspection_loaded curve_split_inspection_accept curve_split_exterior_off curve_split_back curve_split_form curve_split_reset curve_split_command curve_split_continue curve_split_cancel curve_split_apply viewer:curve_split_mark viewer:curve_split_flip),
      do: ToolPanels

  def event_owner(event) when event in ~w(studio_ack studio_resume), do: Cues

  def event_owner(_event), do: nil

  defp handle_project_event(event, params, socket) when event in ~w(studio_ack studio_resume),
    do: Cues.handle_project_event(event, params, socket)

  defp handle_project_event("compare_request", params, socket),
    do: {:noreply, Comparison.event("compare_request", params, socket)}

  defp handle_project_event("compare_close", params, socket),
    do: {:noreply, Comparison.event("compare_close", params, socket)}

  defp handle_project_event("compare_change", params, socket),
    do: {:noreply, Comparison.event("compare_change", params, socket)}

  defp handle_project_event("compare_add", params, socket),
    do: {:noreply, Comparison.event("compare_add", params, socket)}

  defp handle_project_event("compare_remove", params, socket),
    do: {:noreply, Comparison.event("compare_remove", params, socket)}

  defp handle_project_event("compare_start", params, socket),
    do: {:noreply, Comparison.event("compare_start", params, socket)}

  defp handle_project_event("compare_open", params, socket),
    do: {:noreply, Comparison.event("compare_open", params, socket)}

  defp handle_project_event("compare_board_close", params, socket),
    do: {:noreply, Comparison.event("compare_board_close", params, socket)}

  defp handle_project_event("compare_stop", params, socket),
    do: {:noreply, Comparison.event("compare_stop", params, socket)}

  defp handle_project_event("compare_end", params, socket),
    do: {:noreply, Comparison.event("compare_end", params, socket)}

  defp handle_project_event("compare_pick", params, socket),
    do: {:noreply, Comparison.event("compare_pick", params, socket)}

  defp handle_project_event("compare_pick_close", params, socket),
    do: {:noreply, Comparison.event("compare_pick_close", params, socket)}

  defp handle_project_event("compare_confirm", params, socket),
    do: {:noreply, Comparison.event("compare_confirm", params, socket)}

  defp handle_project_event("compare_replace", params, socket),
    do: {:noreply, Comparison.event("compare_replace", params, socket)}

  defp handle_project_event("compare_origin_pick", params, socket),
    do: {:noreply, Comparison.event("compare_origin_pick", params, socket)}

  defp handle_project_event("compare_image_remove", params, socket),
    do: {:noreply, Comparison.event("compare_image_remove", params, socket)}

  defp handle_project_event("compare_file_remove", params, socket),
    do: {:noreply, Comparison.event("compare_file_remove", params, socket)}

  defp handle_project_event("compare_repick", params, socket),
    do: {:noreply, Comparison.event("compare_repick", params, socket)}

  defp handle_project_event("compare_eval_open", params, socket),
    do: {:noreply, Comparison.event("compare_eval_open", params, socket)}

  defp handle_project_event("compare_eval_close", params, socket),
    do: {:noreply, Comparison.event("compare_eval_close", params, socket)}

  defp handle_project_event("compare_eval_save", params, socket),
    do: {:noreply, Comparison.event("compare_eval_save", params, socket)}

  defp handle_project_event(event, params, socket)
       when event in ~w(feed_pick hold release take_parts draft_discard),
       do: Feeds.handle_project_event(event, params, socket)

  defp handle_project_event("area_pick", params, socket),
    do: Feeds.handle_project_event("area_pick", params, socket)

  defp handle_project_event("sandbox_keystroke", params, socket),
    do: Feeds.handle_project_event("sandbox_keystroke", params, socket)

  defp handle_project_event("allowance_cancel", params, socket),
    do: Conversation.handle_project_event("allowance_cancel", params, socket)

  defp handle_project_event("allowance_confirm", params, socket),
    do: Conversation.handle_project_event("allowance_confirm", params, socket)

  defp handle_project_event("allowance_continue", params, socket),
    do: Conversation.handle_project_event("allowance_continue", params, socket)

  defp handle_project_event("pad_open", params, socket),
    do: Conversation.handle_project_event("pad_open", params, socket)

  defp handle_project_event("pad_view", params, socket),
    do: Conversation.handle_project_event("pad_view", params, socket)

  defp handle_project_event("pad_pick", params, socket),
    do: Conversation.handle_project_event("pad_pick", params, socket)

  defp handle_project_event("pad_close", params, socket),
    do: Conversation.handle_project_event("pad_close", params, socket)

  defp handle_project_event("pad_comment", params, socket),
    do: Conversation.handle_project_event("pad_comment", params, socket)

  defp handle_project_event("send", params, socket),
    do: Conversation.handle_project_event("send", params, socket)

  defp handle_project_event("send_when_attached", params, socket),
    do: Conversation.handle_project_event("send_when_attached", params, socket)

  defp handle_project_event("held_retry", params, socket),
    do: Conversation.handle_project_event("held_retry", params, socket)

  defp handle_project_event("held_send", params, socket),
    do: Conversation.handle_project_event("held_send", params, socket)

  defp handle_project_event("held_missing", params, socket),
    do: Conversation.handle_project_event("held_missing", params, socket)

  defp handle_project_event("answer", params, socket),
    do: Conversation.handle_project_event("answer", params, socket)

  defp handle_project_event("dismiss_question", params, socket),
    do: Conversation.handle_project_event("dismiss_question", params, socket)

  defp handle_project_event("quick", params, socket),
    do: Conversation.handle_project_event("quick", params, socket)

  defp handle_project_event("stop", params, socket),
    do: Conversation.handle_project_event("stop", params, socket)

  defp handle_project_event("queue_edit", params, socket),
    do: Conversation.handle_project_event("queue_edit", params, socket)

  defp handle_project_event("queue_cancel_edit", params, socket),
    do: Conversation.handle_project_event("queue_cancel_edit", params, socket)

  defp handle_project_event("queue_save", params, socket),
    do: Conversation.handle_project_event("queue_save", params, socket)

  defp handle_project_event("queue_cancel", params, socket),
    do: Conversation.handle_project_event("queue_cancel", params, socket)

  defp handle_project_event("queue_steer", params, socket),
    do: Conversation.handle_project_event("queue_steer", params, socket)

  defp handle_project_event("queue_send_now", params, socket),
    do: Conversation.handle_project_event("queue_send_now", params, socket)

  defp handle_project_event("backend", params, socket),
    do: Conversation.handle_project_event("backend", params, socket)

  defp handle_project_event("agent_model", params, socket),
    do: Conversation.handle_project_event("agent_model", params, socket)

  defp handle_project_event("agent_effort", params, socket),
    do: Conversation.handle_project_event("agent_effort", params, socket)

  defp handle_project_event("agent_switch_next", params, socket),
    do: Conversation.handle_project_event("agent_switch_next", params, socket)

  defp handle_project_event("agent_switch_interrupt", params, socket),
    do: Conversation.handle_project_event("agent_switch_interrupt", params, socket)

  defp handle_project_event("reset_chat", params, socket),
    do: Conversation.handle_project_event("reset_chat", params, socket)

  defp handle_project_event("template_use", params, socket),
    do: Conversation.handle_project_event("template_use", params, socket)

  defp handle_project_event("template_decline", params, socket),
    do: Conversation.handle_project_event("template_decline", params, socket)

  defp handle_project_event("screening_review", params, socket),
    do: Conversation.handle_project_event("screening_review", params, socket)

  defp handle_project_event("tab", params, socket),
    do: Shared.handle_project_event("tab", params, socket)

  defp handle_project_event("sheet", params, socket),
    do: Shared.handle_project_event("sheet", params, socket)

  defp handle_project_event("toast_close", params, socket),
    do: Shared.handle_project_event("toast_close", params, socket)

  defp handle_project_event("guide_step", params, socket),
    do: Checks.handle_project_event("guide_step", params, socket)

  defp handle_project_event("guide_replay", params, socket),
    do: Checks.handle_project_event("guide_replay", params, socket)

  defp handle_project_event("viewer:guide_tap", params, socket),
    do: Checks.handle_project_event("viewer:guide_tap", params, socket)

  defp handle_project_event("guide_check", params, socket),
    do: Checks.handle_project_event("guide_check", params, socket)

  defp handle_project_event("guide_make", params, socket),
    do: Checks.handle_project_event("guide_make", params, socket)

  defp handle_project_event("guide_ask", params, socket),
    do: Checks.handle_project_event("guide_ask", params, socket)

  defp handle_project_event("printability", params, socket),
    do: Checks.handle_project_event("printability", params, socket)

  defp handle_project_event("fit_claim_open", params, socket),
    do: Checks.handle_project_event("fit_claim_open", params, socket)

  defp handle_project_event("fit_claim_pick_photo", params, socket),
    do: Checks.handle_project_event("fit_claim_pick_photo", params, socket)

  defp handle_project_event("fit_claim_remove_photo", params, socket),
    do: Checks.handle_project_event("fit_claim_remove_photo", params, socket)

  defp handle_project_event("fit_claim_describe", params, socket),
    do: Checks.handle_project_event("fit_claim_describe", params, socket)

  defp handle_project_event("check_fit", params, socket),
    do: Checks.handle_project_event("check_fit", params, socket)

  defp handle_project_event("fit_close", params, socket),
    do: Checks.handle_project_event("fit_close", params, socket)

  defp handle_project_event("viewer:alerts", params, socket),
    do: Checks.handle_project_event("viewer:alerts", params, socket)

  defp handle_project_event("fit_pair", params, socket),
    do: Checks.handle_project_event("fit_pair", params, socket)

  defp handle_project_event("fit_ask", params, socket),
    do: Checks.handle_project_event("fit_ask", params, socket)

  defp handle_project_event("param", params, socket),
    do: Editing.handle_project_event("param", params, socket)

  defp handle_project_event("tune_pick", params, socket),
    do: Editing.handle_project_event("tune_pick", params, socket)

  defp handle_project_event("dismiss_job", params, socket),
    do: Editing.handle_project_event("dismiss_job", params, socket)

  defp handle_project_event("render", params, socket),
    do: Editing.handle_project_event("render", params, socket)

  defp handle_project_event("dismiss_render_error", params, socket),
    do: Editing.handle_project_event("dismiss_render_error", params, socket)

  defp handle_project_event("select", params, socket),
    do: Editing.handle_project_event("select", params, socket)

  defp handle_project_event("viewer:selected", params, socket),
    do: Editing.handle_project_event("viewer:selected", params, socket)

  defp handle_project_event("toggle_visible", params, socket),
    do: Editing.handle_project_event("toggle_visible", params, socket)

  defp handle_project_event("quick_color", params, socket),
    do: Editing.handle_project_event("quick_color", params, socket)

  defp handle_project_event("stage_printer", params, socket),
    do: Editing.handle_project_event("stage_printer", params, socket)

  defp handle_project_event("auto_arrange", params, socket),
    do: Editing.handle_project_event("auto_arrange", params, socket)

  defp handle_project_event("fit_to_bed", params, socket),
    do: Editing.handle_project_event("fit_to_bed", params, socket)

  defp handle_project_event("object_change", params, socket),
    do: Editing.handle_project_event("object_change", params, socket)

  defp handle_project_event("motion_preset", params, socket),
    do: Editing.handle_project_event("motion_preset", params, socket)

  defp handle_project_event("motion_add", params, socket),
    do: Editing.handle_project_event("motion_add", params, socket)

  defp handle_project_event("motion_remove", params, socket),
    do: Editing.handle_project_event("motion_remove", params, socket)

  defp handle_project_event("duplicate", params, socket),
    do: Editing.handle_project_event("duplicate", params, socket)

  defp handle_project_event("drop_to_bed", params, socket),
    do: Editing.handle_project_event("drop_to_bed", params, socket)

  defp handle_project_event("center_on_bed", params, socket),
    do: Editing.handle_project_event("center_on_bed", params, socket)

  defp handle_project_event("mirror_object", params, socket),
    do: Editing.handle_project_event("mirror_object", params, socket)

  defp handle_project_event("flatten_bottom", params, socket),
    do: Editing.handle_project_event("flatten_bottom", params, socket)

  defp handle_project_event("delete", params, socket),
    do: Editing.handle_project_event("delete", params, socket)

  defp handle_project_event("tune_object", params, socket),
    do: Editing.handle_project_event("tune_object", params, socket)

  defp handle_project_event("add_mode", params, socket),
    do: Editing.handle_project_event("add_mode", params, socket)

  defp handle_project_event("add_shape", params, socket),
    do: Editing.handle_project_event("add_shape", params, socket)

  defp handle_project_event("library_filter", params, socket),
    do: Editing.handle_project_event("library_filter", params, socket)

  defp handle_project_event("library_pick", params, socket),
    do: Editing.handle_project_event("library_pick", params, socket)

  defp handle_project_event("add_library", params, socket),
    do: Editing.handle_project_event("add_library", params, socket)

  defp handle_project_event("template_pick", params, socket),
    do: Editing.handle_project_event("template_pick", params, socket)

  defp handle_project_event("add_template", params, socket),
    do: Editing.handle_project_event("add_template", params, socket)

  defp handle_project_event("add_primitive", params, socket),
    do: Editing.handle_project_event("add_primitive", params, socket)

  defp handle_project_event("add_part", params, socket),
    do: Editing.handle_project_event("add_part", params, socket)

  defp handle_project_event("add_mesh", params, socket),
    do: Editing.handle_project_event("add_mesh", params, socket)

  defp handle_project_event("volume_add", params, socket),
    do: Editing.handle_project_event("volume_add", params, socket)

  defp handle_project_event("quick_add", params, socket),
    do: Editing.handle_project_event("quick_add", params, socket)

  defp handle_project_event("history_pick", params, socket),
    do: Editing.handle_project_event("history_pick", params, socket)

  defp handle_project_event("history_confirm", params, socket),
    do: Editing.handle_project_event("history_confirm", params, socket)

  defp handle_project_event("history_save", params, socket),
    do: Editing.handle_project_event("history_save", params, socket)

  defp handle_project_event("history_restore", params, socket),
    do: Editing.handle_project_event("history_restore", params, socket)

  defp handle_project_event("undo", params, socket),
    do: Editing.handle_project_event("undo", params, socket)

  defp handle_project_event("redo", params, socket),
    do: Editing.handle_project_event("redo", params, socket)

  defp handle_project_event("viewer:moved", params, socket),
    do: Editing.handle_project_event("viewer:moved", params, socket)

  defp handle_project_event("viewer:resized", params, socket),
    do: Editing.handle_project_event("viewer:resized", params, socket)

  defp handle_project_event("align_parts", params, socket),
    do: Editing.handle_project_event("align_parts", params, socket)

  defp handle_project_event("distribute_parts", params, socket),
    do: Editing.handle_project_event("distribute_parts", params, socket)

  defp handle_project_event("viewer:snap_face", params, socket),
    do: Editing.handle_project_event("viewer:snap_face", params, socket)

  defp handle_project_event("boolean_parts", params, socket),
    do: Editing.handle_project_event("boolean_parts", params, socket)

  defp handle_project_event("scene_fix", params, socket),
    do: Editing.handle_project_event("scene_fix", params, socket)

  defp handle_project_event("scene_reset", params, socket),
    do: Editing.handle_project_event("scene_reset", params, socket)

  defp handle_project_event("slicer", params, socket),
    do: Printing.handle_project_event("slicer", params, socket)

  defp handle_project_event("print_source", params, socket),
    do: Printing.handle_project_event("print_source", params, socket)

  defp handle_project_event("export_open", params, socket),
    do: Printing.handle_project_event("export_open", params, socket)

  defp handle_project_event("export_unsliced", params, socket),
    do: Printing.handle_project_event("export_unsliced", params, socket)

  defp handle_project_event("plates_pick", params, socket),
    do: Printing.handle_project_event("plates_pick", params, socket)

  defp handle_project_event("plates_place", params, socket),
    do: Printing.handle_project_event("plates_place", params, socket)

  defp handle_project_event("plates_arrange", params, socket),
    do: Printing.handle_project_event("plates_arrange", params, socket)

  defp handle_project_event("plates_undo", params, socket),
    do: Printing.handle_project_event("plates_undo", params, socket)

  defp handle_project_event("plates_retry", params, socket),
    do: Printing.handle_project_event("plates_retry", params, socket)

  defp handle_project_event("plates_printer", params, socket),
    do: Printing.handle_project_event("plates_printer", params, socket)

  defp handle_project_event("plates_dismiss", params, socket),
    do: Printing.handle_project_event("plates_dismiss", params, socket)

  defp handle_project_event("laser_open", params, socket),
    do: Printing.handle_project_event("laser_open", params, socket)

  defp handle_project_event("validate_media", params, socket),
    do: Media.handle_project_event("validate_media", params, socket)

  defp handle_project_event("upload_media", params, socket),
    do: Media.handle_project_event("upload_media", params, socket)

  defp handle_project_event("rescale", params, socket),
    do: Media.handle_project_event("rescale", params, socket)

  defp handle_project_event("cancel_upload", params, socket),
    do: Media.handle_project_event("cancel_upload", params, socket)

  defp handle_project_event("trace_show", params, socket),
    do: Media.handle_project_event("trace_show", params, socket)

  defp handle_project_event("trace_pick_photo", params, socket),
    do: Media.handle_project_event("trace_pick_photo", params, socket)

  defp handle_project_event("trace_remove_photo", params, socket),
    do: Media.handle_project_event("trace_remove_photo", params, socket)

  defp handle_project_event("trace_picks", params, socket),
    do: Media.handle_project_event("trace_picks", params, socket)

  defp handle_project_event("trace_add", params, socket),
    do: Media.handle_project_event("trace_add", params, socket)

  defp handle_project_event("viewer:snapshot", params, socket),
    do: Media.handle_project_event("viewer:snapshot", params, socket)

  defp handle_project_event("viewer:selection", params, socket),
    do: Media.handle_project_event("viewer:selection", params, socket)

  defp handle_project_event("remove_snapshot", params, socket),
    do: Media.handle_project_event("remove_snapshot", params, socket)

  defp handle_project_event("media_file_use", params, socket),
    do: Media.handle_project_event("media_file_use", params, socket)

  defp handle_project_event("media_file_remove", params, socket),
    do: Media.handle_project_event("media_file_remove", params, socket)

  defp handle_project_event("plugin_open", params, socket),
    do: Plugins.handle_project_event("plugin_open", params, socket)

  defp handle_project_event("plugin_details", params, socket),
    do: Plugins.handle_project_event("plugin_details", params, socket)

  defp handle_project_event("plugin_pick", params, socket),
    do: Plugins.handle_project_event("plugin_pick", params, socket)

  defp handle_project_event("plugin_confirm", params, socket),
    do: Plugins.handle_project_event("plugin_confirm", params, socket)

  defp handle_project_event("plugin_rerun", params, socket),
    do: Plugins.handle_project_event("plugin_rerun", params, socket)

  defp handle_project_event("plugin_revert", params, socket),
    do: Plugins.handle_project_event("plugin_revert", params, socket)

  defp handle_project_event("plugin_example", params, socket),
    do: Plugins.handle_project_event("plugin_example", params, socket)

  defp handle_project_event("plugin_cancel", params, socket),
    do: Plugins.handle_project_event("plugin_cancel", params, socket)

  defp handle_project_event("texture_open", params, socket),
    do: ToolPanels.handle_project_event("texture_open", params, socket)

  defp handle_project_event("texture_close", params, socket),
    do: ToolPanels.handle_project_event("texture_close", params, socket)

  defp handle_project_event("texture_form", params, socket),
    do: ToolPanels.handle_project_event("texture_form", params, socket)

  defp handle_project_event("texture_pick", params, socket),
    do: ToolPanels.handle_project_event("texture_pick", params, socket)

  defp handle_project_event("texture_pick_image", params, socket),
    do: ToolPanels.handle_project_event("texture_pick_image", params, socket)

  defp handle_project_event("texture_remove_image", params, socket),
    do: ToolPanels.handle_project_event("texture_remove_image", params, socket)

  defp handle_project_event("texture_category", params, socket),
    do: ToolPanels.handle_project_event("texture_category", params, socket)

  defp handle_project_event("texture_tool", params, socket),
    do: ToolPanels.handle_project_event("texture_tool", params, socket)

  defp handle_project_event("texture_erase", params, socket),
    do: ToolPanels.handle_project_event("texture_erase", params, socket)

  defp handle_project_event("texture_paint", params, socket),
    do: ToolPanels.handle_project_event("texture_paint", params, socket)

  defp handle_project_event("texture_rules_clear", params, socket),
    do: ToolPanels.handle_project_event("texture_rules_clear", params, socket)

  defp handle_project_event("viewer:texture_paint", params, socket),
    do: ToolPanels.handle_project_event("viewer:texture_paint", params, socket)

  defp handle_project_event("texture_apply", params, socket),
    do: ToolPanels.handle_project_event("texture_apply", params, socket)

  defp handle_project_event("color_open", params, socket),
    do: ToolPanels.handle_project_event("color_open", params, socket)

  defp handle_project_event("color_close", params, socket),
    do: ToolPanels.handle_project_event("color_close", params, socket)

  defp handle_project_event("color_pick", params, socket),
    do: ToolPanels.handle_project_event("color_pick", params, socket)

  defp handle_project_event("color_page", params, socket),
    do: ToolPanels.handle_project_event("color_page", params, socket)

  defp handle_project_event("color_recolor", params, socket),
    do: ToolPanels.handle_project_event("color_recolor", params, socket)

  defp handle_project_event("color_tab", params, socket),
    do: ToolPanels.handle_project_event("color_tab", params, socket)

  defp handle_project_event("color_search", params, socket),
    do: ToolPanels.handle_project_event("color_search", params, socket)

  defp handle_project_event("color_hex", params, socket),
    do: ToolPanels.handle_project_event("color_hex", params, socket)

  defp handle_project_event("color_show", params, socket),
    do: ToolPanels.handle_project_event("color_show", params, socket)

  defp handle_project_event("color_clear", params, socket),
    do: ToolPanels.handle_project_event("color_clear", params, socket)

  defp handle_project_event("color_simplify_form", params, socket),
    do: ToolPanels.handle_project_event("color_simplify_form", params, socket)

  defp handle_project_event("color_clean_specks", params, socket),
    do: ToolPanels.handle_project_event("color_clean_specks", params, socket)

  defp handle_project_event("color_simplify", params, socket),
    do: ToolPanels.handle_project_event("color_simplify", params, socket)

  defp handle_project_event("viewer:color_strokes", params, socket),
    do: ToolPanels.handle_project_event("viewer:color_strokes", params, socket)

  defp handle_project_event("color_apply", params, socket),
    do: ToolPanels.handle_project_event("color_apply", params, socket)

  defp handle_project_event("curve_split_open", params, socket),
    do: ToolPanels.handle_project_event("curve_split_open", params, socket)

  defp handle_project_event("curve_split_close", params, socket),
    do: ToolPanels.handle_project_event("curve_split_close", params, socket)

  defp handle_project_event("curve_split_inspection", params, socket),
    do: ToolPanels.handle_project_event("curve_split_inspection", params, socket)

  defp handle_project_event("curve_split_inspection_loaded", params, socket),
    do: ToolPanels.handle_project_event("curve_split_inspection_loaded", params, socket)

  defp handle_project_event("curve_split_inspection_accept", params, socket),
    do: ToolPanels.handle_project_event("curve_split_inspection_accept", params, socket)

  defp handle_project_event("curve_split_exterior_off", params, socket),
    do: ToolPanels.handle_project_event("curve_split_exterior_off", params, socket)

  defp handle_project_event("curve_split_back", params, socket),
    do: ToolPanels.handle_project_event("curve_split_back", params, socket)

  defp handle_project_event("curve_split_form", params, socket),
    do: ToolPanels.handle_project_event("curve_split_form", params, socket)

  defp handle_project_event("curve_split_reset", params, socket),
    do: ToolPanels.handle_project_event("curve_split_reset", params, socket)

  defp handle_project_event("curve_split_command", params, socket),
    do: ToolPanels.handle_project_event("curve_split_command", params, socket)

  defp handle_project_event("curve_split_continue", params, socket),
    do: ToolPanels.handle_project_event("curve_split_continue", params, socket)

  defp handle_project_event("curve_split_cancel", params, socket),
    do: ToolPanels.handle_project_event("curve_split_cancel", params, socket)

  defp handle_project_event("curve_split_apply", params, socket),
    do: ToolPanels.handle_project_event("curve_split_apply", params, socket)

  defp handle_project_event("viewer:curve_split_mark", params, socket),
    do: ToolPanels.handle_project_event("viewer:curve_split_mark", params, socket)

  defp handle_project_event("viewer:curve_split_flip", params, socket),
    do: ToolPanels.handle_project_event("viewer:curve_split_flip", params, socket)

  @impl Phoenix.LiveView
  def handle_info({:chat, %{"kind" => "screening_released", "decision" => _}} = message, socket),
    do: Conversation.info(message, socket)

  def handle_info({:chat, %{"kind" => "screening"}} = message, socket),
    do: Conversation.info(message, socket)

  def handle_info({:runner_wakeup, "gateway_screening"} = message, socket),
    do: Conversation.info(message, socket)

  def handle_info({:chat, %{"kind" => "pad_comment"}} = message, socket),
    do: Conversation.info(message, socket)

  def handle_info({:chat, %{"kind" => "pad_comment_state"}} = message, socket),
    do: Conversation.info(message, socket)

  def handle_info({:round, _} = message, socket), do: Comparison.info(message, socket)

  def handle_info({:compare_setup, _, _} = message, socket), do: Comparison.info(message, socket)

  def handle_info({:proposal_round, _, _} = message, socket), do: Comparison.info(message, socket)

  def handle_info({:studio_cues, _, _} = message, socket), do: Cues.info(message, socket)

  def handle_info({:studio_cues_closed, _} = message, socket), do: Cues.info(message, socket)

  def handle_info(:comparison_tick = message, socket), do: Comparison.info(message, socket)

  def handle_info({:chat, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:chat_draft, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:chat_delta, :reset} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:agent_activity, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:agent_queue, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:thinking_due, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:chat_delta, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info(:flush_chat_draft = message, socket), do: Conversation.info(message, socket)

  def handle_info({:agent, :idle} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:agent, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:sync_url, _} = message, socket), do: Shared.info(message, socket)

  def handle_info({:viewer, :scene, _} = message, socket), do: Editing.info(message, socket)

  def handle_info({:area, :working, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:rendering, :started} = message, socket), do: Editing.info(message, socket)

  def handle_info({:printability, :updated} = message, socket),
    do: Checks.info(message, socket)

  def handle_info({:area, :rendering, id} = message, %{assigns: %{area: %{id: id}}} = socket),
    do: Feeds.info(message, socket)

  def handle_info({:area, :rendering, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:area, :rendered, id} = message, %{assigns: %{area: %{id: id}}} = socket),
    do: Feeds.info(message, socket)

  def handle_info({:area, :rendered, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info(
        {:area, :render_error, id, _} = message,
        %{assigns: %{area: %{id: id}}} = socket
      ),
      do: Feeds.info(message, socket)

  def handle_info({:area, :render_error, _, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:area, :updated, _, :pull} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:area, :updated, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:area, :copied, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:areas, :changed} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:area_follow_due, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info(:area_follow_due = message, %{assigns: %{area_follow_due: false}} = socket),
    do: Feeds.info(message, socket)

  def handle_info(:area_follow_due = message, socket), do: Feeds.info(message, socket)

  def handle_info({:print_job_started, _source, _id} = message, socket),
    do: Printing.info(message, socket)

  def handle_info({:plates, :changed} = message, socket), do: Printing.info(message, socket)

  def handle_info({:viewer, :model, _} = message, socket), do: Editing.info(message, socket)

  def handle_info({:viewer, :ref, _} = message, socket), do: Editing.info(message, socket)

  def handle_info({:render_error, _} = message, socket), do: Editing.info(message, socket)

  def handle_info({:job, _} = message, socket), do: Editing.info(message, socket)

  def handle_info({:job_dismissed, _} = message, socket), do: Editing.info(message, socket)

  def handle_info({:codex_probe, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:catalog_updated, _} = message, socket), do: Conversation.info(message, socket)

  def handle_info({:agent_running_choice, _} = message, socket),
    do: Conversation.info(message, socket)

  def handle_info({:project, :agent_changed} = message, socket),
    do: Conversation.info(message, socket)

  def handle_info({:project, :changed} = message, socket), do: Editing.info(message, socket)

  def handle_info({:project, :renamed} = message, socket), do: Editing.info(message, socket)

  def handle_info({:trace, {:ok, _}} = message, socket), do: Media.info(message, socket)

  def handle_info({:trace, {:error, _}} = message, socket), do: Media.info(message, socket)

  def handle_info({:history, :changed} = message, socket), do: Editing.info(message, socket)

  def handle_info({:toast_expired, _} = message, socket), do: Shared.info(message, socket)

  def handle_info({:show_user, _, _, _} = message, socket), do: Feeds.info(message, socket)

  def handle_info({:mechanics, _} = message, socket), do: Checks.info(message, socket)

  def handle_info({:guide, _} = message, socket), do: Checks.info(message, socket)

  def handle_info(
        {:cut_plan_checked, check, _} = message,
        %{assigns: %{cut_check: check}} = socket
      )
      when check != nil, do: ToolPanels.info(message, socket)

  def handle_info(
        {:cut_plan_revoked, handle} = message,
        %{assigns: %{cut_inspection: handle}} = socket
      )
      when handle != nil, do: ToolPanels.info(message, socket)

  def handle_info(
        {:DOWN, ref, :process, _, _} = message,
        %{assigns: %{cut_owner_monitor: ref}} = socket
      )
      when ref != nil, do: ToolPanels.info(message, socket)

  def handle_info(:held_stalled = message, socket), do: HeldRequest.info(message, socket)

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:card, _result, socket), do: {:noreply, socket}

  def handle_async(:render = message, result, socket),
    do: Editing.async(message, result, socket)

  def handle_async(:comparison_start = message, {:ok, {:ok, _}} = result, socket),
    do: Comparison.async(message, result, socket)

  def handle_async(:comparison_start = message, {:ok, {:error, _}} = result, socket),
    do: Comparison.async(message, result, socket)

  def handle_async(:comparison_start = message, {:exit, _} = result, socket),
    do: Comparison.async(message, result, socket)

  def handle_async({:compare_answer, _} = message, result, socket),
    do: Comparison.async(message, result, socket)

  def handle_async({:area_render, _} = message, result, socket),
    do: Feeds.async(message, result, socket)

  def handle_async(:fit = message, result, socket), do: Checks.async(message, result, socket)

  def handle_async(:checks_load = message, result, socket),
    do: Checks.async(message, result, socket)

  def handle_async({:restore, _, _} = message, result, socket),
    do: Editing.async(message, result, socket)

  def handle_async({:restore, _} = message, result, socket),
    do: Editing.async(message, result, socket)

  def handle_async({:boolean_op, _} = message, result, socket),
    do: Editing.async(message, result, socket)

  def handle_async({:cad_plugin, _} = message, result, socket),
    do: Editing.async(message, result, socket)

  def handle_async({:plugin, _} = message, result, socket),
    do: Plugins.async(message, result, socket)

  def handle_async(:texture = message, result, socket),
    do: ToolPanels.async(message, result, socket)

  def handle_async(:color = message, result, socket),
    do: ToolPanels.async(message, result, socket)

  def handle_async({:curve_split_preview, _} = message, result, socket),
    do: ToolPanels.async(message, result, socket)

  def handle_async(:curve_split = message, result, socket),
    do: ToolPanels.async(message, result, socket)

  def handle_async(:fit_claim = message, result, %{assigns: %{fit_claim: _}} = socket),
    do: Checks.async(message, result, socket)

  def handle_async(:mats = message, {:ok, _} = result, socket),
    do: Media.async(message, result, socket)

  def handle_async(:mats = message, {:exit, _} = result, socket),
    do: Media.async(message, result, socket)

  def handle_async({:printability, _} = message, result, socket),
    do: Checks.async(message, result, socket)

  @doc false
  def hosted_refused, do: @hosted_refused

  defp hosted_refused?(event), do: event in @hosted_refused and Clay.Hosted.enabled?()

  # First of the hooks, so nothing saves a version or checks the allowance first.
  # Opening a project reads its card again, off the mount, so an edit made
  # outside Clay since its last render or turn shows on the projects page.
  defp refresh_card(socket, project) do
    if connected?(socket),
      do: start_async(socket, :card, fn -> Projects.refresh_card(project) end),
      else: socket
  end

  defp hosted_event(event, params, socket) do
    if hosted_refused?(event),
      do: {:halt, refuse_hosted(socket, event, params)},
      else: {:cont, socket}
  end

  def refuse_hosted(socket, "pad_comment", params) do
    error = Conversation.pad_comment_error(:unavailable)

    socket
    |> assign(
      pad_comment_form:
        to_form(%{"text" => Conversation.pad_comment_text(params, socket)}, as: :comment),
      pad_comment_error: error
    )
    |> refuse_hosted("pad_comment")
    |> put_flash(:error, error)
  end

  def refuse_hosted(socket, event, _params), do: refuse_hosted(socket, event)

  # The viewer already shows a drag; the mirrored manifest puts the object back.
  def refuse_hosted(socket, event) do
    socket = put_flash(socket, :info, ChatOnly.hint())

    if event in ~w(viewer:moved viewer:resized viewer:snap_face) and socket.assigns.manifest,
      do: push_event(socket, "viewer:scene", socket.assigns.manifest),
      else: socket
  end

  @doc false
  def area_allowed, do: @area_allowed

  def area_event(event, _params, %{assigns: %{proposal_origin: origin}} = socket)
      when not is_nil(origin) do
    if event in @area_allowed or event in @allowance_read_events or event == "select" do
      {:cont, socket}
    else
      socket = put_flash(socket, :info, "This proposal is read-only")

      socket =
        if event in ~w(viewer:moved viewer:resized viewer:snap_face),
          do: push_event(socket, "viewer:scene", socket.assigns.manifest),
          else: socket

      {:halt, socket}
    end
  end

  def area_event(event, _params, %{assigns: %{area: nil, print_view: nil}} = socket)
      when event in @area_main_edits,
      do: {:cont, Feeds.area_by_hand(socket)}

  def area_event(_event, _params, %{assigns: %{area: nil, print_view: nil}} = socket),
    do: {:cont, socket}

  def area_event("viewer:selected", _params, socket), do: {:halt, socket}

  def area_event(event, _params, %{assigns: %{tab: "print", print_view: "main"}} = socket)
      when event in ~w(plates_printer slicer),
      do: {:cont, socket}

  def area_event("tab", %{"tab" => tab}, socket) when tab in ~w(chat objects area tune checks),
    do: {:cont, socket}

  def area_event(
        "slicer",
        _params,
        %{assigns: %{tab: "print", export: %{"scope" => "draft"}}} = socket
      ),
      do: {:cont, socket}

  def area_event(event, _params, socket) when event in @area_allowed, do: {:cont, socket}

  def area_event(event, _params, socket), do: {:halt, refuse_area(socket, event)}

  def refuse_area(socket, event) do
    socket = put_flash(socket, :info, "Edit in Main")

    cond do
      event not in ~w(viewer:moved viewer:resized viewer:snap_face) ->
        socket

      socket.assigns.print_view != nil ->
        Printing.restore_view(socket)

      true ->
        push_event(
          socket,
          "viewer:scene",
          Feeds.area_manifest(socket.assigns.project, socket.assigns.area)
        )
    end
  end

  # Comments check allowance in Agent.comment/3 and keep their own form on errors.
  defp allowance_event("pad_comment", _params, socket), do: {:cont, socket}

  defp allowance_event(event, _params, %{assigns: %{allowance_stale: true}} = socket)
       when event in @allowance_read_events do
    state = Clay.Allowance.snapshot(socket.assigns.current_scope)
    {:cont, assign(socket, allowance: state, allowance_stale: false, allowance_confirmed: false)}
  end

  # Read-only UI navigation and viewer events never spend credits or mutate the project.
  defp allowance_event(event, _params, socket) when event in @allowance_read_events,
    do: {:cont, assign(socket, allowance_confirmed: false)}

  defp allowance_event(event, params, socket) do
    case check_allowance(event, params, socket) do
      {:halt, socket} when event == "send" ->
        {:halt, push_event(socket, "composer:not_sent", %{})}

      result ->
        result
    end
  end

  defp check_allowance(event, params, socket) do
    state = Clay.Allowance.snapshot(socket.assigns.current_scope)

    socket =
      case Projects.get(socket.assigns.project.id) do
        {:ok, fresh} ->
          socket
          |> Shared.put_project(fresh)
          |> assign(allowance: state, allowance_pause: fresh.allowance_pause)

        _ ->
          assign(socket,
            allowance: state,
            allowance_pause: socket.assigns.project.allowance_pause
          )
      end

    project = socket.assigns.project
    estimate = Clay.Allowance.estimate(project)
    agent_request? = allowance_agent_request?(event, params)

    cond do
      # A refused drag on the plates puts the part back where it was.
      state.read_only? and event not in @allowance_read_events ->
        socket = put_flash(socket, :error, Conversation.decline_error(:read_only))

        {:halt,
         if(String.starts_with?(event, "plates_"), do: Printing.push_plates(socket), else: socket)}

      agent_request? and project.allowance_pause ->
        {:halt, socket}

      # Clay Local: without a ChatGPT sign-in the turn can't start, so the message stays here.
      agent_request? and chatgpt_sign_in_required?() ->
        socket =
          if event == "send",
            do: assign(socket, composer: to_form(%{"text" => params["text"] || ""})),
            else: socket

        {:halt, put_flash(socket, :error, chatgpt_sign_in_error())}

      agent_request? and state.managed? and
          Decimal.compare(state.balance, 0) != :gt ->
        {:halt, put_flash(socket, :error, Conversation.decline_error(:insufficient_credits))}

      agent_request? and state.managed? and !socket.assigns.allowance_confirmed and
          Clay.Allowance.confirmation?(estimate) ->
        socket =
          if event == "send",
            do: assign(socket, composer: to_form(%{"text" => params["text"] || ""})),
            else: socket

        {:halt, assign(socket, allowance_estimate: estimate, allowance_pending: {event, params})}

      true ->
        {:cont, assign(socket, allowance_confirmed: false)}
    end
  end

  defp allowance_agent_request?("upload_media", params),
    do: params["build"] == "true" and params["agent"] == "true"

  defp allowance_agent_request?(event, _params), do: event in @allowance_agent_events

  def chatgpt_sign_in_required?,
    do: match?(%{available?: true, signed_in?: false}, Clay.ChatGPT.status())

  def chatgpt_sign_in_error,
    do: "Sign in with ChatGPT on the Usage page to start a turn."

  defp pause_edits(event, params, socket) when event in @edits do
    socket = Editing.load_scene(socket)

    if socket.assigns.scene_error,
      do: {:halt, refuse_edit(socket, event)},
      else: {:cont, save_before_edits(event, params, socket)}
  end

  defp pause_edits(_event, _params, socket), do: {:cont, socket}

  # One clean undo checkpoint per direct gesture; rapid inspector typing on the same
  # field coalesces within 2 seconds so typing a number creates one undo step.
  defp save_before_edits(event, _params, socket) when event in @self_checkpointed_edits,
    do: assign(socket, last_edit_key: nil)

  defp save_before_edits(event, params, socket) do
    now = System.monotonic_time(:millisecond)
    last = socket.assigns.edits_saved_at

    key =
      case event do
        "object_change" -> {:object_change, params["object_id"], params["_target"]}
        "param" -> {:param, socket.assigns.tune_id, params["_target"]}
        _ -> nil
      end

    if (key != nil and key == socket.assigns.last_edit_key and last) &&
         now - last < @edit_coalesce_ms do
      socket
    else
      clock = Calendar.strftime(ClayWeb.LocalTime.now(socket.assigns.tz_offset), "%H:%M")
      label = "Before edits (#{clock})"

      socket =
        case History.checkpoint(socket.assigns.project, label, "user") do
          {:ok, %{"n" => n}} -> Editing.push_undo(socket, n, label)
          _ -> socket
        end

      assign(socket, edits_saved_at: now, last_edit_key: key)
    end
  end

  defp refuse_edit(socket, event) do
    socket =
      put_flash(
        socket,
        :error,
        "Edits are paused until .clay/scene.json loads again. The Objects tab has the details."
      )

    # The viewer already shows the drag; the last manifest puts the object back.
    if event in ~w(viewer:moved viewer:resized viewer:snap_face) and socket.assigns.manifest,
      do: push_event(socket, "viewer:scene", socket.assigns.manifest),
      else: socket
  end

  def confirm_area_allowance(event, params, socket) do
    case allowance_event(event, params, socket) do
      {:cont, socket} -> handle_project_event(event, params, socket)
      {:halt, socket} -> {:noreply, socket}
    end
  end

  # ---- render --------------------------------------------------------------

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <ProjectShell.frame id="project">
        <Stage.stage
          fit_running={@fit == :running}
          selected={@selected}
          scene_url={@scene_url}
          model_url={@model_url}
          ref_url={@ref_url}
          area={@area}
          print_view={@print_view}
          rendering={@rendering}
          undrawn={@undrawn}
          objects={@objects}
          codex_catalog_revision={@codex_catalog_revision}
          agent_choice_data={@agent_choice_data}
          running_choice={@running_choice}
          agent_switch_pending={@agent_switch_pending}
          project={@project}
          scene_error={@scene_error}
          agent={@agent}
          agent_since={@agent_since}
          jobs={@jobs}
          open_question={@open_question}
          starter={@starter}
          part_files={@part_files}
          laser?={@laser?}
          scene={@scene}
          allowance_managed={@allowance_managed}
          areas={@areas}
          area_agent={@area_agent}
          area_turn={@area_turn}
          comparison={@comparison}
          comparison_outcomes={@comparison_outcomes}
          comparison_stage={@comparison_stage}
          comparison_cards={@comparison_cards}
          comparison_main_moved={@comparison_main.moved?}
          comparison_repick={@comparison_repick}
          comparison_undone={@comparison_undone}
          compare_setup={@compare_setup}
          proposal_origin={@proposal_origin}
          tab={@tab}
          texture={@texture}
          coloring={@coloring}
          curve_split={@curve_split}
          render_error={@render_error}
          can_undo={@undo_stack != []}
          can_redo={@redo_stack != []}
          restoring={@restoring != nil}
          stage_printer={@stage_printer}
          stage_printers={@stage_printers}
        />

        <.sheet
          id="project-sheet"
          show
          modal={false}
          placement={:panel}
          detents={[:peek, :medium, :large]}
          detent={:medium}
          label={@project.title}
          class="shell-sheet"
          body_class="shell-sheet-body"
        >
          <:header>
            <%!-- Guide mode, Print mode and the tool panels bring their own title bar with Done or Close. --%>
            <div
              :if={!@texture and !@coloring and !@curve_split and @tab not in ["assemble", "print"]}
              class="shell-tabs"
            >
              <.icon_button
                id="collapse-conversation"
                label="Collapse conversation"
                icon="hero-chevron-right-mini"
                class="shell-collapse"
                phx-click={JS.dispatch("clay:collapse")}
              />
              <Parts.tabs
                area={@area}
                tab={@tab}
                objects={@objects}
                selected={@selected}
                scene_error={@scene_error}
                snapshots={@snapshots}
                open_question={@open_question}
              />
            </div>
          </:header>
          <Parts.tools
            texture={@texture}
            scene={@scene}
            texture_image_upload={@uploads.texture_image}
            jobs={@jobs}
            project={@project}
            coloring={@coloring}
            curve_split={@curve_split}
          />
          <%!-- The tabs stay in the page under a tool panel, so the chat keeps its log. --%>
          <div class={[
            "flex-1 min-h-0 flex flex-col",
            (@texture || @coloring || @curve_split) && "hidden"
          ]}>
            <div
              :if={@area && !Map.has_key?(@area, :proposal)}
              id="draft-mode-banner"
              class="mx-3 mb-2 px-3 py-2 rounded-card bg-tint-soft text-on-tint-soft flex items-center justify-between gap-2 text-footnote"
              role="status"
            >
              <span class="min-w-0 truncate">
                Viewing draft: <strong>{@area.name}</strong> (read-only)
              </span>
              <.button
                id="draft-switch-main"
                variant="filled"
                size="sm"
                phx-click="area_pick"
                phx-value-area="main"
                class="shrink-0"
              >
                Switch to Main to edit
              </.button>
            </div>
            <Talk.panel
              jobs={Stage.entry_jobs(@jobs, @tab, @texture, @coloring, @curve_split)}
              rendering={@rendering}
              choice_data={@agent_choice_data}
              running_choice={@running_choice}
              agent_switch_pending={@agent_switch_pending}
              tab={@tab}
              comparison={@comparison}
              proposal_origin={@proposal_origin}
              comparison_cards={@comparison_cards}
              comparison_main={@comparison_main}
              comparison_repick={@comparison_repick}
              comparison_eval_form={@comparison_eval_form}
              comparison_eval_error={@comparison_eval_error}
              comparison_eval_saved={@comparison_eval_saved}
              comparison_undone={@comparison_undone}
              chat={@streams.chat}
              project={@project}
              compare_images={@compare_images}
              compare_files={@compare_files}
              starter={@starter}
              objects={@objects}
              selected={@selected}
              bboxes={@bboxes}
              area={@area}
              areas={@areas}
              agent={@agent}
              draft={@draft}
              turn={@turn}
              activity={@activity}
              thinking_since={@thinking_since}
              last_reply={@last_reply}
              open_question={@open_question}
              template_offer={@template_offer}
              stopped={@stopped}
              render_error={@render_error}
              composer={@composer}
              held={@held}
              attach_upload={@uploads.attach}
              snapshots={@snapshots}
              media={@media}
              ref_url={@ref_url}
              params={@params}
              allowance={@allowance}
              allowance_managed={@allowance_managed}
              allowance_pause={@allowance_pause}
              allowance_estimate={@allowance_estimate}
              pending_queue={@pending_queue}
              editing_queued_id={@editing_queued_id}
              edit_queued_form={@edit_queued_form}
            />
            <Parts.panel
              tab={@tab}
              proposal_origin={@proposal_origin}
              objects={@objects}
              scene_error={@scene_error}
              selected={@selected}
              selected_ids={@selected_ids}
              outliner_multi={@outliner_multi}
              boolean_busy={@boolean_busy}
              anchors={@anchors}
              bboxes={@bboxes}
              library={@library}
              fit={@fit}
              fit_basis={@fit_basis}
              manifest={@manifest}
              fit_focus={@fit_focus}
              fit_pick={@fit_pick}
              printability={@printability}
              project={@project}
              scene={@scene}
              anchor_frames={@anchor_frames}
              fit_claims={@fit_claims}
              issues={@issues}
              gaps={@gaps}
              area={@area}
              tune_objects={@tune_objects}
              tune_id={@tune_id}
              tune_size={@tune_size}
              scad_objects={@scad_objects}
              params={@params}
              media_upload={@uploads.media}
              media={@media}
              media_files={@media_files}
              media_build={@media_build}
              media_agent={@media_agent}
              allowance_estimate={@allowance_estimate}
              ref_url={@ref_url}
              ref_bbox={@ref_bbox}
              trace={@trace}
              jobs={@jobs}
              trace_error={@trace_error}
              parts_round={@parts_round}
            />
            <CheckPanel.panel
              tab={@tab}
              guide={@guide}
              guide_step={@guide_step}
              project={@project}
              jobs={@jobs}
              area={@area}
              objects={@objects}
              manifest={@manifest}
              fit={@fit}
              fit_basis={@fit_basis}
              printability={@printability}
              export={@export}
              loading={@checks_loading}
            />
            <PrintSheet.panel
              tab={@tab}
              plates={@plates}
              plate={@plate}
              jobs={@jobs}
              print_printers={@print_printers}
              print_printer={@print_printer}
              export={@export}
              print_source={@print_source}
              print_sources={@print_sources}
              print_job={@print_job}
              print_arm_job={@print_arm_job}
              print_package={@print_package}
              print_back={@print_back}
              print_read_only={@print_read_only}
              plates_undo={@plates_undo}
              plates_dismissed={@plates_dismissed}
              objects={@objects}
              current_scope={@current_scope}
              project={@project}
              scene={@scene}
            />
          </div>
        </.sheet>

        <Overlays.sheets
          tz_offset={@tz_offset}
          render_error={@render_error}
          pad={@pad}
          pad_items={@streams.pad_items}
          pad_comment_form={@pad_comment_form}
          pad_comment_status={@pad_comment_status}
          pad_comment_error={@pad_comment_error}
          allowance={@allowance}
          project={@project}
          objects={@objects}
          sheet={@sheet}
          add_mode={@add_mode}
          add_shape={@add_shape}
          library={@library}
          library_query={@library_query}
          library_pick={@library_pick}
          templates={@templates}
          template_pick={@template_pick}
          anchors={@anchors}
          selected={@selected}
          object_mesh_upload={@uploads.object_mesh}
          trace_open={@trace_open}
          trace_upload={@uploads.trace}
          mats={@mats}
          jobs={@jobs}
          trace_error={@trace_error}
          trace={@trace}
          trace_picks={@trace_picks}
          trace_queue={@trace_queue}
          trace_active={@trace_active}
          fit_claim={@fit_claim}
          fit_photo_upload={@uploads.fit_photo}
          current_scope={@current_scope}
          laser={@laser}
          history={@history}
          history_has_more={@history_has_more}
          history_pick={@history_pick}
          history_confirm={@history_confirm}
          restoring={@restoring}
          plugin_data={@plugin_data}
          scene={@scene}
          plugin_pick={@plugin_pick}
          plugin_confirm={@plugin_confirm}
          compare_form={@compare_form}
          compare_starting={@compare_starting}
          agent={@agent}
          compare_options={@compare_options}
          compare_lineup={@compare_lineup}
          compare_images={@compare_images}
          compare_files={@compare_files}
          snapshots={@snapshots}
          attach_upload={@uploads.attach}
          compare_error={@compare_error}
          comparison_pick={@comparison_pick}
          comparison={@comparison}
          comparison_busy={@comparison_busy}
          comparison_end={@comparison_end}
          comparison_end_ready={@comparison_end_ready}
          comparison_outcomes={@comparison_outcomes}
          comparison_undone={@comparison_undone}
          proposal_origin={@proposal_origin}
          toast={@toast}
          area={@area}
          tab={@tab}
        />
      </ProjectShell.frame>
    </Layouts.app>
    """
  end
end
