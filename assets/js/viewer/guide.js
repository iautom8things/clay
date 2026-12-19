import * as THREE from "three"
import {sampleFrames} from "./helpers.js"
import {icon} from "./ui.js"

// Guide mode (docs/ASSEMBLY.md 5.2): the Assemble tab plays one assembly step at a
// time. The step's objects move from their start to their seat over 1.2 s, pause
// 0.8 s and go again; the step before sits at rest, older steps are ghosted, later
// ones are hidden (context stays), the step's hardware glows with its label, and a
// check step plays its joint's motion out and back. Everything is done on the
// entries' groups and materials and put back when the mode ends.

const MOVE_MS = 1200
const PAUSE_MS = 800
const CHECK_OUT_MS = 1600
const CHECK_HOLD_MS = 400
const GHOST = 0.25
// A piece already in place that stands between the camera and the step's moving
// pieces (the roof over a tray sliding in under it) is drawn see-through.
const IN_THE_WAY = 0.35
const IN_THE_WAY_MS = 150
const BLOCKED = new Set(["move", "section", "explode", "motion", "measure", "colors", "split"])

export class GuideMode {
  constructor(viewer, {onTap} = {}) {
    this.viewer = viewer
    this.onTap = onTap
    this.payload = null
    this.saved = new Map()
    this.tmp = new THREE.Matrix4()
    this.inv = new THREE.Matrix4()
  }

  get on() {
    return !!this.payload
  }

  // Tools that would fight the guide's poses stay off while it plays.
  blocks(tool) {
    return this.on && BLOCKED.has(tool)
  }

  set(payload) {
    if (!payload?.on) return this.exit()
    const first = !this.payload
    const changed = first || payload.step !== this.payload.step || payload.replay !== this.payload.replay || JSON.stringify(payload.current) !== JSON.stringify(this.payload.current)
    if (first) this.enter()
    this.payload = payload
    if (changed) {
      this.start = performance.now()
      this.inTheWay = null
      this.lookedAt = 0
    }
    this.chip(payload)
    this.restyle()
    this.viewer.updatePose()
    if (changed) this.frame()
    this.viewer.requestRender()
  }

  enter() {
    const v = this.viewer
    v.root.classList.add("cv-guide")
    v.select(null, {silent: true})
    v.set({move: false, section: false, explode: false, motion: false, playing: false, measure: false, labels: false})
    // objects.refresh() puts every entry's own look back (visibility, opacity, tint);
    // the guide's look goes on top of it, each time.
    this.restyler = () => this.payload && this.restyle()
    v.objects.restylers.add(this.restyler)
    this.overlay = el("div", "cv-guide-chip")
    this.tags = el("div", "cv-guide-tags")
    v.root.append(this.tags, this.overlay)
    this.bindSwipe()
  }

  exit() {
    if (!this.payload) return
    const v = this.viewer
    this.payload = null
    this.inTheWay = null
    this.unswipe?.abort()
    this.restore()
    v.objects.restylers.delete(this.restyler)
    v.objects.refresh()
    this.overlay?.remove()
    this.tags?.remove()
    this.labels = null
    v.root.classList.remove("cv-guide")
    v.updatePose()
    v.fit()
  }

  // Ids taking part in the step, by how they are drawn.
  sets() {
    const p = this.payload
    const motion = p.motion?.id ? this.viewer.objects.family(p.motion.id).map(e => e.id) : []
    return {
      shown: new Set([...(p.shown || []), ...motion]),
      ghost: new Set(p.ghost || []),
      current: new Map((p.current || []).map(m => [m.id, m])),
      highlight: new Set(p.highlight || []),
      motion: new Set(motion),
    }
  }

  restyle() {
    this.restore()
    const s = this.sets()
    for (const e of this.viewer.objects.list()) {
      const role = e.row.role
      if (role === "volume") {
        e.group.visible = false
        continue
      }
      const listed = s.shown.has(e.id) || s.ghost.has(e.id) || s.current.has(e.id)
      const context = role === "context" && this.payload.context !== false
      e.group.visible = e.row.visible !== false && role !== "reference" && (context || listed)
      if (e.group.visible && s.ghost.has(e.id) && !s.current.has(e.id) && !s.shown.has(e.id)) this.ghost(e)
      if (e.group.visible && this.inTheWay?.has(e.id)) this.seeThrough(e)
    }
    for (const e of this.viewer.objects.list("collision")) e.group.visible = false
    this.syncLabels(s)
  }

