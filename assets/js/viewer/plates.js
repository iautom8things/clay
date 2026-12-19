import * as THREE from "three"
import {RoundedBoxGeometry} from "three/examples/jsm/geometries/RoundedBoxGeometry.js"
import {disposeObject, fromRowMajor} from "./helpers.js"
import {icon} from "./ui.js"

// Print mode (DESIGN.md 7.13, docs/ASSEMBLY.md 4.3): the printer's plates in a row
// under the model, and every printed part flying out of the assembly, turning into its
// print orientation and settling where Clay.Plates put it, largest first. A part can be
// dragged to another spot or another plate (one past the last opens a new one) and
// turned in 15° steps; the browser checks the spacing as it moves, the server keeps the
// spot (plates_place). Fixtures, context and hardware fade away while the mode is on;
// everything is put back when it ends.

const FLY_MS = 900
const STAGGER_MS = 70
const SETTLE_MS = 280
const PLATE_MS = 450
const FADE_MS = 300
const TURN_MS = 220
const BACK_MS = 700
// Between plates, as a share of the bed's width.
const GAP = 0.16
const SLAB_MM = 4
const CORNER_MM = 5
// How far a plate's shadow spreads past its edge.
const SHADE_MM = 26
// A part being dragged rides this high above the plate.
const LIFT_MM = 5
const DRAG_PX = 6
const TURN_DEG = 15
// The spacing check's raster, and how much every obstacle grows so its rounding only
// ever widens a gap.
const PX_PER_MM = 2
const SLACK_MM = 1 / PX_PER_MM
// How far a drop or a turn that doesn't fit looks for the nearest spot that does.
const DROP_REACH_MM = 14
const TURN_REACH_MM = 40
// Hide and Isolate too: a hidden part still prints, so here it would only go missing.
const BLOCKED = new Set(["move", "rotate", "scale", "arrange", "bed", "hide", "isolate", "section", "explode", "motion", "measure", "surface", "colors", "split"])
// From the front, a little left, well above: the whole plate reads at once.
const VIEW = new THREE.Vector3(-0.42, -1, 1.15).normalize()

export class PlatesMode {
  constructor(viewer, {onPick, onPlace} = {}) {
    this.viewer = viewer
    this.onPick = onPick
    this.onPlace = onPlace
    this.payload = null
    this.frameAdvice = ({detail}) => {
      if (!this.on || !this.viewer.objects.get(detail.id)) return
      this.viewer.select(detail.id, {silent: true})
      this.viewer.focusSelection()
    }
    this.saved = new Map()
    this.anims = new Map()
    this.shown = new Map()
    this.fades = []
  }

  get on() {
    return !!this.payload
  }

  get busy() {
    return !!this.payload?.busy
  }

  // Parts move only while nothing is laying the plates out and the account may change them.
  get editable() {
    return this.on && !this.busy && !this.payload.read_only
  }

  blocks(tool) {
    return this.on && BLOCKED.has(tool)
  }

  // {on: true, bed, spacing, plates, parts, plate, busy, read_only} lays the parts out;
  // {on: false} ends it.
  set(payload) {
    if (!payload?.on) return this.exit()
    if (this.leaving) this.cleanup()
    const first = !this.payload
    const prev = this.payload
    window.addEventListener("print:frame", this.frameAdvice)
    this.payload = {...payload, plates: payload.plates || [], parts: payload.parts || {}}
    if (first) this.enter()
    if (!this.editable) this.cancelDrag(true)
    const shape = p => p && JSON.stringify([p.bed, (p.plates || []).length])
    if (first || shape(prev) !== shape(this.payload)) this.buildPlates()
    this.targets = this.computeTargets()
    this.syncTowers()
    this.fadeUnprinted()
    if (this.targets.size) this.fly(first || !prev?.plates?.length ? "enter" : "move")
    this.chip()
    if (first || prev?.plate !== this.payload.plate || shape(prev) !== shape(this.payload)) this.frame(first ? 900 : 600)
    this.highlightPlate()
    this.viewer.set({})
    this.viewer.requestRender()
  }

  enter() {
    const v = this.viewer
    v.root.classList.add("cv-plates")
    // Where the user was looking, to go back to when the mode ends.
    this.view0 = {position: v.camera.position.clone(), target: v.controls.target.clone(), zoom: v.camera.zoom, fitted: v.fitted, dir: v.fittedDir?.clone()}
    this.floorFade = {start: performance.now(), from: 1, to: 0}
    v.select(null, {silent: true})
    // The toolbar leaves out what the mode turns off (ui.js plan).
    v.set({move: false, section: false, explode: false, motion: false, playing: false, measure: false, labels: false, isolated: null, blocked: [...BLOCKED]})
    if (v.surface?.active) v.surface.stop()
    // The plates sit under the model as it rests, so the parts drop straight down.
    const rest = v.restBox()
    const c = rest.isEmpty() ? new THREE.Vector3() : rest.getCenter(new THREE.Vector3())
    this.anchor = new THREE.Vector3(c.x, c.y, rest.isEmpty() ? 0 : rest.min.z)
    this.restyler = () => this.payload && this.restyle()
    v.objects.restylers.add(this.restyler)
    this.stage = new THREE.Group()
    v.scene.add(this.stage)
    this.chipEl = el("div", "cv-plates-chip")
    this.chipEl.setAttribute("role", "status")
    this.chipEl.setAttribute("aria-live", "polite")
    this.turnEl = el("div", "cv-plates-turn")
    this.turnEl.hidden = true
    // A positive turn_z is anticlockwise seen from above, as the planner turns.
    this.turnEl.innerHTML = `<button type="button" class="k-focus" data-turn="1" aria-label="Turn anticlockwise 15°">${icon("k-rotate")}</button><button type="button" class="k-focus" data-turn="-1" aria-label="Turn clockwise 15°">${icon("k-rotate")}</button>`
    this.turnEl.addEventListener("click", e => {
      const b = e.target.closest("button[data-turn]")
      if (b) this.turn(this.viewer.state.selected, +b.dataset.turn)
    })
    v.root.append(this.chipEl, this.turnEl)
    this.unbind = new AbortController()
    this.spent = null
    this.bindPointer()
  }

  // The scene's objects changed under the mode: they loaded after it began, or a render
  // brought new ones. Printed parts not on their plates yet fly there; what doesn't
  // print fades again.
  rescene() {
    if (!this.on || !this.targets) return
    this.fadeUnprinted()
    this.syncTowers()
    if (this.targets.size) this.fly("enter")
  }

  exit() {
    if (!this.payload || this.leaving) return
    this.payload = null
    this.leaving = true
    this.cancelDrag()
    const v = this.viewer
    const now = performance.now()
    // Back into the assembly, the plates sinking away.
    for (const id of this.shown.keys()) {
      const e = v.objects.get(id)
      if (!e || !this.targets?.has(id)) continue
      this.anims.set(id, flight(this.shown.get(id), e.base, now, this.reduced() ? 0 : BACK_MS, 24))
    }
    this.plateFade = {start: now, from: 1, to: 0, groups: this.plates.map(p => p.group)}
    this.floorFade = {start: now + BACK_MS * 0.4, from: 0, to: 1}
    this.unfade()
    this.chipEl?.remove()
    this.turnEl?.remove()
    // The camera goes back as the parts do.
    if (this.view0) v.animateTo(this.view0.position, this.view0.target, true, BACK_MS + 150, this.view0.zoom)
    this.leaveAt = now + (this.reduced() ? 0 : BACK_MS + 160)
    v.requestRender()
  }

