import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {Multicam, gridRect} from "../js/studio/multicam.js"

const manifest = (...ids) => ({objects: ids.map(id => ({id, h: id}))})
const cue = (feed, seq, result, kind = "part_completed") =>
  ({project_id: "fork", turn_id: "turn", feed_id: feed, kind, generation: 1, seq, result})
// A cue page as ClayWeb.Project.Live.Cues pushes it: its cues, and a snapshot of
// each feed they moved (Compare.cue_manifests/2). `page` sends one cue.
const pageOf = (cues, snapshots) => ({contender_id: "fork", project_id: "fork", turn_id: "turn", manifests: snapshots, cues})
const page = (feed, seq, result, snapshots, kind) => pageOf([cue(feed, seq, result, kind)], snapshots)

function rig() {
  const contender = {id: "tile", project_id: "fork", source: "draft:a"}
  const record = {manifest: manifest("base", "only-a", "removed")}
  const m = Object.assign(Object.create(Multicam.prototype), {
    round: {contenders: [contender]}, cursors: new Map(), sources: new Map(), draws: new Map(), queue: Promise.resolve(),
    manifests: new Map([["tile", new Map([["main", manifest("base")], ["draft:a", manifest("only-a", "removed")]])]]),
    stage: {cache: {records: new Map([["tile", record]])},
      updateFeed: async (_, next) => { record.manifest = next }, requestRender() {}},
  })
  const show = async next => {
    m.cuePage(next)
    await m.queue
    return record.manifest.objects.map(o => o.id)
  }
  const deliver = (...args) => show(page(...args))
  const deliverPage = (cues, snapshots) => show(pageOf(cues, snapshots))
  return {m, contender, record, deliver, deliverPage}
}

// A tile fed by real payloads through update(), starting on its contender's Main.
// Like Stage, registering a feed is synchronous, an update loads meshes first
// and then lays the stage out, and a layout repaints the tile HUD. hold() keeps
// those loads waiting, so later events queue behind them. `drawn` lists every
// draw in order.
function live() {
  globalThis.document ||= {createElement: () => ({setAttribute() {}, append() {}})}
  const records = new Map(), errors = [], drawn = []
  let gate = null
  const show = next => drawn.push(next.objects.map(o => o.id))
  const m = Object.assign(Object.create(Multicam.prototype), {
    cursors: new Map(), queue: Promise.resolve(), now: () => 0, mode: "grid", paint() {}, present() {},
    bar: {}, hud: {replaceChildren() {}, contains: () => false}, fallback: {}, partner: {replaceChildren() {}}, views: {dataset: {}},
    error: {set textContent(text) { errors.push(text) }},
    stage: {cache: {records, evict: () => true}, seedTile() {}, layout() { m.layoutHUD() }, requestRender() {}, tileView() {}, showFeeds: async () => {},
      registerFeed: (id, next) => { records.set(id, {}); show(next) },
      updateFeed: async (_, next) => { await gate; show(next); m.stage.layout() }},
  })
  const payload = (fields = {}) => ({id: "round", contenders: [{
    id: "tile", project_id: "fork", label: "A", state: "running", discarded: [],
    source: "main", manifest: manifest("base"), feeds: {main: manifest("base")}, ...fields,
  }]})
  const settled = async () => { await m.queue; assert.deepEqual(errors, []); return drawn.at(-1) }
  const update = fields => { m.update(payload(fields)); return settled() }
  const deliver = (...args) => { m.cuePage(page(...args)); return settled() }
  const hold = () => {
    let open
    gate = new Promise(resolve => { open = resolve })
    return () => { gate = null; open() }
  }
  return {m, payload, update, deliver, settled, hold, drawn, source: () => m.round.contenders[0].source}
}

// Just enough DOM for the tile HUD: what h() and textButton() call, focus, and a
// way to find a node again. Text appended as a string becomes a text node. A node
// is laid out at `rects[its first class]`, [top, height, left, width] in px (left
// and width 0 when left out), or has no layout.
function fakeDocument(rects = {}, widths = {}) {
  const doc = {activeElement: null, createElement: tag => new Node(tag)}
  class Node {
    constructor(tag) {
      Object.assign(this, {tagName: tag.toUpperCase(), children: [], attributes: new Map(), dataset: {}, hidden: false, disabled: false, own: "", parentNode: null})
      this.style = {setProperty: (name, value) => { this.style[name] = String(value) }, removeProperty: name => { delete this.style[name] }}
    }
    set className(value) { this.setAttribute("class", value) }
    get classList() { return (this.getAttribute("class") || "").split(" ") }
    set textContent(text) { this.own = String(text); this.children = [] }
    get textContent() { return this.own + this.children.map(c => c.textContent).join("") }
    setAttribute(name, value) {
      this.attributes.set(name, String(value))
      if (name.startsWith("data-")) this.dataset[name.slice(5).replace(/-(\w)/g, (_, c) => c.toUpperCase())] = String(value)
    }
    getAttribute(name) { return this.attributes.get(name) ?? null }
    hasAttribute(name) { return this.attributes.has(name) }
    removeAttribute(name) { this.attributes.delete(name) }
    append(...nodes) {
      for (const n of nodes) {
        const child = typeof n === "string" ? {textContent: n} : n
        child.parentNode = this
        this.children.push(child)
      }
    }
    replaceChildren(...nodes) {
      for (const child of this.children) child.parentNode = null
      this.children = []
      this.append(...nodes)
    }
    get nextElementSibling() {
      const siblings = this.parentNode?.children.filter(n => n instanceof Node) || []
      return siblings[siblings.indexOf(this) + 1] || null
    }
    contains(node) {
      for (let n = node; n; n = n.parentNode) if (n === this) return true
      return false
    }
    closest(selector) {
      for (let n = this; n; n = n.parentNode) if (n.classList.includes(selector.slice(1))) return n
      return null
    }
    focus() { doc.activeElement = this }
    getBoundingClientRect() {
      const [top, height, left = 0, width = 0] = rects[this.classList[0]] || [0, 0]
      return {top, height, bottom: top + height, left, width, right: left + width}
    }
    // [scrollWidth, clientWidth] by class: a scrollWidth past clientWidth is cut.
    get scrollWidth() { return (widths[this.classList[0]] || [0, 0])[0] }
    get clientWidth() { return (widths[this.classList[0]] || [0, 0])[1] }
    addEventListener(type, listener) { (this.listeners ||= {})[type] = listener }
    insertAdjacentHTML() {}
    find(test) {
      if (test(this)) return this
      for (const child of this.children) { const found = child instanceof Node && child.find(test); if (found) return found }
      return null
    }
  }
  return doc
}

// Gives a Multicam the tile HUD on a fake DOM. Every visible feed draws a
// `width` x `height` tile; `seeds` lists the tiles still starting from Main.
// `rects` lays the tile's parts out for fitLines, with lines `line` px tall.
// `frames` holds the room each tile's camera last framed (View.frame).
function withHud(m, {width = 195, height = 300, minTileHeight = 144, seeds = [], rects, line = 13, widths} = {}) {
  globalThis.document = fakeDocument(rects, widths)
  globalThis.getComputedStyle = () => ({lineHeight: `${line}px`})
  Object.assign(m, {hud: document.createElement("div"), minTileHeight, tap: 44, leader: null, mode: m.mode || "grid"})
  const frames = new Map()
  m.stage.tileView = id => ({rect: {x: 0, y: 0, w: width, h: height}, seed: seeds.includes(id), frame: room => frames.set(id, room)})
  const tile = feed => m.hud.find(n => n.getAttribute?.("data-feed") === feed)
  const part = (feed, cls) => tile(feed)?.find(n => n.getAttribute("class")?.split(" ").includes(cls))
  return {tile, part, frames}
}

const working = {label: "Working", reason: "Take opens when it finishes", take: false, tone: "neutral"}

// A page with draft a's render waits behind a slow Main load, as it can on a real stage.
function queueDraftA({m, hold}) {
  const release = hold()
  m.cuePage(page("main", 1, null, {main: manifest("base")}, "render_completed"))
  m.cuePage(page("draft:a", 2, {id: "only-a"}, {main: manifest("base"), "draft:a": manifest("only-a")}))
  return release
}
const drewA = drawn => drawn.some(ids => ids.includes("only-a"))