  seeThrough(e) {
    for (const m of e.meshes) this.dim(m.material, IN_THE_WAY)
    if (e.edges) this.dim(e.edges.material, IN_THE_WAY * 0.6)
  }

  // The shown pieces a ray from the camera to a moving piece's middle passes
  // through. Rechecked a few times a second, since the user orbits.
  blockers(s) {
    const camera = this.viewer.camera.position
    const targets = [...s.current.keys(), ...s.motion]
      .map(id => this.viewer.objects.get(id))
      .filter(e => e?.group.visible)
      .map(e => new THREE.Box3().setFromObject(e.group).getCenter(new THREE.Vector3()))
    const out = new Set()
    if (!targets.length) return out
    const ray = new THREE.Ray()
    const hit = new THREE.Vector3()
    for (const e of this.viewer.objects.list()) {
      if (!e.group.visible || !s.shown.has(e.id) || s.current.has(e.id) || s.motion.has(e.id)) continue
      if (e.row.role === "context") continue
      const box = new THREE.Box3().setFromObject(e.group)
      for (const t of targets) {
        if (box.containsPoint(t)) continue
        ray.origin.copy(camera)
        ray.direction.subVectors(t, camera).normalize()
        if (ray.intersectBox(box, hit) && hit.distanceTo(camera) < t.distanceTo(camera)) {
          out.add(e.id)
          break
        }
      }
    }
    return out
  }

  ghost(e) {
    for (const m of e.meshes) this.dim(m.material, GHOST)
    if (e.edges) this.dim(e.edges.material, GHOST * 0.6)
  }

  dim(material, opacity) {
    if (!this.saved.has(material)) {
      this.saved.set(material, {transparent: material.transparent, opacity: material.opacity, depthWrite: material.depthWrite})
    }
    material.transparent = true
    material.opacity = Math.min(material.opacity, opacity)
    material.depthWrite = false
    material.needsUpdate = true
  }

  restore() {
    for (const [material, was] of this.saved) {
      Object.assign(material, was)
      material.needsUpdate = true
    }
    this.saved.clear()
    for (const e of this.viewer.objects.list()) {
      const material = e.meshes[0]?.material
      if (e.glow && material?.emissive) {
        material.emissive.copy(e.look?.emissive || new THREE.Color(0))
        material.emissiveIntensity = e.look?.intensity ?? 1
      }
      e.glow = false
    }
  }

  // Called by the viewer after objects.pose(): moves the step's objects.
  apply(now = performance.now()) {
    const p = this.payload
    if (!p) return
    const objects = this.viewer.objects
    if (p.motion?.id) {
      const t = this.checkT(now)
      for (const e of objects.family(p.motion.id)) if (e.frames) sampleFrames(e.frames, t, e.group.matrix, e.times)
    } else {
      const moves = p.current || []
      const stages = Math.max(1, ...moves.map(m => (m.stage || 0) + 1))
      const progress = this.progress(now, stages)
      const byId = new Map(moves.map(m => [m.id, m]))
      for (const m of moves) {
        const e = objects.get(m.id)
        if (e) this.place(e, m, progress, byId, e.group.matrix)
      }
    }
    for (const e of objects.list()) e.group.matrixWorldNeedsUpdate = true
  }

  // Stage i of n moves while the overall progress runs through [i/n, (i+1)/n].
  progress(now, stages) {
    const total = stages * MOVE_MS
    const k = Math.min(1, ((now - this.start) % (total + PAUSE_MS)) / total)
    return stage => ease(Math.min(1, Math.max(0, k * stages - stage)))
  }

  // Out over 1.6 s, a short hold, back over 1.6 s, then the pause.
  checkT(now) {
    const period = 2 * CHECK_OUT_MS + CHECK_HOLD_MS + PAUSE_MS
    const x = (now - this.start) % period
    if (x < CHECK_OUT_MS) return ease(x / CHECK_OUT_MS)
    if (x < CHECK_OUT_MS + CHECK_HOLD_MS) return 1
    if (x < 2 * CHECK_OUT_MS + CHECK_HOLD_MS) return 1 - ease((x - CHECK_OUT_MS - CHECK_HOLD_MS) / CHECK_OUT_MS)
    return 0
  }

