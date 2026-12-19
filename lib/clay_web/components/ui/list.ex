defmodule ClayWeb.UI.List do
  @moduledoc """
  Grouped lists (DESIGN.md 5.2): `group/1`, an inset rounded container, and
  `list_row/1`, the row that replaces object rows, history rows, menu rows in
  sheets and the rest. Group with space and fills, not borders; hairlines
  inside a group are inset to the title.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph

  @doc """
  An inset grouped list. On the canvas it is `surface`; inside a sheet (or any
  element with class `k-on-surface`) it is `surface-2`. `header` is a footnote
  above it, `footer` the help text below.

  ## Examples

      <.group header="Size" footer="Exact sizes in millimetres.">
        <.list_row title="Width"><:trailing>47.1 mm</:trailing></.list_row>
      </.group>
  """
  attr :header, :string, default: nil
  attr :footer, :string, default: nil
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def group(assigns) do
    ~H"""
    <section id={@id} class={["k-group-wrap", @class]} {@rest}>
      <h3 :if={@header} class="k-group-head">{@header}</h3>
      <div class="k-group">{render_slot(@inner_block)}</div>
      <p :if={@footer} class="k-group-foot">{@footer}</p>
    </section>
    """
  end

  @doc """
  A list row: `leading` (or `icon` in a 30 px tile, toned by `icon_tone`),
  `title`, `subtitle`, `trailing` (a value, a switch, a badge, a button),
  `chevron`.

  It renders as a `<.link>` with `navigate`, `patch` or `href`; a `<button>`
  when given `phx-click` or `popovertarget`; a `<label>` with `as="label"`
  (a row whose whole surface toggles its switch); otherwise a `<div>`.
  `selected` gives it the tint-soft background; `destructive` turns the title
  red.

  ## Examples

      <.list_row icon="hero-clock" title="History" chevron phx-click={JS.push("sheet", value: %{sheet: "history"})} />
      <.list_row title="Stand" subtitle="Part · Light gray PLA" selected>
        <:leading><.object_dot color="#d3c1ac" /></:leading>
      </.list_row>
  """
  attr :title, :string, default: nil
  attr :wrap_title, :boolean, default: false
  attr :subtitle, :string, default: nil
  attr :icon, :string, default: nil
  attr :icon_tone, :string, default: "neutral", values: ~w(neutral tint pass warn fail note)
  attr :chevron, :boolean, default: false
  attr :loading, :boolean, default: false
  attr :selected, :boolean, default: false
  attr :destructive, :boolean, default: false
  attr :as, :string, default: nil, values: [nil, "div", "button", "label", "summary"]
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil
  attr :id, :string, default: nil
  attr :class, :any, default: nil

  attr :rest, :global,
    include:
      ~w(disabled type for form name value popovertarget popovertargetaction replace target rel download)

  slot :leading
  slot :trailing
  slot :inner_block, doc: "extra content under the subtitle"

  def list_row(assigns) do
    assigns =
      assign(assigns,
        tag: tag(assigns),
        classes: [
          "k-row",
          assigns.subtitle && "k-row-2",
          (assigns.icon || assigns.leading != []) && "k-row-lead",
          assigns.class
        ]
      )

    ~H"""
    <%= case @tag do %>
      <% :link -> %>
        <.link
          id={@id}
          navigate={@navigate}
          patch={@patch}
          href={@href}
          class={@classes}
          data-loading={@loading}
          aria-busy={@loading && "true"}
          data-selected={@selected}
          data-server-selected={to_string(@selected)}
          aria-current={@selected && "true"}
          data-destructive={@destructive}
          {@rest}
        >
          <.row_inside {assigns} />
        </.link>
      <% :button -> %>
        <button
          id={@id}
          type="button"
          class={@classes}
          data-loading={@loading}
          aria-busy={@loading && "true"}
          data-selected={@selected}
          data-server-selected={to_string(@selected)}
          aria-current={@selected && "true"}
          data-destructive={@destructive}
          {@rest}
        >
          <.row_inside {assigns} />
        </button>
      <% tag -> %>
        <.dynamic_tag
          tag_name={tag}
          id={@id}
          class={@classes}
          data-loading={@loading}
          aria-busy={@loading && "true"}
          data-selected={@selected}
          data-server-selected={to_string(@selected)}
          data-destructive={@destructive}
          {@rest}
        >
          <.row_inside {assigns} />
        </.dynamic_tag>
    <% end %>
    """
  end

  defp tag(%{navigate: n, patch: p, href: h}) when n != nil or p != nil or h != nil, do: :link
  defp tag(%{as: "button"}), do: :button
  defp tag(%{as: as}) when as in ~w(div label summary), do: as

  defp tag(%{rest: rest}) do
    if Map.has_key?(rest, :"phx-click") or Map.has_key?(rest, :popovertarget),
      do: :button,
      else: "div"
  end

  defp row_inside(assigns) do
    ~H"""
    <span :if={@icon} class="k-row-icon" data-tone={@icon_tone}>
      <.glyph name={@icon} class="size-4.5" />
    </span>
    {render_slot(@leading)}
    <span class="k-row-main">
      <span :if={@title} class={["k-row-title block", !@wrap_title && "k-trunc"]}>{@title}</span>
      <span :if={@subtitle} class="k-row-sub block">{@subtitle}</span>
      {render_slot(@inner_block)}
    </span>
    <span :if={@trailing != []} class="k-row-trail">{render_slot(@trailing)}</span>
    <.glyph :if={@chevron} name="hero-chevron-right-micro" class="k-row-chev size-4" />
    """
  end
end
