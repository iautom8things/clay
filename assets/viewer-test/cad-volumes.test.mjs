import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "../node_modules/three/build/three.module.js"
import {primitiveGeometry, volumeEdgeColor, volumeEdges} from "../js/viewer/helpers.js"
import {MOVABLE, ROLES, SceneObjects} from "../js/viewer/objects.js"

test("primitiveGeometry matches Clay's OpenSCAD grounding and centering conventions", () => {
  const box = primitiveGeometry({type: "primitive", shape: "box", size: [20, 10, 8]})
  assert.equal(Math.round(box.box.min.x), -10)
  assert.equal(Math.round(box.box.max.x), 10)
  assert.equal(Math.round(box.box.min.y), -5)
  assert.equal(Math.round(box.box.max.y), 5)
  assert.equal(Math.round(box.box.min.z), 0)
  assert.equal(Math.round(box.box.max.z), 8)
  box.geometry.dispose()

  const cyl = primitiveGeometry({type: "primitive", shape: "cylinder", d: 12, h: 6})
  assert.ok(Math.abs(cyl.box.min.z) < 1e-4)
  assert.ok(Math.abs(cyl.box.max.z - 6) < 1e-4)
  assert.ok(Math.abs(cyl.box.max.x - 6) < 0.2)
  cyl.geometry.dispose()

  const sph = primitiveGeometry({type: "primitive", shape: "sphere", d: 10})
  assert.ok(Math.abs(sph.box.min.z + 5) < 0.2)
  assert.ok(Math.abs(sph.box.max.z - 5) < 0.2)
  sph.geometry.dispose()
})

test("volumeEdges generates form-accurate dashed-ready edges for box, cylinder, and sphere", () => {
  const box = primitiveGeometry({type: "primitive", shape: "box", size: [10, 10, 10]})
  const boxEdges = volumeEdges({shape: "box", size: [10, 10, 10]}, box.geometry)
  assert.equal(boxEdges.attributes.position.count, 24)
  assert.ok(boxEdges.attributes.lineDistance)
  box.geometry.dispose()
  boxEdges.dispose()

  const cyl = primitiveGeometry({type: "primitive", shape: "cylinder", d: 10, h: 10})
  const cylEdges = volumeEdges({shape: "cylinder", d: 10, h: 10}, cyl.geometry)
  // 2 rims * 48 segments * 2 vertices + 4 verticals * 2 vertices = 200 vertices
  assert.equal(cylEdges.attributes.position.count, 200)
  assert.ok(cylEdges.attributes.lineDistance)
  cyl.geometry.dispose()
  cylEdges.dispose()

  const sph = primitiveGeometry({type: "primitive", shape: "sphere", d: 10})
  const sphEdges = volumeEdges({shape: "sphere", d: 10}, sph.geometry)
  // 3 great circles * 48 segments * 2 vertices = 288 vertices
  assert.equal(sphEdges.attributes.position.count, 288)
  assert.ok(sphEdges.attributes.lineDistance)
  sph.geometry.dispose()
  sphEdges.dispose()
})

test("volumeEdgeColor guarantees >= 3:1 contrast against coloured parts", () => {
  const inkLight = new THREE.Color("#f2efea")
  const inkDark = new THREE.Color("#1a1816")
  const red = new THREE.Color("#d33a3c")
  // Same-colour part forces switch to high-contrast ink
  const onRed = volumeEdgeColor(red, red, inkLight, inkDark)
  assert.notEqual(onRed.getHexString(), red.getHexString())
  // Light clay part keeps dark charcoal preferred token
  const clay = new THREE.Color("#d3c1ac")
  const charcoal = new THREE.Color("#5f5a55")
  const onClay = volumeEdgeColor(clay, charcoal, inkLight, inkDark)
  assert.equal(onClay.getHexString(), charcoal.getHexString())
})