  // Pose of entry e at its move's progress, riding on the object it comes `with`.
  place(e, m, progress, byId, out) {
    const p = progress(m.stage || 0)
    this.own(e, m, p, out)
    const w = m.with && byId.get(m.with)
    const we = w && this.viewer.objects.get(m.with)
    if (we) {
      const delta = this.own(we, w, progress(w.stage || 0), new THREE.Matrix4()).multiply(this.inv.copy(we.base).invert())
      out.premultiply(delta)
    }
    return out
  }

  own(e, m, p, out) {
    if (m.path && e.frames) return sampleFrames(e.frames, (m.path.from_t ?? 1) * (1 - p), out, e.times)
    out.copy(e.base)
    if (m.direction) {
      // A two-leg move comes in along `direction`, then along `then` into its seat.
      const l1 = m.distance_mm || 0
      const l2 = m.then ? m.then.distance_mm || 0 : 0
      const left = (l1 + l2) * (1 - p)
      const d = new THREE.Vector3(...m.direction).normalize().multiplyScalar(-Math.max(left - l2, 0))
      if (m.then) d.add(new THREE.Vector3(...m.then.direction).normalize().multiplyScalar(-Math.min(left, l2)))
      out.premultiply(this.tmp.makeTranslation(d))
    }
    return out
  }

  // Per frame while the mode is on: animate, pulse the hardware, place labels.
  tick(now) {
    if (!this.payload) return false
    this.viewer.updatePose()
    const s = this.sets()
    if (!(now - (this.lookedAt || 0) < IN_THE_WAY_MS)) {
      this.lookedAt = now
      const found = this.blockers(s)
      const was = this.inTheWay || new Set()
      if (found.size !== was.size || [...found].some(id => !was.has(id))) {
        this.inTheWay = found
        this.restyle()
      }
    }
    const k = 0.35 + 0.25 * Math.sin(now / 220)
    for (const id of s.highlight) {
      const e = this.viewer.objects.get(id)
      const material = e?.meshes[0]?.material
      if (!material?.emissive) continue
      material.emissive.copy(this.viewer.theme.tint)
      material.emissiveIntensity = k
      e.glow = true
    }
    this.placeLabels()
    return true
  }

  syncLabels(s) {
    this.tags.replaceChildren()
    this.labels = [...s.highlight]
      .map(id => this.viewer.objects.get(id))
      .filter(Boolean)
      .map(e => {
        const tag = el("div", "cv-guide-tag")
        tag.textContent = e.row.hardware?.label || e.row.name || e.id
        this.tags.append(tag)
        return [e, tag]
      })
  }

  placeLabels() {
    if (!this.labels?.length) return
    const {clientWidth: w, clientHeight: h} = this.viewer.root
    for (const [e, tag] of this.labels) {
      const at = this.viewer.tagAnchor(e, w, h)
      tag.hidden = !at
      if (at) tag.style.transform = `translate(${at.x}px, ${at.y - 8}px) translate(-50%, -100%)`
    }
  }

  chip(p) {
    this.overlay.dataset.kind = p.kind || ""
    this.overlay.replaceChildren()
    const pill = el("div")
    const n = el("b")
    if (p.kind === "check") n.innerHTML = icon("check")
    else n.textContent = `${p.step} of ${p.total}`
    const title = el("span")
    title.textContent = p.title || ""
    pill.append(n, title)
    this.overlay.append(pill)
  }

