// Presence shares Stage's demand scheduler. No effect owns a requestAnimationFrame loop.
export class Presence {
  constructor(feed, {now = () => performance.now(), reduced = () => globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches} = {}) {
    Object.assign(this, {feed, now, reduced})
    this.activeTargets = new Set()
    this.targetUntil = 0
  }

  // Highlight only the specific part(s) the agent is touching, editing, measuring, or rendering.
  setTargets(ids = [], ttlMs = 15_000) {
    const clean = (Array.isArray(ids) ? ids : [...ids])
      .map(id => typeof id === "string" ? id.replace(/\.scad$/i, "") : id?.id)
      .filter(Boolean)
    this.activeTargets = new Set(clean)
    this.targetUntil = clean.length ? this.now() + ttlMs : 0
    this.start = this.now()
  }

  clearTargets() {
    this.activeTargets.clear()
    this.targetUntil = 0
  }

  before(now = this.now()) {
    const {objects, state} = this.feed
    if (this.targetUntil && now > this.targetUntil) this.clearTargets()
    const matchedTargets = []
    if (state.hasContent && this.activeTargets.size) {
      for (const id of this.activeTargets) {
        const owner = objects.owner?.(id) || id
        const entry = objects.get(owner)
        if (entry && !entry.row.ghost) matchedTargets.push(entry.id)
      }
    }
    const targeted = matchedTargets.length > 0
    const on = state.hasContent && (targeted || state.rendering)
    if (!on && this.on === false) return false
    if (on && !this.on) this.start = targeted ? now : (this.feed.sweepStart ?? now)
    this.on = on
    const elapsed = now - (this.start ?? now)
    const still = this.reduced() || (!targeted && this.feed.id === "main" && objects.sweep.uPhase.value === -1)
    const rimMoving = on && !still && elapsed < 15_000
    const bandMoving = state.rendering && state.hasContent && !still && elapsed < 30_000
    const ids = new Set(
      targeted
        ? matchedTargets
        : (state.rendering && state.hasContent
          ? objects.list().filter(e => !e.row.ghost && e.row.role === "part").map(e => e.id)
          : []),
    )
    const opacity = on ? (rimMoving ? 0.35 + 0.3 * (1 + Math.sin(elapsed / 500)) / 2 : 0.35) : 0
    objects.pulseOutline(Array.from(this.ids || []).filter(id => !ids.has(id)), 0)
    objects.pulseOutline(ids, opacity)
    this.ids = ids
    this.rimMoving = rimMoving
    this.bandMoving = bandMoving
    // Resident feeds do not pass through the primary Viewer's sweep update.
    if (this.feed.id !== "main") {
      objects.sweep.uRender.value = state.rendering ? 1 : 0
      objects.sweep.uPhase.value = bandMoving ? (elapsed % 2800) / 2000 : -1
    }
    return rimMoving || bandMoving
  }

  clear() {
    this.clearTargets()
    this.feed.objects.pulseOutline(this.ids || [], 0)
    this.ids = null
    this.on = false
  }
}
