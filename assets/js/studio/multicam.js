import * as THREE from "three"
import {withPart} from "../viewer/feed.js"
import {h, textButton} from "../viewer/ui.js"
import {MixedTake} from "./mixed_take.js"
import {captionLine, clockText, cueCaption, formatCost, formatDuration, fullTileHeight, modelRoom, oneScale, reasonBeside, roomy, shortNames, tileText, wholeLines} from "./tile_outcome.js"

// Tab-local presentation over E3's resident feeds. F1 remains the only transport.
// ClayWeb.Project.Stage's moduledoc lists each event that moves a tile and what
// this class holds after it. Keep the two in step.
export class Multicam {
  constructor(stage, {now = () => performance.now()} = {}) {
    this.stage = stage
    this.root = stage.view.root
    this.now = now
    this.abort = new AbortController()
    this.queue = Promise.resolve()
    this.mode = "grid"
    this.follow = true
    this.lastFrame = -Infinity
    this.cursors = new Map()
    this.cueLive = new Map()
    this.blinkHeldByKey = false
    this.bar = h("section", {id: "multicam-controls", class: "mc-controls k-glass", "aria-label": "Live comparison", hidden: true})
    // In a short window the capsule keeps to one row, and the view controls scroll
    // in their own strip beside the end control, so focus never lands under it.
    // Elsewhere they wrap with the rest (multicam.css).
    this.views = h("div", {class: "mc-views"})
    this.views.addEventListener("scroll", () => this.edges(), {passive: true})
    // A browser leaves a partly shown control where it is when it takes focus, under
    // the edge fade. The strip's scroll padding sets where it lands. A pointer press
    // on a button gets no scroll, which could move it out from under the release.
    // Chrome and Safari count a clicked select as focus-visible, so the partner
    // picker scrolls in as its menu opens, which is harmless.
    this.views.addEventListener("focusin", ({target}) => {
      if (target.matches(":focus-visible")) target.scrollIntoView({block: "nearest", inline: "nearest"})
    })
    this.hud = h("div", {class: "mc-tiles", hidden: true})
    this.buttons = {}
    // Blink's partner picker sits right after Blink, which names the partner.
    this.partner = h("select", {id: "multicam-partner", "aria-label": "Blink comparison partner"})
    const picker = h("span", {class: "k-picker"}, [this.partner, h("span", {class: "k-glyph hero-chevron-up-down-mini size-4", "aria-hidden": "true"})])
    this.partner.addEventListener("change", () => { this.blinkPartner = this.partner.value; if (this.blink) this.present(); else this.paint() })
    for (const [id, label, action] of [
      ["grid", "Grid", () => this.setMode("grid")],
      ["lead", "Lead", () => this.setMode("lead")],
      ["follow", "Follow leader", () => this.toggleFollow()],
      ["diff", "Changes only", () => this.diff()],
      ["blink", "Blink with Main", () => { this.blink = !this.blink; this.present() }],
      ["prev", "Previous", () => this.step(-1)],
      ["next", "Next", () => this.step(1)],
    ]) {
      const button = this.buttons[id] = textButton(label, {variant: "plain"})
      button.id = `multicam-${id}`
      button.addEventListener("click", action)
      // Blink and its partner picker wrap and scroll as one.
      this.views.append(id === "blink" ? h("span", {class: "mc-blink"}, [button, picker]) : button)
    }
    this.error = h("p", {id: "multicam-error", role: "status", hidden: true})
    this.fallback = textButton("Open one feed and step", {variant: "gray"})
    this.fallback.id = "multicam-fallback"
    this.fallback.hidden = true
    this.fallback.addEventListener("click", () => { this.single = true; this.mode = "lead"; this.blink = false; this.present() })
    this.end = this.endControl()
    this.bar.append(this.views, this.end, this.error, this.fallback)
    this.root.append(this.bar, this.hud)
    const options = {signal: this.abort.signal}
    const hold = () => this.hold()
    stage.renderer.domElement.addEventListener("pointerdown", hold, options)
    stage.renderer.domElement.addEventListener("wheel", hold, options)
    stage.renderer.domElement.addEventListener("keydown", hold, options)
    let down
    this.hud.addEventListener("pointerdown", e => {
      if (!e.target.closest(".mc-label")) return
      down = [e.clientX, e.clientY]
      e.preventDefault()
    }, options)
    this.hud.addEventListener("pointerup", e => {
      if (this.round && this.mode === "lead" && e.pointerType === "touch" && down && Math.abs(e.clientX - down[0]) > 70 && Math.abs(e.clientY - down[1]) < 40) this.step(e.clientX > down[0] ? -1 : 1)
      down = null
    }, options)
    window.addEventListener("phx:studio:cues", event => this.cuePage(event.detail), options)
    window.addEventListener("phx:multicam:taken", () => this.settle(), options)
    window.addEventListener("clay:insets", () => { this.stage.layout(); this.stage.requestRender() }, options)
    window.addEventListener("blur", () => {
      this.blinkHeldByKey = false
      if (this.blink) { this.blink = false; this.present() }
    }, options)
    document.addEventListener?.("keydown", event => this.onKeyDown(event), {capture: true, signal: this.abort.signal})
    document.addEventListener?.("keyup", event => this.onKeyUp(event), {capture: true, signal: this.abort.signal})
    window.addEventListener("phx:mixed:preview", event => {
      this.mixed ||= new MixedTake(this)
      this.mixed.show(event.detail)
    }, options)
    window.addEventListener("phx:mixed:close", () => this.mixed?.close(), options)
    this.observer = new MutationObserver(records => {
      if (this.viewerRoot && records.every(r => this.viewerRoot.contains(r.target))) return
      this.read()
    })
    const stateEl = document.getElementById("multicam-state")
    const signalsEl = document.getElementById("stage-signals")
    if (stateEl && signalsEl) {
      this.observer.observe(stateEl, {attributes: true, attributeFilter: ["data-round", "data-paused", "data-live"]})
      this.observer.observe(signalsEl, {childList: true, subtree: true, attributes: true, attributeFilter: ["data-label"]})
    } else {
      this.viewerRoot = this.root.closest?.("#viewer") || this.root
      this.observer.observe(document.body, {childList: true, subtree: true, attributes: true, attributeFilter: ["data-round", "data-paused", "data-label", "data-live"]})
    }
    // The tiles start under the controls (bounds). A new partner, end label or
    // Follow label can wrap the controls onto a second row or back, so a new
    // height lays the stage out again.
    this.barHeight = 0
    this.resized = new ResizeObserver(() => {
      if (this.bar.offsetHeight === this.barHeight) return
      this.barHeight = this.bar.offsetHeight
      if (this.round) { this.stage.layout(); this.stage.requestRender() }
    })
    this.resized.observe(this.bar)
    this.read()
  }