  // After the way back: the scene as it was.
  cleanup() {
    const v = this.viewer
    this.leaving = false
    this.anims.clear()
    this.shown.clear()
    this.targets = null
    window.removeEventListener("print:frame", this.frameAdvice)
    this.unbind?.abort()
    this.restore()
    v.objects.restylers.delete(this.restyler)
    this.light?.dispose()
    if (this.stage) {
      v.scene.remove(this.stage)
      disposeObject(this.stage)
      this.stage = null
    }
    this.plates = []
    this.ghost = this.light = this.platesKey = null
    this.plateFade = this.floorFade = null
    v.root.classList.remove("cv-plates")
    v.set({blocked: null})
    v.objects.refresh()
    v.rebuildGrid()
    v.updatePose()
    if (this.view0) {
      v.fitted = this.view0.fitted
      v.fittedDir = this.view0.dir
    } else v.fit()
    this.view0 = null
  }

  // Ends the way back at once, for a mode that starts while it plays.
  finish() {
    if (this.leaving) this.cleanup()
  }

  reduced() {
    return this.viewer.reduceMotion.matches
  }

  // ---- layout --------------------------------------------------------------

  bed() {
    return this.payload.bed
  }

  stride() {
    return this.bed().size[0] * (1 + GAP)
  }

  // Plate n's (1-based) bed corner in the world.
  origin(n) {
    const [w, d] = this.bed().size
    return new THREE.Vector3(this.anchor.x - w / 2 + (n - 1) * this.stride(), this.anchor.y - d / 2, this.anchor.z)
  }

  // A placement's world matrix: on plate n at `at` turned `turn` degrees, the part in its
  // print orientation (the planner's matrix takes its STL there).
  place(id, n, at, turn, lift = 0, out = new THREE.Matrix4()) {
    const part = this.payload?.parts[id]
    if (!part) return null
    const o = this.origin(n)
    out.makeRotationZ(THREE.MathUtils.degToRad(turn))
    out.setPosition(o.x + at[0], o.y + at[1], o.z + lift)
    return out.multiply(fromRowMajor(part.matrix))
  }

  computeTargets() {
    const out = new Map()
    for (const plate of this.payload.plates) {
      for (const o of plate.objects) {
        const m = this.place(o.id, plate.n, o.at, o.turn_z)
        if (m) out.set(o.id, {matrix: m, plate: plate.n, at: o.at, turn: o.turn_z})
      }
    }
    return out
  }

  // Every printed part flies to its spot, from where it is shown (the assembly, the first
  // time): largest first on the way in, all at once after. A part still loading flies
  // when it arrives (rescene).
  fly(kind) {
    const v = this.viewer
    const now = performance.now()
    const order = [...this.targets.keys()].sort((a, b) => area(this.payload.parts[b]) - area(this.payload.parts[a]))
    const ms = this.reduced() ? 0 : kind === "enter" ? FLY_MS : FLY_MS * 0.8
    let i = 0
    for (const id of order) {
      const e = v.objects.get(id)
      if (!e) continue
      if (!this.shown.has(id)) this.shown.set(id, e.group.matrix.clone())
      const from = this.shown.get(id)
      const to = this.targets.get(id).matrix
      // Already there, or on its way there; one flying elsewhere turns in the air.
      if (matricesClose(from, to) || (this.anims.has(id) && matricesClose(this.anims.get(id).to, to))) continue
      const start = now + (this.reduced() ? 0 : (kind === "enter" ? STAGGER_MS : STAGGER_MS * 0.4) * i++)
      this.anims.set(id, flight(from, to, start, ms, kind === "enter" ? null : 18))
    }
    v.requestRender()
  }

  // Called by the viewer after objects.pose(): each printed part where it is shown.
  apply(now = performance.now()) {
    if (!this.stage) return
    const objects = this.viewer.objects
    for (const [id, m] of this.shown) {
      const e = objects.get(id)
      if (!e) continue
      const a = this.anims.get(id)
      if (a) {
        sample(a, now, m)
        if (now >= a.start + a.ms + (a.settle ? SETTLE_MS : 0)) this.anims.delete(id)
      } else if (!this.drag || this.drag.id !== id) {
        const t = this.targets?.get(id)
        if (t && !this.leaving) m.copy(t.matrix)
        else if (this.leaving) m.copy(e.base)
      }
      e.group.matrix.copy(m)
      e.group.matrixWorldNeedsUpdate = true
    }
  }

  // Per frame while the mode is on, or on its way out.
  tick(now) {
    if (!this.stage) return false
    let busy = this.anims.size > 0 || !!this.drag
    // Posing asks for another frame, so only while something moves: idle, nothing draws.
    if (busy || this.fades.length || this.plateFade || this.floorFade || this.leaving) this.viewer.updatePose()
    this.fades = this.fades.filter(f => {
      const k = this.reduced() ? 1 : clamp((now - f.start) / FADE_MS, 0, 1)
      f.material.opacity = f.from + (f.to - f.from) * k
      if (k >= 1 && f.hide) f.entry.group.visible = false
      return k < 1
    })
    if (this.fades.length) busy = true
    if (this.plateFade) {
      const f = this.plateFade
      const k = this.reduced() ? 1 : clamp((now - f.start) / PLATE_MS, 0, 1)
      for (const g of f.groups) showPlate(g, f.from + (f.to - f.from) * ease(k))
      if (k >= 1) this.plateFade = null
      else busy = true
    }
    if (this.floorFade) {
      const k = this.reduced() ? 1 : clamp((now - this.floorFade.start) / FADE_MS, 0, 1)
      this.floor(this.floorFade.from + (this.floorFade.to - this.floorFade.from) * k)
      if (k >= 1) this.floorFade = null
      else busy = true
    }
    if (this.leaving && now >= this.leaveAt) {
      this.cleanup()
      return false
    }
    this.placeTurn()
    return busy
  }

  // The viewer's floor grid and contact shadow at `o` of their own strength: the plates
  // are the floor while the mode is on.
  floor(o) {
    const {grid, shadow, theme} = this.viewer
    if (grid) {
      grid.material.uniforms.uAlpha.value = theme.gridAlpha * o
      grid.visible = o > 0
    }
    if (shadow) shadow.visible = o > 0.5
  }

  // ---- the plates ------------------------------------------------------------

  // The plates the layout needs. Those already there stay while the bed keeps its size
  // (the catalog's bed, before the first layout, lacks the profile's no-go areas: those
  // only redraw); new ones rise in. `fresh`, after a theme change, repaints them all.
  buildPlates(fresh = false) {
    const bed = this.bed()
    const n = Math.max(1, this.payload.plates.length)
    const key = JSON.stringify([bed.size, bed.height])
    const kept = this.platesKey === key ? (this.plates || []).slice(0, n) : []
    for (const p of (this.plates || []).slice(kept.length)) {
      this.stage.remove(p.group)
      disposeObject(p.group)
    }
    if (this.ghost) {
      this.stage.remove(this.ghost)
      disposeObject(this.ghost)
    }
    if (this.light) {
      this.stage.remove(this.light, this.light.target)
      this.light.dispose()
    }
    // One still rising when more arrive finishes at once.
    const face = faceKey(bed, this.viewer.theme)
    for (const p of kept) {
      showPlate(p.group, 1)
      if (fresh || p.face !== face) this.paint(p)
    }
    const added = []
    for (let k = kept.length + 1; k <= n; k++) added.push(this.buildPlate(k))
    this.plates = [...kept, ...added]
    this.platesKey = key
    this.ghost = this.buildGhost(n + 1)
    if (added.length) this.stage.add(...added.map(p => p.group))
    this.stage.add(this.ghost)
    this.addLight(n)
    this.plateFade = added.length ? {start: performance.now(), from: 0, to: 1, groups: added.map(p => p.group)} : null
    if (this.targets) this.syncTowers()
  }