// @tag spec: "agents.proposals_multicam.shared_camera"
// @tag spec: "agents.proposals_multicam.review"
test("draft switches overlay only that draft on contender Main and replace removed rows", async () => {
  const {deliver, contender} = rig()
  assert.deepEqual(await deliver("draft:b", 1, {id: "only-b"}, {
    main: manifest("base"), "draft:b": manifest("only-b", "existing-b"),
  }), ["base", "only-b", "existing-b"])
  assert.equal(contender.source, "draft:b")
  assert.deepEqual(await deliver("draft:a", 2, {id: "only-a"}, {
    main: manifest("base"), "draft:a": manifest("only-a"),
  }), ["base", "only-a"])
  assert.deepEqual(await deliver("draft:b", 3, null, {
    main: manifest("base"), "draft:b": manifest(),
  }, "render_completed"), ["base"])
})

test("part-only cues keep draft rows separate and replace a part in place", async () => {
  const {deliver} = rig()
  assert.deepEqual(await deliver("draft:b", 1, {id: "only-b"}), ["base", "only-b"])
  assert.deepEqual(await deliver("draft:b", 2, {id: "another-b"}), ["base", "only-b", "another-b"])
  assert.deepEqual(await deliver("draft:a", 3, {id: "only-a"}), ["base", "only-a", "removed"])
})

// @tag spec: "agents.proposals_multicam.copy_checks"
test("a Main cue under a tile's draft redraws Main and keeps the draft on show", async () => {
  const {deliver, contender} = rig()
  assert.deepEqual(await deliver("main", 1, null, {main: manifest("base", "copied")}, "render_completed"),
    ["base", "copied", "only-a", "removed"])
  assert.equal(contender.source, "draft:a")
  // A Main part cue carries Main's snapshot, as every page Compare.cue_manifests/2 builds does.
  assert.deepEqual(await deliver("main", 2, {id: "lid"}, {main: manifest("base", "copied", "lid")}),
    ["base", "copied", "lid", "only-a", "removed"])
  assert.equal(contender.source, "draft:a")
})

// Both feeds moved inside one delivery window, so one page holds a cue and a
// snapshot for each. Cues come in seq order, and either feed can move first.
// @tag spec: "agents.proposals_multicam.copy_checks"
// @tag spec: "agents.proposals_multicam.tile_source"
test("a page with a draft cue and a Main cue draws the new draft over the new Main", async () => {
  const snapshots = {main: manifest("base", "lid"), "draft:a": manifest("only-a")}
  for (const feeds of [["draft:a", "main"], ["main", "draft:a"]]) {
    const {deliverPage, contender} = rig()
    const cues = feeds.map((feed, i) => cue(feed, i + 1, {id: feed === "main" ? "lid" : "only-a"}))
    assert.deepEqual(await deliverPage(cues, snapshots), ["base", "lid", "only-a"], feeds.join(" first, then "))
    assert.equal(contender.source, "draft:a")
  }
})

// @tag spec: "agents.proposals_multicam.copy_checks"
// @tag spec: "agents.proposals_multicam.tile_source"
test("a discard payload redraws Main on a tile a cue page moved onto the draft", async () => {
  const {update, deliver, source} = live()
  assert.deepEqual(await update(), ["base"])
  assert.deepEqual(await deliver("draft:a", 1, {id: "only-a"}, {main: manifest("base"), "draft:a": manifest("only-a")}),
    ["base", "only-a"])
  // The server reads the same Main it sent first. Only `discarded` is new.
  assert.deepEqual(await update({discarded: ["a"]}), ["base"])
  // Cues the contender recorded before the discard arrive late, with no snapshot.
  assert.deepEqual(await deliver("draft:a", 2, {id: "only-a"}, {main: manifest("base")}), ["base"])
  assert.deepEqual(await deliver("draft:a", 3, null, {main: manifest("base")}, "render_completed"), ["base"])
  assert.equal(source(), "main")
  assert.deepEqual(await deliver("main", 4, null, {main: manifest("base", "next")}, "render_completed"), ["base", "next"])
})

// @tag spec: "agents.proposals_multicam.tile_source"
test("a draft cue queued before a discard stays undrawn after the round refreshes", async () => {
  const live_ = live(), {m, update, settled, source} = live_
  await update()
  const release = queueDraftA(live_)
  m.update(live_.payload({discarded: ["a"]}))
  // A turn end reloads the cards. The server reads the discard from disk again.
  m.update(live_.payload({discarded: ["a"], state: "done"}))
  release()
  assert.deepEqual(await settled(), ["base"])
  assert.equal(drewA(live_.drawn), false)
  assert.equal(source(), "main")
})

// @tag spec: "agents.proposals_multicam.tile_source"
test("a draft cue queued before two discards stays undrawn after the second", async () => {
  const live_ = live(), {m, settled} = live_
  await live_.update()
  const release = queueDraftA(live_)
  m.update(live_.payload({discarded: ["a"]}))
  m.update(live_.payload({discarded: ["a", "b"]}))
  release()
  assert.deepEqual(await settled(), ["base"])
  assert.equal(drewA(live_.drawn), false)
})

// @tag spec: "agents.proposals_multicam.tile_source"
test("a draft cue queued before the socket dropped stays undrawn after a remount", async () => {
  const live_ = live(), {m, settled} = live_
  await live_.update()
  const release = queueDraftA(live_)
  // The discard happened while the socket was down. The remounted page reads the disk.
  m.update(live_.payload({discarded: ["a"], state: "done"}))
  release()
  assert.deepEqual(await settled(), ["base"])
  assert.equal(drewA(live_.drawn), false)
})

// @tag spec: "agents.proposals_multicam.tile_source"
test("a payload draw a discard payload replaced never runs", async () => {
  const live_ = live(), {m, settled, hold} = live_
  await live_.update()
  const release = hold()
  m.cuePage(page("main", 1, null, {main: manifest("base")}, "render_completed"))
  // A turn end read draft a. Its draw waits behind the Main load.
  m.update(live_.payload({state: "done", source: "draft:a", manifest: manifest("base", "only-a"),
    feeds: {main: manifest("base"), "draft:a": manifest("only-a")}}))
  m.update(live_.payload({state: "done", discarded: ["a"]}))
  release()
  assert.deepEqual(await settled(), ["base"])
  assert.equal(drewA(live_.drawn), false)
})

// @tag spec: "agents.proposals_multicam.tile_source"
test("a page queued before a payload yields to it", async () => {
  const live_ = live(), {m, settled, deliver, source} = live_
  await live_.update()
  const release = queueDraftA(live_)
  // This payload read the disk after the page did: draft b rendered last.
  m.update(live_.payload({source: "draft:b", manifest: manifest("base", "only-b"),
    feeds: {main: manifest("base"), "draft:b": manifest("only-b")}}))
  release()
  assert.deepEqual(await settled(), ["base", "only-b"])
  assert.equal(drewA(live_.drawn), false)
  assert.equal(source(), "draft:b")
  assert.deepEqual(await deliver("main", 3, null, {main: manifest("base", "next")}, "render_completed"),
    ["base", "next", "only-b"])
})

// A reconnect, or a cue gap, subscribes again with no cursor, so delivery
// replays the turn from its first cue with snapshots read at replay time.
// @tag spec: "agents.proposals_multicam.tile_source"
test("a page a payload replaced stays applied when a reconnect replays the turn", async () => {
  const live_ = live(), {m, update, deliver, settled, source} = live_
  await update()
  const release = queueDraftA(live_)
  m.update(live_.payload({source: "draft:a", manifest: manifest("base", "only-a"),
    feeds: {main: manifest("base"), "draft:a": manifest("only-a")}}))
  release()
  assert.deepEqual(await settled(), ["base", "only-a"])
  assert.deepEqual(await deliver("draft:b", 3, {id: "only-b"}, {main: manifest("base"), "draft:b": manifest("only-b")}),
    ["base", "only-b"])

  const now = {main: manifest("base"), "draft:a": manifest("only-a"), "draft:b": manifest("only-b")}
  m.update(live_.payload({source: "draft:b", manifest: manifest("base", "only-b"),
    feeds: {main: manifest("base"), "draft:b": manifest("only-b")}}))
  m.cuePage(pageOf([cue("main", 1, null, "render_completed"), cue("draft:a", 2, {id: "only-a"}),
    cue("draft:b", 3, {id: "only-b"})], now))
  assert.deepEqual(await settled(), ["base", "only-b"])
  assert.equal(source(), "draft:b")
})