test("SceneObjects loads live volumes, hides at rest, shows edges on part selection, fill on volume selection, and filters pick()", async () => {
  assert.ok(MOVABLE.has("volume"))
  assert.ok(ROLES.volume)

  const scene = new THREE.Scene()
  const plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9)
  const objects = new SceneObjects(scene, plane)

  const rows = [
    {
      kind: "object",
      id: "stand",
      name: "Stand",
      role: "part",
      visible: true,
      source: {type: "primitive", shape: "box", size: [40, 40, 20]},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
    {
      kind: "object",
      id: "stand_hole",
      name: "Hole",
      role: "volume",
      parent: "stand",
      visible: true,
      volume: {kind: "carve", of: "stand"},
      source: {type: "primitive", shape: "cylinder", d: 10, h: 12},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 8, 0, 0, 0, 1],
    },
    {
      kind: "object",
      id: "stand_block",
      name: "Block",
      role: "volume",
      parent: "stand",
      visible: true,
      volume: {kind: "add", of: "stand"},
      source: {type: "primitive", shape: "box", size: [10, 10, 10]},
      matrix: [1, 0, 0, 12, 0, 1, 0, 0, 0, 0, 1, 20, 0, 0, 0, 1],
    },
  ]

  const errors = await objects.apply(rows)
  assert.deepEqual(errors, [])

  const stand = objects.get("stand")
  const hole = objects.get("stand_hole")
  const block = objects.get("stand_block")
  assert.ok(stand && hole && block)

  // At rest (nothing selected): volumes stay hidden
  assert.equal(hole.group.visible, false)
  assert.equal(block.group.visible, false)

  // Parent part selected: volumes draw edges-only (no fill)
  objects.setStyle({selected: "stand"})
  assert.equal(hole.group.visible, true)
  assert.equal(block.group.visible, true)
  assert.equal(hole.volFill.visible, false)
  assert.equal(block.volFill.visible, false)
  assert.equal(hole.edges.visible, true)
  assert.equal(hole.volEdgesBehind.visible, true)

  // Volume selected: its fill turns on, sibling stays edges-only
  objects.setStyle({selected: "stand_hole"})
  assert.equal(hole.group.visible, true)
  assert.equal(hole.volFill.visible, true)
  assert.equal(block.group.visible, true)
  assert.equal(block.volFill.visible, false)

  // Pick filter: volumes:false skips volumes, volumes:true hits them
  objects.pose(0, 0)
  const raycaster = new THREE.Raycaster(new THREE.Vector3(0, 0, 50), new THREE.Vector3(0, 0, -1))
  const withoutVols = objects.pick(raycaster, null, {volumes: false})
  assert.ok(withoutVols.every(h => h.entry.row.role !== "volume"))
  assert.equal(withoutVols[0].entry.id, "stand")
  assert.ok(withoutVols[0].normal)

  const withVols = objects.pick(raycaster, null, {volumes: true})
  assert.ok(withVols.some(h => h.entry.id === "stand_hole"))

  objects.dispose()
})

test("SceneObjects renders settings, supports, and no_supports zones with distinct screen-space fill patterns", async () => {
  const scene = new THREE.Scene()
  const plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9)
  const objects = new SceneObjects(scene, plane)

  const rows = [
    {
      kind: "object",
      id: "stand",
      name: "Stand",
      role: "part",
      visible: true,
      source: {type: "primitive", shape: "box", size: [40, 40, 20]},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
    {
      kind: "object",
      id: "stand_stronger",
      name: "Stronger here",
      role: "volume",
      parent: "stand",
      visible: true,
      volume: {kind: "settings", of: "stand"},
      source: {type: "primitive", shape: "box", size: [14, 14, 10]},
      matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 5, 0, 0, 0, 1],
    },
    {
      kind: "object",
      id: "stand_supports",
      name: "Supports here",
      role: "volume",
      parent: "stand",
      visible: true,
      volume: {kind: "supports", of: "stand"},
      source: {type: "primitive", shape: "box", size: [10, 10, 8]},
      matrix: [1, 0, 0, 10, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
    {
      kind: "object",
      id: "stand_no_supports",
      name: "No supports here",
      role: "volume",
      parent: "stand",
      visible: true,
      volume: {kind: "no_supports", of: "stand"},
      source: {type: "primitive", shape: "box", size: [10, 10, 8]},
      matrix: [1, 0, 0, -10, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
    },
  ]

  const errors = await objects.apply(rows)
  assert.deepEqual(errors, [])

  const stronger = objects.get("stand_stronger")
  const supports = objects.get("stand_supports")
  const blocker = objects.get("stand_no_supports")
  assert.equal(stronger.volFill.material.uniforms.uPattern.value, 1)
  assert.equal(supports.volFill.material.uniforms.uPattern.value, 2)
  assert.equal(blocker.volFill.material.uniforms.uPattern.value, 3)

  // At rest all zones stay hidden; selecting the zone turns on its patterned fill only.
  assert.equal(stronger.group.visible, false)
  objects.setStyle({selected: "stand_stronger"})
  assert.equal(stronger.group.visible, true)
  assert.equal(stronger.volFill.visible, true)
  assert.equal(supports.group.visible, true)
  assert.equal(supports.volFill.visible, false)
  assert.equal(blocker.volFill.visible, false)

  objects.dispose()
})
