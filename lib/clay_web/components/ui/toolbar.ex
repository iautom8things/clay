defmodule ClayWeb.UI.Toolbar do
  @moduledoc """
  Canvas chrome (DESIGN.md 5.6): `glass_bar/1` (the rail and the desktop
  toolbar), `tool_button/1`, `tool_separator/1` and `kbd/1`. The viewer's JS
  draws its own chrome with the same look; these are for HEEx chrome such as
  the guide's step player.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph

  @doc """
  A glass capsule of tools, horizontal or vertical (`axis`), `role="toolbar"`.

  ## Examples

      <.glass_bar label="View" axis="vertical">
        <.tool_button icon="k-fit" label="Fit" shortcut="F" phx-click={JS.dispatch("clay:fit")} />
        <.tool_separator />
        <.tool_button icon="hero-ellipsis-horizontal" label="More" />
      </.glass_bar>
  """
  attr :label, :string, required: true
  attr :axis, :string, default: "horizontal", values: ~w(horizontal vertical)
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def glass_bar(assigns) do
    ~H"""
    <div
      id={@id}
      class={["k-glass-bar", @class]}
      role="toolbar"
      aria-label={@label}
      aria-orientation={@axis}
      data-axis={@axis}
      {@rest}
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  A 44 px tool. `label` is the accessible name and, on a desktop pointer, a
  glass tooltip with the `shortcut` in a `kbd`. `show_label` prints the label
  under the icon (the More popover grid). `pressed` makes it a toggle; an
  active mode is a filled tint capsule.

  ## Examples

      <.tool_button icon="k-section" label="Section" shortcut="S" pressed={@section} phx-click={JS.push("viewer_section")} />
  """
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :shortcut, :string, default: nil
  attr :pressed, :boolean, default: nil
  attr :show_label, :boolean, default: false
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled popovertarget popovertargetaction)

  def tool_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      class={["k-tool", @show_label && "k-tool-labeled", @class]}
      aria-label={@label}
      aria-pressed={@pressed != nil && to_string(@pressed)}
      aria-keyshortcuts={@shortcut}
      {@rest}
    >
      <.glyph name={@icon} class="size-6" />
      <span :if={@show_label} aria-hidden="true">{@label}</span>
      <span :if={!@show_label} class="k-tip" aria-hidden="true">
        {@label}<.kbd :if={@shortcut}>{@shortcut}</.kbd>
      </span>
    </button>
    """
  end

  @doc "A thin separator between groups of tools in a `glass_bar/1`."
  def tool_separator(assigns) do
    ~H"""
    <span class="k-tool-sep" role="separator"></span>
    """
  end

  @doc """
  A key cap for tooltips and menu hints.

  ## Examples

      <.kbd>⌘K</.kbd>
  """
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def kbd(assigns) do
    ~H"""
    <kbd class={["k-kbd", @class]}>{render_slot(@inner_block)}</kbd>
    """
  end
end
