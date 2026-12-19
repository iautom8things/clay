defmodule ClayWeb.UI.Slider do
  @moduledoc """
  The slider (DESIGN.md 5.4): a native range input whose whole 44 px track
  takes the finger. iOS drags a native range only by its thumb; here a tap
  sets the value, a sideways drag moves it, and a vertical swipe still
  scrolls. The input keeps the value for `phx-change`, and keys stay native.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph
  import ClayWeb.UI.Button, only: [icon_button: 1]

  alias Phoenix.HTML.FormField

  @doc """
  A labelled slider with its value.

  * `label` is shown above the track (and is the accessible name);
    `hide_label` keeps it for screen readers only. `help` goes under it.
  * The value shows on the right in label 2 with `unit`; `editable` makes it
    a `number_field` you can type into (Enter or leaving it commits).
    `display` replaces that number with the caller's words ("18%" for stop
    3); the server sends a new one as the value changes. With `editable`
    the number field shows instead.
  * `reset` (an event name or `JS`) draws a reset button beside the label
    that sends it with `phx-value-name` set to the slider's name.
  * `start` draws a mark where the value was when the screen opened.
  * `ticks` are detents: a drag within 2% of one snaps to it.
  * `blocked` ranges are drawn hatched on the track, each
    `%{from: n, to: n, reason: "Walls under 1.2 mm"}` (atom or string keys).
    While the value is inside one, its reason shows under the track. The
    edges themselves are allowed values, except at the slider's own ends:
    `%{from: 4.5, to: 10}` on a 2 to 10 mm slider allows 4.5; on a stop
    slider, `%{from: 4.5, to: 6}` blocks stops 5 and 6.
  * `debounce` is the range input's `phx-debounce`; a release always sends
    the last value at once.

  The `rest` attributes go on the range input.

  ## Examples

      <.slider id="param-trophy_size" name="trophy_size" label="Trophy size" value={60} min={20} max={120} step={1} unit="mm" start={60} editable />
      <.slider id="curve-split-area" name="area" label="Area" value={3} min={1} max={6} ticks={[1, 2, 3, 4, 5, 6]} display="18%" reset="curve_split_reset" blocked={[%{from: 4.5, to: 6, reason: "Walls under 1.2 mm"}]} />
  """
  attr :id, :string, required: true
  attr :field, FormField, default: nil
  attr :name, :string, default: nil
  attr :value, :any, default: nil
  attr :min, :any, default: 0
  attr :max, :any, default: 100
  attr :step, :any, default: 1
  attr :label, :string, required: true
  attr :hide_label, :boolean, default: false
  attr :help, :string, default: nil
  attr :unit, :string, default: nil
  attr :start, :any, default: nil
  attr :ticks, :list, default: []
  attr :editable, :boolean, default: false
  attr :display, :string, default: nil, doc: "a readout that replaces the number"
  attr :reset, :any, default: nil, doc: "an event name or JS for the reset button"
  attr :blocked, :list, default: [], doc: "hatched ranges: %{from, to, reason}"
  attr :debounce, :string, default: "150"
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled form)

  def slider(assigns) do
    assigns =
      case assigns.field do
        %FormField{} = f ->
          assign(assigns,
            name: assigns.name || f.name,
            value: if(assigns.value == nil, do: f.value, else: assigns.value)
          )

        nil ->
          assigns
      end

    blocked = Enum.map(assigns.blocked, &blocked_range/1)
    {min, max} = {num(assigns.min), num(assigns.max)}

    assigns =
      assign(assigns,
        blocked: blocked,
        track: hatch(blocked, min, max),
        inside: Enum.find(blocked, &inside?(&1, num(assigns.value), min, max))
      )

    ~H"""
    <div
      id={@id}
      class={["k-slider", @class]}
      phx-hook=".Slider"
      data-ticks={Enum.join(@ticks, " ")}
      data-unit={@unit}
      data-display={@display != nil}
      data-blocked={@blocked != [] && Jason.encode!(@blocked)}
    >
      <div :if={!@hide_label || @editable || @reset} class="k-slider-head">
        <div class="k-slider-title">
          <label for={"#{@id}-input"} class={["k-slider-label", @hide_label && "k-sr"]}>
            {@label}
          </label>
          <.icon_button
            :if={@reset}
            id={"#{@id}-reset"}
            icon="hero-arrow-path-mini"
            label={"Reset #{lower_first(@label)}"}
            size="sm"
            class="k-slider-reset"
            phx-click={@reset}
            phx-value-name={@name}
          />
        </div>
        <label :if={@editable} class="k-num">
          <input
            type="number"
            inputmode="decimal"
            value={@value}
            min={@min}
            max={@max}
            step={@step}
            aria-label={"#{@label}, exact value"}
            data-mirror
          />
          <span :if={@unit} class="k-num-unit">{@unit}</span>
        </label>
        <output :if={!@editable} class="k-slider-out" for={"#{@id}-input"}>
          {@display || "#{@value}#{unit_suffix(@unit)}"}
        </output>
      </div>
      <p :if={@help} class="k-slider-help">{@help}</p>
      <div data-track class="k-slider-track" {@track}>
        <%!-- Before the input, so the thumb covers a tick it sits on. --%>
        <span
          :if={@start != nil}
          class="k-slider-mark"
          style={"--at: #{fraction(@start, @min, @max)}"}
          aria-hidden="true"
        >
        </span>
        <span
          :for={tick <- @ticks}
          class="k-slider-tick"
          style={"--at: #{fraction(tick, @min, @max)}"}
          aria-hidden="true"
        >
        </span>
        <input
          id={"#{@id}-input"}
          type="range"
          class="k-range"
          name={@name}
          value={@value}
          min={@min}
          max={@max}
          step={@step}
          phx-debounce={@debounce}
          aria-valuetext={@display}
          {@rest}
        />
      </div>
      <p :if={@blocked != []} class="k-slider-blocked" data-on={@inside != nil} role="status">
        <.glyph name="hero-exclamation-triangle-mini" class="size-4" />
        <span data-reason>{@inside && @inside.reason}</span>
      </p>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Slider">
      // Thumb diameter in ui.css; the value maps to where the thumb's centre can go.
      const THUMB = 28
      export default {
        mounted() {
          this.input = this.el.querySelector("input[type=range]")
          this.mirror = this.el.querySelector("[data-mirror]")
          this.show()
          // Arrow keys move the native input; the fill and number follow it too.
          this.input.addEventListener("input", () => this.show())
          let press = null
          const ticks = () => (this.el.dataset.ticks || "").split(" ").filter(Boolean).map(Number)
          const decimals = () => (String(+this.input.step || 0).split(".")[1] || "").length
          const valueAt = x => {
            const {min, max, step} = this.input
            const r = this.input.getBoundingClientRect()
            const k = Math.min(1, Math.max(0, (x - r.left - THUMB / 2) / (r.width - THUMB)))
            const s = +step || 0
            let v = +min + k * (max - min)
            const near = ticks().find(t => Math.abs(t - v) <= (max - min) * 0.02)
            if (near !== undefined) v = near
            else if (s > 0) v = +min + Math.round((v - min) / s) * s
            // "1.0" steps whole numbers: the value reads 60, as the server writes it.
            return Math.min(+max, Math.max(+min, v)).toFixed(decimals())
          }
          const set = v => {
            if (v === this.input.value) return
            this.input.value = v
            this.show()
            this.input.dispatchEvent(new Event("input", {bubbles: true}))
          }
          // Focused, the input keeps its value through LiveView patches mid-drag; the blur at
          // the end sends the last value at once rather than after the debounce.
          const grab = () => this.input.focus({preventScroll: true})
          const slide = e => {
            press.sliding = true
            this.el.setPointerCapture(e.pointerId)
            grab()
            set(valueAt(e.clientX))
          }
          this.el.addEventListener("pointerdown", e => {
            if (press || e.button !== 0 || !e.target.closest("[data-track]") || this.input.matches(":disabled")) return
            press = {id: e.pointerId, x: e.clientX, y: e.clientY, sliding: false}
            // A mouse can't mean to scroll; a finger's first move decides.
            if (e.pointerType === "mouse") {
              e.preventDefault()
              slide(e)
            }
          })
          this.el.addEventListener("pointermove", e => {
            if (!press || e.pointerId !== press.id) return
            if (press.sliding) return set(valueAt(e.clientX))
            const dx = Math.abs(e.clientX - press.x)
            if (dx >= 6 && dx > Math.abs(e.clientY - press.y)) slide(e)
          })
          const end = e => {
            if (!press || e.pointerId !== press.id) return
            const tap = e.type === "pointerup" && !press.sliding && Math.hypot(e.clientX - press.x, e.clientY - press.y) < 10
            press = null
            if (tap) {
              grab()
              set(valueAt(e.clientX))
            }
            if (document.activeElement === this.input) this.input.blur()
          }
          for (const type of ["pointerup", "pointercancel"]) this.el.addEventListener(type, end)

          // The exact value: typing stays local; Enter or leaving the field moves the slider.
          if (this.mirror) {
            for (const type of ["input", "change"]) this.mirror.addEventListener(type, e => e.stopPropagation())
            const commit = () => {
              const n = parseFloat(this.mirror.value)
              if (Number.isNaN(n)) return this.show()
              const {min, max} = this.input
              set(Math.min(+max, Math.max(+min, n)).toFixed(Math.max(decimals(), (String(n).split(".")[1] || "").length)))
              this.input.dispatchEvent(new Event("blur"))
            }
            this.mirror.addEventListener("keydown", e => {
              if (e.key === "Enter") { e.preventDefault(); this.mirror.blur() }
            })
            this.mirror.addEventListener("blur", commit)
            // A tap means "type a new value": select what is there, as iOS number pads expect.
            this.mirror.addEventListener("focus", () => setTimeout(() => this.mirror.select(), 0))
          }
        },
        updated() { this.show() },
        // The fill up to the value, the number and a blocked range's reason, drawn before the
        // server answers. A display readout is the server's own words: it follows the server.
        show() {
          const {input} = this
          const span = input.max - input.min
          input.style.setProperty("--k", span > 0 ? (input.value - input.min) / span : 0)
          const out = this.el.querySelector("output")
          const unit = this.el.dataset.unit
          if (out && !this.el.hasAttribute("data-display")) out.textContent = input.value + (!unit ? "" : /^[°%]/.test(unit) ? unit : ` ${unit}`)
          if (this.mirror && document.activeElement !== this.mirror) this.mirror.value = input.value
          const reason = this.el.querySelector(".k-slider-blocked")
          if (!reason) return
          // Open ranges: an edge is an allowed value, unless it is the slider's own end.
          const [v, min, max] = [+input.value, +input.min, +input.max]
          const hit = JSON.parse(this.el.dataset.blocked || "[]").find(b =>
            (v > b.from || (v <= min && b.from <= min)) && (v < b.to || (v >= max && b.to >= max)))
          reason.toggleAttribute("data-on", !!hit)
          if (hit) reason.querySelector("[data-reason]").textContent = hit.reason
        }
      }
    </script>
    """
  end

  # "Reset taper angle", but "Reset PLA ratio".
  defp lower_first(<<a::utf8, b::utf8, _::binary>> = label) when a in ?A..?Z and b in ?A..?Z,
    do: label

  defp lower_first(<<a::utf8, rest::binary>>) when a in ?A..?Z, do: <<a + 32::utf8, rest::binary>>
  defp lower_first(label), do: label

  # "12 mm", but "30°" and "50%": degrees and percent sit on the number.
  defp unit_suffix(nil), do: nil
  defp unit_suffix("°" <> _ = unit), do: unit
  defp unit_suffix("%" <> _ = unit), do: unit
  defp unit_suffix(unit), do: " " <> unit

  defp fraction(v, min, max) do
    {v, min, max} = {num(v), num(min), num(max)}
    if max > min, do: Float.round((v - min) / (max - min), 4), else: 0
  end

  defp blocked_range(range) do
    get = fn key -> Map.get(range, key, Map.get(range, Atom.to_string(key))) end
    %{from: num(get.(:from)), to: num(get.(:to)), reason: get.(:reason)}
  end

  # The same test as the hook's: open at the edges, closed at the slider's ends.
  defp inside?(%{from: from, to: to}, v, min, max),
    do: (v > from or (v <= min and from <= min)) and (v < to or (v >= max and to >= max))

  # The track's style: one hatched background layer per range (ui.css, --k-range-blocked). The
  # value v sits at 14px + f * (W - 28px) on a track W wide; a range at the slider's end runs to
  # the bar's end. In background-position a percentage means W minus the layer's width, so the
  # offset a0 + b0 * W becomes c + d * (W - width).
  defp hatch(blocked, min, max) do
    layers =
      for %{from: from, to: to} <- blocked,
          max > min,
          {f, t} = {(from - min) / (max - min), (to - min) / (max - min)},
          t > f and t > 0 and f < 1 do
        {a0, b0} = if f <= 0, do: {0, 0}, else: {14 - 28 * f, f}
        {a1, b1} = if t >= 1, do: {0, 1}, else: {14 - 28 * t, t}
        {da, db} = {a1 - a0, b1 - b0}
        d = if db < 1, do: b0 / (1 - db), else: 0
        c = a0 + d * da

        "repeating-linear-gradient(-45deg, var(--k-label-3) 0 1.5px, transparent 0 4px) " <>
          "calc(#{css(c)}px + #{css(d * 100)}%) 0 / calc(#{css(da)}px + #{css(db * 100)}%) 100% no-repeat"
      end

    if layers == [], do: [], else: [style: "--k-range-blocked: " <> Enum.join(layers, ", ")]
  end

  defp css(n), do: :erlang.float_to_binary(n * 1.0, decimals: 4)

  defp num(n) when is_number(n), do: n

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> 0
    end
  end

  defp num(_), do: 0
end
