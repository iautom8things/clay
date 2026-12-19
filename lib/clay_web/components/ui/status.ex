defmodule ClayWeb.UI.Status do
  @moduledoc """
  Status (DESIGN.md 5.3): `status/1`, a circular glyph on a soft tone,
  `status_text/1`, an inline footnote status, and `notice/1`, an inline banner.
  Color is never the only signal: every tone pairs with a glyph shape.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph

  @glyphs %{
    "check" => "hero-check-mini",
    "triangle" => "hero-exclamation-triangle-mini",
    "cross" => "hero-x-mark-mini",
    "clock" => "hero-clock-mini",
    "info" => "hero-information-circle-mini"
  }

  @tone_glyph %{
    "pass" => "check",
    "warn" => "triangle",
    "fail" => "cross",
    "note" => "info",
    "tint" => "info",
    "neutral" => "clock"
  }

  @notice_icons %{
    "neutral" => "hero-information-circle",
    "note" => "hero-information-circle",
    "pass" => "hero-check-circle",
    "warn" => "hero-exclamation-triangle",
    "fail" => "hero-exclamation-circle"
  }

  @doc """
  A 30 px circle (20 px with `size="sm"`) with a glyph on the tone's soft
  color, for a `list_row`'s leading slot. `glyph` defaults from the tone:
  pass check, warn triangle, fail cross, note info, neutral clock. `label`
  is read by screen readers.

  ## Examples

      <.status tone="pass" label="Prints as it is" />
      <.status tone="note" glyph="clock" label="Not checked" />
  """
  attr :tone, :string, default: "neutral", values: ~w(neutral tint pass warn fail note)
  attr :glyph, :string, default: nil, values: [nil, "check", "triangle", "cross", "clock", "info"]
  attr :size, :string, default: "md", values: ~w(md sm)
  attr :label, :string, default: nil
  attr :class, :any, default: nil

  def status(assigns) do
    assigns = assign(assigns, :icon, icon(assigns.tone, assigns.glyph))

    ~H"""
    <span
      class={["k-status", @size == "sm" && "k-status-sm", @class]}
      data-tone={@tone}
      role={@label && "img"}
      aria-label={@label}
      aria-hidden={!@label && "true"}
    >
      <.glyph name={@icon} class={if(@size == "sm", do: "size-3", else: "size-4.5")} />
    </span>
    """
  end

  @doc """
  An inline status in footnote: a small toned glyph and the words.

  ## Examples

      <.status_text tone="pass">Checked 4 min ago</.status_text>
  """
  attr :tone, :string, default: "neutral", values: ~w(neutral tint pass warn fail note)
  attr :glyph, :string, default: nil, values: [nil, "check", "triangle", "cross", "clock", "info"]
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def status_text(assigns) do
    assigns = assign(assigns, :icon, icon(assigns.tone, assigns.glyph))

    ~H"""
    <span class={["k-status-text", @class]} data-tone={@tone} {@rest}>
      <.glyph name={@icon} class="size-4" />{render_slot(@inner_block)}
    </span>
    """
  end

  @doc """
  An inline banner inside a sheet or panel: a soft tone, a glyph, one or two
  lines (`title` in semibold, then the inner block) and at most one `action`.
  `fail` notices are `role="alert"`, the rest `role="status"`.

  ## Examples

      <.notice tone="warn" title="Showing the last good version">
        The newest change didn't render.
        <:action><.button size="sm" variant="plain" phx-click="fix">Fix it</.button></:action>
      </.notice>
  """
  attr :tone, :string, default: "note", values: ~w(neutral note pass warn fail)
  attr :title, :string, default: nil
  attr :icon, :string, default: nil
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block
  slot :action

  def notice(assigns) do
    assigns = assign(assigns, :icon, assigns.icon || Map.fetch!(@notice_icons, assigns.tone))

    ~H"""
    <div
      id={@id}
      class={["k-notice", @class]}
      data-tone={@tone}
      role={if(@tone == "fail", do: "alert", else: "status")}
      {@rest}
    >
      <.glyph name={@icon} class="size-5" />
      <div class="k-notice-main">
        <div :if={@title} class="k-notice-title">{@title}</div>
        {render_slot(@inner_block)}
      </div>
      <div :if={@action != []} class="k-notice-action">{render_slot(@action)}</div>
    </div>
    """
  end

  defp icon(tone, nil), do: Map.fetch!(@glyphs, Map.fetch!(@tone_glyph, tone))
  defp icon(_tone, glyph), do: Map.fetch!(@glyphs, glyph)
end
