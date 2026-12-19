import * as THREE from "three"
import {creaseEdges} from "../js/viewer/helpers.js"
import {ModelViewer} from "../js/viewer/index.js"
import {AreaSwitcher} from "../js/area_switcher.js"
import * as parts from "../js/viewer/parts.js"
import {faceGraph} from "../js/viewer/selection.js"
import {meshStore} from "../js/viewer/mesh_store.js"

// The harness bundles page code alongside Studio, so its worker has a separate entry.
meshStore.worker = async () => new Worker(new URL("./mesh_worker.js", import.meta.url), {type: "module"})

// Minimal LiveView hook shim: this.el, this.handleEvent, this.pushEvent (recorded in
// `pushes`), and push() to fake server events.
const el = document.getElementById("viewer")
const handlers = {}
const pushes = []
const hook = Object.assign(Object.create(ModelViewer), {
  el,
  liveSocket: {isConnected: () => true, main: {isConnected: () => true}},
  handleEvent: (name, fn) => (handlers[name] = fn),
  pushEvent: (event, payload) => {
    pushes.push({event, payload})
    return new Promise(resolve => setTimeout(() => resolve({}), 150))
  },
})
hook.mounted()

// Playwright can only tap in WebKit, so drags, pinches and two-finger pans are touch
// pointers dispatched where the fingers would be, each to the element it went down on
// (touches are implicitly captured). Capturing a made-up pointer id throws, so capture
// calls for these ids are ignored.
const fake = new Set()
for (const name of ["setPointerCapture", "releasePointerCapture"]) {
  const original = Element.prototype[name]
  Element.prototype[name] = function (id) {
    if (!fake.has(id)) return original.call(this, id)
  }
}

let nextId = 100
const frame = () => new Promise(resolve => requestAnimationFrame(() => resolve()))
const lerp = (a, b, k) => [a[0] + (b[0] - a[0]) * k, a[1] + (b[1] - a[1]) * k]

function fire(target, type, finger, [x, y]) {
  const up = type === "pointerup" || type === "pointercancel"
  target.dispatchEvent(
    new PointerEvent(type, {
      bubbles: true,
      cancelable: true,
      composed: true,
      pointerId: finger.id,
      pointerType: "touch",
      isPrimary: finger.primary,
      clientX: x,
      clientY: y,
      screenX: x,
      screenY: y,
      button: type === "pointermove" ? -1 : 0,
      buttons: up ? 0 : 1,
      width: 20,
      height: 20,
      pressure: up ? 0 : 0.5,
    }),
  )
}

// One finger for scripted sequences: down at (x, y) now, then move(x, y) and up(x, y)
// (or cancel) whenever the script says.
function finger(x, y) {
  const f = {id: nextId++, primary: fake.size === 0, target: document.elementFromPoint(x, y)}
  fake.add(f.id)
  fire(f.target, "pointerdown", f, [x, y])
  const end = type => (x, y) => {
    fire(f.target, type, f, [x, y])
    fake.delete(f.id)
  }
  return {target: f.target, move: (x, y) => fire(f.target, "pointermove", f, [x, y]), up: end("pointerup"), cancel: end("pointercancel")}
}

// tracks: one [[x0, y0], [x1, y1]] per finger. Fingers go down in order, move together
// over `steps` frames and lift in order; `cancel` ends them with pointercancel instead.
async function gesture(tracks, {steps = 12, cancel = false} = {}) {
  const fingers = tracks.map(([from, to]) => ({from, to, f: finger(...from)}))
  await frame()
  for (let s = 1; s <= steps; s++) {
    for (const {from, to, f} of fingers) f.move(...lerp(from, to, s / steps))
    await frame()
  }
  for (const {to, f} of fingers) (cancel ? f.cancel : f.up)(...to)
  await frame()
  return fingers.map(({f}) => f.target)
}