  // Each plate's prime tower where the layout has one: as tall as the plate's tallest
  // part, banded in its parts' colours, as it prints.
  syncTowers() {
    for (const p of this.plates || []) {
      const plate = this.payload.plates.find(x => x.n === p.n)
      const colors = []
      let height = 0
      for (const o of plate?.objects || []) {
        const e = this.viewer.objects.get(o.id)
        const t = this.targets.get(o.id)
        if (!e?.box || !t) continue
        height = Math.max(height, e.box.clone().applyMatrix4(t.matrix).max.z - this.anchor.z)
        const c = e.meshes[0]?.material.color?.getHexString()
        if (c && !colors.includes(c)) colors.push(c)
      }
      if (!colors.length) colors.push(this.viewer.theme.plateEdge.getHexString())
      const key = plate?.tower && JSON.stringify([plate.tower, colors, Math.round(height)])
      if (p.towerKey === key) continue
      if (p.tower) {
        p.group.remove(p.tower)
        disposeObject(p.tower)
        p.tower = null
      }
      p.towerKey = key
      if (key) p.group.add((p.tower = buildTower(plate.tower, Math.max(4, height), colors)))
    }
  }

  buildPlate(n) {
    const [w, d] = this.bed().size
    const group = new THREE.Group()
    const o = this.origin(n)
    group.position.copy(o)
    group.userData.z = o.z
    const slab = new THREE.Mesh(
      new RoundedBoxGeometry(w, d, SLAB_MM, 3, Math.min(CORNER_MM, SLAB_MM / 2)),
      new THREE.MeshStandardMaterial({roughness: 0.45, metalness: 0.55}),
    )
    slab.position.set(w / 2, d / 2, -SLAB_MM / 2 - 0.3)
    slab.userData.plate = n
    const top = new THREE.Mesh(
      new THREE.PlaneGeometry(w, d),
      new THREE.MeshStandardMaterial({roughness: 0.82, metalness: 0.08, transparent: true, polygonOffset: true, polygonOffsetFactor: -1, polygonOffsetUnits: -2}),
    )
    top.position.set(w / 2, d / 2, 0)
    top.receiveShadow = true
    top.userData.plate = n
    // Its rounded corners are see-through; drawn just ahead of the slab, so the two never fight.
    top.userData.transparent = true
    // A soft shadow under the slab, so the plate sits on something.
    const m = SHADE_MM
    const shade = new THREE.Mesh(new THREE.PlaneGeometry(w + 2 * m, d + 2 * m), new THREE.MeshBasicMaterial({transparent: true, depthWrite: false}))
    shade.position.set(w / 2 - 1, d / 2 - 4, -SLAB_MM - 0.4)
    shade.userData.transparent = true
    shade.raycast = () => {}
    group.add(slab, top, shade)
    const plate = {n, group, top, slab, shade}
    this.paint(plate)
    return plate
  }

  // What a plate draws in the theme's colours: its face with the bed's markings, its edge,
  // its shadow and the build volume over it.
  paint(p) {
    const bed = this.bed()
    const theme = this.viewer.theme
    p.slab.material.color.copy(theme.plateEdge)
    for (const [mesh, map] of [[p.top, plateTexture(bed, p.n, theme)], [p.shade, shadeTexture(bed, theme)]]) {
      mesh.material.map?.dispose()
      mesh.material.map = map
      mesh.material.needsUpdate = true
    }
    if (p.volume) {
      p.group.remove(p.volume)
      disposeObject(p.volume)
    }
    p.volume = buildVolume(bed, theme)
    p.volume.visible = p.n === (this.payload.plate || 1)
    p.group.add(p.volume)
    p.face = faceKey(bed, theme)
  }

  // One past the last plate, while a part is dragged: drop there for a new plate.
  buildGhost(n) {
    const bed = this.bed()
    const [w, d] = bed.size
    const group = new THREE.Group()
    group.position.copy(this.origin(n))
    const fill = new THREE.Mesh(new THREE.PlaneGeometry(w, d), new THREE.MeshBasicMaterial({map: ghostTexture(bed, this.viewer.theme), transparent: true, depthWrite: false, opacity: 0.9}))
    fill.position.set(w / 2, d / 2, 0.05)
    fill.userData.keep = true
    group.add(fill)
    group.visible = false
    return group
  }

  // The plates' own contact shadows, under a light high over them.
  addLight(n) {
    const [w, d] = this.bed().size
    const span = (n - 1) * this.stride() + w
    const c = this.origin(1).add(new THREE.Vector3(span / 2, d / 2, 0))
    const r = Math.max(span, d) * 0.62
    const light = new THREE.DirectionalLight(0xffffff, 0.45)
    light.position.set(c.x - r * 0.3, c.y - r * 0.5, c.z + r * 3)
    light.target.position.copy(c)
    light.castShadow = true
    light.shadow.mapSize.set(2048, 2048)
    light.shadow.radius = 5
    light.shadow.bias = -0.0004
    Object.assign(light.shadow.camera, {left: -r, right: r, top: r, bottom: -r, near: 1, far: r * 8})
    light.shadow.camera.updateProjectionMatrix()
    this.light = light
    this.stage.add(light, light.target)
    this.viewer.shadowDirty = true
  }

  highlightPlate() {
    const n = this.payload?.plate || 1
    for (const p of this.plates || []) {
      p.volume.visible = p.n === n
    }
  }

  // ---- what shows ------------------------------------------------------------

  // Fixtures, context, hardware, references, collisions and unprinted parts fade away.
  fadeUnprinted() {
    const now = performance.now()
    for (const e of [...this.viewer.objects.list(), ...this.viewer.objects.list("collision")]) {
      if (e.row.role === "volume") {
        e.group.visible = false
        continue
      }
      const printed = this.targets.has(e.id) || (e.row.role === "part" && !this.payload.plates.length)
      if (printed || this.saved.has(e)) continue
      const materials = [...e.meshes.map(m => m.material), e.edges?.material].filter(Boolean)
      this.saved.set(e, materials.map(m => ({m, transparent: m.transparent, opacity: m.opacity, depthWrite: m.depthWrite})))
      for (const m of materials) {
        m.transparent = true
        m.depthWrite = false
        m.needsUpdate = true
        this.fades.push({entry: e, material: m, from: m.opacity, to: 0, start: now, hide: true})
      }
    }
  }

  // The way back: the faded objects come in again.
  unfade() {
    const now = performance.now()
    for (const [e, was] of this.saved) {
      if (e.row.role === "volume") continue
      e.group.visible = e.row.visible !== false
      for (const {m, opacity} of was) this.fades.push({entry: e, material: m, from: 0, to: opacity, start: now, hide: false})
    }
  }

  restore() {
    for (const [, was] of this.saved) {
      for (const {m, transparent, opacity, depthWrite} of was) {
        Object.assign(m, {transparent, opacity, depthWrite})
        m.needsUpdate = true
      }
    }
    this.saved.clear()
    this.fades = []
  }

