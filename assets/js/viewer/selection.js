import * as THREE from "three"
import {textButton} from "./ui.js"

// Select surface (docs/PLUGINS.md 4.13): pick faces of one object for a plugin's region,
// "paint this white", "texture just this". A tap selects the face under the finger and
// the faces joined to it that face within ANGLE of it, a bucket fill; another tap adds,
// a long press takes that patch away. Ask about it attaches the view with the selection
// to the next chat message. The mode starts from the rail's More (or the toolbar). Triangle indices are the object's STL facet order, which the
// viewer's STL geometry keeps (non-indexed, three vertices per facet).

const ANGLE = 20
const LONG_PRESS_MS = 550
const SLOP_PX = 8
const ROLES = new Set(["part", "fixture", "context"])

export class SurfaceSelection {
  constructor(viewer, {onSend} = {}) {
    this.viewer = viewer
    this.onSend = onSend
    this.active = false
    this.entry = null
    this.mesh = null
    this.faces = new Set()
    this.overlay = null
    this.press = null
    this.longPressed = false
    if (onSend) this.buildUI()
    this.bindPress()
  }

  // The viewer calls this after every state change.
  sync(state) {
    if (!this.onSend) return
    const e = state.selected && this.selectable(this.viewer.objects.get(state.selected))
    if (this.active && this.mesh && !this.entry?.meshes.includes(this.mesh)) {
      // The object re-rendered: its faces changed, so the selection no longer fits it.
      this.clear()
      this.viewer.notify("The object changed: select its surface again.", "info", 3200)
    }
    if (this.active && !e) this.stop()
    this.row.hidden = !this.active
    if (this.active) this.renderRow()
  }

  start() {
    const e = this.selectable(this.viewer.objects.get(this.viewer.state.selected))
    if (!e) return
    this.active = true
    this.entry = e
    this.viewer.set({measure: false, move: false, explode: false, motion: false, playing: false})
  }

  stop() {
    this.clear()
    this.active = false
    this.entry = null
    this.viewer.set({})
  }

  clear() {
    this.faces.clear()
    this.mesh = null
    this.drawOverlay()
    if (this.active) this.renderRow()
  }

  // A tap adds the patch under it; on another object it starts over there.
  tap(clientX, clientY) {
    if (this.longPressed) return (this.longPressed = false)
    const hit = this.hit(clientX, clientY)
    if (!hit) return
    if (hit.entry !== this.entry) {
      this.entry = hit.entry
      this.faces.clear()
      this.viewer.select(hit.entry.id)
    }
    this.mesh = hit.mesh
    for (const f of this.fill(hit.mesh.geometry, hit.faceIndex)) this.faces.add(f)
    this.drawOverlay()
    this.viewer.set({})
  }

  remove(clientX, clientY) {
    const hit = this.hit(clientX, clientY)
    if (!hit || hit.entry !== this.entry) return
    for (const f of this.fill(hit.mesh.geometry, hit.faceIndex)) this.faces.delete(f)
    navigator.vibrate?.(12)
    this.drawOverlay()
    this.viewer.set({})
  }

  send() {
    if (!this.faces.size || this.sending) return
    const v = this.viewer
    const payload = {...v.snapshot(), object: this.entry.id, triangles: [...this.faces].sort((a, b) => a - b)}
    this.sending = true
    v.ui.flash()
    Promise.resolve()
      .then(() => this.onSend(payload))
      .then(
        () => {
          this.stop()
          v.notify("Surface attached. Say what to do with it.", "ok", 3600)
        },
        err => {
          console.error("[viewer] selection", err)
          v.notify("Couldn't attach the surface", "error")
        },
      )
      .finally(() => (this.sending = false))
  }

  destroy() {
    this.clearPress()
    this.drawOverlay(true)
  }

  // Picking

  selectable(e) {
    return e && e.kind === "object" && ROLES.has(e.row.role) && /\.stl(\?|$)/i.test(e.url || "") && e.meshes.length === 1 ? e : null
  }

