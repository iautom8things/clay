import {trackModeCache} from "./mesh_prepare.js"
import * as THREE from "three"
import {faceGraph, floodFill} from "./selection.js"
import {rowColor} from "./objects.js"

// The Texture panel's half of the viewer (docs/PLUGINS.md 6.5): a live preview of the
// texture plugin's result and painting where it goes.
//
// Preview: the part's mesh (the untextured source of a textured part) is split by
// longest-edge bisection, as the plugin does, to a triangle budget a phone can draw.
// The vertex shader moves each vertex along its normal by the heightmap, sampled through
// the plugin's projections (triplanar, box, cylinder with its seamless snap, sphere,
// planar; a wrap draws as triplanar); its normal comes from the height a little way
// off, and each pixel adds the slope of what the mesh is too coarse to carry. Where the
// texture goes follows
// the plugin's region: the angle masks, the paint, and faces that look into the part
// (bores, pockets) on small meshes, eased off over the edge fade along the mesh. It reads
// as the real result without being it: no wall-thickness clamp, the agent's own region
// rules (boxes, helper objects) and the plain faces beside other parts aren't drawn, and
// a wrap around a box's walls draws as triplanar, which differs at the corners and whose
// stripes can run 90 degrees from the print's on a wrap about X or Y.
//
// Painting is a list of strokes, as the selection file keeps them (Clay.Selections): a
// brush stroke is dabs (a centre, a radius and the surface's normal), a fill or a face
// pick is faces of the part's STL, and erasing is a stroke that takes paint away. They
// are replayed in order on the split mesh, so a dab covers part of a big CAD face, and
// the plugin replays them on its own subdivision (plugins/sdk/clay_region.py). One finger
// paints while a paint tool is on and two fingers turn and zoom; with a mouse, the left
// button paints, the right one turns and Shift erases.

// Paint is a selection, so it is the tint (--k-tint); the viewer's theme sets it.
const PAINT_COLOR = new THREE.Color("#0c69ce")
const FACE_AREA = 0.17
const MIN_RES = 0.12
const CREASE = Math.cos((30 * Math.PI) / 180)
const OUTSIDE_RAYS_MAX = 4000
const COARSE = globalThis.matchMedia?.("(pointer: coarse)")?.matches
const BUDGET = COARSE ? 200_000 : 450_000
const HISTORY = 30
// clay_region.DAB_FACING: a dab paints faces turned less than ~84° from its own normal.
const DAB_FACING = 0.1

const ICON = "M4 4h16v16H4zM4 9h16M4 14h16M9 4v16M14 4v16"

export class TextureMode {
  onTheme() {
    PAINT_COLOR.copy(this.viewer.theme.tint)
    this.cursor?.material.color.copy(PAINT_COLOR)
    if (this.material) this.material.color.set(rowColor(this.viewer.objects.get(this.p?.object)?.row || {role: "part"}))
  }

  constructor(viewer, {onOpen, onPaint} = {}) {
    this.viewer = viewer
    this.onOpen = onOpen
    this.onPaint = onPaint
    this.on = false
    this.p = null
    this.ops = []
    this.history = []
    this.before = false
    this.prep = null
    this.mesh = null
    this.tile = null
    this.tileKey = null
    this.maskKey = null
    this.paintVersion = 0
    this.stroke = null
    this.pointers = new Set()
    this.command = null
    this.buildUI()
    this.bindPointer()
  }

  // ---- the server's payload ------------------------------------------------------------

  set(payload) {
    if (!payload?.on) return this.stop()
    const first = !this.on || this.p?.object !== payload.object || this.p?.base !== payload.base
    this.p = payload
    if (first) {
      this.on = true
      this.before = false
      this.command = payload.command?.n
      this.ops = payload.restore || []
      this.history = []
      this.replayed = false
      const v = this.viewer
      if (v.surface?.active) v.surface.stop()
      v.set({measure: false, move: false, explode: false, motion: false, playing: false})
      v.select(payload.object, {silent: true})
      v.focusSelection()
    } else if (payload.restore) {
      this.ops = payload.restore
      this.replayed = false
    }
    if (payload.command && payload.command.n !== this.command) {
      this.command = payload.command.n
      if (!first) this.run(payload.command.name)
    }
    this.applyControls()
    this.refresh()
  }

  stop() {
    if (!this.on) return
    this.on = false
    this.endStroke(false)
    this.cursor?.removeFromParent()
    this.detach()
    const entry = this.p && this.viewer.objects.get(this.p.object)
    if (entry?.content) entry.content.visible = true
    this.p = null
    this.applyControls()
    this.viewer.set({})
  }

  // A slider being dragged in the panel: {name, value}, before the server has it.
  live({name, value} = {}) {
    if (!this.on || value === undefined || value === "") return
    const n = Number(value)
    if (name === "brush" || name === "fill_angle") this.p[name] = n
    else if (name === "offset_u" || name === "offset_v") {
      const [u, v] = this.p.params.offset || [0, 0]
      this.p.params.offset = name === "offset_u" ? [n, v] : [u, n]
    } else if (name in this.p.params) this.p.params[name] = Number.isNaN(n) ? value : n
    else return
    this.refresh()
  }

  // The tool, or null: the paint tools take one finger.
  tool() {
    return this.on && !this.p?.busy ? this.p?.tool || null : null
  }

  // Called by the viewer after its state or the scene changes.
  sync(state) {
    const e = state.selected && this.texturable(this.viewer.objects.get(state.selected))
    this.pill.hidden = this.viewer.readOnly || this.on || !e || !this.onOpen || state.move || state.measure || this.viewer.surface?.active
    this.row.hidden = !this.on
    if (this.on) this.refresh()
  }

  texturable(e) {
    return e && e.kind === "object" && e.row.role === "part" && /\.stl(\?|$)/i.test(e.url || "") ? e : null
  }

  // ---- strokes ----------------------------------------------------------------------------

  run(name) {
    if (!this.prep) return
    if (name === "undo") {
      if (!this.history.length) return
      this.ops = this.history.pop()
      return this.paintChanged(true)
    }
    this.history.push(this.ops)
    if (this.history.length > HISTORY) this.history.shift()
    if (name === "clear") this.ops = []
    if (name === "all") this.ops = [{add: true, all: true}]
    this.paintChanged(true)
  }

  paintChanged(send) {
    this.replay()
    this.refresh()
    if (send) this.sendPaint()
  }

  // Paint state per piece of the split mesh, from the strokes in order.
  replay() {
    const prep = this.prep
    if (!prep) return
    prep.paint.fill(0)
    for (const op of this.ops) this.apply(op, op.dabs || [])
    this.replayed = true
    this.painted()
  }

  // Applies a stroke (or, while a brush stroke goes on, just its new dabs).
  apply(op, dabs) {
    const prep = this.prep
    const paint = prep.paint
    const value = op.add === false ? 0 : 1
    if (op.all) paint.fill(value)
    else if (op.faces) {
      for (const face of op.faces) {
        for (let k = prep.byFace.start[face]; k < prep.byFace.start[face + 1]; k++) paint[prep.byFace.items[k]] = value
      }
    } else {
      for (const d of dabs) {
        prep.grid.query(d[0], d[1], d[2], d[3], i => {
          if (prep.subNormals[3 * i] * d[4] + prep.subNormals[3 * i + 1] * d[5] + prep.subNormals[3 * i + 2] * d[6] > DAB_FACING) paint[i] = value
        })
      }
    }
    this.paintVersion++
  }

  painted() {
    const prep = this.prep
    let area = 0
    for (let i = 0; i < prep.paint.length; i++) if (prep.paint[i]) area += prep.subAreas[i]
    prep.paintedArea = area
    return area
  }

  // The faces of the STL any stroke may cover (a superset: the plugin's coarse region),
  // and the strokes, rounded, for the selection file.
  sendPaint() {
    clearTimeout(this.sendTimer)
    this.sendTimer = setTimeout(() => {
      if (!this.on || !this.onPaint || !this.prep) return
      const prep = this.prep
      const any = prep.paint.some(x => x)
      let triangles = []
      if (any) {
        const touched = new Uint8Array(prep.g.count)
        for (const op of this.ops) {
          if (op.add === false) continue
          if (op.all) touched.fill(1)
          else if (op.faces) for (const f of op.faces) touched[f] = 1
          else for (const d of op.dabs) prep.grid.query(d[0], d[1], d[2], d[3] + 2 * prep.length, i => (touched[prep.parent[i]] = 1))
        }
        for (let f = 0; f < touched.length; f++) if (touched[f]) triangles.push(f)
      }
      const round = x => Math.round(x * 1000) / 1000
      const strokes = this.ops.map(op => (op.dabs ? {add: op.add !== false, dabs: op.dabs.map(d => d.map(round))} : op))
      this.onPaint({object: this.p.object, triangles, strokes: any ? strokes : [], can_undo: this.history.length > 0})
    }, 250)
  }

