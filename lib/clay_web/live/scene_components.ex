defmodule ClayWeb.SceneComponents do
  @moduledoc """
  The Objects tab of a project (docs/DESIGN.md 7.4): the list of objects, the
  inspector a tap pushes in its place, fit check and printability results,
  and the Add object sheet. Every event goes to `ClayWeb.ProjectLive`.
  Hosted, the controls that edit show disabled with `ClayWeb.ChatOnly`'s
  hint: edits go through the chat.

  A volume (a hole carved into a part or a block added to it,
  `Clay.Scene.Volume`) lists under its part, even when a plugin's source
  carries it, and has a live editable inspector (read-only on hosted).
  """

  use ClayWeb, :html

  alias Clay.Scene
  alias Clay.Scene.{Object, Volume}
  alias ClayWeb.ChatOnly
  alias ClayWeb.Project.{SheetBar, TunePanel}
  alias ClayWeb.SceneActions

  ## Objects tab

  attr :objects, :list, required: true
  attr :scene_error, :string, default: nil
  attr :selected, :string, default: nil
  attr :selected_ids, :list, default: []
  attr :outliner_multi, :boolean, default: false
  attr :boolean_busy, :boolean, default: false
  attr :anchors, :map, required: true
  attr :bboxes, :map, required: true
  attr :library, :list, required: true
  attr :fit, :any, required: true
  attr :fit_stale, :boolean, default: false
  attr :fit_focus, :integer, default: 0, doc: "bumped to bring the fit card into view"
  attr :fit_pick, :string, default: nil, doc: "the fit pair tapped last, mover__body"
  attr :printability, :map, required: true
  attr :project, :any, required: true
  attr :frames, :map, default: nil, doc: "SceneActions.frames/3 of the selected object"

  attr :fit_claims, :map,
    default: nil,
    doc: "Clay.FitClaims.by_part/1, or nil where fit claims don't apply"

  attr :issues, :map,
    default: %{},
    doc:
      "what the last render said, by object id: its manifest row's \"warnings\", \"error\" and \"carve_failed\""

  attr :gaps, :map,
    default: %{},
    doc: "each fit carve's gap by id (Clay.Scene.Volume.gap/3), resolved with the scene"

  # The objects listed now are the default scene, not the user's, so only the problem shows.
  def objects_tab(%{scene_error: error} = assigns) when is_binary(error) do
    assigns = assign(assigns, problems: scene_problems(error))

    ~H"""
    <div id="objects-tab" class="k-on-surface flex-1 min-h-0 overflow-y-auto overscroll-contain">
      <div id="scene-broken" class="px-4 pb-8 space-y-5">
        <.empty_state title="This scene doesn't load" icon="hero-exclamation-triangle">
          Edits are paused, so nothing writes over it. The view shows the last good version.
          <:actions>
            <.button id="scene-fix" variant="filled" icon="hero-sparkles" phx-click="scene_fix">
              Ask {ChatOnly.agent_name()} to fix it
            </.button>
          </:actions>
        </.empty_state>
        <.group>
          <.disclosure
            id="scene-problems"
            title="What's wrong"
            subtitle={count(length(@problems), "problem")}
            icon="hero-information-circle"
          >
            <ul class="space-y-1.5 font-mono text-footnote text-label-2 break-words">
              <li :for={problem <- @problems}>{problem}</li>
            </ul>
          </.disclosure>
          <.list_row
            icon="hero-document-text"
            title="Open the scene file"
            href={
              Clay.Downloads.file_url(
                @project,
                Path.relative_to(Clay.Scene.path(@project), @project.dir)
              )
            }
            target="_blank"
            chevron
          />
          <.list_row
            :if={!ChatOnly.on?()}
            id="scene-reset"
            icon="hero-arrow-uturn-left"
            icon_tone="fail"
            title="Start over"
            subtitle="From the default scene"
            destructive
            popovertarget="scene-reset-sheet"
          />
        </.group>
        <.action_sheet
          id="scene-reset-sheet"
          title="Start over from the default scene?"
          message="The broken file is kept beside it, so nothing is lost."
          confirm_label="Start over"
          on_confirm="scene_reset"
        />
      </div>
    </div>
    """
  end

  def objects_tab(%{outliner_multi: true} = assigns) do
    object_list(assigns)
  end

  def objects_tab(%{selected_ids: [_, _ | _]} = assigns) do
    object_list(assigns)
  end

  def objects_tab(assigns) do
    case Enum.find(assigns.objects, &(&1.id == assigns.selected)) do
      %Object{role: "volume"} = volume ->
        volume_inspector(assign(assigns, :object, volume))

      %Object{role: role} = object when role != "source" ->
        inspector(assign(assigns, :object, object))

      _ ->
        object_list(assigns)
    end
  end

  defp object_list(assigns) do
    scene = %Scene{objects: assigns.objects}

    assigns =
      assign(assigns,
        scene: scene,
        # A plugin's source objects stay out of the tree: the object made from them stands
        # for them, and lists the volumes they bake in.
        rows: for(o <- assigns.objects, o.role != "source", do: listed_under(scene, o)) |> tree(),
        made: ClayWeb.PluginComponents.made(assigns.project, scene),
        can_fit: fit_possible?(assigns.objects),
        chat_only: ChatOnly.on?(),
        selected_set: MapSet.new(assigns.selected_ids),
        selected_count: length(assigns.selected_ids),
        can_boolean: boolean_ready?(scene, assigns.selected_ids)
      )

    ~H"""
    <div id="objects-tab" class="k-on-surface flex-1 min-h-0 overflow-y-auto overscroll-contain">
      <div class="px-4 pt-2 pb-8 space-y-5">
        <ChatOnly.hint_notice id="objects-chat-only" />
        <div :if={@objects != []} class="flex gap-2">
          <.button id="add-object" icon="hero-plus" disabled={@chat_only} phx-click={open_add()}>
            Add object
          </.button>
          <.button
            :if={@can_fit}
            id="check-fit"
            icon="hero-shield-check"
            loading={@fit == :running}
            disabled={@fit == :running or @chat_only}
            phx-click="check_fit"
          >
            Check fit
          </.button>
        </div>

        <.fit_card
          :if={@fit}
          fit={@fit}
          objects={@objects}
          stale={@fit_stale}
          focus={@fit_focus}
          pick={@fit_pick}
          selected={@selected}
        />

        <.empty_state :if={@objects == []} id="objects-empty" title="No objects yet" icon="k-clay">
          Add the part you print, what it holds, and what it mounts to. Or describe it to {ChatOnly.agent_name()}.
          <:actions>
            <.button
              id="add-object"
              variant="filled"
              icon="hero-plus"
              disabled={@chat_only}
              phx-click={open_add()}
            >
              Add object
            </.button>
            <.button id="objects-ask" icon="hero-sparkles" phx-click={ask_claude()}>
              Ask {ChatOnly.agent_name()}
            </.button>
          </:actions>
        </.empty_state>

        <.multi_select_bar
          :if={@selected_count >= 2}
          selected_ids={@selected_ids}
          selected_count={@selected_count}
          can_boolean={@can_boolean}
          boolean_busy={@boolean_busy}
          chat_only={@chat_only}
          scene={@scene}
        />

        <.group
          :if={@rows != []}
          id="outliner"
          phx-hook=".OutlinerMultiSelect"
          footer="Tap an object to edit it, or Shift-click to select multiple."
        >
          <%= for {obj, depth} <- @rows do %>
            <%= if obj.role == "volume" do %>
              <.volume_row
                volume={obj}
                depth={depth}
                scene={@scene}
                issues={@issues}
                selected={MapSet.member?(@selected_set, obj.id)}
              />
            <% else %>
              <.object_row
                object={obj}
                depth={depth}
                hardware={hardware_row(obj, @anchors, @objects)}
                made={@made[obj.id]}
                chat_only={@chat_only}
                selected={MapSet.member?(@selected_set, obj.id)}
              />
            <% end %>
          <% end %>
        </.group>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".OutlinerMultiSelect">
      export default {
        mounted() {
          this.onClick = e => {
            if (!e.shiftKey) return
            const hit = e.target.closest("button.obj-hit[data-select-id]")
            if (!hit) return
            e.preventDefault()
            e.stopPropagation()
            e.stopImmediatePropagation()
            this.pushEvent("select", {id: hit.dataset.selectId, shift: true})
          }
          this.el.addEventListener("click", this.onClick, {capture: true})
        },
        destroyed() {
          this.el.removeEventListener("click", this.onClick, {capture: true})
        }
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".FitCard">
      // The card sits at the top of the list. It comes into view when a check starts,
      // finishes or fails, and when the viewer's collision warning is tapped (data-focus),
      // but not on every patch (the stale flag flips with each edit).
      let shown = null
      export default {
        mounted() { this.reveal() },
        updated() { this.reveal() },
        reveal() {
          const key = `${this.el.dataset.key}|${this.el.dataset.focus}`
          if (key === shown) return
          shown = key
          const box = this.el.closest("#objects-tab")
          if (!box) return
          requestAnimationFrame(() => {
            const top = box.scrollTop + this.el.getBoundingClientRect().top - box.getBoundingClientRect().top - 12
            box.scrollTo({top: Math.max(0, top), behavior: "smooth"})
          })
        }
      }
    </script>
    """
  end

  # ".clay/scene.json: a; b" -> ["a", "b"]
  defp scene_problems(error) do
    error |> String.replace_prefix(".clay/scene.json: ", "") |> String.split("; ", trim: true)
  end

  # Chat, with the composer ready to type in.
  defp ask_claude, do: JS.push("tab", value: %{tab: "chat"}) |> JS.focus(to: "#composer")

  @doc "Opens the Add object sheet: in the browser at once, then on the server."
  def open_add, do: show_sheet("add-sheet") |> JS.push("sheet", value: %{sheet: "add"})

  attr :object, :any, required: true
  attr :depth, :integer, required: true

  attr :hardware, :any,
    default: nil,
    doc: "{\"2 × M3 x 12 button\", \"in Roof\"} for hardware: what to buy, where it goes"

  attr :made, :map, default: nil, doc: "ClayWeb.PluginComponents.made/2 of a derived object"
  attr :chat_only, :boolean, default: false
  attr :selected, :boolean, default: false

  # The whole row selects (a stretched button under the content); the eye sits above it.
  defp object_row(assigns) do
    o = assigns.object
    name = if assigns.hardware, do: elem(assigns.hardware, 0), else: o.name

    assigns =
      assign(assigns,
        name: name,
        subtitle:
          [
            assigns.hardware && elem(assigns.hardware, 1),
            o.role not in ["part", "hardware"] && role_short(o.role),
            !assigns.hardware && !assigns.made && o.anchor && "At #{humanize(o.anchor)}",
            assigns.made && "Made by #{assigns.made.title}",
            !o.visible && "Hidden"
          ]
          |> Enum.filter(& &1)
          |> Enum.join(" · ")
          |> blank_nil()
      )

    ~H"""
    <.list_row
      id={"row-#{@object.id}"}
      as="div"
      title={@name}
      subtitle={@subtitle}
      class="obj-row"
      style={"--depth: #{@depth}"}
      selected={@selected}
      data-hidden={!@object.visible}
    >
      <:leading>
        <button
          type="button"
          class="obj-hit"
          phx-click="select"
          phx-value-id={@object.id}
          data-select-id={@object.id}
          aria-label={"Edit #{@name}"}
        >
        </button>
        <.object_dot color={@object.color} role={@object.role} class="obj-dot" />
      </:leading>
      <:trailing>
        <.badge :if={@made && @made.stale} tone="warn" icon="hero-arrow-path-mini">Stale</.badge>
        <.icon_button
          icon={if @object.visible, do: "hero-eye", else: "hero-eye-slash"}
          label={if @object.visible, do: "Hide #{@name}", else: "Show #{@name}"}
          size="sm"
          tooltip={false}
          class="obj-eye"
          disabled={@chat_only}
          phx-click="toggle_visible"
          phx-value-id={@object.id}
        />
      </:trailing>
    </.list_row>
    """
  end

  attr :volume, :any, required: true
  attr :depth, :integer, required: true
  attr :scene, :any, required: true
  attr :issues, :map, required: true, doc: "what the last render said, by object id"
  attr :selected, :boolean, default: false

  # A volume row says what it does, or the first clause of what its last render said
  # (volume_status/3). Its kind's tile sits after the stretched button, which has to stay
  # the row's first child to take the tap (panels.css). No eye: a volume always acts on
  # its part.
  defp volume_row(%{scene: scene, volume: v} = assigns) do
    part = Scene.get(scene, Volume.of(scene, v))
    # The tree lists it under its part; the scene's copy keeps the parent that bakes it in.
    pinned = Scene.get(scene, v.id)
    status = volume_status(assigns.issues, scene, pinned)

    assigns =
      assign(assigns,
        tone: status.tone,
        subtitle:
          (status.said && first_clause(status.said)) ||
            volume_phrase(v, part) <> under(scene, pinned)
      )

    ~H"""
    <.list_row
      id={"row-#{@volume.id}"}
      as="div"
      title={@volume.name}
      subtitle={@subtitle}
      class="obj-row"
      style={"--depth: #{@depth}"}
      selected={@selected}
    >
      <:leading>
        <button
          type="button"
          class="obj-hit"
          phx-click="select"
          phx-value-id={@volume.id}
          data-select-id={@volume.id}
          aria-label={"Edit #{@volume.name}"}
        >
        </button>
        <span class="k-row-icon" data-tone={@tone}>
          <.glyph name={kind_glyph(@volume)} class="size-4.5" />
        </span>
      </:leading>
    </.list_row>
    """
  end

  attr :selected_ids, :list, required: true
  attr :selected_count, :integer, required: true
  attr :can_boolean, :boolean, required: true
  attr :boolean_busy, :boolean, required: true
  attr :chat_only, :boolean, required: true
  attr :scene, :any, required: true

  defp multi_select_bar(assigns) do
    first_name =
      with [id | _] <- assigns.selected_ids,
           %Object{name: n} <- Scene.get(assigns.scene, id),
           do: n,
           else: (_ -> "first part")

    second_name =
      with [_, id | _] <- assigns.selected_ids,
           %Object{name: n} <- Scene.get(assigns.scene, id),
           do: n,
           else: (_ -> "second part")

    assigns = assign(assigns, first_name: first_name, second_name: second_name)

    ~H"""
    <section id="multi-select-bar" class="obj-multi" aria-label="Multi-part selection">
      <div class="obj-multi-head">
        <span class="obj-multi-count">{@selected_count} parts selected</span>
        <.button
          id="multi-select-clear"
          variant="plain"
          size="sm"
          phx-click="select"
          phx-value-clear="true"
        >
          Clear
        </.button>
      </div>

      <div class="obj-multi-grid">
        <div class="obj-multi-axis-row">
          <span class="obj-axis" data-axis="x">X</span>
          <.button
            id="align-x-min"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="x"
            phx-value-mode="min"
          >
            Left
          </.button>
          <.button
            id="align-x-center"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="x"
            phx-value-mode="center"
          >
            Center
          </.button>
          <.button
            id="align-x-max"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="x"
            phx-value-mode="max"
          >
            Right
          </.button>
        </div>

        <div class="obj-multi-axis-row">
          <span class="obj-axis" data-axis="y">Y</span>
          <.button
            id="align-y-min"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="y"
            phx-value-mode="min"
          >
            Front
          </.button>
          <.button
            id="align-y-center"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="y"
            phx-value-mode="center"
          >
            Center
          </.button>
          <.button
            id="align-y-max"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="y"
            phx-value-mode="max"
          >
            Back
          </.button>
        </div>

        <div class="obj-multi-axis-row">
          <span class="obj-axis" data-axis="z">Z</span>
          <.button
            id="align-z-min"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="z"
            phx-value-mode="min"
          >
            Bottom
          </.button>
          <.button
            id="align-z-center"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="z"
            phx-value-mode="center"
          >
            Center
          </.button>
          <.button
            id="align-z-max"
            size="sm"
            variant="gray"
            disabled={@chat_only}
            phx-click="align_parts"
            phx-value-axis="z"
            phx-value-mode="max"
          >
            Top
          </.button>
        </div>
      </div>

      <div :if={@selected_count >= 3} class="obj-multi-actions">
        <.button
          id="distribute-x"
          size="sm"
          variant="gray"
          disabled={@chat_only}
          phx-click="distribute_parts"
          phx-value-axis="x"
        >
          Distribute X
        </.button>
        <.button
          id="distribute-y"
          size="sm"
          variant="gray"
          disabled={@chat_only}
          phx-click="distribute_parts"
          phx-value-axis="y"
        >
          Distribute Y
        </.button>
      </div>

      <div class="obj-multi-actions">
        <.button
          id="multi-snap-face"
          size="sm"
          variant="tinted"
          disabled={@chat_only}
          phx-click={JS.dispatch("clay:snap-face", to: "#viewer")}
        >
          Snap to face
        </.button>
      </div>

      <div :if={@can_boolean} class="obj-multi-actions">
        <.button
          id="boolean-union"
          size="sm"
          variant="tinted"
          icon="k-add"
          loading={@boolean_busy}
          disabled={@chat_only or @boolean_busy}
          phx-click="boolean_parts"
          phx-value-op="union"
        >
          Merge parts (Union)
        </.button>
        <.button
          id="boolean-subtract"
          size="sm"
          variant="gray"
          icon="k-carve"
          loading={@boolean_busy}
          disabled={@chat_only or @boolean_busy}
          title={"Cut #{@second_name} out of #{@first_name}"}
          phx-click="boolean_parts"
          phx-value-op="subtract"
        >
          Cut with second part
        </.button>
      </div>
    </section>
    """
  end

  defp boolean_ready?(scene, [a, b]) when a != b do
    with %Object{role: r1} = o1 <- Scene.get(scene, a),
         %Object{role: r2} = o2 <- Scene.get(scene, b) do
      r1 in ~w(part fixture) and r2 in ~w(part fixture) and not Clay.Laser.part?(o1) and
        not Clay.Laser.part?(o2)
    else
      _ -> false
    end
  end

  defp boolean_ready?(_scene, _ids), do: false

  # A volume a plugin's source carries lists under the part made from it.
  defp listed_under(scene, %Object{role: "volume"} = v), do: %{v | parent: Volume.of(scene, v)}
  defp listed_under(_scene, o), do: o

  # " · under Surface texture": that plugin's result already has this volume's cut.
  defp under(scene, %Object{parent: parent}) do
    case Scene.derived_from(scene, parent) do
      %Object{derived: %{"plugin" => plugin}} -> " · under #{plugin_title(plugin)}"
      nil -> ""
    end
  end

  defp plugin_title(plugin), do: (Clay.Plugins.get(plugin) || %{})["title"] || plugin

  # A screw row reads as what to buy, "2 × M3 x 12 button", and where it goes, since
  # the catalog title ("M3 x 12 mm button head screw") is cut off on a phone and
  # its glob anchor (roof_screw_*) means nothing to the user.
  defp hardware_row(
         %{role: "hardware", source: %{"type" => "hardware"} = source} = o,
         anchors,
         objects
       ) do
    names = Map.get(anchors, o.parent, [])

    count =
      if Clay.Scene.glob?(o.anchor) do
        prefix = String.trim_trailing(o.anchor, "*")
        names |> Enum.count(&String.starts_with?(&1, prefix)) |> max(1)
      else
        1
      end

    parent = Enum.find_value(objects, &(&1.id == o.parent && &1.name))
    {Clay.Hardware.label(source, count), if(parent, do: "In #{parent}", else: o.name)}
  end

  defp hardware_row(_o, _anchors, _objects), do: nil

  ## The inspector (pushed in place of the list)

  # Ordered for a phone: who it is, whether it prints and fits, its size and place;
  # rotation and motion fold away. A fixture leads with how it comes out of its part.
  defp inspector(assigns) do
    o = assigns.object
    frames = assigns.frames || SceneActions.frames(nil, nil, nil)
    scene = %Scene{objects: assigns.objects}
    made = ClayWeb.PluginComponents.made(assigns.project, scene)

    assigns =
      assign(assigns,
        frames: frames,
        bbox: assigns.bboxes[o.id],
        parents: parent_options(assigns.objects, o),
        parent_name: Enum.find_value(assigns.objects, &(&1.id == o.parent && &1.name)),
        anchor_names: Map.get(assigns.anchors, o.parent, []),
        entry: library_entry(assigns.library, o.source),
        keyframes: SceneActions.keyframes(o),
        position: SceneActions.position(o, frames),
        rotation: SceneActions.vec3(o.transform["rotate"]),
        turned_frame: SceneActions.turned?(frames.frame),
        scad?: o.source["type"] == "scad",
        made: made[o.id],
        source_volumes: Volume.on_sources(scene, o.id),
        part_volumes:
          if(o.role == "part",
            do: Volume.on(scene, o.id) ++ Volume.on_sources(scene, o.id),
            else: []
          ),
        any_volumes?: Enum.any?(assigns.objects, &(&1.role == "volume")),
        laser?: Clay.Laser.part?(o),
        quick_actions?: o.role in ~w(part fixture context reference),
        can_flatten?: SceneActions.can_flatten_bottom?(o),
        check_fit?: fit_possible?(assigns.objects) and o.role in ~w(part fixture context),
        result: assigns.printability[o.id],
        chat_only: ChatOnly.on?()
      )

    ~H"""
    <div id="objects-tab" class="k-on-surface flex-1 min-h-0 flex flex-col">
      <.nav_bar class="shrink-0">
        <:leading>
          <.button
            id="inspector-back"
            variant="plain"
            icon="hero-chevron-left-mini"
            class="-ml-1 px-1"
            phx-click={JS.push("select", value: %{id: @object.id})}
          >
            Objects
          </.button>
        </:leading>
        <:trailing>
          <.menu id="object-menu" label={"Actions for #{@object.name}"} variant="gray" size="sm">
            <:header :if={@chat_only}>{ChatOnly.hint()}</:header>
            <:item
              icon="hero-document-duplicate"
              label="Duplicate"
              disabled={@chat_only}
              phx-click="duplicate"
              phx-value-id={@object.id}
            />
            <:item
              icon={if @object.visible, do: "hero-eye-slash", else: "hero-eye"}
              label={if @object.visible, do: "Hide", else: "Show"}
              disabled={@chat_only}
              phx-click="toggle_visible"
              phx-value-id={@object.id}
            />
            <:item
              :if={@object.role == "part"}
              id={"texture-#{@object.id}"}
              icon="hero-squares-2x2"
              label="Texture"
              phx-click="texture_open"
              phx-value-id={@object.id}
            />
            <:item
              :if={@object.role == "part"}
              id="object-menu-colors"
              icon="k-bucket"
              label="Colors"
              phx-click="color_open"
              phx-value-id={@object.id}
            />
            <:item
              :if={@object.role == "part"}
              id="curve-split-open"
              icon="hero-scissors"
              label="Split off a piece"
              phx-click="curve_split_open"
              phx-value-id={@object.id}
            />
            <:item
              id={"delete-#{@object.id}"}
              icon="hero-trash"
              label="Delete"
              destructive
              disabled={@chat_only}
              phx-click="delete"
              phx-value-id={@object.id}
            />
          </.menu>
        </:trailing>
      </.nav_bar>

      <div
        id={"panel-#{@object.id}"}
        class="flex-1 min-h-0 overflow-y-auto overscroll-contain px-4 pb-10"
      >
        <.form
          for={%{}}
          id={"object-form-#{@object.id}"}
          phx-change="object_change"
          phx-submit="object_change"
          class="space-y-6"
        >
          <input type="hidden" name="object_id" value={@object.id} />
          <ChatOnly.hint_notice id={"inspector-chat-only-#{@object.id}"} />

          <div class="flex items-center gap-3 pt-1">
            <ChatOnly.fieldset>
              <.color_well
                id={"color-#{@object.id}"}
                name="color"
                value={well_color(@object)}
                label={"Color of #{@object.name}"}
              />
            </ChatOnly.fieldset>
            <div class="min-w-0 flex-1">
              <input
                type="text"
                name="name"
                value={@object.name}
                phx-debounce="blur"
                autocomplete="off"
                enterkeyhint="done"
                aria-label="Name"
                class="obj-name"
                disabled={@chat_only}
              />
              <p class="text-subhead text-label-2 truncate">
                {identity_line(@object, @entry, @made)}
              </p>
            </div>
            <.button
              :if={@scad?}
              size="sm"
              trailing_icon="hero-chevron-right-mini"
              phx-click="tune_object"
              phx-value-id={@object.id}
            >
              Tune
            </.button>
          </div>

          <div
            :if={!@chat_only}
            id={"quick-swatches-#{@object.id}"}
            class="obj-swatches"
            role="group"
            aria-label={"Quick filament colors for #{@object.name}"}
          >
            <button
              :for={swatch <- Clay.Filaments.popular()}
              type="button"
              id={"swatch-#{@object.id}-#{String.trim_leading(swatch["color"], "#")}"}
              class="obj-swatch k-focus"
              style={"--swatch: #{swatch["color"]}"}
              aria-label={"#{swatch["line"]} #{swatch["name"]}"}
              aria-pressed={to_string(String.downcase(well_color(@object)) == swatch["color"])}
              title={"#{swatch["line"]} #{swatch["name"]} (#{swatch["color"]})"}
              phx-click="quick_color"
              phx-value-id={@object.id}
              phx-value-color={swatch["color"]}
            >
            </button>
            <span class="obj-swatch-hex">{well_color(@object)}</span>
          </div>

          <.notice
            :if={@made && @made.stale}
            id={"stale-#{@object.id}"}
            tone="warn"
            title="Out of date"
          >
            {stale_words(@made.title, @source_volumes)}
            <:action>
              <.button
                size="sm"
                variant="tinted"
                disabled={@chat_only}
                phx-click="plugin_rerun"
                phx-value-id={@object.id}
              >
                Re-run
              </.button>
            </:action>
          </.notice>

          <.group :if={@object.role == "part" or @check_fit?} id={"checks-#{@object.id}"}>
            <.printability_row
              :if={@object.role == "part"}
              id={@object.id}
              result={@result}
              project={@project}
              laser={Clay.Laser.part?(@object)}
              chat_only={@chat_only}
            />
            <.fit_row
              :if={@check_fit?}
              id={@object.id}
              fit={@fit}
              stale={@fit_stale}
              objects={@objects}
              chat_only={@chat_only}
            />
            <ClayWeb.FitClaimComponents.claim_row
              :if={@object.role == "part" and @fit_claims}
              id={@object.id}
              claim={@fit_claims[@object.id]}
            />
          </.group>

          <.group
            :if={@quick_actions?}
            id={"quick-actions-#{@object.id}"}
            header="Quick actions"
          >
            <div class="obj-quick-grid">
              <.button
                id={"drop-to-bed-#{@object.id}"}
                size="sm"
                variant="gray"
                icon="k-drop-bed"
                disabled={@chat_only}
                title="Seat lowest point flush on Z = 0"
                phx-click="drop_to_bed"
                phx-value-id={@object.id}
              >
                Drop to bed
              </.button>
              <.button
                id={"center-on-bed-#{@object.id}"}
                size="sm"
                variant="gray"
                icon="k-center-bed"
                disabled={@chat_only}
                title="Center at X = 0, Y = 0 and seat on Z = 0"
                phx-click="center_on_bed"
                phx-value-id={@object.id}
              >
                Center
              </.button>
              <.button
                id={"duplicate-quick-#{@object.id}"}
                size="sm"
                variant="gray"
                icon="hero-document-duplicate"
                disabled={@chat_only}
                title="Duplicate beside original (⌘D)"
                phx-click="duplicate"
                phx-value-id={@object.id}
              >
                Duplicate
              </.button>
              <.button
                :if={@can_flatten?}
                id={"flatten-bottom-#{@object.id}"}
                size="sm"
                variant="gray"
                icon="k-flatten"
                disabled={@chat_only}
                title="Trim ragged base cleanly flat onto Z = 0"
                phx-click="flatten_bottom"
                phx-value-id={@object.id}
              >
                Flatten base
              </.button>
            </div>
            <div class="obj-mirror-row" role="group" aria-label="Mirror">
              <span class="obj-mirror-label">
                <.glyph name="k-mirror" class="size-4" />
                <span>Mirror</span>
              </span>
              <div class="obj-mirror-axes">
                <.button
                  :for={axis <- ~w(x y z)}
                  id={"mirror-#{axis}-#{@object.id}"}
                  size="sm"
                  variant="gray"
                  disabled={@chat_only}
                  aria-label={"Mirror #{String.upcase(axis)}"}
                  phx-click="mirror_object"
                  phx-value-id={@object.id}
                  phx-value-axis={axis}
                >
                  <span class="obj-axis-badge" data-axis={axis}>{String.upcase(axis)}</span>
                </.button>
              </div>
            </div>
          </.group>

          <%!-- Volumes group: outside ChatOnly.fieldset so rows still select and the menu
               still opens with the hosted hint + disabled items. --%>
          <.group
            :if={@object.role == "part" and !@laser?}
            id={"volumes-#{@object.id}"}
            aria-label={"Changes to the #{@object.name}"}
            footer={!@any_volumes? && volumes_empty_footer(@object)}
          >
            <.list_row
              :for={v <- @part_volumes}
              id={"part-volume-#{v.id}"}
              title={v.name}
              subtitle={volume_row_subtitle(v, @object, @issues, %Scene{objects: @objects})}
              icon={kind_glyph(v)}
              icon_tone={volume_status(@issues, %Scene{objects: @objects}, v).tone}
              chevron
              phx-click="select"
              phx-value-id={v.id}
            />
            <.menu
              id={"volume-add-menu-#{@object.id}"}
              label="Carve, add or mark"
              placement="bottom-start"
              class="k-row k-row-lead w-full text-left"
            >
              <:trigger>
                <span class="k-row-icon" data-tone="tint">
                  <.glyph name="hero-plus" class="size-4.5" />
                </span>
                <span class="k-row-body">
                  <span class="k-row-title">Carve, add or mark</span>
                </span>
                <.glyph name="hero-chevron-right-mini" class="k-row-chev size-5" />
              </:trigger>
              <:header :if={@chat_only}>{ChatOnly.hint()}</:header>
              <:item
                id={"volume-add-#{@object.id}-carve"}
                icon="k-carve"
                label="Carve a hole"
                disabled={@chat_only}
                phx-click={seat_volume_js(@object.id, "carve")}
              />
              <:item
                :if={"add" in Volume.kinds()}
                id={"volume-add-#{@object.id}-add"}
                icon="k-add"
                label="Add a block"
                disabled={@chat_only}
                phx-click={seat_volume_js(@object.id, "add")}
              />
              <:item
                :if={"settings" in Volume.kinds()}
                id={"volume-add-#{@object.id}-settings"}
                icon="k-zone"
                label="Print stronger here"
                disabled={@chat_only}
                phx-click={seat_volume_js(@object.id, "settings")}
              />
              <:item
                :if={"supports" in Volume.kinds()}
                id={"volume-add-#{@object.id}-supports"}
                icon="k-supports"
                label="Supports here"
                disabled={@chat_only}
                phx-click={seat_volume_js(@object.id, "supports")}
              />
              <:item
                :if={"no_supports" in Volume.kinds()}
                id={"volume-add-#{@object.id}-no_supports"}
                icon="k-no-supports"
                label="No supports here"
                disabled={@chat_only}
                phx-click={seat_volume_js(@object.id, "no_supports")}
              />
            </.menu>
          </.group>

          <%!-- A fixture is there to come out of its part: its clearance and path lead. --%>
          <ChatOnly.fieldset class="space-y-6">
            <.group
              :if={@object.role == "fixture"}
              header="Fit"
              footer="Parts that hold it leave this gap around it."
            >
              <.list_row title="Clearance">
                <:trailing>
                  <.number_field
                    id={"clearance-#{@object.id}"}
                    name="clearance"
                    value={num(@object.clearance || Object.default_clearance())}
                    step="0.05"
                    min="0"
                    unit="mm"
                    label="Clearance"
                    phx-debounce="500"
                  />
                </:trailing>
              </.list_row>
            </.group>
            <.motion_group
              :if={@object.role == "fixture"}
              object={@object}
              keyframes={@keyframes}
              frames={@frames}
            />

            <.size_group
              object={@object}
              source={@object.source}
              entry={@entry}
              bbox={@bbox}
            />

            <.group
              header="Placement"
              footer={placement_note(@object, @parent_name, @anchor_names, @turned_frame)}
            >
              <.list_row title="Pinned to">
                <:trailing>
                  <.picker
                    name="parent"
                    value={@object.parent || ""}
                    options={[{"Nothing", ""} | @parents]}
                    label="Pinned to"
                  />
                </:trailing>
              </.list_row>
              <.list_row :if={@object.parent && (@anchor_names != [] or @object.anchor)} title="At">
                <:trailing>
                  <.picker
                    name="anchor"
                    value={@object.anchor || ""}
                    options={anchor_options(@parent_name, @anchor_names, @object.anchor)}
                    label="Anchor"
                  />
                </:trailing>
              </.list_row>
              <.axis_row
                :for={{axis, i} <- Enum.with_index(SceneActions.axes())}
                id={@object.id}
                field={"t#{axis}"}
                axis={axis}
                value={Enum.at(@position, i)}
                step={1}
                unit="mm"
              />
            </.group>

            <.group>
              <.disclosure
                id={"rotation-#{@object.id}"}
                title="Rotation"
                icon="k-rotate"
              >
                <:trailing>
                  <span class="text-subhead">{Enum.map_join(@rotation, " ", &"#{num(&1)}°")}</span>
                </:trailing>
                <div class="-mx-4 -mb-3.5">
                  <.axis_row
                    :for={{axis, i} <- Enum.with_index(SceneActions.axes())}
                    id={@object.id}
                    field={"r#{axis}"}
                    axis={axis}
                    value={Enum.at(@rotation, i)}
                    step={5}
                    unit="°"
                  />
                </div>
              </.disclosure>
              <.disclosure
                :if={@object.role in ["part", "context"]}
                id={"motion-#{@object.id}"}
                title="Motion"
                icon="k-motion"
                open={@keyframes != []}
              >
                <:trailing><span class="text-subhead">{steps_label(@keyframes)}</span></:trailing>
                <.motion_steps
                  object={@object}
                  keyframes={@keyframes}
                  frames={@frames}
                  turned={SceneActions.turned?(@frames.world)}
                />
              </.disclosure>
            </.group>

            <.group header="Role" footer={role_hint(@object.role)}>
              <.list_row title="Role">
                <:trailing>
                  <.picker
                    name="role"
                    value={@object.role}
                    options={Enum.map(Object.pickable_roles(), &{role_short(&1), &1})}
                    label="Role"
                  />
                </:trailing>
              </.list_row>
            </.group>
          </ChatOnly.fieldset>
        </.form>
      </div>
    </div>
    """
  end

  # A volume's editable inspector: what it does, its form & size, fit (carves),
  # placement & rotation, notices, plus Duplicate and Delete. Back goes to its part.
  # Hosted renders the fields disabled inside ChatOnly.fieldset with the hint.
  defp volume_inspector(assigns) do
    v = assigns.object
    frames = assigns.frames || SceneActions.frames(nil, nil, nil)
    scene = %Scene{objects: assigns.objects}
    part = Scene.get(scene, Volume.of(scene, v))
    host = Scene.get(scene, v.parent)
    status = volume_status(assigns.issues, scene, v)
    warnings = List.wrap(assigns.issues[v.id]["warnings"])
    {fit_label, does} = fit_words(assigns.gaps[v.id], v, part, host)
    kind = v.volume["kind"]
    settings = if kind == "settings", do: v.volume["settings"] || %{}, else: %{}
    preset = if kind == "settings", do: Volume.preset(settings), else: nil
    effect = if kind == "settings", do: preset, else: kind
    anchor_names = Map.get(assigns.anchors, v.parent, [])

    subtitle =
      case warnings do
        [first | _] -> first_clause(first)
        [] -> volume_phrase(v, part)
      end

    assigns =
      assign(assigns,
        part: part,
        kind: kind,
        effect: effect,
        preset: preset,
        settings: settings,
        tone: status.tone,
        subtitle: subtitle,
        warnings: warnings,
        failed: status.failed,
        delete?: status.delete?,
        fit_label: fit_label,
        does: does,
        fit_footer: volume_fit_footer(assigns.gaps[v.id], v),
        dims: primitive_dims(v.source, v.source["shape"]),
        anchor_names: anchor_names,
        position: SceneActions.position(v, frames),
        rotation: SceneActions.vec3(v.transform["rotate"]),
        turned_frame: SceneActions.turned?(frames.frame),
        chat_only: ChatOnly.on?()
      )

    ~H"""
    <div id="objects-tab" class="k-on-surface flex-1 min-h-0 flex flex-col">
      <.nav_bar class="shrink-0">
        <:leading>
          <.button
            id="inspector-back"
            variant="plain"
            icon="hero-chevron-left-mini"
            class="-ml-1 px-1"
            phx-click={JS.push("select", value: %{id: @part.id})}
          >
            {@part.name}
          </.button>
        </:leading>
        <:trailing>
          <.menu id="object-menu" label={"Actions for #{@object.name}"} variant="gray" size="sm">
            <:header :if={@chat_only}>{ChatOnly.hint()}</:header>
            <:item
              id={"duplicate-#{@object.id}"}
              icon="hero-document-duplicate"
              label="Duplicate"
              disabled={@chat_only}
              phx-click="duplicate"
              phx-value-id={@object.id}
            />
            <:item
              id={"delete-#{@object.id}"}
              icon="hero-trash"
              label="Delete"
              destructive
              disabled={@chat_only}
              phx-click="delete"
              phx-value-id={@object.id}
            />
          </.menu>
        </:trailing>
      </.nav_bar>

      <div
        id={"panel-#{@object.id}"}
        class="flex-1 min-h-0 overflow-y-auto overscroll-contain px-4 pb-10"
      >
        <.form
          for={%{}}
          id={"object-form-#{@object.id}"}
          phx-change="object_change"
          phx-submit="object_change"
          class="space-y-6"
        >
          <input type="hidden" name="object_id" value={@object.id} />
          <ChatOnly.hint_notice id={"inspector-chat-only-#{@object.id}"} />

          <div class="flex items-center gap-3 pt-1">
            <span class="k-row-icon obj-volume-tile" data-tone={@tone}>
              <.glyph name={kind_glyph(@object)} class="size-5" />
            </span>
            <div class="min-w-0 flex-1">
              <input
                type="text"
                name="name"
                value={@object.name}
                phx-debounce="blur"
                autocomplete="off"
                enterkeyhint="done"
                aria-label="Name"
                class="obj-name"
                disabled={@chat_only}
              />
              <p class="text-subhead text-label-2 truncate">{@subtitle}</p>
            </div>
            <.button
              id={"duplicate-quick-#{@object.id}"}
              size="sm"
              variant="gray"
              icon="hero-document-duplicate"
              disabled={@chat_only}
              title="Duplicate (⌘D)"
              phx-click="duplicate"
              phx-value-id={@object.id}
            >
              Duplicate
            </.button>
          </div>

          <.notice :for={warning <- @warnings} tone="warn">{warning}</.notice>
          <.notice :if={@failed} id={"volume-failed-#{@object.id}"} tone="fail">
            {@failed}
            <:action :if={@delete?}>
              <.button
                size="sm"
                variant="tinted"
                disabled={@chat_only}
                phx-click="delete"
                phx-value-id={@object.id}
              >
                Delete {@object.name}
              </.button>
            </:action>
          </.notice>

          <ChatOnly.fieldset class="space-y-6">
            <.group header="What it does" footer={@does}>
              <.list_row title="What it does">
                <:trailing>
                  <.picker
                    id={"volume-effect-#{@object.id}"}
                    name="volume[effect]"
                    value={@effect}
                    options={volume_effect_options(@effect)}
                    label="What it does"
                  />
                </:trailing>
              </.list_row>
            </.group>

            <.group :if={@kind == "settings"}>
              <.disclosure
                id={"volume-settings-#{@object.id}"}
                title="More"
                icon="k-zone"
                open={@preset == "custom"}
              >
                <:trailing>
                  <span class="text-subhead">{settings_summary(@settings)}</span>
                </:trailing>
                <div class="-mx-4 -mb-3.5">
                  <.list_row title="Walls">
                    <:trailing>
                      <.number_field
                        id={"setting-wall_loops-#{@object.id}"}
                        name="volume[settings][wall_loops]"
                        value={@settings["wall_loops"]}
                        placeholder="Default"
                        min="1"
                        max="20"
                        step="1"
                        label="Walls"
                        phx-debounce="400"
                      />
                    </:trailing>
                  </.list_row>
                  <.list_row title="Infill">
                    <:trailing>
                      <.number_field
                        id={"setting-sparse_infill_density-#{@object.id}"}
                        name="volume[settings][sparse_infill_density]"
                        value={@settings["sparse_infill_density"]}
                        placeholder="Default"
                        min="0"
                        max="100"
                        step="5"
                        unit="%"
                        label="Infill"
                        phx-debounce="400"
                      />
                    </:trailing>
                  </.list_row>
                  <.list_row title="Infill pattern">
                    <:trailing>
                      <.picker
                        id={"setting-sparse_infill_pattern-#{@object.id}"}
                        name="volume[settings][sparse_infill_pattern]"
                        value={@settings["sparse_infill_pattern"] || ""}
                        options={infill_pattern_options()}
                        label="Infill pattern"
                      />
                    </:trailing>
                  </.list_row>
                  <.list_row title="Top layers">
                    <:trailing>
                      <.number_field
                        id={"setting-top_shell_layers-#{@object.id}"}
                        name="volume[settings][top_shell_layers]"
                        value={@settings["top_shell_layers"]}
                        placeholder="Default"
                        min="0"
                        max="30"
                        step="1"
                        label="Top layers"
                        phx-debounce="400"
                      />
                    </:trailing>
                  </.list_row>
                  <.list_row title="Bottom layers">
                    <:trailing>
                      <.number_field
                        id={"setting-bottom_shell_layers-#{@object.id}"}
                        name="volume[settings][bottom_shell_layers]"
                        value={@settings["bottom_shell_layers"]}
                        placeholder="Default"
                        min="0"
                        max="30"
                        step="1"
                        label="Bottom layers"
                        phx-debounce="400"
                      />
                    </:trailing>
                  </.list_row>
                </div>
              </.disclosure>
            </.group>

            <.group header="Size">
              <.list_row title="Form">
                <:trailing>
                  <.picker
                    id={"volume-shape-#{@object.id}"}
                    name="src[shape]"
                    value={@object.source["shape"]}
                    options={[{"Box", "box"}, {"Cylinder", "cylinder"}, {"Sphere", "sphere"}]}
                    label="Form"
                  />
                </:trailing>
              </.list_row>
              <div class="obj-dims">
                <label :for={{key, label, value} <- @dims}>
                  <span>{label}</span>
                  <.number_field
                    id={"dim-#{key}-#{@object.id}"}
                    name={"src[#{key}]"}
                    value={num(value)}
                    min="0.5"
                    step="0.5"
                    unit="mm"
                    label={label}
                    class="w-full"
                    phx-debounce="500"
                  />
                </label>
              </div>
            </.group>

            <.group :if={@kind == "carve"} header="Fit" footer={@fit_footer}>
              <.list_row title="Fit">
                <:trailing>
                  <.picker
                    id={"volume-fit-#{@object.id}"}
                    name="volume[fit]"
                    value={@object.volume["fit"] || ""}
                    options={[
                      {"Exact size", ""},
                      {"Press fit", "press"},
                      {"Slides in", "slip"},
                      {"Loose", "free"}
                    ]}
                    label="Fit"
                  />
                </:trailing>
              </.list_row>
            </.group>

            <.group
              header="Placement"
              footer={placement_note(@object, @part.name, @anchor_names, @turned_frame)}
            >
              <.list_row :if={@anchor_names != [] or @object.anchor} title="At">
                <:trailing>
                  <.picker
                    id={"volume-anchor-#{@object.id}"}
                    name="anchor"
                    value={@object.anchor || ""}
                    options={anchor_options(@part.name, @anchor_names, @object.anchor)}
                    label="At"
                  />
                </:trailing>
              </.list_row>
              <.axis_row
                :for={{axis, i} <- Enum.with_index(SceneActions.axes())}
                id={@object.id}
                field={"t#{axis}"}
                axis={axis}
                value={Enum.at(@position, i)}
                step={1}
                unit="mm"
              />
            </.group>

            <.group>
              <.disclosure
                id={"rotation-#{@object.id}"}
                title="Rotation"
                icon="k-rotate"
              >
                <:trailing>
                  <span class="text-subhead">{Enum.map_join(@rotation, " ", &"#{num(&1)}°")}</span>
                </:trailing>
                <div class="-mx-4 -mb-3.5">
                  <.axis_row
                    :for={{axis, i} <- Enum.with_index(SceneActions.axes())}
                    id={@object.id}
                    field={"r#{axis}"}
                    axis={axis}
                    value={Enum.at(@rotation, i)}
                    step={5}
                    unit="°"
                  />
                </div>
              </.disclosure>
            </.group>
          </ChatOnly.fieldset>
        </.form>
      </div>
    </div>
    """
  end

  defp volumes_empty_footer(%Object{source: %{"type" => "scad"}, name: name}),
    do:
      "Carve a hole or add a block. They stay when the #{name}'s code changes. Or mark where it prints stronger."

  defp volumes_empty_footer(_o),
    do: "Carve a hole or add a block. Or mark where it prints stronger."

  defp volume_effect_options(current) do
    base = [
      {"Carves", "carve"},
      {"Adds", "add"},
      {"Prints stronger", "stronger"},
      {"Prints solid", "solid"},
      {"Prints lighter", "lighter"}
    ]

    custom = if current == "custom", do: [{"Prints differently", "custom"}], else: []

    supports = [
      {"Supports here", "supports"},
      {"No supports here", "no_supports"}
    ]

    base ++ custom ++ supports
  end

  defp infill_pattern_options do
    [{"Default", ""} | Enum.map(Volume.infill_patterns(), &{pattern_label(&1), &1})]
  end

  defp pattern_label("3dhoneycomb"), do: "3D Honeycomb"
  defp pattern_label("adaptivecubic"), do: "Adaptive cubic"
  defp pattern_label("zig-zag"), do: "Zig-zag"
  defp pattern_label(p), do: String.capitalize(p)

  defp settings_summary(settings) do
    [
      settings["wall_loops"] && "#{settings["wall_loops"]} walls",
      settings["sparse_infill_density"] && "#{num(settings["sparse_infill_density"])}% infill"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp seat_volume_js(parent, kind),
    do: JS.dispatch("clay:seat", to: "#viewer", detail: %{parent: parent, kind: kind})

  defp volume_row_subtitle(v, part, issues, scene) do
    status = volume_status(issues, scene, v)
    (status.said && first_clause(status.said)) || volume_phrase(v, part) <> under(scene, v)
  end

  defp volume_fit_footer(%{g: g, hole: hole, source: source}, v) when g > 0 do
    fit = v.volume["fit"]

    across =
      if v.source["shape"] == "cylinder" and hole != 0,
        do: " and #{fit_mm(abs(hole))} mm #{if hole > 0, do: "wider", else: "narrower"} across",
        else: ""

    from =
      cond do
        source == :measured -> "Measured on your printer"
        fit == "press" -> "Clay's default: press fit not measured yet"
        true -> "Clay's default until you measure a fit"
      end

    "#{from}: #{fit_mm(g)} mm bigger each side#{across}."
  end

  defp volume_fit_footer(_gap, _v), do: "Clay cuts exactly this size."

  # A volume's kind: its verb and its glyph.
  defp kind_word(%Object{volume: %{"kind" => "carve"}}), do: "Carves"
  defp kind_word(%Object{volume: %{"kind" => "add"}}), do: "Adds"
  defp kind_word(%Object{volume: %{"kind" => "settings"}}), do: "Prints stronger"
  defp kind_word(%Object{volume: %{"kind" => "supports"}}), do: "Supports here"
  defp kind_word(%Object{volume: %{"kind" => "no_supports"}}), do: "No supports here"

  defp kind_glyph(%Object{volume: %{"kind" => "carve"}}), do: "k-carve"
  defp kind_glyph(%Object{volume: %{"kind" => "add"}}), do: "k-add"
  defp kind_glyph(%Object{volume: %{"kind" => "settings"}}), do: "k-zone"
  defp kind_glyph(%Object{volume: %{"kind" => "supports"}}), do: "k-supports"
  defp kind_glyph(%Object{volume: %{"kind" => "no_supports"}}), do: "k-no-supports"

  # "Carves the Stand", "Adds to the Stand", "Prints stronger here", "Supports here":
  # a volume's identity line and its row's subtitle, never role_short/1.
  defp volume_phrase(%Object{volume: %{"kind" => "add"}}, %Object{} = part),
    do: "Adds to the #{part.name}"

  defp volume_phrase(%Object{volume: %{"kind" => "settings", "settings" => s}}, _part) do
    case Volume.preset(s) do
      "stronger" -> "Prints stronger here"
      "solid" -> "Prints solid here"
      "lighter" -> "Prints lighter here"
      _ -> "Prints differently here"
    end
  end

  defp volume_phrase(%Object{volume: %{"kind" => "supports"}}, _part), do: "Supports here"
  defp volume_phrase(%Object{volume: %{"kind" => "no_supports"}}, _part), do: "No supports here"
  defp volume_phrase(%Object{} = v, %Object{} = part), do: "#{kind_word(v)} the #{part.name}"

  # What a volume's last render said, from its own manifest row and its parent's, which
  # bakes it in (its part, or the plugin's source that carries it): `said` stands in for its
  # row's subtitle (its own error, else its own first warning, else its parent's error)
  # and `failed` is its inspector's notice (its own error, else its parent's). Delete is
  # offered only where deleting the volume clears the failure: its own error, a bake that
  # failed on its parent's only volume, or a parent error that leads with its name, as
  # Clay's errors about one volume do ("Hole lost its spot: ..."). Any other error there
  # is the part's to fix, so it shows only its first clause.
  defp volume_status(issues, scene, %Object{parent: parent} = v) do
    own = issues[v.id] || %{}
    host = issues[parent] || %{}

    {failed, delete?} =
      cond do
        is_binary(own["error"]) ->
          {own["error"], true}

        is_binary(host["error"]) ->
          if (host["carve_failed"] == true and length(Volume.on(scene, parent)) == 1) or
               String.starts_with?(host["error"], "#{v.name || v.id} "),
             do: {host["error"], true},
             else: {first_clause(host["error"]), false}

        true ->
          {nil, false}
      end

    {tone, said} =
      case {own, failed} do
        {%{"error" => error}, _} when is_binary(error) -> {"fail", error}
        {%{"warnings" => [warning | _]}, _} -> {"warn", warning}
        {_, nil} -> {"neutral", nil}
        {_, failed} -> {"fail", failed}
      end

    %{tone: tone, said: said, failed: failed, delete?: delete?}
  end

  defp first_clause(text), do: text |> String.split(~r/[:.](\s|$)/, parts: 2) |> hd()

  @fit_labels %{"press" => "Press fit", "slip" => "Slides in", "free" => "Loose"}
  @fit_verbs %{"press" => "presses in", "slip" => "slides in", "free" => "sits loose"}

  # {the fit's label, what the volume does}: for a carve, the fit `gap` it grows by, as
  # Sources.primitive_body/2 cuts it, and where that came from. A gap of 0 cuts it exactly.
  # An add takes no fit, and keeps open only what the code of its `host`, the object it is
  # baked into, cuts with the Clay library (docs/SCENES.md, "Protected cuts (R)"). Only a
  # scad host that no plugin made has such cuts, so any other host keeps nothing open.
  defp fit_words(_gap, %Object{volume: %{"kind" => "add"}}, part, host),
    do: {nil, "Joins the #{part.name}. #{kept_open(part, host)}"}

  defp fit_words(_gap, %Object{volume: %{"kind" => "settings", "settings" => s}}, _part, _host) do
    text =
      case Volume.preset(s) do
        "stronger" ->
          "Thicker walls and denser inside here. It looks the same; it costs grams."

        "solid" ->
          "100% solid inside here. It looks the same; it costs grams."

        "lighter" ->
          "Fewer walls and lighter infill inside here. It looks the same; it saves grams."

        _ ->
          "Prints with custom wall and infill settings inside here in Bambu Studio."
      end

    {nil, text}
  end

  defp fit_words(_gap, %Object{volume: %{"kind" => "supports"}}, _part, _host),
    do: {nil, "Bambu Studio adds supports inside this."}

  defp fit_words(_gap, %Object{volume: %{"kind" => "no_supports"}}, _part, _host),
    do: {nil, "Bambu Studio leaves supports out inside this."}

  defp fit_words(%{g: g, hole: hole, source: source}, v, part, _host) when g > 0 do
    fit = v.volume["fit"]

    across =
      if v.source["shape"] == "cylinder" and hole != 0,
        do: " and #{fit_mm(abs(hole))} mm #{if hole > 0, do: "wider", else: "narrower"} across",
        else: ""

    from =
      cond do
        source == :measured -> "Measured on your printer."
        fit == "press" -> "Clay's default: press fit not measured yet."
        true -> "Clay's default until you measure a fit."
      end

    {@fit_labels[fit],
     "Carved out of the #{part.name}, #{fit_mm(g)} mm bigger each side#{across} " <>
       "so it #{@fit_verbs[fit]}. #{from}"}
  end

  defp fit_words(_gap, _v, part, _host),
    do: {"Exact size", "Carved out of the #{part.name}, exactly this size."}

  defp kept_open(part, %Object{source: %{"type" => "scad"}, derived: nil}),
    do:
      "The pockets Clay cuts for what the #{part.name} holds and its hardware holes stay open. " <>
        "A hole cut by hand in its code gets filled."

  defp kept_open(part, _host),
    do: "It fills any hole it covers, since Clay can't keep the #{part.name}'s holes open."

  defp fit_mm(n), do: :erlang.float_to_binary(n * 1.0, decimals: 2)

  # A volume on the source is baked into what the plugin was given, so it reaches the part
  # only through a re-run: "Re-run Surface texture to carve Hole and add Block."
  defp stale_words(title, []),
    do: "What it was made from changed. Run #{title} again to catch up."

  defp stale_words(title, volumes) do
    names = Enum.group_by(volumes, & &1.volume["kind"], & &1.name)
    doing = for kind <- Volume.kinds(), names[kind], do: "#{kind} #{and_words(names[kind])}"
    "What it was made from changed. Re-run #{title} to #{Enum.join(doing, " and ")}."
  end

  defp and_words([one]), do: one
  defp and_words(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  defp identity_line(o, entry, made) do
    [
      # A laser part leads with its sheet: "3 mm basswood plywood · Laser-cut box".
      if(Clay.Laser.part?(o),
        do:
          Clay.Laser.Export.short_title(
            (Clay.Laser.material(o.laser["material"]) || %{})["title"]
          ),
        else: role_short(o.role)
      ),
      cond do
        made -> "Made by #{made.title}"
        entry -> entry["title"]
        true -> source_words(o.source)
      end
    ]
    |> Enum.filter(&(&1 && &1 != o.name))
    |> Enum.join(" · ")
  end

  defp placement_note(o, parent_name, anchor_names, turned) do
    cond do
      o.parent && anchor_names == [] && is_nil(o.anchor) ->
        "#{parent_name} has no anchors to pin to, so it sits at its origin."

      o.at ->
        "Hung by its own #{o.at} anchor, so it stays put when the sliders move it."

      o.parent && turned ->
        "Millimetres from where it's pinned, along the world axes."

      o.parent ->
        "Millimetres from where it's pinned."

      true ->
        nil
    end
  end

  defp anchor_options(parent_name, names, current) do
    unpublished = if current && current not in names, do: [{"#{current} (missing)", current}]

    [{"#{parent_name}'s origin", ""} | Enum.map(names, &{humanize(&1), &1})] ++
      (unpublished || [])
  end

  attr :id, :string, required: true
  attr :field, :string, required: true
  attr :axis, :string, required: true
  attr :value, :any, required: true
  attr :step, :integer, required: true
  attr :unit, :string, required: true

  defp axis_row(assigns) do
    ~H"""
    <.list_row title={axis_words(@field)}>
      <:leading>
        <span class="obj-axis" data-axis={@axis}>{String.upcase(@axis)}</span>
      </:leading>
      <:trailing>
        <.number_field
          id={"#{@field}-#{@id}"}
          name={@field}
          value={num(@value)}
          step={@step}
          unit={@unit}
          label={"#{String.upcase(@axis)} #{axis_words(@field)}"}
          stepper
          phx-debounce="600"
        />
      </:trailing>
    </.list_row>
    """
  end

  defp axis_words("tx"), do: "Left, right"
  defp axis_words("ty"), do: "Front, back"
  defp axis_words("tz"), do: "Up, down"
  defp axis_words("rx"), do: "Tip forward"
  defp axis_words("ry"), do: "Tip sideways"
  defp axis_words("rz"), do: "Turn"

  ## Checks: printability and fit

  attr :id, :string, required: true
  attr :result, :any, default: nil
  attr :project, :any, required: true
  attr :laser, :boolean, default: false
  attr :chat_only, :boolean, default: false

  defp printability_row(%{result: {:ok, report}} = assigns) do
    issues = report["issues"] |> List.wrap() |> group_issues()

    assigns =
      assign(assigns,
        issues: issues,
        report: report,
        rotation: if(report["rotate"] != [0, 0, 0], do: report["rotate"]),
        image: image_url(assigns.project, report["image"])
      )

    ~H"""
    <.disclosure
      id={"printability-#{@id}"}
      title={
        cond do
          @issues != [] -> count(length(@issues), "thing") <> " to look at"
          @laser -> "Cuts cleanly"
          true -> Clay.Workpad.print_check(@report)["label"]
        end
      }
      subtitle={
        if @rotation,
          do: "Checked rotation: " <> print_rotation(@rotation),
          else: printability_line(@issues, @laser)
      }
    >
      <:leading>
        <.status tone={issues_tone(@issues)} />
      </:leading>
      <div class="space-y-3">
        <ul :if={@issues != []} class="space-y-2">
          <li :for={issue <- @issues} class="flex gap-2 text-subhead">
            <.status tone={issues_tone([issue])} size="sm" class="mt-px" />
            <span class="min-w-0">
              <span class="font-semibold">{issue_label(issue)}</span>. {issue_detail(issue)}
            </span>
          </li>
        </ul>
        <a :if={@image} href={@image} target="_blank" class="block">
          <.thumbnail
            src={@image}
            alt={
              if @laser,
                do: "The part flat: cuts red, scores blue, engraving dark, issues numbered",
                else: "Where the overhangs and thin walls are"
            }
            aspect="4:3"
          />
        </a>
        <details :if={@report["summary"]} class="text-footnote text-label-2">
          <summary class="cursor-pointer min-h-tap flex items-center">Show the report</summary>
          <p class="font-mono whitespace-pre-wrap break-words" phx-no-format>{@report["summary"]}</p>
        </details>
        <.button
          size="sm"
          icon="hero-arrow-path-mini"
          disabled={@chat_only}
          phx-click="printability"
          phx-value-id={@id}
        >
          Check again
        </.button>
      </div>
    </.disclosure>
    """
  end

  defp printability_row(assigns) do
    ~H"""
    <.list_row
      id={"printability-#{@id}"}
      title={printability_title(@result, @laser)}
      subtitle={printability_sub(@result, @laser)}
    >
      <:leading>
        <span :if={@result == :running} class="obj-status-ring"><.ring size="md" /></span>
        <.status
          :if={@result != :running}
          tone={if @result, do: "fail", else: "note"}
          glyph={if @result, do: "cross", else: "clock"}
        />
      </:leading>
      <:trailing>
        <.button
          :if={@result != :running}
          size="sm"
          variant="tinted"
          disabled={@chat_only}
          phx-click="printability"
          phx-value-id={@id}
        >
          {if @result, do: "Try again", else: "Check"}
        </.button>
      </:trailing>
    </.list_row>
    """
  end

  defp printability_title(:running, true), do: "Checking it cuts"
  defp printability_title(:running, _), do: "Checking it prints"
  defp printability_title({:error, _}, true), do: "The cut check didn't run"
  defp printability_title({:error, _}, _), do: "The print check didn't run"
  defp printability_title(_, true), do: "Cuttability not checked"
  defp printability_title(_, _), do: "Printability not checked"

  defp printability_sub({:error, msg}, _), do: first_line(msg)
  defp printability_sub(_, true), do: "Thin walls, gaps, drop-outs"
  defp printability_sub(_, _), do: "Overhangs, thin walls, bed contact"

  defp issues_tone([]), do: "pass"

  defp issues_tone(issues),
    do: if(Enum.any?(issues, &(&1["severity"] == "error")), do: "fail", else: "warn")

  # The checker reports every region; the same finding at the same height reads once,
  # with a count ("4 overhangs").
  defp group_issues(issues) do
    issues
    |> Enum.chunk_by(&{&1["kind"], &1["detail"]})
    |> Enum.map(fn [first | _] = same -> Map.put(first, "count", length(same)) end)
  end

  defp issue_label(%{"count" => n, "kind" => kind}) when n > 1,
    do: "#{n} #{String.downcase(humanize(kind))}s"

  defp issue_label(issue), do: humanize(issue["kind"])

  # "at z = 8.0" is the checker's; people read heights in millimetres off the bed.
  defp issue_detail(issue) do
    Regex.replace(~r/\bz = (-?[\d.]+)/, issue["detail"] || "", "\\1 mm high")
  end

  defp printability_line([], true), do: "No thin walls or drop-outs"
  defp printability_line([], _), do: "No overhangs or thin walls"

  defp printability_line(issues, _),
    do: issues |> Enum.map(&humanize(&1["kind"] || "issue")) |> Enum.uniq() |> Enum.join(", ")

  defp print_rotation(rotation),
    do:
      Enum.zip_with(~w(X Y Z), rotation, fn axis, angle -> "#{axis} #{num(angle)}°" end)
      |> Enum.join(" · ")

  attr :id, :string, required: true
  attr :fit, :any, default: nil
  attr :stale, :boolean, default: false
  attr :objects, :list, required: true
  attr :chat_only, :boolean, default: false

  defp fit_row(assigns) do
    assigns = assign(assigns, state: fit_state(assigns.fit, assigns.stale, assigns.id))

    ~H"""
    <.list_row id={"fit-#{@id}"} title={elem(@state, 1)} subtitle={fit_sub(@state, @objects)}>
      <:leading>
        <span :if={elem(@state, 0) == :running} class="obj-status-ring"><.ring size="md" /></span>
        <.status
          :if={elem(@state, 0) != :running}
          tone={fit_tone(elem(@state, 0))}
          glyph={if fit_tone(elem(@state, 0)) == "note", do: "clock"}
        />
      </:leading>
      <:trailing>
        <.button
          :if={elem(@state, 0) in [:unchecked, :stale]}
          size="sm"
          variant="tinted"
          disabled={@chat_only}
          phx-click="check_fit"
        >
          Check
        </.button>
      </:trailing>
    </.list_row>
    """
  end

  # {state, title, pair or nil} for one object's fit, from the last check.
  defp fit_state(:running, _stale, _id), do: {:running, "Checking fit", nil}
  defp fit_state(%{} = _fit, true, _id), do: {:stale, "Fit not checked", nil}

  defp fit_state(%{"pairs" => pairs}, false, id) do
    case pairs
         |> Enum.filter(&(id in [&1["other"], &1["part"]]))
         |> Enum.sort_by(&status_rank(&1["status"])) do
      [%{"status" => "interferes"} = p | _] -> {:interferes, "Collides", p}
      [%{"status" => "tight"} = p | _] -> {:tight, "Tight fit", p}
      [p | _] -> {:ok, "Fits", p}
      [] -> {:ok, "Fits", nil}
    end
  end

  defp fit_state(_fit, _stale, _id), do: {:unchecked, "Fit not checked", nil}

  defp fit_sub({:stale, _, _}, _objects), do: "Changed since the last check"
  defp fit_sub({:unchecked, _, _}, _objects), do: "Against what it holds and mounts to"
  defp fit_sub({:running, _, _}, _objects), do: "Sliding each fixture out along its path"
  defp fit_sub({_, _, nil}, _objects), do: "Clear of everything"

  defp fit_sub({_, _, pair}, objects),
    do: "#{pair_title(pair, objects)}: #{String.downcase(pair_words(pair))}"

  defp fit_tone(:interferes), do: "fail"
  defp fit_tone(:tight), do: "warn"
  defp fit_tone(:ok), do: "pass"
  defp fit_tone(_), do: "note"

  ## Size

  attr :object, :any, required: true
  attr :source, :map, required: true
  attr :entry, :any, default: nil
  attr :bbox, :any, default: nil

  defp size_group(%{source: %{"type" => "library"}, entry: entry} = assigns)
       when is_map(entry) do
    assigns = assign(assigns, params: entry["params"] || [])

    ~H"""
    <.group :if={@params != []} header="Size" footer={bbox_label(@bbox)}>
      <.library_params params={@params} values={@source["params"] || %{}} prefix="src" />
    </.group>
    """
  end

  defp size_group(%{source: %{"type" => "primitive", "shape" => shape}} = assigns) do
    assigns = assign(assigns, dims: primitive_dims(assigns.source, shape))

    ~H"""
    <.group header="Size" footer={String.capitalize(@source["shape"])}>
      <div class="obj-dims">
        <label :for={{key, label, value} <- @dims}>
          <span>{label}</span>
          <.number_field
            id={"dim-#{key}-#{@object.id}"}
            name={"src[#{key}]"}
            value={num(value)}
            min="0"
            unit="mm"
            label={label}
            class="w-full"
            phx-debounce="600"
          />
        </label>
      </div>
    </.group>
    """
  end

  # A traced outline's shape comes from the photo; how tall it lies is the one number to set.
  defp size_group(%{source: %{"type" => "outline"}} = assigns) do
    ~H"""
    <.group header="Size" footer="The outline comes from the photo; thickness is how tall it lies.">
      <.thickness_row value={@source["thickness"]} />
    </.group>
    """
  end

  # The rendered size: read only, since a part's size comes from its parameters (Tune).
  defp size_group(%{bbox: %{"size" => [_, _, _] = size}} = assigns) do
    assigns = assign(assigns, size: size)

    ~H"""
    <.group header="Size">
      <div class="obj-dims">
        <div :for={{label, v} <- Enum.zip(~w(Width Depth Height), @size)}>
          <span>{label}</span>
          <p class="obj-dim-value">{mm(v)}<small>mm</small></p>
        </div>
      </div>
    </.group>
    """
  end

  defp size_group(assigns), do: ~H""

  attr :value, :any, default: nil

  defp thickness_row(assigns) do
    ~H"""
    <.list_row title="Thickness">
      <:trailing>
        <.number_field
          name="src[thickness]"
          value={num(@value || 10)}
          min="0.1"
          unit="mm"
          label="Thickness"
          phx-debounce="600"
        />
      </:trailing>
    </.list_row>
    """
  end

  attr :object, :any, required: true
  attr :library, :list, required: true
  attr :bbox, :any, default: nil
  attr :read_only, :boolean, default: false

  @doc """
  Tune for a fixture or context object: its own size (library parameters, a
  shape's dimensions, a traced outline's thickness), which the parts that hold
  it follow.
  """
  def size_form(assigns) do
    o = assigns.object
    entry = library_entry(assigns.library, o.source)

    assigns =
      assign(assigns,
        entry: entry,
        params: (entry && entry["params"]) || [],
        dims: o.source["type"] == "primitive" && primitive_dims(o.source, o.source["shape"])
      )

    ~H"""
    <.form
      for={%{}}
      id={"size-form-#{@object.id}"}
      phx-change={!@read_only && "object_change"}
      phx-submit={!@read_only && "object_change"}
      class="space-y-6"
    >
      <input type="hidden" name="object_id" value={@object.id} />
      <.group
        :if={@params != []}
        header="Real size"
        footer={size_note(@object, @bbox)}
      >
        <.library_params params={@params} values={@object.source["params"] || %{}} prefix="src" />
      </.group>
      <.group :if={@dims} header="Real size" footer={size_note(@object, @bbox)}>
        <.list_row :for={{key, label, value} <- @dims} title={label}>
          <:trailing>
            <.number_field
              name={"src[#{key}]"}
              value={num(value)}
              min="0"
              unit="mm"
              label={label}
              phx-debounce="600"
            />
          </:trailing>
        </.list_row>
      </.group>
      <.group
        :if={@object.source["type"] == "outline"}
        header="Real size"
        footer={size_note(@object, @bbox)}
      >
        <.thickness_row value={@object.source["thickness"]} />
      </.group>
    </.form>
    """
  end

  defp size_note(o, bbox) do
    size = if label = bbox_label(bbox), do: " Now #{label}."

    if o.role == "fixture",
      do: "Parts that hold it carve this shape plus its clearance, so they follow.#{size}",
      else: "Parts are checked against this shape.#{size}"
  end

  attr :params, :list, required: true
  attr :values, :map, required: true
  attr :prefix, :string, required: true

  # The main dimensions come first in the library; the long tail folds away.
  defp library_params(assigns) do
    {main, more} = Enum.split(assigns.params, 4)
    assigns = assign(assigns, main: main, more: more)

    ~H"""
    <.library_param
      :for={{key, spec} <- @main}
      key={key}
      spec={spec}
      value={@values[key]}
      prefix={@prefix}
    />
    <.disclosure
      :if={@more != []}
      id={"#{@prefix}-more"}
      title={"#{length(@more)} more #{if length(@more) == 1, do: "setting", else: "settings"}"}
    >
      <div class="-mx-4 -mb-3.5">
        <.library_param
          :for={{key, spec} <- @more}
          key={key}
          spec={spec}
          value={@values[key]}
          prefix={@prefix}
        />
      </div>
    </.disclosure>
    """
  end

  attr :key, :string, required: true
  attr :spec, :any, required: true
  attr :value, :any, default: nil
  attr :prefix, :string, required: true

  defp library_param(assigns) do
    description = is_map(assigns.spec) && for_people(assigns.spec["description"])
    {label, help} = TunePanel.words(assigns.key, description || nil)

    assigns =
      assign(assigns,
        label: label,
        help: help,
        unit: TunePanel.unit(%{name: assigns.key, description: description || nil})
      )

    ~H"""
    <.list_row title={@label} subtitle={@help}>
      <:trailing>
        <.number_field
          name={"#{@prefix}[#{@key}]"}
          value={num(@value || default(@spec))}
          unit={@unit}
          label={@label}
          phx-debounce="600"
        />
      </:trailing>
    </.list_row>
    """
  end

  # The library's notes to the agent ("(assumed: tape cases vary, ask)") stay out of the sheet.
  defp for_people(nil), do: nil

  defp for_people(text) do
    text
    |> String.replace(~r/\s*\([^)]*\b(assum\w*|ask)\b[^)]*\)/i, "")
    |> String.trim()
  end

  ## Motion

  attr :object, :any, required: true
  attr :keyframes, :list, required: true
  attr :frames, :map, required: true

  defp motion_group(assigns) do
    ~H"""
    <.group header="Removal path" footer="The part's pocket follows the whole path, so it comes out.">
      <div class="px-4 py-3">
        <.motion_steps
          object={@object}
          keyframes={@keyframes}
          frames={@frames}
          turned={SceneActions.turned?(@frames.world)}
        />
      </div>
    </.group>
    """
  end

  defp steps_label([]), do: "None"
  defp steps_label([_]), do: "1 step"
  defp steps_label(steps), do: "#{length(steps)} steps"

  attr :object, :any, required: true
  attr :keyframes, :list, required: true
  attr :frames, :map, required: true
  attr :turned, :boolean, required: true

  # Moves show along the world axes (Z up), like the viewer's arrows; scene.json
  # keeps them in the object's own frame. Turns stay about its own axes.
  defp motion_steps(assigns) do
    ~H"""
    <div class="space-y-3">
      <div class="flex flex-wrap gap-2">
        <.button
          size="sm"
          icon="hero-arrow-up-mini"
          phx-click="motion_preset"
          phx-value-id={@object.id}
          phx-value-preset="lift"
        >
          Lift out
        </.button>
        <.button
          size="sm"
          icon="hero-arrow-down-left-mini"
          phx-click="motion_preset"
          phx-value-id={@object.id}
          phx-value-preset="slide"
        >
          Slide out
        </.button>
        <.button
          size="sm"
          variant="plain"
          icon="hero-plus-mini"
          phx-click="motion_add"
          phx-value-id={@object.id}
        >
          Add a step
        </.button>
      </div>
      <p :if={@keyframes == []} class="text-footnote text-label-2">
        {if @object.role == "fixture",
          do: "No path yet. Lift or slide it out, or ask #{ChatOnly.agent_name()} how it comes out.",
          else: "It doesn't move. Children follow their parent's motion."}
      </p>
      <div
        :for={{kf, i} <- Enum.with_index(@keyframes)}
        id={"step-#{@object.id}-#{i}"}
        class="obj-step"
      >
        <div class="flex items-center gap-2">
          <span class="text-subhead font-semibold flex-1">Step {i + 1}</span>
          <.icon_button
            icon="hero-trash-mini"
            label={"Remove step #{i + 1}"}
            size="sm"
            tooltip={false}
            phx-click="motion_remove"
            phx-value-id={@object.id}
            phx-value-index={i}
          />
        </div>
        <div class="obj-step-grid">
          <span>Move</span>
          <.number_field
            :for={{axis, j} <- Enum.with_index(SceneActions.axes())}
            name={"m[#{i}][t#{axis}]"}
            value={num(Enum.at(SceneActions.step_move(kf, @frames), j))}
            label={"Step #{i + 1} move #{axis} in mm"}
            class="w-full"
            phx-debounce="600"
          />
          <span>Turn</span>
          <.number_field
            :for={{axis, j} <- Enum.with_index(SceneActions.axes())}
            name={"m[#{i}][r#{axis}]"}
            value={num(Enum.at(SceneActions.vec3(kf["rotate"]), j))}
            label={"Step #{i + 1} turn #{axis} in degrees"}
            class="w-full"
            phx-debounce="600"
          />
        </div>
      </div>
      <p :if={@keyframes != []} class="text-footnote text-label-2">
        Move is in mm along X, Y and Z (up).{if @turned, do: " Turn is in degrees about its own axes."}
      </p>
      <.button
        :if={@keyframes != []}
        size="sm"
        variant="destructive"
        icon="hero-x-mark-mini"
        phx-click="motion_preset"
        phx-value-id={@object.id}
        phx-value-preset="clear"
      >
        Remove the path
      </.button>
    </div>
    """
  end

  ## Fit check

  attr :fit, :any, required: true
  attr :objects, :list, required: true
  attr :stale, :boolean, default: false
  attr :focus, :integer, default: 0
  attr :pick, :string, default: nil
  attr :selected, :string, default: nil

  def fit_card(%{fit: :running} = assigns) do
    ~H"""
    <.card
      id="fit-card"
      phx-hook=".FitCard"
      data-focus={@focus}
      data-key="running"
      title="Checking fit"
      meta="Sliding each fixture out along its path"
    >
      <:trailing><.ring size="md" label="Checking fit" /></:trailing>
    </.card>
    """
  end

  def fit_card(%{fit: {:error, message}} = assigns) do
    assigns = assign(assigns, message: message)

    ~H"""
    <.notice
      id="fit-card"
      phx-hook=".FitCard"
      data-focus={@focus}
      data-key="error"
      tone="fail"
      title="The fit check didn't run"
    >
      <details>
        <summary class="cursor-pointer">Details</summary>
        <p
          class="font-mono text-footnote whitespace-pre-wrap break-words max-h-40 overflow-auto"
          phx-no-format
        >{@message}</p>
      </details>
      <:action>
        <.button size="sm" variant="plain" phx-click="fit_close">Dismiss</.button>
      </:action>
    </.notice>
    """
  end

  def fit_card(%{fit: %{} = report} = assigns) do
    pairs = Enum.sort_by(report["pairs"] || [], &status_rank(&1["status"]))

    assigns =
      assign(assigns,
        pairs: pairs,
        worst: pairs |> List.first(%{}) |> Map.get("status", "ok"),
        verdict: report["verdict"],
        key: "done-#{:erlang.phash2(report)}"
      )

    ~H"""
    <.card
      id="fit-card"
      phx-hook=".FitCard"
      data-focus={@focus}
      data-key={@key}
      data-stale={@stale}
      title={fit_headline(@pairs, @verdict)}
      meta={
        cond do
          @stale -> "The scene changed since this check"
          @worst != "interferes" -> smallest_gap(@pairs)
          true -> nil
        end
      }
    >
      <:trailing>
        <div class="flex -my-2 -mr-2">
          <.icon_button
            icon="hero-arrow-path-mini"
            label="Check again"
            size="sm"
            phx-click="check_fit"
          />
          <.icon_button
            icon="hero-x-mark-mini"
            label="Close"
            size="sm"
            tooltip={false}
            phx-click="fit_close"
          />
        </div>
      </:trailing>
      <div :if={@pairs != []} class="fit-pairs">
        <.list_row
          :for={pair <- @pairs}
          title={pair_title(pair, @objects)}
          subtitle={pair_words(pair)}
          selected={picked?(pair, @pick, @selected)}
          phx-click="fit_pair"
          phx-value-id={pair["other"]}
          phx-value-part={pair["part"]}
          phx-value-t={pair["worst_t"]}
        >
          <:leading><.status tone={pair_tone(pair["status"])} size="sm" /></:leading>
        </.list_row>
      </div>
      <details :if={@verdict} class="mt-1 text-footnote text-label-2">
        <summary class="cursor-pointer min-h-tap flex items-center">The full report</summary>
        <p class="whitespace-pre-wrap pb-1">{@verdict}</p>
      </details>
      <:action :if={@worst != "ok" and @pairs != []}>
        <.button size="sm" variant="tinted" icon="hero-sparkles-mini" phx-click="fit_ask">
          Ask {ChatOnly.agent_name()} to fix it
        </.button>
      </:action>
    </.card>
    """
  end

  def fit_card(assigns), do: ~H""

  # The pair tapped last, while its mover is still the selection.
  defp picked?(pair, pick, selected),
    do: pair["other"] == selected and pick == "#{pair["other"]}__#{pair["part"]}"

  defp fit_headline([], verdict), do: (verdict && first_line(verdict)) || "Nothing to check"

  defp fit_headline(pairs, _verdict) do
    counts = Enum.frequencies_by(pairs, & &1["status"])

    case {counts["interferes"] || 0, counts["tight"] || 0} do
      {0, 0} -> "Everything fits"
      {hits, 0} -> count(hits, "collision")
      {0, tight} -> count(tight, "tight fit")
      {hits, tight} -> "#{count(hits, "collision")}, #{count(tight, "tight fit")}"
    end
  end

  defp smallest_gap(pairs) do
    case pairs |> Enum.map(& &1["min_clearance_mm"]) |> Enum.filter(&is_number/1) do
      [] -> nil
      gaps -> "Smallest gap #{num(Float.round(Enum.min(gaps) * 1.0, 2))} mm"
    end
  end

  defp pair_title(pair, objects),
    do: "#{object_name(objects, pair["other"])} in #{object_name(objects, pair["part"])}"

  @doc """
  A fit pair in words: "Overlaps by about 3 cm³ where it sits", "0.12 mm gap,
  under its clearance", "0.4 mm gap".
  """
  def pair_words(pair) do
    interference = pair["max_interference_mm3"] || 0
    clearance = pair["min_clearance_mm"]

    cond do
      interference > 0 ->
        "Overlaps by #{volume(interference)} #{moment(pair["worst_t"])}"

      pair["status"] == "tight" and is_number(clearance) ->
        "#{num(Float.round(clearance * 1.0, 2))} mm gap, under its clearance"

      is_number(clearance) ->
        "#{num(Float.round(clearance * 1.0, 2))} mm gap"

      true ->
        "Clear"
    end
  end

  defp volume(mm3) when mm3 >= 950, do: "about #{max(round(mm3 / 1000), 1)} cm³"
  defp volume(mm3) when mm3 >= 10, do: "about #{round_sig(mm3)} mm³"
  defp volume(_mm3), do: "a sliver"

  defp round_sig(v) when v >= 100, do: round(v / 10) * 10
  defp round_sig(v), do: round(v)

  defp moment(t) when is_number(t) and t > 0, do: "on its way out"
  defp moment(_t), do: "where it sits"

  defp pair_tone("interferes"), do: "fail"
  defp pair_tone("tight"), do: "warn"
  defp pair_tone(_), do: "pass"

  defp status_rank("interferes"), do: 0
  defp status_rank("tight"), do: 1
  defp status_rank(_), do: 2

  ## Add sheet

  attr :show, :boolean, default: false
  attr :mode, :string, required: true
  attr :shape, :string, required: true
  attr :library, :list, required: true
  attr :query, :string, default: ""
  attr :pick, :string, default: nil
  attr :objects, :list, required: true
  attr :selected, :string, default: nil
  attr :upload, :any, required: true
  attr :templates, :list, default: [], doc: "Clay.Templates.list/0"
  attr :template, :string, default: nil, doc: "the template picked in New part"
  attr :anchors, :map, default: %{}, doc: "anchor names by object id"

  def add_sheet(assigns) do
    pin =
      Enum.find_value(
        assigns.objects,
        &(&1.id == assigns.selected and &1.role == "part" and &1.id)
      )

    # A new object pins to something that takes children: never a volume or a plugin's source.
    parents = for o <- assigns.objects, o.role not in ~w(source volume), do: {o.name, o.id}
    assigns = assign(assigns, parents: parents, selected: pin || nil)

    ~H"""
    <.sheet
      id="add-sheet"
      show={@show}
      title="Add object"
      detents={[:large]}
      on_close={SheetBar.on_close()}
    >
      <:header>
        <SheetBar.sheet_bar sheet="add-sheet" title="Add object" />
        <div class="px-4 pb-3">
          <.segmented
            id="add-modes"
            label="What to add"
            options={add_modes()}
            value={@mode}
            event="add_mode"
            param="mode"
          />
        </div>
      </:header>
      <div :if={@show} id="add-panel" class="pt-1">
        <ChatOnly.hint_notice id="add-chat-only" class="mb-4" />
        <ChatOnly.fieldset>
          <.add_library
            :if={@mode == "library"}
            library={@library}
            query={@query}
            pick={@pick}
            parents={@parents}
            selected={@selected}
          />
          <.add_shape :if={@mode == "shape"} shape={@shape} parents={@parents} selected={@selected} />
          <.add_mesh :if={@mode == "mesh"} upload={@upload} parents={@parents} selected={@selected} />
          <.add_part
            :if={@mode == "part"}
            objects={@objects}
            parents={@parents}
            selected={@selected}
            templates={@templates}
            template={@template}
            anchors={@anchors}
          />
        </ChatOnly.fieldset>
      </div>
    </.sheet>
    """
  end

  defp add_modes do
    [
      %{value: "shape", label: "Shape", id: "add-mode-shape"},
      %{value: "part", label: "New part", id: "add-mode-part"},
      %{value: "library", label: "Library", id: "add-mode-library"},
      %{value: "mesh", label: "Scan", id: "add-mode-mesh"}
    ]
  end

  attr :library, :list, required: true
  attr :query, :string, default: ""
  attr :pick, :string, default: nil
  attr :parents, :list, required: true
  attr :selected, :string, default: nil

  defp add_library(assigns) do
    assigns =
      assign(assigns,
        shown: filter_library(assigns.library, assigns.query),
        entry: assigns.pick && Enum.find(assigns.library, &(&1["name"] == assigns.pick))
      )

    ~H"""
    <.empty_state :if={@library == []} title="The library is empty" icon="hero-squares-2x2">
      Everyday objects to build around go here.
    </.empty_state>
    <div :if={@library != [] and is_nil(@entry)} class="space-y-4">
      <.form for={%{}} id="library-filter" phx-change="library_filter" phx-submit="library_filter">
        <.text_field
          id="library-q"
          name="q"
          value={@query}
          variant="search"
          label="Filter the library"
          placeholder="Chisel, square, rail"
          autocomplete="off"
          phx-debounce="150"
        />
      </.form>
      <p :if={@shown == []} id="library-empty" class="text-subhead text-label-2 text-center py-6">
        Nothing matches "{@query}". Try a shorter word, or add a Shape as a stand-in.
      </p>
      <div class="add-grid">
        <button
          :for={entry <- @shown}
          type="button"
          id={"library-#{entry["name"]}"}
          class="add-tile"
          phx-click="library_pick"
          phx-value-name={entry["name"]}
        >
          <.thumbnail src={library_picture(entry["name"])} alt="" aspect="4:3">
            <.glyph name="hero-cube" class="size-8 text-label-3" />
          </.thumbnail>
          <span class="add-tile-title">{entry["title"] || humanize(entry["name"])}</span>
          <span class="add-tile-sub">{entry["description"]}</span>
        </button>
      </div>
    </div>

    <%!-- The picked item, pushed in place of the grid. --%>
    <.form
      :if={@entry}
      for={%{}}
      id={"library-form-#{@entry["name"]}"}
      phx-submit="add_library"
      class="space-y-5"
    >
      <input type="hidden" name="library" value={@entry["name"]} />
      <.button
        variant="plain"
        icon="hero-chevron-left-mini"
        class="-ml-2 px-1"
        phx-click="library_pick"
        phx-value-name={@entry["name"]}
      >
        Library
      </.button>
      <div class="flex items-center gap-4">
        <.thumbnail
          src={library_picture(@entry["name"])}
          alt=""
          size="tile"
          aspect="1:1"
          class="w-20 shrink-0"
        />
        <div class="min-w-0">
          <h3 class="text-title-3">{@entry["title"] || humanize(@entry["name"])}</h3>
          <p class="text-subhead text-label-2">{@entry["description"]}</p>
        </div>
      </div>
      <.group
        :if={@entry["params"] != []}
        header="Real size"
        footer="Measure yours; these are typical."
      >
        <.library_params params={@entry["params"]} values={%{}} prefix="p" />
      </.group>
      <.add_details
        name={@entry["title"] || humanize(@entry["name"])}
        role={@entry["role"] || "fixture"}
        roles={~w(fixture context part reference)}
        parents={@parents}
        selected={@selected}
      />
      <.button type="submit" variant="filled" size="lg" block icon="hero-plus">
        Add {@entry["title"] || humanize(@entry["name"])}
      </.button>
    </.form>
    """
  end

  attr :shape, :string, required: true
  attr :parents, :list, required: true
  attr :selected, :string, default: nil

  defp add_shape(assigns) do
    ~H"""
    <.form for={%{}} id="shape-form" phx-submit="add_primitive" class="space-y-5">
      <p class="text-subhead text-label-2">
        Add a solid shape to your design, or switch its role to Fixture as a stand-in.
      </p>
      <input type="hidden" name="shape" value={@shape} />
      <div class="grid grid-cols-3 gap-2">
        <button
          :for={s <- ~w(box cylinder sphere)}
          type="button"
          phx-click="add_shape"
          phx-value-shape={s}
          class="add-shape"
          aria-pressed={to_string(@shape == s)}
        >
          <.shape_icon shape={s} /> {String.capitalize(s)}
        </button>
      </div>
      <.group header="Size">
        <.list_row :for={{key, label, value} <- shape_dims(@shape)} title={label}>
          <:trailing>
            <.number_field
              name={key}
              value={value}
              min="0.1"
              unit="mm"
              label={label}
              required
            />
          </:trailing>
        </.list_row>
      </.group>
      <.add_details
        name={String.capitalize(@shape)}
        role="part"
        roles={~w(part fixture context reference)}
        parents={@parents}
        selected={@selected}
      />
      <p :if={@parents != []} class="text-footnote text-label-2 px-1">
        To carve a hole into a part or join a block to it, use Carve or add on that part.
      </p>
      <.button type="submit" variant="filled" size="lg" block icon="hero-plus">
        Add {@shape}
      </.button>
    </.form>
    """
  end

  defp shape_dims("cylinder"), do: [{"d", "Diameter", 30}, {"h", "Height", 60}]
  defp shape_dims("sphere"), do: [{"d", "Diameter", 40}]
  defp shape_dims(_box), do: [{"x", "Width", 40}, {"y", "Depth", 40}, {"z", "Height", 40}]

  attr :shape, :string, required: true

  defp shape_icon(%{shape: "box"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 24 24"
      class="size-8"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M12 3 20 7.5v9L12 21l-8-4.5v-9z" /><path d="M4 7.5 12 12l8-4.5M12 12v9" />
    </svg>
    """
  end

  defp shape_icon(%{shape: "cylinder"} = assigns) do
    ~H"""
    <svg
      viewBox="0 0 24 24"
      class="size-8"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      aria-hidden="true"
    >
      <ellipse cx="12" cy="5.5" rx="7" ry="2.5" /><path d="M5 5.5v13c0 1.4 3.1 2.5 7 2.5s7-1.1 7-2.5v-13" />
    </svg>
    """
  end

  defp shape_icon(assigns) do
    ~H"""
    <svg
      viewBox="0 0 24 24"
      class="size-8"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      aria-hidden="true"
    >
      <circle cx="12" cy="12" r="8.5" /><ellipse cx="12" cy="12" rx="8.5" ry="3" />
    </svg>
    """
  end

  attr :upload, :any, required: true
  attr :parents, :list, required: true
  attr :selected, :string, default: nil

  defp add_mesh(assigns) do
    hosted? = Clay.Hosted.enabled?()
    valid_entries = Enum.filter(assigns.upload.entries, & &1.valid?)
    ready_count = Enum.count(valid_entries, & &1.done?)
    uploading? = Enum.any?(valid_entries, &(!&1.done?))

    assigns =
      assign(assigns,
        hosted: hosted?,
        ready_count: ready_count,
        uploading?: uploading?
      )

    ~H"""
    <.form
      for={%{}}
      id="mesh-form"
      phx-submit="add_mesh"
      phx-change="validate_media"
      class="space-y-5"
    >
      <label class="drop-tile" phx-drop-target={@upload.ref}>
        <span class="drop-tile-glyph"><.glyph name="hero-cube-transparent" class="size-7" /></span>
        <span class="text-headline">
          {if @hosted, do: "Choose a scan or mesh", else: "Choose meshes, STEP, SCAD or files"}
        </span>
        <span class="text-footnote text-label-2">
          <%= if @hosted do %>
            STL, 3MF, STEP, OBJ, PLY, GLB or USDZ. Clay sets it in millimetres, Z up, on the bed.
          <% else %>
            3MF, STEP, OBJ, STL, GLB, PLY, SCAD, images or reference files. Drop multiple files at once.
          <% end %>
        </span>
        <.live_file_input upload={@upload} class="sr-only" />
      </label>
      <.group :if={@upload.entries != []}>
        <.list_row
          :for={entry <- @upload.entries}
          title={entry.client_name}
          subtitle={mesh_entry_subtitle(@upload, entry)}
        >
          <:leading>
            <.glyph
              :if={upload_errors(@upload, entry) != []}
              name="hero-exclamation-circle"
              class="size-5 text-fail-text"
            />
            <.ring
              :if={upload_errors(@upload, entry) == [] and entry.progress < 100}
              value={entry.progress / 100}
              size="md"
              label={"Uploading #{entry.client_name}"}
            />
            <.glyph
              :if={upload_errors(@upload, entry) == [] and entry.progress >= 100}
              name="hero-check-circle"
              class="size-5 text-pass-text"
            />
          </:leading>
          <:trailing>
            <.icon_button
              icon="hero-x-mark-mini"
              label={"Remove #{entry.client_name}"}
              size="sm"
              tooltip={false}
              phx-click="cancel_upload"
              phx-value-ref={entry.ref}
              phx-value-name="object_mesh"
            />
          </:trailing>
        </.list_row>
      </.group>
      <.notice :for={err <- upload_errors(@upload)} tone="fail">{upload_error(err)}</.notice>
      <.notice :for={{entry, err} <- entry_errors(@upload)} tone="fail">
        {entry.client_name}: {upload_error(err)}
      </.notice>
      <.group header="Real size" footer="Only if the scan has no scale.">
        <.list_row title="Measure along">
          <:trailing>
            <.picker
              name="axis"
              value="longest"
              options={[
                {"Longest side", "longest"},
                {"X", "x"},
                {"Y", "y"},
                {"Height", "z"}
              ]}
              label="Measure along"
            />
          </:trailing>
        </.list_row>
        <.list_row title="Length">
          <:trailing>
            <.number_field name="mm" min="0" unit="mm" label="Real length" placeholder="Auto" />
          </:trailing>
        </.list_row>
      </.group>
      <.add_details
        name="From the file name"
        role="reference"
        roles={~w(reference fixture context)}
        parents={@parents}
        selected={@selected}
      />
      <.button
        type="submit"
        variant="filled"
        size="lg"
        block
        icon="hero-arrow-down-on-square"
        disabled={@ready_count == 0 or @uploading?}
      >
        {if @ready_count > 1, do: "Import #{@ready_count} files", else: "Import"}
      </.button>
    </.form>
    """
  end

  attr :objects, :list, required: true
  attr :parents, :list, required: true
  attr :selected, :string, default: nil
  attr :templates, :list, default: []
  attr :template, :string, default: nil
  attr :anchors, :map, default: %{}

  # New printed part: a picture per template, and a blank part for starting from scratch.
  defp add_part(assigns) do
    assigns =
      assign(assigns,
        picked:
          assigns.template && Enum.find(assigns.templates, &(&1["name"] == assigns.template))
      )

    ~H"""
    <div :if={is_nil(@picked)} class="space-y-4">
      <p class="text-subhead text-label-2">
        Start from a template: the fiddly base is done right once, and it carves what it holds.
      </p>
      <div class="add-grid">
        <button
          :for={t <- @templates}
          type="button"
          id={"template-#{t["name"]}"}
          class="add-tile"
          phx-click="template_pick"
          phx-value-name={t["name"]}
        >
          <.thumbnail src={t["image"] && "/templates/#{t["image"]}"} alt="" aspect="4:3">
            <.glyph name="hero-document-plus" class="size-8 text-label-3" />
          </.thumbnail>
          <span class="add-tile-title">{t["title"] || humanize(t["name"])}</span>
          <span class="add-tile-sub">{t["description"]}</span>
        </button>
      </div>
      <.group>
        <.disclosure
          id="blank-part"
          title="Blank part"
          subtitle="An empty OpenSCAD part with the Clay library"
          icon="hero-code-bracket"
          open={@templates == []}
        >
          <.blank_part objects={@objects} parents={@parents} />
        </.disclosure>
      </.group>
    </div>
    <div :if={@picked} id={"template-#{@picked["name"]}"} class="space-y-5">
      <.button
        variant="plain"
        icon="hero-chevron-left-mini"
        class="-ml-2 px-1"
        phx-click="template_pick"
        phx-value-name={@picked["name"]}
      >
        Templates
      </.button>
      <div class="flex items-center gap-4">
        <.thumbnail
          src={@picked["image"] && "/templates/#{@picked["image"]}"}
          alt=""
          size="tile"
          aspect="1:1"
          class="w-20 shrink-0"
        />
        <div class="min-w-0">
          <h3 class="text-title-3">{@picked["title"] || humanize(@picked["name"])}</h3>
          <p class="text-subhead text-label-2">{@picked["description"]}</p>
        </div>
      </div>
      <.template_form
        template={@picked}
        objects={@objects}
        anchors={@anchors}
        selected={@selected}
      />
    </div>
    """
  end

  attr :template, :map, required: true
  attr :objects, :list, required: true
  attr :anchors, :map, required: true
  attr :selected, :string, default: nil

  # Which fixtures it holds, and, for a part with a cleat hook, the rail seat it hangs on.
  defp template_form(assigns) do
    t = assigns.template
    cleat? = Map.has_key?(t["params"] || %{}, "wood_t")

    assigns =
      assign(assigns,
        fixtures: Enum.filter(assigns.objects, &(&1.role == "fixture")),
        cleat?: cleat?,
        seats: seats(assigns.objects, assigns.anchors),
        # A hook that can be switched off (a shadow board's cleat) starts off.
        hang_default: cleat? and not Map.has_key?(t["params"] || %{}, "cleat")
      )

    ~H"""
    <.form
      for={%{}}
      id={"template-form-#{@template["name"]}"}
      phx-submit="add_template"
      class="space-y-5"
    >
      <input type="hidden" name="template" value={@template["name"]} />
      <.field label="Name" class="add-name">
        <.text_field
          name="name"
          label="Name"
          placeholder={@template["title"] || humanize(@template["name"])}
          autocomplete="off"
        />
      </.field>
      <.group
        header="What it holds"
        footer={
          if @fixtures == [],
            do:
              "No fixtures yet. Add the tool from Library, or trace it in Media. It can hold nothing too.",
            else: "Loose ones move into its pocket and keep their places."
        }
      >
        <.list_row
          :for={f <- @fixtures}
          as="label"
          title={f.name}
          subtitle={f.parent && "Pinned to #{f.parent}"}
        >
          <:leading><.object_dot color={f.color} role={f.role} /></:leading>
          <:trailing>
            <.switch
              name="holds[]"
              value={f.id}
              unchecked_value=""
              checked={is_nil(f.parent) or f.id == @selected}
              label={"Holds #{f.name}"}
            />
          </:trailing>
        </.list_row>
      </.group>
      <.group
        :if={@cleat?}
        header="Hang it"
        footer={
          @seats == [] && "To hang it on the wall, add your French cleat rail from Library first."
        }
      >
        <.list_row :if={@seats != []} title="On">
          <:trailing>
            <.picker
              name="hang"
              value={if @hang_default, do: elem(hd(@seats), 1), else: ""}
              options={[{"Nothing, it stays on the bed", ""} | @seats]}
              label="Hang it on"
            />
          </:trailing>
        </.list_row>
      </.group>
      <.button type="submit" variant="filled" size="lg" block icon="hero-plus">
        Create {@template["title"] || humanize(@template["name"])}
      </.button>
    </.form>
    """
  end

  # Anchors named "seat" on objects in the scene, such as a cleat rail's: {label, "id|seat"}.
  defp seats(objects, anchors) do
    for o <- objects, "seat" in Map.get(anchors, o.id, []), do: {o.name, "#{o.id}|seat"}
  end

  attr :objects, :list, required: true
  attr :parents, :list, required: true

  defp blank_part(assigns) do
    assigns =
      assign(assigns, fixture: Enum.find_value(assigns.objects, &(&1.role == "fixture" && &1.id)))

    ~H"""
    <.form for={%{}} id="part-form" phx-submit="add_part" class="space-y-4">
      <.text_field
        name="name"
        label="Name"
        placeholder="Tape measure holder"
        autocomplete="off"
        required
      />
      <.list_row title="Pinned to" class="-mx-4">
        <:trailing>
          <.picker name="parent" value="" options={[{"Nothing", ""} | @parents]} label="Pinned to" />
        </:trailing>
      </.list_row>
      <details class="text-footnote text-label-2">
        <summary class="cursor-pointer min-h-tap flex items-center">
          How it carves what it holds
        </summary>
        <p>
          <code class="font-mono">clay_negative("{@fixture || "id"}")</code>
          is the held object grown by its clearance and swept along its removal path. Subtract it:
        </p>
        <pre class="font-mono mt-2 p-3 rounded-tile bg-fill-3 overflow-x-auto">{negative_snippet(@fixture || "tape")}</pre>
      </details>
      <.button type="submit" variant="filled" size="lg" block icon="hero-document-plus">
        Create part
      </.button>
    </.form>
    """
  end

  defp negative_snippet(id), do: "difference() {\n  body();\n  clay_negative(\"#{id}\");\n}"

  attr :name, :string, required: true
  attr :role, :string, required: true
  attr :roles, :list, required: true
  attr :parents, :list, required: true
  attr :selected, :string, default: nil

  # Name, role and where it's pinned: what every way of adding an object asks.
  defp add_details(assigns) do
    ~H"""
    <.field label="Name" class="add-name">
      <.text_field name="name" label="Name" placeholder={@name} autocomplete="off" />
    </.field>
    <.group>
      <.list_row title="Role">
        <:trailing>
          <.picker
            name="role"
            value={@role}
            options={Enum.map(@roles, &{role_short(&1), &1})}
            label="Role"
          />
        </:trailing>
      </.list_row>
      <.list_row title="Pinned to">
        <:trailing>
          <.picker
            name="parent"
            value={@selected || ""}
            options={[{"Nothing", ""} | @parents]}
            label="Pinned to"
          />
        </:trailing>
      </.list_row>
    </.group>
    """
  end

  ## Helpers

  @doc "Objects in outliner order with their depth: each object followed by its children."
  def tree(objects) do
    ids = MapSet.new(objects, & &1.id)
    by_parent = Enum.group_by(objects, &if(MapSet.member?(ids, &1.parent), do: &1.parent))
    rows = walk(by_parent, nil, 0, MapSet.new())
    seen = MapSet.new(rows, fn {o, _} -> o.id end)
    # Anything in a parent loop isn't reachable from a root; still list it.
    rows ++ for(o <- objects, not MapSet.member?(seen, o.id), do: {o, 0})
  end

  defp walk(by_parent, parent, depth, seen) do
    for o <- Map.get(by_parent, parent, []),
        not MapSet.member?(seen, o.id),
        row <- [{o, depth} | walk(by_parent, o.id, depth + 1, MapSet.put(seen, o.id))],
        do: row
  end

  @doc "Ids of an object's descendants."
  def descendants(objects, id) do
    children = for o <- objects, o.parent == id, do: o.id
    Enum.reduce(children, MapSet.new(children), &MapSet.union(&2, descendants(objects, &1)))
  end

  # Nothing pins to a volume, so none is offered.
  defp parent_options(objects, o) do
    blocked = MapSet.put(descendants(objects, o.id), o.id)

    for p <- objects, p.role != "volume", not MapSet.member?(blocked, p.id), do: {p.name, p.id}
  end

  def fit_possible?(objects) do
    Enum.any?(objects, &(&1.role == "part")) and
      Enum.any?(objects, &(&1.role in ["fixture", "context"]))
  end

  @doc "Library entries whose name, title, role or description contain every word of `query`."
  def filter_library(library, query) do
    case query |> to_string() |> String.downcase() |> String.split() do
      [] ->
        library

      words ->
        Enum.filter(library, fn entry ->
          text =
            [entry["name"], entry["title"], entry["role"], entry["description"]]
            |> Enum.join(" ")
            |> String.downcase()

          text = String.replace(text, "_", " ")
          Enum.all?(words, &String.contains?(text, &1))
        end)
    end
  end

  # Rendered once by priv/library/build_index.py --images.
  defp library_picture(name) do
    if File.regular?(Application.app_dir(:clay, "priv/static/images/library/#{name}.png")),
      do: "/images/library/#{name}.png"
  end

  defp library_entry(library, %{"type" => "library", "name" => name}),
    do: Enum.find(library, &(&1["name"] == name))

  defp library_entry(_library, _source), do: nil

  defp primitive_dims(source, "box") do
    [x, y, z] = SceneActions.vec3(source["size"])
    [{"x", "Width", x}, {"y", "Depth", y}, {"z", "Height", z}]
  end

  defp primitive_dims(source, "cylinder"),
    do: [{"d", "Diameter", source["d"]}, {"h", "Height", source["h"]}]

  defp primitive_dims(source, _sphere), do: [{"d", "Diameter", source["d"]}]

  defp default(%{"default" => v}), do: v
  defp default(v) when is_number(v), do: v
  defp default(_), do: nil

  # An object that has gone since (a stale check) reads as its humanized id, never a slug.
  defp object_name(objects, id),
    do: Enum.find_value(objects, &(&1.id == id && &1.name)) || humanize(id || "")

  @doc "A role's short name, for pickers and subtitles."
  def role_short("part"), do: "Part"
  def role_short("fixture"), do: "Fixture"
  def role_short("context"), do: "Context"
  def role_short("reference"), do: "Reference"
  def role_short("hardware"), do: "Hardware"
  def role_short(role), do: role && upcase_first(role)

  defp role_hint("part"), do: "Printed. Carves the space for what it holds."

  defp role_hint("fixture"),
    do:
      "Held, never printed. Parts are built around it with clearance, and checked for collisions."

  defp role_hint("context"), do: "What parts mount to, like a wall or rail. Never printed."

  defp role_hint("hardware"),
    do: "Bought: screws, inserts, magnets. Carves its holes and goes on the shopping list."

  defp role_hint(_), do: "A ghost to model against. Never printed or checked."

  defp source_words(%{"type" => "primitive", "shape" => shape}), do: String.capitalize(shape)
  defp source_words(%{"type" => "mesh"}), do: "Scan"
  defp source_words(%{"type" => "outline"}), do: "Traced on the Clay mat"
  defp source_words(_), do: nil

  defp bbox_label(%{"size" => [_, _, _] = size}),
    do: Enum.map_join(size, " × ", &mm/1) <> " mm"

  defp bbox_label(_), do: nil

  # One decimal under 100 mm, none at or above (DESIGN.md 3.9).
  defp mm(v) when is_number(v) and abs(v) >= 100, do: Integer.to_string(round(v))
  defp mm(v) when is_number(v), do: :erlang.float_to_binary(v * 1.0, decimals: 1)

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp first_line(text), do: text |> to_string() |> String.split("\n", trim: true) |> List.first()

  defp blank_nil(""), do: nil
  defp blank_nil(s), do: s

  defp humanize(key), do: key |> to_string() |> String.replace("_", " ") |> upcase_first()

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(s), do: s

  defp image_url(_project, nil), do: nil

  defp image_url(project, path) do
    abs = if Path.type(path) == :absolute, do: path, else: Path.join(project.dir, path)
    Clay.Project.url(project, abs)
  end

  defp entry_errors(upload),
    do: for(entry <- upload.entries, err <- upload_errors(upload, entry), do: {entry, err})

  defp mesh_entry_subtitle(upload, entry) do
    case upload_errors(upload, entry) do
      [err | _] -> upload_error(err)
      [] when entry.progress < 100 -> "Uploading, #{entry.progress}%"
      [] -> "Ready"
    end
  end

  defp upload_error(:too_large), do: "That file is too large."
  defp upload_error(:not_accepted), do: "Clay can't read that kind of file."
  defp upload_error(:too_many_files), do: "Too many files at once."
  defp upload_error(err), do: "The upload failed (#{inspect(err)})."

  @doc "A number for an input: whole numbers without a trailing .0."
  def num(nil), do: ""
  def num(v) when is_integer(v), do: Integer.to_string(v)
  def num(v) when is_float(v), do: v |> SceneActions.tidy() |> to_string()
  def num(v), do: to_string(v)

  # The well shows what the viewer draws: Kiln's role colour for a role default.
  defp well_color(object), do: Clay.Scene.Object.shown_color(object)
end
