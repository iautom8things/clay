defmodule ClayWeb.UI.Progress do
  @moduledoc """
  Progress (DESIGN.md 5.5): `ring/1`, `bar/1` and `skeleton/1`. Never a
  spinner over the model, never a spinner that turns into a bar.
  """
  use Phoenix.Component

  @doc """
  A progress ring: 14 (`sm`), 18 (`md`) or 28 px (`lg`). Determinate with a
  `value` in 0..1, otherwise a quarter arc that turns. `tone="current"` draws
  in the text color (inside a filled button), `"label"` in label 2.

  ## Examples

      <.ring />
      <.ring value={0.62} size="lg" label="Rendering" />
  """
  attr :value, :any, default: nil
  attr :size, :string, default: "md", values: ~w(sm md lg)
  attr :tone, :string, default: "tint", values: ~w(tint current label)
  attr :label, :string, default: "Loading"
  attr :class, :any, default: nil

  def ring(assigns) do
    assigns = assign(assigns, :value, clamp(assigns.value))

    ~H"""
    <span
      class={[
        "k-ring",
        @size != "md" && "k-ring-#{@size}",
        @value == nil && "k-ring-spin",
        @class
      ]}
      style={@value && "--v: #{@value}"}
      data-tone={@tone}
      role="progressbar"
      aria-label={@label}
      aria-valuemin={@value && "0"}
      aria-valuemax={@value && "100"}
      aria-valuenow={@value && round(@value * 100)}
    />
    """
  end

  @doc """
  A 4 px capsule bar. Determinate with `value` in 0..1, otherwise a sliding
  segment.

  ## Examples

      <.bar value={0.4} label="Uploading" />
  """
  attr :value, :any, default: nil
  attr :label, :string, default: "Loading"
  attr :class, :any, default: nil

  def bar(assigns) do
    assigns = assign(assigns, :value, clamp(assigns.value))

    ~H"""
    <span
      class={["k-bar", @value == nil && "k-bar-indeterminate", @class]}
      style={@value && "--v: #{@value}"}
      role="progressbar"
      aria-label={@label}
      aria-valuemin={@value && "0"}
      aria-valuemax={@value && "100"}
      aria-valuenow={@value && round(@value * 100)}
    >
      <i></i>
    </span>
    """
  end

  @doc """
  A placeholder block for content that is loading, in `surface-3`. `shape`
  is `line` (text; `lines` of them, the last shorter), `block` (a card or
  picture) or `circle`. Size it with `class`.

  ## Examples

      <.skeleton lines={3} />
      <.skeleton shape="block" class="h-28" />
  """
  attr :shape, :string, default: "line", values: ~w(line block circle)
  attr :lines, :integer, default: 1
  attr :class, :any, default: nil

  def skeleton(%{shape: "line"} = assigns) do
    ~H"""
    <span class={["block", @class]} aria-hidden="true">
      <span :for={_ <- 1..@lines} class="k-skel k-skel-line"></span>
    </span>
    """
  end

  def skeleton(assigns) do
    ~H"""
    <span class={["k-skel", "k-skel-#{@shape}", @class]} aria-hidden="true"></span>
    """
  end

  defp clamp(nil), do: nil
  defp clamp(v) when is_number(v), do: (v * 1.0) |> max(0.0) |> min(1.0) |> Float.round(3)
end