  // The server decides the pause (ClayWeb.Project.Stage) and already sends a null
  // round while paused. Reading data-paused too is a redundant guard: the tiles
  // stay down if the two attributes ever disagree.
  //
  // data-live holds each running contender's live line (Compare.tile_live/1). It
  // changes on a new step, note, usage tick or picture and only repaints the HUD.
  read() {
    this.syncEnd()
    const state = document.getElementById("multicam-state")
    const raw = state?.dataset.paused === "true" ? "null" : state?.dataset.round || "null"
    const live = state?.dataset.live || "{}"
    const relive = live !== this.liveRaw
    if (relive) {
      const prev = this.live || {}
      this.liveRaw = live
      this.live = JSON.parse(live)
      if (this.cueLive) {
        for (const [id, entry] of Object.entries(this.live)) {
          if (JSON.stringify(prev[id]) !== JSON.stringify(entry)) this.cueLive.delete(id)
        }
      }
    }
    if (raw !== this.raw) {
      this.raw = raw
      this.update(JSON.parse(raw))
    } else if (relive) this.paint()
  }

  collectClocks() {
    const hudClocks = this.hud?.querySelectorAll ? [...this.hud.querySelectorAll(".mc-clock")] : []
    const cardClocks = document.getElementById?.("comparison-live-card")?.querySelectorAll?.(".mc-clock")
    return cardClocks ? [...hudClocks, ...cardClocks] : hudClocks
  }

  // A working contender's clock ticks here, so a second passing never lays the
  // tiles out. The timer runs while a tile or live Round card shows a clock.
  tick(clocks = this.collectClocks()) {
    for (const clock of clocks) clock.textContent = clockText(clock.dataset.since)
    if (!clocks.length) { clearInterval(this.ticker); this.ticker = null }
    else this.ticker ||= setInterval(() => this.tick(), 1000)
  }

  liveFor(contender) {
    const base = this.live?.[contender.proposal_id] || null
    const extra = this.cueLive?.get(contender.proposal_id || contender.id) || null
    if (!base && !extra) return null
    if (!extra) return base
    if (!base) return extra
    return {
      ...base,
      ...extra,
      ended: extra.ended || base.ended || null,
      stats: base.stats || extra.stats ? {...(base.stats || {}), ...(extra.stats || {})} : null,
    }
  }

  async settle() {
    await this.queue
    const deadline = this.now() + 5000
    do {
      await new Promise(requestAnimationFrame)
      if (this.abort.signal.aborted || this.round || this.now() > deadline) return
    } while (this.stage.view.feed.state.loading)
    if (this.stage.view.feed.state.error || matchMedia("(prefers-reduced-motion: reduce)").matches) return
    const css = getComputedStyle(document.documentElement)
    this.stage.renderer.domElement.animate([
      {opacity: css.getPropertyValue("--k-pending-opacity").trim()},
      {opacity: 1},
    ], {duration: parseFloat(css.getPropertyValue("--k-dur-base"))})
  }

