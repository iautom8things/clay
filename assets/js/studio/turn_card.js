const labels = {
  render: "Build parts", draw_sheet: "Draw the design", check_fit: "Check fit",
  check_assembly: "Check assembly", printability: "Check printing", copy_objects: "Place parts",
  open_draft: "Open a draft", look: "Look at the design", show_user: "Show the design",
  add_object: "Add a part", new_part: "Add a part", update_object: "Change a part",
  set_params: "Change settings", scene: "Read the design", project_status: "Read the project",
  measure: "Measure the parts", show_image: "Show a picture", variants: "Draw options",
}
const label = tool => labels[tool] || "Work on the design"
const terminal = new Set(["turn_completed", "turn_stopped", "turn_failed"])

const settled = c => !c.awaitingTool && c.renderState === "closed"

// Eight visible chapters plus in-flight owners, never a second event journal.
// The cue journal bounds each turn to 4096 rows; settled owners are released.
export class TurnCard {
  constructor(project, turn) { Object.assign(this, {project, turn}); this.reset() }
  reset() { this.through = 0; this.chapters = []; this.active = []; this.renders = new Map(); this.count = 0; this.phase = null }
  page(page, visit = () => {}) {
    if (page.project_id !== this.project || page.turn_id !== this.turn) return false
    if (page.snapshot && page.from_seq === 1) this.reset()
    let changed = false
    const rows = [...page.cues, ...(page.chapter_cues || [])].sort((a, b) => a.seq - b.seq)
    for (const cue of rows) {
      if (cue.project_id !== this.project || cue.turn_id !== this.turn || cue.seq <= this.through) continue
      this.through = cue.seq
      if (cue.kind === "phase") { this.phase = cue.result?.phase; continue }
      let owner
      const tool = cue.result?.tool
      const pendingTool = () => {
        // An identified call can render more than once before it returns. Legacy
        // cues only borrow an unambiguous render tool that has not rendered yet.
        const candidates = this.active.filter(c => c.feed === cue.feed_id && c.awaitingTool &&
          (cue.tool_call_id ? c.call === cue.tool_call_id : !c.call && c.tool === "render" && c.renderState === "pending"))
        return candidates.length === 1 ? candidates[0] : null
      }
      const add = (name, state) => {
        const c = {seq: cue.seq, feed: cue.feed_id, call: cue.tool_call_id, tool: name, label: label(name), state, parts: 0, awaitingTool: false, renderState: "pending"}
        this.chapters.push(c)
        this.active.push(c)
        this.count++
        return c
      }
      // One generation watermark per feed survives chapter eviction. Closed renders
      // ignore late results; they cannot borrow a pending retry's chapter.
      const activeRender = () => {
        let render = this.renders.get(cue.feed_id)
        if (render && cue.generation <= render.generation) {
          return cue.generation === render.generation ? render.chapter : null
        }
        const chapter = pendingTool() || add("render", "running")
        render = {generation: cue.generation, chapter}
        this.renders.set(cue.feed_id, render)
        return chapter
      }
      const closeRender = chapter => {
        const render = this.renders.get(chapter.feed)
        if (render?.chapter === chapter) render.chapter = null
      }
      if (tool === "post_note") continue
      if (cue.kind === "tool_started") {
        owner = add(tool, "running")
        owner.awaitingTool = true
      } else if (["tool_completed", "tool_failed"].includes(cue.kind)) {
        const chapter = owner = this.active.find(c => c.feed === cue.feed_id && c.tool === tool && c.awaitingTool &&
          (cue.tool_call_id ? c.call === cue.tool_call_id : !c.call)) || add(tool, "running")
        chapter.awaitingTool = false
        chapter.renderState = "closed"
        closeRender(chapter)
        chapter.state = cue.kind === "tool_failed" || chapter.state === "failed" ? "failed" : "done"
        if (cue.result?.error) chapter.error = cue.result.error
      } else if (cue.kind === "render_started") {
        const chapter = owner = activeRender()
        if (!chapter) continue
        chapter.renderState = "running"
      } else if (cue.kind === "part_completed") {
        const chapter = owner = activeRender()
        if (!chapter) continue
        chapter.renderState = "running"
        chapter.parts++
      } else if (["render_failed", "part_failed"].includes(cue.kind)) {
        const chapter = owner = activeRender()
        if (!chapter) continue
        chapter.renderState = cue.kind === "render_failed" ? "closed" : "running"
        chapter.state = "failed"
        if (cue.kind === "render_failed") closeRender(chapter)
        if (cue.result?.error) chapter.error = cue.result.error || "Part could not build"
      } else if (cue.kind === "render_completed") {
        const chapter = owner = activeRender()
        if (chapter) {
          chapter.renderState = "closed"
          closeRender(chapter)
          if (!chapter.awaitingTool && chapter.state !== "failed") chapter.state = "done"
        }
      } else if (terminal.has(cue.kind)) {
        for (const c of this.active) {
          c.awaitingTool = false
          c.renderState = "closed"
          closeRender(c)
          if (c.state === "running") c.state = cue.kind === "turn_completed" ? "done" : cue.kind === "turn_failed" ? "failed" : "stopped"
        }
      } else {
        // Older sheet/check producers can publish just after tool completion.
        // Without call identity, the latest chapter and any in-flight owners
        // must agree before its material can be attributed.
        const candidates = cue.tool_call_id
          ? [...new Set([...this.chapters, ...this.active])].filter(c => c.feed === cue.feed_id && c.call === cue.tool_call_id)
          : [...new Set([...this.active.filter(c => c.feed === cue.feed_id),
            this.chapters.findLast(c => c.feed === cue.feed_id)].filter(Boolean))]
        visit(cue, candidates.length === 1 ? candidates[0] : null)
        continue
      }
      // Consumers share the same call/generation owner, including the final render cue.
      visit(cue, owner)
      // A hidden in-flight attempt keeps its owner and can rejoin the summary.
      this.chapters = [...new Set([...this.chapters, ...this.active])].sort((a, b) => a.seq - b.seq)
      while (this.chapters.length > 8) {
        let oldest = this.chapters.findIndex(c => settled(c) && c.state === "done")
        if (oldest < 0) oldest = this.chapters.findIndex(c => settled(c) && c.state === "failed")
        if (oldest < 0) oldest = this.chapters.findIndex(settled)
        // More than eight concurrent attempts keep their owners offscreen.
        this.chapters.splice(oldest < 0 ? this.chapters.length - 1 : oldest, 1)
      }
      this.active = this.active.filter(c => !settled(c))
      changed = true
    }
    return changed
  }
  render(el) {
    if (!this.count) return
    const nodes = this.chapters.map(c => {
      const chip = el.ownerDocument.createElement("span")
      chip.className = "kc-turn-chapter"
      chip.dataset.state = c.state
      chip.dataset.feed = c.feed
      chip.title = c.error || c.feed
      // A finished step is just its name. The reason for a failure stays in the tooltip and in Talk.
      const state = {running: " …", done: "", failed: " · Failed", stopped: " · Stopped"}[c.state]
      chip.textContent = `${c.label}${c.parts ? ` · ${c.parts} ${c.parts === 1 ? "part" : "parts"}` : ""}${state}`
      return chip
    })
    el.replaceChildren(...nodes)
    el.dataset.count = this.count
    el.setAttribute("aria-label", `Turn summary · ${this.count} steps`)
  }
}