  // ---- the preview ----------------------------------------------------------------------

  baseEntry() {
    const v = this.viewer
    return this.p && (v.objects.get(this.p.base) || v.objects.get(this.p.object))
  }

  baseGeometry() {
    const g = this.baseEntry()?.meshes[0]?.geometry
    return g && !g.index ? g : null
  }

  refresh() {
    if (!this.on) return
    const entry = this.viewer.objects.get(this.p.object)
    const geometry = this.baseGeometry()
    if (!entry?.content || !geometry) return this.note("Loading the part…")
    if (this.prep?.geometry !== geometry) {
      this.note("Preparing the preview…")
      this.prepare(geometry)
    }
    if (!this.replayed) this.replay()
    if (this.mesh.parent !== entry.group) entry.group.add(this.mesh)
    this.loadTile()
    this.updateMask()
    this.updateUniforms()
    // Plain is the same mesh with no depth: the part as it is without this texture (a
    // textured part's source, not its current texture).
    entry.content.visible = !this.tile
    this.mesh.visible = !!this.tile
    this.renderRow()
    this.viewer.requestRender()
  }

  detach() {
    this.mesh?.removeFromParent()
    this.pick?.removeFromParent()
  }

  // Welds the STL, splits it finely, and builds the mesh the shader displaces.
  prepare(geometry) {
    this.detach()
    this.mesh?.geometry.dispose()
    const g = faceGraph(geometry)
    const pos = geometry.attributes.position.array
    const nv = g.vertices
    const verts = new Float32Array(nv * 3)
    for (let i = 0; i < g.count * 3; i++) verts.set(pos.subarray(3 * i, 3 * i + 3), 3 * g.ids[i])
    let area = 0
    for (let f = 0; f < g.count; f++) area += g.areas[f]
    // When the split runs out of budget before every edge is short it starts again coarser:
    // an even mesh reads better than a fine one with long needles left in it.
    let length = Math.max(0.15, Math.sqrt(area / (FACE_AREA * BUDGET)))
    let sub = subdivide(verts, g.ids, g.count, length, BUDGET * 1.25)
    for (let tries = 0; sub.capped && tries < 5; tries++) {
      length *= 1.4
      sub = subdivide(verts, g.ids, g.count, length, BUDGET * 1.25)
    }
    console.info(`[texture] preview: ${sub.f.length / 3} faces at ${length.toFixed(2)} mm${sub.capped ? ", capped" : ""}`)
    const {normals, crease} = vertexNormals(sub.v, sub.f)
    const n = sub.v.length / 3
    const geo = new THREE.BufferGeometry()
    geo.setAttribute("position", new THREE.BufferAttribute(sub.v, 3))
    geo.setAttribute("normal", new THREE.BufferAttribute(normals, 3))
    geo.setAttribute("aMask", new THREE.BufferAttribute(new Float32Array(n).fill(1), 1))
    geo.setAttribute("aPaint", new THREE.BufferAttribute(new Float32Array(n), 1))
    geo.setIndex(new THREE.BufferAttribute(sub.f, 1))
    geo.computeBoundingSphere()
    geo.boundingSphere.radius += 5
    geo.computeBoundingBox()
    const faces = faceData(sub.v, sub.f)
    this.prep = {
      geometry,
      g,
      v: sub.v,
      f: sub.f,
      parent: sub.parent,
      crease,
      adjacency: adjacency(sub.v, sub.f),
      length,
      hidden: null,
      centroids: centroids(pos, g.count),
      subNormals: faces.normals,
      subAreas: faces.areas,
      grid: new Grid(faces.centroids, Math.max(1, 4 * length)),
      byFace: groupBy(sub.parent, g.count),
      paint: new Uint8Array(sub.parent.length),
      paintedArea: 0,
    }
    trackModeCache(geometry, "texture", this.prep)
    if (!this.mesh) {
      this.material = previewMaterial(this.viewer.plane)
      this.mesh = new THREE.Mesh(geo, this.material)
      this.mesh.raycast = () => {}
      this.mesh.renderOrder = 1
      this.pick = new THREE.Mesh(geometry, new THREE.MeshBasicMaterial({visible: false, side: THREE.DoubleSide}))
    } else {
      this.mesh.geometry = geo
      this.pick.geometry = geometry
    }
    this.maskKey = null
    this.replayed = false
  }

  loadTile() {
    const t = this.p.tile
    const key = t?.url
    if (!key || key === this.tileKey) return
    this.tileKey = key
    const done = texture => {
      if (this.tileKey !== key) return texture.dispose()
      this.tile?.dispose()
      texture.wrapS = texture.wrapT = THREE.RepeatWrapping
      texture.colorSpace = THREE.NoColorSpace
      texture.minFilter = THREE.LinearMipmapLinearFilter
      texture.generateMipmaps = true
      texture.needsUpdate = true
      this.tile = texture
      this.tilePx = texture.image.width
      this.tileAspect = texture.image.height / texture.image.width
      this.material.userData.uniforms.uTile.value = texture
      this.refresh()
    }
    if (t.photo) photoTile(key).then(done, err => this.note(`Couldn't read that image: ${err.message || err}`))
    else new THREE.TextureLoader().load(key, done, undefined, () => this.note("Couldn't load the texture"))
  }

  // Which pieces get the texture, eased off toward the region's edge and creases.
  updateMask() {
    const p = this.p.params
    const prep = this.prep
    const extra = p.extra || {include: [], exclude: []}
    const key = JSON.stringify([p.top, p.bottom, p.paint, p.outside_only, p.edge_fade, p.projection, p.axis, extra, this.paintVersion, prep.length])
    if (key === this.maskKey) return
    this.maskKey = key
    const g = prep.g
    // The plugin's region: any include rule (or none), then no exclude rule. The angle
    // masks are exclude rules, the paint one more rule.
    const masks = [p.top > 0 && {side: "top", within_deg: p.top}, p.bottom > 0 && {side: "bottom", within_deg: p.bottom}].filter(Boolean)
    // The paint counts once anything is painted, as the selection does; painting "only
    // here" replaces the agent's include rules.
    const paint = prep.paintedArea > 0 ? prep.paint : null
    const paintIn = paint && p.paint !== "exclude"
    const paintOut = paint && p.paint === "exclude"
    const include = paintIn ? [] : (extra.include || []).map(rule => faceRule(g, prep.centroids, rule, 1))
    const exclude = [...(extra.exclude || []), ...masks].map(rule => faceRule(g, prep.centroids, rule, 0))
    const hidden = p.outside_only ? this.hiddenFaces() : null
    const {f: faces, parent} = prep
    const nsub = parent.length
    const inSub = new Uint8Array(nsub)
    const inBase = new Uint8Array(g.count)
    let regionArea = 0
    for (let i = 0; i < nsub; i++) {
      const f = parent[i]
      if (g.areas[f] <= 1e-12 || (hidden && hidden[f])) continue
      let ok = !include.length && !paintIn
      for (const m of include) if (m[f]) ok = true
      if (paintIn && paint[i]) ok = true
      if (!ok) continue
      for (const m of exclude) if (m[f]) ok = false
      if (paintOut && paint[i]) ok = false
      if (!ok) continue
      inSub[i] = 1
      inBase[f] = 1
      regionArea += prep.subAreas[i]
    }
    let others = 0
    for (let f = 0; f < g.count; f++) if (!inBase[f]) others++
    prep.inRegion = inBase
    prep.regionArea = regionArea
    prep.others = others

    const n = prep.v.length / 3
    const seed = new Uint8Array(n)
    const touches = new Uint8Array(n)
    for (let i = 0; i < nsub; i++) {
      const on = inSub[i]
      for (let k = 0; k < 3; k++) {
        const v = faces[3 * i + k]
        if (on) touches[v] = 1
        else seed[v] = 1
      }
    }
    for (let v = 0; v < n; v++) if (prep.crease[v]) seed[v] = 1
    const fadeMm = Math.max(0, Number(p.edge_fade) || 0)
    const dist = fadeMm > 0 ? dijkstra(prep.adjacency, seed, fadeMm) : null
    const mask = this.mesh.geometry.attributes.aMask
    for (let v = 0; v < n; v++) {
      let m = touches[v] && !seed[v] ? 1 : 0
      if (m && dist) {
        const t = Math.min(1, dist[v] / fadeMm)
        m = t * t * (3 - 2 * t)
      }
      mask.array[v] = m
    }
    mask.needsUpdate = true
    this.drawPaint()
    prep.frame = chooseFrame(prep, p)
  }