  update(round) {
    if (!round?.contenders?.length) {
      if (this.round) {
        const retired = this.round.contenders.map(c => c.id)
        this.round = null
        announce(false)
        this.stage.layoutGeneration = (this.stage.layoutGeneration || 0) + 1
        this.epoch = (this.epoch || 0) + 1
        clearTimeout(this.frameTimer)
        this.schedule(async () => {
          await this.stage.showFeeds(["main"])
          for (const id of retired) {
            const record = this.stage.cache.records.get(id)
            if (record && this.stage.cache.evict(record)) this.stage.cache.records.delete(id)
            const seed = this.stage.seedViews?.get(id)
            if (seed) { seed.feed.scene.remove(seed.camera); this.stage.seedViews.delete(id) }
          }
        })
      }
      this.bar.hidden = this.hud.hidden = true
      this.blinkHeldByKey = false
      this.cueLive?.clear()
      this.tick([])
      return
    }
    const fresh = this.round?.id !== round.id
    if (!this.round) announce(true)
    this.round = round
    if (fresh) {
      this.stage.layoutGeneration = (this.stage.layoutGeneration || 0) + 1
      this.epoch = (this.epoch || 0) + 1
      // A pause sends a null round. The same round coming back keeps the view
      // the person left; its feeds load again like a new round's.
      const ids = round.contenders.map(c => c.id)
      if (this.viewOf !== round.id || !ids.includes(this.selected)) {
        this.mode = "grid"; this.follow = true; this.held = false; this.single = false
        this.blink = false; this.onlyChanges = false; this.blinkPartner = "main"; this.selected = ids[0]
      }
      if (this.blinkPartner !== "main" && !ids.includes(this.blinkPartner)) this.blinkPartner = "main"
      this.viewOf = round.id
      this.lastFrame = -Infinity; this.cursors.clear(); this.cueLive?.clear(); this.sources = new Map(); this.manifests = new Map(); this.draws = new Map()
      this.error.hidden = this.fallback.hidden = true
      this.firstTilesAt = this.now()
      // Main is already resident. These are independent projections, with no mesh
      // parse, WebGL context or allocation between acceptance and the first tiles.
      for (const c of round.contenders) this.stage.seedTile(c.id)
      this.stage.feedLeases?.forEach(lease => lease.release())
      this.stage.feedLeases = []
      this.stage.visible = this.ids()
      this.bar.hidden = this.hud.hidden = false
      this.stage.layout(); this.stage.requestRender()
    }
    this.partner.replaceChildren(...[{id: "main", label: "Main"}, ...round.contenders].map(c => h("option", {value: c.id, text: c.label})))
    this.partner.value = this.blinkPartner
    this.setLeader()
    for (const c of round.contenders) {
      const signature = JSON.stringify([c.source, c.manifest, c.feeds])
      if (this.sources.get(c.id) === signature) continue
      this.sources.set(c.id, signature)
      this.manifests.set(c.id, new Map(Object.entries(c.feeds || {main: c.manifest})))
      // This payload read the disk after every page and payload queued before
      // it, so its draw replaces theirs.
      const draw = {}
      this.draws.set(c.id, draw)
      this.schedule(async () => {
        if (this.draws.get(c.id) !== draw) return
        const record = this.stage.cache.records.get(c.id)
        if (record) await this.stage.updateFeed(c.id, c.manifest)
        else this.stage.registerFeed(c.id, c.manifest)
      })
    }
    this.present()
  }

  schedule(action) {
    const epoch = this.epoch
    this.queue = this.queue.then(async () => {
      if (epoch !== this.epoch || this.stage.destroyed) return
      try { await action() }
      catch (error) {
        if (error.name === "AbortError" || epoch !== this.epoch) return
        this.error.textContent = error.message
        this.error.hidden = this.fallback.hidden = false
        this.stage.layout(); this.stage.requestRender()
        // Refusal keeps the previously admitted views. Never increase the limits.
      }
    })
    return this.queue
  }

  ids() {
    const ids = this.round.contenders.map(c => c.id)
    if (this.single) return [this.blink ? this.blinkPartner : this.selected]
    const ordered = this.mode === "lead" ? [this.selected, ...ids.filter(id => id !== this.selected)] : ids
    if (ids.length < 4 && !ordered.includes("main")) ordered.push("main")
    if (this.blink) {
      const at = ordered.indexOf(this.selected), other = ordered.indexOf(this.blinkPartner)
      if (at >= 0 && other >= 0) [ordered[at], ordered[other]] = [ordered[other], ordered[at]]
      else if (at >= 0) ordered[at] = this.blinkPartner
    }
    return ordered
  }

  slotId(slot) {
    if (!this.round?.contenders?.length || slot < 0) return null
    if (slot < this.round.contenders.length) return this.round.contenders[slot].id
    if (slot === this.round.contenders.length && this.round.contenders.length < 4) return "main"
    return null
  }

  focusTile(id) {
    if (!id) return
    this.selected = id
    this.mode = "lead"
    this.follow = false
    this.blink = false
    this.present()
  }

  // Multicam keyboard shortcuts (prototype.html:2502-2511):
  // Shift-F (Follow leader), D (Changes only), 1-4 (focus tile), backtick (hold to blink).
  onKeyDown(e) {
    if (!this.round || this.mixed?.active) return
    if (e.metaKey || e.ctrlKey || e.altKey) return
    if (isEditable(e.target) || isEditable(document.activeElement)) return
    if (e.shiftKey && (e.key === "F" || e.key === "f")) {
      stopKey(e)
      this.toggleFollow()
      return
    }
    if (e.key === "d" || e.key === "D") {
      stopKey(e)
      this.diff()
      return
    }
    if (!e.shiftKey && ["1", "2", "3", "4"].includes(e.key)) {
      const target = this.slotId(Number(e.key) - 1)
      if (!target) return
      stopKey(e)
      this.focusTile(target)
      return
    }
    if (e.key === "`") {
      if (this.blinkPartner === this.selected) return
      stopKey(e)
      if (e.repeat) return
      this.blinkHeldByKey = true
      if (!this.blink) { this.blink = true; this.present() }
    }
  }

  onKeyUp(e) {
    if (e.key === "`" && this.blinkHeldByKey) {
      this.blinkHeldByKey = false
      if (this.blink) { this.blink = false; this.present() }
    }
  }

  // Mirrors the LiveView's #multicam-end, which says whether this round can be
  // stopped, ended or only closed, and does it.
  endControl() {
    const end = textButton("End comparison", {variant: "plain", cls: "mc-end"})
    end.id = "multicam-end-control"
    end.hidden = true
    end.addEventListener("click", () => document.getElementById("multicam-end")?.click())
    return end
  }

  syncEnd() {
    const source = document.getElementById("multicam-end")
    this.end.hidden = !source
    if (source && this.end.textContent !== source.dataset.label) this.end.textContent = source.dataset.label
  }