// Scene.read failing sends render_failed with no manifest. A render_completed
// whose scene broke before delivery, as a reconnect replay reads it, has none
// either. Each result is the shape Assembly sends with that kind.
// @tag spec: "agents.proposals_multicam.tile_source"
test("a render cue for a draft whose scene stopped reading shows Main", async () => {
  const results = {render_failed: {error: "This draft won't load"}, render_completed: {version: 2, errors: {}, settled: true}}
  for (const [kind, result] of Object.entries(results)) {
    const {update, deliver, source} = live()
    await update()
    const rows = [{id: "base", h: "b1"}, {id: "only-b", h: "only-b"}]
    assert.deepEqual(await deliver("draft:b", 1, rows[0], {main: manifest("base"), "draft:b": {objects: rows}}),
      ["base", "only-b"], kind)
    assert.equal(source(), "draft:b", kind)
    assert.deepEqual(await deliver("draft:b", 2, result, {main: manifest("base")}, kind), ["base"], kind)
    assert.equal(source(), "main", kind)
    assert.deepEqual(await deliver("main", 3, null, {main: manifest("base", "next")}, "render_completed"), ["base", "next"], kind)
    // Its last rows are gone: a part-only cue for it draws that row over Main alone.
    assert.deepEqual(await deliver("draft:b", 4, {id: "fresh"}, {}), ["base", "next", "fresh"], kind)
  }
})

// @tag spec: "agents.proposals_multicam.shared_camera"
test("a cue for a draft the tile holds no rows for leaves the next Main cue drawable", async () => {
  const {update, deliver, source} = live()
  await update()
  assert.deepEqual(await deliver("draft:x", 1, null, {main: manifest("base")}, "render_failed"), ["base"])
  assert.equal(source(), "main")
  assert.deepEqual(await deliver("main", 2, null, {main: manifest("base", "next")}, "render_completed"), ["base", "next"])
})

// @tag spec: "agents.proposals_multicam.shared_camera"
test("a cue page that waits behind a payload moves the round's own contender", async () => {
  const {m, payload, update, deliver, settled, source} = live()
  await update()
  m.cuePage(page("draft:a", 1, {id: "only-a"}, {main: manifest("base"), "draft:a": manifest("only-a")}))
  m.update(payload({state: "done"}))
  assert.deepEqual(await settled(), ["base", "only-a"])
  assert.equal(source(), "draft:a")
  assert.deepEqual(await deliver("main", 2, null, {main: manifest("base", "copied")}, "render_completed"),
    ["base", "copied", "only-a"])
})

// @tag spec: "agents.proposals_multicam.tile_source"
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a cue page that moves a tile repaints its Draft or Main label", async () => {
  const {m, update, deliver} = live()
  await update({outcome: working})
  const {part} = withHud(m)
  m.layoutHUD()
  assert.equal(part("tile", "mc-status").textContent, "Main · Working")
  await deliver("draft:a", 1, {id: "only-a"}, {main: manifest("base"), "draft:a": manifest("only-a")})
  assert.equal(part("tile", "mc-status").textContent, "Draft · Working")
  await deliver("draft:a", 2, {error: "This draft won't load"}, {main: manifest("base")}, "render_failed")
  assert.equal(part("tile", "mc-status").textContent, "Main · Working")
  // A Main cue under the tile moves nothing, so the label stays.
  await deliver("main", 3, null, {main: manifest("base", "next")}, "render_completed")
  assert.equal(part("tile", "mc-status").textContent, "Main · Working")
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a closed Take names its tile's reason, and a tile with no reason names none", async () => {
  const {m, update} = live()
  const closed = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  await update({label: "Antigravity", outcome: closed})
  const {tile, part} = withHud(m)
  m.layoutHUD()
  const take = tile("tile").find(n => n.getAttribute("aria-label") === "Take Antigravity")
  assert.equal(take.disabled, true)
  const described = tile("tile").find(n => n.getAttribute("id") === take.getAttribute("aria-describedby"))
  assert.equal(described, part("tile", "mc-reason"))
  assert.equal(described.textContent, closed.reason)
  assert.equal(tile("main").find(n => n.hasAttribute("aria-describedby")), null)

  // A tile still starting from Main shows no reason, so its Take has no description.
  withHud(m, {seeds: ["tile"]})
  m.layoutHUD()
  const seeded = m.hud.find(n => n.getAttribute?.("aria-label") === "Take Antigravity")
  assert.equal(seeded.hasAttribute("aria-describedby"), false)
})

// The reason column beside Focus and Take is 67 to 83 px wide on a 360 to 390 px
// phone, narrower than "battery_compartment". A <wbr> after each "_" gives a part
// id its break points; textContent, and so the Take's description, stay the same.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile's reason breaks a part id after its underscores, never inside a word", async () => {
  const {m, update} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and battery_compartment since this comparison started", take: false, tone: "warn"}
  await update({outcome: collides})
  const {part} = withHud(m, {height: 85})
  m.layoutHUD()
  const reason = part("tile", "mc-reason")
  assert.equal(reason.children.map(n => n.tagName === "WBR" ? "|" : n.textContent).join(""),
    "Collides with Main · Main changed bell_|50_|bottom and battery_|compartment since this comparison started")
  assert.equal(reason.textContent, `Collides with Main · ${collides.reason}`)
  // The tiles let the pointer through to the canvas, so a title would never show.
  assert.equal(reason.hasAttribute("title"), false)
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a compact tile keeps its words in one column and the Main tile's label wraps", async () => {
  const {m, update} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  await update({label: "Antigravity · Gemini 4", outcome: collides})
  m.round.main_label = "Main now, changed since this comparison started"
  const {tile, part} = withHud(m, {height: 85})
  m.layoutHUD()
  const words = part("tile", "mc-text")
  assert.deepEqual(words.children.map(n => n.getAttribute("class")), ["mc-label", "mc-status", "mc-reason"])
  assert.equal(tile("tile").dataset.compact, "true")
  assert.equal(part("tile", "mc-status").hidden, true)
  assert.match(part("tile", "mc-reason").textContent, /^Collides with Main · Main changed bell_50_bottom and 9 more/)
  assert.equal(tile("tile").hasAttribute("data-reference"), false)
  assert.equal(tile("main").hasAttribute("data-reference"), true)
  assert.equal(part("main", "mc-label").textContent, "Main now, changed since this comparison started")
})

// Lead on a phone with two contenders and Talk collapsed draws 195 x 150 px
// thumbnails: full tiles. Wrapped to two or three lines, a long label and its
// " · Leading" would take the reason's lines, so a contender's label stays on
// one line on every tile and its title keeps the whole text. The Main label
// wraps instead.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a full tile keeps a contender's long label to one line and names it in full", async () => {
  const {m, update} = live()
  await update({label: "Antigravity · Gemini 3.1 Pro · High", outcome: working})
  const {tile, part} = withHud(m, {width: 195, height: 150})
  m.leader = "tile"
  m.layoutHUD()
  assert.equal(tile("tile").dataset.compact, "false")
  assert.equal(part("tile", "mc-label").title, "Antigravity · Gemini 3.1 Pro · High · Leading")
  assert.equal(part("main", "mc-label").title, undefined)
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  assert.match(css, /^\.mc-tile:not\(\[data-reference\]\) \.mc-label \{ display: flex; white-space: nowrap; \}$/m)
})

