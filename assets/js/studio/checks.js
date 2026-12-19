export class Checks {
  constructor(viewer, identity, hold = () => {}) { Object.assign(this, {viewer, identity, hold}) }
  matches(target) {
    const current = this.identity()
    if (this.viewer.state.loading > 0) return false
    if (!target || typeof target.checked_hash !== "string" || !target.checked_hash || target.stale || target.project !== current.project_id || target.feed !== current.feed_id) return false
    const row = this.viewer.manifest?.objects?.find(o => o.id === target.id)
    return !!row && !!target.h && row.h === target.h && row.url === target.url && !row.ghost &&
      JSON.stringify(row.matrix) === JSON.stringify(target.matrix) &&
      JSON.stringify(row.frames) === JSON.stringify(target.frames)
  }
  frame(target) {
    if (!this.matches(target)) return false
    this.hold()
    this.viewer.show({camera: {fit: [target.id]}, select: target.id})
    return true
  }
  highlight(target) {
    this.clear()
    if (!this.matches(target)) return false
    this.hover = {target, previous: this.viewer.state.selected}
    this.viewer.select(target.id, {silent: true})
    return true
  }
  clear() {
    if (this.hover && this.viewer.state.selected === this.hover.target.id) {
      const previous = this.matches(this.hover.target) ? this.hover.previous : null
      this.viewer.select(previous, {silent: true})
    }
    this.hover = null
  }
  mount(root) {
    this.abort = new AbortController()
    const options = {signal: this.abort.signal}
    const button = event => event.target.closest?.("[data-check-target]")
    const target = el => { try { return JSON.parse(el.dataset.checkTarget) } catch { return null } }
    root.addEventListener("click", event => {
      const el = button(event)
      if (el && !this.frame(target(el))) el.setAttribute("aria-description", "Geometry changed. Run this check again.")
    }, options)
    for (const name of ["pointerover", "focusin"]) root.addEventListener(name, event => {
      const el = button(event)
      if (el && !el.contains(event.relatedTarget)) this.highlight(target(el))
    }, options)
    for (const name of ["pointerout", "focusout"]) root.addEventListener(name, event => {
      const el = button(event)
      if (el && !el.contains(event.relatedTarget)) this.clear()
    }, options)
  }
  destroy() { this.clear(); this.abort?.abort() }
}
