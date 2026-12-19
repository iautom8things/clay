import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "../node_modules/three/build/three.module.js"
import {View} from "../js/viewer/view.js"
import {IDPicker} from "../js/viewer/id_pick.js"
globalThis.window ||= {matchMedia: () => ({matches: false})}
const {Viewer} = await import("../js/viewer/viewer.js")

// A 195 x 229 Grid tile whose words run to 76 px and whose Focus and Take start
// at 181: its model draws in the 105 px band between them.
const room = {x: 0, y: 76, w: 195, h: 105}

function tileView() {
  const view = new View({}, {scene: new THREE.Scene(), objects: {entries: new Map(), setResolution() {}}})
  view.resize(195, 229)
  view.camera.position.set(0, -100, 0)
  view.camera.lookAt(0, 0, 0)
  view.camera.updateMatrixWorld()
  return view
}

// Where a world point lands in the tile, in px from its top left.
const at = (view, point) => {
  const p = point.clone().project(view.camera)
  return [(p.x + 1) / 2 * view.rect.w, (1 - p.y) / 2 * view.rect.h]
}
const near = (actual, expected) => actual.forEach((n, i) => assert.ok(Math.abs(n - expected[i]) < 1e-6, `${actual} near ${expected}`))

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a framed tile draws what its camera frames in the room below its words", () => {
  const view = tileView()
  near(at(view, new THREE.Vector3()), [97.5, 114.5])
  view.frame(room)
  // What the camera looks at sits in the middle of the room, and the room's
  // height spans the camera's field of view.
  near(at(view, new THREE.Vector3()), [97.5, 128.5])
  const span = 2 * 100 * Math.tan(THREE.MathUtils.degToRad(view.camera.fov / 2))
  near(at(view, new THREE.Vector3(0, 0, span / 2)), [97.5, 76])
  assert.equal(view.camera.aspect, 195 / 105)
  // A follow keeps the frame; a new size drops it until the tile is framed again.
  view.follow(view.camera)
  near(at(view, new THREE.Vector3()), [97.5, 128.5])
  view.resize(195, 229)
  near(at(view, new THREE.Vector3()), [97.5, 114.5])
  assert.equal(view.camera.aspect, 195 / 229)
})

// A press on a framed tile picks the part drawn under it, not the one the
// unframed camera would draw there.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a pick on a framed tile reads the pixel the tile draws", () => {
  const view = tileView()
  view.frame(room)
  let picked
  const renderer = {
    shadowMap: {enabled: false}, getRenderTarget: () => null, getViewport: v => v, getScissor: v => v, getScissorTest: () => false,
    getClearColor: c => c, getClearAlpha: () => 1, resetState() {}, setRenderTarget() {}, setScissorTest() {}, setClearColor() {},
    setViewport() {}, setScissor() {}, clear() {}, render: (_, camera) => { picked = camera }, readRenderTargetPixels() {},
  }
  const [x, y] = [40, 150]
  assert.equal(new IDPicker(renderer).pick(view, x, y), null)
  // The point the tile draws at the middle of that pixel is the middle of the
  // one-pixel pick.
  const point = new THREE.Vector3((x + .5) / 195 * 2 - 1, 1 - (y + .5) / 229 * 2, .5).unproject(view.camera)
  const ndc = point.project(picked)
  near([ndc.x, ndc.y], [0, 0])
})

// In a round, Fit frames each tile's model in the room the tile leaves it, so
// the chrome around the whole view no longer shrinks it or pushes it aside.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("Fit in a round frames the model in each tile's whole room", () => {
  // The main camera draws the Main tile, here a 195 x 93 Lead thumbnail whose
  // model room is the 53 px band under its words.
  const view = tileView()
  view.resize(195, 93)
  view.frame({x: 0, y: 34, w: 195, h: 53})
  const camera = view.camera
  camera.up.set(0, 0, 1)
  camera.position.set(150, -150, 120)
  const stage = {multicam: {round: {}}, visible: ["main"], tileView: () => view}
  const box = new THREE.Box3(new THREE.Vector3(-10, -20, 0), new THREE.Vector3(10, 20, 30))
  // The page's free band on a 390 x 844 phone with Talk at medium: what the
  // viewer measures outside a round.
  const root = {getBoundingClientRect: () => ({top: 0, bottom: 844, left: 0, right: 390, width: 390, height: 844}), querySelector: () => null}
  const ui = {insets: () => ({t: 60, b: 439, l: 0, r: 0}), fixedTop: () => [], fixedBottom: () => [], fixedSide: () => []}
  const viewer = round => ({camera, stage: round ? stage : {}, root, ui, controls: {target: new THREE.Vector3(), depth: () => 100}, freeRect: Viewer.prototype.freeRect})
  assert.deepEqual(viewer(true).freeRect(), {w: 1, h: 1, cx: 0, cy: 0})
  assert.notDeepEqual(viewer(false).freeRect(), {w: 1, h: 1, cx: 0, cy: 0})
  // Fit frames the whole tile, and every reader of the free area agrees: the
  // fitted model reads as framed, so the Fit chip and the refit on a Main
  // update stay away.
  const v = viewer(true)
  const pose = Viewer.prototype.framing.call(v, undefined, box)
  camera.position.copy(pose.position)
  camera.lookAt(pose.target)
  camera.updateMatrixWorld()
  assert.ok(Viewer.prototype.framedShare.call(v, box) >= .5)
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("Talk moving in a round leaves a camera the user moved where it is", () => {
  const camera = new THREE.PerspectiveCamera(35, 1.5, .1, 10000)
  camera.up.set(0, 0, 1)
  camera.position.set(150, -150, 120)
  const target = new THREE.Vector3(5, 5, 5)
  // The shell's bottom inset reaches the viewer through --cv-shell-b.
  const bottom = {value: 150}
  const style = {setProperty: (name, value) => name === "--cv-shell-b" && (bottom.value = parseInt(value))}
  const root = {style, getBoundingClientRect: () => ({top: 0, bottom: 844, left: 0, right: 390, width: 390, height: 844}), querySelector: () => null}
  const ui = {insets: () => ({t: 60, b: bottom.value, l: 0, r: 0}), fixedTop: () => [], fixedBottom: () => [], fixedSide: () => [], relayout() {}}
  const moves = []
  const viewer = {
    camera, root, ui, stage: {multicam: {round: {}}}, state: {hasContent: true}, fitted: false,
    controls: {target}, freeRect: Viewer.prototype.freeRect, animateTo: (...args) => moves.push(args),
  }
  globalThis.window ??= {innerWidth: 390, innerHeight: 844}
  // Talk rises from peek to medium: the page's free band shrinks, but each
  // tile's room does not, so nothing slides.
  viewer.insetKey = "60,0,150,0"
  Viewer.prototype.setInsets.call(viewer, {top: 60, bottom: 439})
  assert.ok(moves.length)
  for (const [position, aim] of moves) {
    near(position.toArray(), camera.position.toArray())
    near(aim.toArray(), target.toArray())
  }
})
