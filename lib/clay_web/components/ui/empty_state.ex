defmodule ClayWeb.UI.EmptyState do
  @moduledoc """
  The empty state (DESIGN.md 5.3, 6.6): say what this place is for and offer
  the first step.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph

  @doc """
  A 56 px glyph in a gray circle (or the `illustration` slot), a title, two
  lines of body at most, and `actions`: up to three suggestion chips or one
  button.

  ## Examples

      <.empty_state icon="hero-chat-bubble-left-right" title="Start with a description or photos">
        Say what it's for and roughly how big. Clay models it and shows you.
        <:actions>
          <.chip variant="suggestion" phx-click="quick" phx-value-text="Describe it">Describe it</.chip>
        </:actions>
      </.empty_state>
  """
  attr :title, :string, required: true
  attr :icon, :string, default: nil
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :illustration
  slot :inner_block
  slot :actions

  def empty_state(assigns) do
    ~H"""
    <div id={@id} class={["k-empty", @class]} {@rest}>
      {render_slot(@illustration)}
      <span :if={@illustration == [] && @icon} class="k-empty-glyph">
        <.glyph name={@icon} class="size-7" />
      </span>
      <h3 class="k-empty-title">{@title}</h3>
      <p :if={@inner_block != []} class="k-empty-body">{render_slot(@inner_block)}</p>
      <div :if={@actions != []} class="k-empty-actions">{render_slot(@actions)}</div>
    </div>
    """
  end
end