  // Marks the edges of the view strip with controls past them, "start" and
  // "end", and multicam.css fades those edges. Wrapped controls have no strip
  // box of their own, so they mark none.
  edges() {
    const {scrollLeft, scrollWidth, clientWidth} = this.views
    const more = [scrollLeft > 1 && "start", scrollLeft + clientWidth < scrollWidth - 1 && "end"].filter(Boolean).join(" ")
    if (more) this.views.dataset.more = more
    else delete this.views.dataset.more
  }

  present() {
    if (!this.round || this.mixed?.active) return
    this.paint()
    this.schedule(async () => {
      await this.stage.showFeeds(this.ids())
      for (const id of this.stage.visible.filter(id => id !== "main")) {
        const record = this.stage.cache.records.get(id)
        if (!!record?.diff?.onlyChanges !== !!this.onlyChanges) await this.stage.setDiff(id, {onlyChanges: this.onlyChanges, ghosts: this.onlyChanges})
      }
      this.error.hidden = !this.single
      this.fallback.hidden = true
      if (this.single) this.error.textContent = "Showing one feed. Use Previous and Next to step through the round."
      this.stage.layout(); this.stage.requestRender()
      this.frameLeader()
    })
  }

  toggleFollow() {
    this.follow = this.held || !this.follow
    this.held = false
    if (this.follow && this.mode === "lead" && this.leader) this.selected = this.leader
    this.present()
  }

  hold() {
    if (!this.round) return
    const alreadyHeld = this.held
    this.held = true
    this.stage.view.tween = null
    clearTimeout(this.frameTimer)
    if (!alreadyHeld) this.paint()
  }

  setMode(mode) {
    this.mode = mode; this.single = false; this.blink = false
    if (mode === "lead" && this.follow && !this.held && this.leader) this.selected = this.leader
    this.present()
  }
  step(delta) {
    const ids = this.round.contenders.map(c => c.id)
    this.selected = ids[(ids.indexOf(this.selected) + delta + ids.length) % ids.length]
    this.mode = "lead"; this.follow = false; this.blink = false
    this.present()
  }
  diff() { this.onlyChanges = !this.onlyChanges; this.present() }

  setLeader() {
    // Unknown scores cannot win. Ties retain the existing leader.
    const scored = this.round.contenders.filter(c => Number.isFinite(c.score))
    const best = scored.reduce((best, c) => !best || c.score > best.score ? c : best, scored.find(c => c.id === this.leader))
    this.leader = best?.id || null
    if (this.mode === "lead" && this.follow && !this.held && this.leader) this.selected = this.leader
    this.paint()
  }

  frameLeader() {
    clearTimeout(this.frameTimer)
    if (this.mixed?.active) return
    if (!this.round || this.mode !== "lead" || !this.follow || this.held || !this.leader) return
    if (document.activeElement?.matches("input,textarea,[contenteditable=true]")) return
    const feed = this.stage.cache.records.get(this.leader)?.feed
    if (!feed || feed.state.loading || feed.state.error) return
    const box = new THREE.Box3()
    for (const entry of feed.objects.list()) box.union(feed.objects.worldBox(entry))
    if (box.isEmpty()) return
    const key = this.leader + box.min.toArray() + box.max.toArray()
    if (key === this.framed) return
    const wait = this.lastFrame + 5000 - this.now()
    if (wait > 0) { this.frameTimer = setTimeout(() => this.frameLeader(), wait); return }
    const view = this.stage.view, target = box.getCenter(new THREE.Vector3())
    const direction = view.camera.position.clone().sub(view.controls.target).normalize()
    const size = box.getSize(new THREE.Vector3()).length()
    const distance = size / (2 * Math.tan(THREE.MathUtils.degToRad(view.camera.fov / 2)) * Math.min(1, this.stage.tileView(this.selected)?.camera.aspect || 1)) * 1.2
    view.tween = null
    view.controls.stopCoast()
    view.controls.setPose({position: target.clone().addScaledVector(direction, distance), target, zoom: 1})
    this.lastFrame = this.now(); this.framed = key
    this.stage.requestRender()
  }

