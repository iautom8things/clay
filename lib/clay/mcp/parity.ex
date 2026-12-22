defmodule Clay.MCP.Parity do
  @moduledoc """
  What the agent uses to do what each UI event does. Every event the app
  handles (`phx-*` bindings, `JS.push`, hook `pushEvent`s) has a row: the MCP
  tools that do the same, or `{:user_only, reason}` when only the person at the
  screen should do it. `test/clay/mcp_parity_test.exs` fails on a UI event
  without a row and on a row naming a tool that doesn't exist, so a new button
  gets its tool (or its reason) in the same change.

  Compare is the person's: every `compare_*` event is `:user_only`. The agent
  reads rounds with `list_comparisons` and never starts, stops or takes one.
  """

  @table %{
    "studio_ack" =>
      {:user_only, "acknowledges the page the browser applied from its authorized cue feed"},
    "studio_resume" => {:user_only, "resumes the browser cue cursor without starting work"},
    "policy" => {:user_only, "only the operator may change screening enforcement"},
    "release" =>
      {:user_only,
       "only the person may resume their camera or the operator release a screening decision"},
    "screening_review" =>
      {:user_only, "the person disputes a screening decision about their own request"},
    "refresh" => {:user_only, "reloads the user's queue, allowance or Antigravity models"},
    "install" => {:user_only, "the Clay Local owner installs Antigravity"},
    "google" => {:user_only, "the Clay Local owner signs into Google"},
    "api_key" => {:user_only, "the Clay Local owner supplies their Gemini API key"},
    "use_cli" => {:user_only, "the Clay Local owner chooses their cached agy login"},
    "use_registry" => {:user_only, "the Clay Local owner chooses a separate Antigravity profile"},
    "sign_out" => {:user_only, "the Clay Local owner disconnects Antigravity"},
    "remove" => {:user_only, "the Clay Local owner removes the installed Antigravity runtime"},
    "cancel" => {:user_only, "the Clay Local owner cancels Antigravity sign-in"},
    "allowance_continue" => {:user_only, "the account owner approves another bounded turn"},
    "allowance_confirm" => {:user_only, "the account owner accepts the pre-run estimate"},
    "allowance_cancel" => {:user_only, "keeps the user's draft without starting a turn"},
    "choose_offer" => {:user_only, "the account owner selects a paid offer"},
    "fit_claim_open" =>
      {:user_only, "a fit claim is the user's word, with a photo, that a printed part didn't fit"},
    "fit_claim_pick_photo" =>
      {:user_only, "chooses which uploaded photo to inspect for the user's fit claim"},
    "fit_claim_remove_photo" =>
      {:user_only, "removes an uploaded photo from the user's fit claim queue"},
    "fit_claim_describe" => {:user_only, "starts the user's own description of what didn't fit"},
    "cancel_offer" => {:user_only, "cancels the account owner's checkout selection"},
    "open_trial" => {:user_only, "the account owner starts a card check for a trial"},
    "close_trial" => {:user_only, "closes the account owner's trial card check"},
    "byo_disconnect" => {:user_only, "the account owner removes their own OpenRouter key"},
    "chatgpt_sign_out" => {:user_only, "the Clay Local owner signs their own ChatGPT plan out"},
    "label" => {:user_only, "records the operator judgment on a screening decision"},
    "fit_change" => {:user_only, "updates the fit form's printer and material choices"},
    "fit_photo_pick" =>
      {:user_only, "chooses which uploaded photo to inspect on the fit calibration page"},
    "fit_photo_remove" =>
      {:user_only, "removes an uploaded photo from the fit calibration queue"},
    "fit_save" => ["plugin_run"],
    "account_register" => {:user_only, "creates the user's account and personal tenant"},
    "account_login" => {:user_only, "sends a sign-in link to the user's email"},
    "account_confirm" => {:user_only, "confirms email ownership and creates a user session"},
    "account_validate" => {:user_only, "validates the user's email form"},
    "account_again" => {:user_only, "returns to the email form"},
    "compare_request" => {:user_only, "the person starts a comparison from their own request"},
    "compare_close" => {:user_only, "closes the unsent comparison sheet"},
    "compare_change" => {:user_only, "chooses the comparison request and lineup"},
    "compare_add" => {:user_only, "adds an agent to the comparison lineup"},
    "compare_remove" => {:user_only, "removes an agent from the comparison lineup"},
    "compare_start" => {:user_only, "asks the chosen agents to work independently"},
    "compare_repick" =>
      {:user_only, "the person reopens a saved comparison to choose a different proposal"},
    "compare_open" => {:user_only, "opens a saved comparison"},
    "compare_board_close" => {:user_only, "returns from the comparison board to chat"},
    "compare_stop" => {:user_only, "stops all agents in the person's comparison"},
    "compare_end" => {:user_only, "ends the person's finished comparison without a pick"},
    "compare_pick" =>
      {:user_only, "chooses the person's whole or per-part sources and opens the Take tray"},
    "compare_pick_close" => {:user_only, "closes the verdict confirmation"},
    "compare_confirm" =>
      {:user_only,
       "previews or confirms the person's whole, partial or mixed Take into Main; the agent only reads rounds, with list_comparisons"},
    "compare_replace" =>
      {:user_only,
       "the person confirms that per-part Take may replace Main's version of the parts it names"},
    "compare_origin_pick" => {:user_only, "picks from the proposal's own page"},
    "compare_image_remove" => {:user_only, "removes a photo from an unsent request"},
    "compare_file_remove" => {:user_only, "removes a file from an unsent comparison request"},
    "compare_eval_open" => {:user_only, "opens the person's eval naming form"},
    "compare_eval_close" => {:user_only, "closes the person's eval naming form"},
    "compare_eval_save" =>
      {:user_only, "the person chooses which request and verdict to save as a local eval"},
    # Chat and the agent
    "send" => {:user_only, "the user's own message to the agent"},
    "sandbox_keystroke" =>
      {:user_only, "Typing warms a hosted session before sending a message."},
    "answer" => {:user_only, "answers the agent's ask_user card"},
    "dismiss_question" => {:user_only, "closes the agent's ask_user card without an answer"},
    "quick" => {:user_only, "a canned message to the agent"},
    "stop" => {:user_only, "stops the agent's turn"},
    "queue_edit" =>
      {:user_only, "opens an inline editor for the user's queued follow-up message"},
    "queue_cancel_edit" =>
      {:user_only, "closes the inline editor for the user's queued follow-up message"},
    "queue_save" => {:user_only, "updates the text of the user's queued follow-up message"},
    "queue_cancel" =>
      {:user_only, "cancels and withdraws the user's queued follow-up message before it runs"},
    "queue_steer" =>
      {:user_only, "sends the user's queued follow-up message into the currently running turn"},
    "queue_send_now" =>
      {:user_only, "interrupts the running turn and sends the user's queued message next"},
    "backend" => {:user_only, "chooses which agent runs"},
    "agent_model" => {:user_only, "the person chooses the model that runs their next turn"},
    "agent_effort" => {:user_only, "the person chooses the effort and spend for their next turn"},
    "agent_switch_next" =>
      {:user_only, "the person queues an agent or model switch for their next turn"},
    "agent_switch_interrupt" =>
      {:user_only, "the person interrupts the running turn to switch agent or model"},
    "reset_chat" => {:user_only, "starts a fresh agent session"},
    "chat_older" => {:user_only, "pages the conversation on the person's screen"},
    "remove_snapshot" => {:user_only, "takes a view off the user's unsent message"},
    "send_when_attached" =>
      {:user_only, "sends the user's make bar request once its files from their device are up"},
    "held_retry" => {:user_only, "uploads the files of the user's unsent first message again"},
    "held_send" => {:user_only, "sends the user's first message without the files that stalled"},
    "held_missing" =>
      {:user_only, "tells the user that their unsent first message lost its files"},
    "plugin_example" => {:user_only, "puts an example request in the user's composer"},
    "guide_ask" =>
      {:user_only, "hands the check's issues to the agent, who has them from check_assembly"},
    "fit_ask" => {:user_only, "hands the fit issues to the agent, who has them from check_fit"},
    "scene_fix" =>
      {:user_only, "asks the agent to fix scene.json, which it does with its file tools"},
    "scene_reset" =>
      {:user_only,
       "sets a broken scene.json aside; the agent repairs it with its file tools instead"},
    "reserve_founder" =>
      {:user_only, "joins the public interest list with the visitor's email and human check"},
    "create" =>
      {:user_only, "makes a project from the project list; an agent session lives inside one"},
    "set_filter" => {:user_only, "filters the person's project list on the projects page"},
    "archive_project" =>
      {:user_only, "the person archives or unarchives a project on the projects page"},
    "confirm_delete_project" =>
      {:user_only, "opens the person's delete confirmation on the projects page"},
    "cancel_delete_project" =>
      {:user_only, "closes the person's delete confirmation on the projects page"},
    "delete_project" =>
      {:user_only, "the person deletes their own project from the projects page"},
    "make_attach" =>
      {:user_only, "holds files from the user's device in the make bar, before any project"},
    "make_detach" => {:user_only, "takes a file off the user's unsent make bar request"},
    "sketch_template" =>
      {:user_only, "picks a template on the dev-only Sketch spike page, outside any project"},
    "sketch_rendered" =>
      {:user_only, "the Sketch spike page's browser render reporting its timings"},
    "pad_open" => {:user_only, "opens the turn's working pictures"},
    "pad_pick" => {:user_only, "selects a working picture"},
    "pad_view" => {:user_only, "switches the sheet between one draft and all of them"},
    "pad_close" => {:user_only, "closes the drafting area"},
    "pad_comment" => {:user_only, "the person's own picture, note or anchored mesh comment"},

    # Local screen state: menus, sheets, toasts, form fields, dismissals
    "sheet" =>
      {:user_only, "opens or closes a sheet; the agent reads library, templates and history"},
    "toast_close" => {:user_only, "dismisses a toast"},
    "lv:clear-flash" => {:user_only, "dismisses a flash message"},
    "dismiss_job" => {:user_only, "dismisses a failed job's banner"},
    "dismiss_render_error" => {:user_only, "dismisses the render error banner"},
    "fit_close" => {:user_only, "closes the fit card"},
    "add_mode" => {:user_only, "a tab inside the Add sheet"},
    "add_shape" => {:user_only, "a field inside the Add sheet"},
    "library_filter" => {:user_only, "filters the Add sheet's list; library lists it all"},
    "library_pick" => {:user_only, "unfolds a library item in the Add sheet"},
    "template_pick" => {:user_only, "unfolds a template in the Add sheet"},
    "template_use" => {:user_only, "opens the Add sheet on the template the router offered"},
    "template_decline" =>
      {:user_only, "the user sends their request to the agent instead of a template"},
    "history_pick" => {:user_only, "unfolds a version in the History sheet"},
    "history_confirm" => {:user_only, "the History sheet's confirm step"},
    "plugin_open" => {:user_only, "opens the Plugins sheet; plugins_search finds plugins"},
    "plugin_details" =>
      {:user_only, "unfolds a run in the Plugins sheet; scene names what made each object"},
    "plugin_pick" => {:user_only, "unfolds a run in the Plugins sheet"},
    "plugin_confirm" => {:user_only, "the Plugins sheet's confirm step"},
    "plugin_cancel" =>
      {:user_only, "stops a running plugin; the agent's plugin_run ends with its call"},
    "trace_show" => {:user_only, "unfolds the trace card; trace returns the outlines"},
    "trace_pick_photo" =>
      {:user_only, "chooses which uploaded photo to trace on the trace card; trace takes a path"},
    "trace_remove_photo" => {:user_only, "removes an uploaded photo from the trace card queue"},
    "trace_picks" => {:user_only, "ticks outlines on the trace card; add_traced takes picks"},
    "validate_media" => {:user_only, "upload form validation"},
    "cancel_upload" => {:user_only, "cancels a file upload from the user's device"},
    "upload_media" =>
      {:user_only, "uploads files from the user's device; build_reference builds from them"},
    "media_file_use" =>
      {:user_only, "uses an uploaded file from the Media tab as a 3D reference or composer note"},
    "media_file_remove" => {:user_only, "removes an uploaded file from the project's Media tab"},

    # The scene
    "add_library" => ["add_object"],
    "add_primitive" => ["add_object"],
    "add_part" => ["add_object"],
    "add_mesh" => ["add_object"],
    "add_template" => ["new_part"],
    "volume_add" => ["add_object"],
    "quick_add" => ["add_object"],
    "duplicate" => ["add_object"],
    "drop_to_bed" => ["update_object"],
    "center_on_bed" => ["update_object"],
    "mirror_object" => ["plugin_run"],
    "flatten_bottom" => ["plugin_run"],
    "delete" => ["remove_object"],
    "object_change" => ["update_object", "pin"],
    "toggle_visible" => ["update_object"],
    "quick_color" => ["update_object"],
    "auto_arrange" => ["update_object"],
    "fit_to_bed" => ["update_object", "set_params"],
    "stage_printer" =>
      {:user_only,
       "sets the account's active printer on the CAD stage; export_print's printer exports for another without changing it"},
    "viewer:moved" => ["update_object"],
    "viewer:resized" => ["update_object", "set_params"],
    "align_parts" => ["update_object"],
    "distribute_parts" => ["update_object"],
    "viewer:snap_face" => ["update_object"],
    "boolean_parts" => ["add_object", "remove_object"],
    "motion_preset" => ["set_motion"],
    "motion_add" => ["set_motion"],
    "motion_remove" => ["set_motion"],
    "param" => ["set_params"],
    "render" => ["render"],
    "rescale" => ["rescale_reference"],
    "trace_add" => ["add_traced"],

    # Checks
    "check_fit" => ["check_fit"],
    "viewer:alerts" => ["check_fit", "show_user"],
    "printability" => ["printability"],
    "guide_check" => ["check_assembly"],

    # The user's view
    "tab" => ["show_user"],
    "area_pick" => ["show_user"],
    "take_parts" => {:user_only, "the person previews and lands draft parts with immediate Undo"},
    "draft_discard" => ["discard_draft"],
    "feed_pick" => {:user_only, "the person selects their authorized studio feed"},
    "hold" => {:user_only, "the person takes the camera for this turn"},
    "select" => ["show_user"],
    "viewer:selected" => ["show_user"],
    "tune_pick" => ["show_user"],
    "tune_object" => ["show_user"],
    "fit_pair" => ["show_user"],
    "guide_step" => ["show_user"],
    "guide_replay" => ["show_user"],
    "viewer:guide_tap" => ["show_user"],
    "viewer:snapshot" => ["look"],
    "viewer:selection" => ["plugin_run"],

    # History
    "history_save" => ["history"],
    "history_restore" => ["restore"],
    "undo" => ["restore"],
    "redo" => ["restore"],

    # Plugins
    "plugin_rerun" => ["plugin_run"],
    "plugin_revert" => ["plugin_run"],

    # The Texture panel: every control is a texture plugin param, which show_user's
    # `texture` presets and plugin_run applies.
    "texture_open" => ["show_user"],
    "texture_close" => ["show_user"],
    "texture_form" => ["show_user", "plugin_run"],
    "texture_pick" => ["show_user", "plugin_run"],
    "texture_pick_image" =>
      {:user_only, "chooses which uploaded image to preview in the Texture panel"},
    "texture_remove_image" =>
      {:user_only, "removes an uploaded image from the Texture panel queue"},
    "texture_paint" => ["show_user", "plugin_run"],
    "texture_apply" => ["plugin_run"],
    "texture_rules_clear" => ["show_user", "plugin_run"],
    "viewer:texture_paint" => ["plugin_run"],
    "texture_category" =>
      {:user_only, "filters the gallery; plugin_describe texture lists every pattern"},
    "texture_tool" =>
      {:user_only, "picks the user's paint brush; the agent names faces with region rules"},
    "texture_erase" => {:user_only, "switches the user's brush to erasing"},

    # The Colors panel: the strokes are print_extras paint with part rules, which show_user's
    # `color` proposes and plugin_run applies (repaint).
    # Its `strokes` (a reconnect re-offering the viewer's) are show_user's `color.strokes`.
    "color_open" => ["show_user"],
    "color_close" => ["show_user"],
    "color_pick" => ["show_user", "plugin_run"],
    "color_recolor" => ["plugin_run"],
    "color_clear" => ["plugin_run"],
    "color_simplify_form" =>
      {:user_only, "adjusts the Colors panel's stray-speck threshold and target filament count"},
    "color_clean_specks" => ["plugin_run"],
    "color_simplify" => ["plugin_run"],
    "color_apply" => ["plugin_run"],
    "viewer:color_strokes" => ["plugin_run"],
    "color_page" =>
      {:user_only, "opens the filament list; the agent names a colour by hex and material"},
    "color_tab" => {:user_only, "switches the picker's tab"},
    "color_search" =>
      {:user_only,
       "filters the filament list; plugin_describe print_extras lists the whole catalog"},
    "color_hex" =>
      {:user_only, "previews a typed colour in the picker; the agent names a colour by hex"},
    "color_show" =>
      {:user_only, "hides the paint while the person paints; the design doesn't change"},

    # The Curve split panel: the marks and every control are curve_split params, which
    # show_user's `curve_split` proposes (and Generating previews) and plugin_run cuts.
    "curve_split_open" => ["show_user"],
    "curve_split_close" => ["show_user"],
    "curve_split_back" => ["show_user"],
    "curve_split_form" => ["show_user", "plugin_run"],
    "curve_split_reset" => ["show_user", "plugin_run"],
    "curve_split_command" =>
      {:user_only,
       "edits the person's taps and points; the agent passes seeds or a curve to plugin_run curve_split"},
    "curve_split_continue" => ["plugin_run"],
    "curve_split_cancel" =>
      {:user_only,
       "stops the person's own preview; the agent's plan run (plugin_run plan: true) has none"},
    "curve_split_apply" => ["plugin_run"],
    # A cut inspection is the owner's own look at the exact geometry in their browser.
    "curve_split_inspection" =>
      {:user_only, "reports what the person's viewer inspects; an agent's plan has no viewer"},
    "curve_split_inspection_loaded" =>
      {:user_only, "the person's viewer says it loaded the exact candidate it shows"},
    "curve_split_inspection_accept" =>
      {:user_only, "only the owner at the screen may accept the exterior changes they inspected"},
    "curve_split_exterior_off" =>
      {:user_only, "turns off the person's own acceptance of exterior changes"},
    "viewer:curve_split_mark" => ["plugin_run"],
    "viewer:curve_split_flip" => ["plugin_run"],

    # Print and the guide
    "export_open" => ["export_print", "show_user"],
    "export_unsliced" => ["export_print"],
    "print_source" => ["export_print"],
    "plates_pick" => {:user_only, "turns the view to another plate; export_print lists them all"},
    "plates_place" => ["export_print"],
    "plates_arrange" => ["export_print"],
    "plates_printer" =>
      {:user_only,
       "sets the account's default printer; export_print's printer exports for another without changing it"},
    "plates_retry" => ["export_print"],
    "plates_undo" => {:user_only, "puts back the arrangement the user's own Arrange replaced"},
    "plates_dismiss" =>
      {:user_only, "hides Print's too-big notice until the parts or printer it names change"},
    "export_again" => ["export_print"],
    "print_download" => ["export_print"],
    "print_open" => ["export_print"],
    "print_deliver" => ["export_print"],
    "print_cancel" => {:user_only, "cancels the person's pending print job"},
    "print_client" => {:user_only, "reports the browser's platform for local print delivery"},
    "print_delivery" => {:user_only, "chooses where the person's print file will go"},
    "print_page" => {:user_only, "moves between pages inside the print file, under the plates"},
    "slicer" => ["export_print"],
    "guide_make" => ["guide", "export_guide"],

    # Laser
    "laser_open" => ["export_laser", "show_user"],
    "laser_again" => ["export_laser"],
    "laser_page" => {:user_only, "moves between pages inside the Laser sheet"}
  }

  @doc "UI event name to the tools that do the same, or `{:user_only, reason}`."
  @spec table() :: %{String.t() => [String.t()] | {:user_only, String.t()}}
  def table, do: @table
end
