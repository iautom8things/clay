// navigation.js, the camera engine, in plain node: the pose maths (zoom about an anchor,
// the 1.1 D floor, the orbit's pivot and elevation stop), what a lifting finger leaves
// behind (a coast, a page flick, nothing), and when the viewer may run what waits for the
// user. A few stubs stand in for the DOM; input is fed to the handlers directly on a
// stand-in clock. nav-check.js judges the rest in real browsers.
//
//   node --test assets/viewer-test/*.test.mjs

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, test} from "node:test"
import * as THREE from "three"
import {Navigation} from "../js/viewer/navigation.js"

const [W, H] = [1200, 800]
const D = Math.sqrt(3) * 40
const rad = deg => (deg * Math.PI) / 180

function element() {
  const classes = new Set()
  return {
    style: {},
    classList: {add: c => classes.add(c), remove: c => classes.delete(c), toggle: (c, on) => (on ? classes.add(c) : classes.delete(c)), contains: c => classes.has(c)},
    setAttribute() {},
    append() {},
    remove() {},
    addEventListener() {},
  }
}
globalThis.window = {matchMedia: () => ({matches: false}), addEventListener() {}, devicePixelRatio: 1}
globalThis.document = {createElement: element, addEventListener() {}}

let clock = 0
const realNow = performance.now
beforeEach(() => {
  clock = 1000
  performance.now = () => clock
})
afterEach(() => {
  performance.now = realNow
})

// A 40 mm cube on the bed, seen from the iso corner about 250 mm away, filling a 1200x800
// canvas with nothing over it. Picks hit the cube's box.
function make({reduceMotion = false, paging = false} = {}) {
  // three's default up, (0, 1, 0): Navigation must make it Z.
  const camera = new THREE.PerspectiveCamera(35, W / H, 0.1, 10000)
  const content = new THREE.Box3(new THREE.Vector3(-20, -20, 0), new THREE.Vector3(20, 20, 40))
  const canvas = {...element(), clientWidth: W, clientHeight: H, getBoundingClientRect: () => ({left: 0, top: 0, width: W, height: H}), setPointerCapture() {}}
  const raycaster = new THREE.Raycaster()
  const pick = (x, y) => {
    raycaster.setFromCamera(new THREE.Vector2((x / W) * 2 - 1, 1 - (y / H) * 2), camera)
    const point = raycaster.ray.intersectBox(content, new THREE.Vector3())
    return point ? {point, entry: {id: "cube"}} : null
  }
  const nav = new Navigation({
    camera,
    canvas,
    root: element(),
    transform: {dragging: false, axis: null},
    pick,
    boxes: () => ({content, selection: null, partOf: () => content}),
    freeRect: () => ({cx: 0, cy: 0, w: 1, h: 1}),
    reduceMotion: {matches: reduceMotion},
    requestRender() {},
    animateTo: null,
    paging: () => paging,
  })
  nav.setPose({position: new THREE.Vector3(150, -150, 120), target: new THREE.Vector3(0, 0, 20), zoom: 1})
  const screen = p => {
    const v = p.clone().project(camera)
    return [((v.x + 1) / 2) * W, ((1 - v.y) / 2) * H]
  }
  return {nav, camera, content, pick, screen}
}

// A touch event for the handlers, at the stand-in clock.
const touch = (type, id, x, y) => ({type, pointerId: id, pointerType: "touch", clientX: x, clientY: y, button: 0, ctrlKey: false, shiftKey: false, metaKey: false, altKey: false, target: null, preventDefault() {}, stopImmediatePropagation() {}})
const near = (a, b, tol, what = "") => assert.ok(Math.abs(a - b) <= tol, `${what} ${a} is not within ${tol} of ${b}`)
const elevation = ({camera, nav}) => Math.asin(camera.position.clone().sub(nav.target).normalize().z)

// One finger from (x, y), `px` to the right in `moves` moves a frame (16 ms) apart; the
// finger lifts mid-move, `lift` ms after the last one.
function swipe(nav, {id = 1, x = 400, y = 400, px = 150, moves = 6, lift = 8, frames = true} = {}) {
  nav.down(touch("pointerdown", id, x, y))
  for (let i = 1; i <= moves; i++) {
    clock += 16
    nav.move(touch("pointermove", id, x + (px * i) / (moves + 1), y))
    if (frames) nav.update(clock)
  }
  clock += lift
  nav.up(touch("pointerup", id, x + px, y))
}

