let Mode

// Studio supplies the existing renderer dependencies when this tool first opens.
export function createCurveSplitMode({THREE, trackModeCache, LineMaterial, LineSegments2, LineSegmentsGeometry, parts, h, icon, iconButton, mesh, textButton}) {
  if (Mode) return Mode
  // Curve split (split-DESIGN 3.3, 3.4, 5.2-5.6): cut a piece off a part, like an arm at the
  // shoulder. The panel (ClayWeb.CurveSplitComponents) owns the steps and the sliders; the
  // server's `viewer:curve_split` says which step, which method and what to draw, and the
  // marking goes back as `viewer:curve_split_mark`.
  //
  // Step 1, Mark the piece. Tap: a tap takes the part under it off (the part engine's natural
  // part, parts.js), Shift-click or a long press keeps it, Smaller and Bigger walk the engine's
  // stops; the piece is what the take seeds own after the seeds replay in order, exactly what
  // the plugin cuts on the same render. Draw: clicks snap to vertices and join along valleys
  // (mesh.route), Alt joins them straight; click the first point, press Enter or Close curve to
  // close it. A closed curve that doesn't come off in one piece shows where it still holds.
  // Generating curve runs on the server. Step 2, Adjust cut surface: the model dims and the
  // cut surfaces show from the preview's files, with the plug drawn from its fit field as the
  // panel's sliders move (`clay:curve-split-live`) and an arrow from the plug into its socket
  // that a tap flips. Step 3, Cut, is the server's.

  const NATURAL = parts.NATURAL
  const SEND_MS = 250
  const KEEP_MS = 550 // a long press keeps
  const TAP_MS = 600
  const SLOP_PX = 8
  const CLOSE_PX = 22 // a click this near the first point closes the curve
  const LINE_PX = 12 // a tap this near the drawn line puts a point in it
  const ARROW_PX = 26 // a tap this near the arrow flips it
  const HISTORY = 60
  const MAX_SEEDS = 32 // as the plugin takes
  const MAX_POINTS = 128 // per loop, as the plugin takes
  const MAX_LOOPS = 8
  const PREPARING = "Preparing…"
  const GENERATING = "Generating curve"
  const SLIDE_MM = 4
  const SLIDE_MS = 600
  const DIM = 0.22 // the part's opacity behind the cut surface
  const PIECE_ALPHA = 0.35
  const MIN_TAPER = 1e-4
  const COARSE = globalThis.matchMedia?.("(pointer: coarse)")?.matches
  // What a part can't do while it's being split.
  const BLOCKED = new Set(["move", "rotate", "measure", "surface", "hide", "colors"])
  const SIDES = ["piece", "rest"]

  // Prepared parts per geometry, so reopening the mode on the same render is instant.
  const prepared = new WeakMap()

  class CurveSplitMode {
    constructor(viewer, {onOpen, onClose, onMark, onFlip, onContinue} = {}) {
      this.viewer = viewer
      this.onOpen = onOpen
      this.onClose = onClose
      this.onMark = onMark
      this.onFlip = onFlip
      this.onContinue = onContinue
      this.on = false
      this.p = null
      this.entry = null
      this.mesh = null
      this.prep = null
      this.seeds = []
      this.loops = []
      this.side = null
      this.history = []
      this.seq = 0
      this.live = {}
      this.files = null
      this.saved = new Map()
      this.restyler = () => this.on && this.step !== "mark" && this.dim()
      this.group = new THREE.Group()
      this.markGroup = new THREE.Group()
      this.surfaceGroup = new THREE.Group()
      this.slideGroup = new THREE.Group()
      this.surfaceGroup.add(this.slideGroup)
      this.surfaceGroup.visible = false
      this.group.add(this.markGroup, this.surfaceGroup)
      this.materials = []
      this.buildUI()
      this.bindPointer()
    }

    // ---- the server's payload --------------------------------------------------------------

    // {on, object, step, method, sign, seeds, curve, preview, fresh, params, busy, command}.
    set(payload) {
      if (!payload?.on) return this.stop()
      const v = this.viewer
      const first = !this.on || this.p?.object !== payload.object
      if (first && this.on) this.stop()
      const before = this.p
      const method = this.method
      this.p = payload
      this.method = payload.method === "draw" ? "draw" : "tap"
      this.sign = payload.sign === "keep" ? "keep" : "take"
      if (first) {
        this.on = true
        this.seeds = []
        this.loops = []
        this.side = null
        this.history = []
        this.live = {}
        this.synced = null
        this.dirty = false
        this.continuing = false
        // A command from before this open has run; the agent's Continue opens with its marks.
        this.command = payload.command?.name === "continue" ? null : payload.command?.n
        this.step = "mark"
        if (v.surface?.active) v.surface.stop()
        if (v.texture?.on) v.texture.stop()
        v.set({measure: false, move: false, playing: false})
        v.select(payload.object, {silent: true})
        v.refreshSelection()
        v.focusSelection()
        v.objects.restylers.add(this.restyler)
        // v.set's sync above has usually attached it already.
        const entry = this.splittable(v.objects.get(payload.object))
        if (entry && entry.meshes[0] !== this.mesh) this.attach(entry)
      }
      // A marking from the server (sent on open, with the agent's show_user, or on reopening):
      // taken when it isn't what this side sent last, unless an edit here is on its way.
      const given = payload.seeds != null || payload.curve != null
      const mark = markKey(payload.seeds, payload.curve)
      if (given && mark !== this.synced && (first || !this.dirty)) {
        this.synced = mark
        // The agent's marking over the person's: Undo brings theirs back.
        if (!first && this.prep && (this.seeds.length || this.loops.length || this.side)) this.remember({method})
        this.pending = {seeds: payload.seeds || [], curve: payload.curve || [], open: null}
        if (this.prep) this.adopt()
      }
      // A live value the server now has (or has changed under it) gives way to the server's.
      // Area drags by stop number; the server has it as `stop`.
      for (const k of Object.keys(this.live)) {
        const at = k === "area" ? "stop" : k
        const now = payload.params?.[at], was = before?.params?.[at]
        if (now === this.live[k] || (before && now !== was)) delete this.live[k]
      }
      if (!first && before?.method !== payload.method) {
        this.derive()
        this.flush(true)
      }
      if (payload.command && payload.command.n !== this.command) {
        this.command = payload.command.n
        this.run(payload.command)
      }
      this.goTo(payload.step === "surface" || payload.step === "cut" ? payload.step : "mark")
      this.showBusy()
      this.draw()
      v.set({})
    }

    // Ends the mode here; the server hears of it through close().
    stop() {
      if (!this.on) return
      const v = this.viewer
      clearTimeout(this.sendTimer)
      clearTimeout(this.prepTimer)
      cancelAnimationFrame(this.hoverFrame)
      this.cancelPress()
      this.dirty = false
      this.continuing = false
      this.on = false
      this.slide = null
      this.leaveSurface()
      v.objects.restylers.delete(this.restyler)
      this.clearNotes()
      this.group.removeFromParent()
      this.entry = null
      this.mesh = null
      this.p = null
      this.files = null
      this.hover = null
      this.handles.replaceChildren()
      this.handleEls = new Map()
      v.renderer.domElement.style.cursor = ""
      v.refreshSelection()
      v.set({})
    }

    // Leaves the mode: Esc, K, the tool. The server keeps the marking for the session.
    close() {
      if (!this.on) return
      this.flush()
      this.onClose?.()
      this.stop()
    }

    // The tool and K: open on the selected part, or leave.
    toggle() {
      if (this.on) return this.close()
      const id = this.viewer.state.selected
      if (id && this.splittable(this.viewer.objects.get(id))) this.onOpen?.(id)
    }

    blocks(tool) {
      return this.on && BLOCKED.has(tool)
    }

    splittable(e) {
      const g = e?.meshes?.[0]?.geometry
      return e && e.kind === "object" && e.row.role === "part" && /\.stl(\?|$)/i.test(e.url || "") && e.meshes.length === 1 && g && !g.index ? e : null
    }

    // Step 1 is a canvas mode (the sheet drops to peek); step 2 wants the panel's sliders.
    canvasMode() {
      return this.on && this.step === "mark"
    }

    // The viewer calls this after every state change.
    sync(state) {
      if (this.row) this.row.hidden = !this.on || this.step !== "mark"
      if (!this.on) return
      const e = this.splittable(this.viewer.objects.get(this.p.object))
      const gone = !e && !state.loading && state.hasContent
      if (gone || (state.selected && state.selected !== this.p.object)) return queueMicrotask(() => this.close())
      if (!e) return
      if (e.meshes[0] !== this.mesh) this.attach(e)
      this.renderRow()
    }

    // ---- preparing the part ----------------------------------------------------------------

    attach(e) {
      const m = e.meshes[0]
      const geometry = m.geometry
      const fresh = this.mesh?.geometry !== geometry
      this.entry = e
      this.mesh = m
      m.add(this.group)
      if (!fresh && this.prep) return this.draw()
      // A new render: the seeds follow by their rules, the points by their positions.
      if (this.prep) {
        const g = this.prep.g
        this.pending = {seeds: this.method === "tap" ? this.rules() : this.sideSeeds(), curve: this.curve(), open: this.openLoop()?.points.map(p => mesh.vertex(g, p.v))}
      }
      this.prep = prepared.get(geometry) || null
      this.files = null
      if (this.prep) return this.ready()
      this.group.visible = false
      this.viewer.set({notice: PREPARING, noticeKind: "info"})
      this.renderRow()
      // Two frames first, so the note is on screen before the work holds the thread.
      clearTimeout(this.prepTimer)
      const token = (this.prepToken = (this.prepToken || 0) + 1)
      requestAnimationFrame(() => requestAnimationFrame(() => (this.prepTimer = setTimeout(() => token === this.prepToken && this.prepare(geometry, e.url), 0))))
    }

    async prepare(geometry, url) {
      if (!this.on || this.mesh?.geometry !== geometry) return
      let prep = prepared.get(geometry)
      if (!prep) {
        const start = performance.now()
        const position = geometry.attributes.position.array
        const shared = geometry.userData.prepared
        const tree = shared?.tree || parts.prepare(position)
        const bvh = shared?.bvh || parts.bvhFor(position)
        // Valleys mutate the graph, so each editing mode owns its copy.
        let g
        try { g = shared ? structuredClone(await shared.loadGraph()) : mesh.graph(position) }
        catch (error) {
          if (error.name !== "AbortError" && this.on) this.viewer.notify(error.message, "error")
          return
        }
        if (!this.on || this.mesh?.geometry !== geometry) return
        prep = {geometry, position, tree, bvh, g, F: tree.F, ms: Math.round(performance.now() - start)}
        prepared.set(geometry, prep)
        trackModeCache(geometry, "split", prep)
        // The render's hash, for the seeds' rules; where the browser can't hash, the plugin
        // finds the face by the point.
        prep.hashed = (tree.sha256 ? Promise.resolve(tree.sha256) : mesh.digest(url)).then(sha => {
          if (!sha || tree.sha256) return
          tree.sha256 = sha
          if (this.prep === prep && this.on) this.send()
        })
      }
      this.prep = prep
      this.ready()
    }

    ready() {
      this.clearNotes()
      this.group.visible = true
      this.mesh.add(this.group)
      const open = this.prep.g.open.length
      this.broken = open ? `${this.entry.row.name || "This part"} isn't closed (${open} open edge${open === 1 ? "" : "s"}): repair it first.` : null
      if (this.pending) this.adopt()
      else this.derive()
      if (this.step === "surface" || this.step === "cut") this.enterSurface()
      this.draw()
      this.viewer.set({})
      this.resume()
    }

    clearNotes() {
      const n = this.viewer.state.notice
      if (n === PREPARING || n === GENERATING) this.viewer.set({notice: null, noticeKind: null})
    }

    // The valley strength costs a few hundred ms on a big part: only Draw needs it.
    withValleys(fn) {
      const g = this.prep?.g
      if (!g) return
      if (g.valley || this.p?.snap === false) return fn()
      this.viewer.set({notice: PREPARING, noticeKind: "info"})
      requestAnimationFrame(() =>
        requestAnimationFrame(() =>
          setTimeout(() => {
            if (!this.on || this.prep?.g !== g) return
            mesh.valley(g)
            this.clearNotes()
            fn()
          }, 0),
        ),
      )
    }

    // ---- the marking ---------------------------------------------------------------------

    // The server's seeds and curve on this render: seeds by their part rules, points snapped
    // to the vertex nearest each.
    adopt() {
      const {seeds, curve, open} = this.pending
      this.pending = null
      const {tree, bvh, position, g} = this.prep
      const tap = []
      let side = null
      for (const s of seeds || []) {
        if (!Array.isArray(s?.at) || s.at.length !== 3 || !s.at.every(x => Number.isFinite(+x))) continue
        const at = s.at.map(Number)
        if (this.method === "draw") {
          if (!s.keep && !side) side = {at, face: parts.closest(bvh, position, at).face}
          continue
        }
        try {
          const node = parts.resolve(tree, s, tree.sha256)
          const same = tree.sha256 && s.stl_sha256 === tree.sha256 && Number.isInteger(s.face) && s.face < tree.F
          tap.push({id: ++this.seq, at, face: same ? s.face : parts.closest(bvh, position, at).face, keep: !!s.keep, node})
        } catch (err) {
          console.warn("[split] a seed doesn't fit this render", err.message)
        }
      }
      if (this.method === "tap") this.seeds = tap.slice(0, MAX_SEEDS)
      else this.side = side
      const snapTo = at => {
        const hit = parts.closest(bvh, position, at)
        return {v: mesh.nearestCorner(g, hit.face, hit.point), plain: false}
      }
      const loops = (curve || []).slice(0, MAX_LOOPS).map(points => ({points: (points || []).slice(0, MAX_POINTS).map(snapTo), closed: true}))
      if (open?.length) loops.push({points: open.slice(0, MAX_POINTS).map(snapTo), closed: false})
      this.loops = []
      this.derive()
      if (!loops.length) return
      this.withValleys(() => {
        this.loops = loops.filter(l => l.points.length).map(l => routed(l, g, this.snap()))
        this.derive()
        this.draw()
      })
    }

    snap() {
      return this.p?.snap !== false
    }

    // The seeds as the plugin takes them: part rules plus keep.
    rules() {
      const tree = this.prep?.tree
      return this.seeds.map(s => ({...parts.describe(tree, s.node, s.face, s.at, tree.sha256), keep: s.keep}))
    }

    sideSeeds() {
      return this.side ? [{at: round4(this.side.at), keep: false}] : []
    }

    // The closed loops' control points in the part's frame. A segment joined straight (Alt,
    // or with snapping off) sends the vertices along it too, as many as the plugin takes, so
    // its valley routing has no other way to go.
    curve() {
      const g = this.prep?.g
      if (!g) return []
      return this.loops
        .filter(l => l.closed && !l.error)
        .map(l => {
          const n = l.points.length
          const plain = l.segs.filter((seg, i) => seg && l.points[(i + 1) % n].plain)
          const inner = plain.reduce((sum, seg) => sum + Math.max(0, seg.length - 2), 0)
          const stride = Math.max(1, Math.ceil(inner / Math.max(1, MAX_POINTS - n)))
          const out = []
          l.points.forEach((p, i) => {
            out.push(round4(mesh.vertex(g, p.v)))
            const seg = l.segs[i]
            if (seg && l.points[(i + 1) % n].plain) for (let k = stride; k < seg.length - 1; k += stride) out.push(round4(mesh.vertex(g, seg[k])))
          })
          return out.slice(0, MAX_POINTS)
        })
    }

    // What the marking is now: the piece's faces, or where a closed curve still holds.
    derive() {
      this.mask = null
      this.info = null
      this.attached = 0
      this.walk = null
      this.crossed = false
      const prep = this.prep
      if (!prep) return
      const {tree, g} = prep
      if (this.method === "tap") {
        if (!this.seeds.length) return
        // The faces a take seed owns once the seeds are replayed with their borders on the
        // crease: exactly the piece seams.py cuts (piece_from_seeds).
        const items = this.seeds.map(s => ({rule: parts.describe(tree, s.node, s.face, s.at, tree.sha256), key: s.keep ? "keep" : "take"}))
        const owner = parts.replay(tree, items, {refine: true})
        const mask = new Uint8Array(tree.F)
        let any = false
        for (let f = 0; f < tree.F; f++) if (owner[f] >= 0 && items[owner[f]].key === "take") mask[f] = any = 1
        this.mask = any ? mask : null
        this.info = this.pieceInfo()
        return
      }
      const closed = this.loops.filter(l => l.closed && !l.error)
      if (!closed.length) return
      const cycles = closed.map(l => l.path)
      const s = mesh.sides(g, cycles)
      if (s.crossed) {
        this.crossed = true
        return
      }
      if (s.attached) {
        this.attached = 1
        this.walk = mesh.attachedWalk(g, cycles, s.cut)
        return
      }
      // The piece is the smaller side, unless a tap says which.
      let a0 = 0, a1 = 0
      for (let f = 0; f < g.F; f++) s.side[f] ? (a1 += g.farea[f]) : (a0 += g.farea[f])
      let one = a1 <= a0 ? 1 : 0
      if (this.side) one = s.side[this.side.face] ? 1 : 0
      const mask = new Uint8Array(g.F)
      for (let f = 0; f < g.F; f++) mask[f] = s.side[f] === one && g.live[f] ? 1 : 0
      this.mask = mask
      this.info = this.pieceInfo()
    }

    // {count, size, share} of the piece, or null.
    pieceInfo() {
      const mask = this.mask
      const prep = this.prep
      if (!mask || !prep) return null
      const {tree, position} = prep
      let count = 0, area = 0
      const lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity]
      for (let f = 0; f < tree.F; f++) {
        if (!mask[f]) continue
        count++
        area += tree.faceArea[f]
        for (let c = 0; c < 9; c++) {
          const x = position[9 * f + c]
          const k = c % 3
          if (x < lo[k]) lo[k] = x
          if (x > hi[k]) hi[k] = x
        }
      }
      if (!count) return null
      return {count, size: hi.map((x, k) => Math.round((x - lo[k]) * 10) / 10), share: Math.round((area / tree.total) * 1e4) / 1e4}
    }

    canContinue() {
      return this.method === "tap" ? !!this.mask : this.loops.some(l => l.closed && !l.error) && !this.loops.some(l => !l.closed && l.points.length)
    }

    // ---- marking: Tap ----------------------------------------------------------------------

    tapAt(hit, keep) {
      const tree = this.prep.tree
      if (this.seeds.length >= MAX_SEEDS) return this.viewer.notify(`That's ${MAX_SEEDS} taps: undo one first`, "info", 2400)
      const key = keep ? "keep" : "take"
      const node = parts.region(tree, this.context(), hit.face, key, NATURAL)
      this.remember()
      const seed = {id: ++this.seq, at: hit.point.map(Number), face: hit.face, keep, node}
      this.seeds = [...this.seeds, seed]
      this.target = seed.id
      navigator.vibrate?.(keep ? 14 : 10)
      this.changed()
    }

    context(skip = null) {
      return this.seeds.filter(s => s.id !== skip).map(s => ({node: s.node, face: s.face, key: s.keep ? "keep" : "take"}))
    }

    // Smaller (-1) or Bigger (+1) on the piece: the last take seed's part, a stop at a time.
    resize(dir) {
      if (this.method !== "tap" || !this.prep) return
      const s = [...this.seeds].reverse().find(x => !x.keep)
      if (!s) return this.viewer.notify("Tap the piece you want off first", "info", 2000)
      const tree = this.prep.tree
      const list = parts.stops(tree, s.face, this.context(s.id), "take", NATURAL)
      let i = list.indexOf(s.node)
      if (i < 0) i = nearestStop(tree, list, tree.area[s.node])
      const j = clamp(i + dir, 0, list.length - 1)
      if (j === i) return this.viewer.notify(dir > 0 ? "That's as big as it gets here" : "That's as small as it gets", "info", 1600)
      this.remember()
      this.seeds = this.seeds.map(x => (x.id === s.id ? {...x, node: list[j]} : x))
      this.changed()
    }

    // A seed dragged to a new point: the part there nearest its size.
    moveSeed(id, hit, beforeChange = () => {}) {
      const s = this.seeds.find(x => x.id === id)
      if (!s) return
      if (s.face === hit.face && s.at.every((n, i) => n === hit.point[i])) return
      const tree = this.prep.tree
      const key = s.keep ? "keep" : "take"
      const list = parts.stops(tree, hit.face, this.context(id), key, NATURAL)
      const node = list[nearestStop(tree, list, tree.area[s.node])]
      beforeChange()
      this.seeds = this.seeds.map(x => (x.id === id ? {...x, at: hit.point.map(Number), face: hit.face, node} : x))
      this.changed()
    }

    // ---- marking: Draw ---------------------------------------------------------------------

    // The loop being drawn: the last, when it isn't closed.
    openLoop() {
      const l = this.loops.at(-1)
      return l && !l.closed ? l : null
    }

    clickDraw(hit, plain, x, y) {
      const g = this.prep.g
      const v = mesh.nearestCorner(g, hit.face, hit.point)
      const open = this.openLoop()
      if (open && open.points.length >= 3 && this.nearFirst(open, x, y)) return this.closeCurve(plain)
      if (open && open.points.at(-1).v === v) return
      const at = this.lineAt(x, y)
      if (at) return this.insertPoint(at.loop, at.after, v, plain)
      if (!open) {
        // With a curve closed, a tap says which side comes off.
        if (this.loops.some(l => l.closed)) {
          this.remember()
          this.side = {at: hit.point.map(Number), face: hit.face}
          return this.changed()
        }
        return this.withValleys(() => {
          this.remember()
          this.loops = [...this.loops, {points: [{v, plain}], segs: [], closed: false, path: [v]}]
          this.changed()
        })
      }
      if (open.points.length >= MAX_POINTS) return this.viewer.notify(`A curve takes at most ${MAX_POINTS} points`, "info")
      this.withValleys(() => {
        const next = {...open, points: [...open.points, {v, plain}], segs: [...open.segs]}
        const seg = mesh.route(g, open.points.at(-1).v, v, {crease: this.snap() && !plain})
        if (!seg) return this.viewer.notify("Those points are on separate bodies.", "error", 3200)
        next.segs[open.points.length - 1] = seg
        const done = finish(next, g)
        if (done.error) return this.viewer.notify(done.error, "error", 3600)
        this.remember()
        this.loops = [...this.loops.slice(0, -1), done]
        this.changed()
      })
    }

    // Closes the curve; `plain` joins the last point to the first straight.
    closeCurve(plain = false) {
      const open = this.openLoop()
      if (!open || !this.prep) return
      if (open.points.length < 3) return this.viewer.notify("A curve needs at least 3 points.", "error", 3200)
      const g = this.prep.g
      const points = [{...open.points[0], plain}, ...open.points.slice(1)]
      const seg = mesh.route(g, open.points.at(-1).v, open.points[0].v, {crease: this.snap() && !plain})
      if (!seg) return this.viewer.notify("Those points are on separate bodies.", "error", 3200)
      const segs = [...open.segs]
      segs[open.points.length - 1] = seg
      const done = finish({...open, points, segs, closed: true}, g)
      if (done.error) return this.viewer.notify(done.error, "error", 3600)
      this.remember()
      this.loops = [...this.loops.slice(0, -1), done]
      this.hover = null
      navigator.vibrate?.(12)
      this.changed()
    }

    insertPoint(loop, after, v, plain) {
      const g = this.prep.g
      const l = this.loops[loop]
      if (l.points.length >= MAX_POINTS) return
      const points = [...l.points.slice(0, after + 1), {v, plain}, ...l.points.slice(after + 1)]
      const next = routed({...l, points}, g, this.snap(), i => (i < after ? l.segs[i] : i > after + 1 ? l.segs[i - 1] : null))
      if (next.error) return this.viewer.notify(next.error, "error", 3600)
      this.remember()
      this.loops = this.loops.map((x, i) => (i === loop ? next : x))
      this.changed()
    }

    // A point dragged to a new vertex: only its two segments route again.
    movePoint(loop, index, hit, beforeChange = () => {}) {
      const g = this.prep.g
      const l = this.loops[loop]
      const v = mesh.nearestCorner(g, hit.face, hit.point)
      if (l.points[index].v === v) return
      const points = l.points.map((p, i) => (i === index ? {...p, v} : p))
      const n = points.length
      const next = routed({...l, points}, g, this.snap(), i => (i === index || i === (index - 1 + n) % n ? null : l.segs[i]))
      if (next.error) return next.error
      beforeChange()
      this.loops = this.loops.map((x, i) => (i === loop ? next : x))
      this.changed()
    }

    // Backspace: the last point (a closed curve opens again), or the last seed.
    removeLast() {
      if (this.method === "tap") {
        if (!this.seeds.length) return
        this.remember()
        this.seeds = this.seeds.slice(0, -1)
        return this.changed()
      }
      const l = this.loops.at(-1)
      if (!l) return
      this.remember()
      if (l.closed) this.loops = [...this.loops.slice(0, -1), finish({...l, closed: false, segs: l.segs.slice(0, l.points.length - 1)}, this.prep.g)]
      else if (l.points.length <= 1) this.loops = this.loops.slice(0, -1)
      else this.loops = [...this.loops.slice(0, -1), finish({...l, points: l.points.slice(0, -1), segs: l.segs.slice(0, l.points.length - 2)}, this.prep.g)]
      if (!this.loops.some(x => x.closed)) this.side = null
      this.changed()
    }

    clear() {
      if (this.method === "tap" ? !this.seeds.length : !this.loops.length && !this.side) return
      this.remember()
      if (this.method === "tap") this.seeds = []
      else {
        this.loops = []
        this.side = null
      }
      this.changed()
    }

    // ---- history and the server --------------------------------------------------------------

    // `also` is what else Undo puts back, such as the method an agent's marking replaced.
    remember(also = {}) {
      this.history.push({seeds: this.seeds, loops: this.loops, side: this.side, ...also})
      if (this.history.length > HISTORY) this.history.shift()
    }

    undo() {
      const last = this.history.pop()
      if (!last) return
      Object.assign(this, last)
      this.changed()
    }

    // The panel's buttons, through the server, and the agent's proposal's Continue.
    run({name} = {}) {
      if (name === "continue") {
        this.continuing = true
        return this.resume()
      }
      if (!this.prep) return
      if (name === "undo") return this.undo()
      if (name === "clear") return this.clear()
      if (name === "close") return this.closeCurve()
      if (name === "smaller") return this.resize(-1)
      if (name === "bigger") return this.resize(1)
      if (name === "show_attached") return this.showAttached()
    }

    changed() {
      this.derive()
      this.draw()
      this.renderRow()
      this.send()
    }

    payload() {
      const curve = this.curve()
      return {
        object: this.p.object,
        method: this.method,
        seeds: this.method === "tap" ? this.rules() : this.sideSeeds(),
        curve,
        closed: curve.length > 0 && !this.openLoop(),
        drawing: this.openLoop()?.points.length ?? 0,
        attached: this.attached,
        piece: this.info,
      }
    }

    send() {
      this.dirty = true
      clearTimeout(this.sendTimer)
      this.sendTimer = setTimeout(() => this.flush(), SEND_MS)
    }

    // Sends now what's waiting (or, forced, the marking as it is). Resolves once the server has it.
    flush(force = false) {
      clearTimeout(this.sendTimer)
      if ((!this.dirty && !force) || !this.on || !this.onMark || !this.prep) return Promise.resolve()
      this.dirty = false
      const payload = this.payload()
      this.synced = markKey(payload.seeds, payload.curve)
      return Promise.resolve()
        .then(() => this.onMark(payload))
        .then(
          reply => reply?.error && this.on && this.viewer.notify(reply.error, "error", 4200),
          err => {
            console.error("[split] mark", err)
            if (this.on) this.viewer.notify("Couldn't save the marking", "error")
          },
        )
    }

    proceed() {
      if (!this.canContinue() || this.p?.busy) return
      this.flush(true).then(() => this.onContinue?.())
    }

    // The agent's proposal continues once its marks are on this render (a curve once routed)
    // and the render is hashed, so Generating runs on the marking sent with it.
    resume() {
      const prep = this.prep
      if (!this.continuing || !prep || this.pending) return
      const go = () => {
        if (!this.continuing || this.prep !== prep || !this.on) return
        this.continuing = false
        this.proceed()
      }
      prep.hashed.then(() => (this.method === "draw" ? this.withValleys(go) : go()))
    }

    showBusy() {
      const busy = !!this.p?.busy && this.step === "mark"
      if (busy && this.viewer.state.notice !== GENERATING) this.viewer.set({notice: GENERATING, noticeKind: "info"})
      else if (!busy && this.viewer.state.notice === GENERATING) this.viewer.set({notice: null, noticeKind: null})
    }

    // ---- step 2: the cut surface ----------------------------------------------------------

    goTo(step) {
      if (step === this.step) {
        if (step !== "mark") this.enterSurface()
        return
      }
      const was = this.step
      this.step = step
      if (step === "mark") this.leaveSurface()
      else this.enterSurface(was === "mark")
      this.viewer.set({})
    }

    // Loads the preview's files (once per preview) and draws the cut surface. The piece slides
    // out along the pull and back once, when the step opens on a new preview.
    enterSurface(opening = false) {
      const preview = this.p?.preview
      if (!this.prep || !preview?.result?.ok) return
      this.hover = null
      this.dim()
      const key = `${preview.base}|${preview.result.key || preview.result.sha256}`
      if (this.files?.key === key) {
        if (opening) this.startSlide()
        return this.drawSurface()
      }
      if (this.loading === key) return
      this.loading = key
      const r = preview.result
      const get = file =>
        fetch(new URL(file, new URL(preview.base, location.href)).href)
          .then(res => (res.ok ? res.arrayBuffer() : Promise.reject(new Error(`HTTP ${res.status}`))))
      Promise.all([get(r.caps.file), get(r.field.file), r.piece?.file ? get(r.piece.file).catch(() => null) : null])
        .then(([caps, field, piece]) => {
          if (this.loading !== key || !this.on) return
          this.loading = null
          this.files = {key, caps: new Float32Array(caps), field: new Float32Array(field), piece: piece && new Uint8Array(piece)}
          this.buildSurface()
          if (this.step !== "mark") {
            this.startSlide()
            this.drawSurface()
            this.viewer.requestRender()
          }
        })
        .catch(err => {
          if (this.loading === key) this.loading = null
          console.error("[split] preview", err)
          if (this.on) this.viewer.notify("Couldn't load the cut preview", "error")
        })
    }

    leaveSurface() {
      this.restore()
      this.slide = null
      this.surfaceGroup.visible = false
      this.viewer.objects.refresh()
    }

    // The part dims behind the cut surface: its meshes, creases and paint.
    dim() {
      const e = this.entry
      if (!e || this.step === "mark") return
      const fade = (material, opacity) => {
        if (!material) return
        if (!this.saved.has(material)) this.saved.set(material, {transparent: material.transparent, opacity: material.opacity, depthWrite: material.depthWrite})
        material.transparent = true
        material.opacity = Math.min(this.saved.get(material).opacity, opacity)
        material.depthWrite = false
        material.needsUpdate = true
      }
      for (const m of e.meshes) fade(m.material, DIM)
      fade(e.edges?.material, DIM * 0.6)
      fade(e.film?.material, DIM)
    }

    restore() {
      for (const [material, was] of this.saved) {
        Object.assign(material, was)
        material.needsUpdate = true
      }
      this.saved.clear()
    }

    // What doesn't change with the sliders: the cut surfaces, the seams, the piece that slides.
    buildSurface() {
      const {caps, piece} = this.files
      const r = this.p.preview.result
      const t = this.viewer.theme
      disposeChildren(this.slideGroup)
      if (this.arrow) disposeTree(this.arrow)
      this.dropSurfaceMaterials()
      const track = (material, token) => this.track(material, token, "surface")
      const capsGeometry = new THREE.BufferGeometry()
      capsGeometry.setAttribute("position", new THREE.BufferAttribute(caps, 3))
      capsGeometry.computeVertexNormals()
      this.caps = new THREE.Mesh(
        capsGeometry,
        track(new THREE.MeshStandardMaterial({color: t.tint.clone(), transparent: true, opacity: 0.55, side: THREE.DoubleSide, depthWrite: false, roughness: 0.6, metalness: 0, clippingPlanes: [this.viewer.plane]}), "tint"),
      )
      this.caps.renderOrder = 60
      this.caps.raycast = () => {}
      // The piece itself, shown only while it slides.
      if (piece?.length === this.prep.F) {
        const index = []
        for (let f = 0; f < piece.length; f++) if (piece[f]) index.push(3 * f, 3 * f + 1, 3 * f + 2)
        const g = sharedGeometry(this.prep.geometry, new THREE.BufferAttribute(new Uint32Array(index), 1))
        const color = this.entry.meshes[0].material.color?.clone() || t.tint.clone()
        this.slidePiece = new THREE.Mesh(g, track(new THREE.MeshStandardMaterial({color, roughness: 0.55, metalness: 0, clippingPlanes: [this.viewer.plane]})))
        this.slidePiece.raycast = () => {}
        this.slidePiece.visible = false
        this.slideGroup.add(this.slidePiece)
      } else this.slidePiece = null
      // Python's seams: the ones the cut follows in tint, the ones it added dashed.
      const seams = r.seams || []
      const solid = seams.filter(s => !s.added).flatMap(s => polyline(s.points, true))
      const added = seams.filter(s => s.added).flatMap(s => polyline(s.points, true))
      const over = {over: true, scope: "surface"}
      this.seamLines = this.lineSet("tint", 3, solid, over)
      this.addedLines = this.lineSet("note", 2.5, added, {...over, dashed: true})
      this.guides = this.lineSet("surface", 1, [], {...over, opacity: 0.75})
      this.base = this.lineSet("tint", 2.5, [], over)
      this.top = this.lineSet("tint", 2, [], over)
      this.mouth = this.lineSet("label", 1.5, [], {...over, dashed: true, opacity: 0.85})
      this.plug = new THREE.Mesh(
        new THREE.BufferGeometry(),
        track(new THREE.MeshStandardMaterial({color: t.tint.clone(), transparent: true, opacity: 0.6, side: THREE.DoubleSide, depthWrite: false, roughness: 0.5, metalness: 0, clippingPlanes: [this.viewer.plane]}), "tint"),
      )
      this.plug.renderOrder = 62
      this.plug.raycast = () => {}
      this.slideGroup.add(this.caps, this.plug, ...[this.seamLines, this.addedLines, this.guides, this.base, this.top, this.mouth].flatMap(s => s.objects))
      // The primary cut's middle, where the arrow stands.
      const primary = seams.find(s => s.primary)
      const range = r.caps.ranges?.[primary?.cap ?? 0] || [0, caps.length / 9]
      this.centre = capCentre(caps, range[0], range[1])
      this.capArea = primary?.cap_mm2 || 0
      this.arrow = buildArrow(this.viewer, track)
      this.surfaceGroup.add(this.arrow)
    }

    // The params as the sliders have them now: the server's, with live drags over them.
    params() {
      const r = this.p?.preview?.result
      const p = {...(this.p?.params || {}), ...this.live}
      const auto = r?.auto || {}
      const stops = r?.stops || []
      // Area is a stop number while it drags and in the server's `stop`; the plugin's param is
      // a share of the cut, taken to the nearest stop.
      let stop
      if (this.live.area != null) stop = clamp(Math.round(+this.live.area), 1, stops.length || 6)
      else if (+p.stop > 0) stop = +p.stop
      else if (+p.area > 0 && stops.length) stop = stops.reduce((b, s) => (Math.abs(s.area_pct - p.area) < Math.abs(b.area_pct - p.area) ? s : b)).stop
      else stop = auto.stop || 3
      const plugOn = SIDES.includes(p.plug_on) ? p.plug_on : SIDES.includes(auto.plug_on) ? auto.plug_on : "piece"
      return {
        fill: p.fill === "planar" || p.fill === "bulge" ? p.fill : auto.fill || "bulge",
        stop,
        height: +p.height > 0 ? +p.height : +auto.height || 2,
        taper: Number.isFinite(+p.taper) && p.taper !== "" && p.taper != null ? +p.taper : auto.taper ?? 10,
        tolerance: +p.tolerance > 0 ? +p.tolerance : +auto.tolerance || 0.2,
        plugOn,
      }
    }

    // The panel's sliders while they drag: {name, value}, ahead of the server.
    setLive({name, value} = {}) {
      if (!this.on || !name) return
      this.live[name] = name === "fill" || name === "plug_on" ? String(value) : Number(value)
      if (this.step !== "mark") this.drawSurface()
    }

    // The plug, its socket's mouth, the stop rings and the arrow from the fit field.
    drawSurface() {
      if (!this.files || !this.p?.preview?.result || this.step === "mark") return
      const r = this.p.preview.result
      const f = r.field
      const [nx, ny] = f.size
      const n = nx * ny
      const field = this.files.field
      if (field.length < 4 * n) return
      const inset = field.subarray(0, n), height = field.subarray(n, 2 * n)
      const lift = liftOf(f)
      const at = (p, z) => lift(p[0], p[1], z)
      const cap = p => at(p, mesh.contourAt(height, nx, p))
      const {fill, stop, height: hp, taper, tolerance, plugOn} = this.params()
      const bulge = fill === "bulge"
      this.surfaceGroup.visible = true
      // What this pass drew, for the viewer tests: polylines and plug triangles.
      const drawn = (this.drawn = {rings: 0, base: 0, top: 0, mouth: 0, plug: 0, stop, fill, plugOn, height: hp})
      // The six stops as faint guides on the cut, AIMIA's nested rings.
      const rings = []
      for (const s of r.stops || []) {
        for (const line of mesh.contour(inset, nx, ny, s.t)) {
          rings.push(...segments(line.map(cap)))
          drawn.rings++
        }
      }
      this.guides.set(bulge ? rings : [])
      const s = (r.stops || []).find(x => x.stop === stop)
      if (!bulge || !s) {
        for (const set of [this.base, this.top, this.mouth]) set.set([])
        this.plug.visible = false
      } else {
        const tan = Math.tan(THREE.MathUtils.degToRad(taper))
        const g = tolerance / Math.cos(THREE.MathUtils.degToRad(taper))
        // The land: the cut's mean height under the plug, flattened as the cut flattens it.
        let sum = 0, cnt = 0
        for (let i = 0; i < n; i++) if (inset[i] >= s.t) (sum += height[i]), cnt++
        const land = cnt ? sum / cnt : 0
        const sign = plugOn === "piece" ? -1 : 1
        const ring = (level, z, name) => {
          const lines = mesh.contour(inset, nx, ny, level)
          drawn[name] = lines.length
          return lines.flatMap(line => segments(line.map(p => at(p, z))))
        }
        this.base.set(ring(s.t, land, "base"))
        this.mouth.set(ring(s.t - g, land, "mouth"))
        this.top.set(ring(s.t + hp * tan, land + sign * hp, "top"))
        drawn.plug = setPlug(this.plug.geometry, inset, nx, ny, s.t, tan, hp, land, sign, lift)
        this.plug.visible = drawn.plug > 0
      }
      this.drawArrow(bulge, plugOn, f.d)
      this.viewer.requestRender()
    }

    drawArrow(bulge, plugOn, d) {
      const a = this.arrow
      if (!a) return
      a.visible = bulge && !!this.centre && this.step !== "cut"
      if (!a.visible) return
      const dir = new THREE.Vector3(...d).normalize().multiplyScalar(plugOn === "piece" ? -1 : 1)
      const length = clamp(0.9 * Math.sqrt(this.capArea || 40), 5, 16)
      a.position.set(...this.centre)
      a.quaternion.setFromUnitVectors(new THREE.Vector3(0, 1, 0), dir)
      a.scale.setScalar(length)
      a.userData.tip = new THREE.Vector3(...this.centre).addScaledVector(dir, length)
    }

    // Taps on the arrow put the plug on the other side.
    flip() {
      const r = this.p?.preview?.result
      const {plugOn} = this.params()
      const other = plugOn === "piece" ? "rest" : "piece"
      const room = (r?.stops || []).some(s => (s.max_height?.[other] || 0) > 0)
      if (!room) return this.viewer.notify(other === "piece" ? "No room for a plug on the piece" : "No room for a plug on what stays", "info", 2600)
      this.live.plug_on = other
      this.drawSurface()
      navigator.vibrate?.(10)
      this.onFlip?.({plug_on: other})
    }

    arrowAt(x, y) {
      const a = this.arrow
      if (!a?.visible || !this.mesh) return false
      const from = this.screen(this.centre)
      const to = this.screen(a.userData.tip.toArray())
      if (!from || !to) return false
      return segmentDistance(x, y, from, to) <= ARROW_PX
    }

    startSlide() {
      if (this.viewer.reduceMotion.matches || !this.slidePiece) return
      this.slide = {start: performance.now()}
      this.slidePiece.visible = true
      this.viewer.requestRender()
    }

    // Per frame from renderFrame: true while the piece slides.
    tick(now) {
      if (!this.slide || !this.on) return false
      const k = (now - this.slide.start) / SLIDE_MS
      const d = this.p?.preview?.result?.pull
      if (k >= 1 || !d) {
        this.slide = null
        this.slideGroup.position.set(0, 0, 0)
        if (this.slidePiece) this.slidePiece.visible = false
        this.drawSurface()
        return false
      }
      const out = SLIDE_MM * Math.sin(Math.PI * k)
      this.slideGroup.position.set(d[0] * out, d[1] * out, d[2] * out)
      return true
    }

    // ---- drawing step 1 ----------------------------------------------------------------------

    draw() {
      if (!this.on || !this.prep || !this.mesh) return
      const mark = this.step === "mark"
      this.markGroup.visible = mark
      if (mark) {
        this.surfaceGroup.visible = false
        this.drawPiece()
        this.drawLines()
      } else this.drawSurface()
      this.syncHandles()
      this.renderRow()
      this.viewer.requestRender()
    }

    drawPiece() {
      const {geometry, F} = this.prep
      if (!this.film || this.film.geometry.userData.source !== geometry) {
        if (this.film) {
          disposeShared(this.film)
          this.film.material.dispose()
          this.materials = this.materials.filter(m => m.material !== this.film.material)
        }
        this.film = new THREE.Mesh(
          sharedGeometry(geometry),
          this.track(new THREE.MeshBasicMaterial({color: this.viewer.theme.tint.clone(), transparent: true, opacity: PIECE_ALPHA, depthWrite: false, side: THREE.DoubleSide, polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -2, clippingPlanes: [this.viewer.plane]}), "tint"),
        )
        this.film.raycast = () => {}
        this.film.renderOrder = 50
        this.markGroup.add(this.film)
      }
      const mask = this.mask
      let count = 0
      if (mask) for (let f = 0; f < F; f++) count += mask[f]
      const index = new Uint32Array(3 * count)
      if (mask) for (let f = 0, k = 0; f < F; f++) if (mask[f]) (index[k++] = 3 * f), (index[k++] = 3 * f + 1), (index[k++] = 3 * f + 2)
      this.film.geometry.setIndex(new THREE.BufferAttribute(index, 1))
      this.film.geometry.setDrawRange(0, index.length)
      this.film.visible = count > 0
    }

    // The seam round the piece, or the curve and its points; Generating's added seams dashed.
    drawLines() {
      const {tree, position, g} = this.prep
      this.seam ||= this.lineSet("tint", 3, [], {through: true, parent: this.markGroup})
      this.liveLine ||= this.lineSet("tint", 2, [], {opacity: 0.7, through: true, parent: this.markGroup})
      this.preSeams ||= this.lineSet("note", 2.5, [], {dashed: true, through: true, parent: this.markGroup})
      if (this.method === "tap") this.seam.set(this.mask ? Array.from(parts.outlines(tree, position, this.mask)) : [])
      else {
        const out = []
        for (const l of this.loops) {
          const pts = l.path.map(v => mesh.vertex(g, v))
          out.push(...segments(pts, l.closed))
        }
        this.seam.set(out)
      }
      // Generating's seams, while the marking is still the one it ran on.
      const r = this.p?.preview?.result
      const fresh = r && this.p.fresh && !this.dirty
      this.preSeams.set(fresh ? (r.seams || []).filter(s => s.added).flatMap(s => polyline(s.points, true)) : [])
      this.drawLive()
    }

    drawLive() {
      const h = this.hover
      this.liveLine?.set(h?.path ? segments(h.path.map(v => mesh.vertex(this.prep.g, v))) : [])
    }

    // A line set: on the surface (depth-tested, `through` adds a faint pass that shows it
    // through the part) or `over` everything. set(points) takes segment endpoints, flat.
    lineSet(color, width, points, {dashed = false, opacity = 1, through = false, over = false, parent = null, scope = "mark"} = {}) {
      const front = this.lineObject(color, width, {dashed, opacity, depthTest: !over, scope})
      const back = through ? this.lineObject(color, Math.max(1, width - 1), {dashed, opacity: 0.3 * opacity, depthTest: false, scope}) : null
      if (back) back.renderOrder = front.renderOrder - 1
      const objects = [front, back].filter(Boolean)
      const set = {
        objects,
        set: pts => {
          const empty = !pts.length
          const geometry = new LineSegmentsGeometry()
          if (!empty) geometry.setPositions(pts instanceof Float32Array ? pts : new Float32Array(pts))
          objects[0].geometry.dispose()
          for (const o of objects) {
            o.geometry = geometry
            o.visible = !empty
            if (!empty && dashed) o.computeLineDistances()
          }
        },
      }
      parent?.add(...objects)
      set.set(points)
      return set
    }

    lineObject(color, width, {dashed, opacity, depthTest, scope}) {
      const material = this.track(
        new LineMaterial({color: this.color(color), linewidth: width, transparent: opacity < 1 || !depthTest, opacity, depthTest, depthWrite: false, dashed, dashSize: 1.2, gapSize: 0.8, clippingPlanes: [this.viewer.plane]}),
        color,
        scope,
      )
      if (depthTest) biasDepth(material, `split-${dashed ? "dash" : "line"}`)
      this.viewer.renderer.getDrawingBufferSize(material.resolution).divideScalar(this.viewer.renderer.getPixelRatio())
      const line = new LineSegments2(new LineSegmentsGeometry(), material)
      line.raycast = () => {}
      line.frustumCulled = false
      line.renderOrder = depthTest ? 72 : 74
      return line
    }

    // Materials by the token they're drawn in, so a theme change repaints them. Step 2's go
    // with each preview.
    track(material, token = null, scope = "mark") {
      this.materials.push({material, token, scope})
      return material
    }

    dropSurfaceMaterials() {
      for (const m of this.materials) if (m.scope === "surface") m.material.dispose()
      this.materials = this.materials.filter(m => m.scope !== "surface")
    }

    color(token) {
      const t = this.viewer.theme
      if (token === "tint") return t.tint.clone()
      if (token === "label") return t.labelColor.clone()
      if (token === "fail") return t.fail.clone()
      if (token === "note") return cssColor("--k-note", "#1467C2")
      if (token === "surface") return t.surface.clone()
      return new THREE.Color(0xffffff)
    }

    onTheme() {
      for (const {material, token} of this.materials) if (token) material.color.copy(this.color(token))
      this.viewer.requestRender()
    }

    // ---- handles over the view: seeds, points, where it holds, refusals ------------------------

    // What gets a handle, each {key, kind, at (part frame), ...}.
    handleList() {
      const out = []
      if (!this.prep) return out
      const r = this.p?.preview?.result
      const mark = this.step === "mark"
      if (mark && this.method === "tap") for (const s of this.seeds) out.push({key: `s${s.id}`, kind: s.keep ? "keep" : "take", at: s.at, seed: s.id})
      if (mark && this.method === "draw") {
        const g = this.prep.g
        this.loops.forEach((l, li) =>
          l.points.forEach((p, i) => out.push({key: `p${li}.${i}`, kind: i === 0 && !l.closed ? "first" : "point", at: mesh.vertex(g, p.v), loop: li, index: i})),
        )
        if (this.side) out.push({key: "side", kind: "side", at: this.side.at})
        if (this.walk) {
          const c = this.prep.g.cen
          const f = this.walk.mid
          out.push({key: "held", kind: "held", at: [c[3 * f], c[3 * f + 1], c[3 * f + 2]]})
        }
      }
      const refused = r && r.ok === false && r.refusal?.where
      const fresh = this.p?.fresh && !this.dirty
      if (refused && fresh) r.refusal.where.forEach((at, i) => out.push({key: `w${i}`, kind: "where", at}))
      return out
    }

    syncHandles() {
      const list = this.handleList()
      const els = (this.handleEls ||= new Map())
      const keep = new Set(list.map(x => x.key))
      for (const [k, el] of els) {
        if (keep.has(k)) continue
        el.remove()
        els.delete(k)
      }
      for (const item of list) {
        let el = els.get(item.key)
        if (!el) {
          el = h("div", {class: "cv-split-handle", role: "button"})
          el.innerHTML = '<span class="cv-split-dot"></span>'
          this.bindHandle(el)
          this.handles.append(el)
          els.set(item.key, el)
        }
        el.dataset.kind = item.kind
        el.classList.toggle("cv-split-closing", item.kind === "first" && !!this.hover?.closing)
        el.item = item
        const glyph = item.kind === "take" ? "plus-circle" : item.kind === "keep" ? "minus-circle" : null
        if (el.dataset.glyph !== (glyph || "")) {
          el.dataset.glyph = glyph || ""
          el.firstChild.innerHTML = glyph ? icon(glyph) : ""
        }
        el.setAttribute(
          "aria-label",
          {take: "Taken off here", keep: "Kept here", first: "First point: tap to close the curve", point: "Point", side: "This side comes off", held: "Still attached here", where: "Here"}[item.kind],
        )
      }
      this.seenKey = null
    }

    bindHandle(el) {
      const move = d => {
        d.error = null
        const hit = this.hitAt(...d.at)
        if (!hit) return
        const remember = () => {
          if (d.remembered) return
          this.remember()
          d.remembered = true
        }
        if (d.item.seed != null) this.moveSeed(d.item.seed, hit, remember)
        else d.error = this.movePoint(d.item.loop, d.item.index, hit, remember)
      }
      el.addEventListener("pointerdown", e => {
        const item = el.item
        if (!item || !this.usable() || this.step !== "mark" || e.button > 0) return
        if (!["take", "keep", "first", "point"].includes(item.kind)) return
        e.stopPropagation()
        e.preventDefault()
        el.setPointerCapture?.(e.pointerId)
        this.drag = {id: e.pointerId, el, item, x: e.clientX, y: e.clientY, moved: false, shift: e.shiftKey, alt: e.altKey, t: performance.now()}
      })
      el.addEventListener("pointermove", e => {
        const d = this.drag
        if (!d || d.id !== e.pointerId) return
        e.stopPropagation()
        if (!d.moved && Math.hypot(e.clientX - d.x, e.clientY - d.y) < SLOP_PX) return
        if (!d.moved) {
          d.moved = true
          el.classList.add("cv-split-dragging")
        }
        d.at = [e.clientX, e.clientY]
        if (d.frame) return
        d.frame = requestAnimationFrame(() => {
          d.frame = null
          if (this.drag === d) move(d)
        })
      })
      const end = e => {
        const d = this.drag
        if (!d || d.id !== e.pointerId) return
        e.stopPropagation()
        cancelAnimationFrame(d.frame)
        if (d.moved && e.type === "pointerup") {
          d.at = [e.clientX, e.clientY]
          move(d)
          if (d.error) this.viewer.notify(d.error, "error", 3600)
        }
        this.drag = null
        el.classList.remove("cv-split-dragging")
        if (d.moved || e.type !== "pointerup" || performance.now() - d.t > TAP_MS) return
        // A tap on the first point closes the curve; on another handle it's a tap on the part
        // there, so points can sit closer together than the handles are wide.
        const open = this.openLoop()
        if (d.item.kind === "first" && open?.points.length >= 3) return this.closeCurve(d.alt)
        this.tap(e.clientX, e.clientY, {shift: d.shift, alt: d.alt})
      }
      el.addEventListener("pointerup", end)
      el.addEventListener("pointercancel", end)
    }

    // Which handles the part hides, by a ray from the eye, once per drawn frame the camera or
    // the part moved.
    beforeRender() {
      if (!this.on || !this.prep || !this.mesh || !this.handleEls?.size) return
      this.viewer.objects.root.updateMatrixWorld()
      const eye = this.viewer.camera.position.clone().applyMatrix4(this.mesh.matrixWorld.clone().invert())
      const key = `${eye.toArray().map(x => x.toFixed(3))}|${this.handleEls.size}|${this.mesh.id}|${this.step}`
      if (key === this.seenKey) return
      this.seenKey = key
      const {bvh, position, tree} = this.prep
      const slack = 0.01 * tree.diag
      const at = new THREE.Vector3()
      for (const el of this.handleEls.values()) {
        at.fromArray(el.item.at)
        const dist = at.distanceTo(eye)
        const hit = parts.raycast(bvh, position, eye, at.clone().sub(eye).divideScalar(dist || 1))
        el.seen = !hit || hit.t >= dist - slack
      }
    }

    // Per drawn frame: the handles follow the camera.
    place(w, hgt) {
      if (!this.on) return
      for (const {material} of this.materials) material.resolution?.set(w, hgt)
      if (!this.handleEls || !this.mesh) return
      for (const el of this.handleEls.values()) {
        const at = el.seen !== false ? this.screen(el.item.at) : null
        el.hidden = !at
        if (at) el.style.transform = `translate(${Math.round(at.x)}px, ${Math.round(at.y)}px) translate(-50%, -50%)`
      }
    }

    // A point in the part's frame on screen, in px of the viewer, or null when it's behind the
    // camera or cut away by the section.
    screen(local) {
      const v = this.viewer
      if (!this.mesh) return null
      const world = new THREE.Vector3().fromArray(local).applyMatrix4(this.mesh.matrixWorld)
      if (v.state.section && v.plane.distanceToPoint(world) < -1e-3) return null
      const p = world.clone().project(v.camera)
      if (p.z > 1) return null
      const {clientWidth: w, clientHeight: hgt} = v.root
      return {x: ((p.x + 1) / 2) * w, y: ((1 - p.y) / 2) * hgt}
    }

    // Flies to where a closed curve still holds on.
    showAttached() {
      if (!this.walk || !this.mesh) return
      const c = this.prep.g.cen, f = this.walk.mid
      const at = new THREE.Vector3(c[3 * f], c[3 * f + 1], c[3 * f + 2]).applyMatrix4(this.mesh.matrixWorld)
      const size = 0.35 * this.prep.tree.diag
      this.viewer.fit(null, new THREE.Box3().setFromCenterAndSize(at, new THREE.Vector3(size, size, size)))
    }

    // ---- picking and the pointer ---------------------------------------------------------------

    usable() {
      return this.on && !!this.prep && !!this.mesh && !this.p?.busy && this.step !== "cut"
    }

    // The part's face under a point on screen: {face, point} in its own frame, or null.
    hitAt(clientX, clientY) {
      if (!this.usable()) return null
      const v = this.viewer
      const rect = v.renderer.domElement.getBoundingClientRect()
      const ndc = new THREE.Vector2(((clientX - rect.left) / rect.width) * 2 - 1, -((clientY - rect.top) / rect.height) * 2 + 1)
      v.raycaster.setFromCamera(ndc, v.camera)
      v.objects.root.updateMatrixWorld()
      if (!this.mesh.visible || !this.entry.group.visible) return null
      const m = this.mesh.matrixWorld
      const inv = m.clone().invert()
      const origin = v.raycaster.ray.origin.clone().applyMatrix4(inv)
      const dir = v.raycaster.ray.direction.clone().transformDirection(inv)
      const clip = v.state.section ? v.plane : null
      const p = new THREE.Vector3()
      const accept = clip ? (f, t) => clip.distanceToPoint(p.copy(dir).multiplyScalar(t).add(origin).applyMatrix4(m)) >= -1e-3 : null
      const hit = parts.raycast(this.prep.bvh, this.prep.position, origin, dir, accept)
      return hit && {face: hit.face, point: hit.point}
    }

    // Whether the part hides a point of it from the camera.
    inSight(local) {
      const eye = this.viewer.camera.position.clone().applyMatrix4(this.mesh.matrixWorld.clone().invert())
      const at = new THREE.Vector3().fromArray(local)
      const dist = at.distanceTo(eye)
      const hit = parts.raycast(this.prep.bvh, this.prep.position, eye, at.sub(eye).divideScalar(dist || 1))
      return !hit || hit.t >= dist - 0.01 * this.prep.tree.diag
    }

    nearFirst(loop, x, y) {
      const r = this.viewer.root.getBoundingClientRect()
      const first = mesh.vertex(this.prep.g, loop.points[0].v)
      const at = this.screen(first)
      return !!at && Math.hypot(at.x - (x - r.left), at.y - (y - r.top)) <= CLOSE_PX && this.inSight(first)
    }

    // The drawn segment a tap lands on, in sight: {loop, after} (the point it follows), or null.
    lineAt(x, y) {
      const r = this.viewer.root.getBoundingClientRect()
      const px = x - r.left, py = y - r.top
      const g = this.prep.g
      const near = []
      this.loops.forEach((l, li) => {
        l.segs.forEach((seg, si) => {
          if (!seg) return
          let a = this.screen(mesh.vertex(g, seg[0]))
          for (let k = 1; k < seg.length; k++) {
            const b = this.screen(mesh.vertex(g, seg[k]))
            const d = a && b ? segmentDistance(px, py, a, b) : Infinity
            if (d < LINE_PX) near.push({d, loop: li, after: si, v: seg[k]})
            a = b
          }
        })
      })
      near.sort((p, q) => p.d - q.d)
      for (const c of near.slice(0, 8)) {
        if (!this.inSight(mesh.vertex(g, c.v))) continue
        // Right on a point is the point's own.
        const l = this.loops[c.loop]
        const ends = [l.points[c.after], l.points[(c.after + 1) % l.points.length]]
        if (ends.some(p => {
          const s = this.screen(mesh.vertex(g, p.v))
          return s && Math.hypot(s.x - px, s.y - py) < CLOSE_PX
        }))
          return null
        return {loop: c.loop, after: c.after}
      }
      return null
    }

    bindPointer() {
      const v = this.viewer
      const canvas = v.renderer.domElement
      const signal = v.unbind.signal
      const fingers = new Set()
      canvas.addEventListener(
        "pointerdown",
        e => {
          fingers.add(e.pointerId)
          if (!this.on) return
          if (this.press || fingers.size > 1) return this.cancelPress()
          if (e.pointerType !== "touch" && e.button !== 0) return
          const press = {id: e.pointerId, x: e.clientX, y: e.clientY, t: performance.now(), touch: e.pointerType === "touch", shift: e.shiftKey, alt: e.altKey}
          this.press = press
          if (press.touch && this.step === "mark" && this.method === "tap") press.timer = setTimeout(() => this.longPress(press), KEEP_MS)
        },
        {signal},
      )
      canvas.addEventListener(
        "pointermove",
        e => {
          if (!this.on) return
          const press = this.press
          if (press && e.pointerId === press.id) {
            if (Math.hypot(e.clientX - press.x, e.clientY - press.y) > SLOP_PX) this.cancelPress()
            return
          }
          if (e.pointerType === "touch" || e.buttons) return
          this.mouse = {x: e.clientX, y: e.clientY, alt: e.altKey}
          if (this.hoverFrame) return
          this.hoverFrame = requestAnimationFrame(() => {
            this.hoverFrame = null
            this.hoverAt()
          })
        },
        {signal},
      )
      const up = e => {
        fingers.delete(e.pointerId)
        const press = this.press
        if (!press || e.pointerId !== press.id) return
        this.press = null
        clearTimeout(press.timer)
        // A press that turned the view, however little, marks nothing.
        if (e.type !== "pointerup" || press.held || performance.now() - press.t > TAP_MS || v.controls.moved(e.pointerId)) return
        this.tap(e.clientX, e.clientY, press)
      }
      canvas.addEventListener("pointerup", up, {signal})
      canvas.addEventListener("pointercancel", up, {signal})
      canvas.addEventListener(
        "pointerleave",
        () => {
          this.mouse = null
          if (this.hover) {
            this.hover = null
            this.drawLive()
            this.syncHandles()
            this.viewer.requestRender()
          }
        },
        {signal},
      )
      // The marking reaches the server before a click elsewhere (Continue) does.
      document.addEventListener("pointerdown", e => this.on && this.dirty && !v.root.contains(e.target) && this.flush(), {capture: true, signal})
    }

    cancelPress() {
      const press = this.press
      if (!press) return
      this.press = null
      clearTimeout(press.timer)
    }

    longPress(press) {
      if (this.press !== press || !this.usable() || this.step !== "mark") return
      press.held = true
      const hit = this.hitAt(press.x, press.y)
      if (hit) this.tapAt(hit, this.sign !== "keep")
    }

    tap(x, y, press) {
      if (!this.usable()) return
      if (this.step !== "mark") {
        const r = this.viewer.root.getBoundingClientRect()
        if (this.arrowAt(x - r.left, y - r.top)) this.flip()
        return
      }
      const hit = this.hitAt(x, y)
      if (this.method === "tap") {
        if (!hit) return
        return this.tapAt(hit, (this.sign === "keep") !== press.shift)
      }
      if (!hit) return
      this.clickDraw(hit, press.alt || !this.snap(), x, y)
    }

    // Desktop: the cursor says what a click does; in Draw the segment from the last point to
    // the cursor follows it, routed once a frame.
    hoverAt() {
      const m = this.mouse
      const before = this.hover
      this.hover = null
      let cursor = ""
      if (m && this.usable()) {
        const r = this.viewer.root.getBoundingClientRect()
        const open = this.step === "mark" && this.method === "draw" && this.openLoop()
        const hit = this.step === "mark" ? this.hitAt(m.x, m.y) : null
        if (this.step !== "mark") cursor = this.arrowAt(m.x - r.left, m.y - r.top) ? "pointer" : ""
        else if (hit) cursor = "crosshair"
        const g = this.prep.g
        const crease = this.snap() && !m.alt
        if (open && hit && (!crease || g.valley)) {
          const closing = open.points.length >= 3 && this.nearFirst(open, m.x, m.y)
          const v = closing ? open.points[0].v : mesh.nearestCorner(g, hit.face, hit.point)
          const path = mesh.route(g, open.points.at(-1).v, v, {crease})
          if (path) this.hover = {path, closing}
          if (closing) cursor = "pointer"
        }
      }
      this.viewer.renderer.domElement.style.cursor = cursor
      if (before || this.hover) {
        this.drawLive()
        if (!!before?.closing !== !!this.hover?.closing) this.syncHandles()
        this.viewer.requestRender()
      }
    }

    // ---- keys ----------------------------------------------------------------------------------

    // The viewer passes every key here first while the mode is on; true when it was taken.
    key(e) {
      if (!this.on) return false
      if (e.target.closest?.("input:not([type=range]), textarea, select, [contenteditable]")) return false
      const mod = e.metaKey || e.ctrlKey
      if (mod && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "z") {
        if (this.step === "mark") this.undo()
        return true
      }
      if (e.key === "Alt" && this.mouse) {
        this.mouse.alt = true
        this.hoverAt()
        return false
      }
      if (mod || e.altKey) return false
      switch (e.key) {
        case "Escape":
          if (this.viewer.ui.hasPopover()) return false
          this.close()
          return true
        case "Enter":
          if (this.step !== "mark") return false
          if (this.method === "draw" && this.openLoop()) this.closeCurve()
          else this.proceed()
          return true
        case "Backspace":
        case "Delete":
          if (this.step !== "mark") return false
          this.removeLast()
          return true
        case "[":
          this.resize(-1)
          return true
        case "]":
          this.resize(1)
          return true
        case "k":
        case "K":
          this.close()
          return true
      }
      return false
    }

    // ---- the bar over the view ---------------------------------------------------------------

    buildUI() {
      const v = this.viewer
      this.note = h("span", {class: "cv-note"})
      const button = (id, glyph, label, fn) => {
        const b = iconButton(glyph, label)
        b.id = `viewer-split-${id}`
        b.title = label
        b.addEventListener("click", fn)
        return b
      }
      this.smaller = button("smaller", "minus", "Smaller", () => this.resize(-1))
      this.bigger = button("bigger", "plus", "Bigger", () => this.resize(1))
      this.undoBtn = button("undo", "arrow-uturn-left", "Undo", () => this.undo())
      this.clearBtn = button("clear", "trash", "Clear", () => this.clear())
      this.closeBtn = textButton("Close curve", {variant: "gray", cls: "cv-split-close"})
      this.closeBtn.id = "viewer-split-close"
      this.closeBtn.addEventListener("click", () => this.closeCurve())
      this.row = h("div", {class: "cv-row cv-mode cv-split", role: "group", "aria-label": "Split off", id: "viewer-split-row", hidden: ""}, [
        this.note,
        this.smaller,
        this.bigger,
        this.closeBtn,
        this.undoBtn,
        this.clearBtn,
      ])
      const dock = v.root.querySelector(".cv-dock")
      dock?.insertBefore(this.row, dock.querySelector(".cv-top"))
      this.handles = h("div", {class: "cv-split-handles", id: "viewer-split-handles"})
      this.handleEls = new Map()
      v.root.append(this.handles)
    }

    renderRow() {
      if (!this.row) return
      this.row.hidden = !this.on || this.step !== "mark"
      if (this.row.hidden) return
      const p = this.p || {}
      const ready = !!this.prep && !p.busy
      const compact = !this.viewer.ui.isWide()
      const tap = this.method === "tap"
      const open = this.openLoop()
      for (const b of [this.smaller, this.bigger]) {
        b.hidden = !compact || !tap
        b.disabled = !ready || !this.seeds.some(s => !s.keep)
      }
      this.closeBtn.hidden = !compact || tap || !open || open.points.length < 3
      this.undoBtn.hidden = this.clearBtn.hidden = !compact
      this.undoBtn.disabled = !ready || !this.history.length
      this.clearBtn.disabled = !ready || (tap ? !this.seeds.length : !this.loops.length)
      this.note.textContent = this.noteText()
      this.row.classList.toggle("cv-split-error", !!this.broken || this.crossed)
    }

    noteText() {
      const p = this.p || {}
      if (this.broken) return this.broken
      if (!this.prep) return PREPARING
      if (p.busy) return GENERATING
      const name = this.entry?.row.name || "the part"
      if (this.method === "tap") {
        const info = this.info
        if (!info) return COARSE ? "Tap the piece you want off · hold what stays" : "Click the piece you want off · ⇧-click what stays"
        if (info.share > 0.999) return `That's all of ${name}: tap what stays`
        return `Piece ${info.size.map(fmt).join(" × ")} mm · ${pct(info.share)} of ${name}`
      }
      const open = this.openLoop()
      if (!this.loops.length) return COARSE ? "Tap along the surface to draw a closed curve" : "Click along the surface to draw a closed curve"
      if (open) return open.points.length >= 3 ? (COARSE ? "Tap the first point to close the curve" : "Click the first point or press Enter to close") : `${open.points.length} point${open.points.length === 1 ? "" : "s"} · keep going round`
      if (this.crossed) return "These curves don't divide it in two: undo one"
      if (this.attached) return "Still attached: Continue adds the cuts it needs"
      return COARSE ? "Comes off in one piece · tap a side to choose it" : "Comes off in one piece · click a side to choose it"
    }

    destroy() {
      this.cancelPress()
      clearTimeout(this.sendTimer)
      clearTimeout(this.prepTimer)
      cancelAnimationFrame(this.hoverFrame)
      this.restore()
      this.group.removeFromParent()
      disposeChildren(this.markGroup)
      disposeChildren(this.slideGroup)
      if (this.arrow) disposeTree(this.arrow)
      for (const {material} of this.materials) material.dispose()
      this.materials = []
    }
  }

  // ---- pieces ---------------------------------------------------------------------------------

  // A loop's segments, each from `reuse(i)` when it gives one, else routed afresh, then the
  // loop finished. Segment i runs from point i to the next.
  function routed(loop, g, snap, reuse = () => null) {
    const n = loop.points.length
    const segs = []
    for (let i = 0; i < (loop.closed ? n : n - 1); i++) {
      const next = loop.points[(i + 1) % n]
      segs[i] = reuse(i) || mesh.route(g, loop.points[i].v, next.v, {crease: snap && !next.plain})
      if (!segs[i]) return {...loop, segs, path: loop.points.map(p => p.v), error: "Those points are on separate bodies."}
    }
    return finish({...loop, segs}, g)
  }

  // The loop's path from its segments, with the hygiene rules of seams.route: spurs cancelled,
  // and no vertex twice; a closed loop may retrace at most BACKTRACK of itself.
  function finish(loop, g) {
    const n = loop.points.length
    const chain = []
    const count = loop.closed ? n : n - 1
    for (let i = 0; i < count; i++) {
      const seg = loop.segs[i]
      if (!seg) continue
      chain.push(...(i === 0 ? seg : seg.slice(1)))
    }
    if (!count) chain.push(loop.points[0].v)
    if (loop.closed && chain.length > 1 && chain[0] === chain[chain.length - 1]) chain.pop()
    const routedLength = mesh.pathLength(g, chain, loop.closed)
    const path = mesh.despur(chain, loop.closed)
    const out = {...loop, path, error: null}
    if (loop.closed) {
      const retraced = path.length >= 3 ? 1 - mesh.pathLength(g, path, true) / Math.max(routedLength, 1e-12) : 1
      if (path.length < 3 || retraced > mesh.BACKTRACK) return {...out, error: "The curve doubles back on itself."}
      if (mesh.repeated(path) >= 0) return {...out, error: "The curve crosses itself: undo the last point."}
      return out
    }
    if (mesh.repeated(path) >= 0) return {...out, error: "That would cross the curve: click somewhere else."}
    const last = loop.segs[count - 1]
    if (last && last.length > 2) {
      const lost = routedLength - mesh.pathLength(g, path)
      if (lost > mesh.BACKTRACK * mesh.pathLength(g, last)) return {...out, error: "That doubles back on the curve: click further along."}
    }
    return out
  }

  // A seeds-and-curve marking as a string, to tell the server's from this side's.
  function markKey(seeds, curve) {
    return JSON.stringify([seeds || [], curve || []])
  }

  function nearestStop(tree, list, area) {
    let best = 0, bd = Infinity
    list.forEach((v, i) => {
      const d = Math.abs(Math.log(tree.area[v] / area))
      if (d < bd) {
        bd = d
        best = i
      }
    })
    return best
  }

  // Segment endpoints along a polyline (pairs of points, flat), closed when asked.
  function segments(points, closed = false) {
    const out = []
    const n = points.length
    for (let i = 0; i + 1 < n + (closed && n > 2 ? 1 : 0); i++) {
      const a = points[i], b = points[(i + 1) % n]
      out.push(a[0], a[1], a[2], b[0], b[1], b[2])
    }
    return out
  }

  function polyline(points, closed) {
    return segments(points || [], closed)
  }

  // A field cell's grid coordinates and a height to the part's frame.
  function liftOf(f) {
    const [ox, oy, oz] = f.origin
    const [ux, uy, uz] = f.u
    const [vx, vy, vz] = f.v
    const [dx, dy, dz] = f.d
    const c = f.cell
    return (i, j, z) => {
      const x = (i + 0.5) * c, y = (j + 0.5) * c
      return [ox + x * ux + y * vx + z * dx, oy + x * uy + y * vy + z * dy, oz + x * uz + y * vz + z * dz]
    }
  }

  // The plug as a height field over the grid: the land under its footprint, rising at the
  // taper to its height (flat on top), along -d on the piece's side and +d on the rest's.
  function setPlug(geometry, inset, nx, ny, t, tan, height, land, sign, lift) {
    const n = nx * ny
    const z = new Float32Array(n)
    for (let i = 0; i < n; i++) z[i] = inset[i] < t ? 0 : tan > MIN_TAPER ? Math.min(height, (inset[i] - t) / tan) : height
    const index = []
    const used = new Int32Array(n).fill(-1)
    const pos = []
    const vid = k => {
      if (used[k] < 0) {
        used[k] = pos.length / 3
        pos.push(...lift(k % nx, Math.floor(k / nx), land + sign * z[k]))
      }
      return used[k]
    }
    for (let j = 0; j + 1 < ny; j++) {
      for (let i = 0; i + 1 < nx; i++) {
        const a = j * nx + i, b = a + 1, c = a + nx + 1, d = a + nx
        if (Math.max(inset[a], inset[b], inset[c], inset[d]) < t) continue
        const [va, vb, vc, vd] = [vid(a), vid(b), vid(c), vid(d)]
        index.push(va, vb, vc, va, vc, vd)
      }
    }
    geometry.setAttribute("position", new THREE.Float32BufferAttribute(pos, 3))
    geometry.setIndex(index)
    geometry.computeVertexNormals()
    geometry.computeBoundingSphere()
    return index.length / 3
  }

  // The area-weighted centre of triangles [start, start + count) of a caps buffer.
  function capCentre(caps, start, count) {
    let sx = 0, sy = 0, sz = 0, sa = 0
    for (let t = start; t < start + count; t++) {
      const o = 9 * t
      const ux = caps[o + 3] - caps[o], uy = caps[o + 4] - caps[o + 1], uz = caps[o + 5] - caps[o + 2]
      const wx = caps[o + 6] - caps[o], wy = caps[o + 7] - caps[o + 1], wz = caps[o + 8] - caps[o + 2]
      const a = Math.hypot(uy * wz - uz * wy, uz * wx - ux * wz, ux * wy - uy * wx) / 2
      sx += (a * (caps[o] + caps[o + 3] + caps[o + 6])) / 3
      sy += (a * (caps[o + 1] + caps[o + 4] + caps[o + 7])) / 3
      sz += (a * (caps[o + 2] + caps[o + 5] + caps[o + 8])) / 3
      sa += a
    }
    return sa > 0 ? [sx / sa, sy / sa, sz / sa] : null
  }

  // A unit arrow along +y from the origin: shaft and head, drawn over everything.
  function buildArrow(viewer, track) {
    const material = track(new THREE.MeshBasicMaterial({color: viewer.theme.labelColor.clone(), transparent: true, opacity: 0.92, depthTest: false, depthWrite: false}), "label")
    const shaft = new THREE.Mesh(new THREE.CylinderGeometry(0.022, 0.022, 0.78, 10).translate(0, 0.39, 0), material)
    const head = new THREE.Mesh(new THREE.ConeGeometry(0.075, 0.22, 16).translate(0, 0.89, 0), material)
    const foot = new THREE.Mesh(new THREE.SphereGeometry(0.05, 12, 8), material)
    const arrow = new THREE.Group()
    for (const m of [shaft, head, foot]) {
      m.raycast = () => {}
      m.renderOrder = 100000
      arrow.add(m)
    }
    arrow.visible = false
    return arrow
  }

  // A geometry over the part's own position and normal buffers (no copy), with its own index.
  function sharedGeometry(source, index = null) {
    const g = new THREE.BufferGeometry()
    g.setAttribute("position", source.attributes.position)
    if (source.attributes.normal) g.setAttribute("normal", source.attributes.normal)
    if (index) g.setIndex(index)
    g.userData.source = source
    g.boundingSphere = source.boundingSphere || (source.computeBoundingSphere(), source.boundingSphere)
    return g
  }

  // Disposing a geometry frees every buffer it holds; the part still draws with the shared ones.
  function disposeShared(m) {
    m.removeFromParent()
    const g = m.geometry
    g.deleteAttribute("position")
    g.deleteAttribute("normal")
    g.dispose()
  }

  function disposeChildren(group) {
    for (const child of [...group.children]) disposeTree(child)
  }

  function disposeTree(o) {
    o.removeFromParent()
    o.traverse(x => {
      if (x.geometry?.userData.source) {
        x.geometry.deleteAttribute("position")
        x.geometry.deleteAttribute("normal")
      }
      x.geometry?.dispose()
    })
  }

  // Lines on the surface lose the depth test to it half the time: pull them a hair closer.
  function biasDepth(material, key) {
    material.onBeforeCompile = shader => {
      shader.vertexShader = shader.vertexShader.replace("#include <fog_vertex>", "#include <fog_vertex>\n\tgl_Position.z -= 0.0006 * gl_Position.w;")
    }
    material.customProgramCacheKey = () => key
  }

  function cssColor(name, fallback) {
    const value = getComputedStyle(document.documentElement).getPropertyValue(name).trim()
    try {
      return new THREE.Color(value || fallback)
    } catch {
      return new THREE.Color(fallback)
    }
  }

  // The distance from (x, y) to the screen segment a-b.
  function segmentDistance(x, y, a, b) {
    const dx = b.x - a.x, dy = b.y - a.y
    const len = dx * dx + dy * dy
    const t = len ? clamp(((x - a.x) * dx + (y - a.y) * dy) / len, 0, 1) : 0
    return Math.hypot(x - (a.x + t * dx), y - (a.y + t * dy))
  }

  const round4 = p => p.map(x => Math.round(x * 1e4) / 1e4)
  const fmt = x => (x < 10 ? x.toFixed(1) : String(Math.round(x)))
  const pct = share => (share < 0.01 ? "<1%" : `${Math.round(share * 100)}%`)
  const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v))

  return Mode = CurveSplitMode
}