  hit(clientX, clientY) {
    const v = this.viewer
    const rect = v.renderer.domElement.getBoundingClientRect()
    const ndc = new THREE.Vector2(((clientX - rect.left) / rect.width) * 2 - 1, -((clientY - rect.top) / rect.height) * 2 + 1)
    v.raycaster.setFromCamera(ndc, v.camera)
    const entries = v.objects.list().filter(e => e.group.visible && this.selectable(e))
    const meshes = entries.flatMap(e => e.meshes)
    v.objects.root.updateMatrixWorld()
    const clip = v.state.section ? v.plane : null
    const h = v.raycaster.intersectObjects(meshes, false).find(h => !clip || clip.distanceToPoint(h.point) >= -1e-3)
    if (!h || h.faceIndex == null) return null
    return {entry: entries.find(e => e.meshes.includes(h.object)), mesh: h.object, faceIndex: h.faceIndex}
  }

  fill(geometry, face) {
    return floodFill(faceGraph(geometry), face, ANGLE)
  }

  // Drawing

  drawOverlay(dispose = false) {
    if (this.overlay) {
      this.overlay.removeFromParent()
      this.overlay.geometry.dispose()
      this.overlay.material.dispose()
      this.overlay = null
    }
    if (dispose || !this.mesh || !this.faces.size) return this.viewer.requestRender()
    const src = this.mesh.geometry.attributes.position.array
    const out = new Float32Array(this.faces.size * 9)
    let i = 0
    for (const f of this.faces) out.set(src.subarray(9 * f, 9 * f + 9), 9 * i++)
    const geometry = new THREE.BufferGeometry()
    geometry.setAttribute("position", new THREE.BufferAttribute(out, 3))
    const material = new THREE.MeshBasicMaterial({
      color: this.viewer.theme.tint,
      transparent: true,
      opacity: 0.6,
      side: THREE.DoubleSide,
      polygonOffset: true,
      polygonOffsetFactor: -2,
      polygonOffsetUnits: -2,
      clippingPlanes: [this.viewer.plane],
    })
    this.overlay = new THREE.Mesh(geometry, material)
    this.overlay.raycast = () => {}
    this.overlay.renderOrder = 50
    this.mesh.add(this.overlay)
    this.viewer.requestRender()
  }

  // The mode bar (DESIGN.md 7.8): the hint, Clear, Ask about it (the only send), Done.
  buildUI() {
    this.note = document.createElement("span")
    this.note.className = "cv-note"
    const clear = textButton("Clear", {variant: "gray"})
    clear.addEventListener("click", () => this.clear())
    this.sendBtn = textButton("Ask about it", {variant: "filled", glyph: "sparkles", cls: "cv-go"})
    this.sendBtn.addEventListener("click", () => this.send())
    const done = textButton("Done", {cls: "cv-done"})
    done.addEventListener("click", () => this.stop())
    const grow = document.createElement("span")
    grow.className = "cv-grow"
    this.row = document.createElement("div")
    this.row.className = "cv-row cv-mode cv-surface"
    this.row.setAttribute("role", "group")
    this.row.setAttribute("aria-label", "Select surface")
    this.row.hidden = true
    this.row.append(this.note, clear, grow, this.sendBtn, done)
    const dock = this.viewer.root.querySelector(".cv-dock")
    dock?.insertBefore(this.row, dock.querySelector(".cv-top"))
  }

  renderRow() {
    const name = this.entry?.row.name || this.entry?.id || "the object"
    const n = this.faces.size
    this.note.innerHTML = n
      ? `<b>${n.toLocaleString()} ${n === 1 ? "face" : "faces"}</b> on ${escapeHtml(name)}. Tap to add more, hold to take some away.`
      : `Tap a face of <b>${escapeHtml(name)}</b>. Its neighbours within ${ANGLE}° come with it.`
    this.sendBtn.disabled = !n
  }

  // Long press: a finger held still on the canvas removes the patch under it.
  bindPress() {
    const canvas = this.viewer.renderer.domElement
    const signal = this.viewer.unbind.signal
    canvas.addEventListener(
      "pointerdown",
      e => {
        if (!this.active) return
        this.longPressed = false
        if (this.press) return this.clearPress()
        const press = {id: e.pointerId, x: e.clientX, y: e.clientY}
        press.timer = setTimeout(() => {
          this.press = null
          this.longPressed = true
          this.remove(press.x, press.y)
        }, LONG_PRESS_MS)
        this.press = press
      },
      {signal},
    )
    canvas.addEventListener(
      "pointermove",
      e => {
        if (this.press && e.pointerId === this.press.id && Math.hypot(e.clientX - this.press.x, e.clientY - this.press.y) > SLOP_PX) this.clearPress()
      },
      {signal},
    )
    for (const type of ["pointerup", "pointercancel"]) canvas.addEventListener(type, () => this.clearPress(), {signal})
  }