// Two fingers 60 px apart about (330, 400) pan 120 px right; the first lifts where it
// last moved, then the second `gap` ms later.
function twoFingerPan(nav, gap) {
  nav.down(touch("pointerdown", 1, 300, 400))
  nav.down(touch("pointerdown", 2, 360, 400))
  for (let i = 1; i <= 6; i++) {
    clock += 16
    nav.move(touch("pointermove", 1, 300 + 20 * i, 400))
    nav.move(touch("pointermove", 2, 360 + 20 * i, 400))
    nav.update(clock)
  }
  clock += 8
  nav.up(touch("pointerup", 1, 420, 400))
  clock += gap
  nav.up(touch("pointerup", 2, 480, 400))
}

describe("pose maths", () => {
  test("zoom keeps the anchor under the pointer and the camera 1.1 D from it, then magnifies to 250x", () => {
    const s = make()
    // Off the middle of the view, so magnifying has to pan the anchor back.
    const [x, y] = s.screen(new THREE.Vector3(15, -20, 35)).map(Math.round)
    const A = s.pick(x, y).point
    for (let i = 0; i < 60; i++) {
      s.nav.zoomAt(x, y, 1.25)
      const [ax, ay] = s.screen(A)
      near(Math.hypot(ax - x, ay - y), 0, 1e-6, "anchor drift px")
      // The dolly stops 1.1 D from the anchor; magnifying then pans sideways, which brings
      // the camera a hair nearer an anchor off the view's axis.
      assert.ok(s.camera.position.distanceTo(A) >= 1.1 * D * 0.99, `camera ${s.camera.position.distanceTo(A)} mm from the anchor`)
    }
    near(s.camera.position.distanceTo(A), 1.1 * D, 0.01 * D, "camera to anchor")
    assert.equal(s.camera.zoom, 250)
  })

  // A multicam tile's camera draws its model in a room below the tile's words
  // (View.frame), so the view is a window on a shorter frame.
  // @tag spec: "agents.proposals_multicam.tile_outcome"
  test("zoom keeps the anchor under the pointer through a framed camera", () => {
    const s = make()
    s.camera.setViewOffset(W, 300, 0, -300, W, H)
    const [x, y] = s.screen(new THREE.Vector3(15, -20, 35)).map(Math.round)
    const A = s.pick(x, y).point
    for (let i = 0; i < 40; i++) {
      s.nav.zoomAt(x, y, 1.25)
      const [ax, ay] = s.screen(A)
      near(Math.hypot(ax - x, ay - y), 0, 1e-6, "anchor drift px")
    }
    assert.ok(s.camera.zoom > 1, "the zoom magnified")
  })

  test("zooming back out undoes the magnification first, then dollies out", () => {
    const s = make()
    const [x, y] = s.screen(new THREE.Vector3(15, -20, 35)).map(Math.round)
    const d0 = s.camera.position.distanceTo(s.nav.target)
    // 1.25^12 is 14.6x: the dolly to 1.1 D gives 3.3x, magnification the rest.
    for (let i = 0; i < 12; i++) s.nav.zoomAt(x, y, 1.25)
    assert.ok(s.camera.zoom > 4)
    for (let i = 0; i < 12; i++) s.nav.zoomAt(x, y, 1 / 1.25)
    near(s.camera.zoom, 1, 1e-9, "zoom")
    near(s.camera.position.distanceTo(s.nav.target) / d0, 1, 1e-6, "distance ratio")
  })

  test("an orbit keeps the pivot in place, and elevation stops at 89.9°", () => {
    const s = make()
    const centre = s.content.getCenter(new THREE.Vector3())
    const before = s.screen(centre)
    s.nav.orbitBy(rad(40), rad(10))
    assert.equal(s.nav.pivotSource, "content")
    const after = s.screen(centre)
    near(Math.hypot(after[0] - before[0], after[1] - before[1]), 0, 1e-6, "pivot drift px")
    s.nav.orbitBy(0, rad(200))
    near(elevation(s), rad(89.9), 1e-9, "elevation")
    s.nav.orbitBy(0, rad(-400))
    near(elevation(s), rad(-89.9), 1e-9, "elevation")
  })
})

