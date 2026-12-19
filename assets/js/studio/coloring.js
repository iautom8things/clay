let Mode

// Studio supplies the existing renderer dependencies when this tool first opens.
export function createColorsMode({THREE, trackModeCache, LineMaterial, LineSegments2, LineSegmentsGeometry, parts, h, icon, iconButton, segmented, rowColor}) {
  if (Mode) return Mode
  // Colors (DESIGN.md 7.7, 7.8): paint a part in filament colours, one part of it at a time.
  // The part engine (parts.js) cuts the mesh into parts along its creases; a click takes the
  // part under the cursor, which the hover shows first, in the colour it will get, and, held
  // still, with its border snapped to the crease (parts.refine) as the click paints it. Each
  // click is a stroke {color, material, name, erase, part}: its `part` is a part rule (a point
  // and the part's area), so print_extras replays it exactly and follows a changed render by
  // area. Strokes replay biggest part first, so smaller strokes sit on top of bigger ones and
  // a later one on top of its equal (parts.layers); a click on exactly a part painted in another
  // colour takes the part of it under the cursor. Markers show where each stroke was made; one
  // can be picked to resize, move, delete or recolour it, and picking it is how a smaller part
  // under a bigger stroke is recoloured.
  //
  // The panel (ClayWeb.ColorComponents) owns the palette and Apply; the server's
  // `viewer:color` says what to paint with, and the strokes go back as `viewer:color_strokes`.
  // Bigger, Smaller, Mirror, Undo and Redo stay in the viewer. The stored paint film is hidden
  // while the mode is on and the session's own film is drawn instead: the paint the mode can't
  // edit (`locked`) under the strokes.
  //
  // Mouse: hover previews, a click paints, Shift-click does the opposite, Shift+wheel or [ ]
  // resize, a right drag or a left drag on empty sky orbits. Touch: hold 120 ms to preview,
  // lift to paint, hold 550 ms to flip, drag up or down to resize, two fingers orbit.

  const NATURAL = parts.NATURAL
  const PRESS_MS = 120
  // A hover held this long shows the part with its border on the crease.
  const REST_MS = 120
  // Refined parts kept per render: twice the 200 strokes a part takes, so a repaint finds
  // every stroke's.
  const REFINED_KEPT = 400
  const FLIP_MS = 550
  const SLOP_PX = 8
  const CLICK_PX = 5
  // A drag on a pressed preview takes one size step per this many px.
  const STOP_PX = 24
  const WHEEL_STEP = 60
  // A marker takes a tap this close to it, and a mouse click (which has a hover cursor to aim by)
  // this close, so a click beside a marker still paints.
  const MARKER_PX = 22
  const MARKER_MOUSE_PX = 10
  const SEND_MS = 250
  const HISTORY = 60
  const NOTE = "Preparing the parts…"
  const COARSE = globalThis.matchMedia?.("(pointer: coarse)")?.matches
  // GLB and legacy geometry without worker preparation show a note before preparing.
  const NOTE_FACES = COARSE ? 40_000 : 150_000
  // Marker sprites in CSS px: an 8 px dot in a ring, and a tint ring around a picked one.
  const DOT_PX = 18
  const PICKED_PX = 26
  // The keys that change the strokes.
  const EDIT_KEYS = new Set(["Enter", "[", "]", "Delete", "Backspace"])
  // What a part can't do while it's being painted.
  const BLOCKED = new Set(["move", "rotate", "measure", "surface", "hide"])

  // Prepared parts per geometry, so reopening the mode on the same render is instant.
  const prepared = new WeakMap()

  class ColorsMode {
    constructor(viewer, {onOpen, onClose, onApply, onStrokes} = {}) {
      this.viewer = viewer
      this.onOpen = onOpen
      this.onClose = onClose
      this.onApply = onApply
      this.onStrokes = onStrokes
      this.on = false
      this.p = null
      this.entry = null
      this.mesh = null
      this.prep = null
      this.strokes = []
      this.minIslandMm2 = 0
      this.history = []
      this.future = []
      this.target = null
      this.picked = false
      this.add = true
      this.mirrorOn = false
      this.offset = 0
      this.offsetAt = null // the natural part the hover's resize was made on
      this.hover = null
      this.press = null
      this.shift = false
      this.wheel = 0
      this.seq = 0
      this.nodes = new WeakMap()
      this.noteFaces = NOTE_FACES
      this.prepToken = 0
      this.group = new THREE.Group()
      this.films = new Map()
      this.buildUI()
      this.bindPointer()
    }

    // ---- the server's payload --------------------------------------------------------------

    // {on, object, base, current, strokes, locked, show, busy, command}; {on: false} ends it.
    set(payload) {
      if (!payload?.on) return this.stop()
      const v = this.viewer
      const first = !this.on || this.p?.object !== payload.object
      if (first && this.on) this.stop()
      const before = this.p
      this.p = payload
      if (first) {
        const entry = this.colorable(v.objects.get(payload.object))
        this.on = true
        this.strokes = this.fromServer(payload.strokes || [])
        this.minIslandMm2 = Number(payload.min_island_mm2) || 0
        this.history = []
        this.future = []
        this.target = this.strokes.at(-1)?.id ?? null
        this.picked = false
        this.add = true
        this.mirrorOn = false
        this.offset = 0
        this.command = payload.command?.n
        if (v.surface?.active) v.surface.stop()
        if (v.texture?.on) v.texture.stop()
        v.set({measure: false, move: false, playing: false})
        v.select(payload.object, {silent: true})
        v.refreshSelection()
        v.focusSelection()
        this.applyControls()
        if (entry) this.attach(entry)
      } else {
        // The agent's proposal, or the part's paint the agent changed: what it replaces stays
        // one Undo away.
        const strokes = payload.strokes && this.fromServer(payload.strokes)
        if (strokes && !sameStrokes(strokes, this.strokes)) {
          this.remember()
          this.strokes = strokes
          this.target = this.strokes.at(-1)?.id ?? null
          this.picked = false
        }
        if (payload.command && payload.command.n !== this.command) {
          this.command = payload.command.n
          this.run(payload.command)
        }
        // A palette pick while a marker is picked recolours that stroke.
        if (this.picked && this.target != null && swatchKey(payload.current) !== swatchKey(before?.current)) this.recolor(this.target, payload.current)
      }
      if (payload.busy) this.endHover()
      // A palette pick or the busy flag leaves the film as it is.
      if (first || payload.strokes || payload.show !== before?.show || String(payload.locked) !== String(before?.locked)) this.paint()
      v.set({})
      this.rehover()
    }

    // Ends the mode here; the server hears of it through close(). What hadn't been sent
    // stays here: the server has closed its session already.
    stop() {
      if (!this.on) return
      clearTimeout(this.sendTimer)
      this.dirty = false
      this.on = false
      this.cancelPress()
      this.endHover()
      clearTimeout(this.prepTimer)
      this.clearNote()
      if (this.entry) this.viewer.objects.hidePaint(this.entry, false)
      this.group.removeFromParent()
      this.entry = null
      this.mesh = null
      this.p = null
      this.applyControls()
      this.viewer.renderer.domElement.style.cursor = ""
      this.viewer.refreshSelection()
      this.viewer.set({})
    }

    // Leaves the mode: Esc, C, the tool. The strokes stay with the server for the session.
    close() {
      if (!this.on) return
      this.flush()
      this.onClose?.()
      this.stop()
    }

    // The tool and C: open on the selected part, or leave.
    toggle() {
      if (this.on) return this.close()
      const id = this.viewer.state.selected
      if (id && this.colorable(this.viewer.objects.get(id))) this.onOpen?.(id)
    }

    apply() {
      if (!this.on || this.p?.busy) return
      this.flush().then(() => this.onApply?.())
    }

    blocks(tool) {
      return this.on && BLOCKED.has(tool)
    }

    colorable(e) {
      const g = e?.meshes?.[0]?.geometry
      return e && e.kind === "object" && e.row.role === "part" && /\.stl(\?|$)/i.test(e.url || "") && e.meshes.length === 1 && g && !g.index ? e : null
    }

    // The viewer calls this after every state change.
    sync(state) {
      if (this.pill) this.pill.hidden = this.on || !state.canColor || state.move || state.measure || state.surface || state.texture
      if (this.row) this.row.hidden = !this.on
      if (!this.on) return
      const e = this.colorable(this.viewer.objects.get(this.p.object))
      // The part went away, or the user picked another: the mode is over. A scene still
      // loading may not have it yet.
      const gone = !e && !state.loading && state.hasContent
      if (gone || (state.selected && state.selected !== this.p.object)) return queueMicrotask(() => this.close())
      if (!e) return
      if (e.meshes[0] !== this.mesh) this.attach(e)
      this.renderBar()
    }

    // ---- preparing the part ----------------------------------------------------------------

    attach(e) {
      const mesh = e.meshes[0]
      const geometry = mesh.geometry
      const regeometry = this.mesh?.geometry !== geometry
      if (this.entry && this.entry !== e) this.viewer.objects.hidePaint(this.entry, false)
      this.entry = e
      this.mesh = mesh
      this.viewer.objects.hidePaint(e, true)
      mesh.add(this.group)
      if (!regeometry && this.prep) return this.paint()
      this.endHover()
      this.prep = prepared.get(geometry) || null
      this.group.visible = !!this.prep
      if (this.prep) return this.ready()
      this.renderBar()
      const faces = geometry.attributes.position.count / 3
      if (faces >= this.noteFaces) this.viewer.set({notice: NOTE, noticeKind: "info"})
      // Two frames first, so the bar and the note are on screen before the work holds the thread.
      const token = ++this.prepToken
      clearTimeout(this.prepTimer)
      requestAnimationFrame(() => requestAnimationFrame(() => (this.prepTimer = setTimeout(() => token === this.prepToken && this.prepare(geometry, e.url), 0))))
    }

    prepare(geometry, url) {
      if (!this.on || this.mesh?.geometry !== geometry) return
      if (prepared.has(geometry)) {
        this.prep = prepared.get(geometry)
        return this.ready()
      }
      const start = performance.now()
      const position = geometry.attributes.position.array
      const shared = geometry.userData.prepared
      const tree = shared?.tree || parts.prepare(position)
      const bvh = shared?.bvh || parts.bvhFor(position)
      const plane = shared?.plane || parts.mirror(tree)
      // faceOrder as vertex indices: any node is one draw range of it.
      const order = shared?.order || new Uint32Array(3 * tree.F)
      for (let k = 0; !shared && k < tree.F; k++) {
        const f = tree.faceOrder[k]
        order[3 * k] = 3 * f
        order[3 * k + 1] = 3 * f + 1
        order[3 * k + 2] = 3 * f + 2
      }
      const prep = {geometry, position, tree, bvh, plane, order, refined: new Map(), ms: Math.round(performance.now() - start)}
      prepared.set(geometry, prep)
      trackModeCache(geometry, "colors", prep)
      this.prep = prep
      // The render's hash, for the strokes' rules; where the browser can't (http on a LAN
      // address) the rules go without it and print_extras finds the face by the point.
      if (!tree.sha256) digest(url).then(sha => {
        if (!sha || tree.sha256) return
        tree.sha256 = sha
        if (this.prep === prep && this.stamp(sha)) this.changed(false)
      })
      this.ready()
    }

    ready() {
      this.clearNote()
      const prep = this.prep
      // Reopening on the same render keeps the preview; another render's is freed.
      if (this.preview?.geometry.userData.source !== prep.geometry) {
        if (this.preview) disposeShared(this.preview)
        this.preview = buildPreview(prep, this.viewer.plane)
      }
      this.group.add(this.preview)
      this.previewOf = this.borderOf = null
      this.warm()
      this.nodes = new WeakMap()
      this.group.visible = true
      if (prep.tree.sha256) this.stamp(prep.tree.sha256)
      this.paint()
      this.viewer.set({})
    }

    clearNote() {
      if (this.viewer.state.notice === NOTE) this.viewer.set({notice: null, noticeKind: null})
    }

    // Strokes made before the render's hash was known get it now. True when any did.
    stamp(sha) {
      let any = false
      this.strokes = this.strokes.map(s => {
        if (!s.mine || s.part.stl_sha256) return s
        any = true
        return {...s, part: {...s.part, stl_sha256: sha}}
      })
      return any
    }

    // ---- strokes ------------------------------------------------------------------------------

    // A stroke's node and seed face on this render, or null when its point is off the surface.
    nodeOf(s) {
      const tree = this.prep?.tree
      if (!tree) return null
      let r = this.nodes.get(s.part)
      if (r !== undefined) return r
      try {
        r = parts.place(tree, s.part, tree.sha256)
      } catch (err) {
        console.warn("[colors] a stroke doesn't fit this render", err.message)
        r = null
      }
      this.nodes.set(s.part, r)
      return r
    }

    // The faces a stroke of `key` made on `face` at `node` covers (parts.refine): its border
    // on the crease, keeping its own face, and left alone where it meets another stroke of
    // `key` (but stroke `skip`), as print_extras paints it. Kept per render.
    refined(node, face, key, skip = -1) {
      const {lo, hi} = this.prep.tree
      const same = []
      this.strokes.forEach((s, i) => {
        const r = i !== skip && keyOf(s) === key && this.nodeOf(s)
        if (r && (hi[r.node] <= lo[node] || lo[r.node] >= hi[node])) same.push(r.node)
      })
      same.sort((x, y) => x - y)
      const cache = this.prep.refined
      const k = `${node}|${face}|${same}`
      let faces = cache.get(k)
      if (!faces) {
        if (cache.size >= REFINED_KEPT) cache.delete(cache.keys().next().value)
        cache.set(k, (faces = parts.refine(this.prep.tree, node, {keep: [face], same})))
      }
      return faces
    }

    // The strokes but `skip` (an id, or a Set of them) as parts.region wants them.
    context(list = this.strokes, skip = null) {
      const out = []
      for (const s of list) {
        if (skip instanceof Set ? skip.has(s.id) : s.id === skip) continue
        const r = this.nodeOf(s)
        if (r) out.push({node: r.node, face: r.face, key: keyOf(s)})
      }
      return out
    }

    // What a click at `face` takes with `key`: the natural part, moved by the hover's resize
    // (only on the part it was made on, so it never carries over to the next part) and `extra`
    // stops bigger or smaller.
    pick(face, key, extra = 0) {
      const tree = this.prep.tree
      const ctx = this.context()
      const list = parts.stops(tree, face, ctx, key, NATURAL)
      const at = list.indexOf(parts.region(tree, ctx, face, key, NATURAL))
      const offset = list[at] === this.offsetAt ? this.offset : 0
      const i = clamp(at + offset + extra, 0, list.length - 1)
      return {node: list[i], list, at, i}
    }

    // The stop at `face` whose area is nearest `area`.
    fit(face, key, area, skip) {
      const tree = this.prep.tree
      const list = parts.stops(tree, face, this.context(this.strokes, skip), key, NATURAL)
      return nearestArea(tree, list, area)
    }

    current(flip = false) {
      const erase = this.add === flip
      const c = this.p?.current || {}
      const base = this.p?.base || {}
      return erase
        ? {color: base.color || this.baseColor(), material: base.material || c.material || "pla", name: "", erase: true}
        : {color: c.color || `#${this.viewer.theme.tint.getHexString()}`, material: c.material || base.material || "pla", name: c.name || "", erase: false}
    }

    commit(hit, node, swatch) {
      const prep = this.prep
      const stroke = this.stroke(swatch, parts.describe(prep.tree, node, hit.face, hit.point, prep.tree.sha256))
      let list = [...this.strokes, stroke]
      if (this.mirrorOn && prep.plane) {
        const twin = this.twinOf(stroke, list)
        if (twin) list = [...list.map(s => (s.id === stroke.id ? {...s, twin: twin.id} : s)), twin]
      }
      this.remember()
      this.strokes = list
      this.target = stroke.id
      this.picked = false
      this.offset = 0
      this.changed()
      navigator.vibrate?.(10)
    }

    stroke(swatch, part, extra = {}) {
      return {id: ++this.seq, color: swatch.color, material: swatch.material, name: swatch.name || "", erase: !!swatch.erase, part, mine: true, ...extra}
    }

    // The stroke mirrored across the part's plane, the size of the original, or null when
    // the mirror image lands in the original part (a centred part, like the face).
    twinOf(s, list) {
      const {tree, bvh, position, plane} = this.prep
      const r = this.nodeOf(s)
      if (!r) return null
      const rule = parts.twin(tree, bvh, position, s.part, plane, tree.sha256)
      if (!rule) return null
      const ctx = this.context(list)
      const node = nearestArea(tree, parts.stops(tree, rule.face, ctx, keyOf(s), NATURAL), tree.area[r.node])
      return this.stroke(s, parts.describe(tree, node, rule.face, rule.at, tree.sha256), {twin: s.id})
    }

    // Bigger (+1) or Smaller (-1) on a stroke, and on its twin while Mirror is on.
    resize(id, dir) {
      const s = this.find(id)
      const r = s && this.nodeOf(s)
      if (!r) return
      const tree = this.prep.tree
      const list = parts.stops(tree, r.face, this.context(this.strokes, s.id), keyOf(s), NATURAL)
      let i = list.indexOf(r.node)
      if (i < 0) i = list.indexOf(nearestArea(tree, list, tree.area[r.node]))
      const j = clamp(i + dir, 0, list.length - 1)
      if (j === i) return this.viewer.notify(dir > 0 ? "That's as big as it gets here" : "That's as small as it gets", "info", 1600)
      const node = list[j]
      this.remember()
      this.replace(s.id, {part: parts.describe(tree, node, r.face, s.part.at, tree.sha256)})
      const twin = this.mirrorOn && s.twin != null && this.find(s.twin)
      const tr = twin && this.nodeOf(twin)
      if (tr) this.replace(twin.id, {part: parts.describe(tree, this.fit(tr.face, keyOf(twin), tree.area[node], twin.id), tr.face, twin.part.at, tree.sha256)})
      this.changed()
    }

    // Moves a stroke's marker to a new point: the part there nearest the stroke's size.
    move(id, hit) {
      const s = this.find(id)
      const r = s && this.nodeOf(s)
      if (!r) return
      const tree = this.prep.tree
      const node = this.fit(hit.face, keyOf(s), tree.area[r.node], s.id)
      this.replace(s.id, {part: parts.describe(tree, node, hit.face, hit.point, tree.sha256)})
      this.changed()
    }

    remove(id) {
      if (!this.find(id)) return
      this.remember()
      this.strokes = this.strokes.filter(s => s.id !== id).map(s => (s.twin === id ? {...s, twin: null} : s))
      this.target = this.strokes.at(-1)?.id ?? null
      this.picked = false
      this.changed()
    }

    // A stroke (and its twin) in another colour; erasing strokes become paint.
    recolor(id, swatch) {
      const s = this.find(id)
      if (!s || !swatch?.color) return
      this.remember()
      for (const x of [s, s.twin != null && this.find(s.twin)].filter(Boolean))
        this.replace(x.id, {color: swatch.color, material: swatch.material || x.material, name: swatch.name || "", erase: false})
      this.changed()
    }

    // The panel's buttons, through the server: {name: clear | recolor | replace_strokes, ...}.
    run({name, from, to, strokes, min_island_mm2} = {}) {
      if (name === "clear") {
        if (!this.strokes.length && !this.minIslandMm2) return
        this.remember()
        this.strokes = []
        this.minIslandMm2 = 0
        this.target = null
        this.picked = false
        return this.changed()
      }
      if (name === "replace_strokes" && Array.isArray(strokes)) {
        this.remember()
        this.strokes = this.fromServer(strokes)
        this.minIslandMm2 = Number(min_island_mm2) || 0
        this.target = this.strokes.at(-1)?.id ?? null
        this.picked = false
        this.changed()
        this.flush()
        return
      }
      if (name === "recolor" && from && to) {
        const key = swatchKey(from)
        const hit = this.strokes.filter(s => !s.erase && swatchKey(s) === key)
        if (!hit.length) return
        this.remember()
        // The part's own colour erases (Clay.Coloring.swap/3). The panel's rows follow the report.
        const swap = {color: to.color, material: to.material || from.material, name: to.name || "", erase: !!to.erase}
        this.strokes = this.strokes.map(s => (hit.includes(s) ? {...s, ...swap} : s))
        this.changed()
        this.flush()
      }
    }

    // Mirror on also mirrors the strokes made so far, once.
    setMirror(on) {
      this.mirrorOn = on && !!this.prep?.plane
      if (this.mirrorOn) {
        let list = this.strokes
        for (const s of this.strokes) {
          if (s.twin != null) continue
          const twin = this.twinOf(s, list)
          if (!twin) continue
          list = [...list.map(x => (x.id === s.id ? {...x, twin: twin.id} : x)), twin]
        }
        if (list !== this.strokes) {
          this.remember()
          this.strokes = list
          this.changed()
        }
      }
      this.renderBar()
    }

    find(id) {
      return id == null ? null : this.strokes.find(s => s.id === id) || null
    }

    replace(id, patch) {
      this.strokes = this.strokes.map(s => (s.id === id ? {...s, ...patch} : s))
    }

    remember() {
      this.history.push({strokes: this.strokes, target: this.target, minIslandMm2: this.minIslandMm2})
      if (this.history.length > HISTORY) this.history.shift()
      this.future = []
    }

    undo() {
      const last = this.history.pop()
      if (!last) return
      this.future.push({strokes: this.strokes, target: this.target, minIslandMm2: this.minIslandMm2})
      this.strokes = last.strokes
      this.minIslandMm2 = last.minIslandMm2 || 0
      this.target = this.find(last.target) ? last.target : (this.strokes.at(-1)?.id ?? null)
      this.picked = false
      this.changed()
    }

    redo() {
      const next = this.future.pop()
      if (!next) return
      this.history.push({strokes: this.strokes, target: this.target, minIslandMm2: this.minIslandMm2})
      this.strokes = next.strokes
      this.minIslandMm2 = next.minIslandMm2 || 0
      this.target = next.target
      this.picked = false
      this.changed()
    }

    changed(redraw = true) {
      if (this.target != null && !this.find(this.target)) this.target = this.strokes.at(-1)?.id ?? null
      if (redraw) this.paint()
      this.renderBar()
      this.send()
    }

    // ---- talking to the server ---------------------------------------------------------------

    // The server's strokes, with ids for ours; `twin` there is an index into the list.
    fromServer(list) {
      const ids = list.map(() => ++this.seq)
      const ok = list.map(s => Array.isArray(s?.part?.at) && s.part.at.length === 3)
      return list
        .map((s, i) => ({
          id: ids[i],
          color: s.color,
          material: s.material,
          name: s.name || "",
          erase: !!s.erase,
          part: s.part,
          twin: Number.isInteger(s.twin) && ok[s.twin] && s.twin !== i ? ids[s.twin] : null,
        }))
        .filter((_, i) => ok[i])
    }

    // Whether the person changed the strokes this session (and hasn't undone it), on a mode
    // that sends them: what a reconnect gives back to the server.
    edited() {
      return this.on && !!this.onStrokes && this.history.length > 0
    }

    payload() {
      const index = new Map(this.strokes.map((s, i) => [s.id, i]))
      const strokes = this.strokes.map(s => {
        const out = {color: s.color, material: s.material, name: s.name, erase: s.erase, part: s.part}
        if (s.twin != null && index.has(s.twin)) out.twin = index.get(s.twin)
        return out
      })
      return {object: this.p.object, strokes, areas: this.areas || [], min_island_mm2: this.minIslandMm2 || 0}
    }

    send() {
      this.dirty = true
      clearTimeout(this.sendTimer)
      this.sendTimer = setTimeout(() => this.flush(), SEND_MS)
    }

    // Sends now what's waiting. Resolves once the server has it.
    flush() {
      clearTimeout(this.sendTimer)
      if (!this.dirty || !this.on || !this.onStrokes) return Promise.resolve()
      this.dirty = false
      const payload = this.payload()
      return Promise.resolve()
        .then(() => this.onStrokes(payload))
        .then(
          reply => reply?.error && this.on && this.viewer.notify(reply.error, "error", 4200),
          err => {
            console.error("[colors] strokes", err)
            if (this.on) this.viewer.notify("Couldn't save the colors", "error")
          },
        )
    }

    // ---- drawing ------------------------------------------------------------------------------

    baseColor() {
      return this.entry ? rowColor(this.entry.row) : rowColor({role: "part"})
    }

    // The session film (locked paint under the strokes, smaller strokes over bigger ones), the
    // outlines between colours, and the markers.
    paint() {
      if (!this.on || !this.prep || !this.mesh) return
      const {tree, geometry, position} = this.prep
      const F = tree.F
      const owner = (this.owner = this.owner?.length === F ? this.owner : new Int32Array(F))
      owner.fill(-1)
      const placed = this.strokes.map(s => this.nodeOf(s))
      const live = placed.flatMap((r, i) => (r ? [i] : []))
      for (const j of parts.layers(tree, live.map(i => placed[i].node))) {
        const i = live[j]
        for (const f of this.refined(placed[i].node, placed[i].face, keyOf(this.strokes[i]), i)) owner[f] = i
      }
      // What a hover needs to know which faces stay on top of its part.
      this.layer = {area: placed.map(r => (r ? tree.area[r.node] : Infinity)), key: this.strokes.map(keyOf)}
      this.hovers = new Map()
      // Faces by colour: 0 is unpainted or erased.
      const colors = [null]
      const ids = new Map()
      const idOf = hex => {
        const k = hex.toLowerCase()
        if (!ids.has(k)) ids.set(k, colors.push(k) - 1)
        return ids.get(k)
      }
      const strokeColor = this.strokes.map(s => (s.erase ? 0 : idOf(s.color)))
      const labels = (this.labels = this.labels?.length === F ? this.labels : new Uint16Array(F))
      labels.fill(0)
      const stored = this.entry?.paint?.labels
      const locked = stored?.length === F && this.p.locked?.length ? new Set(this.p.locked) : null
      const lockedColor = (this.entry?.paintColors || []).map(c => (c ? idOf(c) : 0))
      // What each stroke colour covers, for the panel's "22 %" (viewer:color_strokes areas).
      const covered = new Float64Array(this.strokes.length)
      for (let f = 0; f < F; f++) {
        const o = owner[f]
        if (o >= 0) {
          labels[f] = strokeColor[o]
          covered[o] += tree.faceArea[f]
        } else if (locked && locked.has(stored[f])) labels[f] = lockedColor[stored[f] - 1] || 0
      }
      if (this.minIslandMm2 > 0) cleanSpeckLabels(tree, labels, this.minIslandMm2)
      const areas = new Map()
      this.strokes.forEach((s, i) => {
        if (s.erase || !covered[i]) return
        const k = swatchKey(s)
        const a = areas.get(k) || {color: s.color, material: s.material, area_mm2: 0}
        a.area_mm2 += covered[i]
        areas.set(k, a)
      })
      this.areas = [...areas.values()].map(a => ({...a, area_mm2: Math.round(a.area_mm2 * 10) / 10}))
      this.colorIds = ids
      this.drawFilm(colors, labels, geometry)
      this.drawOutlines(tree, position, labels)
      this.drawMarkers()
      const show = this.p.show !== false
      for (const m of this.films.values()) m.visible = show && m.geometry.drawRange.count > 0
      if (this.outlines) this.outlines.visible = show
      if (this.hover?.rested) this.rest()
      else if (this.hover) this.hover.changes = null
      this.viewer.requestRender()
    }

    // One mesh per colour over the part's own vertices, drawn by an index of its faces.
    drawFilm(colors, labels, geometry) {
      const counts = new Uint32Array(colors.length)
      for (let f = 0; f < labels.length; f++) counts[labels[f]]++
      const seen = new Set()
      for (let c = 1; c < colors.length; c++) {
        const hex = colors[c]
        seen.add(hex)
        let mesh = this.films.get(hex)
        if (!mesh || mesh.geometry.userData.source !== geometry) {
          if (mesh) disposeShared(mesh)
          mesh = filmMesh(geometry, hex, this.viewer.plane)
          this.films.set(hex, mesh)
          this.group.add(mesh)
        }
        const index = new Uint32Array(3 * counts[c])
        for (let f = 0, k = 0; f < labels.length; f++) {
          if (labels[f] !== c) continue
          index[k++] = 3 * f
          index[k++] = 3 * f + 1
          index[k++] = 3 * f + 2
        }
        mesh.geometry.setIndex(new THREE.BufferAttribute(index, 1))
        mesh.geometry.setDrawRange(0, index.length)
      }
      for (const [hex, mesh] of this.films) {
        if (seen.has(hex)) continue
        disposeShared(mesh)
        this.films.delete(hex)
      }
    }

    drawOutlines(tree, position, labels) {
      const segments = parts.outlines(tree, position, labels)
      if (!this.outlines) {
        const material = new THREE.LineBasicMaterial({transparent: true, clippingPlanes: [this.viewer.plane]})
        biasDepth(material, "colors-outline")
        this.outlines = new THREE.LineSegments(new THREE.BufferGeometry(), material)
        this.outlines.raycast = () => {}
        this.outlines.renderOrder = 60
        this.themeOutlines()
      }
      this.outlines.geometry.dispose()
      this.outlines.geometry = new THREE.BufferGeometry()
      this.outlines.geometry.setAttribute("position", new THREE.BufferAttribute(segments, 3))
      if (this.outlines.parent !== this.group) this.group.add(this.outlines)
    }

    themeOutlines() {
      const t = this.viewer.theme
      this.outlines?.material.color.copy(t.labelColor)
      if (this.outlines) this.outlines.material.opacity = Math.min(1, t.label3Alpha * 1.6)
    }

    drawMarkers() {
      const n = this.strokes.length
      const pos = new Float32Array(3 * n)
      const col = new Float32Array(3 * n)
      const kind = new Float32Array(n)
      const size = new Float32Array(n)
      const seen = new Float32Array(n).fill(1)
      const c = new THREE.Color()
      this.strokes.forEach((s, i) => {
        pos.set(s.part.at, 3 * i)
        c.set(s.color || "#888")
        col.set([c.r, c.g, c.b], 3 * i)
        const picked = this.picked && s.id === this.target
        kind[i] = (s.erase ? 1 : 0) + (picked ? 2 : 0)
        size[i] = picked ? PICKED_PX : DOT_PX
      })
      if (!this.markers) {
        this.markers = new THREE.Points(new THREE.BufferGeometry(), markerMaterial(this.viewer))
        this.markers.raycast = () => {}
        this.markers.renderOrder = 100000
        this.markers.frustumCulled = false
        this.themeMarkers()
      }
      const g = new THREE.BufferGeometry()
      g.setAttribute("position", new THREE.BufferAttribute(pos, 3))
      g.setAttribute("aColor", new THREE.BufferAttribute(col, 3))
      g.setAttribute("aKind", new THREE.BufferAttribute(kind, 1))
      g.setAttribute("aSize", new THREE.BufferAttribute(size, 1))
      g.setAttribute("aSeen", new THREE.BufferAttribute(seen, 1))
      this.markers.geometry.dispose()
      this.markers.geometry = g
      this.seenKey = null
      if (this.markers.parent !== this.group) this.group.add(this.markers)
    }

    // A marker shows whole or not at all: whether the surface hides its point, by a ray from
    // the eye (as markerAt asks), once per drawn frame the camera or the part moved.
    updateSeen() {
      const g = this.markers?.geometry
      const attr = g?.attributes.aSeen
      if (!attr || !this.prep || !this.mesh) return
      this.viewer.objects.root.updateMatrixWorld()
      const eye = this.viewer.camera.position.clone().applyMatrix4(this.mesh.matrixWorld.clone().invert())
      const key = `${eye.toArray().map(x => x.toFixed(4))}|${attr.count}|${this.mesh.id}`
      if (key === this.seenKey) return
      this.seenKey = key
      const {bvh, position, tree} = this.prep
      const slack = 0.01 * tree.diag
      const at = new THREE.Vector3()
      for (let i = 0; i < attr.count; i++) {
        at.fromBufferAttribute(g.attributes.position, i)
        const dist = at.distanceTo(eye)
        const hit = parts.raycast(bvh, position, eye, at.clone().sub(eye).divideScalar(dist || 1))
        attr.array[i] = !hit || hit.t >= dist - slack ? 1 : 0
      }
      attr.needsUpdate = true
    }

    themeMarkers() {
      const t = this.viewer.theme
      const u = this.markers?.material.uniforms
      if (!u) return
      u.uRing.value.copy(t.surface)
      u.uInk.value.copy(t.labelColor)
      u.uTint.value.copy(t.tint)
    }

    // The part a click would take, in the colour it would get, with a tint border: its node's
    // faces, a draw range, and once the hover rests, the faces the click paints. Smaller strokes
    // of other colours stay on top, so their faces are left out, by an index. Moving over the
    // same part keeps what shows until the next rest.
    showHover(hit, node, swatch, x, y) {
      const key = keyOf(swatch)
      const held = this.hover?.node === node && this.hover.key === key ? this.hover : null
      let shown = held?.rested
      if (!held?.rested) {
        shown = this.shown(node, key)
        if (shown) {
          if (this.previewOf !== shown) this.drawFaces(shown)
          if (this.borderOf !== shown) this.drawBorder(node, shown)
        } else {
          this.previewOf = node
          const [a, b] = parts.range(this.prep.tree, node)
          const g = this.preview.geometry
          if (g.index !== this.preview.userData.order) g.setIndex(this.preview.userData.order)
          g.setDrawRange(3 * a, 3 * (b - a))
          if (this.borderOf !== node || !this.border) this.drawBorder(node)
        }
      }
      this.preview.material.color.set(swatch.color)
      this.preview.visible = true
      this.border.visible = true
      this.hover = {hit, node, swatch, key, x, y, rested: held?.rested || null, changes: held?.changes ?? this.changes(node, swatch, shown)}
      clearTimeout(this.restTimer)
      if (!held?.rested) this.restTimer = setTimeout(() => this.rest(), REST_MS)
      this.showChip(this.hover.changes)
      this.placeChip(x, y)
      this.viewer.requestRender()
    }

    // The hover held still: the faces the click would paint, as an index of its own.
    rest() {
      const h = this.hover
      if (!h || !this.prep || !this.on) return
      const refined = this.refined(h.node, h.hit.face, h.key)
      const faces = this.shown(h.node, h.key, refined) || refined
      this.drawFaces(faces)
      this.drawBorder(h.node, faces)
      h.rested = faces
      h.changes = this.changes(h.node, h.swatch, faces)
      this.showChip(h.changes)
      this.viewer.requestRender()
    }

    // Of `faces` (the node's range when null), those a click with `key` on `node` paints over
    // the film: less the faces a smaller stroke of another key holds, which stay on top. Null
    // when none is held, so the range draws as it is. Kept per film for the range.
    shown(node, key, faces = null) {
      const {area, key: keys} = this.layer || {area: []}
      const {tree} = this.prep
      const A = tree.area[node]
      if (!area.some((a, i) => a < A && keys[i] !== key)) return null
      const k = `${node}|${key}`
      if (!faces && this.hovers.has(k)) return this.hovers.get(k)
      let list = faces
      if (!list) {
        const [a, b] = parts.range(tree, node)
        list = tree.faceOrder.subarray(a, b)
      }
      const owner = this.owner
      const out = new Int32Array(list.length)
      let n = 0
      for (let i = 0; i < list.length; i++) {
        const f = list[i], o = owner[f]
        if (o < 0 || area[o] >= A || keys[o] === key) out[n++] = f
      }
      const kept = n === list.length ? null : out.subarray(0, n)
      if (!faces) this.hovers.set(k, kept)
      return kept
    }

    // The area a click with `swatch` changes among `faces` (null: the node's range), in mm².
    changes(node, swatch, faces = null) {
      const {tree} = this.prep
      const want = swatch.erase ? 0 : (this.colorIds?.get(swatch.color.toLowerCase()) ?? -1)
      const labels = this.labels
      let a = 0
      if (faces) {
        for (const f of faces) if (labels[f] !== want) a += tree.faceArea[f]
      } else {
        const [lo, hi] = parts.range(tree, node)
        for (let k = lo; k < hi; k++) if (labels[tree.faceOrder[k]] !== want) a += tree.faceArea[tree.faceOrder[k]]
      }
      return a
    }

    showChip(area) {
      const share = (100 * area) / this.prep.tree.total
      this.chip.textContent = `${fmtArea(area)} mm² · ${area && share < 1 ? "<1" : Math.round(share)}% of the part`
      this.chip.hidden = false
    }

    // The preview drawn by an index of `faces`.
    drawFaces(faces) {
      const {geometry} = this.preview
      let index = this.prep.restIndex
      if (!index) {
        index = this.prep.restIndex = new THREE.BufferAttribute(new Uint32Array(3 * this.prep.tree.F), 1)
        index.setUsage(THREE.DynamicDrawUsage)
      }
      for (let k = 0; k < faces.length; k++) {
        const f = faces[k]
        index.array[3 * k] = 3 * f
        index.array[3 * k + 1] = 3 * f + 1
        index.array[3 * k + 2] = 3 * f + 2
      }
      index.clearUpdateRanges()
      index.addUpdateRange(0, 3 * faces.length)
      index.needsUpdate = true
      if (geometry.index !== index) geometry.setIndex(index)
      geometry.setDrawRange(0, 3 * faces.length)
      this.previewOf = faces
    }

    endHover() {
      clearTimeout(this.restTimer)
      this.hover = null
      if (this.preview) this.preview.visible = false
      if (this.border) this.border.visible = false
      if (this.chip) this.chip.hidden = true
      this.viewer.requestRender()
    }

    // Compiles the preview's and the border's shaders now, so the first hover doesn't stall.
    warm() {
      const v = this.viewer
      this.ensureBorder()
      const shown = [this.preview, this.border].map(o => o.visible)
      this.preview.visible = this.border.visible = true
      try {
        v.renderer.compile(this.group, v.camera, v.scene)
      } catch (err) {
        console.warn("[colors] shader warm-up", err)
      }
      ;[this.preview.visible, this.border.visible] = shown
    }

    ensureBorder() {
      if (!this.border) {
        const material = new LineMaterial({color: this.viewer.theme.tint, linewidth: 2, clippingPlanes: [this.viewer.plane]})
        this.viewer.renderer.getDrawingBufferSize(material.resolution).divideScalar(this.viewer.renderer.getPixelRatio())
        biasDepth(material, "colors-border")
        this.border = new LineSegments2(new LineSegmentsGeometry(), material)
        this.border.raycast = () => {}
        this.border.renderOrder = 70
        this.border.frustumCulled = false
        this.border.visible = false
      }
      if (this.border.parent !== this.group) this.group.add(this.border)
    }

    // The tint border around a node's faces, or around `faces` (the part of it a click paints).
    drawBorder(node, faces = null) {
      const {tree, position} = this.prep
      const {lo, hi, leaf, leafpos, tw} = tree
      const inside = faces && (this.prep.inside ||= new Uint8Array(tree.F))
      if (faces) for (const f of faces) inside[f] = 1
      const list = faces || parts.faces(tree, node)
      let out = new Float32Array(Math.max(64, 6 * 64))
      let n = 0
      for (const f of list) {
        for (let j = 0; j < 3; j++) {
          const t = tw[3 * f + j]
          if (t >= 0) {
            const g = (t / 3) | 0
            if (inside ? inside[g] : leafpos[leaf[g]] >= lo[node] && leafpos[leaf[g]] < hi[node]) continue
          }
          if (n + 6 > out.length) {
            const grown = new Float32Array(out.length * 2)
            grown.set(out)
            out = grown
          }
          const u = 9 * f + 3 * j, w = 9 * f + 3 * ((j + 1) % 3)
          out[n++] = position[u]
          out[n++] = position[u + 1]
          out[n++] = position[u + 2]
          out[n++] = position[w]
          out[n++] = position[w + 1]
          out[n++] = position[w + 2]
        }
      }
      if (faces) for (const f of faces) inside[f] = 0
      this.ensureBorder()
      this.border.geometry.dispose()
      this.border.geometry = new LineSegmentsGeometry().setPositions(out.subarray(0, n))
      this.borderOf = faces || node
    }

    onTheme() {
      if (this.border) this.border.material.color.copy(this.viewer.theme.tint)
      this.themeOutlines()
      this.themeMarkers()
      this.viewer.requestRender()
    }

    // Before each frame is drawn.
    beforeRender() {
      if (this.on && this.markers?.parent) this.updateSeen()
    }

    // Per drawn frame: the chip and the picked marker's pill follow the camera.
    place(w, h) {
      if (!this.on) return
      if (this.border) this.border.material.resolution.set(w, h)
      if (this.markers) this.markers.material.uniforms.uDpr.value = this.viewer.renderer.getPixelRatio()
      const s = this.picked && this.find(this.target)
      const i = s ? this.strokes.indexOf(s) : -1
      const at = s && this.markers?.geometry.attributes.aSeen?.array[i] ? this.screen(s.part.at) : null
      this.pickPill.hidden = !at || !!this.press?.drag
      if (at) this.pickPill.style.transform = `translate(${Math.round(at.x)}px, ${Math.round(at.y - 22)}px) translate(-50%, -100%)`
    }

    placeChip(x, y) {
      const r = this.viewer.root.getBoundingClientRect()
      const touch = this.press?.touch
      // Above a finger, beside a mouse pointer.
      const cx = x - r.left + (touch ? 0 : 18)
      const cy = y - r.top + (touch ? -64 : 22)
      this.chip.style.transform = `translate(${Math.round(cx)}px, ${Math.round(cy)}px)${touch ? " translate(-50%, -100%)" : ""}`
    }

    // A point in the part's frame on screen, in px of the viewer, or null when it's behind
    // the camera or cut away by the section.
    screen(local) {
      const v = this.viewer
      const world = new THREE.Vector3().fromArray(local).applyMatrix4(this.mesh.matrixWorld)
      if (v.state.section && v.plane.distanceToPoint(world) < -1e-3) return null
      const p = world.clone().project(v.camera)
      if (p.z > 1) return null
      const {clientWidth: w, clientHeight: h} = v.root
      return {x: ((p.x + 1) / 2) * w, y: ((1 - p.y) / 2) * h, world}
    }

    // ---- picking ------------------------------------------------------------------------------

    usable() {
      return this.on && !!this.prep && !!this.mesh && !this.p?.busy
    }

    // Hosted, nothing goes back to the server: the part shows its hover, and the agent paints.
    editable() {
      return this.usable() && !!this.onStrokes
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

    // The stroke whose marker is within `px` of a point on screen and in sight, or null.
    markerAt(clientX, clientY, px = COARSE ? MARKER_PX : MARKER_MOUSE_PX) {
      if (!this.usable() || !this.strokes.length) return null
      const v = this.viewer
      const r = v.root.getBoundingClientRect()
      const x = clientX - r.left, y = clientY - r.top
      const near = []
      for (const s of this.strokes) {
        const at = this.screen(s.part.at)
        if (!at) continue
        const d = Math.hypot(at.x - x, at.y - y)
        if (d <= px) near.push({s, d})
      }
      near.sort((a, b) => a.d - b.d)
      const inv = this.mesh.matrixWorld.clone().invert()
      const eye = v.camera.position.clone().applyMatrix4(inv)
      const slack = 0.01 * this.prep.tree.diag
      for (const {s} of near) {
        const at = new THREE.Vector3().fromArray(s.part.at)
        const dist = at.distanceTo(eye)
        const hit = parts.raycast(this.prep.bvh, this.prep.position, eye, at.clone().sub(eye).normalize())
        if (!hit || hit.t >= dist - slack) return s
      }
      return null
    }

    // ---- pointer ----------------------------------------------------------------------------

    // The paint scheme turns with the right button and two fingers (navigation.js).
    applyControls() {
      const c = this.viewer.controls
      c.enabled = true
      c.useScheme(this.on ? "paint" : "default")
    }

    bindPointer() {
      const v = this.viewer
      const canvas = v.renderer.domElement
      const signal = v.unbind.signal
      const pointers = new Set()

      // The root hears a press before navigation on the canvas does: a mouse press on the
      // part or a marker is ours, unless Cmd or Ctrl turns about the spot; a finger becomes
      // ours at the PRESS_MS hold; a second finger turns.
      v.root.addEventListener(
        "pointerdown",
        e => {
          if (e.target !== canvas) return
          pointers.add(e.pointerId)
          if (!this.editable()) return
          if (this.press && e.pointerId !== this.press.id) return this.cancelPress()
          if (e.pointerType === "touch" && pointers.size > 1) return
          const mouse = e.pointerType !== "touch"
          if (mouse && e.button !== 0) return
          const turn = mouse && (e.metaKey || e.ctrlKey)
          const marker = this.markerAt(e.clientX, e.clientY, mouse ? MARKER_MOUSE_PX : MARKER_PX)
          const hit = marker ? null : this.hitAt(e.clientX, e.clientY)
          if (!marker && !hit) return
          // A Cmd+click on the part still paints; its drag turns. A marker under it stays put.
          if (turn && marker) return
          if (mouse && !turn) v.controls.claim(e.pointerId)
          this.press = {id: e.pointerId, x: e.clientX, y: e.clientY, touch: !mouse, marker: marker?.id ?? null, hit, phase: "wait", flipped: false, still: true, offset: 0}
          if (mouse) return
          this.endHover()
          const press = this.press
          press.timer = setTimeout(() => this.pressed(press), PRESS_MS)
          press.flipTimer = setTimeout(() => this.flip(press), FLIP_MS)
        },
        {capture: true, signal},
      )
      // Shift+wheel resizes; the wheel alone still zooms.
      v.root.addEventListener(
        "wheel",
        e => {
          if (!e.shiftKey || !this.editable() || e.target !== canvas) return
          e.preventDefault()
          e.stopPropagation()
          const d = e.deltaY || e.deltaX
          this.wheel += e.deltaMode === 1 ? d * 20 : d
          while (Math.abs(this.wheel) >= WHEEL_STEP) {
            const dir = this.wheel < 0 ? 1 : -1
            this.wheel -= -dir * WHEEL_STEP
            this.step(dir)
          }
        },
        {capture: true, passive: false, signal},
      )
      canvas.addEventListener(
        "pointermove",
        e => {
          if (!this.on) return
          const press = this.press
          if (press && e.pointerId === press.id) return this.pressMove(press, e)
          if (e.pointerType === "touch" || press || e.buttons) return
          this.shift = e.shiftKey
          this.queueHover(e.clientX, e.clientY)
        },
        {signal},
      )
      const up = e => {
        pointers.delete(e.pointerId)
        const press = this.press
        if (!press || e.pointerId !== press.id) return
        this.press = null
        clearTimeout(press.timer)
        clearTimeout(press.flipTimer)
        v.controls.enabled = true
        // A Cmd+drag that turned the view is no click.
        if (e.type === "pointerup" && !v.controls.moved(e.pointerId)) this.release(press, e)
        else if (press.drag) {
          this.endMove(false)
          this.undo()
        }
        if (press.touch) this.endHover()
        if (press.drag) this.cursor()
      }
      canvas.addEventListener("pointerup", up, {signal})
      canvas.addEventListener("pointercancel", up, {signal})
      canvas.addEventListener(
        "pointerleave",
        e => {
          if (e.pointerType !== "touch" && !this.press) this.endHover()
        },
        {signal},
      )
      // The strokes reach the server before a click elsewhere (Apply, a chip) does.
      document.addEventListener("pointerdown", e => this.on && this.dirty && !v.root.contains(e.target) && this.flush(), {capture: true, signal})
      window.addEventListener(
        "keyup",
        e => {
          if (e.key === "Shift" && this.on && this.shift) {
            this.shift = false
            this.rehover()
          }
        },
        {signal},
      )
    }

    // Hover runs once per frame, however fast the mouse moves.
    queueHover(x, y) {
      this.mouse = {x, y}
      if (this.hoverFrame) return
      this.hoverFrame = requestAnimationFrame(() => {
        this.hoverFrame = null
        if (this.on && !this.press) this.hoverAt(this.mouse.x, this.mouse.y)
      })
    }

    hoverAt(x, y) {
      const marker = this.markerAt(x, y, MARKER_MOUSE_PX)
      this.overMarker = !!marker
      const hit = marker ? null : this.hitAt(x, y)
      this.cursor(hit ? "crosshair" : marker ? "pointer" : "")
      if (!hit) return this.endHover()
      const swatch = this.current(this.shift)
      const {node} = this.pick(hit.face, keyOf(swatch))
      this.showHover(hit, node, swatch, x, y)
    }

    rehover() {
      if (this.mouse && !this.press && this.hover) this.hoverAt(this.mouse.x, this.mouse.y)
    }

    cursor(kind = "") {
      this.viewer.renderer.domElement.style.cursor = this.on ? kind : ""
    }

    // A touch held still for PRESS_MS: the preview, and the press is ours, so the orbit stops.
    pressed(press) {
      if (this.press !== press || !this.on) return
      press.phase = "preview"
      this.viewer.controls.claim(press.id)
      this.viewer.controls.enabled = false
      if (press.marker != null) {
        this.target = press.marker
        this.picked = true
        this.paint()
        this.renderBar()
        return
      }
      this.pressHover(press)
    }

    pressHover(press) {
      const swatch = this.current(press.flipped)
      const {node} = this.pick(press.hit.face, keyOf(swatch), press.offset)
      this.showHover(press.hit, node, swatch, press.x, press.y)
    }

    // Held still for FLIP_MS: the preview takes the opposite of the mode.
    flip(press) {
      if (this.press !== press || press.phase !== "preview" || !press.still || press.marker != null) return
      press.flipped = !press.flipped
      navigator.vibrate?.(12)
      this.pressHover(press)
    }

    pressMove(press, e) {
      const dx = e.clientX - press.x, dy = e.clientY - press.y
      const far = Math.hypot(dx, dy)
      if (far > (press.touch ? SLOP_PX : CLICK_PX)) press.still = false
      if (press.touch && press.phase === "wait") {
        // Moving before the preview is an orbit after all.
        if (far > SLOP_PX) this.cancelPress()
        return
      }
      if (press.marker != null) {
        if (!press.drag && far <= (press.touch ? SLOP_PX : CLICK_PX)) return
        if (!press.drag) {
          press.drag = true
          this.remember()
          this.target = press.marker
          this.picked = true
          this.cursor("grabbing")
        }
        this.queueMove(press.marker, e.clientX, e.clientY)
        return
      }
      if (!press.touch) return
      // Dragging a pressed preview up makes it bigger, down smaller, a stop per STOP_PX.
      const steps = Math.trunc(-dy / STOP_PX)
      if (steps === press.offset) return
      const before = this.hover?.node
      press.offset = steps
      this.pressHover(press)
      if (this.hover?.node !== before) navigator.vibrate?.(8)
    }

    release(press, e) {
      if (press.marker != null) {
        if (press.drag) {
          this.endMove(true)
          return this.changed()
        }
        // A tap on a marker picks it, or lets it go.
        const again = this.picked && this.target === press.marker
        this.target = press.marker
        this.picked = !again || press.phase === "preview"
        this.paint()
        return this.renderBar()
      }
      if (!press.still && !press.touch) return
      if (press.touch && press.phase === "preview" && this.hover) return this.commit(this.hover.hit, this.hover.node, this.hover.swatch)
      // A click, or a quick tap: the part under it, in the mode (Shift: the opposite).
      const hit = this.hitAt(e.clientX, e.clientY) || press.hit
      const swatch = this.current(press.touch ? press.flipped : e.shiftKey)
      const {node} = this.pick(hit.face, keyOf(swatch))
      this.commit(hit, node, swatch)
      if (!press.touch) this.hoverAt(e.clientX, e.clientY)
    }

    cancelPress() {
      const press = this.press
      if (!press) return
      this.press = null
      clearTimeout(press.timer)
      clearTimeout(press.flipTimer)
      this.viewer.controls.enabled = true
      if (press.drag) {
        this.endMove(false)
        this.undo()
      }
      if (press.touch) this.endHover()
    }

    // A marker drag moves its stroke once per frame, however fast the pointer moves.
    queueMove(marker, x, y) {
      this.moveTo = {marker, x, y}
      this.moveFrame ||= requestAnimationFrame(() => this.endMove(true))
    }

    // The drag's waiting move, made now (`apply`) or dropped.
    endMove(apply) {
      cancelAnimationFrame(this.moveFrame)
      const to = this.moveTo
      this.moveFrame = this.moveTo = null
      const hit = apply && to && this.on && this.hitAt(to.x, to.y)
      if (hit) this.move(to.marker, hit)
    }

    // Bigger or smaller: the hover's part before a click, else the picked or last stroke.
    step(dir) {
      if (this.hover && !this.press) {
        const {hit, swatch} = this.hover
        const {at, i, list} = this.pick(hit.face, keyOf(swatch))
        const j = clamp(i + dir, 0, list.length - 1)
        if (j === i) return
        this.offset = j - at
        this.offsetAt = list[at]
        this.showHover(hit, list[j], swatch, this.hover.x, this.hover.y)
        return
      }
      if (this.target != null) this.resize(this.target, dir)
    }

    // ---- keys --------------------------------------------------------------------------------

    // The viewer passes every key here first while the mode is on; true when it was taken.
    key(e) {
      if (!this.on) return false
      if (e.target.closest?.("input:not([type=range]), textarea, select, [contenteditable]")) return false
      // Hosted or applying, the keys that change the strokes are the page's.
      const edit = this.editable()
      const mod = e.metaKey || e.ctrlKey
      if (edit && mod && !e.altKey && e.key.toLowerCase() === "z") {
        e.shiftKey ? this.redo() : this.undo()
        return true
      }
      if (edit && mod && !e.altKey && e.key.toLowerCase() === "y") {
        this.redo()
        return true
      }
      if (mod || e.altKey) return false
      if (!edit && EDIT_KEYS.has(e.key)) return false
      switch (e.key) {
        case "Shift":
          if (!this.shift) {
            this.shift = true
            this.rehover()
          }
          return false
        case "Escape":
          if (this.viewer.ui.hasPopover()) return false
          if (this.picked) {
            this.picked = false
            this.paint()
            return true
          }
          this.close()
          return true
        case "Enter":
          this.apply()
          return true
        case "[":
          this.step(-1)
          return true
        case "]":
          this.step(1)
          return true
        case "Delete":
        case "Backspace":
          if (!this.picked) return false
          this.remove(this.target)
          return true
        case "c":
        case "C":
          this.close()
          return true
      }
      return false
    }

    // ---- the bar over the view ----------------------------------------------------------------

    buildUI() {
      const v = this.viewer
      this.note = h("span", {class: "cv-note"})
      this.modeSeg = segmented(
        "Add or remove paint",
        [
          ["add", "Add", "Add paint", "plus-circle"],
          ["remove", "Remove", "Remove paint (Shift-click)", "minus-circle"],
        ],
        m => {
          this.add = m === "add"
          this.renderBar()
          this.rehover()
        },
      )
      this.modeSeg.el.id = "cv-colors-mode"
      const button = (id, glyph, label, fn) => {
        const b = iconButton(glyph, label)
        b.id = `viewer-colors-${id}`
        b.title = label
        b.addEventListener("click", fn)
        return b
      }
      this.smaller = button("smaller", "minus", "Smaller", () => this.target != null && this.resize(this.target, -1))
      this.bigger = button("bigger", "plus", "Bigger", () => this.target != null && this.resize(this.target, 1))
      this.mirrorBtn = button("mirror", "arrows-right-left", "Mirror", () => this.setMirror(!this.mirrorOn))
      this.undoBtn = button("undo", "arrow-uturn-left", "Undo", () => this.undo())
      this.redoBtn = button("redo", "arrow-uturn-right", "Redo", () => this.redo())
      const sep = () => h("span", {class: "cv-colors-sep", "aria-hidden": "true"})
      this.row = h("div", {class: "cv-row cv-mode cv-colors", role: "group", "aria-label": "Colors", id: "viewer-colors-row", hidden: ""}, [
        this.note,
        this.modeSeg.el,
        sep(),
        this.smaller,
        this.bigger,
        this.mirrorBtn,
        sep(),
        this.undoBtn,
        this.redoBtn,
      ])
      const dock = v.root.querySelector(".cv-dock")
      dock?.insertBefore(this.row, dock.querySelector(".cv-top"))

      // The selection bar's pill (DESIGN.md 6.4): beside Texture's, its icon alone on a phone.
      this.pill = h("button", {type: "button", class: "cv-tex-pill cv-colors-pill", id: "viewer-colors-pill", title: "Paint this part in filament colours", hidden: ""})
      this.pill.innerHTML = `${icon("k-bucket")}Colors`
      this.pill.addEventListener("click", () => this.toggle())
      v.root.querySelector(".cv-top")?.append(this.pill)

      // The size of what a click takes, by the cursor.
      this.chip = h("div", {class: "cv-colors-chip", role: "status", hidden: ""})
      // A picked marker's pill: Smaller, Bigger, Delete.
      const pickBtn = (glyph, label, fn) => {
        const b = iconButton(glyph, label)
        b.addEventListener("click", fn)
        b.addEventListener("pointerdown", e => e.stopPropagation())
        return b
      }
      this.pickPill = h("div", {class: "cv-colors-pick", role: "group", "aria-label": "Stroke", id: "viewer-colors-pick", hidden: ""}, [
        pickBtn("minus", "Smaller", () => this.resize(this.target, -1)),
        pickBtn("plus", "Bigger", () => this.resize(this.target, 1)),
        pickBtn("trash", "Delete", () => this.remove(this.target)),
      ])
      v.root.append(this.chip, this.pickPill)
    }

    renderBar() {
      if (!this.row || !this.on) return
      const p = this.p || {}
      const ready = !!this.prep && !p.busy && !!this.onStrokes
      this.modeSeg.set(this.add ? "add" : "remove")
      for (const b of this.modeSeg.el.querySelectorAll("button")) b.disabled = !ready
      const has = this.target != null && !!this.find(this.target)
      this.smaller.disabled = this.bigger.disabled = !ready || !has
      this.mirrorBtn.hidden = !this.prep?.plane
      this.mirrorBtn.setAttribute("aria-pressed", String(this.mirrorOn))
      this.mirrorBtn.disabled = !ready
      this.undoBtn.disabled = !ready || !this.history.length
      this.redoBtn.disabled = !ready || !this.future.length
      this.redoBtn.hidden = !this.viewer.ui.isWide()
      let text = ""
      if (p.busy) text = "Applying the colors…"
      else if (!this.prep) text = NOTE
      else if (!this.onStrokes) text = "Ask in the chat to change the paint"
      else if (!this.strokes.length) text = COARSE ? "Tap a part to paint it" : "Click a part to paint it · ⇧ scroll: bigger or smaller"
      this.note.textContent = text
      this.note.hidden = !text
      this.row.classList.toggle("cv-colors-noted", !!text)
    }

    destroy() {
      this.cancelPress()
      clearTimeout(this.restTimer)
      cancelAnimationFrame(this.hoverFrame)
      cancelAnimationFrame(this.moveFrame)
      clearTimeout(this.sendTimer)
      clearTimeout(this.prepTimer)
      this.group.removeFromParent()
      for (const m of this.films.values()) disposeShared(m)
      this.films.clear()
      if (this.preview) disposeShared(this.preview)
      for (const o of [this.outlines, this.border, this.markers]) {
        o?.geometry.dispose()
        o?.material.dispose()
      }
    }
  }

  // ---- pieces ---------------------------------------------------------------------------------

  // A stroke's key for the stroke rules: its filament, or "erase".
  function keyOf(s) {
    return s.erase ? "erase" : swatchKey(s)
  }

  function swatchKey(c) {
    return c ? `${String(c.material || "").toLowerCase()}:${String(c.color || "").toLowerCase()}` : ""
  }

  // Two lists of strokes that paint the same.
  function sameStrokes(a, b) {
    const k = s => JSON.stringify([keyOf(s), s.part])
    return a.length === b.length && a.every((s, i) => k(s) === k(b[i]))
  }

  function nearestArea(tree, list, area) {
    let best = list[0], bd = Infinity
    for (const v of list) {
      const d = Math.abs(Math.log(tree.area[v] / area))
      if (d < bd) {
        bd = d
        best = v
      }
    }
    return best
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
  function disposeShared(mesh) {
    mesh.removeFromParent()
    const g = mesh.geometry
    g.deleteAttribute("position")
    g.deleteAttribute("normal")
    g.dispose()
    mesh.material.dispose()
  }

  function filmMesh(geometry, hex, plane) {
    const mesh = new THREE.Mesh(
      sharedGeometry(geometry),
      new THREE.MeshStandardMaterial({color: new THREE.Color(hex), roughness: 0.55, metalness: 0, clippingPlanes: [plane], polygonOffset: true, polygonOffsetFactor: -1, polygonOffsetUnits: -1}),
    )
    mesh.raycast = () => {}
    return mesh
  }

  function buildPreview(prep, plane) {
    const order = new THREE.BufferAttribute(prep.order, 1)
    const mesh = new THREE.Mesh(
      sharedGeometry(prep.geometry, order),
      new THREE.MeshStandardMaterial({roughness: 0.55, metalness: 0, clippingPlanes: [plane], polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -2}),
    )
    mesh.geometry.setDrawRange(0, 0)
    mesh.userData.order = order
    mesh.raycast = () => {}
    mesh.visible = false
    mesh.renderOrder = 55
    return mesh
  }

  // Lines on the surface lose the depth test to it half the time: pull them a hair closer.
  function biasDepth(material, key) {
    material.onBeforeCompile = shader => {
      shader.vertexShader = shader.vertexShader.replace("#include <fog_vertex>", "#include <fog_vertex>\n\tgl_Position.z -= 0.0006 * gl_Position.w;")
    }
    material.customProgramCacheKey = () => key
  }

  // Markers: a dot in the stroke's colour in a ring of the surface colour; a remove stroke
  // is a ring with a minus; a picked one has a tint ring. Constant size on screen. The depth
  // test would cut a dot on a slanted surface in half, so updateSeen decides what shows.
  function markerMaterial(viewer) {
    return new THREE.ShaderMaterial({
      uniforms: {
        uDpr: {value: viewer.renderer.getPixelRatio()},
        uRing: {value: new THREE.Color(1, 1, 1)},
        uInk: {value: new THREE.Color(0, 0, 0)},
        uTint: {value: new THREE.Color(0.75, 0.33, 0.15)},
      },
      vertexShader: /* glsl */ `
        attribute vec3 aColor;
        attribute float aKind;
        attribute float aSize;
        attribute float aSeen;
        uniform float uDpr;
        varying vec3 vColor;
        varying float vKind;
        varying float vSize;
        #include <common>
        #include <clipping_planes_pars_vertex>
        void main() {
          vColor = aColor;
          vKind = aKind;
          vSize = aSize;
          vec4 mvPosition = modelViewMatrix * vec4(position, 1.0);
          #include <clipping_planes_vertex>
          gl_Position = projectionMatrix * mvPosition;
          // A hidden marker goes off screen.
          if (aSeen < 0.5) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
          gl_PointSize = aSize * uDpr;
        }
      `,
      fragmentShader: /* glsl */ `
        uniform vec3 uRing;
        uniform vec3 uInk;
        uniform vec3 uTint;
        varying vec3 vColor;
        varying float vKind;
        varying float vSize;
        #include <common>
        #include <clipping_planes_pars_fragment>
        vec4 over(vec4 under, vec3 color, float alpha) {
          float a = alpha + under.a * (1.0 - alpha);
          return vec4((color * alpha + under.rgb * under.a * (1.0 - alpha)) / max(a, 1e-6), a);
        }
        float disc(float d, float r) { return 1.0 - smoothstep(r - 0.6, r + 0.6, d); }
        void main() {
          #include <clipping_planes_fragment>
          vec2 p = (gl_PointCoord - 0.5) * vSize;
          float d = length(p);
          bool erase = mod(vKind, 2.0) > 0.5;
          bool picked = vKind > 1.5;
          vec4 c = vec4(0.0);
          if (picked) {
            c = over(c, uTint, disc(d, 11.0) * (1.0 - disc(d, 8.5)));
            c = over(c, vec3(0.0), 0.12 * disc(d, 8.5) * (1.0 - disc(d, 6.5)));
          }
          // An edge in the label colour, so a marker shows on dark paint in the dark theme too.
          c = over(c, uInk, 0.3 * disc(d, 6.8));
          c = over(c, uRing, disc(d, 5.6));
          if (erase) {
            c = over(c, uInk, disc(d, 4.4) * (1.0 - disc(d, 3.2)));
            float bar = (1.0 - smoothstep(0.6, 1.2, abs(p.y))) * (1.0 - smoothstep(1.8, 2.4, abs(p.x)));
            c = over(c, uInk, bar);
          } else {
            c = over(c, vColor, disc(d, 4.0));
          }
          if (c.a < 0.01) discard;
          gl_FragColor = c;
          #include <colorspace_fragment>
        }
      `,
      transparent: true,
      depthTest: false,
      depthWrite: false,
      clipping: true,
      clippingPlanes: [viewer.plane],
    })
  }

  // The SHA-256 of what a URL serves (the browser's cached copy), hex, or null where the
  // page can't hash (crypto.subtle needs a secure context).
  async function digest(url) {
    try {
      if (!url || !window.crypto?.subtle) return null
      const res = await fetch(url, {cache: "force-cache"})
      if (!res.ok) return null
      const hash = await crypto.subtle.digest("SHA-256", await res.arrayBuffer())
      return [...new Uint8Array(hash)].map(b => b.toString(16).padStart(2, "0")).join("")
    } catch {
      return null
    }
  }

  function fmtArea(mm2) {
    return mm2 < 10 ? mm2.toFixed(1) : Math.round(mm2).toLocaleString("en-US")
  }

  // Merge isolated painted triangle islands below `minMm2` into their longest-shared-edge neighbor.
  function cleanSpeckLabels(tree, labels, minMm2) {
    const {F, faceArea, tw, position} = tree
    if (!F || !tw || !(minMm2 > 0)) return
    const visited = new Uint8Array(F)
    const queue = new Int32Array(F)
    for (let pass = 0; pass < 4; pass++) {
      visited.fill(0)
      let changed = false
      for (let seed = 0; seed < F; seed++) {
        const lbl = labels[seed]
        if (!lbl || visited[seed]) continue
        let head = 0, tail = 0, area = 0
        visited[seed] = 1
        queue[tail++] = seed
        while (head < tail) {
          const f = queue[head++]
          area += faceArea[f]
          for (let k = 0; k < 3; k++) {
            const t = tw[3 * f + k]
            if (t < 0) continue
            const nb = (t / 3) | 0
            if (!visited[nb] && labels[nb] === lbl) {
              visited[nb] = 1
              queue[tail++] = nb
            }
          }
        }
        if (area >= minMm2 || tail === F) continue
        const border = new Map()
        for (let i = 0; i < tail; i++) {
          const f = queue[i]
          for (let k = 0; k < 3; k++) {
            const t = tw[3 * f + k]
            if (t < 0) continue
            const nb = (t / 3) | 0
            const nbLbl = labels[nb]
            if (nbLbl === lbl) continue
            const a = 3 * (3 * f + k), b = 3 * (3 * f + ((k + 1) % 3))
            const dx = position[a] - position[b], dy = position[a + 1] - position[b + 1], dz = position[a + 2] - position[b + 2]
            const w = Math.hypot(dx, dy, dz) || 1e-6
            border.set(nbLbl, (border.get(nbLbl) || 0) + w)
          }
        }
        if (!border.size) continue
        let target = 0, bestW = -1
        for (const [k, w] of border) {
          if (w > bestW || (w === bestW && (k === 0 || (target !== 0 && k < target)))) {
            bestW = w
            target = k
          }
        }
        for (let i = 0; i < tail; i++) labels[queue[i]] = target
        changed = true
      }
      if (!changed) break
    }
  }

  const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v))

  return Mode = ColorsMode
}
