defmodule ClayWeb.Project.Shortcuts do
  @moduledoc """
  Keyboard shortcut cheatsheet modal (`?`) rendered in Kiln glass over the
  workspace. Opens via the `?` key (outside text fields), the header
  `?` button, the `⋯` menu, or `⌘K` Commands.
  """
  use ClayWeb, :html

  @groups [
    %{
      id: "cad",
      title: "CAD & Editing",
      local_only: true,
      items: [
        {["⌘", "Z"], "Undo last gesture"},
        {["⇧", "⌘", "Z"], "Redo"},
        {["⌘", "D"], "Duplicate selected part or volume"},
        {["⌘", "K"], "Command palette"},
        {["⌘", "P"], "Print & export"}
      ]
    },
    %{
      id: "transform",
      title: "Transform & Tools",
      items: [
        {["G", "/", "W"], "Move gizmo"},
        {["R", "/", "E"], "Rotate gizmo"},
        {["S"], "Scale / Morph (selected) or Section"},
        {["X"], "Explode assembly"},
        {["M"], "Measure point-to-point"},
        {["C"], "Paint filament colors"},
        {["K"], "Curve split"},
        {["L"], "Toggle part labels"},
        {["D"], "Toggle 3D bounding-box dimensions"}
      ]
    },
    %{
      id: "camera",
      title: "Camera & View Cube",
      items: [
        {["0"], "Isometric view (or Home)"},
        {["1", "–", "6"], "Top · Bottom · Front · Back · Left · Right"},
        {["F"], "Fit whole model in view"},
        {["Z"], "Focus selected part"},
        {["+", "/", "−"], "Zoom in / out"},
        {["←", "→", "↑", "↓"], "Orbit 15° (hold Shift for 90°)"}
      ]
    },
    %{
      id: "selection",
      title: "Selection & Navigation",
      items: [
        {["Click"], "Select part · click again to cycle volumes"},
        {["2× Click"], "Zoom to part (empty space fits all)"},
        {["Drag"], "Orbit camera (or drag View Cube)"},
        {["⇧", "Drag"], "Pan camera (or right-drag)"},
        {["Esc"], "Cancel tool · clear selection · close modal"}
      ]
    },
    %{
      id: "multicam",
      title: "Live Agent & Multicam",
      local_only: true,
      items: [
        {["⇧", "L"], "Resume following agent camera"},
        {["1", "–", "4"], "Focus contender tile (Compare)"},
        {["D"], "Changes only (Compare)"},
        {["`"], "Hold to blink with Main (Compare)"},
        {["⇧", "F"], "Follow leader (Compare)"},
        {["?"], "Toggle this shortcuts sheet"}
      ]
    }
  ]

  @doc "Shortcut groups for the cheatsheet modal (omits local-only groups on hosted)."
  def groups(hosted \\ false) do
    if hosted, do: Enum.reject(@groups, &Map.get(&1, :local_only, false)), else: @groups
  end

  attr :hosted, :boolean, default: false

  def modal(assigns) do
    assigns = assign(assigns, :groups, groups(assigns.hosted))

    ~H"""
    <div
      id="shortcuts-modal"
      popover="auto"
      class="shell-shortcuts glass-strong"
      role="dialog"
      aria-label="Keyboard shortcuts"
    >
      <div class="shell-shortcuts-head">
        <div>
          <h2 class="text-headline">Keyboard shortcuts</h2>
          <p class="text-footnote text-label-2">
            Direct CAD, camera presets, and workspace controls
          </p>
        </div>
        <.icon_button
          id="shortcuts-close"
          icon="hero-x-mark"
          label="Close shortcuts"
          variant="plain"
          popovertarget="shortcuts-modal"
          popovertargetaction="hide"
        />
      </div>
      <div class="shell-shortcuts-grid">
        <section
          :for={group <- @groups}
          id={"shortcuts-group-#{group.id}"}
          class="shell-shortcuts-group"
        >
          <h3 class="shell-shortcuts-title">{group.title}</h3>
          <dl class="shell-shortcuts-list">
            <div :for={{keys, label} <- group.items} class="shell-shortcuts-row">
              <dt>{label}</dt>
              <dd class="shell-shortcuts-keys">
                <%= for token <- keys do %>
                  <%= if token in ["/", "–"] do %>
                    <span class="shell-shortcuts-sep" aria-hidden="true">{token}</span>
                  <% else %>
                    <kbd class="k-kbd">{token}</kbd>
                  <% end %>
                <% end %>
              </dd>
            </div>
          </dl>
        </section>
      </div>
      <p class="shell-shortcuts-foot text-footnote text-label-2">
        Press <kbd class="k-kbd">?</kbd> to toggle · <kbd class="k-kbd">Esc</kbd> to close
      </p>
    </div>
    """
  end
end
