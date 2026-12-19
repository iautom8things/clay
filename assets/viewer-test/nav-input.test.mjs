// nav_input.js, the pure half of camera navigation: wheel notches, pinch detection, the
// two-finger solve's gates, taps, double-tap-drag, flick velocity, the touch coast, page
// flicks and press actions.
//
//   node --test assets/viewer-test/*.test.mjs

import assert from "node:assert/strict"
import {describe, test} from "node:test"
import {MAC_NOTCH, SCHEMES, TapTracker, Velocity, actionFor, coastAt, coastFrom, dragZoom, flickStep, pageZoom, tapDragKind, twoFingerSolveInputs, wheelPinch, wheelStep, wheelZoom} from "../js/viewer/nav_input.js"

const wheel = (deltaY, more = {}) => ({deltaY, deltaX: 0, deltaMode: 0, ctrlKey: false, ...more})
const near = (a, b, tol = 1e-9) => assert.ok(Math.abs(a - b) <= tol, `${a} is not within ${tol} of ${b}`)

describe("wheelStep", () => {
  test("a Mac notch and its whole multiples are notches", () => {
    for (const k of [1, 2, 3, 7, 40]) {
      assert.deepEqual(wheelStep(wheel(-k * MAC_NOTCH)), {notches: -k})
      assert.deepEqual(wheelStep(wheel(k * MAC_NOTCH)), {notches: k})
    }
  })

  test("a value more than 1e-5 notches off a multiple is smooth pixels", () => {
    assert.deepEqual(wheelStep(wheel(MAC_NOTCH * 1.002)), {px: MAC_NOTCH * 1.002})
    assert.deepEqual(wheelStep(wheel(6)), {px: 6})
    assert.deepEqual(wheelStep(wheel(1.5)), {px: 1.5})
  })

  test("Windows notches and trackpad deltas are pixels", () => {
    assert.deepEqual(wheelStep(wheel(100)), {px: 100})
    assert.deepEqual(wheelStep(wheel(-120)), {px: -120})
    assert.deepEqual(wheelStep(wheel(13.75)), {px: 13.75})
  })

  test("whole-pixel deltas near a notch multiple stay pixels", () => {
    // WebKit rounds trackpad deltas to whole pixels: 4, 8 or 64 px is a scroll, not a notch.
    for (const px of [4, -8, 12, 64]) assert.deepEqual(wheelStep(wheel(px)), {px})
  })

  test("LINE mode is 3 lines a notch, PAGE mode a page a notch", () => {
    assert.deepEqual(wheelStep(wheel(3, {deltaMode: 1})), {notches: 1})
    assert.deepEqual(wheelStep(wheel(-6, {deltaMode: 1})), {notches: -2})
    assert.deepEqual(wheelStep(wheel(1, {deltaMode: 2})), {notches: 1})
  })

  test("the notch test corrects for page zoom", () => {
    // At 110% Chrome reports CSS pixels: the notch arrives divided by the zoom.
    assert.deepEqual(wheelStep(wheel(MAC_NOTCH / 1.1), 1.1), {notches: 1})
    assert.ok(wheelStep(wheel(MAC_NOTCH / 1.1), 1).px)
  })

  test("the slack takes a page-zoomed notch rounded to float32, and nothing 3e-5 notches off", () => {
    assert.deepEqual(wheelStep(wheel(Math.fround(MAC_NOTCH / 1.1)), 1.1), {notches: 1})
    assert.deepEqual(wheelStep(wheel(MAC_NOTCH * (1 + 3e-5))), {px: MAC_NOTCH * (1 + 3e-5)})
  })

  test("an unscaled notch still counts at another page zoom", () => {
    // Until traces show which browsers scale deltas by the zoom, both readings count.
    assert.deepEqual(wheelStep(wheel(-2 * MAC_NOTCH), 1.1), {notches: -2})
    assert.deepEqual(wheelStep(wheel(100), 1.25), {px: 100})
  })

  test("deltaMode is read before the deltas", () => {
    const reads = []
    const e = {
      get deltaMode() {
        reads.push("mode")
        return 0
      },
      get deltaY() {
        reads.push("y")
        return MAC_NOTCH
      },
    }
    wheelStep(e)
    assert.equal(reads[0], "mode")
  })
})

