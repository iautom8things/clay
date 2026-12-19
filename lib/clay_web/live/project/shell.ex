defmodule ClayWeb.Project.Shell do
  @moduledoc """
  The project page's frame (DESIGN.md 4.1, 4.2, 4.4): a box the size of the
  visible viewport with the canvas behind everything, and the hook that keeps
  the chrome and the viewer in step.

  The hook sets `--k-vvh` (visible height) and `--k-kb` (keyboard height) on
  `<html>`, sends the sheet to `large` while the composer has focus, and
  reports the free rectangle of the canvas: it writes `--k-inset-top`,
  `--k-inset-right`, `--k-inset-bottom` and `--k-inset-left` on `<html>` and
  dispatches `clay:insets` on `window` with `{top, right, bottom, left,
  animate}` in CSS pixels whenever the header, the sheet, the panel or the
  keyboard moves. While the viewer announces a canvas mode, or a live
  comparison is on the stage (`clay:mode`), a phone's sheet rests at `peek`,
  and comes back when the last of them ends.
  """
  use ClayWeb, :html

  attr :id, :string, required: true
  attr :sheet, :string, default: "project-sheet", doc: "the id of the main sheet"
  slot :inner_block, required: true

  @doc "The frame. Its children are the canvas, the header, the pills and the sheets."
  def frame(assigns) do
    ~H"""
    <div id={@id} class="shell" phx-hook=".Viewport" data-sheet={@sheet}>
      {render_slot(@inner_block)}
      <div id="shell-controls" phx-hook="StudioShell" phx-update="ignore">
        <.button id="talk-pill" variant="glass" class="shell-talk-pill" hidden>
          Talk <.glyph name="hero-chevron-left-mini" class="size-4" />
        </.button>
        <.notice id="shell-reconnecting" tone="warn" class="shell-reconnecting" hidden>
          Reconnecting · server actions are paused
        </.notice>
        <div id="shell-watchdog" class="shell-watchdog glass-strong" role="status" hidden>
          <p>Still working. No result has been confirmed.</p>
          <.button id="shell-retry" variant="plain">Retry connection</.button>
        </div>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Viewport">
      // iOS ignores interactive-widget, so the shell follows visualViewport itself: the frame
      // is as tall as what you can see, and the composer rides on top of the keyboard.
      const root = document.documentElement
      const SIDES = ["top", "right", "bottom", "left"]

      export default {
        mounted() {
          // Wide as in DESIGN.md 3.3 and the viewer: 1024 px and up, or landscape from 640 px.
          this.wide = matchMedia("(min-width: 1024px), (min-width: 640px) and (orientation: landscape)")
          this.vv = window.visualViewport
          this.holds = new Set()
          this.onViewport = () => this.viewport()
          this.onWide = () => { this.insets(false); this.hold() }
          this.vv?.addEventListener("resize", this.onViewport)
          this.vv?.addEventListener("scroll", this.onViewport)
          window.addEventListener("resize", this.onViewport)
          this.wide.addEventListener("change", this.onWide)

          // The sheet announces its detent; the canvas eases to the new rectangle with it.
          this.el.addEventListener("k:detent", e => {
            if (e.target.id === this.el.dataset.sheet) this.insets(true)
          })
          // A canvas mode or a round on the stage wants the canvas: the sheet drops to peek
          // and comes back after.
          this.onShellLayout = () => this.insets(true)
          this.el.addEventListener("clay:shell-layout", this.onShellLayout)
          this.onMode = e => this.mode(e.detail || {})
          window.addEventListener("clay:mode", this.onMode)
          this.el.addEventListener("focusin", e => this.focus(e))
          this.el.addEventListener("focusout", e => this.blur(e))

          this.header = new ResizeObserver(() => this.insets(false))
          this.watchLayout()
          this.viewport()
        },

        updated() { this.watchLayout() },

        destroyed() {
          this.vv?.removeEventListener("resize", this.onViewport)
          this.vv?.removeEventListener("scroll", this.onViewport)
          window.removeEventListener("resize", this.onViewport)
          this.wide.removeEventListener("change", this.onWide)
          window.removeEventListener("clay:mode", this.onMode)
          this.el.removeEventListener("clay:shell-layout", this.onShellLayout)
          clearTimeout(this.modeTimer)
          this.header.disconnect()
          this.probe?.remove()
          for (const p of ["--k-vvh", "--k-kb", "--k-shell-header-clearance", "--k-shell-peek-content", ...SIDES.map(s => `--k-inset-${s}`)]) root.style.removeProperty(p)
          root.removeAttribute("data-keyboard")
        },

        watchLayout() {
          const header = this.el.querySelector("[data-shell-header]")
          const measured = [header, ...this.el.querySelectorAll(".shell-sheet > .k-sheet-grabber, .shell-sheet .kc-peek, .shell-sheet .kc-dock")].filter(Boolean)
          if (measured.length === this.measured?.length && measured.every((el, i) => el === this.measured[i])) return
          this.header.disconnect()
          this.watched = header
          this.measured = measured
          for (const el of measured) this.header.observe(el, {box: "border-box"})
        },

        viewport() {
          const vv = this.vv
          const h = vv ? vv.height : innerHeight
          const kb = vv ? Math.max(0, innerHeight - vv.height - vv.offsetTop) : 0
          root.style.setProperty("--k-vvh", `${Math.round(h)}px`)
          root.style.setProperty("--k-kb", `${Math.round(kb)}px`)
          // Over the keyboard the home indicator is hidden, so the bottom safe area goes too
          // (shell.css); otherwise the composer floats 34 px above the keys.
          root.toggleAttribute("data-keyboard", kb > 80)
          // iOS scrolls the page to show a focused field; the frame already moved, so undo it.
          if (window.scrollY) window.scrollTo(0, 0)
          this.insets(false)
        },

        panel() { return document.getElementById(`${this.el.dataset.sheet}-panel`) },

        // The height a detent settles at, read from a hidden twin with no transition, so the
        // canvas moves with the sheet instead of chasing it frame by frame. The twin lives
        // outside the LiveView's DOM, which would remove it on the next patch.
        settled(panel) {
          if (panel.dataset.detent === "peek") {
            // The dock stays intrinsic at peek, including staged photos and snapshot notes.
            const content = [...panel.querySelectorAll(":scope > .k-sheet-grabber, .kc-peek, .kc-dock")]
              .reduce((height, el) => height + el.getBoundingClientRect().height, 0)
            const value = `${Math.ceil(content)}px`
            if (root.style.getPropertyValue("--k-shell-peek-content") !== value) root.style.setProperty("--k-shell-peek-content", value)
          }
          if (!this.probe) {
            this.probe = document.createElement("div")
            this.probe.className = "k-sheet shell-probe"
            this.probe.setAttribute("aria-hidden", "true")
            document.body.appendChild(this.probe)
          }
          this.probe.dataset.detent = panel.dataset.detent
          return this.probe.offsetHeight
        },

        insets(animate) {
          const header = this.watched
          const panel = this.panel()
          const shown = panel && !panel.closest("[hidden]") && !this.el.dataset.collapsed
          const box = this.el.getBoundingClientRect()
          const out = {top: 0, right: 0, bottom: 0, left: 0}
          if (header) out.top = Math.round(header.getBoundingClientRect().bottom - box.top)
          const gap = parseFloat(getComputedStyle(this.el).getPropertyValue("--k-gap")) || 0
          root.style.setProperty("--k-shell-header-clearance", `${out.top + gap}px`)
          if (shown && this.wide.matches) out.right = Math.round(box.right - panel.getBoundingClientRect().left)
          else if (shown) out.bottom = this.settled(panel)
          const key = SIDES.map(s => out[s]).join(" ")
          if (key === this.last) return
          this.last = key
          for (const s of SIDES) root.style.setProperty(`--k-inset-${s}`, `${out[s]}px`)
          window.dispatchEvent(new CustomEvent("clay:insets", {detail: {...out, animate}}))
        },

        setDetent(detent) {
          document.getElementById(this.el.dataset.sheet)?.dispatchEvent(new CustomEvent("k:set-detent", {detail: {detent}}))
        },

        // Each canvas mode, and Multicam's "comparison" while a round is on the stage, holds
        // the sheet at peek until it ends. A Section inside a round leaves the round's hold.
        mode({mode, on}) {
          if (on) this.holds.add(mode)
          else this.holds.delete(mode)
          this.hold()
        },

        // While anything holds it, a phone's sheet rests at peek; the detent it had comes back
        // after the last hold ends. The composer keeps large while it has focus, and its blur
        // lands on peek. Switching from one mode to the next sends off then on; the short wait
        // keeps the sheet at peek instead of bouncing up and down again.
        hold() {
          const panel = this.panel()
          if (!panel) return
          clearTimeout(this.modeTimer)
          if (this.holds.size && !this.wide.matches) {
            if (this.modeBefore == null) this.modeBefore = this.before ?? panel.dataset.detent
            if (panel.dataset.detent !== "peek" && document.activeElement?.id !== "composer") this.setDetent("peek")
          } else if (!this.holds.size && this.modeBefore != null) {
            this.modeTimer = setTimeout(() => {
              if (panel.dataset.detent === "peek") this.setDetent(this.modeBefore)
              this.modeBefore = null
            }, 80)
          }
        },

        // Typing wants room: the sheet goes to large while the composer has focus, and
        // returns to where it was after, or to peek while something holds it there.
        focus(e) {
          if (e.target.id !== "composer" || this.wide.matches) return
          clearTimeout(this.restoring)
          const panel = this.panel()
          if (!panel || panel.dataset.detent === "large") return
          this.before = panel.dataset.detent
          this.setDetent("large")
        },

        blur(e) {
          if (e.target.id !== "composer" || !this.before) return
          this.restoring = setTimeout(() => {
            if (document.activeElement?.id === "composer") return
            this.setDetent(this.holds.size ? "peek" : this.before === "peek" ? "medium" : this.before)
            this.before = null
          }, 120)
        },
      }
    </script>
    """
  end
end
