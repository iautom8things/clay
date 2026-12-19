import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "../node_modules/three/build/three.module.js"
import {BedVolumeOverlay, evaluateBedFit, POPULAR_FILAMENTS} from "../js/viewer/bed_volume.js"
import {SceneObjects} from "../js/viewer/objects.js"

const X1C = {id: "x1c", title: "Bambu Lab X1C", short_name: "X1C", bed: [256, 256, 250], usable: [244, 244, 250]}
const A1M = {id: "a1mini", title: "Bambu Lab A1 mini", short_name: "A1 mini", bed: [180, 180, 180], usable: [168, 168, 180]}
const H2D = {id: "h2d", title: "Bambu Lab H2D", short_name: "H2D", bed: [350, 320, 325], usable: [338, 308, 325]}

const box = (x0, y0, z0, x1, y1, z1) => ({min: {x: x0, y: y0, z: z0}, max: {x: x1, y: y1, z: z1}})

test("evaluateBedFit reports clean fit inside active printer bed", () => {
  const parts = [{id: "base", name: "Base", box: box(-40, -30, 0, 40, 30, 25)}]
  const fit = evaluateBedFit(parts, A1M, [A1M, X1C])
  assert.equal(fit.exceeds, false)
  assert.equal(fit.label, null)
  assert.deepEqual(fit.axes, {xMin: false, xMax: false, yMin: false, yMax: false, zMax: false})
  assert.equal(fit.suggestedPrinter, null)
})

test("evaluateBedFit detects oversized part against A1 mini bed and suggests X1C", () => {
  const parts = [{id: "tray", name: "Tray", box: box(-96, -90, 0, 96, 90, 40)}]
  const fit = evaluateBedFit(parts, A1M, [A1M, X1C, H2D])
  assert.equal(fit.exceeds, true)
  assert.equal(fit.label, "Exceeds A1 mini bed (192 × 180 mm)")
  assert.equal(fit.axes.xMin, true)
  assert.equal(fit.axes.xMax, true)
  assert.equal(fit.axes.yMin, false)
  assert.equal(fit.axes.yMax, false)
  assert.equal(fit.axes.zMax, false)
  assert.equal(fit.suggestedPrinter.id, "x1c")
})

test("evaluateBedFit flags only the overhanging axis when a small part moves off the bed edge", () => {
  const parts = [{id: "clip", name: "Clip", box: box(70, -10, 0, 110, 10, 15)}]
  const fit = evaluateBedFit(parts, A1M, [A1M, X1C])
  assert.equal(fit.exceeds, true)
  assert.equal(fit.axes.xMax, true)
  assert.equal(fit.axes.xMin, false)
  assert.equal(fit.axes.yMin, false)
  assert.equal(fit.axes.yMax, false)
  assert.equal(fit.axes.zMax, false)
  assert.equal(fit.label, "Outside A1 mini bed (+20 mm)")
})

test("evaluateBedFit detects Z height overhang and reads custom printer bed dims (e.g. H2D)", () => {
  const tall = [{id: "tower", name: "Tower", box: box(-25, -25, 0, 25, 25, 210)}]
  const onA1m = evaluateBedFit(tall, A1M, [A1M, X1C, H2D])
  assert.equal(onA1m.exceeds, true)
  assert.equal(onA1m.axes.zMax, true)
  assert.equal(onA1m.label, "Exceeds A1 mini bed (50 × 50 × 210 mm)")
  assert.equal(onA1m.suggestedPrinter.id, "x1c")

  const huge = [{id: "chassis", name: "Chassis", box: box(-150, -140, 0, 150, 140, 260)}]
  const onX1c = evaluateBedFit(huge, X1C, [A1M, X1C, H2D])
  assert.equal(onX1c.exceeds, true)
  assert.equal(onX1c.suggestedPrinter.id, "h2d")

  const onH2d = evaluateBedFit(huge, H2D, [A1M, X1C, H2D])
  assert.equal(onH2d.exceeds, false)
})