  // Region faces that look into the part: a ray along the normal hits it, and so do three
  // of four rays tilted 35° off it (the plugin's test). Only on meshes small enough to
  // cast from every face; a scan's preview textures its bores too.
  hiddenFaces() {
    const prep = this.prep
    if (prep.hidden) return prep.hidden
    const g = prep.g
    if (g.count > OUTSIDE_RAYS_MAX) return (prep.hidden = new Uint8Array(g.count))
    const hidden = new Uint8Array(g.count)
    const mesh = new THREE.Mesh(prep.geometry, new THREE.MeshBasicMaterial({side: THREE.DoubleSide}))
    mesh.updateMatrixWorld()
    const ray = new THREE.Raycaster()
    const o = new THREE.Vector3()
    const d = new THREE.Vector3()
    const e1 = new THREE.Vector3()
    const e2 = new THREE.Vector3()
    const t = new THREE.Vector3()
    const c = Math.cos((35 * Math.PI) / 180)
    const s = Math.sin((35 * Math.PI) / 180)
    const hits = (origin, dir) => {
      ray.set(origin, dir)
      return ray.intersectObject(mesh, false).length > 0
    }
    for (let f = 0; f < g.count; f++) {
      d.fromArray(g.normals, 3 * f)
      if (d.lengthSq() < 0.5) continue
      o.fromArray(prep.centroids, 3 * f).addScaledVector(d, 1e-3)
      if (!hits(o, d)) continue
      e1.set(0, 0, 1)
      if (Math.abs(d.z) > 0.9) e1.set(1, 0, 0)
      e1.cross(d).normalize()
      e2.crossVectors(d, e1)
      let n = 0
      for (const [a, b] of [
        [e1, 1],
        [e1, -1],
        [e2, 1],
        [e2, -1],
      ])
        n += hits(o, t.copy(d).multiplyScalar(c).addScaledVector(a, b * s))
      if (n >= 3) hidden[f] = 1
    }
    mesh.material.dispose()
    return (prep.hidden = hidden)
  }

  updateUniforms() {
    const p = this.p.params
    const frame = this.prep.frame
    const u = this.material.userData.uniforms
    const photo = !!this.p.tile?.photo
    // A photo's tile holds it twice each way, mirrored, so it is seamless.
    let tileW = (photo ? 2 : 1) * (Number(p.scale) || 5)
    let tileH = tileW * (photo ? this.tileAspect || 1 : this.p.tile?.aspect || 1)
    let rotation = Number(p.rotation) || 0
    let around = 0
    if (frame.kind === "cylinder" || frame.kind === "sphere") {
      const snap = seamless(2 * Math.PI * frame.radius, tileW, tileH, rotation)
      tileW *= snap.factor
      tileH *= snap.factor
      rotation = snap.rotation
      around = snap.around
    }
    const r = (rotation * Math.PI) / 180
    u.uTileW.value = tileW
    u.uTileH.value = tileH
    u.uCosR.value = Math.cos(r)
    u.uSinR.value = Math.sin(r)
    u.uOffset.value.set(...(p.offset || [0, 0]).map(Number))
    u.uDepth.value = this.before ? 0 : Number(p.depth) || 0
    u.uBias.value = {out: 0, in: -1, both: -0.5}[p.direction] ?? 0
    u.uInvert.value = p.invert ? 1 : 0
    u.uKind.value = {triplanar: 0, box: 1, cylinder: 2, sphere: 3, planar: 4}[frame.kind] ?? 0
    u.uFallback.value = frame.fallback ? 1 : 0
    u.uAxis.value.copy(frame.axis)
    u.uE1.value.copy(frame.e1)
    u.uE2.value.copy(frame.e2)
    u.uCenter.value.copy(frame.center)
    u.uRadius.value = frame.radius
    // Blurred like the plugin's tile: to the vertex spacing, plus any smoothing.
    const pxPerMm = (this.tilePx || 512) / tileW
    const sigma = Math.hypot(0.5 * this.prep.length, Number(p.smoothing) || 0) * pxPerMm
    u.uLod.value = Math.max(0, Math.log2(Math.max(1, sigma * 1.5)))
    u.uLodFine.value = Math.max(0, Math.log2(Math.max(1, (Number(p.smoothing) || 0) * pxPerMm * 1.5)))
    u.uPxPerMm.value = pxPerMm
    u.uEps.value = Math.max(0.05, 0.75 * this.prep.length)
    u.uShowPaint.value = !this.before && this.tool() ? 1 : 0
    this.material.color.set(rowColor(this.viewer.objects.get(this.p.object)?.row || {role: "part"}))
    if (this.viewer.theme) PAINT_COLOR.copy(this.viewer.theme.tint)
    this.frameInfo = {kind: frame.kind, axis: frame.axisName, around, tileW}
    this.report()
  }

  // The panel shows the triangle estimate (the plugin's own formula), what auto chose and
  // how much is painted.
  report() {
    const p = this.p.params
    const prep = this.prep
    const detail = this.p.tile?.detail || 10
    const tileW = this.frameInfo.tileW
    let length = Number(p.resolution) || Math.max(MIN_RES, Math.min(tileW / detail, Number(p.depth) || 0.6))
    length = Math.max(length, MIN_RES)
    const budget = Number(p.max_triangles) || 1_000_000
    let estimate = prep.regionArea / (FACE_AREA * length * length) + prep.others
    let capped = false
    if (estimate > budget) {
      length *= Math.sqrt(estimate / (0.9 * budget))
      estimate = 0.9 * budget
      capped = true
    }
    const detail_ = {
      triangles: Math.round(estimate),
      resolution: Math.round(length * 100) / 100,
      capped,
      projection: this.frameInfo.kind,
      axis: this.frameInfo.axis,
      around: this.frameInfo.around,
      painted: Math.round(prep.paintedArea * 10) / 10,
      area: Math.round(prep.regionArea),
    }
    const key = JSON.stringify(detail_)
    if (key === this.reported) return
    this.reported = key
    this.lastStats = detail_
    window.dispatchEvent(new CustomEvent("clay:texture-stats", {detail: detail_}))
  }

  // ---- painting --------------------------------------------------------------------------

  // With a tool, every press paints and the paint scheme turns with the right button and
  // two fingers (navigation.js).
  applyControls() {
    this.viewer.controls.useScheme(this.tool() ? "paint" : "default")
    if (!this.tool() && this.cursor) this.cursor.visible = false
  }

  bindPointer() {
    const v = this.viewer
    const canvas = v.renderer.domElement
    const signal = v.unbind.signal
    canvas.addEventListener(
      "pointerdown",
      e => {
        this.pointers.add(e.pointerId)
        if (!this.tool()) return
        // A second finger turns the view: the stroke it interrupts is undone.
        if (this.pointers.size > 1) return this.endStroke(false)
        if (e.pointerType === "mouse" && e.button !== 0) return
        // Cmd or Ctrl turns about the spot instead.
        if (e.metaKey || e.ctrlKey) return
        v.controls.claim(e.pointerId)
        if (!this.prep) return
        const add = !this.p.erase !== e.shiftKey
        this.stroke = {id: e.pointerId, x: e.clientX, y: e.clientY, moved: false, before: this.ops, op: null, add}
        if (this.p.tool === "brush") this.paintAt(e.clientX, e.clientY)
      },
      {signal},
    )
    canvas.addEventListener(
      "pointermove",
      e => {
        if (!this.tool() || !this.prep) return
        if (this.p.tool === "brush") this.hover(e.clientX, e.clientY)
        const s = this.stroke
        if (!s || e.pointerId !== s.id) return
        if (Math.hypot(e.clientX - s.x, e.clientY - s.y) > 6) s.moved = true
        if (this.p.tool === "brush") this.paintAt(e.clientX, e.clientY)
      },
      {signal},
    )
    const up = e => {
      this.pointers.delete(e.pointerId)
      const s = this.stroke
      if (!s || e.pointerId !== s.id) return
      if (e.type === "pointerup" && this.p.tool !== "brush" && !s.moved) this.paintAt(e.clientX, e.clientY)
      this.endStroke(e.type === "pointerup")
    }
    canvas.addEventListener("pointerup", up, {signal})
    canvas.addEventListener("pointercancel", up, {signal})
    canvas.addEventListener(
      "pointerleave",
      () => {
        if (!this.cursor?.visible) return
        this.cursor.visible = false
        v.requestRender()
      },
      {signal},
    )
  }

