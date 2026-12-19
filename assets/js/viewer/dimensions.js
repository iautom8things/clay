import * as THREE from "three"

// Live 3D Bounding Box & Ruler Dimension Overlay.
// Draws subtle Kiln CAD edge-dimension callouts (W × D × H mm) along the
// selected object's world bounding box, updating live at 60 FPS during drags.

const EDGE_INDICES = [
  // Bottom loop (min.z)
  [0, 1], [1, 3], [3, 2], [2, 0],
  // Top loop (max.z)
  [4, 5], [5, 7], [7, 6], [6, 4],
  // Verticals
  [0, 4], [1, 5], [2, 6], [3, 7],
]

const AXIS_LABELS = {
  x: {short: "W", title: "Width (X)"},
  y: {short: "D", title: "Depth (Y)"},
  z: {short: "H", title: "Height (Z)"},
}

// Pure calculation exported for unit tests: computes the 3 camera-facing outer
// measurement edges (W along X, D along Y, H along Z) and size in mm.
export function dimensionEdges(box, cameraPos) {
  if (!box || box.isEmpty()) return null
  const {min, max} = box
  const size = {
    x: Math.max(0, max.x - min.x),
    y: Math.max(0, max.y - min.y),
    z: Math.max(0, max.z - min.z),
  }
  const cx = (min.x + max.x) / 2
  const cy = (min.y + max.y) / 2
  const nearX = cameraPos.x >= cx ? max.x : min.x
  const farX = cameraPos.x >= cx ? min.x : max.x
  const nearY = cameraPos.y >= cy ? max.y : min.y
  const signX = nearX === max.x ? 1 : -1
  const signY = nearY === max.y ? 1 : -1

  // Place W along camera-nearest bottom X edge, D along camera-nearest bottom Y edge,
  // and H along the opposite front-side vertical edge so all three stay uncluttered.
  const rulers = [
    {
      axis: "x",
      label: AXIS_LABELS.x.short,
      title: AXIS_LABELS.x.title,
      mm: size.x,
      a: new THREE.Vector3(min.x, nearY, min.z),
      b: new THREE.Vector3(max.x, nearY, min.z),
      mid: new THREE.Vector3(cx, nearY, min.z),
      outDir: new THREE.Vector3(0, signY, -0.35).normalize(),
    },
    {
      axis: "y",
      label: AXIS_LABELS.y.short,
      title: AXIS_LABELS.y.title,
      mm: size.y,
      a: new THREE.Vector3(nearX, min.y, min.z),
      b: new THREE.Vector3(nearX, max.y, min.z),
      mid: new THREE.Vector3(nearX, cy, min.z),
      outDir: new THREE.Vector3(signX, 0, -0.35).normalize(),
    },
    {
      axis: "z",
      label: AXIS_LABELS.z.short,
      title: AXIS_LABELS.z.title,
      mm: size.z,
      a: new THREE.Vector3(farX, nearY, min.z),
      b: new THREE.Vector3(farX, nearY, max.z),
      mid: new THREE.Vector3(farX, nearY, (min.z + max.z) / 2),
      outDir: new THREE.Vector3(-signX, signY * 0.5, 0).normalize(),
    },
  ]

  return {size, rulers}
}

export function formatMm(mm) {
  if (!Number.isFinite(mm)) return "0 mm"
  const rounded = Math.round(mm * 10) / 10
  return Number.isInteger(rounded) ? `${rounded} mm` : `${rounded.toFixed(1)} mm`
}

export class DimensionOverlay {
  constructor(scene, root, h) {
    this.scene = scene
    this.root = root
    this.visible = false

    // 12 bounding-box edges = 24 vertices
    this.boxPositions = new Float32Array(24 * 3)
    const boxGeo = new THREE.BufferGeometry()
    boxGeo.setAttribute("position", new THREE.BufferAttribute(this.boxPositions, 3))
    this.boxMaterial = new THREE.LineBasicMaterial({
      color: 0x0c69ce,
      transparent: true,
      opacity: 0.34,
      depthWrite: false,
    })
    this.boxLines = new THREE.LineSegments(boxGeo, this.boxMaterial)
    this.boxLines.renderOrder = 95000
    this.boxLines.raycast = () => {}

    // 3 emphasized axis ruler lines (each has 1 main segment + 2 small end ticks = 6 verts)
    this.rulerLines = {}
    this.group = new THREE.Group()
    this.group.visible = false
    this.group.add(this.boxLines)

    for (const [axis, hex] of [["x", 0xc7353b], ["y", 0x21783e], ["z", 0x0a60be]]) {
      const positions = new Float32Array(6 * 3)
      const geo = new THREE.BufferGeometry()
      geo.setAttribute("position", new THREE.BufferAttribute(positions, 3))
      const mat = new THREE.LineBasicMaterial({
        color: hex,
        transparent: true,
        opacity: 0.78,
        depthWrite: false,
      })
      const line = new THREE.LineSegments(geo, mat)
      line.renderOrder = 95001
      line.raycast = () => {}
      this.group.add(line)
      this.rulerLines[axis] = {positions, geo, mat, line}
    }
    scene.add(this.group)

    // Screen-space Kiln dimension pills
    this.layer = h("div", {class: "cv-dims", "aria-hidden": "true"})
    this.pills = {}
    for (const axis of ["x", "y", "z"]) {
      const pill = h("div", {class: "cv-dim-pill", "data-axis": axis, hidden: ""}, [
        h("i", {class: "cv-dim-dot"}),
        h("span", {class: "cv-dim-axis", text: AXIS_LABELS[axis].short}),
        h("span", {class: "cv-dim-val"}),
      ])
      this.layer.append(pill)
      this.pills[axis] = pill
    }
    root.append(this.layer)
    this.syncTheme()
  }

