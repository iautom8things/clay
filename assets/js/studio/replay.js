import {Sheets} from "./sheets.js"
import {TurnCard} from "./turn_card.js"
import {ChapterDetail} from "./chapter_detail.js"

// Replay replaces only the local drawing. Live arrivals retain their renderer and URLs.
export class Replay {
  constructor(hook) {
    this.hook = hook
    this.viewer = hook.viewer
    this.cards = new Map()
    this.targets = new Map()
    this.checkIdentity = hook.director.replay?.scopeIdentity
    if (this.checkIdentity) hook.director.replay.scopeIdentity = () => this.active
      ? {project_id: this.project, turn_id: this.turn, feed_id: this.historicalFeed}
      : this.checkIdentity()
    this.epoch = 0
    this.queue = Promise.resolve()
    // Keep ingesting live sheets, but let only the historical renderer present them.
    this.refreshSheets = hook.sheets.refresh.bind(hook.sheets)
    hook.sheets.refresh = () => this.active ? this.hideSheets() : this.refreshSheets()
    this.detail = new ChapterDetail()
    this.abort = new AbortController()
    const options = {signal: this.abort.signal}
    const chapter = event => event.target.closest?.("[data-replay-turn]")
    document.addEventListener("click", event => {
      const el = chapter(event)
      if (el) this.open(el.dataset.replayTurn, Number(el.dataset.replaySeq), el.dataset.feed)
    }, options)
    document.addEventListener("keydown", event => {
      const el = chapter(event)
      if (el && ["Enter", " "].includes(event.key)) { event.preventDefault(); el.click() }
    }, options)
    for (const name of ["pointerover", "focusin"]) document.addEventListener(name, event => {
      const el = chapter(event)
      if (el && !el.contains(event.relatedTarget)) this.highlight(el)
    }, options)
    for (const name of ["pointerout", "focusout"]) document.addEventListener(name, event => {
      const el = chapter(event)
      if (el && !el.contains(event.relatedTarget)) this.clearHighlight()
    }, options)
    document.addEventListener("toggle", event => {
      if (event.target.id === "talk-replays" && event.target.open) this.index(event.target)
    }, {...options, capture: true})
    document.addEventListener("clay:place-picked", () => this.back(), options)
    const sheet = document.getElementById("project-sheet")
    this.observer = new MutationObserver(records => {
      if (!sheet && records.every(r => this.hook.el?.contains(r.target))) return
      this.adapt()
    })
    this.observer.observe(sheet || document.body, {subtree: true, childList: true})
    this.mount()
  }
  get project() { return this.hook.director.state.project_id || this.hook.el.dataset.project }
  async json(url, signal) {
    const response = await fetch(url, {credentials: "same-origin", cache: "no-store", signal})
    if (!response.ok) throw new Error("Replay is no longer kept. Pictures, notes and saved versions are still available in Talk.")
    return response.json()
  }
  base(turn) { return `/reels/${encodeURIComponent(this.project)}/${encodeURIComponent(turn)}` }
  page(page) {
    if (page.project_id !== this.project) return
    let card = this.cards.get(page.turn_id)
    if (!card) { card = new TurnCard(this.project, page.turn_id); this.cards.set(page.turn_id, card) }
    card.page(page, (cue, chapter) => {
      if (chapter && cue.result?.h && cue.targets?.length) this.targets.set(`${card.turn}:${chapter.seq}`, {
        generation: cue.generation, feed: cue.feed_id,
        objects: cue.targets.map(t => ({id: typeof t === "string" ? t : t.id, h: cue.result.h})),
      })
    })
    const kept = new Set([...this.cards.values()].flatMap(c => c.chapters.map(step => `${c.turn}:${step.seq}`)))
    for (const key of this.targets.keys()) if (!kept.has(key)) this.targets.delete(key)
    while (this.cards.size > 20) this.cards.delete(this.cards.keys().next().value)
    this.adapt()
    if (this.active && this.ready) this.status.textContent = "Replay · New work stays live"
  }
  adapt() {
    if (!this.project || this.hook.el.dataset.chatOnly === "true") return
    for (const row of document.querySelectorAll("[data-cue-turn]")) {
      const chapters = this.cards.get(row.dataset.cueTurn)?.chapters
      row.querySelectorAll(".kc-turn-chapter").forEach((el, index) => {
        el.setAttribute("role", "button")
        el.tabIndex = 0
        el.dataset.replayTurn = row.dataset.cueTurn
        if (chapters?.[index]) {
          el.dataset.replaySeq = chapters[index].seq
          el.dataset.feed = chapters[index].feed
        }
      })
    }
  }
  async index(el) {
    const list = el.querySelector("[data-replay-index]")
    if (!list || this.hook.el.dataset.chatOnly === "true") return
    list.textContent = "Loading recorded turns…"
    try {
      const {turns} = await this.json(`/reels/${encodeURIComponent(this.project)}`, this.abort.signal)
      if (this.destroyed || !list.isConnected) return
      list.replaceChildren(...turns.map(turn => {
        const button = document.createElement("button")
        button.type = "button"
        button.className = "k-btn k-btn-plain"
        button.dataset.replayTurn = turn.turn_id
        // The reel stamps its times in microseconds.
        const when = new Date((turn.started ?? turn.accessed) / 1000).toLocaleString(undefined, {dateStyle: "medium", timeStyle: "short"})
        button.textContent = turn.truncated ? `${when} · Partly kept` : when
        return button
      }))
      if (!turns.length) list.textContent = "No recorded turns. Older pictures and notes remain on their turn cards."
    } catch (error) { if (!this.destroyed) list.textContent = error.message }
  }
  async journal(turn, signal) {
    const cues = []
    let after = 0
    for (;;) {
      const page = await this.json(`${this.base(turn)}?after=${after}`, signal)
      cues.push(...page.cues)
      if (page.cues.length < 64) return cues
      if (!(page.through_seq > after) || cues.length > 4096) throw new Error("This recording is incomplete.")
      after = page.through_seq
    }
  }
  async open(turn, seq, feed) {
    if (this.hook.el.dataset.chatOnly === "true") return
    this.request?.abort()
    const controller = this.request = new AbortController(), epoch = ++this.epoch
    if (!this.active) {
      this.liveDrawing ||= this.currentDrawing()
      this.liveReadOnly = this.viewer.readOnly
      this.liveVisible = [...this.viewer.stage.visible]
    }
    this.active = true
    this.ready = false
    this.viewer.setReadOnly(true)
    this.hook.director.hold()
    this.hook.director.replay?.clear()
    this.hideSheets()
    this.pill.hidden = false
    this.status.textContent = "Loading replay…"
    try {
      const cues = await this.journal(turn, controller.signal)
      if (epoch !== this.epoch) return
      const card = new TurnCard(this.project, turn)
      this.owners = new Map()
      card.page({project_id: this.project, turn_id: turn, cues}, (cue, chapter) => {
        if (chapter) this.owners.set(cue.seq, chapter.seq)
      })
      this.cards.set(turn, card)
      this.adapt()
      this.turn = turn
      this.cues = cues
      this.steps = card.chapters
      this.step = Math.max(0, this.steps.findIndex(c => c.seq === seq))
      this.slider.max = Math.max(0, this.steps.length - 1)
      await this.seek(Number.isFinite(seq) ? seq : this.steps[0]?.seq || cues.at(-1)?.seq, feed || this.steps[this.step]?.feed, epoch)
    } catch (error) { this.failure(error, epoch) }
  }
  async seek(seq, feed, epoch = ++this.epoch) {
    this.clearHighlight()
    this.replaySheets?.destroy()
    this.replaySheets = null
    this.viewer.sheets = this.hook.sheets
    this.hook.director.replay?.clear()
    this.historicalFeed = feed
    this.viewer.setReadOnly(true)
    this.playhead = seq
    this.ready = false
    this.slider.value = this.step
    this.status.textContent = "Loading recorded step…"
    // Keep the preceding scene, then apply only this chapter's results, even if
    // another call starts before those results arrive.
    const material = this.cues.filter(c => (!feed || c.feed_id === feed) &&
      (c.seq <= seq || this.owners.get(c.seq) === seq))
    const rows = material.filter(c => c.objects?.length)
    const sheet = material.findLast(c => c.kind === "sheet" && c.result?.sheet)
    try {
      const last = rows.at(-1)
      if (!last && !sheet) throw new Error("No geometry was kept for this step. Its pictures and notes remain in Talk.")
      const generation = last?.generation
      const matching = rows.filter(c => c.generation === generation && c.feed_id === last?.feed_id)
      const objects = new Map()
      for (const row of matching) {
        const frame = await this.json(`${this.base(this.turn)}/${row.seq}`, this.request.signal)
        if (["render_started", "render_completed"].includes(row.kind)) objects.clear()
        for (const object of frame.objects) objects.set(object.id, object)
      }
      if (epoch !== this.epoch) return
      await this.draw({version: 1, objects: [...objects.values()], collisions: [], negatives: []}, epoch)
      if (epoch !== this.epoch || this.destroyed) return
      if (sheet) {
        const sheets = this.replaySheets = new Sheets(this.viewer)
        sheets.update({project_id: this.project, turn_id: this.turn, feed_id: feed, running: true})
        await sheets.cues({project_id: this.project, turn_id: this.turn, cues: [sheet]})
        if (sheets.link) sheets.link.id = "studio-replay-drawing"
      }
      if (epoch !== this.epoch || this.destroyed) return
      // The stage now shows the recorded feed, so the replay is scoped to it, not to the live feed.
      const check = material.findLast(c => c.kind === "check" && c.seq >= seq && c.result?.replay_url && c.result.state === "measured")
      if (check) await this.hook.director.replay?.load(
        {project: this.project, feed: check.feed_id, url: check.result.replay_url, h: check.result.h},
        {quiet: true, scope: {project_id: this.project, feed_id: check.feed_id}})
      if (epoch !== this.epoch || this.destroyed) return
      this.viewer.fit?.()
      this.ready = true
      this.status.textContent = `Replay · ${this.steps[this.step]?.label || "Recorded step"}`
    } catch (error) { this.failure(error, epoch) }
  }
  failure(error, epoch) {
    if (error.name === "AbortError" || epoch !== this.epoch || this.destroyed) return
    this.status.textContent = error.message
  }
  draw(manifest, epoch) {
    return this.drawDrawing({manifest}, epoch)
  }
  drawDrawing(drawing, epoch) {
    this.queue = this.queue.catch(() => {}).then(async () => {
      if (epoch !== this.epoch || this.destroyed) return
      await this.viewer.stage.showFeeds(["main"])
      if (epoch !== this.epoch || this.destroyed) return
      await this.renderDrawing(drawing)
      this.viewer.objects?.arrivals?.clear()
      this.viewer.requestRender?.()
      if (this.viewer.state.error) throw new Error("This replay geometry is unavailable. Back to live returns to the current design.")
    })
    return this.queue
  }
  hideSheets() {
    for (const record of this.hook.sheets.records.values()) if (record.group) record.group.visible = false
    for (const record of this.hook.sheets.records.values()) if (record.pane) record.pane.hidden = true
    if (this.hook.sheets.link) this.hook.sheets.link.hidden = true
  }
  live(manifest) {
    return this.liveDrawingUpdate({manifest})
  }
  currentDrawing() {
    return this.viewer.manifest ? {manifest: this.viewer.manifest} : {
      legacy: {modelUrl: this.viewer.legacy?.model, refUrl: this.viewer.legacy?.ref},
    }
  }
  legacy(fallback) { return this.liveDrawingUpdate({legacy: {...fallback}}) }
  liveURL(kind, url) {
    const drawing = this.liveDrawing || this.currentDrawing()
    if (drawing.manifest) {
      if (kind === "modelUrl") return Promise.resolve()
      const objects = drawing.manifest.objects.filter(o => o.id !== "reference")
      if (url) objects.push({id: "reference", name: "Reference", role: "reference", url, visible: true})
      return this.live({...drawing.manifest, objects})
    }
    return this.legacy({...drawing.legacy, [kind]: url || null})
  }
  renderDrawing(drawing) {
    return drawing.manifest ? this.viewer.setScene(drawing.manifest) : this.viewer.setLegacy(drawing.legacy)
  }
  liveDrawingUpdate(drawing) {
    this.liveDrawing = drawing
    if (!this.active) {
      const epoch = this.epoch
      this.queue = this.queue.catch(() => {}).then(() => {
        if (!this.destroyed && !this.active && epoch === this.epoch) return this.renderDrawing(drawing)
      })
      return this.queue
    }
    if (this.ready) this.status.textContent = "Replay · New work stays live"
    return Promise.resolve()
  }
  async back() {
    if (!this.active) return
    this.request?.abort()
    this.replaySheets?.destroy()
    this.replaySheets = null
    this.viewer.sheets = this.hook.sheets
    this.hook.director.replay?.clear()
    const epoch = ++this.epoch
    this.clearHighlight()
    try {
      let latest, sheets
      do {
        latest = this.liveDrawing
        sheets = this.hook.sheets.queue
        await this.drawDrawing(latest, epoch)
        await sheets
      } while (epoch === this.epoch && !this.destroyed && (latest !== this.liveDrawing || sheets !== this.hook.sheets.queue))
    } catch (error) { this.failure(error, epoch); return }
    if (epoch !== this.epoch || this.destroyed) return
    if (this.liveVisible?.some(id => id !== "main")) await this.viewer.stage.showFeeds(this.liveVisible)
    if (epoch !== this.epoch || this.destroyed) return
    this.active = false
    this.viewer.setReadOnly(this.liveReadOnly)

    this.hook.sheets.refresh()
    this.pill.hidden = true
    this.playhead = null
    this.cues = this.steps = this.owners = null
  }
  highlight(el) {
    this.clearHighlight()
    const card = this.cards.get(el.dataset.replayTurn), chapter = card?.chapters.find(c => c.seq === Number(el.dataset.replaySeq))
    if (!chapter || chapter.feed !== this.hook.director.state.feed_id || this.viewer.state.loading) return
    const cue = this.targets.get(`${card.turn}:${chapter.seq}`)
    if (!cue || this.active || cue.feed !== chapter.feed) return
    const target = cue.objects.find(t => {
      const row = this.viewer.manifest?.objects?.find(o => o.id === t.id)
      return row && row.h === t.h && !row.ghost
    })
    if (target) { this.hover = {id: target.id, previous: this.viewer.state.selected}; this.viewer.select(target.id, {silent: true}) }
  }
  clearHighlight() {
    if (this.hover && this.viewer.state.selected === this.hover.id) this.viewer.select(this.hover.previous, {silent: true})
    this.hover = null
  }
  mount() {
    const pill = this.pill = document.createElement("div")
    pill.id = "studio-replay"
    pill.className = "studio-replay glass-strong"
    pill.hidden = true
    const status = this.status = document.createElement("span")
    status.setAttribute("role", "status")
    const slider = this.slider = document.createElement("input")
    slider.id = "studio-replay-seek"
    slider.type = "range"; slider.min = 0; slider.max = 0; slider.step = 1
    slider.setAttribute("aria-label", "Replay chapter")
    slider.addEventListener("input", () => { this.step = Number(slider.value); const c = this.steps[this.step]; if (c) this.seek(c.seq, c.feed) })
    slider.addEventListener("keydown", event => { event.stopPropagation(); if (event.key === "Escape") { event.preventDefault(); this.back() } })
    const back = document.createElement("button")
    back.id = "studio-replay-live"; back.type = "button"; back.className = "k-btn k-btn-plain"; back.textContent = "Back to live"
    back.addEventListener("click", () => this.back())
    pill.append(status, slider, back)
    const dock = this.hook.el.querySelector?.(".cv-dock")
    if (dock) dock.prepend(pill)
    else this.hook.el.append(pill)
  }
  destroy() {
    this.destroyed = true; this.epoch++; this.request?.abort(); this.abort.abort()
    this.observer.disconnect(); this.detail.destroy(); this.clearHighlight(); this.pill.remove()
    this.replaySheets?.destroy()
    this.hook.sheets.refresh = this.refreshSheets
    if (this.checkIdentity) this.hook.director.replay.scopeIdentity = this.checkIdentity
    this.cards.clear(); this.targets.clear()
  }
}
