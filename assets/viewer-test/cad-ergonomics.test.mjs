import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "../node_modules/three/build/three.module.js"
import {CUBE_FACES, PRESET_VIEWS, activeFace, cubeMatrix} from "../js/viewer/view_cube.js"
import {dimensionEdges, formatMm} from "../js/viewer/dimensions.js"

function basisFromCamera(pos, target = new THREE.Vector3(0, 0, 0)) {
  const cam = new THREE.PerspectiveCamera(35, 1, 0.1, 1000)
  cam.up.set(0, 0, 1)
  cam.position.copy(pos)
  cam.lookAt(target)
  cam.updateMatrixWorld()
  const right = new THREE.Vector3().setFromMatrixColumn(cam.matrixWorld, 0)
  const up = new THREE.Vector3().setFromMatrixColumn(cam.matrixWorld, 1)
  const forward = new THREE.Vector3().setFromMatrixColumn(cam.matrixWorld, 2).negate()
  return {right, up, forward}
}

function parseMatrix3d(str) {
  const m = str.match(/^matrix3d\((.+)\)$/)
  assert.ok(m, `expected matrix3d(), got ${str}`)
  const nums = m[1].split(",").map(Number)
  assert.equal(nums.length, 16)
  return nums
}

function det3(m) {
  // Column-major 3x3 submatrix
  const [a, b, c, , d, e, f, , g, h, i] = m
  return a * (e * i - f * h) - d * (b * i - c * h) + g * (b * f - c * e)
}

test("cubeMatrix maps Clay's Z-up camera poses to exact right-handed CSS 3D transforms", () => {
  // Front view (camera at -Y looking toward +Y): identity matrix.
  const front = basisFromCamera(new THREE.Vector3(0, -100, 0))
  const mf = parseMatrix3d(cubeMatrix(front.right, front.up, front.forward))
  assert.deepEqual(mf, [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
  assert.ok(Math.abs(det3(mf) - 1) < 1e-5)

  // Right view (camera at +X): CSS +X (Right face) faces toward viewer (+Z_css).
  const right = basisFromCamera(new THREE.Vector3(100, 0, 0))
  const mr = parseMatrix3d(cubeMatrix(right.right, right.up, right.forward))
  assert.ok(Math.abs(mr[2] - 1) < 1e-5, "Right face should move to +Z (toward viewer)")
  assert.ok(Math.abs(mr[5] - 1) < 1e-5, "Top face should stay up")
  assert.ok(Math.abs(det3(mr) - 1) < 1e-5)

  // Top view (camera at +Z): CSS -Y (Top face) moves to +Z (toward viewer).
  const top = basisFromCamera(new THREE.Vector3(0, -1e-4, 100))
  const mt = parseMatrix3d(cubeMatrix(top.right, top.up, top.forward))
  assert.ok(Math.abs(mt[6] + 1) < 1e-4, "Top face (-Y_css) should move to +Z (toward viewer)")
  assert.ok(Math.abs(det3(mt) - 1) < 1e-4)

  // Every cardinal face and Iso keeps determinant +1 (never mirrored text).
  for (const pos of [
    new THREE.Vector3(100, -100, 80),
    new THREE.Vector3(-100, 0, 0),
    new THREE.Vector3(0, 100, 0),
    new THREE.Vector3(0, -1e-4, -100),
  ]) {
    const b = basisFromCamera(pos)
    const m = parseMatrix3d(cubeMatrix(b.right, b.up, b.forward))
    assert.ok(Math.abs(det3(m) - 1) < 1e-4)
  }
})

test("activeFace identifies all 6 straight-on CAD presets and returns null for Iso", () => {
  assert.equal(CUBE_FACES.length, 6)
  assert.equal(PRESET_VIEWS.length, 7)

  const cases = [
    ["top", new THREE.Vector3(0, -1e-4, 100)],
    ["bottom", new THREE.Vector3(0, -1e-4, -100)],
    ["front", new THREE.Vector3(0, -100, 0)],
    ["back", new THREE.Vector3(0, 100, 0)],
    ["left", new THREE.Vector3(-100, 0, 0)],
    ["right", new THREE.Vector3(100, 0, 0)],
    [null, new THREE.Vector3(100, -100, 80)],
  ]
  for (const [expected, pos] of cases) {
    const {forward} = basisFromCamera(pos)
    assert.equal(activeFace(forward), expected)
  }
})

test("dimensionEdges places W, D, H rulers on outer camera-facing bounding-box edges", () => {
  const box = new THREE.Box3(new THREE.Vector3(-20, -15, 0), new THREE.Vector3(20, 15, 12.5))
  const isoCam = new THREE.Vector3(100, -100, 80)
  const res = dimensionEdges(box, isoCam)
  assert.ok(res)
  assert.deepEqual(res.size, {x: 40, y: 30, z: 12.5})
  assert.equal(res.rulers.length, 3)

  const byAxis = Object.fromEntries(res.rulers.map(r => [r.axis, r]))
  assert.equal(byAxis.x.label, "W")
  assert.equal(byAxis.x.mm, 40)
  assert.equal(byAxis.x.a.y, -15) // camera-nearest Y face
  assert.equal(byAxis.y.label, "D")
  assert.equal(byAxis.y.mm, 30)
  assert.equal(byAxis.y.a.x, 20) // camera-nearest X face
  assert.equal(byAxis.z.label, "H")
  assert.equal(byAxis.z.mm, 12.5)
  assert.equal(byAxis.z.a.z, 0)
  assert.equal(byAxis.z.b.z, 12.5)

  assert.equal(formatMm(40), "40 mm")
  assert.equal(formatMm(12.54), "12.5 mm")
  assert.equal(formatMm(0.04), "0 mm")
  assert.equal(dimensionEdges(new THREE.Box3(), isoCam), null)
})
