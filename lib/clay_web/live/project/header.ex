defmodule ClayWeb.Project.Header do
  @moduledoc """
  The project header (DESIGN.md 4.1, 4.2, 7.2): back, the title with a status
  line only when there is something to say, the Print button and the ⋯ menu.
  It floats over the canvas in glass; it never frames it. Hosted, Print and
  Render again show disabled, since the worker renders and control doesn't
  export (`ClayWeb.ChatOnly`), and each part downloads on its own. The menu
  offers no agent to pick hosted, where every turn runs Codex as Clay.
  """
  use ClayWeb, :html

  attr :selected, :any, default: nil
  attr :fit_running, :boolean, default: false
  attr :area, :any, default: nil
  attr :areas, :list, default: []
  attr :proposals, :list, default: []
  attr :proposal_origin, :any, default: nil
  attr :area_agent, :string, default: nil
  attr :area_turn, :string, default: nil
  attr :catalog_revision, :integer, default: 0
  attr :choice_data, :map, default: nil
  attr :running_choice, :map, default: nil
  attr :agent_switch_pending, :boolean, default: false
  attr :project, :map, required: true
  attr :objects, :list, required: true
  attr :scene_error, :any, default: nil
  attr :agent, :atom, required: true
  attr :agent_since, :integer, default: nil
  attr :rendering, :boolean, default: false
  attr :jobs, :list, default: []
  attr :asking, :boolean, default: false, doc: "an agent question waits for an answer"
  attr :model_url, :any, default: nil, doc: "truthy once there is a part to print"
  attr :part_files, :list, default: []
  attr :laser, :boolean, default: false, doc: "the scene has laser parts, which export as SVG"
  attr :guide, :boolean, default: false, doc: "the scene is an assembly with a guide"
  attr :allowance, :boolean, default: false, doc: "the account is metered, so link its allowance"
  attr :can_undo, :boolean, default: false
  attr :can_redo, :boolean, default: false
  attr :restoring, :boolean, default: false

  @doc "The header, the menu and the New conversation confirm."
  def header(assigns) do
    selected_part =
      Enum.find(assigns.objects, fn o ->
        o.id == assigns.selected and o.role == "part" and not Clay.Laser.part?(o)
      end)

    assigns =
      assign(assigns,
        selected_part: selected_part,
        slicer: Enum.find(assigns.jobs, &(&1.kind == "slicer" and &1.status == :running)),
        summary:
          if(assigns.area,
            do:
              "#{if Map.has_key?(assigns.area, :proposal), do: "Proposal", else: "Draft"}: #{assigns.area.name}",
            else: summary(assigns.objects, assigns.scene_error)
          ),
        chat_only: ClayWeb.ChatOnly.on?()
      )

    assigns = assign(assigns, assigns.choice_data || choice_data(assigns.project))

    ~H"""
    <header class="shell-header" data-shell-header>
      <div class="shell-place glass">
        <.icon_button navigate={~p"/"} icon="hero-chevron-left" label="Projects" variant="glass" />
        <button
          id="place-trigger"
          type="button"
          class="shell-title k-focus"
          popovertarget={if !@chat_only, do: "area-switcher"}
          aria-label="Choose place"
          aria-haspopup="menu"
        >
          <h1 class="shell-title-name">{@project.title}</h1>
          <p class="shell-status" data-quiet={to_string(!@area && !status?(assigns))}>
            <span :if={@area && @agent != :stopping} class="shell-status-now">
              <span
                :if={!Map.has_key?(@area, :proposal)}
                class="shell-agent-dot"
                aria-hidden="true"
              >
              </span>
              {if Map.has_key?(@area, :proposal), do: "Proposal", else: "Draft"}: {@area.name}
              <span
                :if={@agent == :running}
                class="shell-live-dot"
                aria-hidden="true"
              >
              </span>
            </span>
            <span :if={!@area && @asking && @agent != :stopping} class="shell-status-now">
              <span class="shell-dot" aria-hidden="true"></span>Needs answer
            </span>
            <span :if={@agent == :stopping} id="shell-stopping" class="shell-status-now">
              Stopping
            </span>
            <span :if={!@area and !@asking and @agent == :running} class="shell-status-now">
              <span class="shell-live-dot" aria-hidden="true"></span>Working ·
              <span
                id="shell-working"
                phx-hook="ClayWeb.UI.Activity.Elapsed"
                phx-update="ignore"
                data-since={@agent_since}
                class="tabular-nums"
              >
              </span>
            </span>
            <span
              :if={!@area and !@asking and @agent not in [:running, :stopping] and @rendering}
              class="shell-status-now"
            >
              Rendering
            </span>
            <span :if={!@area && !status?(assigns)} class="shell-status-now">Main</span>
            <span class="shell-status-offline">Reconnecting</span>
          </p>
          <.glyph name="hero-chevron-down-mini" class="size-4" />
        </button>
      </div>
      <div class="shell-actions">
        <div
          :if={!@chat_only && !@area && is_nil(@proposal_origin)}
          class="shell-cad-controls"
          role="group"
          aria-label="Design controls"
        >
          <.icon_button
            id="undo-button"
            icon="hero-arrow-uturn-left"
            label="Undo (⌘Z)"
            variant="glass"
            disabled={!@can_undo or @restoring}
            phx-click="undo"
          />
          <.icon_button
            id="redo-button"
            icon="hero-arrow-uturn-right"
            label="Redo (⇧⌘Z)"
            variant="glass"
            disabled={!@can_redo or @restoring}
            phx-click="redo"
          />
          <.menu
            id="quick-add-menu"
            label="Add shape or volume"
            icon="hero-plus"
            variant="glass"
          >
            <:header>Add shape</:header>
            <:item
              id="quick-add-box"
              icon="hero-cube"
              label="Add Box"
              detail="40 mm"
              phx-click={quick_add_js("box")}
            />
            <:item
              id="quick-add-cylinder"
              icon="hero-circle-stack"
              label="Add Cylinder"
              detail="Ø30 × 40"
              phx-click={quick_add_js("cylinder")}
            />
            <:item
              id="quick-add-sphere"
              icon="hero-globe-alt"
              label="Add Sphere"
              detail="Ø30 mm"
              phx-click={quick_add_js("sphere")}
            />
            <:item
              :if={@selected_part}
              section={"On #{@selected_part.name}"}
              id="header-volume-carve"
              icon="k-carve"
              label="Carve a hole"
              detail="Cylinder"
              phx-click={seat_volume_js(@selected_part.id, "carve", "cylinder")}
            />
            <:item
              :if={@selected_part}
              id="header-volume-carve-box"
              icon="k-carve"
              label="Carve a box"
              detail="Pocket"
              phx-click={seat_volume_js(@selected_part.id, "carve", "box")}
            />
            <:item
              :if={@selected_part}
              id="header-volume-add"
              icon="k-add"
              label="Add a block"
              detail="Join"
              phx-click={seat_volume_js(@selected_part.id, "add", "box")}
            />
            <:item
              :if={@selected_part}
              id="header-volume-settings"
              icon="k-zone"
              label="Print stronger here"
              detail="Infill & walls"
              phx-click={seat_volume_js(@selected_part.id, "settings", "box")}
            />
            <:item
              :if={@selected_part}
              id="header-volume-supports"
              icon="k-supports"
              label="Supports here"
              detail="Enforcer"
              phx-click={seat_volume_js(@selected_part.id, "supports", "box")}
            />
            <:item
              :if={@selected_part}
              id="header-volume-no-supports"
              icon="k-no-supports"
              label="No supports here"
              detail="Blocker"
              phx-click={seat_volume_js(@selected_part.id, "no_supports", "box")}
            />
            <:item
              section="More"
              id="quick-add-more"
              icon="hero-squares-plus"
              label="Library, scan or new part…"
              phx-click={open_add_sheet()}
            />
          </.menu>
        </div>
        <.button
          :if={!@chat_only or @model_url}
          id="print-button"
          variant="glass"
          tint_text
          icon="hero-printer"
          disabled={@chat_only}
          title={@chat_only && ClayWeb.ChatOnly.hint()}
          phx-click="export_open"
        >
          <span class="shell-action-word">Print</span>
        </.button>
        <.button
          :if={!@area && @laser}
          id="laser-button"
          variant="glass"
          tint_text
          icon="hero-scissors"
          disabled={@chat_only}
          title={@chat_only && ClayWeb.ChatOnly.hint()}
          phx-click={show_sheet("laser-sheet") |> JS.push("laser_open")}
        >
          <span class="shell-action-word">Cut</span>
        </.button>
        <.icon_button
          id="shortcuts-button"
          icon="hero-question-mark-circle"
          label="Keyboard shortcuts (?)"
          variant="glass"
          popovertarget="shortcuts-modal"
        />
        <.menu
          id="project-menu"
          label="Menu"
          variant="glass"
          menu_class="shell-menu"
          loading={@rendering or not is_nil(@slicer)}
          data-job-progress={ClayWeb.Project.Jobs.progress(@slicer)}
        >
          <:header>{@summary}</:header>
          <:item
            id="commands-open"
            icon="hero-magnifying-glass"
            label="Commands"
            detail="⌘ K"
            phx-click={JS.dispatch("clay:commands")}
          />
          <:item
            id="menu-shortcuts"
            icon="hero-question-mark-circle"
            label="Keyboard shortcuts"
            detail="?"
            popovertarget="shortcuts-modal"
          />
          <:item
            :if={@allowance}
            id="menu-allowance"
            icon="hero-chart-bar"
            label="Your allowance"
            navigate={~p"/usage"}
          />
          <:item
            :if={!@chat_only && !@area && is_nil(@proposal_origin)}
            section="Project"
            id="menu-undo"
            icon="hero-arrow-uturn-left"
            label="Undo"
            detail="⌘ Z"
            disabled={!@can_undo or @restoring}
            phx-click="undo"
          />
          <:item
            :if={!@chat_only && !@area && is_nil(@proposal_origin)}
            section="Project"
            id="menu-redo"
            icon="hero-arrow-uturn-right"
            label="Redo"
            detail="⇧⌘ Z"
            disabled={!@can_redo or @restoring}
            phx-click="redo"
          />
          <:item
            :if={!@area}
            section="Project"
            id="menu-history"
            icon="hero-clock"
            label="History"
            phx-click={open_history()}
          />
          <:item
            :if={!@area}
            id="menu-plugins"
            icon="hero-puzzle-piece"
            label="Plugins"
            phx-click={show_sheet("plugins-sheet") |> JS.push("plugin_open")}
          />
          <:item
            :if={!@area && @guide}
            id="menu-guide"
            icon="hero-list-bullet"
            label="Assembly guide"
            phx-click="tab"
            phx-value-tab="assemble"
          />
          <:item
            :if={!@area && @objects != []}
            id="menu-render"
            icon="hero-arrow-path"
            label="Render again"
            detail={@chat_only && "In the chat"}
            disabled={@rendering || @chat_only}
            phx-click="render"
          />
          <:item
            :if={!@area && (@part_files != [] || @model_url || @objects != []) && !@chat_only}
            section="Export"
            id="menu-quick-3mf"
            icon="hero-bolt"
            label="Download unsliced 3MF"
            detail="Fast .3mf"
            phx-click="export_unsliced"
          />
          <:item
            :if={!@area && (@part_files != [] || @model_url || @objects != []) && !@chat_only}
            section="Export"
            id="menu-stls-zip"
            icon="hero-archive-box-arrow-down"
            label="Download all STLs (ZIP)"
            detail="ZIP"
            href={"/files/#{Clay.Project.key(@project)}/stls.zip"}
            download
          />
          <:item
            :if={!@area && match?([_], @part_files)}
            section="Export"
            icon="hero-arrow-down-tray"
            label="Download STL"
            href={download_url(@project, hd(@part_files)["url"], "#{@project.slug}.stl")}
            download
          />
          <:item
            :for={
              f <-
                if(!@area and @chat_only and match?([_, _ | _], @part_files),
                  do: @part_files,
                  else: []
                )
            }
            section="Export"
            icon="hero-arrow-down-tray"
            label={"Download #{f["name"]}"}
            detail="STL"
            href={download_url(@project, f["url"], "#{f["id"]}.stl")}
            download
          />
          <:item
            :if={!@area && @part_files == [] && @model_url}
            section="Export"
            icon="hero-arrow-down-tray"
            label="Download STL"
            href={Clay.Downloads.file_url(@project, ".clay/out/model.stl", "#{@project.slug}.stl")}
            download
          />
          <:item
            :if={!@area && @project.main}
            section="Export"
            icon="hero-code-bracket"
            label="Download the model"
            detail=".scad"
            href={Clay.Downloads.file_url(@project, @project.main)}
            download
          />
          <:item
            :if={!@area && @model_url && Clay.Hosted.mac?()}
            section="Export"
            icon="hero-computer-desktop"
            id="menu-slicer"
            label="Open in Bambu Studio"
            detail="Mac"
            phx-click="slicer"
          />
          <:item
            :for={b <- if(@chat_only, do: [], else: Clay.Agent.Backend.names())}
            section="Agent"
            id={"menu-agent-#{b}"}
            icon="hero-sparkles"
            label={String.capitalize(b)}
            checked={@project.agent_backend == b}
            phx-click="backend"
            phx-value-backend={b}
          />
          <:item
            :if={!@chat_only && Clay.Agent.Antigravity.Setup.available?()}
            section="Agent"
            id="menu-antigravity-setup"
            icon="hero-sparkles"
            label="Antigravity · Set up"
            navigate={~p"/settings/antigravity"}
          />
          <:item
            :if={!@chat_only}
            section="Agent"
            id="menu-agent-settings"
            icon="hero-adjustments-horizontal"
            label="Model and effort"
            detail={@choice_detail}
            phx-click={show_sheet("agent-settings-sheet")}
          />
          <:item
            section="Agent"
            id="menu-new-chat"
            icon="hero-chat-bubble-left-right"
            label="New conversation"
            phx-click="reset_chat"
          />
          <:footer><Layouts.theme_picker id="project-theme" /></:footer>
        </.menu>
      </div>
      <ClayWeb.Project.Compare.banner origin={@proposal_origin} />
      <ClayWeb.Project.Areas.switcher
        hosted={@chat_only}
        areas={@areas}
        proposals={@proposals}
        area={@area}
        area_agent={@area_agent}
        project_id={@project.id}
        turn={@area_turn}
      />
    </header>
    <ClayWeb.Project.Commands.palette context={
      %{
        project: @project,
        objects: @objects,
        selected: @selected,
        area: @area,
        model_url: @model_url,
        laser: @laser,
        guide: @guide,
        hosted: @chat_only,
        rendering: @rendering,
        fit_running: @fit_running,
        allowance: @allowance
      }
    } />
    <ClayWeb.Project.Shortcuts.modal hosted={@chat_only} />
    <.sheet
      :if={!@chat_only}
      id="agent-settings-sheet"
      title="Agent, model and effort"
      detents={[:fit]}
    >
      <div id="agent-settings-fields" class="space-y-4">
        <div
          :if={@agent in [:running, :stopping] && @running_choice}
          id="agent-running-vs-next"
          class="kc-switch-bar"
        >
          <p class="k-field-help">
            <strong>Running:</strong> {@running_choice.label}
            <span :if={@running_choice.label != @choice_label}>
              · <strong>Next turn:</strong> {@choice_label}
            </span>
          </p>
          <div
            :if={@agent_switch_pending || @running_choice.label != @choice_label}
            id="agent-switch-actions"
            class="flex flex-wrap gap-2 mt-2"
          >
            <.button
              id="agent-switch-use-next"
              size="sm"
              variant="tinted"
              phx-click="agent_switch_next"
            >
              Use next turn
            </.button>
            <.button
              :if={@agent == :running}
              id="agent-switch-interrupt"
              size="sm"
              variant="filled"
              phx-click="agent_switch_interrupt"
            >
              Interrupt and switch
            </.button>
          </div>
        </div>
        <p :if={!(@agent in [:running, :stopping] && @running_choice)} class="k-field-help">
          {@choice_label}. Changes apply to the next turn.
        </p>
        <.field
          :if={length(@backend_options) > 1}
          id="agent-backend-field"
          label="Agent"
        >
          <.segmented
            id="agent-backend"
            label="Agent"
            value={@project.agent_backend}
            options={@backend_options}
            event="backend"
            param="backend"
          />
        </.field>
        <.form
          for={@model_form}
          id="agent-model-form"
          phx-change="agent_model"
          phx-auto-recover="ignore"
        >
          <.field label="Model" for="agent-model">
            <.picker
              id="agent-model"
              field={@model_form[:model]}
              label="Model"
              options={@model_options}
              variant="filled"
              block
            />
          </.field>
        </.form>
        <.field
          :if={@effort_options != []}
          id="agent-effort-field"
          label="Effort"
          help="Default uses the CLI's effort setting."
        >
          <.segmented
            id="agent-effort"
            label="Effort"
            value={@choice.effort}
            options={@effort_options}
            event="agent_effort"
            param="effort"
          />
          <.button
            id="agent-effort-default"
            variant="plain"
            phx-click="agent_effort"
            phx-value-effort=""
            aria-pressed={to_string(is_nil(@choice.effort))}
          >
            Default effort
          </.button>
        </.field>
      </div>
    </.sheet>
    """
  end

  @doc "Resolve model data when the project or catalog changes, before rendering."
  def choice_data(project) do
    choice = Clay.Agent.Catalog.choice(project)
    models = Clay.Agent.Catalog.models(project.agent_backend)
    model = Enum.find(models, &(&1.id == choice.model))

    effective =
      Clay.Agent.Catalog.effective_choice(
        project,
        project.agent_backend,
        project.agent_sessions[project.agent_backend]
      )

    efforts = Clay.Agent.Catalog.efforts_for(project, project.agent_backend, choice.model)

    model_options =
      [{Clay.Agent.Catalog.default_label(project), ""} | Enum.map(models, &{&1.label, &1.id})]

    model_options =
      if is_binary(choice.model) and is_nil(model) do
        model_options ++
          [{Clay.Agent.Catalog.model_label(project.agent_backend, choice.model), choice.model}]
      else
        model_options
      end

    backends = Clay.Agent.Backend.names()

    backend_options =
      Enum.map(backends, &%{id: "agent-backend-#{&1}", value: &1, label: String.capitalize(&1)})

    Map.new(
      choice: choice,
      choice_label:
        Clay.Agent.Catalog.label(
          project.agent_backend,
          effective.model,
          effective.effort
        ),
      choice_detail:
        cond do
          model ->
            model.label

          is_binary(choice.model) ->
            Clay.Agent.Catalog.model_label(project.agent_backend, choice.model)

          true ->
            "Default"
        end,
      backend_options: backend_options,
      model_form: to_form(%{"model" => choice.model || ""}),
      model_options: model_options,
      effort_options:
        Enum.map(
          efforts,
          &%{id: "agent-effort-#{&1}", value: &1, label: effort_label(&1)}
        )
    )
  end

  defp open_history,
    do: show_sheet("history-sheet") |> JS.push("sheet", value: %{sheet: "history"})

  defp effort_label("medium"), do: "Med"
  defp effort_label(effort), do: String.capitalize(effort)

  defp status?(%{asking: asking, agent: agent, rendering: rendering}),
    do: asking or agent in [:running, :stopping] or rendering

  @doc """
  The scene in a few words, without file names: "9 parts", "1 part ·
  2 fixtures", "No model yet".
  """
  def summary(_objects, error) when error not in [nil, false], do: "The scene needs a fix"
  def summary([], _error), do: "No model yet"

  def summary(objects, _error) do
    counts = Enum.frequencies_by(objects, & &1.role)

    ~w(part fixture context reference hardware)
    |> Enum.filter(&counts[&1])
    |> Enum.map_join(" · ", fn role ->
      n = counts[role]
      label = if role == "hardware", do: "hardware", else: "#{role}#{if n > 1, do: "s"}"
      "#{n} #{label}"
    end)
    |> case do
      "" -> "No model yet"
      text -> text
    end
  end

  defp download_url(project, url, name) do
    path = URI.parse(url).path

    prefixes =
      for route <- ["files", "project-assets"], do: "/#{route}/#{Clay.Project.key(project)}/"

    prefix = is_binary(path) && Enum.find(prefixes, &String.starts_with?(path, &1))

    if prefix do
      relative = path |> String.replace_prefix(prefix, "") |> URI.decode()
      Clay.Downloads.file_url(project, relative, name)
    end
  end

  defp quick_add_js(shape) do
    JS.dispatch("clay:quick-add", to: "#viewer", detail: %{shape: shape})
    |> JS.push("quick_add", value: %{shape: shape})
  end

  defp seat_volume_js(parent, kind, shape) do
    JS.dispatch("clay:seat", to: "#viewer", detail: %{parent: parent, kind: kind, shape: shape})
  end

  defp open_add_sheet, do: show_sheet("add-sheet") |> JS.push("sheet", value: %{sheet: "add"})
end