  // objects.refresh() put every entry's own look back: hide what faded, again (not
  // while it is still fading, or coming back on the way out).
  restyle() {
    if (this.leaving) return
    for (const e of this.saved.keys()) if (!this.fades.some(f => f.entry === e)) e.group.visible = false
  }

  // ---- the camera and the chip ------------------------------------------------

  // What the camera frames: the plate in view and what stands on it, or, until there is
  // a layout, the model on it.
  box() {
    const n = this.payload?.plate || 1
    const [w, d] = this.bed().size
    const o = this.origin(n)
    const box = new THREE.Box3(o.clone(), o.clone().add(new THREE.Vector3(w, d, 20)))
    if (!this.targets?.size) return box.union(this.viewer.restBox())
    for (const [id, t] of this.targets) {
      if (t.plate !== n) continue
      const e = this.viewer.objects.get(id)
      if (e?.box) box.union(e.box.clone().applyMatrix4(t.matrix))
    }
    return box
  }

  // Over `ms`, or at once with 0.
  frame(ms) {
    this.viewer.fit(VIEW.clone(), this.box(), ms ? {ms} : {animate: false})
  }

  chip() {
    const p = this.payload
    const plates = p.plates
    this.chipEl.replaceChildren()
    const pill = el("div")
    if (!plates.length) {
      const b = el("b")
      b.innerHTML = icon(this.busy ? "sparkles" : "exclamation-triangle")
      const t = el("span")
      t.textContent = this.busy ? "Laying out the plates" : "No plates"
      pill.append(b, t)
      this.chipEl.append(pill)
      return
    }
    const plate = plates.find(x => x.n === p.plate) || plates[0]
    const prev = button("‹", "Plate before", () => this.pick(plate.n - 1))
    prev.disabled = plate.n <= 1
    const next = button("›", "Next plate", () => this.pick(plate.n + 1))
    next.disabled = plate.n >= plates.length
    const n = el("b")
    n.textContent = plates.length > 1 ? `${plate.n} of ${plates.length}` : "1"
    const title = el("span")
    title.textContent = plate.name || `Plate ${plate.n}`
    const fill = el("em")
    fill.textContent = `${Math.round((plate.fill || 0) * 100)}%`
    fill.title = "Of the plate covered"
    pill.append(prev, n, title, fill, next)
    this.chipEl.append(pill)
  }

  pick(n) {
    const plates = this.payload?.plates || []
    if (n < 1 || n > plates.length || n === this.payload.plate) return
    this.payload.plate = n
    this.chip()
    this.highlightPlate()
    this.frame(600)
    this.onPick?.(n)
  }

  // ---- taps, drags and turns --------------------------------------------------

  bindPointer() {
    const v = this.viewer
    const root = v.root
    const canvas = v.renderer.domElement
    const opts = {capture: true, signal: this.unbind.signal}
    root.addEventListener(
      "pointerdown",
      e => {
        if (!this.on || e.target !== canvas) return
        // Another finger or button while one holds a part: the press and its drag end, and
        // the first finger is ours until it lifts, so the orbit never sees it jump in.
        if (this.press || this.drag) {
          this.spent = this.press?.pointer
          return this.cancelDrag(true)
        }
        if (!e.isPrimary || e.button > 0 || !this.editable) return
        const hit = this.partAt(e.clientX, e.clientY)
        if (!hit) return
        // A press on a part is ours: a tap selects it, a drag moves it. Orbit starts off the parts.
        e.stopPropagation()
        this.press = {id: hit.entry.id, x: e.clientX, y: e.clientY, pointer: e.pointerId, point: hit.point}
        canvas.setPointerCapture?.(e.pointerId)
      },
      opts,
    )
    root.addEventListener(
      "pointermove",
      e => {
        if (e.pointerId === this.spent) return e.stopPropagation()
        const p = this.press
        if (!p || e.pointerId !== p.pointer) return
        e.stopPropagation()
        // A mouse let go outside the window: no pointerup came.
        if (e.pointerType === "mouse" && e.buttons === 0) return this.cancelDrag(true)
        if (!this.drag && Math.hypot(e.clientX - p.x, e.clientY - p.y) > DRAG_PX) this.startDrag(p)
        if (this.drag) this.moveDrag(e.clientX, e.clientY)
      },
      opts,
    )
    const up = e => {
      if (e.pointerId === this.spent) {
        this.spent = null
        return e.stopPropagation()
      }
      const p = this.press
      if (!p || e.pointerId !== p.pointer) return
      e.stopPropagation()
      this.press = null
      canvas.releasePointerCapture?.(e.pointerId)
      if (this.drag) return e.type === "pointerup" ? this.drop() : this.cancelDrag(true)
      if (e.type === "pointerup") v.select(p.id)
    }
    root.addEventListener("pointerup", up, opts)
    root.addEventListener("pointercancel", up, opts)

    // A finger flicked across empty space, still fast as it lifts, turns to the next plate
    // or the one before (navigation's "flick"). A mouse drag only turns the view.
    const flick = e => this.on && this.pick(this.payload.plate + e.step)
    v.controls.addEventListener("flick", flick)
    this.unbind.signal.addEventListener("abort", () => v.controls.removeEventListener("flick", flick))
  }

  partAt(x, y) {
    const hits = this.viewer.pickAt(x, y, {ghosts: false})
    return hits.find(h => this.targets?.has(h.entry.id)) || null
  }

  // A tap the mode didn't take as a press: a part selects it (while parts can't move), a
  // plate turns to it, empty space clears the selection.
  tap(x, y) {
    const v = this.viewer
    const part = this.partAt(x, y)
    if (part) return v.select(part.entry.id)
    const rect = v.renderer.domElement.getBoundingClientRect()
    const ndc = new THREE.Vector2(((x - rect.left) / rect.width) * 2 - 1, -((y - rect.top) / rect.height) * 2 + 1)
    v.raycaster.setFromCamera(ndc, v.camera)
    const hit = v.raycaster.intersectObjects((this.plates || []).map(p => p.top), false)[0]
    if (hit && hit.object.userData.plate !== this.payload.plate) return this.pick(hit.object.userData.plate)
    v.select(null)
  }

  key(e) {
    const s = this.viewer.state
    switch (e.key) {
      case "ArrowLeft":
        return this.pick(this.payload.plate - 1), true
      case "ArrowRight":
        return this.pick(this.payload.plate + 1), true
      case "r":
      case "R":
        if (!s.selected || !this.targets?.has(s.selected)) return false
        if (!e.repeat) this.turn(s.selected, e.shiftKey ? -1 : 1)
        return true
      case "Escape":
        if (this.drag) return this.cancelDrag(true), true
        return false
    }
    return false
  }

  // The point under the pointer on the plates' top.
  onPlate(x, y) {
    const v = this.viewer
    const rect = v.renderer.domElement.getBoundingClientRect()
    const ndc = new THREE.Vector2(((x - rect.left) / rect.width) * 2 - 1, -((y - rect.top) / rect.height) * 2 + 1)
    v.raycaster.setFromCamera(ndc, v.camera)
    const plane = new THREE.Plane(new THREE.Vector3(0, 0, 1), -this.anchor.z)
    return v.raycaster.ray.intersectPlane(plane, new THREE.Vector3())
  }