describe("wheelZoom", () => {
  test("1.12 per notch, scroll up zooms in", () => {
    near(wheelZoom({notches: -1}), 1.12)
    near(wheelZoom({notches: 1}), 1 / 1.12)
  })

  test("one event counts at most 4 notches", () => {
    near(wheelZoom({notches: -40}), 1.12 ** 4)
    near(wheelZoom({notches: 40}), 1.12 ** -4)
  })

  test("smooth pixels zoom 2^(px/600), so 100 px reads as a notch", () => {
    near(wheelZoom({px: -600}), 2)
    near(wheelZoom({px: -100}), 1.1225, 1e-4)
    near(wheelZoom({px: 400}), 2 ** (-400 / 600))
  })

  test("Reverse wheel zoom flips notches and pixels", () => {
    near(wheelZoom({notches: -1}, true), 1 / 1.12)
    near(wheelZoom({px: -600}, true), 0.5)
  })

  test("a notch in and a notch out cancel", () => {
    near(wheelZoom(wheelStep(wheel(-100))) * wheelZoom(wheelStep(wheel(100))), 1)
    near(wheelZoom(wheelStep(wheel(-MAC_NOTCH))) * wheelZoom(wheelStep(wheel(MAC_NOTCH))), 1)
  })
})

describe("wheelPinch", () => {
  test("ctrl+wheel without Control held is a pinch, 1:1 with the fingers", () => {
    near(wheelPinch(wheel(-10, {ctrlKey: true}), false), Math.exp(0.1))
    near(wheelPinch(wheel(2.5, {ctrlKey: true}), false), Math.exp(-0.025))
  })

  test("Control held, LINE mode, a big delta or no ctrlKey is not a pinch", () => {
    assert.equal(wheelPinch(wheel(-10, {ctrlKey: true}), true), null)
    assert.equal(wheelPinch(wheel(-3, {ctrlKey: true, deltaMode: 1}), false), null)
    assert.equal(wheelPinch(wheel(-60, {ctrlKey: true}), false), null)
    assert.equal(wheelPinch(wheel(-10), false), null)
  })

  test("smart zoom (deltaY 0) scales by 1", () => {
    assert.equal(wheelPinch(wheel(0, {ctrlKey: true}), false), 1)
  })
})

test("pageZoom picks devicePixelRatio over 1 or 2, whichever is nearest 1", () => {
  assert.equal(pageZoom(1), 1)
  assert.equal(pageZoom(2), 1)
  near(pageZoom(2.2), 1.1)
  near(pageZoom(1.8), 0.9)
  near(pageZoom(2.5), 1.25)
  near(pageZoom(1.1), 1.1)
})

