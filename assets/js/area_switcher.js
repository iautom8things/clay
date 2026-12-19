// The place capsule retains the hand-pick hold adapter. It needs no strip scrolling.
export const AreaSwitcher = {
  mounted() {
    this.abort = new AbortController()
    this.el.addEventListener("click", event => {
      const chip = event.target.closest("[phx-value-area]")
      if (!chip || !this.el.dataset.turn) return
      try {
        sessionStorage.setItem("clay:area-hold", JSON.stringify({
          project: this.el.dataset.project, turn: this.el.dataset.turn, area: chip.getAttribute("phx-value-area"),
        }))
      } catch { /* A hand pick still holds for this connection. */ }
    }, {capture: true, signal: this.abort.signal})
    if (!this.el.popover) {
      this.resize = new ResizeObserver(() => this.reveal(true))
      this.resize.observe(this.el)
      this.reveal()
    }
  },
  updated() {
    try {
      const saved = JSON.parse(areaHold())
      if (saved?.project === this.el.dataset.project && saved.turn !== this.el.dataset.turn) sessionStorage.removeItem("clay:area-hold")
    } catch { /* Ignore unreadable tab state. */ }
    if (!this.el.popover) this.reveal()
  },
  destroyed() { this.abort.abort(); this.resize?.disconnect() },
  reveal(resized = false) {
    const chip = this.el.querySelector("[aria-pressed=true]")
    if (!chip || (!resized && chip.id === this.selected)) return
    this.selected = chip.id
    const row = this.el.getBoundingClientRect(), box = chip.getBoundingClientRect()
    const left = box.left - row.left + this.el.scrollLeft
    if (box.left < row.left) this.el.scrollTo({left, behavior: "instant"})
    else if (box.right > row.right) this.el.scrollTo({left: left + box.width - this.el.clientWidth, behavior: "instant"})
  },
}

export function areaHold() {
  try { return sessionStorage.getItem("clay:area-hold") } catch { return null }
}