  startDrag(p) {
    if (!this.on) return
    const t = this.targets.get(p.id)
    const start = this.onPlate(p.x, p.y)
    if (!t || !start) return
    // Lifted mid-flight, it follows the pointer from where it is.
    this.anims.delete(p.id)
    const o = this.origin(t.plate)
    this.drag = {
      id: p.id,
      from: {plate: t.plate, at: [...t.at], turn: t.turn},
      plate: t.plate,
      at: [...t.at],
      turn: t.turn,
      // Where on the part it was grabbed, so it doesn't jump to the pointer.
      grab: [start.x - (o.x + t.at[0]), start.y - (o.y + t.at[1])],
      // Where it lands if dropped now: under the pointer, or the nearest spot with room.
      spot: [...t.at],
      cache: new Map(),
    }
    this.viewer.select(p.id, {silent: true})
    this.viewer.controls.enabled = false
    this.ghost.visible = true
    this.outline = buildOutline(this.payload.parts[p.id], this.viewer.theme)
    this.stage.add(this.outline)
    this.viewer.requestRender()
  }

  moveDrag(x, y) {
    const d = this.drag
    if (!this.on || !d) return
    const point = this.onPlate(x, y)
    if (!point) return
    const wx = point.x - d.grab[0]
    const wy = point.y - d.grab[1]
    const [w] = this.bed().size
    const count = this.payload.plates.length
    d.plate = clamp(Math.round((wx - this.origin(1).x - w / 2) / this.stride()) + 1, 1, count + 1)
    const o = this.origin(d.plate)
    d.at = [wx - o.x, wy - o.y]
    d.spot = this.room(d.id, d.plate, d.at, d.turn, d.cache, d.plate > count ? TURN_REACH_MM : DROP_REACH_MM)
    this.showDrag()
  }

  // The part rides under the pointer; its outline on the plate shows where it will land.
  showDrag() {
    const d = this.drag
    const m = this.shown.get(d.id)
    this.place(d.id, d.plate, d.at, d.turn, LIFT_MM, m)
    this.tintDrag(!!d.spot)
    const o = this.origin(d.plate)
    const at = d.spot || d.at
    this.outline.position.set(o.x + at[0], o.y + at[1], o.z + 0.15)
    this.outline.rotation.set(0, 0, THREE.MathUtils.degToRad(d.turn))
    const color = d.spot ? this.viewer.theme.tint : this.viewer.theme.fail
    for (const x of this.outline.children) x.material.color.copy(color)
    this.viewer.updatePose()
    this.viewer.shadowDirty = true
  }

  tintDrag(ok) {
    const e = this.viewer.objects.get(this.drag?.id)
    for (const m of e?.meshes || []) {
      if (!m.material.emissive) continue
      m.material.emissive.copy(ok ? this.viewer.theme.tint : this.viewer.theme.fail)
      m.material.emissiveIntensity = ok ? 0.08 : 0.45
    }
  }

  drop() {
    const d = this.drag
    if (!d.spot) return this.cancelDrag(true, d.plate > this.payload.plates.length ? "Drop it clear of the edges" : "Too close to another part or the edge")
    this.endDrag()
    const now = performance.now()
    // Down from where it was carried (sliding over to the room it found), with a little settle.
    const from = this.place(d.id, d.plate, d.at, d.turn, LIFT_MM)
    const slid = Math.hypot(d.spot[0] - d.at[0], d.spot[1] - d.at[1]) > 0.5
    // Rounded as the server keeps it, so its answer doesn't move the part again.
    const at = d.spot.map(round2)
    this.relocate(d.id, d.plate, at, d.turn)
    this.anims.set(d.id, flight(from, this.targets.get(d.id).matrix, now, this.reduced() ? 0 : slid ? 260 : 180, 0, true))
    this.onPlace?.({id: d.id, plate: d.plate, at, turn_z: d.turn})
  }

  // A drag that didn't land: back where it was. A press without one just ends.
  cancelDrag(animate = false, why = null) {
    const p = this.press
    this.press = null
    const canvas = this.viewer.renderer.domElement
    if (p && canvas.hasPointerCapture?.(p.pointer)) canvas.releasePointerCapture(p.pointer)
    const d = this.drag
    if (!d) return
    this.endDrag()
    if (animate) {
      const now = performance.now()
      const from = this.place(d.id, d.plate, d.at, d.turn, LIFT_MM)
      if (from && this.targets.has(d.id)) this.anims.set(d.id, flight(from, this.targets.get(d.id).matrix, now, this.reduced() ? 0 : 320, 10, true))
    }
    if (why) this.viewer.notify(why, "error", 2600)
  }

  endDrag() {
    this.tintDrag(true)
    const e = this.viewer.objects.get(this.drag?.id)
    for (const m of e?.meshes || []) if (m.material.emissive) Object.assign(m.material, {emissiveIntensity: e.look?.intensity ?? 1}).emissive.copy(e.look?.emissive || new THREE.Color(0))
    this.drag = null
    this.viewer.controls.enabled = true
    if (this.ghost) this.ghost.visible = false
    if (this.outline) {
      this.stage.remove(this.outline)
      disposeObject(this.outline)
      this.outline = null
    }
    this.viewer.refreshSelection()
  }

  // Moves a part in the payload as Clay.Plates.place does: a plate past the last becomes a
  // new one, an emptied one closes up, the arrangement is all the user's, and only the
  // plates a part left or joined are named and filled again.
  relocate(id, n, at, turn) {
    const plates = this.payload.plates
    const from = plates.find(p => p.objects.some(o => o.id === id))
    for (const p of plates) p.objects = p.objects.filter(o => o.id !== id)
    if (n > plates.length) plates.push({n, kind: "packed", objects: []})
    const to = plates[n - 1]
    to.objects.push({id, at, turn_z: turn, custom: true})
    const changed = from === to ? [] : [from, to]
    const kept = plates.filter(p => p.objects.length)
    kept.forEach((p, i) => {
      for (const o of p.objects) o.custom = true
      Object.assign(p, {n: i + 1}, changed.includes(p) ? {...this.summary(p), moved: []} : {})
    })
    this.payload.custom = true
    const shapeChanged = kept.length !== plates.length || n > this.plates.length
    const was = this.payload.plate
    this.payload.plates = kept
    // The plate it landed on, numbered after an emptied one closed up.
    this.payload.plate = kept.find(p => p.objects.some(o => o.id === id))?.n || 1
    if (shapeChanged) this.buildPlates()
    this.targets = this.computeTargets()
    this.syncTowers()
    if (shapeChanged) this.fly("move")
    this.chip()
    this.highlightPlate()
    if (this.payload.plate !== was) this.frame(600)
  }

  // A plate's name and fill as Clay.Plates gives them, ahead of its answer.
  summary(plate) {
    const parts = this.payload.parts
    const names = plate.objects.map(o => parts[o.id]?.name || o.id)
    const [x0, y0, x1, y1] = this.bed().usable
    const covered = plate.objects.reduce((sum, o) => sum + footprintArea(parts[o.id]?.footprint), 0)
    return {
      name: names.length <= 3 ? names.join(", ") : `${names.length} parts`,
      fill: Math.round((covered / Math.max((x1 - x0) * (y1 - y0), 1)) * 1000) / 1000,
    }
  }

  // Turned where it stands, or nudged over to the nearest spot with room for it turned.
  turn(id, dir) {
    const t = this.targets?.get(id)
    if (!t || this.drag || !this.editable) return
    const turn = (((t.turn + dir * TURN_DEG) % 360) + 360) % 360
    const spot = this.room(id, t.plate, t.at, turn, new Map(), TURN_REACH_MM)
    if (!spot) return this.viewer.notify("No room to turn it here", "error", 2400)
    const from = this.shown.get(id).clone()
    const plate = t.plate
    const at = spot.map(round2)
    this.relocate(id, plate, at, turn)
    this.anims.set(id, {...flight(from, this.targets.get(id).matrix, performance.now(), this.reduced() ? 0 : spot === t.at ? TURN_MS : TURN_MS * 1.5, 0), turn: true})
    this.onPlace?.({id, plate, at, turn_z: turn})
    this.viewer.requestRender()
  }