// The name span comes first and " · Leading" keeps its width after it. A
// name cut on its own line takes its short name (see the next test), and a
// squeezed tile shows no Leading (see "a squeezed tile names a same-backend
// contender by what tells it apart").
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a leading contender's label holds its name and then Leading", async () => {
  const {m, update} = live()
  await update({label: "Antigravity · Gemini 4 Argon · High", outcome: working})
  const {part} = withHud(m, {width: 195, height: 85})
  m.leader = "tile"
  m.layoutHUD()
  assert.deepEqual(part("tile", "mc-label").children.map(n => [n.getAttribute("class"), n.textContent]),
    [["mc-name", "Antigravity · Gemini 4 Argon · High"], ["mc-lead", " · Leading"]])
  m.leader = null
  m.layoutHUD()
  assert.deepEqual(part("tile", "mc-label").children.map(n => n.getAttribute("class")), ["mc-name"])
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  assert.match(css, /^\.mc-name \{ min-width: 0; overflow: hidden; text-overflow: ellipsis; \}$/m)
  assert.match(css, /^\.mc-lead \{ flex: none; white-space: pre; \}$/m)
})

// Two contenders on one backend whose labels differ late: on a tile with a
// line left for the reason, a name cut short gives way to what tells them
// apart, and Leading stays after it. A name that fits stays whole.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a cut name gives way to the short name that tells same-backend contenders apart", async () => {
  const {m, payload, settled} = live()
  const [first] = payload({label: "Claude · Opus 5.5 · High", outcome: working}).contenders
  m.update({id: "round", contenders: [first, {...first, id: "other", project_id: "other", label: "Claude · Opus 5.5 · Max"}]})
  await settled()
  const cut = {"mc-name": [180, 90]}
  const {part} = withHud(m, {width: 130, height: 150, rects: compactRects(150), widths: cut})
  m.leader = "other"
  m.layoutHUD()
  assert.equal(part("tile", "mc-name").textContent, "High")
  assert.equal(part("other", "mc-name").textContent, "Max")
  assert.equal(part("other", "mc-lead").textContent, " · Leading")
  withHud(m, {width: 130, height: 150, rects: compactRects(150), widths: {"mc-name": [90, 90]}})
  m.layoutHUD()
  assert.equal(m.hud.find(n => n.getAttribute?.("class") === "mc-name").textContent, "Claude · Opus 5.5 · High")
})

// A 390 px phone stage above the resting Talk sheet is about 165 px tall. Lead
// gives the focused contender more of it than each thumbnail, at any height.
// @tag spec: "agents.proposals_multicam.shared_camera"
test("Lead gives the focused tile more height than its thumbnails on a short stage", () => {
  const m = Object.assign(Object.create(Multicam.prototype), {mode: "lead", minTileHeight: 144})
  for (const h of [120, 165, 250, 288, 400, 700]) {
    const area = {x: 0, y: 0, w: 390, h}
    const focus = m.rect(0, 3, area), thumb = m.rect(1, 3, area)
    assert.ok(focus.h > thumb.h, `${h} px: ${focus.h} over ${thumb.h}`)
    assert.equal(focus.h + thumb.h, h)
    assert.equal(thumb.h, Math.min(h * .4, Math.max(h * .25, 144)), `${h} px`)
  }
})

// Two contenders and Main left the bottom-right quarter of a 2 x 2 grid blank
// (perf/01-round-open-1440.png). The last tile spans the bottom row at the
// others' height, so every model keeps one scale.
// @tag spec: "agents.proposals_multicam.start"
test("Grid's last tile of three spans the bottom row, so the stage has no empty cell", () => {
  const area = {x: 10, y: 20, w: 1024, h: 690}
  const rects = [0, 1, 2].map(i => gridRect(i, 3, area))
  assert.deepEqual(rects, [{x: 10, y: 365, w: 512, h: 345}, {x: 522, y: 365, w: 512, h: 345}, {x: 10, y: 20, w: 1024, h: 345}])
  // Two and four tiles fill their cells as before.
  assert.deepEqual([0, 1].map(i => gridRect(i, 2, area).w), [512, 512])
  assert.deepEqual([0, 1, 2, 3].map(i => gridRect(i, 4, area).w), [512, 512, 512, 512])
  assert.deepEqual(gridRect(0, 1, area), area)
})

// Lead on a 390 px phone with three contenders draws 130 px thumbnails, 150 px
// tall with Talk collapsed. Beside Focus and Take the reason would get a 23 px
// column, and full-size buttons would run past the tile's edges.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a contender's tile too narrow for a reason column is marked compact and stacked at any height", async () => {
  const {m, update} = live()
  const ready = {label: "Ready", reason: "2 parts are ready to take", take: true, tone: "pass"}
  await update({outcome: ready})
  for (const [width, height, compact, stacked] of [[130, 85, "true", "true"], [175, 85, "true", "true"],
    [176, 85, "true", undefined], [195, 85, "true", undefined], [130, 150, "true", "true"], [130, 300, "true", "true"],
    [195, 150, "false", undefined]]) {
    const {tile} = withHud(m, {width, height})
    m.layoutHUD()
    assert.equal(tile("tile").dataset.compact, compact, `${width} x ${height} px`)
    assert.equal(tile("tile").dataset.stacked, stacked, `${width} x ${height} px`)
    // The Main tile has no buttons to set words beside.
    assert.equal(tile("main").dataset.stacked, undefined, `${width} x ${height} px`)
  }
})

// What the browser lays out, in px from the tile's top, on a 390 px phone. A
// compact tile's text starts 4 px in at 13 px a line, so its reason starts at 17;
// a full tile's starts 12 px in at 16 px a line. Focus and Take are 44 px tall.
const compactRects = height => ({"mc-tile": [0, height], "mc-label": [4, 13], "mc-reason": [17, 13], "mc-actions": [height - 48, 44]})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile's reason stops at the last whole line that clears its buttons", async () => {
  const {m, update} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  await update({outcome: collides})
  const fit = options => {
    const {tile, part} = withHud(m, options)
    m.layoutHUD()
    const reason = part("tile", "mc-reason")
    return {lines: reason.style["--mc-lines"], hidden: reason.hidden, squeezed: tile("tile").dataset.squeezed}
  }
  // Grid's 195 x 85 tile: the reason runs beside the buttons to 4 px above the edge.
  assert.deepEqual(fit({width: 195, height: 85, rects: compactRects(85)}), {lines: "4", hidden: false, squeezed: undefined})
  // A 130 x 85 Lead thumbnail: one line between the label and the buttons.
  assert.deepEqual(fit({width: 130, height: 85, rects: compactRects(85)}), {lines: "1", hidden: false, squeezed: undefined})
  // A full tile keeps two lines, however much room is left.
  const full = {"mc-tile": [0, 300], "mc-label": [12, 16], "mc-status": [28, 16], "mc-reason": [44, 16], "mc-actions": [244, 44]}
  assert.deepEqual(fit({width: 195, height: 300, rects: full, line: 16}), {lines: "2", hidden: false, squeezed: undefined})
})

// Under 82 px a 130 px thumbnail has no whole line between its label and its
// buttons. A closed Take still shows why, on the label's line after the
// contender's name: Focus and Take name it only to a screen reader.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a stacked tile with no line left for its reason sets it beside the contender's name", async () => {
  const {m, update} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  await update({label: "Antigravity · Gemini 3 Pro", outcome: collides})
  for (const height of [62, 79, 81]) {
    const {tile, part} = withHud(m, {width: 130, height, rects: compactRects(height)})
    m.layoutHUD()
    assert.equal(tile("tile").dataset.squeezed, "true", `${height} px`)
    assert.equal(part("tile", "mc-reason").hidden, false, `${height} px`)
    assert.equal(part("tile", "mc-reason").style["--mc-lines"], "1", `${height} px`)
  }
  // The label keeps up to half the line, the reason the rest, and Focus and
  // Take drop below them.
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  assert.doesNotMatch(css, /\[data-squeezed=true\] \.mc-label \{[^}]*display: none/)
  assert.match(css, /^\.mc-tile\[data-squeezed=true\] \{ grid-template-columns: fit-content\(50%\) minmax\(0, 1fr\); \}$/m)
  assert.match(css, /^\.mc-tile\[data-squeezed=true\] \.mc-label \{ grid-area: 1 \/ 1; \}$/m)
  assert.match(css, /^\.mc-tile\[data-squeezed=true\] \.mc-reason \{ grid-area: 1 \/ 2;/m)
  assert.match(css, /^\.mc-tile\[data-squeezed=true\] \.mc-actions \{ grid-area: 3 \/ 1 \/ auto \/ -1;/m)
  // The Main tile has no buttons: on a tile too short for a line its label hides.
  const {tile, part} = withHud(m, {width: 130, height: 16, rects: {"mc-tile": [0, 16], "mc-label": [4, 13]}})
  m.layoutHUD()
  assert.equal(part("main", "mc-label").hidden, true)
  assert.equal(tile("main").dataset.squeezed, undefined)
})