  endStroke(keep) {
    const s = this.stroke
    this.stroke = null
    if (!s || !s.op) return
    if (!keep) {
      this.ops = s.before
      return this.paintChanged(false)
    }
    this.history.push(s.before)
    if (this.history.length > HISTORY) this.history.shift()
    this.maskKey = null
    this.refresh()
    this.sendPaint()
  }

  hit(clientX, clientY) {
    const v = this.viewer
    const entry = v.objects.get(this.p.object)
    if (!entry || !this.pick) return null
    if (this.pick.parent !== entry.group) entry.group.add(this.pick)
    const rect = v.renderer.domElement.getBoundingClientRect()
    const ndc = new THREE.Vector2(((clientX - rect.left) / rect.width) * 2 - 1, -((clientY - rect.top) / rect.height) * 2 + 1)
    v.raycaster.setFromCamera(ndc, v.camera)
    v.objects.root.updateMatrixWorld()
    const clip = v.state.section ? v.plane : null
    const h = v.raycaster.intersectObject(this.pick, false).find(h => !clip || clip.distanceToPoint(h.point) >= -1e-3)
    if (!h || h.faceIndex == null) return null
    return {face: h.faceIndex, point: this.pick.worldToLocal(h.point.clone()), world: h.point}
  }

  // A brush adds a dab wherever it has moved a third of its radius; a fill or a face pick
  // is one stroke of faces.
  paintAt(clientX, clientY) {
    const s = this.stroke
    const h = this.hit(clientX, clientY)
    if (!s || !h) return
    const g = this.prep.g
    if (this.p.tool === "brush") {
      const r = Number(this.p.brush) || 3
      const last = s.op?.dabs.at(-1)
      if (last && Math.hypot(last[0] - h.point.x, last[1] - h.point.y, last[2] - h.point.z) < r / 3) return
      const n = g.normals
      const dab = [h.point.x, h.point.y, h.point.z, r, n[3 * h.face], n[3 * h.face + 1], n[3 * h.face + 2]]
      if (!s.op) {
        s.op = {add: s.add, dabs: []}
        this.ops = [...this.ops, s.op]
      }
      s.op.dabs.push(dab)
      this.apply(s.op, [dab])
    } else {
      const faces = this.p.tool === "fill" ? floodFill(g, h.face, Number(this.p.fill_angle) || 20) : [h.face]
      s.op = {add: s.add, faces}
      this.ops = [...this.ops, s.op]
      this.apply(s.op)
    }
    this.painted()
    this.drawPaint()
    this.viewer.requestRender()
  }

  hover(clientX, clientY) {
    if (this.pointers.size > 1) return
    const h = this.hit(clientX, clientY)
    if (!this.cursor) {
      const geo = new THREE.RingGeometry(0.86, 1, 48)
      const mat = new THREE.MeshBasicMaterial({color: PAINT_COLOR, transparent: true, opacity: 0.9, depthTest: false, side: THREE.DoubleSide})
      this.cursor = new THREE.Mesh(geo, mat)
      this.cursor.renderOrder = 100000
      this.cursor.raycast = () => {}
    }
    if (!h) {
      this.cursor.visible = false
      return this.viewer.requestRender()
    }
    if (this.cursor.parent !== this.viewer.scene) this.viewer.scene.add(this.cursor)
    const n = new THREE.Vector3().fromArray(this.prep.g.normals, 3 * h.face).transformDirection(this.pick.matrixWorld)
    this.cursor.position.copy(h.world).addScaledVector(n, 0.05)
    this.cursor.quaternion.setFromUnitVectors(new THREE.Vector3(0, 0, 1), n)
    this.cursor.scale.setScalar(Number(this.p.brush) || 3)
    this.cursor.visible = true
    this.viewer.requestRender()
  }

  // The paint as a tint over the preview, while a paint tool is out.
  drawPaint() {
    if (!this.mesh || !this.prep) return
    const attr = this.mesh.geometry.attributes.aPaint
    attr.array.fill(0)
    const {f, paint} = this.prep
    for (let i = 0; i < paint.length; i++) {
      if (!paint[i]) continue
      attr.array[f[3 * i]] = attr.array[f[3 * i + 1]] = attr.array[f[3 * i + 2]] = 1
    }
    attr.needsUpdate = true
    if (this.material) this.material.userData.uniforms.uShowPaint.value = !this.before && this.tool() ? 1 : 0
  }

  // ---- the row over the view ----------------------------------------------------------------

  buildUI() {
    const el = (tag, attrs = {}, children = []) => {
      const node = document.createElement(tag)
      for (const [k, v] of Object.entries(attrs)) k === "text" ? (node.textContent = v) : node.setAttribute(k, v)
      node.append(...children)
      return node
    }
    this.pill = el("button", {type: "button", class: "cv-tex-pill", title: "Give this part a surface texture", hidden: "", id: "viewer-texture-pill"})
    this.pill.innerHTML = `<svg viewBox="0 0 24 24" aria-hidden="true"><path d="${ICON}"/></svg>Texture`
    this.pill.addEventListener("click", () => {
      const id = this.viewer.state.selected
      if (id && !this.viewer.readOnly) this.onOpen?.(id)
    })
    this.noteEl = el("span", {class: "cv-note"})
    const seg = el("div", {class: "cv-seg", role: "group", "aria-label": "Before and after"})
    this.segButtons = [
      ["after", "Textured"],
      ["before", "Plain"],
    ].map(([value, label]) => {
      const b = el("button", {type: "button", text: label, id: `viewer-texture-${value}`})
      b.addEventListener("click", () => {
        this.before = value === "before"
        this.refresh()
      })
      seg.append(b)
      return [value, b]
    })
    this.row = el("div", {class: "cv-row cv-panel cv-tex-row", hidden: "", id: "viewer-texture-row"}, [this.noteEl, seg])
    const root = this.viewer.root
    root.querySelector(".cv-top")?.append(this.pill)
    const dock = root.querySelector(".cv-dock")
    dock?.insertBefore(this.row, dock.querySelector(".cv-bar"))
  }

  note(text) {
    this.noteText = text
    if (this.noteEl) this.noteEl.textContent = text
  }

  renderRow() {
    for (const [value, b] of this.segButtons) b.setAttribute("aria-pressed", String((value === "before") === this.before))
    const p = this.p
    const verb = p.erase ? "erase" : "paint"
    let text
    if (p.busy) text = "Applying… the preview stays until it's done."
    else if (this.before) text = "Without the texture."
    else if (p.tool === "brush") text = COARSE ? `Drag to ${verb} · two fingers turn` : `Drag to ${verb} · right-drag turns · Shift ${p.erase ? "paints" : "erases"}`
    else if (p.tool === "fill") text = `Tap a face to ${verb} it and its neighbours within ${p.fill_angle || 20}°`
    else if (p.tool === "face") text = `Tap faces to ${verb} them one at a time`
    else text = "Live preview: close to the result"
    this.note(text)
  }
}

const SIDES = {top: [0, 0, 1], bottom: [0, 0, -1], front: [0, -1, 0], back: [0, 1, 0], left: [-1, 0, 0], right: [1, 0, 0]}

// One of clay_region's rules on the part's faces: side, normal, box and z as the plugin
// reads them. Rules about other objects (inside, near), bodies and other selections give
// `unknown`: an include matches everywhere and an exclude nowhere, so the preview never
// hides texture the plugin may put there.
function faceRule(g, cents, rule, unknown) {
  const out = new Uint8Array(g.count)
  const n = g.normals
  const within = ((rule.within_deg ?? 30) * Math.PI) / 180
  let test = () => unknown
  if (rule.side === "sides") test = f => Math.abs(n[3 * f + 2]) <= Math.sin(within) + 1e-9
  else if (rule.side || rule.normal) {
    const d = new THREE.Vector3(...(SIDES[rule.side] || rule.normal || [0, 0, 1])).normalize()
    test = f => n[3 * f] * d.x + n[3 * f + 1] * d.y + n[3 * f + 2] * d.z >= Math.cos(within) - 1e-9
  } else if (rule.box) {
    const [a, b] = rule.box
    const lo = a.map((x, k) => Math.min(x, b[k]))
    const hi = a.map((x, k) => Math.max(x, b[k]))
    test = f => [0, 1, 2].every(k => cents[3 * f + k] >= lo[k] && cents[3 * f + k] <= hi[k])
  } else if (rule.z) {
    const [z0, z1] = [Math.min(...rule.z), Math.max(...rule.z)]
    test = f => cents[3 * f + 2] >= z0 && cents[3 * f + 2] <= z1
  }
  for (let f = 0; f < g.count; f++) out[f] = test(f) ? 1 : 0
  return out
}