test("BedVolumeOverlay defaults subtle on grid, toggles full 3D cage, and lights coral overhang glows at 60 FPS", async () => {
  const scene = new THREE.Scene()
  const plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9)
  const objects = new SceneObjects(scene, plane)
  const overlay = new BedVolumeOverlay(scene, {dark: false, tint: new THREE.Color("#0c69ce")})
  overlay.setPrinter(A1M, [A1M, X1C])

  // Defaults subtle on bed grid (3D cage off).
  assert.equal(overlay.expanded, false)
  assert.equal(overlay.baseLines.visible, true)
  assert.equal(overlay.cageLines.visible, false)

  // Toggling Printer bed volume shows the full 3D build-box cage.
  overlay.setExpanded(true)
  assert.equal(overlay.cageLines.visible, true)

  const rows = [
    {
      kind: "object",
      id: "box",
      name: "Box",
      role: "part",
      visible: true,
      color: "#61a6a6",
      source: {type: "primitive", shape: "box", size: [40, 40, 20]},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
  ]
  await objects.apply(rows)

  // Centered 40mm box fits A1 mini cleanly: zero coral glows.
  let fit = overlay.evaluate(objects)
  assert.equal(fit.exceeds, false)
  assert.equal(overlay.axisGlows.xMax.visible, false)

  // Dragging to x = +85 pushes box to [65, 105], overhanging +X (90) by 15 mm.
  const entry = objects.get("box")
  entry.base.makeTranslation(85, 0, 0)
  fit = overlay.evaluate(objects, {focusId: "box"})
  assert.equal(fit.exceeds, true)
  assert.equal(overlay.axisGlows.xMax.visible, true)
  assert.equal(overlay.axisGlows.xMin.visible, false)

  // Switching active printer to X1C (256mm -> ±128mm) clears the overhang immediately.
  overlay.setPrinter(X1C, [A1M, X1C])
  fit = overlay.evaluate(objects, {focusId: "box"})
  assert.equal(fit.exceeds, false)
  assert.equal(overlay.axisGlows.xMax.visible, false)

  overlay.dispose()
  objects.dispose()
})

test("POPULAR_FILAMENTS and SceneObjects.patchStyle repaint a selected part in <16ms without rebuilding geometry", async () => {
  assert.ok(POPULAR_FILAMENTS.length >= 8)
  for (const f of POPULAR_FILAMENTS) {
    assert.match(f.color, /^#[0-9a-f]{6}$/)
    assert.ok(f.name && f.line)
  }

  const scene = new THREE.Scene()
  const plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9)
  const objects = new SceneObjects(scene, plane)
  await objects.apply([
    {
      kind: "object",
      id: "lid",
      name: "Lid",
      role: "part",
      visible: true,
      color: "#61a6a6",
      source: {type: "primitive", shape: "box", size: [60, 40, 12]},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
  ])

  const entry = objects.get("lid")
  const meshBefore = entry.meshes[0]
  const geoBefore = meshBefore.geometry

  const t0 = performance.now()
  const ok = objects.patchStyle("lid", {color: "#ff6a13"})
  const dt = performance.now() - t0

  assert.equal(ok, true)
  assert.ok(dt < 16, `expected <16ms repaint, got ${dt.toFixed(2)}ms`)
  assert.equal(entry.meshes[0], meshBefore)
  assert.equal(entry.meshes[0].geometry, geoBefore)
  assert.equal(entry.meshes[0].material.color.getHexString(), "ff6a13")
  assert.equal(entry.row.color, "#ff6a13")

  objects.dispose()
})

test("evaluateBedFit never suggests a smaller printer on overflow and only suggests strictly larger beds", () => {
  // Small parts placed side-by-side overhanging X1C (+27 mm on +X):
  // A1 mini is smaller (180 mm) and must NEVER be suggested!
  const parts = [
    {id: "a", name: "Clip Box", box: box(-40, -20, 0, 10, 20, 20)},
    {id: "b", name: "Sphere", box: box(125, -15, 0, 155, 15, 30)},
  ]

  // With only A1 mini and X1C available, no strictly larger printer exists -> null.
  const onX1cNoLarger = evaluateBedFit(parts, X1C, [A1M, X1C])
  assert.equal(onX1cNoLarger.exceeds, true)
  assert.equal(onX1cNoLarger.suggestedPrinter, null)

  // With H2D (350×320×325) available, H2D is strictly larger on overflowing X -> suggest H2D.
  const onX1cWithH2d = evaluateBedFit(parts, X1C, [A1M, X1C, H2D])
  assert.equal(onX1cWithH2d.exceeds, true)
  assert.equal(onX1cWithH2d.suggestedPrinter?.id, "h2d")

  // On A1 mini overflowing X, X1C is strictly larger -> suggest X1C.
  const onA1m = evaluateBedFit([{id: "c", name: "Box", box: box(70, -10, 0, 110, 10, 20)}], A1M, [A1M, X1C, H2D])
  assert.equal(onA1m.exceeds, true)
  assert.equal(onA1m.suggestedPrinter?.id, "x1c")
})