// Two contenders on one backend: a squeezed tile names each by what tells it
// apart, since only the start of its label fits. Its title and its buttons'
// labels keep the whole label. The short name gets the label's half of the
// line to itself: on a 130 px thumbnail that is 61 px, and a visible
// " · Leading" would leave the leader's name 8 px. The leader's ring marks it,
// and a screen reader still hears Leading.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a squeezed tile names a same-backend contender by what tells it apart", async () => {
  const {m, payload, settled} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  const [first] = payload({label: "Codex · GPT-6.1 Sol · Medium", outcome: collides}).contenders
  m.update({id: "round", contenders: [first, {...first, id: "other", project_id: "other", label: "Codex · GPT-6.1 Terra · Medium"}]})
  await settled()
  const {tile, part} = withHud(m, {width: 130, height: 62, rects: compactRects(62)})
  m.leader = "other"
  m.layoutHUD()
  for (const [id, name, label] of [["tile", "Sol", "Codex · GPT-6.1 Sol · Medium"], ["other", "Terra", "Codex · GPT-6.1 Terra · Medium · Leading"]]) {
    assert.equal(tile(id).dataset.squeezed, "true")
    assert.equal(part(id, "mc-name").textContent, name)
    assert.match(part(id, "mc-label").title, new RegExp(`^${label}\n`))
  }
  assert.equal(part("other", "mc-lead").textContent, " · Leading")
  for (const [id, label] of [["tile", "Codex · GPT-6.1 Sol · Medium"], ["other", "Codex · GPT-6.1 Terra · Medium"]])
    assert.equal(tile(id).find(n => n.dataset?.action === "take").getAttribute("aria-label"), `Take ${label}`)
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  assert.match(css, /^\.mc-tile\[data-squeezed=true\] \.mc-lead \{ position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset\(50%\); \}$/m)
  m.leader = null
  // A tile with a line left for its reason keeps the whole label.
  withHud(m, {width: 130, height: 150, rects: compactRects(150)})
  m.layoutHUD()
  assert.equal(m.hud.find(n => n.getAttribute?.("class") === "mc-name").textContent, "Codex · GPT-6.1 Sol · Medium")
})

// A Lead thumbnail at peek on a 390 px phone is a 195 x 144 full tile. Its
// label, status and two reason lines run to 76 px and Focus and Take start at
// 96, so the model had 20 px above the buttons and was drawn under the words.
const crowdedRects = {"mc-tile": [0, 144, 0, 195], "mc-label": [12, 16, 12, 171], "mc-status": [28, 16, 12, 120],
  "mc-reason": [44, 32, 12, 171], "mc-actions": [96, 44, 81, 110]}

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a full tile whose words would crowd its model drops its reason and frames the model below its status", async () => {
  const {m, update} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  await update({label: "Antigravity · Gemini 4 Argon · High", outcome: collides})
  const cut = {"mc-name": [180, 90]}
  const {tile, part, frames} = withHud(m, {width: 195, height: 144, rects: crowdedRects, line: 16, widths: cut})
  m.layoutHUD()
  assert.equal(tile("tile").dataset.brief, "true")
  assert.equal(part("tile", "mc-reason").hidden, true)
  assert.equal(part("tile", "mc-status").hidden, false)
  // A name cut short still gives way to the short name.
  assert.equal(part("tile", "mc-name").textContent, "Antigravity")
  // The reason stays in the label's title and in Take's description.
  assert.equal(part("tile", "mc-label").title, `Antigravity · Gemini 4 Argon · High\nMain · Collides with Main\n${collides.reason}`)
  const take = tile("tile").find(n => n.dataset?.action === "take")
  assert.equal(take.getAttribute("aria-describedby"), part("tile", "mc-reason").getAttribute("id"))
  // The model gets the band under the status, 52 px of the tile's 144. The Main
  // tile beside it keeps its words and frames its model at the same scale,
  // centred in the 100 px its words leave.
  assert.deepEqual(frames.get("tile"), {x: 0, y: 44, w: 195, h: 52})
  assert.equal(tile("main").dataset.brief, undefined)
  assert.deepEqual(frames.get("main"), {x: 0, y: 68, w: 195, h: 52})
  // In Lead the focused tile keeps its own scale.
  m.mode = "lead"
  m.layoutHUD()
  assert.deepEqual(frames.get("main"), {x: 0, y: 44, w: 195, h: 100})
})

// Talk at medium leaves a phone's Grid 195 x 84 compact tiles. The reason ran
// four lines down beside Focus and Take, to 69 px, and the model had a 15 px
// strip. A brief compact tile keeps the reason's first line, which leads with
// the outcome, and the model gets the 103 x 54 px beside the buttons.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a compact tile whose words would crowd its model keeps one line of its reason", async () => {
  const {m, update} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  await update({label: "Antigravity", outcome: collides})
  const rects = {"mc-tile": [0, 84, 0, 195], "mc-label": [4, 13, 4, 187], "mc-reason": [17, 52, 4, 99], "mc-actions": [36, 44, 103, 88]}
  const {tile, part, frames} = withHud(m, {width: 195, height: 84, rects})
  m.layoutHUD()
  assert.equal(tile("tile").dataset.brief, "true")
  assert.equal(part("tile", "mc-reason").hidden, false)
  assert.equal(part("tile", "mc-reason").style["--mc-lines"], "1")
  assert.match(part("tile", "mc-label").title, new RegExp(`\n${collides.label} · ${collides.reason}$`))
  // The fake layout keeps the reason 52 px tall, so the room is what four lines leave.
  assert.deepEqual(frames.get("tile"), {x: 0, y: 69, w: 103, h: 15})
})

// A 390 px phone's Grid tile at peek, 195 x 229, keeps its reason: the model
// gets the 105 px between the words and Focus and Take.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile with room for its model keeps its reason and frames the model between the words and the buttons", async () => {
  const {m, update} = live()
  const collides = {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started", take: false, tone: "warn"}
  await update({label: "Antigravity", outcome: collides})
  const rects = {...crowdedRects, "mc-tile": [0, 229, 0, 195], "mc-actions": [181, 44, 81, 110]}
  const {tile, part, frames} = withHud(m, {width: 195, height: 229, rects, line: 16})
  m.layoutHUD()
  assert.equal(tile("tile").dataset.brief, undefined)
  assert.equal(part("tile", "mc-reason").hidden, false)
  assert.deepEqual(frames.get("tile"), {x: 0, y: 76, w: 195, h: 105})
})

// Talk at medium leaves a 67 px Lead thumbnail. Main's label wraps to three
// lines there and would cover its model, so it keeps one line and names the
// rest in its title. A tile with nothing left to drop stays as it is.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("the Main tile keeps its label to one line where it would crowd its model", async () => {
  const {m, update} = live()
  await update({outcome: working})
  m.round.main_label = "Main now, changed since this comparison started"
  const rects = {"mc-tile": [0, 62, 0, 195], "mc-label": [4, 39, 4, 187], "mc-reason": [17, 13, 4, 99], "mc-actions": [14, 44, 103, 88]}
  const {tile, part, frames} = withHud(m, {width: 195, height: 62, rects})
  m.layoutHUD()
  assert.equal(tile("main").dataset.brief, "true")
  assert.equal(part("main", "mc-label").style["--mc-lines"], "1")
  assert.match(part("main", "mc-label").title, /^Main now, changed since this comparison started\n/)
  assert.equal(part("main", "mc-status").hidden, true)
  assert.equal(frames.has("main"), true)
})

