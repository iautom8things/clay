defmodule ClayWeb.UI.Activity do
  @moduledoc """
  Activity (DESIGN.md 5.5): `activity_pill/1`, the one place long jobs show
  on the canvas, and `activity_line/1`, one per agent turn in the chat. Both
  are presentational: screens feed them the phrase, the fraction and the
  steps. The only client behavior is the elapsed time ticking (`since`).
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph
  import ClayWeb.UI.Progress

  @doc """
  A glass capsule for a running job: a ring (determinate with `value` in
  0..1), a verb phrase, a trailing `meta` (time or percent) and an `action`
  (Cancel, or Why? when it failed). `more` shows "+2" when other jobs run.

  States: `working`, `done` (a pass check), `warn` (warn tint and a
  triangle, for a standing state such as "Showing the last good version"),
  `failed` (fail tint; stays until dismissed).

  ## Examples

      <.activity_pill id="job-render" label="Rendering the stand" value={0.62} meta="62%">
        <:action><.button size="sm" variant="plain" phx-click="cancel_job" phx-value-id="render">Cancel</.button></:action>
      </.activity_pill>
  """
  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :state, :string, default: "working", values: ~w(working done warn failed)
  attr :value, :any, default: nil
  attr :meta, :string, default: nil
  attr :since, :any, default: nil, doc: "unix ms or ISO 8601: meta ticks the elapsed time"
  attr :more, :integer, default: 0
  attr :class, :any, default: nil
  attr :rest, :global
  slot :action

  def activity_pill(assigns) do
    ~H"""
    <div id={@id} class={["k-pill", @class]} data-state={@state} role="status" {@rest}>
      <.ring :if={@state == "working"} value={@value} label={@label} />
      <.glyph
        :if={@state == "done"}
        name="hero-check-circle-mini"
        class="k-pill-glyph size-4.5"
      />
      <.glyph
        :if={@state in ["warn", "failed"]}
        name="hero-exclamation-triangle-mini"
        class="k-pill-glyph size-4.5"
      />
      <span class="k-pill-label">{@label}</span>
      <.elapsed :if={@meta || @since} id={@id && "#{@id}-meta"} class="k-pill-meta" since={@since}>
        {@meta}
      </.elapsed>
      <span :if={@more > 0} class="k-pill-more">+{@more}</span>
      <span :for={action <- @action} class="k-pill-action">{render_slot(action)}</span>
    </div>
    """
  end

  @doc """
  One line per agent turn. Working: a ring and the current step with a
  shimmer. Done: a check and "Worked for 41 s · checked fit". Failed: a fail
  glyph. With `step` entries it expands (a disclosure) to show each step:
  a status glyph, the phrase and its duration. The inner block goes after
  the steps (the Show log link).

  `open` is only the initial state; `since` ticks `meta` in the client.
  `detail` is a quieter line under the label, what is happening this
  moment, with its own ticking time from `detail_since`.

  ## Examples

      <.activity_line id="turn-4" state="working" label="Checking how the parts fit" since={@started_ms}>
        <:step state="done" label="Rendered the stand" meta="3 s" />
        <:step state="now" label="Checking how the parts fit" />
      </.activity_line>

      <.activity_line id="turn-5" label="Sketching a bat whose wings swing on pins" detail="Thinking it through" detail_since={@phase_ms} />
  """
  attr :id, :string, required: true
  attr :state, :string, default: "working", values: ~w(working done failed)
  attr :label, :string, required: true
  attr :meta, :string, default: nil
  attr :since, :any, default: nil
  attr :detail, :string, default: nil
  attr :detail_since, :any, default: nil
  attr :open, :boolean, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  slot :step do
    attr :label, :string, required: true
    attr :state, :string, doc: "done, now, pending or failed"
    attr :meta, :string
    attr :call_id, :string
    attr :tool, :string
    attr :preview, :string
    attr :since, :any
    attr :elapsed_id, :string
  end

  slot :inner_block
  slot :tray, doc: "Always visible working material below the activity disclosure"

  def activity_line(%{step: [], inner_block: []} = assigns) do
    ~H"""
    <div id={@id} class={["k-activity", @class]} data-state={@state} role="status" {@rest}>
      <div class="k-activity-head"><.activity_head {assigns} /></div>
    </div>
    <div :if={@tray != []} id={"#{@id}-tray"} class="k-activity-tray">{render_slot(@tray)}</div>
    """
  end

  def activity_line(assigns) do
    assigns =
      assign(
        assigns,
        :is_open,
        if(is_nil(assigns.open), do: assigns.state == "working", else: assigns.open)
      )

    ~H"""
    <details
      id={@id}
      class={["k-activity", @class]}
      data-state={@state}
      open={@is_open}
      phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}
      {@rest}
    >
      <summary role="status"><.activity_head {assigns} /></summary>
      <div class="k-steps">
        <div
          :for={step <- @step}
          class="k-step"
          data-state={step[:state] || "done"}
          data-call-id={step[:call_id]}
        >
          <.step_glyph state={step[:state] || "done"} />
          <span class="min-w-0 flex-1 k-step-body">
            <span class="k-step-label">{step.label}</span>
            <span :if={step[:tool]} class="k-step-tool" title={step[:call_id]}>{step[:tool]}</span>
            <span :if={step[:preview]} class="k-step-preview">{step[:preview]}</span>
          </span>
          <.elapsed
            :if={step[:since]}
            id={step[:elapsed_id]}
            class="k-step-t"
            since={step[:since]}
          />
          <span :if={!step[:since] && step[:meta]} class="k-step-t">{step[:meta]}</span>
        </div>
        <div :if={@inner_block != []} class="k-steps-extra">{render_slot(@inner_block)}</div>
      </div>
    </details>
    <div :if={@tray != []} id={"#{@id}-tray"} class="k-activity-tray">{render_slot(@tray)}</div>
    """
  end

  defp activity_head(assigns) do
    ~H"""
    <span class="k-activity-glyph">
      <.ring :if={@state == "working"} size="sm" label={@label} />
      <.glyph :if={@state == "done"} name="hero-check-micro" class="size-3.5" />
      <.glyph :if={@state == "failed"} name="hero-x-mark-micro" class="size-3.5" />
    </span>
    <span class="k-activity-text">
      <span id={"#{@id}-what-#{:erlang.phash2(@label)}"} class="k-activity-what">{@label}</span>
      <span :if={@detail} class="k-activity-detail">
        <span class="k-activity-detail-text">{@detail}</span>
        <.elapsed
          :if={@detail_since}
          id={"#{@id}-detail-#{@detail_since}"}
          class="k-activity-detail-t"
          since={@detail_since}
        />
      </span>
    </span>
    <.elapsed :if={@meta || @since} id={"#{@id}-meta"} class="k-activity-meta" since={@since}>
      {@meta}
    </.elapsed>
    <.glyph
      :if={@step != [] || @inner_block != []}
      name="hero-chevron-right-micro"
      class="k-activity-chev size-4"
    />
    """
  end

  defp step_glyph(%{state: "done"} = assigns),
    do: ~H|<.glyph name="hero-check-circle-mini" class="size-4" />|

  defp step_glyph(%{state: "failed"} = assigns),
    do: ~H|<.glyph name="hero-x-circle-mini" class="size-4" />|

  defp step_glyph(%{state: "now"} = assigns), do: ~H|<.ring size="sm" />|

  defp step_glyph(assigns),
    do: ~H|<span class="inline-block size-4 rounded-full border border-separator"></span>|

  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :since, :any, default: nil
  slot :inner_block

  defp elapsed(assigns) do
    ~H"""
    <span
      id={@id}
      class={@class}
      phx-hook={@since && @id && "ClayWeb.UI.Activity.Elapsed"}
      data-since={@since}
      phx-update={@since && @id && "ignore"}
    >
      {render_slot(@inner_block)}
    </span>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Elapsed">
      // Elapsed time since data-since (unix ms or ISO 8601): 0:12, 1:05, then 1 h 2 min.
      const fmt = s => s < 3600 ? `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}` : `${Math.floor(s / 3600)} h ${Math.floor(s / 60) % 60} min`
      export default {
        mounted() {
          const since = this.el.dataset.since
          const t0 = /^\d+$/.test(since) ? +since : Date.parse(since)
          const tick = () => { this.el.textContent = fmt(Math.max(0, Math.floor((Date.now() - t0) / 1000))) }
          tick()
          this.timer = setInterval(tick, 1000)
        },
        destroyed() { clearInterval(this.timer) }
      }
    </script>
    """
  end
end
