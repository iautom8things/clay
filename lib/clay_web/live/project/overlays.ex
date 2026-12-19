defmodule ClayWeb.Project.Overlays do
  @moduledoc false
  use ClayWeb, :html
  import ClayWeb.SceneComponents
  alias ClayWeb.{FitClaimComponents, HistoryComponents, TraceComponents}
  alias ClayWeb.Project.Compare
  alias ClayWeb.Project.Live.{Plugins, ToolPanels}
  alias ClayWeb.SceneActions

  attr :tz_offset, :integer, required: true
  attr :render_error, :any, required: true
  attr :pad, :any, required: true
  attr :pad_items, :any, required: true
  attr :pad_comment_form, :any, required: true
  attr :pad_comment_status, :any, required: true
  attr :pad_comment_error, :any, required: true
  attr :allowance, :map, required: true
  attr :project, :any, required: true
  attr :objects, :list, required: true
  attr :sheet, :any, required: true
  attr :add_mode, :string, required: true
  attr :add_shape, :string, required: true
  attr :library, :list, required: true
  attr :library_query, :string, required: true
  attr :library_pick, :any, required: true
  attr :templates, :list, required: true
  attr :template_pick, :any, required: true
  attr :anchors, :any, required: true
  attr :selected, :any, required: true
  attr :object_mesh_upload, :any, required: true
  attr :trace_open, :boolean, required: true
  attr :trace_upload, :any, required: true
  attr :mats, :any, required: true
  attr :jobs, :list, required: true
  attr :trace_error, :any, required: true
  attr :trace, :any, required: true
  attr :trace_picks, :map, required: true
  attr :trace_queue, :list, default: []
  attr :trace_active, :string, default: nil
  attr :fit_claim, :any, required: true
  attr :fit_photo_upload, :any, required: true
  attr :current_scope, :any, required: true
  attr :laser, :any, required: true
  attr :history, :any, required: true
  attr :history_has_more, :any, default: nil
  attr :history_pick, :any, required: true
  attr :history_confirm, :boolean, required: true
  attr :restoring, :any, required: true
  attr :plugin_data, :any, required: true
  attr :scene, :any, required: true
  attr :plugin_pick, :any, required: true
  attr :plugin_confirm, :boolean, required: true
  attr :compare_form, :any, required: true
  attr :compare_starting, :any, required: true
  attr :agent, :atom, default: :idle
  attr :compare_options, :list, required: true
  attr :compare_lineup, :list, required: true
  attr :compare_images, :list, required: true
  attr :compare_files, :list, default: []
  attr :snapshots, :list, required: true
  attr :attach_upload, :any, required: true
  attr :compare_error, :any, required: true
  attr :comparison_pick, :any, required: true
  attr :comparison, :map, required: true
  attr :comparison_busy, :any, required: true
  attr :comparison_end, :boolean, default: false
  attr :comparison_end_ready, :integer, default: 0
  attr :comparison_outcomes, :map, default: %{}
  attr :comparison_undone, :any, required: true
  attr :proposal_origin, :any, default: nil
  attr :toast, :any, required: true
  attr :area, :map, required: true
  attr :tab, :string, default: "chat"

  def sheets(assigns) do
    assigns = assign(assigns, :plugin_view, assigns.plugin_data.result || Plugins.empty_plugins())

    ~H"""
    <ClayWeb.Project.ChatPanel.sheets
      tz_offset={@tz_offset}
      render_error={@render_error}
      pad={@pad}
      pad_items={@pad_items}
      pad_comment_form={@pad_comment_form}
      pad_comment_status={@pad_comment_status}
      pad_comment_error={@pad_comment_error}
      pad_commentable={!Clay.Hosted.enabled?() && !@allowance.read_only?}
      project={@project}
      names={Map.new(@objects, &{&1.id, &1.name || ClayWeb.Chat.Turn.humanize(&1.id)})}
    />
    <.add_sheet
      show={@sheet == "add"}
      mode={@add_mode}
      shape={@add_shape}
      library={@library}
      query={@library_query}
      pick={@library_pick}
      templates={@templates}
      template={@template_pick}
      anchors={@anchors}
      objects={@objects}
      selected={@selected}
      upload={@object_mesh_upload}
    />
    <TraceComponents.trace_sheet
      open={@trace_open}
      project={@project}
      upload={@trace_upload}
      mats={@mats}
      job={trace_job(@jobs)}
      error={@trace_error}
      trace={@trace}
      picks={@trace_picks}
      queue={@trace_queue}
      active={@trace_active}
      in_scene={traced_in_scene(@trace, @objects)}
    />
    <FitClaimComponents.claim_sheet
      claim={@fit_claim}
      project={@project}
      upload={@fit_photo_upload}
      mats={@mats}
    />
    <.sheet
      id="laser-sheet"
      show={@sheet == "laser"}
      label="Laser"
      on_close={ClayWeb.Project.SheetBar.on_close()}
    >
      <.live_component
        :if={@sheet == "laser"}
        module={ClayWeb.LaserComponents}
        id="laser-files"
        current_scope={@current_scope}
        project={@project}
        jobs={@jobs}
        report={@laser}
        names={Map.new(@objects, &{&1.id, &1.name})}
      />
    </.sheet>
    <HistoryComponents.history_sheet
      show={@sheet == "history"}
      tab={@tab}
      entries={@history.result || []}
      has_more={(@history_has_more && @history_has_more.result) == true}
      loading={!!@history.loading}
      failed={!!@history.failed}
      pick={@history_pick}
      confirm={@history_confirm}
      restoring={@restoring}
      now={DateTime.utc_now()}
      tz_offset={@tz_offset}
    />
    <ClayWeb.PluginComponents.plugins_sheet
      show={@sheet == "plugins"}
      project={@project}
      loading={!!@plugin_data.loading}
      failed={!!@plugin_data.failed}
      runs={@plugin_view.runs}
      plugins={@plugin_view.plugins}
      broken={@plugin_view.broken}
      scene={@scene}
      stale={@plugin_view.stale}
      revisions={@plugin_view.revisions}
      pick={@plugin_pick}
      confirm={@plugin_confirm}
      running={ToolPanels.texture_job(@jobs) || @plugin_view.running}
      now={DateTime.utc_now()}
    />
    <Compare.request_sheet
      form={@compare_form}
      starting={@compare_starting}
      turn_running={@agent in [:running, :stopping]}
      options={@compare_options}
      lineup={@compare_lineup}
      images={@compare_images ++ Enum.map(@snapshots, & &1.path)}
      files={@compare_files}
      upload={@attach_upload}
      project={@project}
      error={@compare_error}
    />
    <Compare.end_sheet open={@comparison_end} ready={@comparison_end_ready} />
    <Compare.pick_sheet
      pick={@comparison_pick}
      round={@comparison}
      busy={@comparison_busy}
      error={@compare_error}
      undone={@comparison_undone}
      parent={if @proposal_origin, do: @proposal_origin.parent, else: @project}
      origin={@proposal_origin}
    />
    <.toast :if={@toast} on_close="toast_close" busy={@toast.busy}>
      {@toast.text}
      <:action :if={@toast.undo && !@toast.busy && !@area}>
        <.button
          id="toast-undo"
          size="sm"
          variant="plain"
          phx-click={if match?({:plates, _}, @toast.undo), do: "plates_undo", else: "undo"}
          phx-value-n={!match?({:plates, _}, @toast.undo) && @toast.undo}
          phx-value-redo={@toast.undo_label == "Redo" && "true"}
        >
          {@toast.undo_label}
        </.button>
      </:action>
    </.toast>
    """
  end

  defp traced_in_scene(nil, _objects), do: %{}

  defp traced_in_scene(trace, objects), do: SceneActions.traced_in_scene(trace.objects, objects)

  defp trace_job(jobs), do: Enum.find(jobs, &(&1.kind == "trace" and &1.status == :running))
end
