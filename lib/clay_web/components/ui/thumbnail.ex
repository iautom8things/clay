defmodule ClayWeb.UI.Thumbnail do
  @moduledoc """
  The thumbnail (DESIGN.md 5.3): a model picture on the studio backdrop, so a
  grid of them reads as one set.
  """
  use Phoenix.Component

  import ClayWeb.UI.Progress

  @doc """
  A model picture. `size="card"` uses the card radius, `"tile"` the small one
  for rows. `aspect` is `"1:1"`, `"4:3"`, `"3:2"` or `"16:10"`. `fit="cover"`
  fills the frame (photos); the default keeps the model whole with a margin.
  `progress` (0..1) lays a determinate ring over it (an upload, a thumbnail
  being made). The inner block shows when there is no `src`.

  ## Examples

      <.thumbnail src={@thumb} alt="Football trophy" aspect="16:10">
        <:badge><.badge tone="pass">Ready to print</.badge></:badge>
      </.thumbnail>
      <.thumbnail size="tile" class="size-12"><.glyph name="hero-cube" /></.thumbnail>
  """
  attr :src, :string, default: nil
  attr :alt, :string, default: ""
  attr :size, :string, default: "card", values: ~w(card tile)
  attr :aspect, :string, default: "1:1", values: ~w(1:1 4:3 3:2 16:10)
  attr :fit, :string, default: "contain", values: ~w(contain cover)
  attr :progress, :any, default: nil, doc: "0..1, or nil"
  attr :class, :any, default: nil
  attr :rest, :global
  slot :badge
  slot :inner_block

  def thumbnail(assigns) do
    ~H"""
    <div
      class={["k-thumb", @size == "tile" && "k-thumb-tile", @class]}
      data-aspect={@aspect}
      data-fit={@fit}
      {@rest}
    >
      <img :if={@src} src={@src} alt={@alt} loading="lazy" decoding="async" />
      <%= if !@src do %>
        {render_slot(@inner_block)}
      <% end %>
      <div :if={@badge != []} class="k-thumb-badge">{render_slot(@badge)}</div>
      <div :if={@progress} class="k-thumb-progress">
        <.ring value={@progress} size="lg" label="Uploading" />
      </div>
    </div>
    """
  end
end