  // A tile draws its contender's Main under the draft in c.source. Two writers move
  // it: a payload (update) and a cue page. A cue page that redraws drops the tile's
  // payload signature, so the next payload applies its disk read again. A page
  // queued before a payload that redraws its tile draws nothing: that payload is
  // newer. Its cues still advance the cursors, so a replay after a reconnect
  // skips them too. Stage.updateFeed lays the stage out again, which repaints
  // the tile's Draft or Main label from c.source.
  cuePage(page) {
    const find = () => this.round?.contenders.find(c => c.project_id === page?.contender_id && c.project_id === page.project_id)
    const queued = find()
    if (!queued) return
    const draw = this.draws.get(queued.id)
    this.schedule(async () => {
      // Found again here: a payload applied while this page waited replaced the round.
      const c = find(), record = c && this.stage.cache.records.get(c.id)
      if (!record) return
      const stale = this.draws.get(c.id) !== draw
      const feeds = this.manifests.get(c.id)
      let changed = false, liveChanged = false
      for (const cue of page.cues || []) {
        if (cue.project_id !== c.project_id || cue.turn_id !== page.turn_id || !Number.isSafeInteger(cue.generation) || !Number.isSafeInteger(cue.seq)) continue
        const key = `${c.id}:${page.turn_id}:${cue.feed_id}`, cursor = this.cursors.get(key)
        if (cursor && (cue.generation < cursor.generation || cue.seq <= cursor.seq)) continue
        this.cursors.set(key, {generation: cue.generation, seq: cue.seq})
        if (this.applyLiveCue(c, cue)) liveChanged = true
        if (stale) continue
        const isRenderCue = ["part_completed", "part_failed", "render_completed", "render_failed"].includes(cue.kind)
        const isCopyCue = cue.kind === "copy"
        const isSceneTool = cue.kind === "tool_completed" && ["update_object", "remove_object", "copy_objects", "pin"].includes(cue.result?.tool)
        if (!isRenderCue && !isCopyCue && !isSceneTool) continue
        // Main moved under the draft on show: redraw it there, keep the draft.
        if (cue.feed_id === "main" && c.source !== "main") {
          if (page.manifests?.main) changed = true
          else if (applySceneDelta(feeds, "main", cue, page.manifests)) changed = true
          continue
        }
        // A page queued before the payload that lists a discard runs after it when
        // that payload left the tile alone. The list comes from disk, so a
        // refresh or a reconnect keeps it.
        if (cue.feed_id !== "main" && (!cue.feed_id.startsWith("draft:") || c.discarded?.includes(cue.feed_id.slice(6)))) continue
        // Snapshots replace a draft, including removed objects. A part-only cue
        // updates that draft's own rows, never the previously displayed overlay.
        const snapshot = page.manifests?.[cue.feed_id]
        if (snapshot) feeds.set(cue.feed_id, snapshot)
        else if (isRenderCue && cue.result?.id) {
          const draft = feeds.get(cue.feed_id) || {objects: []}
          feeds.set(cue.feed_id, withPart(draft, cue.result))
        } else if ((isCopyCue || isSceneTool) && applySceneDelta(feeds, cue.feed_id, cue, page.manifests)) {
          // Applied property patch, copy or removal directly without waiting for a render.
        } else if (cue.kind.startsWith("render_")) {
          // A render writes its manifest before this cue, so no snapshot means the
          // draft's scene doesn't read. The payload shows Main for it too.
          feeds.delete(cue.feed_id)
          c.source = "main"
          changed = true
          continue
        } else continue
        // The tile follows a feed only once it holds rows for it.
        c.source = cue.feed_id
        changed = true
      }
      if (changed) {
        this.sources.delete(c.id)
        if (page.manifests?.main) feeds.set("main", page.manifests.main)
        const main = feeds.get("main"), draft = feeds.get(c.source) || main
        const ids = new Set(draft.objects.map(o => o.id))
        const manifest = {...draft, objects: [...main.objects.filter(o => !ids.has(o.id)), ...draft.objects]}
        await this.stage.updateFeed(c.id, manifest)
        this.stage.requestRender()
      } else if (liveChanged) {
        this.paint?.()
      }
    })
  }

  applyLiveCue(contender, cue) {
    const id = contender.proposal_id || contender.id
    const current = () => {
      this.cueLive ||= new Map()
      const existing = this.cueLive.get(id) || {}
      this.cueLive.set(id, existing)
      return existing
    }
    if (cue.kind === "usage" && cue.result && typeof cue.result === "object") {
      const cost = cue.result.cost_usd ?? cue.result.total_cost_usd
      const tokens = cue.result.tokens
      if (!Number.isFinite(cost) && !Number.isFinite(tokens)) return false
      const entry = current()
      entry.stats = {...(entry.stats || {})}
      if (Number.isFinite(cost)) entry.stats.cost_usd = cost
      if (Number.isFinite(tokens)) entry.stats.tokens = tokens
      return true
    }
    if (cue.kind === "note" && cue.result && typeof cue.result === "object") {
      const text = typeof cue.result.text === "string" && cue.result.text.trim() ? cue.result.text.trim() : null
      const pic = Array.isArray(cue.result.pictures) && cue.result.pictures.length ? cue.result.pictures.at(-1) : null
      if (!text && !pic) return false
      const entry = current()
      if (text) entry.note = text
      if (pic) entry.picture = pic
      return true
    }
    if (cue.kind === "tool_started" || cue.kind === "phase") {
      const line = cueCaption(cue)
      if (!line) return false
      const entry = current()
      entry.line = line
      return true
    }
    if (cue.kind === "turn_failed") {
      const entry = current()
      entry.ended = {label: "Could not finish", reason: cue.result?.error || "The agent could not finish.", tone: "fail"}
      return true
    }
    if (cue.kind === "turn_stopped") {
      const entry = current()
      entry.ended = {label: "Stopped", reason: cue.result?.reason || "Stopped. Checking what changed.", tone: "warn"}
      return true
    }
    if (cue.kind === "turn_completed") {
      const entry = current()
      if (!entry.ended) entry.ended = {label: "Finished", reason: "Checking what changed", tone: "neutral"}
      return true
    }
    return false
  }

  bounds() {
    const css = getComputedStyle(document.documentElement), read = side => parseFloat(css.getPropertyValue(`--k-inset-${side}`)) || 0
    const left = read("left"), right = read("right"), top = Math.max(read("top"), this.bar.offsetTop + this.bar.offsetHeight)
    const view = this.stage.view, tools = view.ui?.bar
    const toolRect = tools?.parentElement?.classList.contains("cv-dock") ? tools.getBoundingClientRect() : null
    const rootRect = view.root.getBoundingClientRect()
    const pillRect = view.root.closest(".shell")?.querySelector("#talk-pill")?.getBoundingClientRect()
    const gap = parseFloat(css.getPropertyValue("--k-gap")) || 0
    const bottom = Math.max(read("bottom"), toolRect?.height ? rootRect.bottom - toolRect.top + gap : 0,
      pillRect?.height && pillRect.top >= rootRect.top + top ? rootRect.bottom - pillRect.top + gap : 0)
    // A full tile draws its label, its status, two reason lines and the action row.
    const line = captionLine(css.getPropertyValue("--k-caption-lh"), parseFloat(css.fontSize) || 16)
    this.tap = parseFloat(css.getPropertyValue("--k-tap")) || 0
    this.minTileHeight = fullTileHeight({line, tap: this.tap, gap})
    const area = {x: left, y: bottom, w: Math.max(1, this.stage.width - left - right), h: Math.max(1, this.stage.height - top - bottom)}
    return this.mixed?.active ? this.mixed.bounds(area) : area
  }

