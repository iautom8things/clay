defmodule ClayWeb.UI.Button do
  @moduledoc """
  Buttons (DESIGN.md 5.1): `button/1`, a capsule with a label, and
  `icon_button/1`, a 44 px circle with one icon. Both take the caller's
  `phx-click` (an event name or a `JS` command); they never name an event.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph

  @link_attrs ~w(navigate patch href)a

  @doc """
  A capsule button. Renders a `<.link>` when given `navigate`, `patch` or `href`.

  Variants: `filled` (the one primary action of a region), `tinted`, `gray`
  (the default secondary), `plain` (text only), `destructive`, `glass` (over
  the canvas; add `tint_text` for the Print button). Sizes: `lg` 52 px,
  `md` 44 px, `sm` 34 px with a 44 px hit area.

  `loading` shows the spinner in place of the leading icon and blocks taps.
  The spinner also shows by itself while LiveView marks the button
  `phx-click-loading`, or a submit button inside a `phx-submit-loading` form.

  ## Examples

      <.button variant="filled" size="lg" block icon="hero-arrow-down-tray" phx-click="export_download">
        Download print file
      </.button>
      <.button variant="glass" tint_text icon="hero-printer" phx-click={JS.push("export_open")}>Print</.button>
      <.button navigate={~p"/"} variant="plain" icon="hero-chevron-left">Projects</.button>
  """
  attr :variant, :string,
    default: "gray",
    values: ~w(filled tinted gray plain destructive glass)

  attr :size, :string, default: "md", values: ~w(lg md sm)
  attr :icon, :string, default: nil, doc: "leading icon (hero-* or k-*)"
  attr :trailing_icon, :string, default: nil
  attr :loading, :boolean, default: false
  attr :block, :boolean, default: false, doc: "full width"
  attr :tint_text, :boolean, default: false, doc: "tint-colored label on a glass button"
  attr :type, :string, default: "button"
  attr :class, :any, default: nil
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil

  attr :rest, :global,
    include:
      ~w(disabled form name value method download replace popovertarget popovertargetaction target rel)

  slot :inner_block, required: true

  def button(assigns) do
    assigns =
      assign(assigns,
        classes: [
          "k-btn",
          "k-btn-#{assigns.variant}",
          assigns.size != "md" && "k-btn-#{assigns.size}",
          assigns.block && "k-btn-block",
          assigns.tint_text && "k-btn-tint-text",
          assigns.class
        ],
        icon_size: if(assigns.size == "sm", do: "size-4.5", else: "size-5")
      )

    if Enum.any?(@link_attrs, &assigns[&1]) do
      ~H"""
      <.link
        navigate={@navigate}
        patch={@patch}
        href={@href}
        class={@classes}
        data-loading={@loading}
        aria-busy={@loading && "true"}
        {@rest}
      >
        <.button_inside {assigns} />
      </.link>
      """
    else
      ~H"""
      <button
        type={@type}
        class={@classes}
        data-loading={@loading}
        aria-busy={@loading && "true"}
        {@rest}
      >
        <.button_inside {assigns} />
      </button>
      """
    end
  end

  defp button_inside(assigns) do
    ~H"""
    <%!-- Decorative: the button's own name stays its label; aria-busy says it works. --%>
    <span class="k-btn-spin k-ring k-ring-sm k-ring-spin" data-tone="current" aria-hidden="true" />
    <.glyph :if={@icon} name={@icon} class={["k-btn-lead", @icon_size]} />
    {render_slot(@inner_block)}
    <.glyph :if={@trailing_icon} name={@trailing_icon} class={@icon_size} />
    """
  end

  @doc """
  A 44 px circle with one icon. `label` is required: it is the accessible name
  and the tooltip.

  Variants: `plain` (default), `gray`, `glass`, `filled`, `dark` (the Stop
  button). `size="sm"` draws 36 px and keeps the 44 px hit area. `pressed`
  makes it a toggle (`aria-pressed`, tint fill when on).

  ## Examples

      <.icon_button icon="hero-ellipsis-horizontal" label="Menu" variant="glass" />
      <.icon_button icon="hero-arrow-up" label="Send" variant="filled" type="submit" />
      <.icon_button icon="k-section" label="Section" pressed={@section?} phx-click={JS.push("viewer_section")} />
  """
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :variant, :string, default: "plain", values: ~w(plain gray glass filled dark)
  attr :size, :string, default: "md", values: ~w(md sm)
  attr :loading, :boolean, default: false
  attr :pressed, :boolean, default: nil, doc: "nil: not a toggle"
  attr :tooltip, :boolean, default: true, doc: "show `label` as the native tooltip"
  attr :type, :string, default: "button"
  attr :class, :any, default: nil
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil

  attr :rest, :global,
    include:
      ~w(disabled form name value method download replace popovertarget popovertargetaction target rel)

  def icon_button(assigns) do
    assigns =
      assign(assigns,
        classes: [
          "k-icon-btn",
          "k-icon-btn-#{assigns.variant}",
          assigns.size == "sm" && "k-icon-btn-sm",
          assigns.class
        ],
        icon_class: if(assigns.size == "sm", do: "size-5", else: "size-6")
      )

    if Enum.any?(@link_attrs, &assigns[&1]) do
      ~H"""
      <.link
        navigate={@navigate}
        patch={@patch}
        href={@href}
        class={@classes}
        data-loading={@loading}
        aria-busy={@loading && "true"}
        aria-label={@label}
        title={@tooltip && @label}
        {@rest}
      >
        <span class="k-btn-spin k-ring k-ring-sm k-ring-spin" data-tone="current" aria-hidden="true" />
        <.glyph name={@icon} class={["k-btn-lead", @icon_class]} />
      </.link>
      """
    else
      ~H"""
      <button
        type={@type}
        class={@classes}
        data-loading={@loading}
        aria-busy={@loading && "true"}
        aria-label={@label}
        aria-pressed={pressed(@pressed)}
        title={@tooltip && @label}
        {@rest}
      >
        <span class="k-btn-spin k-ring k-ring-sm k-ring-spin" data-tone="current" aria-hidden="true" />
        <.glyph name={@icon} class={["k-btn-lead", @icon_class]} />
      </button>
      """
    end
  end

  defp pressed(nil), do: nil
  defp pressed(on), do: to_string(on)
end
