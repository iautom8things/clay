defmodule ClayWeb.Project.Parts do
  @moduledoc false
  use ClayWeb, :html
  import ClayWeb.SceneComponents
  alias ClayWeb.Project.{Areas, MediaPanel, TunePanel}
  alias ClayWeb.Project.Live.Checks
  alias ClayWeb.SceneActions
  alias ClayWeb.{ColorComponents, CurveSplitComponents, TextureComponents}
  alias ClayWeb.Project.Live.ToolPanels
  alias Clay.Scene

  attr :tab, :string, required: true
  attr :proposal_origin, :map, required: true
  attr :objects, :list, required: true
  attr :scene_error, :any, required: true
  attr :selected, :any, required: true
  attr :selected_ids, :list, default: []
  attr :outliner_multi, :boolean, default: false
  attr :boolean_busy, :boolean, default: false
  attr :anchors, :any, required: true
  attr :bboxes, :map, required: true
  attr :library, :list, required: true
  attr :fit, :any, required: true
  attr :fit_basis, :any, required: true
  attr :manifest, :any, required: true
  attr :fit_focus, :integer, required: true
  attr :fit_pick, :any, required: true
  attr :printability, :map, required: true
  attr :project, :any, required: true
  attr :scene, :any, required: true
  attr :anchor_frames, :any, required: true
  attr :fit_claims, :map, required: true
  attr :issues, :map, required: true
  attr :gaps, :map, required: true
  attr :area, :map, required: true
  attr :tune_objects, :list, required: true
  attr :tune_id, :any, required: true
  attr :tune_size, :any, required: true
  attr :scad_objects, :list, required: true
  attr :params, :list, required: true
  attr :media_upload, :any, required: true
  attr :media, :list, required: true
  attr :media_files, :list, default: []
  attr :media_build, :boolean, default: true
  attr :media_agent, :boolean, default: true
  attr :allowance_estimate, :any, required: true
  attr :ref_url, :any, required: true
  attr :ref_bbox, :any, required: true
  attr :trace, :any, required: true
  attr :jobs, :list, required: true
  attr :trace_error, :any, required: true
  attr :parts_round, :any, required: true, doc: "the newest open round, kept by Comparison"

  def panel(assigns) do
    assigns = assign(assigns, :read_only, not is_nil(assigns.proposal_origin))

    ~H"""
    <nav
      :if={@tab in ~w(objects area tune media)}
      id="parts-sections"
      class="shell-parts-sections"
      aria-label="Parts sections"
    >
      <.button
        id="parts-list"
        variant="plain"
        aria-selected={to_string(@tab in ~w(objects area))}
        phx-click="tab"
        phx-value-tab={if @area, do: "area", else: "objects"}
      >
        Parts
      </.button>
      <.button
        id="tab-tune"
        variant="plain"
        aria-selected={to_string(@tab == "tune")}
        phx-click="tab"
        phx-value-tab="tune"
      >
        Tune
      </.button>
      <.button
        :if={!@area}
        id="tab-media"
        aria-selected={to_string(@tab == "media")}
        variant="plain"
        phx-click="tab"
        phx-value-tab="media"
      >
        Media
      </.button>
      <.button
        :if={!@area && !@read_only && @selected}
        id="parts-tools"
        variant="plain"
        phx-click={open_tools()}
      >
        Tools
      </.button>
    </nav>
    <.button
      :if={@tab == "objects" && @parts_round}
      id="parts-compare-sources"
      variant="tinted"
      phx-click="compare_pick"
      phx-value-mode="parts"
      phx-value-round={@parts_round.id}
    >
      Choose Compare sources by part
    </.button>
    <.objects_tab
      :if={@tab == "objects" && !@read_only}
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
      fit_stale={Checks.fit_stale?(@fit, @fit_basis, @objects, @manifest)}
      fit_focus={@fit_focus}
      fit_pick={@fit_pick}
      printability={@printability}
      project={@project}
      frames={SceneActions.frames(@scene, @selected, @anchor_frames)}
      fit_claims={@fit_claims}
      issues={@issues}
      gaps={@gaps}
    />

    <Areas.panel
      :if={
        (@tab == "area" && (!@area || Map.has_key?(@area, :proposal))) ||
          (@tab == "objects" && @read_only)
      }
      area={
        @area ||
          %{
            id: nil,
            objects: Enum.map(@objects, &%{"id" => &1.id, "name" => &1.name, "role" => &1.role}),
            options: [],
            rendering?: false
          }
      }
      project={@project}
    />
    <.draft_actions
      :if={@tab == "area" && @area && !Map.has_key?(@area, :proposal)}
      area={@area}
      project={@project}
    />
    <TunePanel.panel
      :if={@tab == "tune" && @area}
      {@area.tune}
      library={@library}
      read_only
    />
    <TunePanel.panel
      :if={@tab == "tune" && !@area}
      tune_objects={@tune_objects}
      tune_id={@tune_id}
      tune_size={@tune_size}
      scad_objects={@scad_objects}
      params={@params}
      objects={@objects}
      project={@project}
      library={@library}
      bboxes={@bboxes}
      read_only={@read_only}
    />

    <MediaPanel.panel
      :if={@tab == "media"}
      project={@project}
      upload={@media_upload}
      media={@media}
      media_files={@media_files}
      media_build={@media_build}
      media_agent={@media_agent}
      allowance_estimate={@allowance_estimate}
      ref_url={@ref_url}
      ref_bbox={@ref_bbox}
      trace={@trace}
      trace_job={trace_job(@jobs)}
      trace_error={@trace_error}
      in_scene={traced_in_scene(@trace, @objects)}
    />
    """
  end

  attr :area, :map, required: true

  attr :project, :any, required: true

  def draft_actions(assigns) do
    assigns = assign(assigns, :preview, Map.get(assigns.area, :landing_preview))

    ~H"""
    <section
      id="draft-actions"
      aria-label="Draft actions"
      phx-hook=".DraftActions"
      data-feed={"draft:" <> @area.id}
    >
      <div id="area-panel" class="area-panel">
        <.notice :if={@area.rendering?} id="area-rendering" tone="note">Rendering this draft</.notice>
        <.empty_state
          :if={@area.objects == [] && !@area.rendering?}
          id="area-empty"
          icon="hero-cube"
          title="Nothing here yet"
        />
        <.group :if={@area.objects != []} header="Parts">
          <.list_row
            :for={object <- @area.objects}
            id={"area-object-#{object["id"]}"}
            title={object["name"] || object["id"]}
            subtitle={draft_details(object)}
            data-take-object={
              if object["role"] not in ~w(context source volume reference), do: object["id"]
            }
          >
            <:trailing>
              <.badge :if={object["error"] || object["carve_failed"]} tone="fail">
                {object["error"] || "Carve failed"}
              </.badge>
              <.badge :for={warning <- object["warnings"] || []} tone="warn">{warning}</.badge>
              <.button
                :if={object["role"] not in ~w(context source volume reference)}
                id={"take-part-#{object["id"]}"}
                variant="tinted"
                phx-click="take_parts"
                phx-value-feed_id={"draft:" <> @area.id}
                phx-value-object={object["id"]}
              >
                Take
              </.button>
            </:trailing>
          </.list_row>
        </.group>
        <.group :if={@preview} header="Ready to take">
          <div class="p-4 space-y-3">
            <p id="take-preview-parts">{Enum.join(@preview.names, ", ")}</p>
            <p>These parts and their required inputs will go into Main. You can Undo this.</p>
            <p :for={notice <- @preview.notices}>{notice}</p>
            <div class="flex flex-wrap gap-2">
              <.button id="take-confirm" phx-click="take_parts" phx-value-confirm={@preview.token}>
                Take into Main
              </.button>
              <.button id="take-cancel" variant="plain" phx-click="take_parts" phx-value-cancel="true">
                Cancel
              </.button>
            </div>
          </div>
        </.group>
        <section :if={@area.options != []} aria-label="Options">
          <h2 class="text-headline">Options</h2>
          <div class="area-options">
            <ClayWeb.Chat.Pad.tile
              :for={item <- @area.options}
              id={"area-option-#{item["id"]}"}
              item={item}
              project={@project}
              action={
                JS.push("pad_open", value: %{area: @area.id, item: item["item_id"] || item["id"]})
              }
            />
          </div>
        </section>
        <.button
          id="area-pad"
          variant="tinted"
          size="sm"
          phx-click={JS.push("pad_open", value: %{area: @area.id})}
        >
          Pictures and notes
        </.button>
        <.button
          id="draft-discard"
          variant="plain"
          phx-click="draft_discard"
          phx-value-feed_id={"draft:" <> @area.id}
          data-confirm="Discard this draft? Main, chat and replay will stay."
        >
          Discard draft
        </.button>
      </div>
    </section>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".DraftActions">
      export default {
        mounted() {
          this.context = event => {
            const row = event.target.closest("[data-take-object]")
            if (!row) return
            event.preventDefault()
            this.pushEvent("take_parts", {feed_id: this.el.dataset.feed, object: row.dataset.takeObject})
          }
          this.el.addEventListener("contextmenu", this.context)
        },
        destroyed() { this.el.removeEventListener("contextmenu", this.context) }
      }
    </script>
    """
  end

  defp draft_details(object) do
    role = Phoenix.Naming.humanize(object["role"] || "part")

    case object["bbox"] do
      %{"size" => size} -> role <> " · " <> Enum.map_join(size, " × ", &draft_mm/1) <> " mm"
      _ -> role
    end
  end

  defp draft_mm(n) when is_number(n) and n >= 100, do: to_string(round(n))

  defp draft_mm(n) when is_number(n),
    do:
      :erlang.float_to_binary(Float.round(n * 1.0, 1), decimals: 1) |> String.trim_trailing(".0")

  defp traced_in_scene(nil, _objects), do: %{}

  defp traced_in_scene(trace, objects), do: SceneActions.traced_in_scene(trace.objects, objects)

  defp trace_job(jobs), do: Enum.find(jobs, &(&1.kind == "trace" and &1.status == :running))

  attr :texture, :map, required: true
  attr :scene, :any, required: true
  attr :texture_image_upload, :any, required: true
  attr :jobs, :list, required: true
  attr :project, :any, required: true
  attr :coloring, :map, required: true
  attr :curve_split, :map, required: true

  def tools(assigns) do
    ~H"""
    <TextureComponents.panel
      :if={@texture}
      texture={@texture}
      object={Scene.get(@scene, @texture.object) || %{id: @texture.object, name: @texture.object}}
      upload={@texture_image_upload}
      job={ToolPanels.texture_job(@jobs)}
      project={@project}
    />
    <ColorComponents.panel
      :if={@coloring}
      coloring={@coloring}
      object={Scene.get(@scene, @coloring.object) || %{id: @coloring.object, name: @coloring.object}}
      scene={@scene}
      job={ToolPanels.texture_job(@jobs)}
    />
    <CurveSplitComponents.panel
      :if={@curve_split}
      split={@curve_split}
      object={
        Scene.get(@scene, @curve_split.object) ||
          %{id: @curve_split.object, name: @curve_split.object}
      }
      job={ToolPanels.curve_split_job(@jobs, @curve_split)}
      material={ToolPanels.material(Scene.get(@scene, @curve_split.object))}
    />
    """
  end

  attr :area, :map, required: true
  attr :tab, :string, required: true
  attr :objects, :list, required: true
  attr :selected, :any, default: nil
  attr :scene_error, :any, required: true
  attr :snapshots, :list, required: true
  attr :open_question, :map, required: true

  def tabs(assigns) do
    assigns =
      assign(
        assigns,
        :part_count,
        Enum.count(assigns.objects, &(&1.role in ~w(part fixture context reference hardware)))
      )

    ~H"""
    <div class="shell-tab-row">
      <.segmented
        tabs
        label="Sections"
        value={
          cond do
            @tab == "chat" -> "chat"
            @tab == "checks" -> "checks"
            true -> "objects"
          end
        }
        event="tab"
        param="tab"
        options={[
          %{
            value: "chat",
            label: "Talk",
            id: "tab-chat",
            dot: @open_question != nil || @snapshots != []
          },
          %{
            value: "objects",
            label: "Parts",
            id: "tab-objects",
            error: !!@scene_error,
            dot: @tab == "chat" && !@area && @selected != nil,
            count: !@area && !@scene_error && @part_count > 1 && @part_count
          },
          %{value: "checks", label: "Checks", id: "tab-checks"}
        ]}
      />
    </div>
    """
  end

  defp open_tools, do: JS.dispatch("clay:commands", detail: %{filter: "Tools"})
end