// What a Multicam holds of the person's view: mode, follow, held, single,
// focus, blink, its partner and Changes only.
const view = m => [m.mode, m.follow, m.held, m.single, m.selected, m.blink, m.blinkPartner, m.onlyChanges]

// Opening a card or Print pauses the stage, so the payload goes null. Back to
// live comparison brings the same round back in the view the person left.
// @tag spec: "agents.proposals_multicam.shared_camera"
test("a paused round comes back in the view the person left, and a new round starts in Grid", async () => {
  const {m, payload, settled, drawn} = live()
  const [first] = payload().contenders
  const round = {id: "round", contenders: [first, {...first, id: "other", project_id: "other", label: "B"}]}
  m.update(round)
  await settled()
  Object.assign(m, {mode: "lead", follow: false, held: true, single: true, selected: "other", blink: true, blinkPartner: "tile", onlyChanges: true})
  m.update(null)
  await settled()
  const before = drawn.length
  m.update(structuredClone(round))
  await settled()
  assert.deepEqual(view(m), ["lead", false, true, true, "other", true, "tile", true])
  assert.equal(drawn.length - before, 2, "both feeds load again")
  m.update(null)
  await settled()
  m.update({...structuredClone(round), id: "next"})
  await settled()
  assert.deepEqual(view(m), ["grid", true, false, false, "tile", false, "main", false])
})

// A contender can leave a round while the stage is paused, as when its copy is
// swept. The same round comes back without the tile the view was built on.
// @tag spec: "agents.proposals_multicam.shared_camera"
test("a paused round that comes back without the focused contender starts in Grid", async () => {
  const {m, payload, settled} = live()
  const [first] = payload().contenders
  m.update({id: "round", contenders: [first, {...first, id: "other", project_id: "other", label: "B"}]})
  await settled()
  Object.assign(m, {mode: "lead", follow: false, held: true, single: true, selected: "other", blink: true, blinkPartner: "tile", onlyChanges: true})
  m.update(null)
  await settled()
  m.update({id: "round", contenders: [structuredClone(first)]})
  await settled()
  assert.deepEqual(view(m), ["grid", true, false, false, "tile", false, "main", false])
})

// @tag spec: "agents.proposals_multicam.shared_camera"
test("a paused round that comes back without the blink partner blinks with Main and keeps the rest", async () => {
  const {m, payload, settled} = live()
  const [first] = payload().contenders
  m.update({id: "round", contenders: [first, {...first, id: "other", project_id: "other", label: "B"}]})
  await settled()
  Object.assign(m, {mode: "lead", follow: false, selected: "tile", blink: true, blinkPartner: "other", onlyChanges: true})
  m.update(null)
  await settled()
  m.update({id: "round", contenders: [structuredClone(first)]})
  await settled()
  assert.deepEqual(view(m), ["lead", false, false, false, "tile", true, "main", true])
})

// Where the view controls scroll in a strip, each edge with controls past it
// fades, so the strip says it scrolls and which way.
// @tag spec: "agents.proposals_multicam.phone_admission"
test("the view strip marks the edges it can scroll toward", () => {
  const views = {scrollLeft: 0, scrollWidth: 600, clientWidth: 400, dataset: {}}
  const m = Object.assign(Object.create(Multicam.prototype), {views})
  m.edges()
  assert.equal(views.dataset.more, "end")
  views.scrollLeft = 100
  m.edges()
  assert.equal(views.dataset.more, "start end")
  views.scrollLeft = 200
  m.edges()
  assert.equal(views.dataset.more, "start")
  // A strip that fits, or a phone's wrapped controls with no box, marks none.
  Object.assign(views, {scrollLeft: 0, scrollWidth: 0, clientWidth: 0})
  m.edges()
  assert.equal(views.dataset.more, undefined)
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  for (const edge of ["start", "end"])
    assert.match(css, new RegExp(`\\.mc-views\\[data-more~=${edge}\\] \\{ mask-image: linear-gradient`))
})

// In a short window the view controls scroll in a strip whose edges fade over
// 44 px. A browser leaves a partly shown control where it is when Tab reaches it,
// so its ring sits under the fade. The strip scrolls it in, past the fade.
// @tag spec: "agents.proposals_multicam.phone_admission"
test("a strip control that takes keyboard focus scrolls clear of the edge fade", () => {
  const doc = fakeDocument()
  const before = {document: globalThis.document, window: globalThis.window, MutationObserver: globalThis.MutationObserver, ResizeObserver: globalThis.ResizeObserver}
  globalThis.document = Object.assign(doc, {body: {}, getElementById: () => null})
  globalThis.window = {addEventListener() {}}
  globalThis.MutationObserver = class { observe() {} disconnect() {} }
  globalThis.ResizeObserver = class { observe() {} disconnect() {} }
  try {
    const m = new Multicam({view: {root: doc.createElement("div")}, renderer: {domElement: {addEventListener() {}}}})
    const control = m.buttons.prev
    let scrolled = null
    control.scrollIntoView = options => { scrolled = options }
    control.matches = selector => selector === ":focus-visible"
    m.views.listeners.focusin({target: control})
    assert.deepEqual(scrolled, {block: "nearest", inline: "nearest"})
    // A pointer press focuses without :focus-visible, and the strip stays put.
    scrolled = null
    control.matches = () => false
    m.views.listeners.focusin({target: control})
    assert.equal(scrolled, null)
  } finally {
    Object.assign(globalThis, before)
  }
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  const strip = css.slice(css.indexOf("@media (max-height: 500px) {\n  /* The padding"))
  assert.match(strip, /\.mc-views \{[^}]*scroll-padding-inline: var\(--k-tap\);/)
  assert.match(strip, /\.mc-views\[data-more~=end\] \{ mask-image: linear-gradient\(to right, black calc\(100% - var\(--k-tap\)\), transparent\); \}/)
})

// At 1024 px beside Talk one row has no room for every control. The strip that
// scrolled them cut "Previous" to "Previo" under its fade and hid Next before any
// swipe (stage/35-b9888939-controls-1024-touch.png). Where the window has the
// height, the controls wrap onto a second row instead, so none is cut or out of
// sight, and the tiles move under the taller controls.
// @tag spec: "agents.proposals_multicam.phone_admission"
test("at 1024 px the controls wrap rather than cut one, and the tiles follow their height", () => {
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  const wide = css.slice(css.indexOf("@media (min-width: 1024px) {")).split("\n}")[0]
  const capsule = /\.mc-controls \{([^}]*)\}/.exec(wide)[1]
  assert.doesNotMatch(capsule, /flex-wrap/, "the base rule's wrap holds")
  assert.match(css, /^\.mc-controls \{[^}]*flex-wrap: wrap;/m)
  // Half a row's height: a capsule on one row, a rounded card on two.
  assert.match(capsule, /border-radius: calc\(\(var\(--k-tap\) \+ var\(--k-gap\)\) \/ 2\);/)
  // Only a short window keeps the scrolling strip.
  assert.doesNotMatch(css, /@media \(min-width: 1024px\), \(max-height: 500px\)/)
  assert.match(css, /@media \(max-height: 500px\) \{\n  \/\* The padding[^]*?\.mc-views \{[^}]*overflow-x: auto;/)
  // End comparison is last on its row: after a gap on one row, at the end of a second.
  assert.match(css, /@media \(min-width: 1024px\) \{\n  \.mc-views > :last-child \{ margin-inline-end: var\(--k-gap\); \}\n\}/)
  assert.match(css, /^\.mc-controls \.mc-end \{ margin-inline-start: auto; \}$/m)

  const doc = fakeDocument()
  const before = {document: globalThis.document, window: globalThis.window, MutationObserver: globalThis.MutationObserver, ResizeObserver: globalThis.ResizeObserver}
  let resized = null
  globalThis.document = Object.assign(doc, {body: {}, getElementById: () => null})
  globalThis.window = {addEventListener() {}}
  globalThis.MutationObserver = class { observe() {} disconnect() {} }
  globalThis.ResizeObserver = class { constructor(fn) { resized = fn } observe() {} disconnect() {} }
  try {
    let layouts = 0
    const m = new Multicam({view: {root: doc.createElement("div")}, renderer: {domElement: {addEventListener() {}}},
      layout() { layouts++ }, requestRender() {}})
    m.round = {contenders: []}
    m.bar.offsetHeight = 56
    resized()
    assert.equal(layouts, 1)
    // A wider label on the same row needs no new layout.
    resized()
    assert.equal(layouts, 1)
    m.bar.offsetHeight = 101
    resized()
    assert.equal(layouts, 2, "a second row moves the tiles down")
  } finally {
    Object.assign(globalThis, before)
  }
})