// Where a finger grabs each gizmo handle: asks the gizmo, as a touch pointerdown does,
// which handle each pixel of a window around it would grab, and paints the answers over
// the view (paint = false skips that). For each handle it returns the hit area in px²,
// its deepest pixel `at` (a safe place to press) and `depth`, how far that pixel is from
// the handle's edge: half the handle's thickness.
const HIT_COLORS = {X: "#ef4444", Y: "#22c55e", Z: "#3b82f6", E: "#eab308", XYZE: "#a855f7", XYZ: "#a855f7", XY: "#f472b6", YZ: "#f472b6", XZ: "#f472b6"}
function hitMap(step = 2, paint = true, half = 160) {
  const v = hook.viewer
  const t = v.transform
  const rect = v.renderer.domElement.getBoundingClientRect()
  v.renderFrame()
  const centre = t.object.getWorldPosition(new THREE.Vector3()).project(v.camera)
  const x0 = Math.max(0, ((centre.x + 1) / 2) * rect.width - half)
  const y0 = Math.max(0, ((1 - centre.y) / 2) * rect.height - half)
  const cols = Math.ceil(Math.min(rect.width - x0, 2 * half) / step)
  const rows = Math.ceil(Math.min(rect.height - y0, 2 * half) / step)
  const grid = new Array(cols * rows).fill(null)
  const type = v.pointerType
  v.pointerType = "touch"
  for (let r = 0; r < rows; r++) {
    for (let c = 0; c < cols; c++) {
      t.pointerHover({x: ((x0 + c * step) / rect.width) * 2 - 1, y: -((y0 + r * step) / rect.height) * 2 + 1, button: 0})
      grid[r * cols + c] = t.axis
    }
  }
  v.pointerType = type
  t.axis = null
  const run = (r, c, dr, dc, axis) => {
    let n = 0
    while (grid[(r + dr * (n + 1)) * cols + c + dc * (n + 1)] === axis && c + dc * (n + 1) >= 0 && c + dc * (n + 1) < cols) n++
    return n
  }
  const hits = {}
  for (let r = 0; r < rows; r++) {
    for (let c = 0; c < cols; c++) {
      const axis = grid[r * cols + c]
      if (!axis) continue
      const h = (hits[axis] ||= {area: 0, depth: -1, at: null})
      h.area += step * step
      const depth = Math.min(run(r, c, -1, 0, axis), run(r, c, 1, 0, axis), run(r, c, 0, -1, axis), run(r, c, 0, 1, axis))
      if (depth > h.depth) Object.assign(h, {depth, at: [Math.round(rect.left + x0 + c * step), Math.round(rect.top + y0 + r * step)]})
    }
  }
  for (const h of Object.values(hits)) h.depth *= step

  const overlay = document.getElementById("hitmap") || document.body.appendChild(Object.assign(document.createElement("canvas"), {id: "hitmap"}))
  Object.assign(overlay.style, {position: "fixed", left: `${rect.left}px`, top: `${rect.top}px`, width: `${rect.width}px`, height: `${rect.height}px`, pointerEvents: "none", zIndex: 99})
  overlay.hidden = !paint
  overlay.width = rect.width
  overlay.height = rect.height
  const ctx = overlay.getContext("2d")
  ctx.globalAlpha = 0.45
  grid.forEach((axis, i) => {
    if (!axis || !paint) return
    ctx.fillStyle = HIT_COLORS[axis] || "#000"
    ctx.fillRect(x0 + (i % cols) * step, y0 + Math.floor(i / cols) * step, step, step)
  })
  return hits
}

// Frames drawn while `run` goes, and what each cost: renderFrame plus a 1-pixel read,
// which waits for the GPU. An idle view should draw nothing.
async function measure(run) {
  const v = hook.viewer
  const gl = v.renderer.getContext()
  const pixel = new Uint8Array(4)
  const costs = []
  const renderFrame = v.renderFrame
  v.renderFrame = function () {
    const start = performance.now()
    renderFrame.call(this)
    gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pixel)
    costs.push(performance.now() - start)
  }
  const start = performance.now()
  try {
    await run()
  } finally {
    delete v.renderFrame
  }
  costs.sort((a, b) => a - b)
  const at = p => (costs.length ? +costs[Math.min(costs.length - 1, Math.floor(p * costs.length))].toFixed(1) : null)
  return {frames: costs.length, ms: Math.round(performance.now() - start), p50: at(0.5), p95: at(0.95), max: at(1)}
}

window.viewerTest = {
  AreaSwitcher,
  hook,
  pushes,
  push: (name, payload) => handlers[name](payload),
  viewer: () => hook.viewer,
  destroy: () => hook.destroyed(),
  finger,
  gesture,
  frame,
  hitMap,
  measure,
  sleep: ms => new Promise(resolve => setTimeout(resolve, ms)),
  THREE,
  faceGraph,
  creaseEdges,
  parts,
}