// A grid of points for "every point within r of here".
class Grid {
  constructor(points, cell) {
    this.points = points
    this.cell = cell
    this.cells = new Map()
    const n = points.length / 3
    for (let i = 0; i < n; i++) {
      const key = this.key(Math.floor(points[3 * i] / cell), Math.floor(points[3 * i + 1] / cell), Math.floor(points[3 * i + 2] / cell))
      let list = this.cells.get(key)
      if (!list) this.cells.set(key, (list = []))
      list.push(i)
    }
  }

  key(x, y, z) {
    return `${x},${y},${z}`
  }

  query(x, y, z, r, fn) {
    const c = this.cell
    const p = this.points
    const r2 = r * r
    for (let i = Math.floor((x - r) / c); i <= Math.floor((x + r) / c); i++) {
      for (let j = Math.floor((y - r) / c); j <= Math.floor((y + r) / c); j++) {
        for (let k = Math.floor((z - r) / c); k <= Math.floor((z + r) / c); k++) {
          const list = this.cells.get(this.key(i, j, k))
          if (!list) continue
          for (const q of list) {
            const dx = p[3 * q] - x
            const dy = p[3 * q + 1] - y
            const dz = p[3 * q + 2] - z
            if (dx * dx + dy * dy + dz * dz <= r2) fn(q)
          }
        }
      }
    }
  }
}

// Each face's centroid, unit normal and area.
function faceData(v, f) {
  const nf = f.length / 3
  const centroids = new Float32Array(nf * 3)
  const normals = new Float32Array(nf * 3)
  const areas = new Float32Array(nf)
  for (let i = 0; i < nf; i++) {
    const [a, b, c] = [f[3 * i], f[3 * i + 1], f[3 * i + 2]]
    for (let k = 0; k < 3; k++) centroids[3 * i + k] = (v[3 * a + k] + v[3 * b + k] + v[3 * c + k]) / 3
    const ux = v[3 * b] - v[3 * a]
    const uy = v[3 * b + 1] - v[3 * a + 1]
    const uz = v[3 * b + 2] - v[3 * a + 2]
    const wx = v[3 * c] - v[3 * a]
    const wy = v[3 * c + 1] - v[3 * a + 1]
    const wz = v[3 * c + 2] - v[3 * a + 2]
    const cx = uy * wz - uz * wy
    const cy = uz * wx - ux * wz
    const cz = ux * wy - uy * wx
    const len = Math.hypot(cx, cy, cz)
    areas[i] = len / 2
    if (len > 0) {
      normals[3 * i] = cx / len
      normals[3 * i + 1] = cy / len
      normals[3 * i + 2] = cz / len
    }
  }
  return {centroids, normals, areas}
}

// The pieces of each original face, as compressed rows.
function groupBy(parent, count) {
  const start = new Uint32Array(count + 1)
  for (let i = 0; i < parent.length; i++) start[parent[i] + 1]++
  for (let f = 0; f < count; f++) start[f + 1] += start[f]
  const items = new Uint32Array(parent.length)
  const at = start.slice(0, count)
  for (let i = 0; i < parent.length; i++) items[at[parent[i]]++] = i
  return {start, items}
}

// ---- geometry ------------------------------------------------------------------------------

// Longest-edge bisection with shared midpoints (the plugin's subdivide, without its flips):
// neighbours always share the new vertices, so the displaced mesh has no cracks. `ids`
// holds three welded vertex ids per face. Returns positions, faces and each face's
// original face.
function subdivide(verts, ids, count, length, maxFaces) {
  let v = verts
  let nv = verts.length / 3
  // Faces welded down to a line (a fan's centre written twice) go: they have no area, and
  // bisection would split them, and their neighbours, forever.
  const keep = []
  for (let i = 0; i < count; i++) {
    const [a, b, c] = [ids[3 * i], ids[3 * i + 1], ids[3 * i + 2]]
    if (a !== b && b !== c && c !== a) keep.push(i)
  }
  let f = new Uint32Array(keep.length * 3)
  keep.forEach((i, j) => f.set(ids.subarray(3 * i, 3 * i + 3), 3 * j))
  let parent = Uint32Array.from(keep)
  const l2 = length * length
  const K = 2 ** 22
  let capped = false
  let done = false
  for (let round = 0; round < 40; round++) {
    const nf = f.length / 3
    const mids = new Map()
    for (let i = 0; i < nf; i++) {
      let best = -1
      let bestL = l2
      for (let k = 0; k < 3; k++) {
        const a = f[3 * i + k]
        const b = f[3 * i + ((k + 1) % 3)]
        const dx = v[3 * a] - v[3 * b]
        const dy = v[3 * a + 1] - v[3 * b + 1]
        const dz = v[3 * a + 2] - v[3 * b + 2]
        const d = dx * dx + dy * dy + dz * dz
        if (d > bestL) {
          bestL = d
          best = k
        }
      }
      if (best < 0) continue
      const a = f[3 * i + best]
      const b = f[3 * i + ((best + 1) % 3)]
      mids.set(a < b ? a * K + b : b * K + a, -1)
    }
    if (!mids.size) {
      done = true
      break
    }
    if (nf * 1.5 > maxFaces) {
      capped = true
      break
    }
    const grown = new Float32Array((nv + mids.size) * 3)
    grown.set(v.subarray(0, nv * 3))
    for (const key of mids.keys()) {
      const a = Math.floor(key / K)
      const b = key % K
      grown[3 * nv] = (v[3 * a] + v[3 * b]) / 2
      grown[3 * nv + 1] = (v[3 * a + 1] + v[3 * b + 1]) / 2
      grown[3 * nv + 2] = (v[3 * a + 2] + v[3 * b + 2]) / 2
      mids.set(key, nv++)
    }
    v = grown
    const out = []
    const outParent = []
    const mid = (a, b) => mids.get(a < b ? a * K + b : b * K + a) ?? -1
    for (let i = 0; i < nf; i++) {
      const p = [f[3 * i], f[3 * i + 1], f[3 * i + 2]]
      const m = [mid(p[0], p[1]), mid(p[1], p[2]), mid(p[2], p[0])]
      const split = (m[0] >= 0) + (m[1] >= 0) + (m[2] >= 0)
      const add = (...t) => {
        out.push(...t)
        outParent.push(parent[i])
      }
      if (split === 0) add(p[0], p[1], p[2])
      else if (split === 1) {
        const k = m.findIndex(x => x >= 0)
        const [a, b, c] = [p[k], p[(k + 1) % 3], p[(k + 2) % 3]]
        add(a, m[k], c)
        add(m[k], b, c)
      } else if (split === 2) {
        const k = (m.findIndex(x => x < 0) + 2) % 3 // the corner opposite the unsplit edge
        const [a, b, c] = [p[k], p[(k + 1) % 3], p[(k + 2) % 3]]
        const mab = m[k]
        const mca = m[(k + 2) % 3]
        add(a, mab, mca)
        // the quad mab, b, c, mca splits along its shorter diagonal
        if (dist2(v, mab, c) <= dist2(v, b, mca)) {
          add(mab, b, c)
          add(mab, c, mca)
        } else {
          add(mab, b, mca)
          add(b, c, mca)
        }
      } else {
        add(p[0], m[0], m[2])
        add(p[1], m[1], m[0])
        add(p[2], m[2], m[1])
        add(m[0], m[1], m[2])
      }
    }
    f = Uint32Array.from(out)
    parent = Uint32Array.from(outParent)
    // Delaunay flips between coplanar faces round off the needles CAD meshes are made of
    // (a disc's fan, a cylinder's strips), which bisection alone keeps halving across.
    for (let pass = 0; pass < 6 && flipPass(v, f, parent); pass++);
  }
  return {v: v.slice(0, nv * 3), f, parent, capped: capped || !done}
}

