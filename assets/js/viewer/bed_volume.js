import * as THREE from "three"
import {disposeObject} from "./helpers.js"

// Live Printer Build-Volume Wireframe & Real-Time Bed-Fit Check.
// Draws a subtle printer bed footprint by default on z = 0, toggleable to a full
// 3D build-box cage for the project's active printer. Evaluates every printable
// part's world bounding box at 60 FPS against the bed volume, lighting up coral
// edge glows on overhanging axes and returning advisory status pill data.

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

const EPS = 0.05
const CORAL_LIGHT = 0xd33a3c
const CORAL_DARK = 0xf66d67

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

function fmtMm(v) {
  const n = Math.round(v * 10) / 10
  return Math.abs(n - Math.round(n)) < 0.05 ? String(Math.round(n)) : n.toFixed(1)
}

/**
 * Pure bed-fit evaluator. Checks each printable part's world bounding box against
 * the active printer build volume `[-W/2, +W/2] x [-D/2, +D/2] x [0, H]`.
 *
 * @param {Array<{id: string, name?: string, box: {min:{x,y,z}, max:{x,y,z}}}>} parts
 * @param {object} rawPrinter
 * @param {Array<object>} [allPrinters]
 * @param {{focusId?: string|null}} [options]
 */
export function evaluateBedFit(parts, rawPrinter, allPrinters = [], {focusId = null} = {}) {
  const printer = normalizePrinter(rawPrinter)
  const [bedW, bedD, bedH] = printer.bed
  const halfW = bedW / 2
  const halfD = bedD / 2
  const axes = {xMin: false, xMax: false, yMin: false, yMax: false, zMax: false}
  const offending = []

  let maxPartW = 0
  let maxPartD = 0
  let maxPartH = 0

  for (const part of parts || []) {
    const b = part?.box
    if (!b || !b.min || !b.max) continue
    const sx = b.max.x - b.min.x
    const sy = b.max.y - b.min.y
    const sz = b.max.z - b.min.z
    if (!(sx >= 0 && sy >= 0 && sz >= 0)) continue

    maxPartW = Math.max(maxPartW, sx)
    maxPartD = Math.max(maxPartD, sy)
    maxPartH = Math.max(maxPartH, sz)

    const overXMin = b.min.x < -halfW - EPS
    const overXMax = b.max.x > halfW + EPS
    const overYMin = b.min.y < -halfD - EPS
    const overYMax = b.max.y > halfD + EPS
    const overZMax = b.max.z > bedH + EPS || sz > bedH + EPS
    const oversizedX = sx > bedW + EPS
    const oversizedY = sy > bedD + EPS
    const oversizedZ = sz > bedH + EPS
    const oversized = oversizedX || oversizedY || oversizedZ

    if (overXMin || oversizedX) axes.xMin = true
    if (overXMax || oversizedX) axes.xMax = true
    if (overYMin || oversizedY) axes.yMin = true
    if (overYMax || oversizedY) axes.yMax = true
    if (overZMax || oversizedZ) axes.zMax = true

    if (overXMin || overXMax || overYMin || overYMax || overZMax || oversized) {
      const overhang = Math.max(
        overXMin ? -halfW - b.min.x : 0,
        overXMax ? b.max.x - halfW : 0,
        overYMin ? -halfD - b.min.y : 0,
        overYMax ? b.max.y - halfD : 0,
        overZMax ? Math.max(b.max.z - bedH, sz - bedH) : 0,
        oversizedX ? sx - bedW : 0,
        oversizedY ? sy - bedD : 0,
        oversizedZ ? sz - bedH : 0,
      )
      offending.push({
        id: part.id,
        name: part.name || part.id,
        size: [sx, sy, sz],
        overhang,
        oversized,
        overZ: overZMax || oversizedZ,
      })
    }
  }

  if (!offending.length) {
    return {
      exceeds: false,
      printer,
      axes,
      offending: [],
      primary: null,
      suggestedPrinter: null,
      label: null,
    }
  }

  offending.sort((a, b) => {
    if (focusId && a.id === focusId && b.id !== focusId) return -1
    if (focusId && b.id === focusId && a.id !== focusId) return 1
    if (a.oversized !== b.oversized) return a.oversized ? -1 : 1
    return b.overhang - a.overhang
  })

  const primary = offending[0]
  const normalizedAll = (allPrinters || []).map(normalizePrinter)
  const overX = axes.xMin || axes.xMax
  const overY = axes.yMin || axes.yMax
  const overZ = axes.zMax

  // Only offer switching to an alternate printer that is at least as large on every
  // axis and STRICTLY larger on every overflowing axis (never suggest a smaller printer!).
  const strictlyLarger = normalizedAll
    .filter(
      p =>
        p.id !== printer.id &&
        p.bed[0] >= bedW - EPS &&
        p.bed[1] >= bedD - EPS &&
        p.bed[2] >= bedH - EPS &&
        (!overX || p.bed[0] > bedW + EPS) &&
        (!overY || p.bed[1] > bedD + EPS) &&
        (!overZ || p.bed[2] > bedH + EPS),
    )
    .sort((a, b) => (a.bed[0] * a.bed[1] * a.bed[2]) - (b.bed[0] * b.bed[1] * b.bed[2]))

  const fitting = strictlyLarger.filter(
    p => p.bed[0] >= maxPartW - EPS && p.bed[1] >= maxPartD - EPS && p.bed[2] >= maxPartH - EPS,
  )

  const suggestedPrinter = fitting[0] || strictlyLarger[0] || null

  const [pw, pd, ph] = primary.size
  let label
  if (primary.oversized || primary.overZ) {
    const dims = primary.overZ
      ? `${fmtMm(pw)} × ${fmtMm(pd)} × ${fmtMm(ph)} mm`
      : `${fmtMm(pw)} × ${fmtMm(pd)} mm`
    label = `Exceeds ${printer.short_name} bed (${dims})`
  } else {
    label = `Outside ${printer.short_name} bed (+${fmtMm(primary.overhang)} mm)`
  }

  return {
    exceeds: true,
    printer,
    axes,
    offending,
    primary,
    suggestedPrinter,
    label,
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
    this.printers = [DEFAULT_PRINTER]
    this.expanded = false
    this.visible = true
    this.lastFit = evaluateBedFit([], this.printer, this.printers)
    this.scratchBox = new THREE.Box3()
    this.root = new THREE.Group()
    this.root.name = "printer-bed-volume"
    this.scene.add(this.root)
    this.build()
  }

  setPrinter(printer, printers = null) {
    const next = normalizePrinter(printer)
    if (Array.isArray(printers) && printers.length) this.printers = printers.map(normalizePrinter)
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
    const coral = dark ? CORAL_DARK : CORAL_LIGHT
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
    if (this.coralMat) this.coralMat.color.setHex(coral)
    if (this.coralGlowMat) this.coralGlowMat.color.setHex(coral)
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
    this.coralMat = new THREE.LineBasicMaterial({color: CORAL_LIGHT, transparent: true, opacity: 0.94, depthWrite: false})
    this.coralGlowMat = new THREE.MeshBasicMaterial({
      color: CORAL_LIGHT,
      transparent: true,
      opacity: 0.11,
      side: THREE.DoubleSide,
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

    // Coral overhang edge glows per axis (visible only when that axis overhangs!).
    const makeWallGlow = (geoW, geoH, pos, rot) => {
      const mesh = new THREE.Mesh(new THREE.PlaneGeometry(geoW, geoH), this.coralGlowMat)
      mesh.position.set(...pos)
      mesh.rotation.set(...rot)
      mesh.renderOrder = 4
      mesh.raycast = () => {}
      return mesh
    }
    const stripH = Math.min(18, h * 0.12)

    const xMinGroup = new THREE.Group()
    xMinGroup.add(
      lineSegments([-hw, -hd, z0 + 0.04, -hw, hd, z0 + 0.04, -hw, -hd, z0, -hw, -hd, h, -hw, hd, z0, -hw, hd, h], this.coralMat, 5),
      makeWallGlow(d, stripH, [-hw, 0, stripH / 2], [Math.PI / 2, Math.PI / 2, 0]),
    )
    const xMaxGroup = new THREE.Group()
    xMaxGroup.add(
      lineSegments([hw, -hd, z0 + 0.04, hw, hd, z0 + 0.04, hw, -hd, z0, hw, -hd, h, hw, hd, z0, hw, hd, h], this.coralMat, 5),
      makeWallGlow(d, stripH, [hw, 0, stripH / 2], [Math.PI / 2, Math.PI / 2, 0]),
    )
    const yMinGroup = new THREE.Group()
    yMinGroup.add(
      lineSegments([-hw, -hd, z0 + 0.04, hw, -hd, z0 + 0.04, -hw, -hd, z0, -hw, -hd, h, hw, -hd, z0, hw, -hd, h], this.coralMat, 5),
      makeWallGlow(w, stripH, [0, -hd, stripH / 2], [Math.PI / 2, 0, 0]),
    )
    const yMaxGroup = new THREE.Group()
    yMaxGroup.add(
      lineSegments([-hw, hd, z0 + 0.04, hw, hd, z0 + 0.04, -hw, hd, z0, -hw, hd, h, hw, hd, z0, hw, hd, h], this.coralMat, 5),
      makeWallGlow(w, stripH, [0, hd, stripH / 2], [Math.PI / 2, 0, 0]),
    )
    const zMaxGroup = new THREE.Group()
    zMaxGroup.add(
      lineSegments([
        -hw, -hd, h,  hw, -hd, h,
         hw, -hd, h,  hw,  hd, h,
         hw,  hd, h, -hw,  hd, h,
        -hw,  hd, h, -hw, -hd, h,
      ], this.coralMat, 5),
      makeWallGlow(w, d, [0, 0, h], [0, 0, 0]),
    )

    this.axisGlows = {
      xMin: xMinGroup,
      xMax: xMaxGroup,
      yMin: yMinGroup,
      yMax: yMaxGroup,
      zMax: zMaxGroup,
    }

    this.root.add(this.baseLines, this.frontLines, this.cageLines, xMinGroup, xMaxGroup, yMinGroup, yMaxGroup, zMaxGroup)
    this.applyTheme()
    this.syncVisibility()
  }

  syncVisibility() {
    this.root.visible = this.visible
    if (this.cageLines) this.cageLines.visible = this.expanded
    const axes = this.lastFit?.axes || {}
    for (const [key, group] of Object.entries(this.axisGlows || {})) {
      group.visible = !!axes[key]
    }
    this.applyTheme()
  }

  evaluate(objects, {focusId = null} = {}) {
    const parts = []
    if (objects) {
      for (const e of objects.list()) {
        if (e.row.role !== "part" || e.row.laser || !e.group.visible || !e.box || e.box.isEmpty()) continue
        const box = e.box.clone().applyMatrix4(e.base)
        parts.push({id: e.id, name: e.row.name || e.id, box})
      }
    }
    this.lastFit = evaluateBedFit(parts, this.printer, this.printers, {focusId})
    this.syncVisibility()
    return this.lastFit
  }

  dispose() {
    this.scene.remove(this.root)
    disposeObject(this.root)
  }
}