// On a 390 px phone the second row holds Blink, its partner, Previous, Next and
// End comparison. Blink names the partner to a screen reader and the picker
// shows it, so the picker keeps room for "Main". The two wrap as one.
// @tag spec: ["agents.proposals_multicam.blink", "agents.proposals_multicam.phone_admission"]
test("the Blink partner picker sits beside Blink and keeps its text on a phone", () => {
  const doc = fakeDocument()
  const listeners = {}
  const before = {document: globalThis.document, window: globalThis.window, MutationObserver: globalThis.MutationObserver, ResizeObserver: globalThis.ResizeObserver}
  globalThis.document = Object.assign(doc, {body: {}, getElementById: () => null})
  globalThis.window = {addEventListener: (type, fn) => { listeners[type] = fn }}
  globalThis.MutationObserver = class { observe() {} disconnect() {} }
  globalThis.ResizeObserver = class { observe() {} disconnect() {} }
  try {
    const root = doc.createElement("div")
    const m = new Multicam({view: {root}, renderer: {domElement: {addEventListener() {}}}})
    const idOf = n => n.id || n.getAttribute?.("id") || n.children?.map(idOf).find(Boolean)
    const ids = m.views.children.map(idOf)
    assert.deepEqual(ids, ["multicam-grid", "multicam-lead", "multicam-follow", "multicam-diff", "multicam-blink",
      "multicam-prev", "multicam-next"])
    const pair = m.views.children[4]
    assert.equal(pair.getAttribute("class"), "mc-blink")
    assert.deepEqual(pair.children.map(idOf), ["multicam-blink", "multicam-partner"])
    Object.assign(m, {round: {contenders: [{id: "c", label: "Claude · Opus 5.5 · High"}]}, blinkPartner: "c", selected: "x", layoutHUD() {}})
    m.paint()
    assert.equal(m.buttons.blink.textContent, "Blink with Claude · Opus 5.5 · High")
    assert.deepEqual(m.buttons.blink.children.at(-1).getAttribute("class"), "mc-blink-partner")
  } finally {
    Object.assign(globalThis, before)
  }
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  // A select is as wide as its longest option: at 1440 px about 200 px of blank
  // stood between Blink and "Main" (forward/01-f5566767-stage-1440.png).
  assert.match(css, /^\.mc-blink select \{ field-sizing: content; \}$/m)
  const phone = css.slice(css.indexOf("@media (max-width: 600px)")).split("\n}")[0]
  assert.match(phone, /\.mc-controls \.k-picker \{ flex: none; width: calc\(var\(--k-tap\) \* 1\.5\); \}/)
  // Hidden from sight at every width, since the picker shows the partner: the
  // capsule read "Blink with Main Main" (stage/24-0e9c553e-grid-three-tiles-1440.png).
  // A screen reader still hears whom Blink compares with.
  assert.match(css, /^\.mc-blink-partner \{ position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset\(50%\); white-space: nowrap; \}$/m)
})

// A keyboard user on Focus or Take keeps their place while cues land, the round
// refreshes or the stage resizes: every one of those rebuilds the tiles.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile rebuild keeps keyboard focus on the same tile's button", async () => {
  const {m, update, deliver} = live()
  const ready = {label: "Ready", reason: "2 parts are ready to take", take: true, tone: "pass"}
  await update({label: "Antigravity", outcome: ready})
  const {tile} = withHud(m)
  m.layoutHUD()
  const button = action => tile("tile").find(n => n.dataset?.action === action)
  button("take").focus()
  const before = button("take")
  await deliver("draft:a", 1, {id: "only-a"}, {main: manifest("base"), "draft:a": manifest("only-a")})
  assert.notEqual(button("take"), before, "the cue rebuilt the tile")
  assert.equal(document.activeElement, button("take"))

  button("focus").focus()
  m.layoutHUD()
  assert.equal(document.activeElement, button("focus"))

  // A Take that closed can't hold focus, so it goes to the tile's Focus.
  button("take").focus()
  m.round.contenders[0].outcome = {...ready, take: false, reason: "A pick is in progress", tone: "neutral"}
  m.layoutHUD()
  assert.equal(document.activeElement, button("focus"))

  // Focus outside the tiles stays where it is.
  const outside = document.createElement("input")
  outside.focus()
  m.layoutHUD()
  assert.equal(document.activeElement, outside)
})

// @tag spec: "agents.proposals_multicam.leader"
test("entering Lead selects the known non-first leader unless follow is off or held", () => {
  const m = Object.assign(Object.create(Multicam.prototype), {
    round: {contenders: [{id: "a", score: 1}, {id: "b", score: 2}]},
    selected: "a", mode: "grid", follow: true, paint() {}, present() { this.visible = this.ids() },
  })
  m.setLeader()
  assert.equal(m.selected, "a")
  m.setMode("lead")
  assert.equal(m.selected, "b")
  assert.equal(m.visible[0], m.leader)
  for (const policy of [{follow: false, held: false}, {follow: true, held: true}]) {
    Object.assign(m, policy, {selected: "a"})
    m.setMode("lead")
    assert.equal(m.selected, "a")
  }
})

// @tag spec: "agents.proposals_multicam.leader"
test("personal camera handoff cancels a pending leader frame and the old tween", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  let frames = 0
  const m = Object.assign(Object.create(Multicam.prototype), {
    round: {}, stage: {view: {tween: {}}}, paint() {},
    frameTimer: setTimeout(() => frames++, 5000),
  })
  m.hold()
  t.mock.timers.tick(5000)
  assert.equal(frames, 0)
  assert.equal(m.stage.view.tween, null)
  assert.equal(m.held, true)
})

// @tag spec: "agents.proposals_multicam.review"
test("the stage's end control follows the LiveView's #multicam-end", () => {
  const before = globalThis.document
  let source = null
  globalThis.document = {getElementById: id => (id === "multicam-end" ? source : null)}
  try {
    const end = {hidden: false, textContent: "End comparison"}
    const m = Object.assign(Object.create(Multicam.prototype), {end})
    m.syncEnd()
    assert.equal(end.hidden, true)

    source = {dataset: {label: "Stop all"}}
    m.syncEnd()
    assert.deepEqual([end.hidden, end.textContent], [false, "Stop all"])

    source = {dataset: {label: "Close"}}
    m.syncEnd()
    assert.equal(end.textContent, "Close")
  } finally {
    globalThis.document = before
  }
})

// @tag spec: "agents.proposals.screens.end"
test("the stage's end control clicks the LiveView's #multicam-end", () => {
  const before = globalThis.document
  const clicks = []
  const button = {listeners: {}, setAttribute() {}, append() {}, addEventListener(type, listener) { this.listeners[type] = listener }}
  globalThis.document = {
    createElement: () => button,
    getElementById: id => (id === "multicam-end" ? {click: () => clicks.push(id)} : null),
  }
  try {
    const end = Multicam.prototype.endControl()
    assert.deepEqual([end.id, end.hidden], ["multicam-end-control", true])
    end.listeners.click()
    assert.deepEqual(clicks, ["multicam-end"])
  } finally {
    globalThis.document = before
  }
})

// The end control sits beside the scrolling strip, not stuck over it, so focus
// never lands under it. It keeps Kiln's plain button fill on hover and press.
// @tag spec: "agents.proposals.screens.end"
test("multicam.css gives the end control layout only", () => {
  const css = readFileSync(new URL("../css/multicam.css", import.meta.url), "utf8")
  const rules = [...css.matchAll(/([^{}]*\.mc-end\b[^{}]*)\{([^}]*)\}/g)]
  assert.ok(rules.length > 0)
  for (const [, selector, body] of rules) {
    assert.doesNotMatch(body, /\b(position|inset[\w-]*|background[\w-]*|backdrop-filter)\s*:/, selector)
  }
})