// One pass of Delaunay flips between pairs of coplanar faces, in place (the plugin's
// _flip): each face flips at most once, and never onto an edge that exists. Returns how
// many flipped.
function flipPass(v, f, parent) {
  const nf = f.length / 3
  const K = 2 ** 22
  const key = (a, b) => (a < b ? a * K + b : b * K + a)
  const first = new Map()
  const pairs = []
  for (let i = 0; i < nf; i++) {
    for (let k = 0; k < 3; k++) {
      const e = key(f[3 * i + k], f[3 * i + ((k + 1) % 3)])
      const at = first.get(e)
      if (at === undefined) first.set(e, 3 * i + k)
      else pairs.push(at, 3 * i + k)
    }
  }
  const normal = i => {
    const [a, b, c] = [f[3 * i], f[3 * i + 1], f[3 * i + 2]]
    const ux = v[3 * b] - v[3 * a], uy = v[3 * b + 1] - v[3 * a + 1], uz = v[3 * b + 2] - v[3 * a + 2]
    const wx = v[3 * c] - v[3 * a], wy = v[3 * c + 1] - v[3 * a + 1], wz = v[3 * c + 2] - v[3 * a + 2]
    const x = uy * wz - uz * wy, y = uz * wx - ux * wz, z = ux * wy - uy * wx
    const len = Math.hypot(x, y, z)
    return len > 1e-12 ? [x / len, y / len, z / len] : null
  }
  const angle = (o, p, q) => {
    const ax = v[3 * p] - v[3 * o], ay = v[3 * p + 1] - v[3 * o + 1], az = v[3 * p + 2] - v[3 * o + 2]
    const bx = v[3 * q] - v[3 * o], by = v[3 * q + 1] - v[3 * o + 1], bz = v[3 * q + 2] - v[3 * o + 2]
    const c = (ax * bx + ay * by + az * bz) / (Math.hypot(ax, ay, az) * Math.hypot(bx, by, bz) + 1e-300)
    return Math.acos(Math.max(-1, Math.min(1, c)))
  }
  const used = new Uint8Array(nf)
  let flipped = 0
  for (let j = 0; j < pairs.length; j += 2) {
    const f1 = Math.floor(pairs[j] / 3), k1 = pairs[j] % 3
    const f2 = Math.floor(pairs[j + 1] / 3), k2 = pairs[j + 1] % 3
    if (used[f1] || used[f2]) continue
    const p = f[3 * f1 + k1], q = f[3 * f1 + ((k1 + 1) % 3)], o1 = f[3 * f1 + ((k1 + 2) % 3)]
    if (f[3 * f2 + k2] !== q) continue
    const o2 = f[3 * f2 + ((k2 + 2) % 3)]
    if (o1 === o2 || first.has(key(o1, o2))) continue
    const n1 = normal(f1), n2 = normal(f2)
    if (!n1 || !n2 || n1[0] * n2[0] + n1[1] * n2[1] + n1[2] * n2[2] < 1 - 1e-6) continue
    if (angle(o1, p, q) + angle(o2, p, q) - Math.PI <= 1e-6) continue
    f.set([o1, p, o2], 3 * f1)
    f.set([o1, o2, q], 3 * f2)
    first.set(key(o1, o2), -1)
    used[f1] = used[f2] = 1
    flipped++
  }
  return flipped
}

const dist2 = (v, a, b) => (v[3 * a] - v[3 * b]) ** 2 + (v[3 * a + 1] - v[3 * b + 1]) ** 2 + (v[3 * a + 2] - v[3 * b + 2]) ** 2

// Area-weighted vertex normals, and the vertices on a crease (faces meeting at more than
// 30°, or an edge without two faces), where the texture eases to nothing.
function vertexNormals(v, f) {
  const n = v.length / 3
  const nf = f.length / 3
  const normals = new Float32Array(n * 3)
  const fn = new Float32Array(nf * 3)
  for (let i = 0; i < nf; i++) {
    const [a, b, c] = [f[3 * i], f[3 * i + 1], f[3 * i + 2]]
    const ux = v[3 * b] - v[3 * a]
    const uy = v[3 * b + 1] - v[3 * a + 1]
    const uz = v[3 * b + 2] - v[3 * a + 2]
    const wx = v[3 * c] - v[3 * a]
    const wy = v[3 * c + 1] - v[3 * a + 1]
    const wz = v[3 * c + 2] - v[3 * a + 2]
    const cx = uy * wz - uz * wy
    const cy = uz * wx - ux * wz
    const cz = ux * wy - uy * wx
    for (const x of [a, b, c]) {
      normals[3 * x] += cx
      normals[3 * x + 1] += cy
      normals[3 * x + 2] += cz
    }
    const len = Math.hypot(cx, cy, cz) || 1
    fn[3 * i] = cx / len
    fn[3 * i + 1] = cy / len
    fn[3 * i + 2] = cz / len
  }
  for (let x = 0; x < n; x++) {
    const len = Math.hypot(normals[3 * x], normals[3 * x + 1], normals[3 * x + 2]) || 1
    normals[3 * x] /= len
    normals[3 * x + 1] /= len
    normals[3 * x + 2] /= len
  }
  const crease = new Uint8Array(n)
  const first = new Map()
  const count = new Map()
  const K = 2 ** 22
  for (let i = 0; i < nf; i++) {
    for (let k = 0; k < 3; k++) {
      const a = f[3 * i + k]
      const b = f[3 * i + ((k + 1) % 3)]
      const key = a < b ? a * K + b : b * K + a
      const other = first.get(key)
      if (other === undefined) {
        first.set(key, i)
        count.set(key, 1)
        continue
      }
      count.set(key, count.get(key) + 1)
      const dot = fn[3 * i] * fn[3 * other] + fn[3 * i + 1] * fn[3 * other + 1] + fn[3 * i + 2] * fn[3 * other + 2]
      if (dot < CREASE) crease[a] = crease[b] = 1
    }
  }
  for (const [key, c] of count) {
    if (c === 2) continue
    crease[Math.floor(key / K)] = crease[key % K] = 1
  }
  return {normals, crease}
}

// Each vertex's neighbours and the edge lengths to them, as compressed rows.
function adjacency(v, f) {
  const n = v.length / 3
  const deg = new Uint32Array(n + 1)
  for (let i = 0; i < f.length; i++) deg[f[i] + 1] += 2
  for (let x = 0; x < n; x++) deg[x + 1] += deg[x]
  const next = new Uint32Array(deg[n])
  const len = new Float32Array(deg[n])
  const at = deg.slice(0, n)
  for (let i = 0; i < f.length; i += 3) {
    for (let k = 0; k < 3; k++) {
      const a = f[i + k]
      const b = f[i + ((k + 1) % 3)]
      const d = Math.sqrt(dist2(v, a, b))
      next[at[a]] = b
      len[at[a]++] = d
      next[at[b]] = a
      len[at[b]++] = d
    }
  }
  return {start: deg, next, len}
}

// Distance along the mesh from the nearest seed, up to `limit` (Infinity past it).
function dijkstra(adj, seed, limit) {
  const n = seed.length
  const dist = new Float32Array(n).fill(Infinity)
  const heap = new Heap(n)
  for (let v = 0; v < n; v++) {
    if (!seed[v]) continue
    dist[v] = 0
    heap.push(v, 0)
  }
  while (heap.size) {
    const [v, d] = heap.pop()
    if (d > dist[v] || d > limit) continue
    for (let k = adj.start[v]; k < adj.start[v + 1]; k++) {
      const w = adj.next[k]
      const nd = d + adj.len[k]
      if (nd < dist[w] && nd <= limit) {
        dist[w] = nd
        heap.push(w, nd)
      }
    }
  }
  return dist
}

class Heap {
  constructor(capacity) {
    this.ids = new Uint32Array(Math.max(16, capacity))
    this.keys = new Float32Array(Math.max(16, capacity))
    this.size = 0
  }

  push(id, key) {
    if (this.size === this.ids.length) {
      const ids = new Uint32Array(this.size * 2)
      const keys = new Float32Array(this.size * 2)
      ids.set(this.ids)
      keys.set(this.keys)
      this.ids = ids
      this.keys = keys
    }
    let i = this.size++
    while (i > 0) {
      const p = (i - 1) >> 1
      if (this.keys[p] <= key) break
      this.ids[i] = this.ids[p]
      this.keys[i] = this.keys[p]
      i = p
    }
    this.ids[i] = id
    this.keys[i] = key
  }

  pop() {
    const top = [this.ids[0], this.keys[0]]
    const id = this.ids[--this.size]
    const key = this.keys[this.size]
    let i = 0
    for (;;) {
      let c = 2 * i + 1
      if (c >= this.size) break
      if (c + 1 < this.size && this.keys[c + 1] < this.keys[c]) c++
      if (this.keys[c] >= key) break
      this.ids[i] = this.ids[c]
      this.keys[i] = this.keys[c]
      i = c
    }
    this.ids[i] = id
    this.keys[i] = key
    return top
  }
}

function centroids(pos, count) {
  const out = new Float32Array(count * 3)
  for (let f = 0; f < count; f++) {
    for (let k = 0; k < 3; k++) out[3 * f + k] = (pos[9 * f + k] + pos[9 * f + 3 + k] + pos[9 * f + 6 + k]) / 3
  }
  return out
}