describe("release", () => {
  test("a one-finger flick coasts on, a drag that rests before the lift doesn't", () => {
    const flick = make()
    swipe(flick.nav)
    assert.equal(flick.nav.coast?.kind, "orbit")
    const rest = make()
    swipe(rest.nav, {lift: 120})
    assert.equal(rest.nav.coast, null)
  })

  test("a flick whose slop crossing and lift share a frame still coasts, or turns the page", () => {
    const s = make()
    swipe(s.nav, {px: 60, moves: 1, frames: false})
    assert.equal(s.nav.coast?.kind, "orbit")
    const print = make({paging: true})
    const steps = []
    print.nav.addEventListener("flick", e => steps.push(e.step))
    swipe(print.nav, {px: 60, moves: 1, frames: false})
    assert.deepEqual(steps, [-1])
    assert.equal(print.nav.coast, null)
  })

  test("a two-finger pan coasts when its fingers lift within 50 ms, not 120 ms apart", () => {
    const together = make()
    twoFingerPan(together.nav, 10)
    assert.equal(together.nav.coast?.kind, "pan")
    const apart = make()
    twoFingerPan(apart.nav, 120)
    assert.equal(apart.nav.coast, null)
  })

  test("a coast draws the same turn at 60 Hz and 120 Hz", () => {
    const turn = hz => {
      const s = make()
      swipe(s.nav)
      const [t0, az0] = [clock, Math.atan2(s.camera.position.y, s.camera.position.x)]
      const at = {}
      for (let i = 1; i * (1000 / hz) <= 700; i++) {
        s.nav.update(t0 + i * (1000 / hz))
        const az = Math.atan2(s.camera.position.y - s.nav.target.y, s.camera.position.x - s.nav.target.x)
        if (Math.abs(i * (1000 / hz) - 100) < 1e-6) at[100] = az - az0
        at.end = az - az0
      }
      return at
    }
    const [fast, slow] = [turn(120), turn(60)]
    assert.ok(Math.abs(fast.end) > rad(1), "the flick coasted")
    near(fast.end, slow.end, Math.abs(slow.end) * 0.02, "whole coast")
    near(fast[100], slow[100], Math.abs(slow[100]) * 0.02, "at 100 ms")
  })

  test("a contact lost without a lift leaves no half of a two-finger tap behind", () => {
    const s = make()
    s.nav.down(touch("pointerdown", 1, 300, 400))
    s.nav.down(touch("pointerdown", 2, 360, 400))
    s.nav.up(touch("lostpointercapture", 2, 360, 400))
    clock += 40
    s.nav.up(touch("pointerup", 1, 300, 400))
    clock += 400
    const eff = () => s.camera.position.distanceTo(s.nav.target) / s.camera.zoom
    const before = eff()
    s.nav.down(touch("pointerdown", 3, 300, 400))
    s.nav.down(touch("pointerdown", 4, 360, 400))
    clock += 60
    s.nav.up(touch("pointerup", 3, 300, 400))
    s.nav.up(touch("pointerup", 4, 360, 400))
    near(eff() / before, 2, 1e-6, "two-finger tap zoom out")
  })

  test("under reduced motion the phone's pivot marker goes as the finger lifts", () => {
    const s = make({reduceMotion: true})
    swipe(s.nav, {lift: 120})
    assert.equal(s.nav.marker.classList.contains("cv-pivot-on"), false)
    const moving = make()
    swipe(moving.nav, {lift: 120})
    assert.equal(moving.nav.marker.classList.contains("cv-pivot-on"), true)
    moving.nav.dispose()
  })
})

// The viewer runs a deferred refit and offers the Fit chip on "end" when nothing is
// gesturing (viewer.js); `idle` counts those.
function watchIdle(nav) {
  const seen = {idle: 0}
  nav.addEventListener("end", () => nav.gesturing || seen.idle++)
  return seen
}

describe("gesturing and end", () => {
  test("a second finger landing on a turn isn't idle; the lift of the last one is, once", () => {
    const s = make()
    const seen = watchIdle(s.nav)
    s.nav.down(touch("pointerdown", 1, 400, 400))
    for (let i = 1; i <= 3; i++) {
      clock += 16
      s.nav.move(touch("pointermove", 1, 400 + 20 * i, 400))
      s.nav.update(clock)
    }
    s.nav.down(touch("pointerdown", 2, 520, 400))
    for (let i = 1; i <= 4; i++) {
      clock += 16
      s.nav.move(touch("pointermove", 1, 460, 400 + 15 * i))
      s.nav.move(touch("pointermove", 2, 520, 400 + 15 * i))
      s.nav.update(clock)
    }
    clock += 200
    s.nav.up(touch("pointerup", 1, 460, 460))
    assert.equal(seen.idle, 0, "with a finger still down")
    clock += 200
    s.nav.up(touch("pointerup", 2, 520, 460))
    assert.equal(seen.idle, 1)
    assert.equal(s.nav.gesturing, false)
  })

  test("a two-finger lift waits for the coast it starts", () => {
    const s = make()
    const seen = watchIdle(s.nav)
    twoFingerPan(s.nav, 10)
    assert.equal(seen.idle, 0, "while it coasts")
    s.nav.update(clock + 700)
    assert.equal(seen.idle, 1)
  })

  test("a mouse drag is idle as soon as the button comes up", () => {
    const s = make()
    const seen = watchIdle(s.nav)
    const mouse = (type, x) => ({...touch(type, 1, x, 400), pointerType: "mouse"})
    s.nav.down(mouse("pointerdown", 400))
    clock += 16
    s.nav.move(mouse("pointermove", 450))
    s.nav.update(clock)
    s.nav.up(mouse("pointerup", 450))
    assert.equal(seen.idle, 1)
  })
})
