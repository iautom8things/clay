defmodule ClayWeb.UI.Card do
  @moduledoc """
  Cards and stats (DESIGN.md 5.3). A card is one unit you act on: media edge to
  edge, a title, a meta line, a body and at most two actions. No card in a
  card, no tabs or nested scroll inside.
  """
  use Phoenix.Component

  @doc """
  A card. `inset` (default) is `surface-2` without a shadow, for sheets and the
  chat; `on_canvas` is `surface` with the float shadow.

  ## Examples

      <.card title="Textured the stand" meta="Knurl · 0.6 mm">
        <:media><img src={@before} alt="" /></:media>
        Applied to the outer wall.
        <:action><.button size="sm" phx-click="plugin_revert" phx-value-id={@run}>Undo</.button></:action>
        <:action><.button size="sm" variant="plain">Details</.button></:action>
      </.card>
  """
  attr :variant, :string, default: "inset", values: ~w(inset on_canvas)
  attr :title, :string, default: nil
  attr :meta, :string, default: nil
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  slot :media do
    attr :class, :any, doc: "aspect ratio or height, such as aspect-[3/2]"
  end

  slot :trailing, doc: "beside the title: a badge or an icon button"
  slot :inner_block
  slot :action, doc: "up to two"

  def card(assigns) do
    ~H"""
    <article
      id={@id}
      class={["k-card", @variant == "on_canvas" && "k-card-canvas", @class]}
      {@rest}
    >
      <div :for={media <- @media} class={["k-card-media", media[:class]]}>
        {render_slot(media)}
      </div>
      <div :if={@title || @meta || @inner_block != []} class="k-card-body">
        <div :if={@title || @trailing != []} class="k-card-head">
          <div class="min-w-0 flex-1">
            <h3 :if={@title} class="k-card-title">{@title}</h3>
            <p :if={@meta} class="k-card-meta">{@meta}</p>
          </div>
          {render_slot(@trailing)}
        </div>
        <p :if={!@title && @meta} class="k-card-meta">{@meta}</p>
        <div :if={@inner_block != []} class="k-card-content">{render_slot(@inner_block)}</div>
      </div>
      <div :if={@action != []} class="k-card-actions">
        <%= for action <- Enum.take(@action, 2) do %>
          {render_slot(action)}
        <% end %>
      </div>
    </article>
    """
  end

  @doc """
  A big number with a small unit and a footnote caption. Put two to four in a
  `stat_group/1`; hairlines separate them.

  ## Examples

      <.stat_group>
        <.stat value="3" label="plates" />
        <.stat value="2" unit="h" label="printing" />
        <.stat value="52" unit="g" label="PLA" />
      </.stat_group>
  """
  attr :value, :any, required: true
  attr :unit, :string, default: nil
  attr :label, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, doc: "replaces value and unit, e.g. 2 h 26 min with two units"

  def stat(assigns) do
    ~H"""
    <div class={["k-stat", @class]}>
      <div class="k-stat-n">
        <%= if @inner_block != [] do %>
          {render_slot(@inner_block)}
        <% else %>
          {@value}<small :if={@unit}>{@unit}</small>
        <% end %>
      </div>
      <div class="k-stat-k">{@label}</div>
    </div>
    """
  end

  @doc "A row of `stat/1`s separated by hairlines."
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def stat_group(assigns) do
    ~H"""
    <div class={["k-stats", @class]} {@rest}>{render_slot(@inner_block)}</div>
    """
  end
end