  clearPress() {
    if (this.press) clearTimeout(this.press.timer)
    this.press = null
  }
}

// Per geometry, once: each face's normal and its neighbours across shared edges (vertices
// welded at 1e-4 mm), as compressed rows. The Texture panel's painting uses it too.
const graphs = new WeakMap()

export function faceGraph(geometry) {
  let g = graphs.get(geometry)
  if (g) return g
  const pos = geometry.attributes.position.array
  const count = pos.length / 9
  const {ids, unique} = weld(pos, count * 3)
  const normals = new Float32Array(count * 3)
  const areas = new Float32Array(count)
  const a = new THREE.Vector3()
  const b = new THREE.Vector3()
  const c = new THREE.Vector3()
  for (let f = 0; f < count; f++) {
    a.fromArray(pos, 9 * f)
    b.fromArray(pos, 9 * f + 3)
    c.fromArray(pos, 9 * f + 6)
    c.sub(b)
    b.sub(a)
    b.cross(c)
    areas[f] = b.length() / 2
    b.normalize()
    normals.set([b.x, b.y, b.z], 3 * f)
  }
  const edges = new Map()
  const pairs = []
  const nv = unique
  for (let f = 0; f < count; f++) {
    for (let k = 0; k < 3; k++) {
      const p = ids[3 * f + k]
      const q = ids[3 * f + ((k + 1) % 3)]
      const key = p < q ? p * nv + q : q * nv + p
      const other = edges.get(key)
      if (other === undefined) edges.set(key, f)
      else pairs.push(other, f)
    }
  }
  const degree = new Uint32Array(count + 1)
  for (const f of pairs) degree[f + 1]++
  for (let f = 0; f < count; f++) degree[f + 1] += degree[f]
  const next = new Uint32Array(pairs.length)
  const fillAt = degree.slice(0, count)
  for (let i = 0; i < pairs.length; i += 2) {
    next[fillAt[pairs[i]]++] = pairs[i + 1]
    next[fillAt[pairs[i + 1]]++] = pairs[i]
  }
  g = {count, normals, areas, ids, vertices: nv, start: degree, next}
  graphs.set(geometry, g)
  return g
}

// Each corner takes the id of the first corner at its position rounded to 1e-4 mm, ids in
// order of first appearance, through a typed hash table: creaseEdges' weld, which is several
// times faster than string keys on an AI figure's 200k faces.
export function weld(pos, verts) {
  const size = 2 ** Math.ceil(Math.log2(verts + 1))
  const mask = size - 1
  const ids = new Uint32Array(verts)
  const grid = new Int32Array(verts * 3)
  const first = new Int32Array(size).fill(-1)
  let unique = 0
  for (let i = 0; i < verts; i++) {
    const x = Math.round(pos[3 * i] * 1e4)
    const y = Math.round(pos[3 * i + 1] * 1e4)
    const z = Math.round(pos[3 * i + 2] * 1e4)
    grid[3 * i] = x
    grid[3 * i + 1] = y
    grid[3 * i + 2] = z
    for (let h = (Math.imul(x, 73856093) ^ Math.imul(y, 19349663) ^ Math.imul(z, 83492791)) & mask; ; h = (h + 1) & mask) {
      const j = first[h]
      if (j === -1) {
        first[h] = i
        ids[i] = unique++
        break
      }
      if (grid[3 * j] === x && grid[3 * j + 1] === y && grid[3 * j + 2] === z) {
        ids[i] = ids[j]
        break
      }
    }
  }
  return {ids, unique}
}

// The faces joined to `face` through shared edges whose normals are within `angle` degrees
// of its own: a bucket fill.
export function floodFill(g, face, angle) {
  const limit = Math.cos((angle * Math.PI) / 180)
  const n = g.normals
  const [nx, ny, nz] = [n[3 * face], n[3 * face + 1], n[3 * face + 2]]
  const seen = new Uint8Array(g.count)
  const out = [face]
  seen[face] = 1
  for (let i = 0; i < out.length; i++) {
    const f = out[i]
    for (let k = g.start[f]; k < g.start[f + 1]; k++) {
      const m = g.next[k]
      if (seen[m]) continue
      seen[m] = 1
      if (n[3 * m] * nx + n[3 * m + 1] * ny + n[3 * m + 2] * nz >= limit) out.push(m)
    }
  }
  return out
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"]/g, c => ({"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;"})[c])
}