const AXES = {x: new THREE.Vector3(1, 0, 0), y: new THREE.Vector3(0, 1, 0), z: new THREE.Vector3(0, 0, 1)}

// The plugin's choose_projection: auto wraps a cylinder (with a triplanar fallback where
// the surface doesn't face out from the axis) when most of the region faces out from one
// axis, wrap for walls all round an axis, else triplanar. Returns the frame the shader reads.
function chooseFrame(prep, p) {
  const g = prep.g
  const inRegion = prep.inRegion
  const names = p.axis && p.axis !== "auto" ? [p.axis] : ["x", "y", "z"]
  const shapes = Object.fromEntries(names.map(nm => [nm, roundShape(g, prep.centroids, inRegion, AXES[nm])]))
  let name = names.reduce((a, b) => (shapes[b].radial > shapes[a].radial ? b : a))
  let {radial, center, radius} = shapes[name]
  const choice = p.projection || "auto"
  let kind = choice
  let fallback = false
  if (kind === "auto") {
    if (radial > 0.5 && radius > 0) {
      kind = "cylinder"
      fallback = true
    } else kind = "triplanar"
  }
  if (choice === "wrap" || (choice === "auto" && kind === "triplanar")) {
    const walled = names.find(nm => wallsAllRound(g, inRegion, AXES[nm]))
    if (walled || choice === "wrap") {
      kind = "wrap"
      name = walled || names[names.length - 1]
    }
  }
  if (kind === "planar" && (!p.axis || p.axis === "auto")) {
    const mean = [0, 0, 0]
    for (let f = 0; f < g.count; f++) {
      if (!inRegion[f]) continue
      for (let k = 0; k < 3; k++) mean[k] += g.normals[3 * f + k] * g.areas[f]
    }
    name = "xyz"[mean.map(Math.abs).indexOf(Math.max(...mean.map(Math.abs)))]
  }
  if (kind === "sphere") {
    const box = new THREE.Box3()
    const pt = new THREE.Vector3()
    for (let f = 0; f < g.count; f++) if (inRegion[f]) box.expandByPoint(pt.fromArray(prep.centroids, 3 * f))
    center = box.isEmpty() ? new THREE.Vector3() : box.getCenter(new THREE.Vector3())
    let sum = 0
    let n = 0
    for (let f = 0; f < g.count; f++) {
      if (!inRegion[f]) continue
      sum += pt.fromArray(prep.centroids, 3 * f).distanceTo(center)
      n++
    }
    radius = n ? sum / n : 1
  }
  const axis = AXES[name].clone()
  const ref = Math.abs(axis.x) > 0.9 ? new THREE.Vector3(0, 1, 0) : new THREE.Vector3(1, 0, 0)
  const e1 = ref.clone().addScaledVector(axis, -ref.dot(axis)).normalize()
  const e2 = axis.clone().cross(e1)
  return {kind, fallback, axis, axisName: ["cylinder", "sphere", "planar", "wrap"].includes(kind) ? name : null, e1, e2, center, radius: radius || 1}
}

// The plugin's walls_all_round: the region is walls around the axis, on three or more
// sides of it, and they don't all lean one way.
function wallsAllRound(g, inRegion, axis) {
  const e1 = Math.abs(axis.x) > 0.9 ? new THREE.Vector3(0, 1, 0) : new THREE.Vector3(1, 0, 0)
  const e2 = axis.clone().cross(e1)
  const sides = new Float64Array(12)
  const sum = [0, 0, 0]
  let total = 0
  let walls = 0
  for (let f = 0; f < g.count; f++) {
    if (!inRegion[f] || g.areas[f] <= 0) continue
    const nx = g.normals[3 * f]
    const ny = g.normals[3 * f + 1]
    const nz = g.normals[3 * f + 2]
    const w = g.areas[f]
    total += w
    if (Math.abs(nx * axis.x + ny * axis.y + nz * axis.z) >= 0.35) continue
    walls += w
    sum[0] += nx * w
    sum[1] += ny * w
    sum[2] += nz * w
    const azimuth = Math.atan2(nx * e2.x + ny * e2.y + nz * e2.z, nx * e1.x + ny * e1.y + nz * e1.z)
    sides[Math.floor(((azimuth + Math.PI) * 180) / Math.PI / 30) % 12] += w
  }
  if (!total || walls < 0.8 * total) return false
  return sides.filter(a => a > 0.01 * walls).length >= 3 && Math.hypot(...sum) / walls < 0.35
}

function roundShape(g, cents, inRegion, axis) {
  let total = 0
  const centre = new THREE.Vector3()
  const c = new THREE.Vector3()
  for (let f = 0; f < g.count; f++) {
    if (!inRegion[f] || g.areas[f] <= 0) continue
    total += g.areas[f]
    centre.addScaledVector(c.fromArray(cents, 3 * f), g.areas[f])
  }
  if (!total) return {radial: 0, center: new THREE.Vector3(), radius: 0}
  centre.divideScalar(total)
  const ref = Math.abs(axis.x) > 0.9 ? new THREE.Vector3(0, 1, 0) : new THREE.Vector3(1, 0, 0)
  const e1 = ref.clone().addScaledVector(axis, -ref.dot(axis)).normalize()
  const e2 = axis.clone().cross(e1)
  const bins = new Float32Array(36)
  const n = new THREE.Vector3()
  let out = 0
  let rsum = 0
  for (let f = 0; f < g.count; f++) {
    const a = g.areas[f]
    if (!inRegion[f] || a <= 0) continue
    c.fromArray(cents, 3 * f).sub(centre)
    c.addScaledVector(axis, -c.dot(axis))
    const r = c.length()
    rsum += r * a
    n.fromArray(g.normals, 3 * f)
    if (r > 0 && n.dot(c) / r > 0.97) {
      out += a
      const az = (Math.atan2(n.dot(e2), n.dot(e1)) * 180) / Math.PI
      bins[Math.floor((az + 180) / 10) % 36] += a
    }
  }
  const covered = bins.filter(w => w > 1e-3 * total).length / 36
  return {radial: (out / total) * Math.min(1, covered / 0.5), center: centre, radius: rsum / total}
}

// The plugin's seamless(): tile size and rotation adjusted by the least so a whole number
// of tiles meets itself around a circumference.
function seamless(circumference, tileW, tileH, rotation) {
  const rot = (rotation * Math.PI) / 180
  let m = Math.round((circumference * Math.cos(rot)) / tileW)
  const k = Math.round((-circumference * Math.sin(rot)) / tileH)
  if (m === 0 && k === 0) m = 1
  const rot2 = Math.atan2(-k * tileH, m * tileW)
  const factor = m ? (circumference * Math.cos(rot2)) / (m * tileW) : (-circumference * Math.sin(rot2)) / (k * tileH)
  return {factor, rotation: (rot2 * 180) / Math.PI, around: Math.max(Math.abs(m), Math.abs(k))}
}

function setsEqual(a, b) {
  if (a.size !== b.size) return false
  for (const x of a) if (!b.has(x)) return false
  return true
}

// A photo as a tile, as the plugin reads it: grayscale, contrast stretched between its
// 1st and 99th percentiles, mirrored into a 2 x 2 tile so every edge meets its reflection.
async function photoTile(url) {
  const img = new Image()
  img.crossOrigin = "anonymous"
  img.src = url
  await img.decode()
  const scale = 512 / Math.max(img.naturalWidth, img.naturalHeight)
  const w = Math.max(8, Math.round(img.naturalWidth * scale))
  const h = Math.max(8, Math.round(img.naturalHeight * scale))
  const canvas = document.createElement("canvas")
  canvas.width = 2 * w
  canvas.height = 2 * h
  const ctx = canvas.getContext("2d", {willReadFrequently: true})
  ctx.drawImage(img, 0, 0, w, h)
  const data = ctx.getImageData(0, 0, w, h)
  const px = data.data
  const gray = new Float32Array(w * h)
  const hist = new Uint32Array(256)
  for (let i = 0; i < w * h; i++) {
    const y = 0.299 * px[4 * i] + 0.587 * px[4 * i + 1] + 0.114 * px[4 * i + 2]
    gray[i] = y
    hist[Math.min(255, Math.round(y))]++
  }
  const pct = q => {
    let acc = 0
    for (let i = 0; i < 256; i++) if ((acc += hist[i]) >= q * w * h) return i
    return 255
  }
  const lo = pct(0.01)
  const hi = Math.max(lo + 1, pct(0.99))
  for (let i = 0; i < w * h; i++) {
    const t = Math.round(Math.min(1, Math.max(0, (gray[i] - lo) / (hi - lo))) * 255)
    px[4 * i] = px[4 * i + 1] = px[4 * i + 2] = t
    px[4 * i + 3] = 255
  }
  ctx.putImageData(data, 0, 0)
  const flip = (sx, sy, x, y) => {
    ctx.save()
    ctx.translate(x + (sx < 0 ? w : 0), y + (sy < 0 ? h : 0))
    ctx.scale(sx, sy)
    ctx.drawImage(canvas, 0, 0, w, h, 0, 0, w, h)
    ctx.restore()
  }
  flip(-1, 1, w, 0)
  flip(1, -1, 0, h)
  flip(-1, -1, w, h)
  const texture = new THREE.CanvasTexture(canvas)
  return texture
}