describe("twoFingerSolveInputs", () => {
  const start = {a: [100, 200], b: [160, 200]}
  const gates = {pan: 8, pinch: 0.07}

  test("nothing applies inside the gates", () => {
    const r = twoFingerSolveInputs(start, {a: [103, 202], b: [165, 201]}, gates)
    assert.deepEqual(r.pan, [0, 0])
    assert.equal(r.scale, 1)
    assert.deepEqual(r.latched, {pan: false, pinch: false, twist: false})
  })

  test("past the pan gate the full midpoint motion applies", () => {
    const r = twoFingerSolveInputs(start, {a: [110, 200], b: [170, 200]}, gates)
    assert.deepEqual(r.pan, [10, 0])
    assert.equal(r.scale, 1)
    assert.ok(r.latched.pan)
  })

  test("past the pinch gate the full ratio since the start applies", () => {
    const r = twoFingerSolveInputs(start, {a: [70, 200], b: [190, 200]}, gates)
    near(r.scale, 2)
    assert.deepEqual(r.pan, [0, 0])
  })

  test("a latched gate stays latched when the fingers come back", () => {
    const first = twoFingerSolveInputs(start, {a: [90, 200], b: [170, 200]}, gates)
    const back = twoFingerSolveInputs(start, {a: [99, 200], b: [161, 200]}, {...gates, latched: first.latched})
    assert.ok(back.latched.pinch)
    near(back.scale, 62 / 60)
  })

  test("the result doesn't depend on the path or which finger moved first", () => {
    const end = {a: [80, 240], b: [200, 250]}
    let latched = {}
    for (const step of [{a: [100, 200], b: [200, 250]}, {a: [80, 240], b: [160, 200]}, end]) latched = twoFingerSolveInputs(start, step, {...gates, latched}).latched
    assert.deepEqual(twoFingerSolveInputs(start, end, {...gates, latched}), twoFingerSolveInputs(start, end, gates))
  })

  const rad = deg => (deg * Math.PI) / 180
  // The fingers `span` px apart about (130, 200), turned `deg` clockwise on screen.
  const turn = (deg, span = 60) => {
    const [c, s] = [(span / 2) * Math.cos(rad(deg)), (span / 2) * Math.sin(rad(deg))]
    return {a: [130 - c, 200 - s], b: [130 + c, 200 + s]}
  }
  const twist = {...gates, twist: rad(12)}

  test("twist latches past its gate, clockwise positive; left out, it never does", () => {
    assert.equal(twoFingerSolveInputs(start, turn(8), twist).twist, 0)
    near(twoFingerSolveInputs(start, turn(20), twist).twist, rad(20))
    near(twoFingerSolveInputs(start, turn(-20), twist).twist, rad(-20))
    assert.equal(twoFingerSolveInputs(start, turn(30), gates).twist, 0)
  })

  test("once latched, twist applies the whole angle since the start, back under the gate too", () => {
    const past = twoFingerSolveInputs(start, turn(15), twist)
    assert.ok(past.latched.twist)
    near(twoFingerSolveInputs(start, turn(5), {...twist, latched: past.latched}).twist, rad(5))
  })

  test("a pinch whose fingers wander 8° zooms and doesn't twist", () => {
    let latched = {}
    for (let i = 1; i <= 12; i++) {
      const r = twoFingerSolveInputs(start, turn((8 * i) / 12, 60 + (60 * i) / 12), {...twist, latched})
      latched = r.latched
      assert.equal(r.twist, 0)
    }
    const end = twoFingerSolveInputs(start, turn(8, 120), {...twist, latched})
    near(end.scale, 2)
    assert.deepEqual(end.latched, {pan: false, pinch: true, twist: false})
  })

  test("a level pair with the right finger first doesn't twist on a 1 px wobble", () => {
    // Its angle sits at ±180°, where a pixel flips the sign: only the wrap keeps it small.
    const right = {a: [160, 200], b: [100, 200]}
    for (const by of [199, 201]) assert.equal(twoFingerSolveInputs(right, {a: [160, 200], b: [100, by]}, twist).latched.twist, false)
  })

  test("pan, pinch and twist latch on their own and apply together", () => {
    const now = turn(30, 100)
    for (const p of [now.a, now.b]) p[0] += 40
    const r = twoFingerSolveInputs(start, now, twist)
    assert.deepEqual(r.latched, {pan: true, pinch: true, twist: true})
    near(r.twist, rad(30))
    near(r.scale, 100 / 60)
    assert.deepEqual(r.pan, [40, 0])
  })
})

