defmodule ClayWeb.UI.Stepper do
  @moduledoc """
  The stepper (DESIGN.md 5.2): where a multi-step tool is, as numbered dots
  joined by lines. Done steps show a check, the current step is the tint.
  It only shows; going back is the screen's own button (a `nav_bar` back).

  Not the number field's − and + (`number_field stepper`, class `k-stepper`).
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph

  @doc """
  A row of numbered steps; `current` is 1-based.

  Every label is in the accessibility tree. On screen, a narrow container (a
  phone, the desktop panel) shows only the current step's label, so three
  steps fit a panel header at 390 px; from 28rem wide every label shows.
  Each step's id is `<id>-<n>`.

  ## Examples

      <.stepper id="curve-split-steps" steps={["Mark the piece", "Adjust cut surface", "Cut"]} current={2} />
  """
  attr :id, :string, required: true
  attr :steps, :list, required: true, doc: "the step labels, in order"
  attr :current, :integer, required: true, doc: "1-based; past the last step, every step is done"
  attr :label, :string, default: "Steps", doc: "the accessible name of the list"
  attr :class, :any, default: nil

  def stepper(assigns) do
    assigns = assign(assigns, :steps, Enum.with_index(assigns.steps, 1))

    ~H"""
    <ol id={@id} class={["k-stepbar", @class]} aria-label={@label}>
      <li
        :for={{step, n} <- @steps}
        id={"#{@id}-#{n}"}
        class="k-stepbar-item"
        data-state={state(n, @current)}
        aria-current={n == @current && "step"}
      >
        <span class="k-stepbar-dot" aria-hidden="true">
          <.glyph :if={n < @current} name="hero-check-micro" class="size-3.5" />
          <span :if={n >= @current}>{n}</span>
        </span>
        <span class="k-stepbar-label">
          {step}<span :if={n < @current} class="k-sr">, done</span>
        </span>
      </li>
    </ol>
    """
  end

  defp state(n, current) when n < current, do: "done"
  defp state(n, current) when n == current, do: "current"
  defp state(_n, _current), do: "next"
end