  rect(i, count, area) {
    if (this.mode !== "lead" || count === 1) return gridRect(i, count, area)
    // Thumbnails get a full tile's height where the stage has room, but never
    // more than 40% of it, so the focused tile is always the tallest.
    const thumbnailHeight = Math.min(area.h * .4, Math.max(area.h * .25, this.minTileHeight || 0))
    if (i === 0) return {x: area.x, y: area.y + thumbnailHeight, w: area.w, h: area.h - thumbnailHeight}
    return {x: area.x + (i - 1) * area.w / (count - 1), y: area.y, w: area.w / (count - 1), h: thumbnailHeight}
  }

  paint() {
    if (!this.round) return
    for (const id of ["grid", "lead"]) this.buttons[id].setAttribute("aria-pressed", String(this.mode === id))
    this.buttons.follow.setAttribute("aria-pressed", String(this.follow && !this.held))
    this.buttons.follow.textContent = this.held ? "Resume leader" : "Follow leader"
    this.buttons.diff.setAttribute("aria-pressed", String(!!this.onlyChanges))
    this.buttons.blink.setAttribute("aria-pressed", String(!!this.blink))
    const partner = this.round.contenders.find(c => c.id === this.blinkPartner)?.label || "Main"
    this.buttons.blink.replaceChildren("Blink", h("span", {class: "mc-blink-partner", text: ` with ${partner}`}))
    this.buttons.blink.disabled = this.blinkPartner === this.selected
    this.layoutHUD()
  }