  // The turn buttons ride above the selected part, and stay up while it turns.
  placeTurn() {
    const id = this.viewer.state.selected
    const flying = this.anims.has(id) && !this.anims.get(id).turn
    const show = !!id && this.targets?.has(id) && this.editable && !this.drag && !flying && !this.leaving
    this.turnEl.hidden = !show
    if (!show) return
    const {clientWidth: w, clientHeight: h} = this.viewer.root
    const at = this.viewer.tagAnchor(this.viewer.objects.get(id), w, h)
    this.turnEl.hidden = !at
    if (at) this.turnEl.style.transform = `translate(${at.x}px, ${at.y - 14}px) translate(-50%, -100%)`
  }

  // ---- the spacing check ------------------------------------------------------

  // Whether part `id` on plate n at `at` turned `turn` keeps the planner's rules: its
  // footprint grown by its pad inside the usable bed, clear of the excluded areas and the
  // prime tower, and `spacing` (plus both pads) from every other part. The plate's
  // occupancy (everything else, grown) and the part's footprint are rasters at PX_PER_MM,
  // kept in `cache` while the part moves: a check is one lookup per row of the
  // footprint, so many can run per frame.
  fits(id, n, at, turn, cache) {
    const part = this.payload.parts[id]
    if (!part?.footprint) return true
    const [w, d] = this.bed().size
    const box = footprintBox(part.footprint, at, turn)
    if (box[0] < 0 || box[1] < 0 || box[2] > w || box[3] > d) return false
    const occ = memo(cache, `plate ${n}`, () => this.occupancy(id, n))
    const shape = memo(cache, `turn ${turn}`, () => mask(part.footprint, turn))
    const ox = Math.round(at[0] * PX_PER_MM) + shape.x
    const oy = Math.round((d - at[1]) * PX_PER_MM) + shape.y
    const {spans} = shape
    const {sum, width, height} = occ
    for (let i = 0; i < spans.length; i += 3) {
      const y = oy + spans[i]
      if (y < 0 || y >= height) continue
      const row = y * (width + 1)
      if (sum[row + clamp(ox + spans[i + 2], 0, width)] - sum[row + clamp(ox + spans[i + 1], 0, width)] > 0) return false
    }
    return true
  }

  // The nearest spot within `reach` mm of `at` where it fits, or null.
  room(id, n, at, turn, cache, reach) {
    if (this.fits(id, n, at, turn, cache)) return at
    for (const [dx, dy] of offsets(reach)) {
      const spot = [at[0] + dx, at[1] + dy]
      if (this.fits(id, n, spot, turn, cache)) return spot
    }
    return null
  }

  // Plate n with every part but `id` on it, grown by the spacing: per row, a running count
  // of covered pixels.
  occupancy(id, n) {
    const bed = this.bed()
    const [w, d] = bed.size
    const spacing = this.payload.spacing ?? 8
    // The part's own pad grows everything else, and the raster's rounding with it.
    const own = (this.payload.parts[id]?.pad || 0) + SLACK_MM
    const c = document.createElement("canvas")
    c.width = Math.ceil(w * PX_PER_MM)
    c.height = Math.ceil(d * PX_PER_MM)
    const ctx = c.getContext("2d", {willReadFrequently: true})
    ctx.fillStyle = "#000"
    ctx.fillRect(0, 0, c.width, c.height)
    const [ux0, uy0, ux1, uy1] = bed.usable
    ctx.clearRect((ux0 + own) * PX_PER_MM, (d - uy1 + own) * PX_PER_MM, (ux1 - ux0 - 2 * own) * PX_PER_MM, (uy1 - uy0 - 2 * own) * PX_PER_MM)
    const plate = this.payload.plates.find(p => p.n === n)
    const keep = ([x0, y0, x1, y1], g) => ctx.fillRect((x0 - g) * PX_PER_MM, (d - y1 - g) * PX_PER_MM, (x1 - x0 + 2 * g) * PX_PER_MM, (y1 - y0 + 2 * g) * PX_PER_MM)
    for (const rect of bed.exclude || []) keep(rect, spacing + own)
    // The prime tower, on a plate that prints more than one filament.
    if (plate?.tower) keep(plate.tower, (this.payload.tower_gap ?? 5) + own)
    ctx.lineJoin = "round"
    ctx.lineCap = "round"
    for (const o of plate?.objects || []) {
      if (o.id === id) continue
      const other = this.payload.parts[o.id]
      if (!other?.footprint) continue
      const grow = spacing + (other.pad || 0) + own
      path(ctx, other.footprint, o.at, o.turn_z, d)
      ctx.fill("evenodd")
      ctx.lineWidth = 2 * grow * PX_PER_MM
      ctx.stroke()
    }
    const {width, height} = c
    const data = ctx.getImageData(0, 0, width, height).data
    const sum = new Int32Array((width + 1) * height)
    for (let y = 0; y < height; y++) {
      const row = y * (width + 1)
      for (let x = 0; x < width; x++) sum[row + x + 1] = sum[row + x] + (data[(y * width + x) * 4 + 3] > 128 ? 1 : 0)
    }
    return {sum, width, height}
  }
}

// A footprint turned `turn` degrees as rows of covered pixels, [row, from, to) triples,
// placed by the pixel offset {x, y} of its corner from the part's origin (y down).
function mask(footprint, turn) {
  const [x0, y0, x1, y1] = footprintBox(footprint, [0, 0], turn)
  const left = Math.floor(x0 * PX_PER_MM)
  const top = Math.floor(-y1 * PX_PER_MM)
  const c = document.createElement("canvas")
  c.width = Math.max(1, Math.ceil(x1 * PX_PER_MM) - left)
  c.height = Math.max(1, Math.ceil(-y0 * PX_PER_MM) - top)
  const ctx = c.getContext("2d", {willReadFrequently: true})
  ctx.translate(-left, -top)
  ctx.fillStyle = "#000"
  path(ctx, footprint, [0, 0], turn, 0)
  ctx.fill("evenodd")
  const data = ctx.getImageData(0, 0, c.width, c.height).data
  const spans = []
  for (let y = 0; y < c.height; y++) {
    let from = -1
    for (let x = 0; x <= c.width; x++) {
      const on = x < c.width && data[(y * c.width + x) * 4 + 3] > 128
      if (on && from < 0) from = x
      if (!on && from >= 0) {
        spans.push(y, from, x)
        from = -1
      }
    }
  }
  return {x: left, y: top, spans: Int32Array.from(spans)}
}

// Every offset within `reach` mm, a millimetre apart, nearest first.
const reaches = new Map()
function offsets(reach) {
  if (!reaches.has(reach)) {
    const out = []
    for (let x = -reach; x <= reach; x++) for (let y = -reach; y <= reach; y++) if ((x || y) && x * x + y * y <= reach * reach) out.push([x, y])
    reaches.set(reach, out.sort((a, b) => a[0] ** 2 + a[1] ** 2 - (b[0] ** 2 + b[1] ** 2)))
  }
  return reaches.get(reach)
}

function memo(cache, key, make) {
  if (!cache.has(key)) cache.set(key, make())
  return cache.get(key)
}

// ---- drawing ----------------------------------------------------------------------

