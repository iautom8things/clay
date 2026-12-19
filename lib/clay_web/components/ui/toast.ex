defmodule ClayWeb.UI.Toast do
  @moduledoc """
  The toast (DESIGN.md 5.5): a glass capsule with a glyph, one line and at
  most one action. It keeps `id="toast"` and `data-place`. Floating toasts
  stack instead of covering each other (shell.css).
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph
  import ClayWeb.UI.Button
  import ClayWeb.UI.Progress

  @doc """
  A toast.

  * `place`: `float` (fixed, just above the sheet edge, where the thumb is;
    it reads `--k-inset-bottom` when the shell sets it), `viewer` (inside the
    3D view, 8 px above the viewer's dock), or `inline` (in the flow, for the
    catalog).
  * `busy` puts a ring in front; `icon` a glyph.
  * `on_close` (an event name or `JS`) draws the close button and runs when
    the toast is swiped down. Timing (4 s, 30 s with Undo) stays with the
    screen that shows it: a server keeps its own timer, and `expire` (ms)
    has the browser run `on_close` that long after the text last changed,
    for a toast no server times (an info flash).

  ## Examples

      <.toast on_close="toast_close" icon="hero-arrow-uturn-left-mini">
        Restored version 12
        <:action><.button size="sm" variant="plain" id="toast-undo" phx-click="undo" phx-value-n={12}>Undo</.button></:action>
      </.toast>
  """
  attr :id, :string, default: "toast"
  attr :place, :string, default: "float", values: ~w(float viewer inline)
  attr :icon, :string, default: nil
  attr :busy, :boolean, default: false
  attr :on_close, :any, default: nil, doc: "an event name or a JS command"
  attr :close_label, :string, default: "Dismiss"
  attr :expire, :integer, default: nil, doc: "ms until the browser runs on_close"
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true
  slot :action

  def toast(assigns) do
    ~H"""
    <div
      id={@id}
      role="status"
      aria-live="polite"
      phx-hook=".Toast"
      data-place={@place}
      data-on-close={ClayWeb.UI.to_js(@on_close)}
      data-expire={@expire}
      class={["k-toast-place", @class]}
      {@rest}
    >
      <div class="k-toast">
        <.ring :if={@busy} size="sm" label="Working" />
        <.glyph :if={@icon && !@busy} name={@icon} class="size-5" />
        <span class="k-toast-text">{render_slot(@inner_block)}</span>
        <span class="k-toast-actions">
          <%= for action <- @action do %>
            {render_slot(action)}
          <% end %>
          <.icon_button
            :if={@on_close}
            icon="hero-x-mark-mini"
            label={@close_label}
            size="sm"
            phx-click={ClayWeb.UI.to_js(@on_close)}
          />
        </span>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Toast">
      // Over the 3D view the toast keeps 8 px above the viewer's dock (its mode bars, the
      // selection bar, the tool bar), which grows upward and moves with the sheet; a patch
      // drops the inline style, so updated() puts it back. A swipe down dismisses it
      // through data-on-close, and so does data-expire once that many ms pass.
      export default {
        mounted() {
          this.onInsets = () => requestAnimationFrame(() => this.place())
          window.addEventListener("clay:insets", this.onInsets)
          // A sheet announces its detent when it opens, which may change where a toast sits.
          window.addEventListener("k:detent", this.onInsets)
          this.place()
          this.arm()
          const card = this.el.querySelector(".k-toast")
          let start = null
          card.addEventListener("pointerdown", e => { if (!e.target.closest("button")) start = {y: e.clientY, id: e.pointerId} })
          card.addEventListener("pointermove", e => {
            if (!start || e.pointerId !== start.id) return
            const dy = Math.max(0, e.clientY - start.y)
            card.style.transition = "none"
            card.style.transform = `translateY(${dy}px)`
            card.style.opacity = String(Math.max(0.2, 1 - dy / 80))
          })
          const end = e => {
            if (!start || e.pointerId !== start.id) return
            const dy = e.clientY - start.y
            start = null
            card.style.removeProperty("transition")
            if (dy > 40 && this.el.getAttribute("data-on-close")) {
              this.close()
            } else {
              card.style.removeProperty("transform")
              card.style.removeProperty("opacity")
            }
          }
          card.addEventListener("pointerup", end)
          card.addEventListener("pointercancel", end)
        },
        updated() {
          this.place()
          this.arm()
        },
        destroyed() {
          clearTimeout(this.timer)
          this.observer && this.observer.disconnect()
          this.mutObserver && this.mutObserver.disconnect()
          window.removeEventListener("clay:insets", this.onInsets)
          window.removeEventListener("k:detent", this.onInsets)
        },
        // The timer starts again only when the text changes, so a patch that leaves the
        // message alone doesn't keep it up.
        arm() {
          const ms = Number(this.el.dataset.expire)
          const text = this.el.querySelector(".k-toast-text")?.textContent
          if (!ms || text === this.armed) return
          this.armed = text
          clearTimeout(this.timer)
          this.timer = setTimeout(() => this.close(), ms)
        },
        close() {
          const onClose = this.el.getAttribute("data-on-close")
          if (!onClose) return
          this.el.querySelector(".k-toast")?.toggleAttribute("data-leaving", true)
          this.js().exec(onClose)
        },
        place() {
          const dock = document.querySelector("#viewer .cv-dock")
          if (!dock) return
          if (dock !== this.dock) {
            this.observer && this.observer.disconnect()
            this.mutObserver && this.mutObserver.disconnect()
            this.dock = dock
            this.observer = new ResizeObserver(() => this.place())
            this.observer.observe(dock)
            if (typeof MutationObserver === "function") {
              this.mutObserver = new MutationObserver(() => requestAnimationFrame(() => this.place()))
              this.mutObserver.observe(dock, {childList: true, subtree: true, attributes: true, attributeFilter: ["hidden", "class", "style"]})
            }
          }
          // A toast in the viewer sits in it. A floating one inside the shell is fixed in
          // the shell's frame. A flash toast renders after the <main> that holds the shell
          // (Layouts.app), so it is fixed to the window and measures from it.
          const frame = this.el.dataset.place === "viewer" ? this.el.parentElement : this.el.closest(".shell")
          const height = document.documentElement.clientHeight
          const box = frame ? frame.getBoundingClientRect() : {top: 0, height, bottom: height}
          const top = dock.getBoundingClientRect().top
          if (!box.height || top <= box.top) return
          const bottom = Math.round(box.bottom - top + 8)
          this.el.style.bottom = `${bottom}px`
          // Over a modal sheet shell.css drops a floating toast to the bottom of the screen,
          // the free spot beside a phone's sheet. A dialog that ends above this toast, lifted
          // to its row in the stack, leaves it on this line instead.
          const sheet = document.querySelector(".shell .k-sheet-root[data-modal=true]:not([hidden]) > .k-sheet")
          const lift = () => parseFloat(getComputedStyle(this.el).getPropertyValue("--k-toast-lift")) || 0
          // The layout box, not the painted one: a sheet still sliding in paints lower.
          if (sheet && sheet.offsetTop + sheet.offsetHeight + 8 <= top - 8 - lift() - this.el.offsetHeight) {
            this.el.style.setProperty("--k-toast-over-sheet", `${bottom}px`)
          } else {
            this.el.style.removeProperty("--k-toast-over-sheet")
          }
        }
      }
    </script>
    """
  end
end