  // The camera looks across the step's main move and as square as it can onto what
  // moves, from the step's camera when it has one (Clay.Guide.Pictures.auto_camera).
  frame() {
    const v = this.viewer
    const p = this.payload
    const objects = v.objects
    const box = new THREE.Box3()
    const moves = p.current || []
    const byId = new Map(moves.map(m => [m.id, m]))
    const m4 = new THREE.Matrix4()
    for (const id of p.focus || []) {
      const e = objects.get(id)
      if (e?.box && e.row.role !== "context") box.union(e.box.clone().applyMatrix4(e.base))
    }
    for (const m of moves) {
      const e = objects.get(m.id)
      if (!e?.box) continue
      for (const k of [0, 1]) box.union(e.box.clone().applyMatrix4(this.place(e, m, () => k, byId, m4)))
    }
    if (p.motion?.id) for (const e of objects.family(p.motion.id)) box.union(objects.sweptBox(e)).union(objects.worldBox(e))
    if (box.isEmpty()) return v.fit()

    let {azimuth, elevation, zoom} = p.camera || {}
    if (azimuth == null) [azimuth, elevation] = bestView(this.mainMove(moves), this.faces(moves, p))
    const a = THREE.MathUtils.degToRad(azimuth)
    const el = THREE.MathUtils.degToRad(elevation)
    const dir = new THREE.Vector3(Math.cos(el) * Math.cos(a), Math.cos(el) * Math.sin(a), Math.sin(el))
    if (zoom && zoom !== 1) {
      const c = box.getCenter(new THREE.Vector3())
      box.min.sub(c).divideScalar(zoom).add(c)
      box.max.sub(c).divideScalar(zoom).add(c)
    }
    v.fit(dir, box)
  }

  // The way the step's main object moves: its direction, or along its motion path.
  mainMove(moves) {
    const m = moves[0]
    if (m?.direction) return new THREE.Vector3(...m.direction).normalize()
    const e = this.viewer.objects.get(m?.id || this.payload.motion?.id)
    if (!e?.frames) return null
    // the way the middle of the piece travels (a lid's origin barely moves on its hinge)
    const mid = f => e.box.getCenter(new THREE.Vector3()).applyMatrix4(new THREE.Matrix4().compose(f.p, f.q, f.s))
    const d = e.box ? mid(e.frames.at(-1)).sub(mid(e.frames[0])) : e.frames.at(-1).p.clone().sub(e.frames[0].p)
    return d.lengthSq() > 1e-9 ? d.normalize() : null
  }

  faces(moves, p) {
    const ids = moves.length ? moves.map(m => m.id) : [p.motion?.id]
    const out = []
    for (const id of ids) {
      const e = this.viewer.objects.get(id)
      if (!e?.box || e.box.isEmpty()) continue
      const s = e.box.getSize(new THREE.Vector3())
      const axes = [0, 1, 2].map(i => new THREE.Vector3().setFromMatrixColumn(e.base, i).normalize())
      out.push([axes[0], s.y * s.z], [axes[1], s.x * s.z], [axes[2], s.x * s.y])
    }
    return out
  }

  // A horizontal finger flick, still fast as it lifts, turns the step: left for the next
  // one, right for the one before (navigation's "flick"). A drag that slows before it
  // lifts, and every mouse drag, only turns the view.
  bindSwipe() {
    const controls = this.viewer.controls
    this.unswipe = new AbortController()
    const flick = e => this.onTap?.(e.step > 0 ? "next" : "prev")
    controls.addEventListener("flick", flick)
    this.unswipe.signal.addEventListener("abort", () => controls.removeEventListener("flick", flick))
  }
}

// Same scoring as Clay.Guide.Pictures.best_view/2: at least 30° off the move, square
// onto the moving faces, leaning to the front-right view, from below when the move goes up.
export function bestView(u, faces) {
  let best = [-60, 25]
  let top = -1
  const d = new THREE.Vector3()
  for (let az = -180; az <= 165; az += 15) {
    for (const elev of u && u.z > 0.7 ? [-20, -30, -40, -50] : [20, 30, 40, 50]) {
      const a = THREE.MathUtils.degToRad(az)
      const e = THREE.MathUtils.degToRad(elev)
      d.set(Math.cos(e) * Math.cos(a), Math.cos(e) * Math.sin(a), Math.sin(e))
      const across = u ? Math.sqrt(Math.max(0, 1 - d.dot(u) ** 2)) : 1
      const area = faces.length ? faces.reduce((sum, [n, s]) => sum + Math.abs(d.dot(n)) * s, 0) : 1
      const lean = (1 + 0.3 * Math.cos(THREE.MathUtils.degToRad(az + 60))) * (1 - 0.004 * Math.abs(Math.abs(elev) - 30))
      const score = across < 0.5 ? 0 : area * across * lean
      if (score > top) [top, best] = [score, [az, elev]]
    }
  }
  return best
}

const ease = k => (k < 0.5 ? 4 * k * k * k : 1 - Math.pow(-2 * k + 2, 3) / 2)

function el(tag, cls) {
  const node = document.createElement(tag)
  if (cls) node.className = cls
  return node
}
