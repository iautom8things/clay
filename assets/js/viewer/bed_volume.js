import * as THREE from "three"
import {disposeObject} from "./helpers.js"

// The printer's build volume: a subtle bed footprint on z = 0, toggleable to the full
// 3D build-box cage of the project's active printer. A reference only. Designing never
// warns about the bed: a design laid out for assembly isn't a print layout, and Print
// mode packs the parts onto plates and says when one is too big.

export const DEFAULT_PRINTER = {
  id: "x1c",
  title: "Bambu Lab X1C",
  short_name: "X1C",
  bed: [256, 256, 250],
  usable: [244, 244, 250],
}

export const POPULAR_FILAMENTS = [
  {name: "Jade White", line: "PLA Basic", color: "#ffffff"},
  {name: "Charcoal", line: "PLA Basic", color: "#000000"},
  {name: "Ash Gray", line: "PLA Matte", color: "#9b9ea0"},
  {name: "Bambu Orange", line: "PLA Basic", color: "#ff6a13"},
  {name: "Red", line: "PLA Basic", color: "#c12e1f"},
  {name: "Sunflower Yellow", line: "PLA Basic", color: "#fec600"},
  {name: "Bambu Green", line: "PLA Basic", color: "#00ae42"},
  {name: "Cobalt Blue", line: "PLA Basic", color: "#0056b8"},
  {name: "Purple", line: "PLA Basic", color: "#5e43b7"},
  {name: "Beige", line: "PLA Basic", color: "#f7e6de"},
]

export function normalizePrinter(raw) {
  if (!raw || typeof raw !== "object") return DEFAULT_PRINTER
  const bed = Array.isArray(raw.bed) && raw.bed.length === 3 && raw.bed.every(n => Number.isFinite(Number(n)) && Number(n) > 0)
    ? raw.bed.map(Number)
    : DEFAULT_PRINTER.bed
  const usable = Array.isArray(raw.usable) && raw.usable.length === 3 && raw.usable.every(n => Number.isFinite(Number(n)) && Number(n) > 0)
    ? raw.usable.map(Number)
    : bed
  const title = typeof raw.title === "string" && raw.title.trim() ? raw.title.trim() : DEFAULT_PRINTER.title
  const short_name = typeof raw.short_name === "string" && raw.short_name.trim()
    ? raw.short_name.trim()
    : title.replace(/^Bambu Lab\s+/i, "")
  return {
    id: typeof raw.id === "string" && raw.id ? raw.id : DEFAULT_PRINTER.id,
    title,
    short_name,
    bed,
    usable,
  }
}

function lineSegments(points, material, renderOrder = 2) {
  const geo = new THREE.BufferGeometry()
  geo.setAttribute("position", new THREE.Float32BufferAttribute(points, 3))
  const lines = new THREE.LineSegments(geo, material)
  lines.renderOrder = renderOrder
  lines.raycast = () => {}
  return lines
}

function dashedSegments(points, material, renderOrder = 2) {
  const geo = new THREE.BufferGeometry()
  geo.setAttribute("position", new THREE.Float32BufferAttribute(points, 3))
  const pos = geo.attributes.position
  const dist = new Float32Array(pos.count)
  const a = new THREE.Vector3(), b = new THREE.Vector3()
  for (let i = 0; i + 1 < pos.count; i += 2) {
    a.fromBufferAttribute(pos, i)
    b.fromBufferAttribute(pos, i + 1)
    dist[i] = 0
    dist[i + 1] = a.distanceTo(b)
  }
  geo.setAttribute("lineDistance", new THREE.BufferAttribute(dist, 1))
  const lines = new THREE.LineSegments(geo, material)
  lines.renderOrder = renderOrder
  lines.raycast = () => {}
  return lines
}

export class BedVolumeOverlay {
  constructor(scene, theme) {
    this.scene = scene
    this.theme = theme
    this.printer = DEFAULT_PRINTER
    this.expanded = false
    this.visible = true
    this.root = new THREE.Group()
    this.root.name = "printer-bed-volume"
    this.scene.add(this.root)
    this.build()
  }

  setPrinter(printer) {
    const next = normalizePrinter(printer)
    const sameDims =
      this.printer.bed[0] === next.bed[0] &&
      this.printer.bed[1] === next.bed[1] &&
      this.printer.bed[2] === next.bed[2]
    this.printer = next
    if (!sameDims) this.build()
  }

  setExpanded(on) {
    this.expanded = !!on
    this.syncVisibility()
  }

  setVisible(on) {
    this.visible = !!on
    this.root.visible = this.visible
  }

