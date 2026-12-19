import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "../node_modules/three/build/three.module.js"
import {canBoolean, canMultiSelect, snapDeltaMatrix, toggleSelection} from "../js/viewer/multi_part.js"
import {SceneObjects} from "../js/viewer/objects.js"

test("toggleSelection maintains selection order and toggles entries cleanly", () => {
  assert.deepEqual(toggleSelection([], "a"), ["a"])
  assert.deepEqual(toggleSelection(["a"], "b"), ["a", "b"])
  assert.deepEqual(toggleSelection(["a", "b"], "c"), ["a", "b", "c"])
  assert.deepEqual(toggleSelection(["a", "b", "c"], "b"), ["a", "c"])
  assert.deepEqual(toggleSelection(["a"], "a"), [])
  assert.deepEqual(toggleSelection(["a", "b"], null), [])
})

test("canMultiSelect and canBoolean filter entry roles accurately", () => {
  const part = {kind: "object", row: {role: "part"}}
  const laserPart = {kind: "object", row: {role: "part", laser: "plywood"}}
  const fixture = {kind: "object", row: {role: "fixture"}}
  const context = {kind: "object", row: {role: "context"}}
  const volume = {kind: "object", row: {role: "volume"}}
  const collision = {kind: "collision", row: {role: "collision"}}

  assert.equal(canMultiSelect(part), true)
  assert.equal(canMultiSelect(fixture), true)
  assert.equal(canMultiSelect(context), true)
  assert.equal(canMultiSelect(volume), false)
  assert.equal(canMultiSelect(collision), false)

  assert.equal(canBoolean(part), true)
  assert.equal(canBoolean(fixture), true)
  assert.equal(canBoolean(laserPart), false)
  assert.equal(canBoolean(context), false)
  assert.equal(canBoolean(volume), false)
})

test("SceneObjects highlights all multi-selected parts simultaneously and clears cleanly", async () => {
  const scene = new THREE.Scene()
  const plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9)
  const objects = new SceneObjects(scene, plane)

  const rows = [
    {
      kind: "object",
      id: "box_a",
      name: "Box A",
      role: "part",
      visible: true,
      source: {type: "primitive", shape: "box", size: [20, 20, 20]},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
    {
      kind: "object",
      id: "box_b",
      name: "Box B",
      role: "part",
      visible: true,
      source: {type: "primitive", shape: "box", size: [20, 20, 20]},
      matrix: [1, 0, 0, 40, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
    {
      kind: "object",
      id: "box_c",
      name: "Box C",
      role: "part",
      visible: true,
      source: {type: "primitive", shape: "box", size: [20, 20, 20]},
      matrix: [1, 0, 0, 80, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
  ]

  const errors = await objects.apply(rows)
  assert.deepEqual(errors, [])

  objects.setStyle({selectedIds: ["box_a", "box_c"]})
  assert.equal(objects.isSelected("box_a"), true)
  assert.equal(objects.isSelected("box_b"), false)
  assert.equal(objects.isSelected("box_c"), true)
  assert.ok(objects.outlines.has("object:box_a"))
  assert.ok(!objects.outlines.has("object:box_b"))
  assert.ok(objects.outlines.has("object:box_c"))

  // Backwards-compatible single selection replaces multi-selection
  objects.setStyle({selected: "box_b"})
  assert.equal(objects.isSelected("box_a"), false)
  assert.equal(objects.isSelected("box_b"), true)
  assert.equal(objects.isSelected("box_c"), false)
  assert.ok(!objects.outlines.has("object:box_a"))
  assert.ok(objects.outlines.has("object:box_b"))
  assert.ok(!objects.outlines.has("object:box_c"))

  objects.dispose()
})

test("snapDeltaMatrix aligns normals opposing and seats points flush across all orientations", () => {
  const verifySnap = (p1, n1, p2, n2) => {
    const delta = snapDeltaMatrix(p1, n1, p2, n2)
    assert.ok(Math.abs(delta.determinant() - 1) < 1e-5, "must be a proper rigid transform")

    const mappedPoint = new THREE.Vector3(...p1).applyMatrix4(delta)
    const expectedPoint = new THREE.Vector3(...p2)
    assert.ok(mappedPoint.distanceTo(expectedPoint) < 1e-4, `point mismatch: ${mappedPoint.toArray()} vs ${p2}`)

    const rot = new THREE.Matrix3().setFromMatrix4(delta)
    const mappedNormal = new THREE.Vector3(...n1).normalize().applyMatrix3(rot).normalize()
    const targetNormal = new THREE.Vector3(...n2).normalize().negate()
    assert.ok(mappedNormal.dot(targetNormal) > 1 - 1e-5, `normal mismatch: ${mappedNormal.toArray()} vs ${targetNormal.toArray()}`)
    return delta
  }

  // 1. Already opposing normals (+Z onto -Z): pure translation
  const d1 = verifySnap([0, 0, 20], [0, 0, 1], [30, 10, 50], [0, 0, -1])
  const pos1 = new THREE.Vector3().setFromMatrixPosition(d1)
  assert.ok(pos1.distanceTo(new THREE.Vector3(30, 10, 30)) < 1e-5)

  // 2. Orthogonal normals (+X onto +Z): 90-degree rotation + flush seat
  verifySnap([10, 0, 10], [1, 0, 0], [50, 0, 30], [0, 0, 1])

  // 3. Same-direction normals (+Z onto +Z): 180-degree flip + flush seat
  verifySnap([0, 0, 20], [0, 0, 1], [40, 0, 20], [0, 0, 1])

  // 4. Arbitrary oblique normals
  verifySnap([5, -3, 12], [1, 2, 3], [-10, 15, 4], [-2, 1, 1])
})
