defmodule ClayWeb.UI.Sheet do
  @moduledoc """
  Sheets (DESIGN.md 5.2): `sheet/1`, a bottom sheet with detents, and
  `nav_bar/1`, its title bar. `show_sheet/2` and `hide_sheet/2` are the JS
  commands that open and close one in the browser, before the server answers.

  The detent lives in the client; the server only knows open or closed.
  """
  use Phoenix.Component

  import ClayWeb.UI.Button

  alias Phoenix.LiveView.JS

  @doc """
  Opens the sheet `id` at once, in the browser. Pipe the server event after it,
  so the sheet moves before the server answers and shows its skeleton until
  the content arrives.

  ## Examples

      <.button phx-click={show_sheet("history-sheet") |> JS.push("sheet", value: %{sheet: "history"})}>
        History
      </.button>
  """
  def show_sheet(js \\ %JS{}, id) when is_binary(id), do: JS.dispatch(js, "k:open", to: "##{id}")

  @doc """
  Closes the sheet `id` in the browser, with its exit animation, and runs its
  `on_close`.
  """
  def hide_sheet(js \\ %JS{}, id) when is_binary(id), do: JS.dispatch(js, "k:close", to: "##{id}")

  @doc """
  A sheet. Modal sheets dim the canvas with the scrim, trap focus and close on
  Esc, a tap on the scrim, or a drag (or flick) below the lowest detent. The
  nonmodal sheet (the chat) never dims anything and never closes by drag.

  * `detents`: any of `:peek`, `:medium`, `:large`, `:fit` (sized to content).
    The grabber cycles them; a drag snaps to the nearest one, projecting the
    release velocity.
  * `placement`: `:bottom` (a centred 560 px card on desktop when modal),
    `:center` (a centred card everywhere), `:panel` (the desktop inset panel
    on the trailing edge; a bottom sheet on a phone).
  * `show`: whether the server has it open. The sheet also opens with
    `show_sheet/2` before the server knows.
  * `on_close`: an event name or `JS`, run when the person closes it (Esc,
    scrim, drag, the Done button), not when the server closes it.
  * `title` labels the dialog and, without a `header` slot, draws a `nav_bar`
    with a Done button.

  The body shows the `skeleton` slot (or three grey blocks) while the content
  slot renders nothing.

  To move an open sheet to another of its detents from elsewhere, dispatch
  `k:set-detent` on the sheet's root with `detail: {detent: "large"}`.

  ## Examples

      <.sheet id="history-sheet" show={@sheet == "history"} title="History" detents={[:medium, :large]} on_close={JS.push("sheet", value: %{sheet: ""})}>
        <.history_list :if={@sheet == "history"} entries={@entries} />
      </.sheet>
  """
  attr :id, :string, required: true
  attr :show, :boolean, default: false
  attr :modal, :boolean, default: true
  attr :detents, :list, default: [:large]
  attr :detent, :atom, default: nil, doc: "the initial detent; the first of `detents` by default"
  attr :placement, :atom, default: :bottom, values: [:bottom, :center, :panel]
  attr :on_close, :any, default: nil, doc: "an event name or a JS command"
  attr :title, :string, default: nil
  attr :label, :string, default: nil, doc: "the accessible name when there is no title"
  attr :class, :any, default: nil, doc: "on the sheet surface"
  attr :body_class, :any, default: nil
  attr :rest, :global

  slot :header, doc: "replaces the default nav_bar; usually a <.nav_bar>"
  slot :footer, doc: "pinned under the scrolling body (the composer, a primary button)"
  slot :skeleton, doc: "what shows until the content arrives"
  slot :inner_block

  def sheet(assigns) do
    assigns =
      assign(assigns,
        detent: assigns.detent || hd(assigns.detents),
        title_id: assigns.title && "#{assigns.id}-title"
      )

    ~H"""
    <div
      id={@id}
      class="k-sheet-root"
      hidden={!@show}
      data-show={to_string(@show)}
      data-modal={to_string(@modal)}
      data-placement={@placement}
      data-detents={Enum.join(@detents, " ")}
      data-on-close={ClayWeb.UI.to_js(@on_close)}
      phx-hook=".Sheet"
      {@rest}
    >
      <div :if={@modal} class="k-sheet-scrim" data-sheet-scrim></div>
      <div
        id={"#{@id}-panel"}
        class={["k-sheet", @class]}
        role={if(@modal, do: "dialog", else: "region")}
        aria-modal={@modal && "true"}
        aria-labelledby={@title_id}
        aria-label={!@title && @label}
        data-detent={@detent}
        tabindex="-1"
      >
        <button
          :if={@placement != :center}
          type="button"
          class="k-sheet-grabber"
          aria-label="Resize sheet"
          data-sheet-grabber
        >
        </button>
        <div :if={@header != []} data-sheet-grab>{render_slot(@header)}</div>
        <.nav_bar :if={@header == [] && @title} title={@title} title_id={@title_id}>
          <:trailing>
            <.button variant="plain" phx-click={hide_sheet(@id)}>Done</.button>
          </:trailing>
        </.nav_bar>
        <div class={["k-sheet-body", @body_class]}>
          <div class="k-sheet-content">{render_slot(@inner_block)}</div>
          <div class="k-sheet-skeleton" aria-hidden="true">
            <%= if @skeleton != [] do %>
              {render_slot(@skeleton)}
            <% else %>
              <span class="k-skel k-skel-block h-16"></span>
              <span class="k-skel k-skel-block h-28"></span>
              <span class="k-skel k-skel-block h-16"></span>
            <% end %>
          </div>
        </div>
        <div :if={@footer != []} class="k-sheet-footer">{render_slot(@footer)}</div>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Sheet">
      // Kiln's sheet (DESIGN.md 3.7, 5.2). The detent is client state: data-detent on the
      // panel picks a CSS height, a drag follows the finger with an inline height, and the
      // release projects the velocity 200 ms ahead and snaps to the nearest detent. Patches
      // keep the client's attributes (ignoreAttributes), so a server update never resets a
      // sheet mid-drag. Only the topmost modal sheet takes Esc and traps Tab.
      const stack = []
      const FOCUSABLE = "a[href], button:not([disabled]), input:not([disabled]):not([type=hidden]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex='-1'])"
      const ms = name => parseFloat(getComputedStyle(document.documentElement).getPropertyValue(name)) || 300

      export default {
        mounted() {
          const el = this.el
          this.panel = el.querySelector(".k-sheet")
          this.detents = el.dataset.detents.split(" ")
          this.initial = this.panel.dataset.detent
          this.js().ignoreAttributes(el, ["hidden", "data-state"])
          this.js().ignoreAttributes(this.panel, ["data-detent", "style", "data-dragging"])
          this.serverShow = el.dataset.show === "true"
          this.open = false

          el.addEventListener("k:open", () => this.show(true))
          el.addEventListener("k:close", () => this.hide(true))
          // Another part of the page moves the sheet: the shell sends it to large while the
          // composer has focus, a canvas mode drops it to peek.
          el.addEventListener("k:set-detent", e => {
            if (this.open && this.detents.includes(e.detail?.detent)) this.setDetent(e.detail.detent)
          })
          el.addEventListener("click", e => {
            if (e.target.closest("[data-sheet-scrim]")) return this.hide(true)
            if (e.target.closest("[data-sheet-grabber]")) {
              if (this.dragged) return
              this.cycle()
            }
          })
          this.panel.addEventListener("pointerdown", e => this.down(e))
          this.panel.addEventListener("pointermove", e => this.move(e))
          this.panel.addEventListener("pointerup", e => this.up(e))
          this.panel.addEventListener("pointercancel", e => this.up(e))
          this.onKey = e => this.key(e)
          document.addEventListener("keydown", this.onKey)

          if (!el.hidden) this.show(this.serverShow)
        },

        updated() {
          this.detents = this.el.dataset.detents.split(" ")
          const show = this.el.dataset.show === "true"
          if (show === this.serverShow) return
          this.serverShow = show
          show ? this.show(true) : this.hide(false)
        },

        destroyed() {
          document.removeEventListener("keydown", this.onKey)
          this.unstack()
          if (this.open && this.isModal()) this.returnFocus?.focus?.({preventScroll: true})
        },

        isModal() { return this.el.dataset.modal === "true" },

        show(focus) {
          if (this.open) return
          this.open = true
          clearTimeout(this.closing)
          this.returnFocus = document.activeElement
          this.el.removeAttribute("data-state")
          this.panel.dataset.detent = this.initial
          this.el.hidden = false
          stack.push(this)
          this.announce()
          if (focus && this.isModal()) {
            requestAnimationFrame(() => {
              const target = this.panel.querySelector("[data-sheet-title]") || this.panel
              target.focus({preventScroll: true})
            })
          }
        },

        hide(byUser) {
          if (!this.open) return
          this.open = false
          this.unstack()
          this.el.dataset.state = "closing"
          this.closing = setTimeout(() => {
            if (this.open) return
            this.el.hidden = true
            this.el.removeAttribute("data-state")
            this.panel.style.removeProperty("transform")
          }, ms("--k-dur-sheet"))
          if (this.isModal()) this.returnFocus?.focus?.({preventScroll: true})
          const onClose = this.el.getAttribute("data-on-close")
          if (byUser && onClose) this.js().exec(onClose)
        },

        unstack() {
          const i = stack.indexOf(this)
          if (i >= 0) stack.splice(i, 1)
        },

        key(e) {
          if (!this.open || !this.isModal() || stack.filter(s => s.isModal()).at(-1) !== this) return
          if (e.key === "Escape") {
            if (document.querySelector(":popover-open")) return
            e.preventDefault()
            this.hide(true)
          } else if (e.key === "Tab") {
            const items = [...this.panel.querySelectorAll(FOCUSABLE)].filter(n => n.offsetParent)
            if (items.length === 0) return e.preventDefault()
            const first = items[0], last = items.at(-1)
            if (e.shiftKey && (document.activeElement === first || document.activeElement === this.panel)) {
              e.preventDefault(); last.focus()
            } else if (!e.shiftKey && document.activeElement === last) {
              e.preventDefault(); first.focus()
            }
          }
        },

        draggable() { return !!this.panel.querySelector("[data-sheet-grabber]")?.offsetParent },

        // Detent heights in px, measured with the transition off.
        heights() {
          const was = this.panel.dataset.detent
          const out = {}
          for (const d of this.detents) {
            this.panel.dataset.detent = d
            out[d] = this.panel.offsetHeight
          }
          this.panel.dataset.detent = was
          return out
        },

        setDetent(d) {
          if (this.panel.dataset.detent === d) return
          this.panel.dataset.detent = d
          this.announce()
        },

        announce() {
          this.el.dispatchEvent(new CustomEvent("k:detent", {bubbles: true, detail: {detent: this.panel.dataset.detent, open: this.open}}))
        },

        cycle() {
          if (!this.draggable() || this.detents.length < 2) return
          this.panel.toggleAttribute("data-dragging", true)
          const h = this.heights()
          this.panel.removeAttribute("data-dragging")
          const order = [...this.detents].sort((a, b) => h[a] - h[b])
          const next = order[(order.indexOf(this.panel.dataset.detent) + 1) % order.length]
          this.setDetent(next)
        },

        down(e) {
          if (this.drag || !e.isPrimary || e.button > 0) return
          if (!e.target.closest("[data-sheet-grab], [data-sheet-grabber]") || !this.draggable()) return
          this.dragged = false
          this.drag = {id: e.pointerId, y0: e.clientY, moving: false, samples: [{t: e.timeStamp, y: e.clientY}]}
        },

        move(e) {
          const drag = this.drag
          if (!drag || e.pointerId !== drag.id) return
          const dy = e.clientY - drag.y0
          if (!drag.moving) {
            if (Math.abs(dy) < 6) return
            drag.moving = true
            this.panel.setPointerCapture(e.pointerId)
            this.panel.toggleAttribute("data-dragging", true)
            drag.h = this.heights()
            drag.h0 = this.panel.offsetHeight
            const all = Object.values(drag.h)
            drag.max = Math.max(...all)
            drag.min = Math.min(...all)
          }
          drag.samples.push({t: e.timeStamp, y: e.clientY})
          drag.samples = drag.samples.filter(s => e.timeStamp - s.t < 100)
          let h = drag.h0 - dy
          let below = 0
          if (h > drag.max) h = drag.max + (h - drag.max) * 0.3
          if (h < drag.min) {
            if (this.isModal()) { below = drag.min - h; h = drag.min }
            else h = drag.min - (drag.min - h) * 0.3
          }
          drag.raw = drag.h0 - dy
          this.panel.style.height = `${h}px`
          this.panel.style.transform = below ? `translateY(${below}px)` : ""
        },

        up(e) {
          const drag = this.drag
          if (!drag || e.pointerId !== drag.id) return
          this.drag = null
          if (!drag.moving) return
          this.dragged = true
          setTimeout(() => this.dragged = false, 0)
          const first = drag.samples[0], last = drag.samples.at(-1)
          const v = last.t > first.t ? (last.y - first.y) / (last.t - first.t) : 0
          const raw = drag.raw ?? drag.h0
          this.panel.removeAttribute("data-dragging")
          this.panel.offsetHeight
          this.panel.style.removeProperty("height")
          this.panel.style.removeProperty("transform")
          // A flick closes from the lowest detent; from higher up it snaps lower instead.
          const flick = v > 0.6 && (drag.h0 <= drag.min + 8 || raw < drag.min)
          if (this.isModal() && e.type === "pointerup" && (raw < drag.min * 0.75 || flick)) return this.hide(true)
          const projected = raw - v * 200
          const next = Object.entries(drag.h).sort((a, b) => Math.abs(a[1] - projected) - Math.abs(b[1] - projected))[0][0]
          this.setDetent(next)
        },
      }
    </script>
    """
  end

  @doc """
  The 52 px bar at the top of a sheet: `leading` (Back or Cancel), a centred
  `title` in headline, `trailing` (Done, a menu). `large` puts the title under
  the bar in title 2 instead. Never Cancel, Done and Back together.

  Dragging the bar moves its sheet.

  ## Examples

      <.nav_bar title="Print">
        <:trailing><.button variant="plain" phx-click={hide_sheet("export-sheet")}>Done</.button></:trailing>
      </.nav_bar>
  """
  attr :title, :string, default: nil
  attr :title_id, :string, default: nil
  attr :large, :boolean, default: false
  attr :class, :any, default: nil
  slot :leading
  slot :trailing

  def nav_bar(assigns) do
    ~H"""
    <div class={["k-nav-bar", @class]} data-sheet-grab>
      <div class="k-nav-bar-side">{render_slot(@leading)}</div>
      <h2
        :if={@title && !@large}
        id={@title_id}
        class="k-nav-bar-title k-sheet-title"
        tabindex="-1"
        data-sheet-title
      >
        {@title}
      </h2>
      <div class="k-nav-bar-side">{render_slot(@trailing)}</div>
    </div>
    <h2
      :if={@title && @large}
      id={@title_id}
      class="k-nav-bar-large k-sheet-title"
      tabindex="-1"
      data-sheet-title
    >
      {@title}
    </h2>
    """
  end
end
