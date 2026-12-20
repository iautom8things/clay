import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "../node_modules/three/build/three.module.js"
import {StageOverlays} from "../js/studio/stage_overlays.js"

// Just enough DOM for StageOverlays. A note box's height stands in for layout: a
// header row plus 18 px lines of about 7 px characters, capped by its max-height.
class El {
  constructor(tag) { Object.assign(this, {tag, children: [], style: {}, dataset: {}, hidden: false, className: ""}) }
  append(...kids) { for (const kid of kids) { kid.parent = this; this.children.push(kid) } }
  remove() { if (this.parent) this.parent.children = this.parent.children.filter(kid => kid !== this) }
  setAttribute() {}
  addEventListener(type, fn) { this[`on${type}`] = fn }
  querySelector() { return null }
  get offsetWidth() { return parseFloat(this.style.width) || 0 }
  get offsetHeight() {
    if (this.className !== "studio-note-box") return 0
    const text = this.children.find(kid => kid.className === "studio-note-text").textContent
    const lines = Math.ceil(text.length * 7 / (this.offsetWidth - 20))
    return Math.min(parseFloat(this.style.maxHeight) || Infinity, 40 + lines * 18)
  }
}

// A viewer of `width` x `height` px whose shell covers `inset`, with one part, the lid, at the origin.
function stage(t, width, height, inset) {
  const before = globalThis.document
  globalThis.document = {createElement: tag => new El(tag)}
  t.after(() => { globalThis.document = before })
  const camera = new THREE.PerspectiveCamera(40, width / height, 1, 5000)
  camera.position.set(0, -400, 300)
  camera.lookAt(0, 0, 0)
  camera.updateMatrixWorld()
  const rect = {left: 0, top: 0, width, height}
  const lid = {group: new THREE.Group()}
  const root = new El("div")
  root.getBoundingClientRect = () => rect
  const viewer = {root, scene: new THREE.Scene(), requestRender() {}, ui: {insets: () => inset},
    objects: {get: id => (id === "lid" ? lid : null), worldBox: () => null},
    stage: {width, height, view: {camera, rect: {x: 0, y: 0, w: width, h: height}}, renderer: {domElement: {getBoundingClientRect: () => rect}}}}
  const overlays = new StageOverlays(viewer)
  overlays.update({running: true, project_id: "p", turn_id: "t", feed_id: "main"})
  // The lid point that projects to (x, y) on screen.
  const at = (x, y) => new THREE.Vector3(x / width * 2 - 1, 1 - y / height * 2, 0.5).unproject(camera).toArray()
  const note = (kind, text, point) => overlays.cue({kind: "note", project_id: "p", turn_id: "t", feed_id: "main",
    targets: ["lid"], result: {note: kind, text, anchor: {object: "lid", point}}})
  const cards = () => {
    overlays.render()
    return overlays.notes.map(({box}) => {
      const [x, y] = box.style.transform.match(/-?[\d.]+/g).map(Number)
      return {x, y, w: box.offsetWidth, h: box.offsetHeight}
    })
  }
  return {at, note, cards}
}

const PROBLEM = "Lid lip corners are square, box inside corners are R3: 0.8 mm overlap at all 4 corners. " +
  "Lip gap is only 0.3 mm, and the lid ramps sit 0.18 mm from the outer racks. ".repeat(4)

function assertInside(card, free) {
  assert.ok(card.x >= free.left && card.y >= free.top, `card at ${card.x},${card.y} starts outside ${JSON.stringify(free)}`)
  assert.ok(card.x + card.w <= free.right && card.y + card.h <= free.bottom, `card ${JSON.stringify(card)} ends outside ${JSON.stringify(free)}`)
}
const apart = (a, b) => a.x + a.w <= b.x || b.x + b.w <= a.x || a.y + a.h <= b.y || b.y + b.h <= a.y

// A long note pinned under the header collapsed to a one-character column
// and ran up under the toolbar.
test("a note card keeps its reading width and stays in the free stage, clear of the header and panel", t => {
  // Wide: a 64 px header and the 412 px Talk panel cover the stage's top and right.
  const wide = stage(t, 1440, 900, {t: 64, r: 412, b: 0, l: 0})
  const free = {left: 12, top: 64 + 12, right: 1440 - 412 - 12, bottom: 900 - 12}
  const under = wide.at(980, 30)
  wide.note("problem", PROBLEM, under)
  wide.note("decision", "Round the lip to R3.2 and widen the gap to 0.45 mm.", under)
  const [problem, decision] = wide.cards()
  for (const card of [problem, decision]) {
    assert.equal(card.w, 320)
    assertInside(card, free)
  }
  assert.equal(problem.h, 220, "a long note stops at its height cap and scrolls")
  assert.ok(apart(problem, decision), "two notes on one anchor don't cover each other")

  // Phone: the header on top and the sheet over the bottom half leave a short stage.
  const phone = stage(t, 390, 844, {t: 60, r: 0, b: 439, l: 0})
  const short = {left: 12, top: 60 + 12, right: 390 - 12, bottom: 844 - 439 - 12}
  phone.note("problem", PROBLEM, phone.at(370, 30))
  phone.note("decision", "Keep the 2 mm floor.", phone.at(370, 30))
  const cards = phone.cards()
  for (const card of cards) {
    assert.equal(card.w, 320)
    assertInside(card, short)
  }
  assert.ok(apart(...cards), "the notes share the short stage instead of stacking")
})
