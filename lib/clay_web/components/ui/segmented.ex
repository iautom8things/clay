defmodule ClayWeb.UI.Segmented do
  @moduledoc """
  The segmented control (DESIGN.md 5.2): 2 to 6 options in a capsule track,
  the selected one a raised capsule that slides.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph
  alias Phoenix.LiveView.JS

  @doc """
  A segmented control.

  * Without `name` it is a row of buttons, a `tablist` when `tabs` is true.
    A tap sends `event` with `phx-value-<param>` set to the option's value,
    or runs the option's own `click` (a `JS` command).
  * With `name` it renders radio inputs for a form (`phx-change` on the form).

  Each option is a map with `value` and `label`, and optionally `id`, `count`
  (shown in label 2), `icon`, `dot` (an attention dot), `error` (a fail glyph),
  `disabled`, `controls` (the panel id, for tabs) and `click`. Tuples
  `{value, label}` work too.

  ## Examples

      <.segmented
        tabs
        label="Sections"
        value={@tab}
        event="tab"
        param="tab"
        options={[
          %{value: "chat", label: "Chat", id: "tab-chat"},
          %{value: "objects", label: "Objects", id: "tab-objects", count: 9},
          %{value: "tune", label: "Tune", id: "tab-tune"}
        ]}
      />
      <.segmented name="axis" value={@axis} label="Axis" options={[{"x", "X"}, {"y", "Y"}, {"z", "Z"}]} />
  """
  attr :options, :list, required: true
  attr :value, :any, default: nil
  attr :label, :string, required: true, doc: "accessible name of the group"
  attr :event, :any, default: nil, doc: "the caller's event name or JS, sent on a tap"

  attr :param, :string,
    default: "value",
    doc: "the phx-value-* key that carries the option's value"

  attr :name, :string, default: nil, doc: "radio inputs for a form instead of buttons"
  attr :tabs, :boolean, default: false, doc: "role=tablist; options become tabs"
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  def segmented(assigns) do
    options = Enum.map(assigns.options, &normalize/1)

    assigns =
      assign(assigns,
        options: options,
        role:
          cond do
            assigns.name -> "radiogroup"
            assigns.tabs -> "tablist"
            true -> "group"
          end
      )

    ~H"""
    <div
      id={@id}
      class={["k-seg", @class]}
      role={@role}
      aria-label={@label}
      style={"--n: #{length(@options)}"}
      {@rest}
    >
      <span class="k-seg-thumb" aria-hidden="true"></span>
      <%= for opt <- @options do %>
        <label
          :if={@name}
          class="k-seg-opt"
          id={opt[:id]}
          aria-disabled={opt[:disabled] && "true"}
        >
          <input
            type="radio"
            name={@name}
            value={opt.value}
            checked={selected?(opt, @value)}
            disabled={opt[:disabled]}
          />
          <.seg_inside opt={opt} />
        </label>
        <button
          :if={!@name}
          type="button"
          id={opt[:id]}
          class="k-seg-opt"
          role={@tabs && "tab"}
          aria-selected={@tabs && to_string(selected?(opt, @value))}
          aria-pressed={!@tabs && to_string(selected?(opt, @value))}
          data-server-selected={to_string(selected?(opt, @value))}
          aria-controls={opt[:controls]}
          disabled={opt[:disabled]}
          phx-click={select_then_push(@id, @tabs, opt[:click] || @event)}
          {%{"phx-value-#{@param}" => opt.value}}
        >
          <.seg_inside opt={opt} />
        </button>
      <% end %>
    </div>
    """
  end

  defp seg_inside(assigns) do
    ~H"""
    <.glyph :if={@opt[:icon]} name={@opt.icon} class="size-4.5" />
    <span :if={@opt.label} class="k-trunc">{@opt.label}</span>
    <span :if={@opt[:count]} class="k-seg-count">{@opt.count}</span>
    <span :if={@opt[:dot]} class="k-seg-dot" aria-label="Needs attention"></span>
    <span :if={@opt[:error]} class="k-seg-error">
      <.glyph name="hero-exclamation-circle-mini" class="size-4" label="Has an error" />
    </span>
    """
  end

  defp select_then_push(_id, _tabs, nil), do: nil

  defp select_then_push(_id, tabs, event) do
    attr = if tabs, do: "aria-selected", else: "aria-pressed"
    js = ClayWeb.UI.to_js(event)

    JS.dispatch("k:select",
      detail: %{
        closest: ".k-seg",
        attr: attr,
        confirm: Enum.any?(js.ops, &match?(["push", _], &1))
      }
    )
    |> JS.concat(js)
  end

  defp normalize({value, label}), do: %{value: value, label: label}
  defp normalize(%{value: _, label: _} = opt), do: opt

  defp selected?(opt, value), do: to_string(opt.value) == to_string(value)
end