  // `brief` lists the tiles that show fewer words: see the end of this function.
  layoutHUD(brief = new Set()) {
    if (!this.round) return
    // The rebuild replaces every button. Keyboard focus goes back to the same
    // button on the same tile, or to its Focus when that Take has closed.
    const active = document.activeElement
    const kept = this.hud.contains(active) ? {feed: active.closest(".mc-tile")?.dataset.feed, action: active.dataset.action} : null
    let refocus = null
    const fits = [], laid = [], clocks = []
    const clock = since => { const el = clockOf(since); clocks.push(el); return el }
    const short = new Map(shortNames(this.round.contenders).map((name, i) => [this.round.contenders[i].id, name]))
    this.hud.replaceChildren(...this.stage.visible.map((id, i) => {
      const view = this.stage.tileView(id)
      if (!view) return h("span")
      const c = this.round.contenders.find(c => c.id === id)
      const few = brief.has(id)
      const tile = h("div", {class: "mc-tile", "data-feed": id, "data-leader": String(this.leader === id), "data-reference": c ? null : ""})
      const {x, y, w, h: height} = view.rect
      // A contender's tile too narrow to set its reason beside Focus and Take is
      // drawn compact at any height, with the reason across the tile above them.
      // At full size its buttons would run past the tile's edges.
      const stacked = !!c && !reasonBeside({width: w, tap: this.tap})
      const compact = stacked || height < this.minTileHeight
      tile.dataset.compact = String(compact)
      if (stacked) tile.dataset.stacked = "true"
      if (few) tile.dataset.brief = "true"
      Object.assign(tile.style, {left: `${x}px`, bottom: `${y}px`, width: `${w}px`, height: `${height}px`})
      const text = tileText(c, {seed: view.seed, compact, mainLabel: this.round.main_label, live: c && this.liveFor(c)})
      // A name too long for the tile gives way to its short name (fitLines), and
      // Leading stays whole.
      const name = h("span", {class: "mc-name", text: text.label})
      const badge = text.badge
        ? h("span", {class: "mc-badge", "data-tone": text.badge.tone},
          text.badge.tone === "live" ? [h("i", {"aria-hidden": "true"}), text.badge.text] : [text.badge.text])
        : null
      const label = h("span", {class: "mc-label"}, [name, this.leader === id ? h("span", {class: "mc-lead", text: " · Leading"}) : null, badge])
      const statsBar = !compact && !few && c ? buildStatsBar(text, clock) : null
      const statusId = `mc-status-${id}`
      const inlineClock = text.since && !compact && !statsBar
      const status = h("span", {id: text.working ? statusId : null, class: "mc-status", "data-working": text.working ? "true" : null},
        inlineClock ? [h("span", {text: text.status}), clock(text.since)] : [text.status])
      // A contender's label stops at one line, a compact tile hides its status
      // and a brief one cuts its reason, so the title holds the whole text.
      if (compact || few) label.title = [label.textContent, text.status, few && text.reason].filter(Boolean).join("\n")
      else if (c) label.title = label.textContent
      status.hidden = compact || (few && !c)
      // A closed Take names this as its description, so a screen reader says why.
      // A part id may break after each "_", never inside a word.
      const reasonId = `mc-reason-${id}`
      const reason = text.reason ? h("span", {id: reasonId, class: "mc-reason"}, breakAfterUnderscores(text.reason)) : null
      // A compact working tile's reason is its activity, so its clock follows it.
      if (reason && text.since && compact) reason.append(" · ", clock(text.since))
      // A working contender's newest note sits beside its newest picture.
      const thumb = text.picture ? h("img", {class: "mc-thumb", src: text.picture, alt: "", loading: "lazy"}) : null
      const note = thumb ? h("div", {class: "mc-note"}, [thumb, reason]) : null
      const block = note || reason
      if (reason) reason.dataset.tone = text.tone
      if (block) block.hidden = few && !compact
      const words = h("div", {class: "mc-text"}, [label, status, block])
      tile.append(words)
      if (statsBar) tile.append(statsBar)
      let actions = null
      if (c) {
        const punch = textButton(this.mode === "lead" && i === 0 ? "In focus" : "Focus", {variant: "glass"})
        punch.dataset.action = "focus"
        punch.setAttribute("aria-label", `Focus ${c.label}`)
        punch.addEventListener("click", () => this.focusTile(id))
        const pick = textButton("Take", {variant: "glass"})
        pick.dataset.action = "take"
        pick.setAttribute("aria-label", `Take ${c.label}`)
        pick.disabled = !text.take
        if (kept?.feed === id) refocus = kept.action === "take" && !pick.disabled ? pick : punch
        // A working contender's Take is closed because it works, which its status says.
        if (text.working) pick.setAttribute("aria-describedby", compact && reason ? reasonId : statusId)
        else if (text.reason) pick.setAttribute("aria-describedby", reasonId)
        // The server renders this button on every Talk tab and checks the pick again.
        pick.addEventListener("click", () => document.getElementById(`multicam-take-${c.proposal_id}`)?.click())
        actions = h("div", {class: "mc-actions"}, [punch, pick])
        tile.append(actions)
      }
      // A contender's reason, or the Main tile's label, wraps into the lines left
      // above the buttons, or beside them down to the tile's edge on a compact
      // tile wide enough. A full tile's reason keeps two, a brief tile's one,
      // and a brief full tile fits its status in its reason's place.
      const last = (block?.hidden ? status : reason) || (c ? null : label)
      if (last) fits.push({tile, label, name, short: short.get(id), last, thumb, actions, beside: compact && !stacked, max: few ? 1 : reason && !compact ? 2 : Infinity})
      laid.push({id, view, tile, words: [label, status, block], actions, focus: this.mode === "lead" && i === 0, spare: !few && (!c || !!reason)})
      return tile
    }))
    refocus?.focus({preventScroll: true})
    for (const fit of fits) fitLines(fit)
    const cardClocks = document.getElementById?.("comparison-live-card")?.querySelectorAll?.(".mc-clock")
    this.tick(cardClocks ? [...clocks, ...cardClocks] : clocks)
    // A layout follows every resize, and a repaint every label change.
    this.edges()
    // Each tile draws its model in the room its words and buttons leave
    // (modelRoom). Where they would leave less than a third of the tile, the
    // tile is brief: one line under a contender's label says its outcome, its
    // status or, on a compact tile, the start of its reason, which leads with the
    // outcome. The whole reason stays in the label's title, Take's description
    // and the Focus view. The Main tile keeps its label to one line.
    const box = el => el.getBoundingClientRect()
    const rooms = laid.map(t => modelRoom(box(t.tile), t.words.filter(el => el && !el.hidden).map(box), t.actions && box(t.actions)))
    const crowded = laid.filter((t, k) => t.spare && !roomy(rooms[k], box(t.tile)))
    if (crowded.length) return this.layoutHUD(new Set([...brief, ...crowded.map(t => t.id)]))
    const frames = oneScale(laid.map((t, k) => ({group: t.focus && laid.length > 1 ? "focus" : "rest", room: rooms[k]})))
    laid.forEach((t, k) => t.view.frame(frames[k]))
    this.stage.requestRender()
  }

  destroy() {
    if (this.round) announce(false)
    this.epoch = (this.epoch || 0) + 1
    clearTimeout(this.frameTimer)
    clearInterval(this.ticker)
    this.mixed?.destroy()
    this.observer.disconnect(); this.resized.disconnect(); this.abort.abort()
    this.bar.remove(); this.hud.remove()
  }
}

// Applies property edits (color, transform, visibility), copies and removals
// directly onto `feeds` when a cue lands without a full render snapshot.
function applySceneDelta(feeds, feedId, cue, snapshots) {
  const result = cue.result || {}
  if (cue.kind === "tool_completed" && result.patch?.id) {
    const draft = feeds.get(feedId) || {objects: []}
    const existing = draft.objects.find(o => o.id === result.patch.id) ||
      feeds.get("main")?.objects?.find(o => o.id === result.patch.id)
    if (!existing) return false
    feeds.set(feedId, withPart(draft, {...existing, ...result.patch}))
    return true
  }
  if (cue.kind === "tool_completed" && Array.isArray(result.removed) && result.removed.length) {
    const removed = new Set(result.removed)
    const target = feeds.get(feedId)
    if (!target) return false
    const objects = target.objects.filter(o => !removed.has(o.id))
    if (objects.length === target.objects.length) return false
    feeds.set(feedId, {...target, objects})
    return true
  }
  if (cue.kind === "copy") {
    const from = !result.from || result.from === "main" ? "main" : `draft:${result.from}`
    const source = snapshots?.[from] || feeds.get(from)
    const ids = Array.isArray(result.copied) ? result.copied : (Array.isArray(cue.targets) ? cue.targets : [])
    const removed = new Set(Array.isArray(result.remove) ? result.remove : (Array.isArray(result.removed) ? result.removed : []))
    const asMap = result.as && typeof result.as === "object" ? result.as : {}
    let dst = feeds.get(feedId) || {objects: []}
    let moved = false
    if (source?.objects) {
      for (const id of ids) {
        const row = source.objects.find(o => o.id === id)
        if (!row) continue
        const dstId = typeof asMap[id] === "string" && asMap[id] ? asMap[id] : id
        dst = withPart(dst, {...row, id: dstId})
        moved = true
      }
    }
    if (removed.size) {
      const before = dst.objects.length
      dst = {...dst, objects: dst.objects.filter(o => !removed.has(o.id))}
      if (dst.objects.length !== before) moved = true
    }
    if (moved) feeds.set(feedId, dst)
    return moved
  }
  return false
}

