import {h, textButton} from "../viewer/ui.js"

// A composed preview uses the same renderer and cache admission as other feeds.
export class MixedTake {
  constructor(multicam) {
    this.multicam = multicam
    this.stage = multicam.stage
    this.generation = 0
    this.panel = h("section", {id: "mixed-stage-preview", class: "mc-mixed k-glass", hidden: true, "aria-label": "Composed selection"})
    this.status = h("p", {role: "status"})
    this.retry = textButton("Retry preview", {variant: "tinted"})
    this.retry.id = "mixed-stage-retry"
    this.retry.addEventListener("click", () => this.show(this.detail))
    this.back = textButton("Back to contenders", {variant: "plain"})
    this.back.id = "mixed-stage-back"
    this.back.addEventListener("click", () => this.close())
    this.panel.append(this.status, this.retry, this.back)
    multicam.root.append(this.panel)
    this.observer = new ResizeObserver(() => this.layout())
  }

  show(detail) {
    this.detail = detail
    this.active = true
    const generation = ++this.generation
    clearTimeout(this.multicam.frameTimer)
    this.panel.hidden = false
    this.status.textContent = "Loading composed selection…"
    this.retry.hidden = true
    this.multicam.bar.hidden = this.multicam.hud.hidden = true
    document.getElementById("comparison-pick-sheet")?.dispatchEvent(
      new CustomEvent("k:set-detent", {detail: {detent: "medium"}}))
    const tray = document.querySelector("#comparison-pick-sheet .k-sheet")
    if (tray) this.observer.observe(tray)
    this.layout()
    this.multicam.schedule(async () => {
      if (generation !== this.generation) return
      const previous = this.id
      this.id = `mixed:${detail.id}`
      if (!this.stage.cache.records.has(this.id)) this.stage.registerFeed(this.id, detail.manifest)
      try {
        await this.stage.showFeeds([this.id])
        if (generation !== this.generation) return
        this.retire(previous)
        this.status.textContent = "Composed selection · Main unchanged"
      } catch (error) {
        if (generation !== this.generation || error.name === "AbortError") return
        this.status.textContent = `${error.message} Retry preview or return to contenders.`
        this.retry.hidden = false
      }
    })
  }

  layout() {
    if (!this.active) return
    const root = this.multicam.root.getBoundingClientRect()
    const tray = document.querySelector("#comparison-pick-sheet .k-sheet")?.getBoundingClientRect()
    this.panel.style.right = tray && tray.left > root.left && tray.width < root.width * .7
      ? `${root.right - tray.left}px` : "var(--k-inset-right, 0px)"
    this.stage.layout()
    this.stage.requestRender()
  }

  bounds(area) {
    const root = this.multicam.root.getBoundingClientRect()
    const tray = document.querySelector("#comparison-pick-sheet .k-sheet")?.getBoundingClientRect()
    if (!tray?.width) return area
    const gap = parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--k-gap")) || 0
    const top = this.panel.getBoundingClientRect().bottom - root.top + gap
    const side = tray.width < root.width * .7
    const right = side ? tray.left - root.left - gap : root.width
    const bottom = side ? 0 : root.bottom - tray.top + gap
    return {x: area.x, y: bottom, w: Math.max(1, right - area.x), h: Math.max(1, root.height - top - bottom)}
  }

  retire(id) {
    if (!id || id === this.id) return
    const record = this.stage.cache.records.get(id)
    if (record && this.stage.cache.evict(record)) this.stage.cache.records.delete(id)
  }

  close() {
    if (!this.active) return
    ++this.generation
    this.active = false
    this.panel.hidden = true
    const previous = this.id
    this.id = null
    this.multicam.bar.hidden = this.multicam.hud.hidden = !this.multicam.round
    if (this.multicam.round) this.multicam.present()
    else this.multicam.schedule(() => this.stage.showFeeds(["main"]))
    this.multicam.schedule(async () => this.retire(previous))
  }

  destroy() {
    ++this.generation
    this.active = false
    this.observer.disconnect()
    this.panel.remove()
  }
}
