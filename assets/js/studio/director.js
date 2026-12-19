import {Captions} from "./captions.js"
import {CheckReplay} from "./check_replay.js"

export const DIRECTOR_TWEEN_MS = 900
export const DIRECTOR_MIN_GAP_MS = 1200
export const DIRECTOR_MAX_PER_MIN = 16

const targetIds = targets => (Array.isArray(targets) ? targets : [])
  .map(t => typeof t === "string" ? t : t?.id)
  .filter(Boolean)

// Pose and shot cadence belong to this tab. Feed and hold belong to the server.
export class Director {
  constructor({viewer, send, overlays = null, blocked = () => false, changed = () => {}, now = () => performance.now(), later = (fn, ms) => setTimeout(fn, ms), cancel = id => clearTimeout(id)}) {
    Object.assign(this, {viewer, send, overlays, blocked, changed, now, later, cancel})
    this.captions = new Captions(now)
    this.state = {running: false, held: false}
    this.moves = []
    this.generations = new Map()
    this.epoch = 0
    this.localHeld = false
    this.attention = false
    this.serverAttention = false
    this.reframedTurn = null
    if (viewer.stage) {
      this.replay = new CheckReplay(viewer, {identity: () => this.state})
      viewer.stage.beforeFrame = () => {
        if (viewer.reduceMotion?.matches || this.replay.active) {
          viewer.pulseUntil = 0
          viewer.objects.pulse(0.5)
        }
        this.overlays?.render()
      }
    }
  }
  identity() { return {project_id: this.state.project_id, turn_id: this.state.turn_id, feed_id: this.state.feed_id} }
  update(state) {
    const provisional = this.state.running && state.running && this.state.turn_id == null
    const sameProject = state.project_id === this.state.project_id
    const boundary = (!provisional && state.turn_id !== this.state.turn_id) || !sameProject
    const wasRunning = !!this.state.running
    const wasHeld = this.held()
    const prevTurn = this.state.turn_id
    if (boundary || !state.running) {
      this.stop(); this.localHeld = false; this.pending = null; this.latest = null
      this.generations.clear(); this.moves = []; this.captions.reset()
      this.viewer.view?.feed?.presence?.clearTargets?.()
    }
    this.state = state
    this.replay?.update(state)
    this.overlays?.update(state)
    this.viewer.directed = !!state.running
    this.viewer.setDirected?.(!!state.running)
    if (
      wasRunning &&
      !state.running &&
      sameProject &&
      !wasHeld &&
      !state.held &&
      !this.serverAttention &&
      !this.viewer.editMode?.() &&
      (prevTurn == null || this.reframedTurn !== prevTurn)
    ) {
      this.reframedTurn = prevTurn
      this.reframeOverview()
    }
    if (state.held) {
      if (!this.localHeld) this.stop(true)
      this.localHeld = true
    }
    if (state.running) {
      this.captions.setContext(state)
      this.captions.activity(state.activity)
      this.captions.setNarration(state.narration?.text)
      if (state.activity?.phase === "writing" && state.activity.target) {
        this.highlightTargets([state.activity.target], 12_000)
      }
    }
    this.changed(this)
    this.flush()
  }
  highlightTargets(ids, ttlMs = 15_000) {
    const presence = this.viewer.view?.feed?.presence
    if (!presence?.setTargets) return
    if (ids.length) {
      presence.setTargets(ids, ttlMs)
      this.viewer.requestRender?.()
    }
  }
  cuePage(page) {
    if (page.project_id !== this.state.project_id || page.turn_id !== this.state.turn_id || !this.state.running) return
    for (const cue of page.cues) {
      if (cue.project_id !== this.state.project_id || cue.turn_id !== this.state.turn_id) continue
      if (cue.generation < (this.generations.get(cue.feed_id) ?? -1)) continue
      this.generations.set(cue.feed_id, cue.generation)
      this.captions.cue(cue)
      this.overlays?.cue(cue)

      const targets = targetIds(cue.targets)
      if (["tool_started", "render_started", "measure", "look", "note"].includes(cue.kind) && targets.length) {
        this.highlightTargets(targets, 15_000)
      } else if (cue.kind === "part_completed" && targets.length) {
        this.highlightTargets(targets, 2500)
      } else if (cue.kind === "render_completed" || cue.kind === "tool_completed") {
        this.viewer.view?.feed?.presence?.clearTargets?.()
      }

      // Only a measured check has something to play; anything else stays quiet on the stage.
      if (cue.kind === "check" && cue.feed_id === this.state.feed_id && cue.result?.replay_url && cue.result.state === "measured") {
        this.replay?.load({project: cue.project_id, feed: cue.feed_id, url: cue.result.replay_url, h: cue.result.h}, {quiet: true})
      }

      if (cue.kind === "turn_completed" || cue.kind === "turn_stopped") {
        if (
          !this.held() &&
          !this.serverAttention &&
          !this.viewer.editMode?.() &&
          (this.state.turn_id == null || this.reframedTurn !== this.state.turn_id)
        ) {
          this.reframedTurn = this.state.turn_id
          this.pending = null
          this.reframeOverview()
        }
        continue
      }

      if (cue.kind === "look" && cue.result?.camera) {
        this.target({camera: cue.result.camera}, cue.feed_id, cue.generation)
      } else if (cue.kind === "measure") {
        const res = cue.result || {}
        if (targets.length) {
          this.target({camera: {fit: targets}}, cue.feed_id, cue.generation)
        } else if (Array.isArray(res.a) && Array.isArray(res.b)) {
          const center = [0, 1, 2].map(i => (res.a[i] + res.b[i]) / 2)
          this.target({camera: {center}}, cue.feed_id, cue.generation)
        }
      } else if (cue.kind === "note" && targets.length) {
        this.target({camera: {fit: targets}}, cue.feed_id, cue.generation)
      } else if (["sheet", "part_completed", "render_completed", "check", "copy", "tool_started"].includes(cue.kind)) {
        const fit = targets
        if (cue.kind === "tool_started" && !fit.length) continue
        const feed = cue.kind === "copy" ? "main" : cue.feed_id
        const generation = cue.kind === "copy" ? this.generations.get("main") ?? 0 : cue.generation
        this.target({camera: fit.length ? {fit} : {}}, feed, generation)
      }
    }
    this.changed(this)
  }
  target(view, feed = this.state.feed_id, generation = this.generations.get(feed) ?? 0) {
    if (generation < (this.generations.get(feed) ?? -1)) return
    this.latest = this.pending = {view, feed, generation}
    this.flush()
  }
  held() { return this.localHeld || this.state.held }
  stop(force = false) {
    this.epoch++
    if (this.timer != null) this.cancel(this.timer)
    this.timer = null
    if (force || this.ownsShot) this.viewer.cancelCamera()
    this.ownsShot = false
    this.lastShot = null
  }
  hold() {
    // Cancel before transport, including queued scene loads and delayed show_user.
    this.stop()
    if (!this.state.running || this.localHeld) return
    this.localHeld = true
    this.changed(this)
    this.send("hold", this.identity())
  }
  release() {
    if (!this.state.running) return
    const epoch = this.epoch
    this.send("release", this.identity(), reply => {
      if (!reply?.ok || epoch !== this.epoch || reply.state.turn_id !== this.state.turn_id) return
      this.localHeld = false
      this.state = reply.state
      this.pending = this.latest
      this.changed(this)
      this.flush(true)
    })
  }
  // Camera attention pauses local camera motion. Only `server: true` (active typing or
  // viewer edit modes) tells the server to hold feed following; hovering the chat column
  // passes `{server: false}` so server-side draft following never stalls.
  setAttention(blocked, options = {}) {
    const server = options.server ?? blocked
    const localChanged = blocked !== this.attention
    const serverChanged = server !== this.serverAttention
    if (!localChanged && !serverChanged) return
    this.attention = blocked
    this.serverAttention = server
    if (blocked && localChanged) this.stop()
    if (serverChanged && this.state.running) {
      this.send(server ? "hold" : "release", {...this.identity(), reason: "attention"})
    }
    if (!blocked) this.flush()
  }
  flush(explicit = false) {
    if (!this.pending || !this.state.running || this.held() || this.attention || this.blocked() || this.state.blocked || this.ready === false) return
    if (this.pending.feed !== this.state.feed_id) return
    // Checks re-render unchanged parts. The same shot of the same content is already on screen, so it costs nothing.
    const key = this.shotKey(this.pending)
    if (this.ownsShot && key === this.lastShot) { this.pending = null; return }
    const now = this.now()
    this.moves = this.moves.filter(at => now - at < 60_000)
    const wait = Math.max(0, (this.moves.at(-1) ?? -Infinity) + DIRECTOR_MIN_GAP_MS - now,
      this.moves.length >= DIRECTOR_MAX_PER_MIN ? this.moves[0] + 60_000 - now : 0)
    if (!explicit && wait > 0) {
      if (this.timer == null) this.timer = this.later(() => { this.timer = null; this.flush() }, wait)
      return
    }
    const shot = this.pending
    this.pending = null
    this.moves.push(now)
    this.ownsShot = true
    this.lastShot = key
    this.viewer.show(shot.view, {ms: DIRECTOR_TWEEN_MS})
  }
  shotKey(shot) {
    const box = this.viewer.contentBox?.()
    const extent = box && !box.isEmpty?.() ? [...box.min.toArray(), ...box.max.toArray()].map(n => Math.round(n)) : null
    return JSON.stringify([shot.feed, shot.view, extent])
  }
  reframeOverview() {
    if (typeof this.viewer.fit === "function") {
      this.viewer.fit(undefined, undefined, {animate: true, ms: DIRECTOR_TWEEN_MS})
    }
  }
  destroy() { this.stop(true); this.replay?.destroy(); this.overlays?.destroy(); this.pending = this.latest = null }
}