describe("TapTracker", () => {
  test("a second click within 300 ms and 24 px is a double", () => {
    const t = new TapTracker()
    assert.equal(t.tap(100, 100, 0), "single")
    assert.equal(t.tap(110, 105, 250), "double")
    // A double is used up: the next click starts a new pair.
    assert.equal(t.tap(110, 105, 400), "single")
  })

  test("too late or too far is two singles", () => {
    const t = new TapTracker()
    t.tap(100, 100, 0)
    assert.equal(t.tap(100, 100, 301), "single")
    assert.equal(t.tap(130, 100, 400), "single")
    assert.equal(t.tap(131, 100, 500), "double")
  })

  test("a tap on a gizmo handle never counts", () => {
    const t = new TapTracker()
    t.tap(100, 100, 0)
    assert.equal(t.tap(100, 100, 100, {handle: true}), "single")
    assert.equal(t.tap(100, 100, 200), "single")
    t.tap(100, 100, 1000, {handle: true})
    assert.equal(t.tap(100, 100, 1100), "single")
  })

  test("pending says whether a press would complete a double", () => {
    const t = new TapTracker()
    assert.equal(t.pending(100, 100, 0), false)
    t.tap(100, 100, 0)
    assert.ok(t.pending(105, 100, 200))
    assert.equal(t.pending(105, 100, 400), false)
    assert.equal(t.pending(130, 100, 200), false)
  })

  test("a reset forgets a first tap, so a drag between taps breaks the pair", () => {
    const t = new TapTracker()
    t.tap(100, 100, 0)
    t.reset()
    assert.equal(t.pending(100, 100, 100), false)
    assert.equal(t.tap(100, 100, 150), "single")
  })

  test("two fingers down within 150 ms and up within 300 ms are a two-finger tap about their midpoint", () => {
    const t = new TapTracker()
    t.down(1, 100, 100, 0)
    t.down(2, 160, 100, 120)
    t.move(1, 102, 101)
    assert.equal(t.up(1, 102, 101, 200), null)
    assert.deepEqual(t.up(2, 160, 100, 280), [130, 100])
  })

  test("a late second finger, a late lift, a pinch or a drag is not", () => {
    const run = (downs, moves, ups) => {
      const t = new TapTracker()
      for (const d of downs) t.down(...d)
      for (const m of moves) t.move(...m)
      return ups.map(u => t.up(...u)).pop()
    }
    assert.equal(run([[1, 100, 100, 0], [2, 160, 100, 160]], [], [[1, 100, 100, 200], [2, 160, 100, 220]]), null)
    assert.equal(run([[1, 100, 100, 0], [2, 160, 100, 50]], [], [[1, 100, 100, 200], [2, 160, 100, 320]]), null)
    assert.equal(run([[1, 100, 100, 0], [2, 160, 100, 50]], [[2, 170, 100]], [[1, 100, 100, 200], [2, 170, 100, 250]]), null)
    assert.equal(run([[1, 100, 100, 0], [2, 160, 100, 50]], [[1, 109, 100], [2, 169, 100]], [[1, 109, 100, 200], [2, 169, 100, 250]]), null)
    assert.equal(run([[1, 100, 100, 0], [2, 160, 100, 50], [3, 200, 100, 60]], [], [[1, 100, 100, 200], [2, 160, 100, 210], [3, 200, 100, 220]]), null)
  })

  test("one finger is not a two-finger tap, and the next pair starts fresh", () => {
    const t = new TapTracker()
    t.down(1, 100, 100, 0)
    assert.equal(t.up(1, 100, 100, 80), null)
    t.down(2, 100, 100, 1000)
    t.down(3, 150, 100, 1040)
    t.up(2, 100, 100, 1100)
    assert.deepEqual(t.up(3, 150, 100, 1150), [125, 100])
  })

  test("only the default scheme zooms out on a two-finger tap", () => {
    assert.equal(SCHEMES.default.twoFingerTap, true)
    assert.equal(SCHEMES.paint.twoFingerTap, false)
  })
})

describe("double-tap-drag", () => {
  test("the first 8 px decide: mostly up or down zooms, mostly sideways turns", () => {
    assert.equal(tapDragKind(2, 9), "zoom")
    assert.equal(tapDragKind(-3, -8), "zoom")
    assert.equal(tapDragKind(9, 2), "orbit")
    assert.equal(tapDragKind(-8, 6), "orbit")
    // A drag at 45° turns.
    assert.equal(tapDragKind(6, 6), "orbit")
  })

  test("up zooms in, 2x per 200 px; down zooms out", () => {
    near(dragZoom(-200), 2)
    near(dragZoom(200), 0.5)
    near(1 / dragZoom(80), 1.3195, 1e-4)
    // Steps multiply to the whole drag, so the moves' timing doesn't matter.
    near(dragZoom(30) * dragZoom(50), dragZoom(80))
  })
})

describe("Velocity", () => {
  test("measures over the last 60 ms", () => {
    const v = new Velocity()
    for (let t = 0; t <= 200; t += 10) v.add(t < 140 ? 0 : (t - 140) * 2, 0, t)
    const [vx, vy] = v.get()
    near(vx, 2)
    near(vy, 0)
  })

  test("a single sample or a pause reads as still", () => {
    const v = new Velocity()
    v.add(0, 0, 0)
    assert.deepEqual(v.get(), [0, 0])
    v.add(0, 0, 100)
    assert.deepEqual(v.get(), [0, 0])
  })

  test("a drag that slows before the release reads slow", () => {
    const v = new Velocity()
    // 1 px/ms for 150 ms, then 0.1 px/ms for the last 96 ms.
    for (let t = 0; t <= 150; t += 15) v.add(t, 0, t)
    for (let t = 166; t <= 246; t += 16) v.add(150 + (t - 150) * 0.1, 0, t)
    const [vx] = v.get()
    assert.ok(Math.abs(vx - 0.1) < 1e-9, `${vx}`)
  })

  test("the release sample counts: lifting a still finger reads as still", () => {
    const v = new Velocity()
    for (let t = 0; t <= 100; t += 10) v.add(t * 2, 0, t)
    v.add(200, 0, 170)
    assert.deepEqual(v.get(), [0, 0])
  })
})