// A round on the stage holds a phone's Talk sheet at peek through clay:mode, as a
// canvas mode does (sheet-holds.test.mjs has the shell's side). It says so once
// when the round comes on and once when it leaves: payloads in between, a pause
// and a stage torn down with a round on it.
// @tag spec: "agents.proposals_multicam.phone_stage"
test("the stage announces a round on it once, and its leaving once", async t => {
  const said = []
  globalThis.dispatchEvent = event => { said.push([event.type, event.detail.mode, event.detail.on]) }
  t.after(() => { delete globalThis.dispatchEvent })
  const {m, update} = live()
  await update()
  await update({state: "done"})
  m.update(null)
  await m.queue
  assert.deepEqual(said, [["clay:mode", "comparison", true], ["clay:mode", "comparison", false]])
  // Back from the pause, then the viewer goes away with the round still on.
  await update()
  Object.assign(m, {observer: {disconnect() {}}, resized: {disconnect() {}}, abort: new AbortController(),
    bar: {remove() {}}, hud: {...m.hud, remove() {}}})
  m.destroy()
  assert.deepEqual(said.slice(2), [["clay:mode", "comparison", true], ["clay:mode", "comparison", false]])
})

// @tag spec: "agents.proposals_multicam.tile_live"
test("property edits, removals, and copy cues update contender tiles immediately without waiting for a render", async () => {
  const {m, record, contender, deliver, deliverPage} = rig()
  // Seed main with a part carrying initial color and matrix.
  m.manifests.get("tile").set("main", {
    objects: [{id: "latch", color: "#e8c46a", visible: true, matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]}],
  })
  m.manifests.get("tile").delete("draft:a")
  contender.source = "main"

  // 1. update_object color/visibility/matrix patch without a render snapshot clones from main into draft.
  await deliver("draft:palette", 1, {
    tool: "update_object",
    patch: {id: "latch", color: "#78e1c4", visible: false, matrix: [1, 0, 0, 5, 0, 1, 0, 0, 0, 0, 1, 2, 0, 0, 0, 1]},
  }, {}, "tool_completed")
  assert.equal(contender.source, "draft:palette")
  const patched = record.manifest.objects.find(o => o.id === "latch")
  assert.equal(patched.color, "#78e1c4")
  assert.equal(patched.visible, false)
  assert.equal(patched.matrix[3], 5)

  // 2. copy_objects into a fresh draft without a render snapshot copies rows from the source feed.
  await deliverPage([
    {project_id: "fork", turn_id: "turn", feed_id: "draft:copy_dst", kind: "copy", generation: 1, seq: 2,
      targets: ["latch"], result: {tool: "copy_objects", from: "palette", to: "copy_dst", as: {latch: "latch_v2"}}},
  ], {})
  assert.equal(contender.source, "draft:copy_dst")
  assert.ok(record.manifest.objects.some(o => o.id === "latch_v2" && o.color === "#78e1c4"))

  // 3. remove_object drops the removed part immediately.
  await deliver("draft:copy_dst", 3, {tool: "remove_object", removed: ["latch_v2"]}, {}, "tool_completed")
  assert.equal(record.manifest.objects.some(o => o.id === "latch_v2"), false)
})

test("live cues update tile activity, note, cost, and terminal failure on the HUD", async () => {
  const {m, update} = live()
  await update({
    proposal_id: "p1",
    letter: "A",
    label: "Claude Opus 5.5",
    state: "running",
    outcome: working,
    stats: {parts: 4, changed: 1, checks: {pass: 3, warn: 1, fail: 0}, grams: 11.2, since: "2026-12-18T19:32:45Z"},
  })
  const {tile, part} = withHud(m, {width: 480, height: 320})
  m.paint = () => m.layoutHUD()
  m.layoutHUD()

  m.cuePage(pageOf([
    cue("draft:a", 1, {tool: "check_fit"}, "tool_started"),
    cue("draft:a", 2, {text: "Latch thickened to 3 mm", pictures: ["/files/fork/p.png"]}, "note"),
    cue("draft:a", 3, {cost_usd: 0.30, tokens: 4200}, "usage"),
  ], {}))
  await m.queue

  assert.equal(part("tile", "mc-badge").textContent, "LIVE")
  assert.equal(part("tile", "mc-status").textContent, "Main · Checking the fit")
  assert.equal(part("tile", "mc-reason").textContent, "Latch thickened to 3 mm")
  assert.equal(part("tile", "mc-thumb").getAttribute("src"), "/files/fork/p.png")
  const stats = part("tile", "mc-stats")
  assert.match(stats.textContent, /1 part changed/)
  assert.match(stats.textContent, /✓ 3/)
  assert.match(stats.textContent, /⚠ 1/)
  assert.match(stats.textContent, /11\.2 g/)
  assert.match(stats.textContent, /\$0\.30/)
  assert.ok(tile("tile").find(n => n.classList?.includes("mc-clock")))

  // Failure cue replaces Working with real error and FAILED badge immediately.
  m.cuePage(pageOf([cue("draft:a", 4, {error: "Clay refused call_mcp_tool."}, "turn_failed")], {}))
  await m.queue
  assert.equal(part("tile", "mc-badge").textContent, "FAILED")
  assert.equal(part("tile", "mc-reason").textContent, "Clay refused call_mcp_tool.")
  m.tick([])
})

test("keyboard shortcuts handle Shift-F, D, 1-4, and hold-to-blink while ignoring text inputs", () => {
  const presented = []
  const m = Object.assign(Object.create(Multicam.prototype), {
    round: {contenders: [{id: "a", label: "A"}, {id: "b", label: "B"}, {id: "c", label: "C"}]},
    mode: "grid", follow: true, held: false, onlyChanges: false, blink: false, blinkPartner: "main", selected: "a",
    blinkHeldByKey: false,
    present() { presented.push([this.mode, this.follow, this.onlyChanges, this.selected, this.blink]) },
  })
  const beforeDoc = globalThis.document
  globalThis.document = {activeElement: null}
  try {
    const key = (k, opts = {}) => {
      let prevented = false
      const event = {key: k, shiftKey: false, metaKey: false, ctrlKey: false, altKey: false, repeat: false,
        target: null, preventDefault() { prevented = true }, stopImmediatePropagation() {}, ...opts}
      return {event, prevented: () => prevented}
    }

    // Shift-F toggles Follow leader.
    const sf = key("F", {shiftKey: true})
    m.onKeyDown(sf.event)
    assert.equal(sf.prevented(), true)
    assert.equal(m.follow, false)

    // D toggles Changes only.
    const d = key("d")
    m.onKeyDown(d.event)
    assert.equal(d.prevented(), true)
    assert.equal(m.onlyChanges, true)

    // 1-4 focuses tile (including Main in slot 4 for a 3-contender round without duplicating main).
    const k2 = key("2")
    m.onKeyDown(k2.event)
    assert.equal(k2.prevented(), true)
    assert.equal(m.mode, "lead")
    assert.equal(m.selected, "b")

    const k4 = key("4")
    m.onKeyDown(k4.event)
    assert.equal(m.selected, "main")
    assert.deepEqual(m.ids(), ["main", "a", "b", "c"])

    // Backtick holds blink on keydown and releases on keyup.
    m.selected = "a"
    const bDown = key("`")
    m.onKeyDown(bDown.event)
    assert.equal(bDown.prevented(), true)
    assert.equal(m.blink, true)
    m.onKeyUp({key: "`"})
    assert.equal(m.blink, false)

    // Keystrokes inside input/textarea are ignored.
    const count = presented.length
    const inField = key("d", {target: {tagName: "TEXTAREA"}})
    m.onKeyDown(inField.event)
    assert.equal(inField.prevented(), false)
    assert.equal(presented.length, count)
  } finally {
    globalThis.document = beforeDoc
  }
})