// What a plate's face depends on: the bed's markings and the theme's colours.
function faceKey(bed, theme) {
  return JSON.stringify([bed.size, bed.usable, bed.exclude || [], theme.plate, theme.plateInk, theme.plateSpeck, theme.plateShade])
}

// The plate's face, drawn once per bed and theme: a textured PEI sheet, the usable area
// dashed and the excluded areas hatched.
let face = null
function plateFace(bed, theme) {
  const key = faceKey(bed, theme)
  if (face?.key === key) return face
  const [w, d] = bed.size
  const s = 1024 / Math.max(w, d)
  const c = document.createElement("canvas")
  c.width = Math.round(w * s)
  c.height = Math.round(d * s)
  const ctx = c.getContext("2d")
  const r = CORNER_MM * s
  ctx.beginPath()
  ctx.roundRect(0, 0, c.width, c.height, r)
  ctx.clip()
  ctx.fillStyle = theme.plate
  ctx.fillRect(0, 0, c.width, c.height)
  // The texture's fine speckle, the same every time.
  let seed = 7
  const rand = () => ((seed = (seed * 16807) % 2147483647) / 2147483647)
  for (let i = 0; i < c.width * c.height * 0.012; i++) {
    const light = rand() > 0.55
    ctx.fillStyle = light ? alpha(theme.plateSpeck, 0.05 + rand() * 0.07) : alpha(theme.plateShade, 0.08 + rand() * 0.1)
    ctx.fillRect(rand() * c.width, rand() * c.height, 1.2, 1.2)
  }
  const glow = ctx.createRadialGradient(c.width * 0.35, c.height * 0.3, 0, c.width * 0.5, c.height * 0.5, c.width * 0.8)
  glow.addColorStop(0, alpha(theme.plateInk, 0.06))
  glow.addColorStop(1, alpha(theme.plateShade, 0.12))
  ctx.fillStyle = glow
  ctx.fillRect(0, 0, c.width, c.height)
  const [ux0, uy0, ux1, uy1] = bed.usable
  ctx.setLineDash([3 * s, 2.5 * s])
  ctx.lineWidth = 0.5 * s
  ctx.strokeStyle = alpha(theme.plateInk, 0.28)
  ctx.strokeRect(ux0 * s, (d - uy1) * s, (ux1 - ux0) * s, (uy1 - uy0) * s)
  ctx.setLineDash([])
  for (const [x0, y0, x1, y1] of bed.exclude || []) {
    ctx.save()
    ctx.beginPath()
    ctx.rect(x0 * s, (d - y1) * s, (x1 - x0) * s, (y1 - y0) * s)
    ctx.clip()
    ctx.fillStyle = alpha(theme.plateShade, 0.25)
    ctx.fill()
    ctx.strokeStyle = alpha(theme.plateInk, 0.22)
    ctx.lineWidth = 0.45 * s
    for (let t = -(y1 - y0); t < x1 - x0; t += 3) {
      ctx.beginPath()
      ctx.moveTo((x0 + t) * s, (d - y0) * s)
      ctx.lineTo((x0 + t + (y1 - y0)) * s, (d - y1) * s)
      ctx.stroke()
    }
    ctx.restore()
  }
  face = {key, canvas: c, s}
  return face
}

// Plate n's top: the shared face with its number etched in the back corner.
function plateTexture(bed, n, theme) {
  const {canvas: src, s} = plateFace(bed, theme)
  const c = document.createElement("canvas")
  c.width = src.width
  c.height = src.height
  const ctx = c.getContext("2d")
  ctx.drawImage(src, 0, 0)
  ctx.fillStyle = alpha(theme.plateInk, 0.16)
  ctx.font = `600 ${Math.round(16 * s)}px ui-rounded, system-ui, sans-serif`
  ctx.textAlign = "right"
  ctx.textBaseline = "top"
  ctx.fillText(String(n), c.width - 9 * s, 7 * s)
  const tex = new THREE.CanvasTexture(c)
  tex.colorSpace = THREE.SRGBColorSpace
  tex.anisotropy = 8
  return tex
}

// A blurred dark rounded rectangle the plate's size, padded by SHADE_MM: its shadow.
function shadeTexture(bed, theme) {
  const [w, d] = bed.size
  const s = 256 / (Math.max(w, d) + 2 * SHADE_MM)
  const c = document.createElement("canvas")
  c.width = Math.round((w + 2 * SHADE_MM) * s)
  c.height = Math.round((d + 2 * SHADE_MM) * s)
  const ctx = c.getContext("2d")
  // The rectangle is drawn off the canvas and only its shadow lands on it.
  ctx.shadowColor = alpha(theme.plateShade, 0.55)
  ctx.shadowBlur = SHADE_MM * s * 0.5
  ctx.shadowOffsetX = c.width
  ctx.beginPath()
  ctx.roundRect(SHADE_MM * s - c.width, SHADE_MM * s, w * s, d * s, CORNER_MM * s * 2)
  ctx.fill()
  const tex = new THREE.CanvasTexture(c)
  tex.colorSpace = THREE.SRGBColorSpace
  return tex
}

function ghostTexture(bed, theme) {
  const [w, d] = bed.size
  const s = 512 / Math.max(w, d)
  const c = document.createElement("canvas")
  c.width = Math.round(w * s)
  c.height = Math.round(d * s)
  const ctx = c.getContext("2d")
  ctx.fillStyle = alpha(theme.tintStyle, 0.06)
  ctx.beginPath()
  ctx.roundRect(2, 2, c.width - 4, c.height - 4, CORNER_MM * s)
  ctx.fill()
  ctx.setLineDash([6 * s, 4 * s])
  ctx.lineWidth = 1.2 * s
  ctx.strokeStyle = theme.tintStyle
  ctx.stroke()
  ctx.fillStyle = theme.tintStyle
  ctx.font = `600 ${Math.round(14 * s)}px ui-rounded, system-ui, sans-serif`
  ctx.textAlign = "center"
  ctx.textBaseline = "middle"
  ctx.fillText("New plate", c.width / 2, c.height / 2)
  const tex = new THREE.CanvasTexture(c)
  tex.colorSpace = THREE.SRGBColorSpace
  return tex
}

// A CSS colour at `a` of its strength, for a canvas.
let probe
function alpha(color, a) {
  probe ||= document.createElement("canvas").getContext("2d")
  probe.fillStyle = "#000"
  probe.fillStyle = color
  const style = probe.fillStyle
  const [r, g, b] = style.startsWith("#") ? [1, 3, 5].map(i => parseInt(style.slice(i, i + 2), 16)) : style.match(/[\d.]+/g)
  return `rgba(${r}, ${g}, ${b}, ${a})`
}

// A prime tower over `rect` on the plate, `height` mm tall: bands of each colour in turn.
function buildTower([x0, y0, x1, y1], height, colors) {
  const c = document.createElement("canvas")
  c.width = 4
  c.height = 256
  const ctx = c.getContext("2d")
  const bands = Math.max(1, Math.round(height / 3))
  for (let i = 0; i < bands; i++) {
    ctx.fillStyle = `#${colors[i % colors.length]}`
    ctx.fillRect(0, (i * c.height) / bands, c.width, c.height / bands + 1)
  }
  const tex = new THREE.CanvasTexture(c)
  tex.colorSpace = THREE.SRGBColorSpace
  const tower = new THREE.Mesh(new THREE.BoxGeometry(x1 - x0, y1 - y0, height), new THREE.MeshStandardMaterial({map: tex, roughness: 0.7, transparent: true, opacity: 0.9}))
  tower.position.set((x0 + x1) / 2, (y0 + y1) / 2, height / 2)
  tower.castShadow = true
  tower.raycast = () => {}
  tower.userData.opacity = 0.9
  tower.userData.transparent = true
  return tower
}