  syncTheme() {
    const css = getComputedStyle(document.documentElement)
    const color = (token, fallback) => css.getPropertyValue(token).trim() || fallback
    this.boxMaterial.color.set(color("--k-tint", "#0c69ce"))
    this.rulerLines.x.mat.color.set(color("--k-axis-x", "#c7353b"))
    this.rulerLines.y.mat.color.set(color("--k-axis-y", "#21783e"))
    this.rulerLines.z.mat.color.set(color("--k-axis-z", "#0a60be"))
  }

  hide() {
    if (!this.visible) return
    this.visible = false
    this.group.visible = false
    for (const pill of Object.values(this.pills)) pill.hidden = true
  }

  // Updates 3D geometry + screen-space callout positions in one pass.
  update(box, camera, w, h, enabled) {
    if (!enabled || !box || box.isEmpty() || !(w > 0 && h > 0)) {
      this.hide()
      return
    }
    const data = dimensionEdges(box, camera.position)
    if (!data) {
      this.hide()
      return
    }
    this.visible = true
    this.group.visible = true

    // Populate the 8 corners and 12 wireframe edges in-place.
    const {min, max} = box
    const corners = [
      [min.x, min.y, min.z],
      [max.x, min.y, min.z],
      [min.x, max.y, min.z],
      [max.x, max.y, min.z],
      [min.x, min.y, max.z],
      [max.x, min.y, max.z],
      [min.x, max.y, max.z],
      [max.x, max.y, max.z],
    ]
    const bp = this.boxPositions
    let o = 0
    for (const [i, j] of EDGE_INDICES) {
      const a = corners[i], b = corners[j]
      bp[o++] = a[0]; bp[o++] = a[1]; bp[o++] = a[2]
      bp[o++] = b[0]; bp[o++] = b[1]; bp[o++] = b[2]
    }
    this.boxLines.geometry.attributes.position.needsUpdate = true
    this.boxLines.geometry.computeBoundingSphere()

    const span = Math.max(1, box.getSize(new THREE.Vector3()).length())
    const offset = Math.max(1.2, Math.min(8, span * 0.045))
    const tick = offset * 0.55

    const proj = v => {
      const p = v.clone().project(camera)
      return {x: ((p.x + 1) / 2) * w, y: ((1 - p.y) / 2) * h, z: p.z}
    }

    for (const ruler of data.rulers) {
      const entry = this.rulerLines[ruler.axis]
      const pill = this.pills[ruler.axis]
      const out = ruler.outDir

      const a = ruler.a.clone().addScaledVector(out, offset)
      const b = ruler.b.clone().addScaledVector(out, offset)
      const tA0 = ruler.a.clone().addScaledVector(out, offset - tick)
      const tA1 = ruler.a.clone().addScaledVector(out, offset + tick)
      const tB0 = ruler.b.clone().addScaledVector(out, offset - tick)
      const tB1 = ruler.b.clone().addScaledVector(out, offset + tick)

      const arr = entry.positions
      arr[0] = a.x; arr[1] = a.y; arr[2] = a.z
      arr[3] = b.x; arr[4] = b.y; arr[5] = b.z
      arr[6] = tA0.x; arr[7] = tA0.y; arr[8] = tA0.z
      arr[9] = tA1.x; arr[10] = tA1.y; arr[11] = tA1.z
      arr[12] = tB0.x; arr[13] = tB0.y; arr[14] = tB0.z
      arr[15] = tB1.x; arr[16] = tB1.y; arr[17] = tB1.z
      entry.geo.attributes.position.needsUpdate = true
      entry.geo.computeBoundingSphere()
      entry.line.visible = ruler.mm > 0.05

      const pa = proj(a)
      const pb = proj(b)
      const screenLen = Math.hypot(pb.x - pa.x, pb.y - pa.y)
      const pm = proj(ruler.mid.clone().addScaledVector(out, offset + tick * 0.8))

      if (ruler.mm <= 0.05 || screenLen < 42 || pm.z > 1 || pm.x < 12 || pm.x > w - 12 || pm.y < 12 || pm.y > h - 12) {
        pill.hidden = true
      } else {
        pill.hidden = false
        const val = formatMm(ruler.mm)
        const valEl = pill.lastChild
        if (valEl.textContent !== val) valEl.textContent = val
        pill.title = `${ruler.title}: ${val}`
        pill.style.transform = `translate(${Math.round(pm.x)}px, ${Math.round(pm.y)}px) translate(-50%, -50%)`
      }
    }
  }

  dispose() {
    this.scene.remove(this.group)
    this.boxLines.geometry.dispose()
    this.boxMaterial.dispose()
    for (const entry of Object.values(this.rulerLines)) {
      entry.geo.dispose()
      entry.mat.dispose()
    }
    this.layer.remove()
  }
}
