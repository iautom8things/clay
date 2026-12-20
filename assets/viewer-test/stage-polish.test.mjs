import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "../node_modules/three/build/three.module.js"
import {BedVolumeOverlay, POPULAR_FILAMENTS} from "../js/viewer/bed_volume.js"
import {SceneObjects} from "../js/viewer/objects.js"

const X1C = {id: "x1c", title: "Bambu Lab X1C", short_name: "X1C", bed: [256, 256, 250], usable: [244, 244, 250]}
const A1M = {id: "a1mini", title: "Bambu Lab A1 mini", short_name: "A1 mini", bed: [180, 180, 180], usable: [168, 168, 180]}

const footprintWidth = overlay => {
  overlay.baseLines.geometry.computeBoundingBox()
  const b = overlay.baseLines.geometry.boundingBox
  return Math.round(b.max.x - b.min.x)
}

// Designing never warns about the bed: the overlay is a neutral reference.
test("BedVolumeOverlay draws the active printer's bed, toggles the 3D cage, and never warns", async () => {
  const scene = new THREE.Scene()
  const plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9)
  const objects = new SceneObjects(scene, plane)
  const overlay = new BedVolumeOverlay(scene, {dark: false, tint: new THREE.Color("#0c69ce")})
  overlay.setPrinter(A1M)

  // Subtle footprint by default, the cage only when asked for.
  assert.equal(overlay.expanded, false)
  assert.equal(overlay.baseLines.visible, true)
  assert.equal(overlay.cageLines.visible, false)
  overlay.setExpanded(true)
  assert.equal(overlay.cageLines.visible, true)
  assert.equal(footprintWidth(overlay), 180)

  // A part much bigger than the A1 mini's bed changes nothing in the overlay.
  await objects.apply([
    {
      kind: "object",
      id: "box",
      name: "Box",
      role: "part",
      visible: true,
      color: "#61a6a6",
      source: {type: "primitive", shape: "box", size: [400, 40, 20]},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
  ])
  assert.equal(overlay.evaluate, undefined)
  assert.deepEqual(overlay.root.children, [overlay.baseLines, overlay.frontLines, overlay.cageLines])

  overlay.setPrinter(X1C)
  assert.equal(footprintWidth(overlay), 256)
  assert.equal(overlay.root.children.length, 3)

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