// The printer's build volume over the usable bed: four posts and a rim, barely there.
function buildVolume(bed, theme) {
  const [x0, y0, x1, y1] = bed.usable
  const h = bed.height
  const pts = []
  const corners = [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]
  corners.forEach(([x, y], i) => {
    const [nx, ny] = corners[(i + 1) % 4]
    pts.push(x, y, 0, x, y, h, x, y, h, nx, ny, h)
  })
  const geometry = new THREE.BufferGeometry()
  geometry.setAttribute("position", new THREE.Float32BufferAttribute(pts, 3))
  const lines = new THREE.LineSegments(geometry, new THREE.LineBasicMaterial({color: new THREE.Color(theme.label), transparent: true, opacity: 0.12, depthWrite: false}))
  lines.userData.opacity = 0.12
  lines.userData.transparent = true
  lines.raycast = () => {}
  return lines
}

// The dragged part's footprint on the plate, where it will land: filled faintly and
// edged, in the tint (or the fail colour where it can't).
function buildOutline(part, theme) {
  const pts = []
  const shapes = []
  for (const poly of part?.footprint || []) {
    for (const ring of [poly.outer, ...(poly.holes || [])]) {
      ring.forEach(([x, y], i) => {
        const [nx, ny] = ring[(i + 1) % ring.length]
        pts.push(x, y, 0, nx, ny, 0)
      })
    }
    const shape = new THREE.Shape(poly.outer.map(([x, y]) => new THREE.Vector2(x, y)))
    shape.holes = (poly.holes || []).map(h => new THREE.Path(h.map(([x, y]) => new THREE.Vector2(x, y))))
    shapes.push(shape)
  }
  const geometry = new THREE.BufferGeometry()
  geometry.setAttribute("position", new THREE.Float32BufferAttribute(pts, 3))
  const line = new THREE.LineSegments(geometry, new THREE.LineBasicMaterial({color: theme.tint, transparent: true, opacity: 0.95, depthTest: false}))
  const fill = new THREE.Mesh(new THREE.ShapeGeometry(shapes), new THREE.MeshBasicMaterial({color: theme.tint, transparent: true, opacity: 0.22, depthWrite: false}))
  const group = new THREE.Group()
  for (const x of [fill, line]) {
    x.renderOrder = 100000
    x.raycast = () => {}
    x.userData.keep = true
    group.add(x)
  }
  group.userData.keep = true
  return group
}

// A footprint's rings turned and moved onto plate pixels (y down).
function path(ctx, footprint, at, turn, d) {
  const a = THREE.MathUtils.degToRad(turn)
  const cos = Math.cos(a)
  const sin = Math.sin(a)
  ctx.beginPath()
  for (const poly of footprint) {
    for (const ring of [poly.outer, ...(poly.holes || [])]) {
      ring.forEach(([x, y], i) => {
        const px = (at[0] + x * cos - y * sin) * PX_PER_MM
        const py = (d - (at[1] + x * sin + y * cos)) * PX_PER_MM
        if (i) ctx.lineTo(px, py)
        else ctx.moveTo(px, py)
      })
      ctx.closePath()
    }
  }
}

// The shoelace formula over each polygon, less its holes.
function footprintArea(footprint) {
  const ring = r => Math.abs(r.reduce((sum, [x, y], i) => sum + x * r[(i + 1) % r.length][1] - r[(i + 1) % r.length][0] * y, 0)) / 2
  return (footprint || []).reduce((sum, p) => sum + ring(p.outer) - (p.holes || []).reduce((h, r) => h + ring(r), 0), 0)
}

function footprintBox(footprint, at, turn) {
  const a = THREE.MathUtils.degToRad(turn)
  const cos = Math.cos(a)
  const sin = Math.sin(a)
  const box = [Infinity, Infinity, -Infinity, -Infinity]
  for (const poly of footprint) {
    for (const [x, y] of poly.outer) {
      const px = at[0] + x * cos - y * sin
      const py = at[1] + x * sin + y * cos
      box[0] = Math.min(box[0], px)
      box[1] = Math.min(box[1], py)
      box[2] = Math.max(box[2], px)
      box[3] = Math.max(box[3], py)
    }
  }
  return box
}

// ---- motion ---------------------------------------------------------------------

// From one pose to another along an arc (null: a third of the way up; a number: at most
// that high, lower for a short way), and optionally a small settle when it lands.
function flight(from, to, start, ms, lift = null, settle = false) {
  const a = {p: new THREE.Vector3(), q: new THREE.Quaternion(), s: new THREE.Vector3()}
  const b = {p: new THREE.Vector3(), q: new THREE.Quaternion(), s: new THREE.Vector3()}
  from.decompose(a.p, a.q, a.s)
  to.decompose(b.p, b.q, b.s)
  const distance = a.p.distanceTo(b.p)
  const arc = lift === null ? Math.min(120, Math.max(20, distance * 0.35)) : Math.min(lift, distance * 0.3)
  return {a, b, to: to.clone(), start, ms, lift: arc, settle: settle || lift === null}
}

// A plate group at `o` of its strength, sunk 8 mm when gone.
function showPlate(group, o) {
  group.position.z = group.userData.z - 8 * (1 - o)
  group.traverse(x => {
    if (!x.material || x.userData.keep) return
    x.material.transparent = o < 1 || !!x.userData.transparent
    x.material.opacity = (x.userData.opacity ?? 1) * o
  })
}

const tmp = {p: new THREE.Vector3(), q: new THREE.Quaternion(), s: new THREE.Vector3()}
function sample(f, now, out) {
  const k = f.ms ? clamp((now - f.start) / f.ms, 0, 1) : 1
  const e = ease(k)
  tmp.p.lerpVectors(f.a.p, f.b.p, e)
  tmp.p.z += f.lift * Math.sin(Math.PI * Math.min(1, k * 1.08)) * (k < 1 ? 1 : 0)
  tmp.q.slerpQuaternions(f.a.q, f.b.q, e)
  tmp.s.lerpVectors(f.a.s, f.b.s, e)
  if (f.settle && k >= 1 && f.ms) {
    // A dip and back as it lands: DESIGN.md 3.7's bouncy, once.
    const t = clamp((now - f.start - f.ms) / SETTLE_MS, 0, 1)
    tmp.p.z -= 1.6 * Math.sin(Math.PI * t) * (1 - t)
  }
  return out.compose(tmp.p, tmp.q, tmp.s)
}

function matricesClose(a, b) {
  for (let i = 0; i < 16; i++) if (Math.abs(a.elements[i] - b.elements[i]) > 1e-4) return false
  return true
}

function area(part) {
  if (!part?.size) return 0
  return part.size[0] * part.size[1]
}

const ease = k => (k < 0.5 ? 4 * k * k * k : 1 - Math.pow(-2 * k + 2, 3) / 2)
const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v))
const round2 = v => Math.round(v * 100) / 100

function el(tag, cls) {
  const node = document.createElement(tag)
  if (cls) node.className = cls
  return node
}

function button(text, label, onClick) {
  const b = el("button", "k-focus")
  b.type = "button"
  b.textContent = text
  b.setAttribute("aria-label", label)
  b.addEventListener("click", onClick)
  return b
}