  setTheme(theme) {
    this.theme = theme
    this.applyTheme()
  }

  applyTheme() {
    const dark = !!this.theme?.dark
    const baseColor = dark ? 0x6b7c8e : 0x7a8a98
    const cageColor = dark ? 0x5d7288 : 0x738596
    const frontColor = this.theme?.tint ? this.theme.tint.clone() : new THREE.Color(dark ? 0x51a2f8 : 0x0c69ce)
    if (this.baseMat) {
      this.baseMat.color.setHex(baseColor)
      this.baseMat.opacity = this.expanded ? (dark ? 0.55 : 0.5) : (dark ? 0.34 : 0.32)
    }
    if (this.frontMat) {
      this.frontMat.color.copy(frontColor)
      this.frontMat.opacity = this.expanded ? 0.72 : 0.45
    }
    if (this.cageMat) {
      this.cageMat.color.setHex(cageColor)
      this.cageMat.opacity = dark ? 0.42 : 0.38
    }
  }

  build() {
    while (this.root.children.length) {
      const child = this.root.children[0]
      this.root.remove(child)
      disposeObject(child)
    }

    const [w, d, h] = this.printer.bed
    const hw = w / 2
    const hd = d / 2
    const z0 = 0.02

    this.baseMat = new THREE.LineBasicMaterial({color: 0x7a8a98, transparent: true, opacity: 0.34, depthWrite: false})
    this.frontMat = new THREE.LineBasicMaterial({color: 0x0c69ce, transparent: true, opacity: 0.45, depthWrite: false})
    this.cageMat = new THREE.LineDashedMaterial({
      color: 0x738596,
      dashSize: 5,
      gapSize: 4,
      transparent: true,
      opacity: 0.4,
      depthWrite: false,
    })

    // Subtle base perimeter on z = 0 + crisp corner ticks.
    const tick = Math.min(12, w * 0.08, d * 0.08)
    const basePts = [
      // Perimeter rectangle
      -hw, -hd, z0,  hw, -hd, z0,
       hw, -hd, z0,  hw,  hd, z0,
       hw,  hd, z0, -hw,  hd, z0,
      -hw,  hd, z0, -hw, -hd, z0,
      // Subtle center crosshair ticks on the bed
      -6, 0, z0, 6, 0, z0,
      0, -6, z0, 0, 6, z0,
    ]
    this.baseLines = lineSegments(basePts, this.baseMat, 1)

    // Front-edge indicator chevron at y = -hd (Bambu front of bed).
    const notchW = Math.min(14, w * 0.08)
    const frontPts = [
      -notchW, -hd, z0 + 0.01,  notchW, -hd, z0 + 0.01,
      -notchW * 0.5, -hd - 3.5, z0 + 0.01,  0, -hd - 0.8, z0 + 0.01,
       notchW * 0.5, -hd - 3.5, z0 + 0.01,  0, -hd - 0.8, z0 + 0.01,
      // Subtle corner L-brackets
      -hw, -hd, z0 + 0.01, -hw + tick, -hd, z0 + 0.01,
      -hw, -hd, z0 + 0.01, -hw, -hd + tick, z0 + 0.01,
       hw, -hd, z0 + 0.01,  hw - tick, -hd, z0 + 0.01,
       hw, -hd, z0 + 0.01,  hw, -hd + tick, z0 + 0.01,
    ]
    this.frontLines = lineSegments(frontPts, this.frontMat, 2)

    // Full 3D build-box cage: 4 vertical pillars + top perimeter at z = h.
    const cagePts = [
      // Vertical posts
      -hw, -hd, z0, -hw, -hd, h,
       hw, -hd, z0,  hw, -hd, h,
       hw,  hd, z0,  hw,  hd, h,
      -hw,  hd, z0, -hw,  hd, h,
      // Top rectangle
      -hw, -hd, h,  hw, -hd, h,
       hw, -hd, h,  hw,  hd, h,
       hw,  hd, h, -hw,  hd, h,
      -hw,  hd, h, -hw, -hd, h,
    ]
    this.cageLines = dashedSegments(cagePts, this.cageMat, 1)

    this.root.add(this.baseLines, this.frontLines, this.cageLines)
    this.applyTheme()
    this.syncVisibility()
  }

  syncVisibility() {
    this.root.visible = this.visible
    if (this.cageLines) this.cageLines.visible = this.expanded
    this.applyTheme()
  }

  dispose() {
    this.scene.remove(this.root)
    disposeObject(this.root)
  }
}