describe("touch coast", () => {
  test("starts at v - 0.25 px/ms along the flick and decays as e^(-t/100 ms)", () => {
    const c = coastFrom([0.6, -0.8])
    near(c.v[0], 0.45)
    near(c.v[1], -0.6)
    // After 100 ms it has gone 63% of v0·τ, and the full v0·τ less its tail at the end.
    near(Math.hypot(...coastAt(c, 100)), 0.75 * 100 * (1 - Math.exp(-1)))
    near(c.ms, 100 * Math.log(0.75 / 0.02))
    near(Math.hypot(...coastAt(c, 5000)), Math.hypot(...coastAt(c, c.ms)))
  })

  test("a slow release doesn't coast, and the coast stops at 600 ms", () => {
    assert.equal(coastFrom([0.25, 0]), null)
    assert.equal(coastFrom([0.26, 0]), null)
    assert.equal(coastFrom([0, 0]), null)
    assert.equal(coastFrom([20, 0]).ms, 600)
  })
})

describe("flickStep", () => {
  test("a fast horizontal flick pages: left is the next page, right the one before", () => {
    assert.equal(flickStep([-120, 10], -0.8), 1)
    assert.equal(flickStep([120, -10], 0.8), -1)
  })

  test("a drag that slows before it lifts, a short one, a steep one or a reversal doesn't", () => {
    assert.equal(flickStep([-150, 0], -0.3), 0)
    assert.equal(flickStep([-40, 0], -2), 0)
    assert.equal(flickStep([-100, 60], -1), 0)
    assert.equal(flickStep([-120, 0], 0.9), 0)
  })

  test("0.6 px/ms and 50 px are enough", () => {
    assert.equal(flickStep([50, 0], 0.6), -1)
  })
})

describe("actionFor", () => {
  const none = {}
  test("default: left orbits, middle and right pan, Shift+left pans, Mod+left turns about the spot", () => {
    assert.equal(actionFor("default", 0, none), "orbit")
    assert.equal(actionFor("default", 1, none), "pan")
    assert.equal(actionFor("default", 2, none), "pan")
    assert.equal(actionFor("default", 0, {shift: true}), "pan")
    assert.equal(actionFor("default", 0, {meta: true}), "spot")
    assert.equal(actionFor("default", 0, {ctrl: true}), "spot")
    assert.equal(actionFor("default", 2, {shift: true}), "pan")
    assert.equal(actionFor("default", 2, {ctrl: true}), "pan")
  })

  test("Alt changes nothing", () => {
    assert.equal(actionFor("default", 0, {alt: true}), "orbit")
    assert.equal(actionFor("default", 2, {alt: true}), "pan")
  })

  test("the back and forward buttons do nothing", () => {
    assert.equal(actionFor("default", 3, none), null)
    assert.equal(actionFor("default", 4, none), null)
  })

  test("Mac Ctrl+click is Mod+left in both shapes", () => {
    assert.equal(actionFor("default", 0, {ctrl: true}, "mac"), "spot")
    assert.equal(actionFor("default", 2, {ctrl: true}, "mac"), "spot")
    assert.equal(actionFor("paint", 2, {ctrl: true}, "mac"), "spot")
    // Elsewhere Ctrl+right is a right drag.
    assert.equal(actionFor("default", 2, {ctrl: true}, "other"), "pan")
  })

  test("paint: right orbits, Shift+right pans, Mod+left turns about the spot", () => {
    assert.equal(actionFor("paint", 0, none), "orbit")
    assert.equal(actionFor("paint", 2, none), "orbit")
    assert.equal(actionFor("paint", 2, {shift: true}), "pan")
    assert.equal(actionFor("paint", 1, none), "pan")
    assert.equal(actionFor("paint", 0, {meta: true}), "spot")
  })

  test("an unknown scheme is the default", () => {
    assert.equal(actionFor("nope", 2, none), "pan")
  })
})