// ---- the shader ---------------------------------------------------------------------------------

function previewMaterial(plane) {
  const material = new THREE.MeshStandardMaterial({
    color: "#61a6a6",
    roughness: 0.66,
    metalness: 0.02,
    clippingPlanes: [plane],
    polygonOffset: true,
    polygonOffsetFactor: 1,
    polygonOffsetUnits: 1,
  })
  const uniforms = {
    uTile: {value: null},
    uTileW: {value: 5},
    uTileH: {value: 5},
    uCosR: {value: 1},
    uSinR: {value: 0},
    uOffset: {value: new THREE.Vector2()},
    uDepth: {value: 0.6},
    uBias: {value: 0},
    uInvert: {value: 0},
    uKind: {value: 0},
    uFallback: {value: 0},
    uAxis: {value: new THREE.Vector3(0, 0, 1)},
    uE1: {value: new THREE.Vector3(1, 0, 0)},
    uE2: {value: new THREE.Vector3(0, 1, 0)},
    uCenter: {value: new THREE.Vector3()},
    uRadius: {value: 1},
    uLod: {value: 0},
    uPxPerMm: {value: 100},
    uLodFine: {value: 0},
    uEps: {value: 0.3},
    uPaint: {value: PAINT_COLOR},
    uShowPaint: {value: 0},
  }
  material.userData.uniforms = uniforms
  // The vertices move by the height (the shape and silhouette); each pixel's normal then
  // takes the slope of what the mesh is too coarse to show (the height at the pixel less
  // the height its vertices carry), so fine textures read crisp on a coarse preview.
  material.onBeforeCompile = shader => {
    Object.assign(shader.uniforms, uniforms)
    shader.vertexShader = shader.vertexShader
      .replace("#include <common>", `#include <common>\n${HEIGHT}\nattribute float aMask;\nattribute float aPaint;\nuniform float uEps;\n${VARYINGS}`)
      .replace(
        "#include <beginnormal_vertex>",
        // The displaced surface's normal, from the height a little way along two tangents.
        `#include <beginnormal_vertex>
        texLod = uLod;
        vec3 texN = normalize(objectNormal);
        float texH = texHeight(position, texN);
        vec3 texT1 = normalize(cross(texN, abs(texN.z) < 0.9 ? vec3(0.0, 0.0, 1.0) : vec3(1.0, 0.0, 0.0)));
        vec3 texT2 = cross(texN, texT1);
        float texK = uDepth * aMask / uEps;
        vec3 texD1 = texT1 + texN * texK * (texHeight(position + texT1 * uEps, texN) - texH);
        vec3 texD2 = texT2 + texN * texK * (texHeight(position + texT2 * uEps, texN) - texH);
        objectNormal = normalize(cross(texD1, texD2));`,
      )
      .replace(
        "#include <begin_vertex>",
        `#include <begin_vertex>
        vTexPos = position;
        vTexN = texN;
        vTexH = texH;
        vTexMask = aMask;
        vPaint = aPaint;
        transformed += texN * uDepth * (texH + uBias) * aMask;`,
      )
    shader.fragmentShader = shader.fragmentShader
      .replace("#include <common>", `#include <common>\n${HEIGHT}\n${VARYINGS}\nuniform vec3 uPaint;\nuniform float uShowPaint;\nuniform float uPxPerMm;\nuniform float uLodFine;`)
      .replace(
        "#include <normal_fragment_begin>",
        `#include <normal_fragment_begin>
        if (uDepth > 0.0 && vTexMask > 0.001) {
          texLod = max(uLodFine, log2(max(1e-6, length(fwidth(vTexPos)) * uPxPerMm)));
          float texResidual = uDepth * (texHeight(vTexPos, normalize(vTexN)) - vTexH) * vTexMask;
          vec3 sx = dFdx(-vViewPosition);
          vec3 sy = dFdy(-vViewPosition);
          vec3 r1 = cross(sy, normal);
          vec3 r2 = cross(normal, sx);
          float det = dot(sx, r1);
          vec3 grad = sign(det) * (dFdx(texResidual) * r1 + dFdy(texResidual) * r2);
          normal = normalize(abs(det) * normal - grad);
        }`,
      )
      .replace("#include <color_fragment>", "#include <color_fragment>\ndiffuseColor.rgb = mix(diffuseColor.rgb, uPaint, clamp(vPaint, 0.0, 1.0) * uShowPaint * 0.6);")
  }
  return material
}

const VARYINGS = `
varying vec3 vTexPos;
varying vec3 vTexN;
varying float vTexH;
varying float vTexMask;
varying float vPaint;
`

// The plugin's heights(), in both shaders: the vertex shader samples at the vertex
// spacing (texLod = uLod), the fragment shader at the pixel's.
const HEIGHT = `
uniform sampler2D uTile;
uniform float uTileW, uTileH, uCosR, uSinR, uDepth, uBias, uInvert, uKind, uFallback, uRadius, uLod;
uniform vec2 uOffset;
uniform vec3 uAxis, uE1, uE2, uCenter;
float texLod;

float tileAt(float a, float b) {
  float a2 = uCosR * a + uSinR * b + uOffset.x;
  float b2 = -uSinR * a + uCosR * b + uOffset.y;
  // the tile's row 0 is the image's top: t = -b2 / tileH runs down it
  return textureLod(uTile, vec2(a2 / uTileW, 1.0 + b2 / uTileH), texLod).r;
}

float texTriplanar(vec3 p, vec3 n, bool box) {
  vec3 an = abs(n);
  vec3 w;
  if (box) {
    float top = max(an.x, max(an.y, an.z));
    w = clamp((an - (top - 0.15)) / 0.15, 0.0, 1.0);
  } else {
    w = an * an * an * an;
  }
  w /= max(w.x + w.y + w.z, 1e-6);
  float h = 0.0;
  if (w.x > 1e-4) h += w.x * tileAt((n.x < 0.0 ? -1.0 : 1.0) * p.y, p.z);
  if (w.y > 1e-4) h += w.y * tileAt((n.y < 0.0 ? 1.0 : -1.0) * p.x, p.z);
  if (w.z > 1e-4) h += w.z * tileAt((n.z < 0.0 ? -1.0 : 1.0) * p.x, p.y);
  return h;
}

float texAxial(vec3 p, vec3 n, float kind) {
  vec3 rel = p - uCenter;
  float hgt = dot(rel, uAxis);
  float x1 = dot(rel, uE1);
  float x2 = dot(rel, uE2);
  if (kind > 3.5) return tileAt(x1, x2);
  float th = atan(x2, x1);
  if (kind > 2.5) {
    float rho = max(length(rel), 1e-6);
    return tileAt(th * uRadius, asin(clamp(hgt / rho, -1.0, 1.0)) * uRadius);
  }
  float side = tileAt(th * uRadius, hgt);
  float cap = tileAt(x1, x2);
  float na = abs(dot(n, uAxis));
  float ws = (1.0 - na * na) * (1.0 - na * na);
  float wc = na * na * na * na;
  return (ws * side + wc * cap) / max(ws + wc, 1e-6);
}

float texHeight(vec3 p, vec3 n) {
  float h;
  if (uKind < 0.5) h = texTriplanar(p, n, false);
  else if (uKind < 1.5) h = texTriplanar(p, n, true);
  else if (uKind < 2.5 && uFallback > 0.5) {
    vec3 rel = p - uCenter;
    rel -= dot(rel, uAxis) * uAxis;
    vec3 np = n - dot(n, uAxis) * uAxis;
    float sideways = length(np);
    float align = dot(np / max(sideways, 1e-6), rel / max(length(rel), 1e-6));
    float s = smoothstep(0.2, 0.4, sideways);
    float w = s * smoothstep(0.75, 0.92, align) + (1.0 - s);
    h = w * texAxial(p, n, 2.0) + (1.0 - w) * texTriplanar(p, n, false);
  } else h = texAxial(p, n, uKind);
  return uInvert > 0.5 ? 1.0 - h : h;
}
`