const fmtCallElapsed = (startedAt, endedAt, nowMs = Date.now()) => {
  if (!Number.isFinite(startedAt)) return ""
  const end = Number.isFinite(endedAt) ? endedAt : nowMs
  const secs = Math.max(0, Math.floor((end - startedAt) / 1000))
  return secs < 60 ? `${secs} s` : `${Math.floor(secs / 60)}:${String(secs % 60).padStart(2, "0")}`
}

export const turnCardHook = {
  mounted() {
    this.card = new TurnCard(this.el.dataset.project, this.el.dataset.cueTurn)
    this.liveCalls = []
    this.handleEvent("turn:activity", activity => {
      if (activity.id !== this.el.closest("article").id.replace(/^card-/, "")) return
      this.activity = activity
      if (Array.isArray(activity.calls)) this.liveCalls = activity.calls
      this.renderActivity()
      this.renderLiveCalls()
    })
    this.handleEvent("studio:cues", page => {
      if (this.card.page(page)) { this.card.render(this.el); this.renderActivity() }
    })
    this.callTick = setInterval(() => {
      if (this.el.dataset.working === "true" && this.liveCalls.some(c => c.state === "running")) {
        this.renderLiveCalls()
      }
    }, 1000)
    this.pushEvent("studio_resume", {})
  },
  destroyed() {
    clearInterval(this.callTick)
  },
  renderLiveCalls() {
    if (this.el.dataset.working !== "true" || !this.liveCalls.length) return
    const article = this.el.closest("article")
    const stepsEl = article?.querySelector(".kc-turn .k-steps")
    if (!stepsEl) return
    const doc = this.el.ownerDocument
    const extra = stepsEl.querySelector(".k-steps-extra")
    for (const row of stepsEl.querySelectorAll("[data-live-call]")) row.remove()
    // Replace server-rendered placeholder steps while live concurrent calls stream in.
    for (const row of stepsEl.querySelectorAll(".k-step:not([data-live-call])")) row.hidden = true
    const nowMs = Date.now()
    for (const call of this.liveCalls) {
      const state = call.state === "running" ? "now" : (call.state === "failed" ? "failed" : "done")
      const row = doc.createElement("div")
      row.className = "k-step"
      row.dataset.state = state
      row.dataset.callId = call.id || ""
      row.dataset.liveCall = "true"
      const glyph = doc.createElement("span")
      if (state === "now") {
        glyph.className = "k-ring k-ring-sm k-ring-spin"
        glyph.setAttribute("aria-hidden", "true")
      } else {
        glyph.className = "k-glyph"
        glyph.setAttribute("aria-hidden", "true")
        glyph.textContent = state === "failed" ? "✕" : "✓"
      }
      const body = doc.createElement("span")
      body.className = "min-w-0 flex-1 k-step-body"
      const toolBadge = doc.createElement("span")
      toolBadge.className = "k-step-tool"
      toolBadge.title = call.id || ""
      toolBadge.textContent = call.tool || "tool"
      body.append(toolBadge)
      if (call.target) {
        const preview = doc.createElement("span")
        preview.className = "k-step-preview"
        preview.textContent = call.target
        body.append(preview)
      }
      if (call.error) {
        const err = doc.createElement("span")
        err.className = "k-step-preview"
        err.textContent = call.error
        body.append(err)
      }
      const meta = doc.createElement("span")
      meta.className = "k-step-t"
      const elapsed = fmtCallElapsed(call.started_at, call.ended_at, nowMs)
      meta.textContent = state === "failed" ? (elapsed ? `${elapsed} · Failed` : "Failed") : elapsed
      row.append(glyph, body, meta)
      if (extra) stepsEl.insertBefore(row, extra)
      else stepsEl.append(row)
    }
  },
  renderActivity() {
    this.el.querySelector("[data-turn-phase]")?.remove()
    const article = this.el.closest("article")
    if (!article || !this.activity || this.el.dataset.working !== "true") return
    // Update the single activity header in place instead of rendering a duplicate status line.
    const what = article.querySelector(".kc-turn .k-activity-what")
    if (what && this.activity.label) what.textContent = this.activity.label
    const detailText = this.activity.detail?.[0] || ""
    const textWrap = article.querySelector(".kc-turn .k-activity-text")
    if (textWrap) {
      let detailRow = textWrap.querySelector(".k-activity-detail")
      if (detailText && detailText !== this.activity.label) {
        if (!detailRow) {
          detailRow = this.el.ownerDocument.createElement("span")
          detailRow.className = "k-activity-detail"
          const span = this.el.ownerDocument.createElement("span")
          span.className = "k-activity-detail-text"
          detailRow.append(span)
          textWrap.append(detailRow)
        }
        const span = detailRow.querySelector(".k-activity-detail-text")
        if (span) span.textContent = detailText
      } else if (detailRow && !detailRow.querySelector(".k-activity-detail-t")) {
        detailRow.remove()
      }
    }
    const existingHelp = article.querySelector("[id$='thinking-help']")
    const liveHelp = article.querySelector("[data-turn-thinking-help]")
    if (this.activity.long && !existingHelp) {
      if (!liveHelp) {
        const help = this.el.ownerDocument.createElement("p")
        help.dataset.turnThinkingHelp = ""
        help.className = "kc-footnote"
        help.setAttribute("role", "status")
        help.textContent = "Big designs can take several minutes to think through. Stop starts the thinking over."
        const turnEl = article.querySelector(".kc-turn")
        if (turnEl) turnEl.append(help)
      }
    } else {
      liveHelp?.remove()
    }
  },
  updated() {
    if (this.card.count) { this.renderActivity(); this.renderLiveCalls(); return }
    const summaries = JSON.parse(this.el.dataset.summary || "[]")
    this.el.replaceChildren(...summaries.map(step => {
      const chip = this.el.ownerDocument.createElement("span")
      chip.className = "kc-turn-chapter"
      chip.textContent = step.state === "now" ? step.now : step.done
      return chip
    }))
    this.renderActivity()
    this.renderLiveCalls()
  },
}
