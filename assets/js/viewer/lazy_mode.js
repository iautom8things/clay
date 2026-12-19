// Until a tool opens, keep its availability and controls without its mesh/UI code.
export class LazyMode {
  constructor(viewer, name, callbacks, load) {
    Object.assign(this, {viewer, name, callbacks, load, on: false})
    this.pill = this.mountPill?.()
  }

  editable(e) {
    const g = e?.meshes?.[0]?.geometry
    return e && e.kind === "object" && e.row.role === "part" && /\.stl(\?|$)/i.test(e.url || "") && e.meshes.length === 1 && g && !g.index ? e : null
  }

  toggle() {
    if (this.on) return this.close()
    const id = this.viewer.state.selected
    if (id && this.editable(this.viewer.objects.get(id))) {
      this.requested = true
      this.prepare()
      this.callbacks.onOpen?.(id)
    }
  }

  set(payload) {
    if (!payload?.on) return this.stop()
    this.selection = this.viewer.state.selected
    this.pending = payload
    this.on = true
    return this.prepare()
  }

  prepare() {
    if (!this.loading) {
      const text = `Loading ${this.name === "colors" ? "Colors" : "Curve split"}…`
      this.loadingText = text
      this.viewer.notify(text, "info", 60000)
      this.loading = this.load().then(Mode => {
        if (this.destroyed || this.viewer.destroyed || (!this.pending && !this.requested) || this.viewer.readOnly) return
        const mode = new Mode(this.viewer, this.callbacks)
        this.pill?.remove()
        this.viewer[this.name] = mode
        mode.onTheme?.()
        if (this.pending) mode.set(this.pending)
      }).catch(() => {
        if (!this.destroyed && !this.viewer.destroyed) this.viewer.notify("Couldn't load this tool. Close it and try again.", "error", 6000)
      }).finally(() => {
        this.loading = null
        this.on = false
        this.pending = null
        this.requested = false
        if (!this.destroyed && !this.viewer.destroyed) {
          if (this.viewer.state.notice === text) this.viewer.chrome({notice: null, noticeKind: null})
          this.viewer.set({})
        }
      })
    }
    return this.loading
  }

  stop() {
    if (!this.on && !this.pending && !this.requested) return
    this.pending = null
    this.requested = false
    this.on = false
    if (!this.destroyed && !this.viewer.destroyed) {
      if (this.viewer.state.notice === this.loadingText) this.viewer.chrome({notice: null, noticeKind: null})
      this.viewer.set({})
    }
  }
  close() { if (this.on) this.callbacks.onClose?.(); this.stop() }
  destroy() { this.destroyed = true; this.stop(); this.pill?.remove() }
  edited() { return false }
  blocks(tool) { return this.on && ["move", "rotate", "measure", "surface", "hide", ...(this.name === "split" ? ["colors"] : [])].includes(tool) }
  key(event) {
    if (event.target?.closest?.("input:not([type=range]), textarea, select, [contenteditable]")) return false
    if (this.on && event.key === "Escape" && !this.viewer.ui?.hasPopover()) { this.close(); return true }
    return false
  }
  canvasMode() { return false }
  tick() { return false }
  sync(state) {
    if (this.on && state.selected !== this.selection) queueMicrotask(() => this.close())
  }
  onTheme() {}
  beforeRender() {}
  place() {}
  setLive() {}
}