function buildStatsBar(text, clock) {
  const stats = text.stats
  if (!stats) return null
  const left = [], right = []
  if (Number.isInteger(stats.changed) && stats.changed > 0) {
    left.push(h("span", {text: stats.changed === 1 ? "1 part changed" : `${stats.changed} parts changed`}))
  } else if (Number.isInteger(stats.parts) && stats.parts > 0 && !text.working) {
    left.push(h("span", {text: stats.parts === 1 ? "1 part" : `${stats.parts} parts`}))
  } else if (text.working) {
    left.push(h("span", {text: "Working"}))
  }
  if (stats.checks && typeof stats.checks === "object") {
    const {pass, warn, fail} = stats.checks
    const marks = []
    if (Number.isInteger(pass) && pass > 0) marks.push(h("span", {class: "mc-stat-pass", text: `✓ ${pass}`}))
    if (Number.isInteger(warn) && warn > 0) marks.push(h("span", {class: "mc-stat-warn", text: `⚠ ${warn}`}))
    if (Number.isInteger(fail) && fail > 0) marks.push(h("span", {class: "mc-stat-fail", text: `✕ ${fail}`}))
    if (marks.length) {
      if (left.length) left.push(h("span", {class: "mc-stat-sep", "aria-hidden": "true"}))
      left.push(...marks)
    }
  }
  if (Number.isFinite(stats.grams)) right.push(h("span", {text: `${Number(stats.grams).toFixed(1)} g`}))
  const since = text.working ? (text.since || stats.since) : null
  if (since) right.push(clock(since))
  else if (Number.isFinite(stats.elapsed_s)) right.push(h("span", {class: "mc-stat-time", text: formatDuration(stats.elapsed_s)}))
  if (Number.isFinite(stats.cost_usd)) right.push(h("span", {class: "mc-stat-cost", text: formatCost(stats.cost_usd)}))
  if (!left.length && !right.length) return null
  return h("div", {class: "mc-stats"}, [
    ...left,
    right.length ? h("span", {class: "mc-stats-right"}, right) : null,
  ])
}

const isEditable = el => !!(el && (
  ["INPUT", "TEXTAREA", "SELECT"].includes(el.tagName) ||
  el.isContentEditable ||
  el.closest?.("input, textarea, select, [contenteditable='true']")
))

const stopKey = e => { e.preventDefault?.(); e.stopImmediatePropagation?.() }

function fitLines({tile, label, name, short, last, thumb, actions, beside, max}) {
  const box = tile.getBoundingClientRect()
  if (!box.height) return
  const inset = label.getBoundingClientRect().top - box.top
  const end = (actions && !beside ? actions.getBoundingClientRect().top : box.bottom) - inset
  let below = 0
  for (let next = last.nextElementSibling; next; next = next.nextElementSibling) if (!next.hidden) below += next.getBoundingClientRect().height
  const lines = wholeLines(end - below - last.getBoundingClientRect().top, parseFloat(getComputedStyle(last).lineHeight), max)
  const squeezed = !lines && actions
  if (squeezed) tile.dataset.squeezed = "true"
  // A name squeezed beside the reason, or cut short in its own line, gives way
  // to the short name, which tells same-backend contenders apart.
  if (short && (squeezed || name.scrollWidth > name.clientWidth)) name.textContent = short
  last.style.setProperty("--mc-lines", String(Math.max(1, lines)))
  last.hidden = !lines && !actions
  // A picture two lines tall beside a note cut to one would run into the buttons.
  if (thumb) thumb.hidden = lines < 2
}

// A working contender's time, which Multicam.tick moves on each second.
const clockOf = since => h("span", {class: "mc-clock", "data-since": since, text: clockText(since)})

// A round on the stage holds a phone's Talk sheet at peek, as a canvas mode does
// (DESIGN.md 4.4), so the tiles get the height above it. A pause, the end of the
// round and a destroyed stage let it go. Off the page, as in the node tests, no
// one listens.
const announce = on => globalThis.dispatchEvent?.(new CustomEvent("clay:mode", {detail: {mode: "comparison", on}}))

const breakAfterUnderscores = text =>
  text.split("_").flatMap((piece, i, pieces) => i < pieces.length - 1 ? [`${piece}_`, h("wbr")] : [piece])

// Two columns from two tiles up. The last of three spans the bottom row, so the
// stage has no empty cell; it keeps the others' height, so models keep one scale.
export function gridRect(i, count, {x, y, w, h}) {
  const columns = count > 1 ? 2 : 1, rows = count > 2 ? 2 : 1
  const span = count % columns && i === count - 1 ? columns - i % columns : 1
  const left = Math.floor(i % columns * w / columns), right = Math.floor((i % columns + span) * w / columns)
  const bottom = Math.floor((rows - 1 - Math.floor(i / columns)) * h / rows), top = Math.floor((rows - Math.floor(i / columns)) * h / rows)
  return {x: x + left, y: y + bottom, w: right - left, h: top - bottom}
}
