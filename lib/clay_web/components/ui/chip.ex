defmodule ClayWeb.UI.Chip do
  @moduledoc """
  Small capsules (DESIGN.md 5.3): `chip/1` (suggestions, filters,
  attachments, pickers), `badge/1` (a status that varies between items) and
  `object_dot/1` (an object's color).
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph
  import ClayWeb.UI.Progress

  @doc """
  A 36 px capsule.

  * `default`: a gray chip.
  * `suggestion`: an outlined chip that puts a prompt in the composer.
  * `filter`: `selected` turns it tint-soft (`aria-pressed`). With `name` it
    is a checkbox (or radio with `type="radio"`) inside a label, for forms.
  * `attachment`: `image` (a thumbnail) or a file glyph, a remove button
    (`on_remove`, an event name or `JS`, with a 44 px hit area), and a
    `progress` ring while uploading.
  * `picker`: a `dot` color and an up-down chevron; give it `popovertarget`
    to open a `menu/1`.

  It renders a `<.link>` with `navigate`, `patch` or `href`, a `<button>` with
  `phx-click` or `popovertarget`, otherwise a `<span>`.

  ## Examples

      <.chip variant="suggestion" phx-click="quick" phx-value-text="Make it printable">Make it printable</.chip>
      <.chip variant="filter" selected={@filter == "parts"} phx-click={JS.push("filter", value: %{f: "parts"})}>Parts</.chip>
      <.chip variant="attachment" image={@url} on_remove={JS.push("cancel_upload", value: %{ref: @ref})} remove_label="Remove photo">IMG_2041</.chip>
  """
  attr :variant, :string,
    default: "default",
    values: ~w(default suggestion filter attachment picker)

  attr :loading, :boolean, default: false
  attr :selected, :boolean, default: false
  attr :icon, :string, default: nil
  attr :dot, :string, default: nil, doc: "a color for a leading object_dot"
  attr :image, :string, default: nil, doc: "attachment thumbnail URL"

  attr :thumb, :boolean,
    default: false,
    doc: "an attachment that shows only its picture; the label stays for screen readers"

  attr :progress, :any, default: nil, doc: "0..1 while uploading"
  attr :on_remove, :any, default: nil, doc: "an event name or JS"
  attr :remove_label, :string, default: "Remove"
  attr :name, :string, default: nil, doc: "filter chips in a form: the input name"
  attr :type, :string, default: "checkbox", values: ~w(checkbox radio)
  attr :value, :any, default: "true"
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled popovertarget popovertargetaction form)

  slot :leading,
    doc: "an attachment's own thumbnail in place of `image`, such as a live_img_preview"

  slot :inner_block, required: true

  def chip(assigns) do
    assigns =
      assign(assigns,
        tag: chip_tag(assigns),
        classes: ["k-chip", assigns.variant != "default" && "k-chip-#{assigns.variant}"]
      )

    ~H"""
    <span :if={@on_remove} class={["k-chip-wrap", @class]}>
      <.chip_body {assigns} class={nil} />
      <button
        type="button"
        class="k-chip-remove"
        aria-label={@remove_label}
        phx-click={ClayWeb.UI.to_js(@on_remove)}
      >
        <.glyph name="hero-x-mark-mini" class="size-4" />
      </button>
    </span>
    <.chip_body :if={!@on_remove} {assigns} />
    """
  end

  defp chip_tag(%{name: name}) when name != nil, do: :label

  defp chip_tag(%{navigate: n, patch: p, href: h}) when n != nil or p != nil or h != nil,
    do: :link

  defp chip_tag(%{rest: rest}) do
    if Map.has_key?(rest, :"phx-click") or Map.has_key?(rest, :popovertarget),
      do: :button,
      else: :span
  end

  defp chip_body(assigns) do
    ~H"""
    <%= case @tag do %>
      <% :label -> %>
        <label id={@id} class={[@classes, @class]}>
          <input type={@type} name={@name} value={@value} checked={@selected} {@rest} />
          <.chip_inside {assigns} />
        </label>
      <% :link -> %>
        <.link
          id={@id}
          navigate={@navigate}
          patch={@patch}
          href={@href}
          class={[@classes, @class]}
          data-loading={@loading}
          aria-busy={@loading && "true"}
          {@rest}
        >
          <.chip_inside {assigns} />
        </.link>
      <% :button -> %>
        <button
          id={@id}
          type="button"
          class={[@classes, @class]}
          data-loading={@loading}
          aria-busy={@loading && "true"}
          aria-pressed={@variant == "filter" && to_string(@selected)}
          data-server-selected={@variant == "filter" && to_string(@selected)}
          {@rest}
        >
          <.chip_inside {assigns} />
        </button>
      <% :span -> %>
        <span id={@id} class={[@classes, @class]} data-selected={@selected} {@rest}>
          <.chip_inside {assigns} />
        </span>
    <% end %>
    """
  end

  defp chip_inside(assigns) do
    ~H"""
    <img :if={@image} src={@image} alt="" />
    {render_slot(@leading)}
    <span
      :if={@variant == "attachment" && !@image && @leading == [] && !@progress && !@icon}
      class="k-chip-file"
    >
      <.glyph name="hero-document-mini" class="size-4" />
    </span>
    <.ring :if={@progress} value={@progress} size="md" label="Uploading" />
    <.object_dot :if={@dot} color={@dot} />
    <.glyph :if={@icon} name={@icon} class="size-4.5" />
    <span class={["k-trunc", @thumb && "sr-only"]}>{render_slot(@inner_block)}</span>
    <.glyph :if={@variant == "picker"} name="hero-chevron-up-down-mini" class="size-4" />
    """
  end

  @doc """
  A capsule label for a state that varies between items: a collision, a stale
  guide, "Ready to print". Never one that repeats on every item.

  ## Examples

      <.badge tone="pass" icon="hero-check-mini">Ready to print</.badge>
      <.badge tone="fail">Collision</.badge>
  """
  attr :tone, :string, default: "neutral", values: ~w(neutral tint agent live pass warn fail note)
  attr :icon, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def badge(assigns) do
    ~H"""
    <span class={["k-badge", @class]} data-tone={@tone} {@rest}>
      <.glyph :if={@icon} name={@icon} class="size-3.5" />{render_slot(@inner_block)}
    </span>
    """
  end

  @doc """
  An object's color: a 12 px circle (`sm`, in rows) or a 28 px rounded square
  (`lg`, the inspector header and the color well's face). A 1 px inner ring
  keeps any color visible on any surface. Without `color` it is the Signal part color
  of a part. With `role`, a color that is still that role's old default (the
  amber part, the sky fixture, ...) shows as Signal's role color, the way the
  viewer draws it (DESIGN.md 3.1). Decorative unless given `label`.

  ## Examples

      <.object_dot color={@object.color} role={@object.role} />
      <.object_dot size="lg" color="#1f3a68" label="Navy" />
  """
  attr :color, :string, default: nil
  attr :role, :string, default: nil, doc: "the object's scene role"
  attr :size, :string, default: "sm", values: ~w(sm lg)
  attr :label, :string, default: nil
  attr :class, :any, default: nil

  # The colors the server still writes into scene rows as role defaults.
  @legacy %{
    "part" => "#f59e0b",
    "fixture" => "#60a5fa",
    "context" => "#a8a29e",
    "reference" => "#a78bfa",
    "hardware" => "#cbd5e1"
  }

  def object_dot(assigns) do
    assigns = assign(assigns, :color, dot_color(assigns.role, assigns.color))

    ~H"""
    <span
      class={["k-dot", @size == "lg" && "k-dot-lg", @class]}
      style={@color && "--k-dot: #{@color}"}
      role={@label && "img"}
      aria-label={@label}
      aria-hidden={!@label && "true"}
    />
    """
  end

  defp dot_color(role, color) when is_map_key(@legacy, role) do
    if is_nil(color) or String.downcase(color) == @legacy[role],
      do: "var(--k-role-#{role})",
      else: color
  end

  defp dot_color(_role, color), do: color
end
