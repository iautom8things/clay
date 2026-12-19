defmodule ClayWeb.UI.Disclosure do
  @moduledoc """
  The disclosure (DESIGN.md 5.2): a list row with a rotating chevron that
  reveals content under it. `<details>`/`<summary>` underneath, so it works
  without JS; the person's open or closed choice survives server patches.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph

  alias Phoenix.LiveView.JS

  @doc """
  A disclosure row. `open` is only the initial state.

  ## Examples

      <.group>
        <.disclosure id="rotation" title="Rotation" icon="k-rotate">
          ...
        </.disclosure>
      </.group>
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :icon, :string, default: nil
  attr :open, :boolean, default: false
  attr :class, :any, default: nil
  attr :rest, :global
  slot :leading, doc: "before the title, like list_row's: a status, a dot"
  slot :trailing
  slot :inner_block, required: true

  def disclosure(assigns) do
    ~H"""
    <details
      id={@id}
      class={["k-disclosure", @class]}
      open={@open}
      phx-mounted={JS.ignore_attributes(["open"])}
      {@rest}
    >
      <summary class={["k-row", @subtitle && "k-row-2", (@icon || @leading != []) && "k-row-lead"]}>
        <span :if={@icon} class="k-row-icon"><.glyph name={@icon} class="size-4.5" /></span>
        {render_slot(@leading)}
        <span class="k-row-main">
          <span class="k-row-title block k-trunc">{@title}</span>
          <span :if={@subtitle} class="k-row-sub block">{@subtitle}</span>
        </span>
        <span :if={@trailing != []} class="k-row-trail">{render_slot(@trailing)}</span>
        <.glyph name="hero-chevron-right-micro" class="k-disclosure-chev size-4" />
      </summary>
      <div class="k-disclosure-body">{render_slot(@inner_block)}</div>
    </details>
    """
  end
end
