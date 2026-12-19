// What navigation input means, as pure functions with no DOM and no three.js, so node --test
// drives them (assets/viewer-test/nav-input.test.mjs). navigation.js does what they decide.

// Chrome on a Mac builds a wheel notch from NSEvent's delta x 40, and a slow notch is
// ±0.1 of a tick, so a notch arrives as a whole multiple of this.
export const MAC_NOTCH = 4.000244140625
// How far, in notches, a delta may sit from a whole number of them: room for the page
// zoom's rounding, none for a whole-pixel delta (4 px is 6e-5 notches off).
const NOTCH_SLACK = 1e-5
export const NOTCH_ZOOM = 1.12
export const MAX_NOTCHES = 4
// Smooth scrolling zooms 2^(px/600), 1.12 per 100 px, so a 100 px notch reads the same
// as a notch.
const PX_PER_DOUBLING = 600
// Firefox sends 3 lines per notch.
const LINES_PER_NOTCH = 3

// One wheel event as notches (a mouse wheel) or smooth pixels (a trackpad, or a wheel the
// OS smooths). deltaMode is read before the deltas: some browsers change the unit on
// whichever is read first (MDN).
export function wheelStep(e, pageZoom = 1) {
  const mode = e.deltaMode
  const dy = e.deltaY
  if (mode === 1) return {notches: dy / LINES_PER_NOTCH}
  if (mode === 2) return {notches: dy}
  // Whether a browser scales deltas by the page zoom awaits real traces (camera-nav spec
  // 4.1), so a notch counts either way. The match is tight: WebKit rounds trackpad deltas
  // to whole pixels, and 4 px is only 0.006% off a notch.
  for (const z of pageZoom === 1 ? [1] : [pageZoom, 1]) {
    const k = Math.abs(dy * z) / MAC_NOTCH
    const n = Math.round(k)
    if (n >= 1 && Math.abs(k - n) <= NOTCH_SLACK) return {notches: Math.sign(dy) * n}
  }
  return {px: dy}
}

// The zoom a wheel step asks for, > 1 in. Scrolling down (deltaY > 0) zooms out, unless
// the "Reverse wheel zoom" setting flips it. One event counts at most 4 notches.
export function wheelZoom(step, reverse = false) {
  const sign = reverse ? 1 : -1
  if (step.notches != null) return NOTCH_ZOOM ** (sign * clamp(step.notches, -MAX_NOTCHES, MAX_NOTCHES))
  return 2 ** ((sign * step.px) / PX_PER_DOUBLING)
}

// A trackpad pinch arrives as ctrl+wheel with Control not physically held: Chromium sends
// deltaY = -100 ln(scale). The pinch's scale, or null when the event isn't one. A real
// Ctrl+wheel is Mod+wheel, so a wrong guess only changes the rate.
export function wheelPinch(e, ctrlHeld) {
  if (!e.ctrlKey || ctrlHeld || e.deltaMode !== 0 || Math.abs(e.deltaY) >= 50) return null
  return Math.exp(-e.deltaY / 100)
}

// The browser zoom, for the notch test: devicePixelRatio over the screen's own 1 or 2,
// whichever leaves it nearest 1.
export function pageZoom(dpr = 1) {
  return Math.abs(dpr / 2 - 1) < Math.abs(dpr - 1) ? dpr / 2 : dpr
}

// Two fingers, absolute: what the gesture asks for since it began. start and now are
// {a: [x, y], b: [x, y]}; gates are {pan: px, pinch: ratio, twist: radians (left out, no
// twist), latched}. A term starts once its gate is crossed and then applies its full
// amount since the start, so nothing jumps and nothing accumulates.
export function twoFingerSolveInputs(start, now, gates) {
  const m0 = mid(start)
  const m1 = mid(now)
  const pan = [m1[0] - m0[0], m1[1] - m0[1]]
  const span0 = span(start)
  const scale = span0 > 0 ? span(now) / span0 : 1
  const twist = wrap(angle(now) - angle(start))
  const was = gates.latched || {}
  const latched = {
    pan: !!was.pan || Math.hypot(...pan) > gates.pan,
    pinch: !!was.pinch || Math.abs(scale - 1) > gates.pinch,
    twist: gates.twist != null && (!!was.twist || Math.abs(twist) > gates.twist),
  }
  return {pan: latched.pan ? pan : [0, 0], scale: latched.pinch ? scale : 1, twist: latched.twist ? twist : 0, mid: m1, latched}
}

export const TAP = {doubleMs: 300, doublePx: 24, twoDownMs: 150, twoUpMs: 300, twoSlop: 8}

// Double-click and double-tap from finished taps, and the two-finger tap from raw touches.
export class TapTracker {
  constructor(options = {}) {
    this.o = {...TAP, ...options}
    this.last = null
    this.two = null
  }

  // A finished tap or click at (x, y), time t (ms): "double" when it is the second of a
  // pair, within doubleMs and doublePx of the first, else "single". A contact that landed
  // on a gizmo handle never counts as either half.
  tap(x, y, t, {handle = false} = {}) {
    const first = this.last
    this.last = null
    if (handle) return "single"
    if (first && this.near(first, x, y, t)) return "double"
    this.last = {x, y, t}
    return "single"
  }

  // Whether a press at (x, y), time t, would be the second tap of a pair (double-tap-drag).
  pending(x, y, t) {
    return !!this.last && this.near(this.last, x, y, t)
  }

  near(first, x, y, t) {
    return t - first.t <= this.o.doubleMs && Math.hypot(x - first.x, y - first.y) <= this.o.doublePx
  }

  reset() {
    this.last = null
    this.two = null
  }

  // Two-finger tap: both fingers down within twoDownMs and up within twoUpMs of the first
  // down, the midpoint and span each moving under twoSlop px. Feed every touch down, move
  // and up; up() returns the fingers' first midpoint on the lift that completes one, and
  // null on every other.
  down(id, x, y, t) {
    const g = (this.two ||= {t0: t, from: new Map(), at: new Map(), down: new Set(), ok: true})
    if (g.from.size >= 2 || t - g.t0 > this.o.twoDownMs) g.ok = false
    g.from.set(id, [x, y])
    g.at.set(id, [x, y])
    g.down.add(id)
  }

  move(id, x, y) {
    const g = this.two
    if (!g || !g.down.has(id)) return
    g.at.set(id, [x, y])
    if (g.from.size !== 2) return
    const [a0, b0] = g.from.values()
    const [a1, b1] = g.at.values()
    const was = {a: a0, b: b0}
    const now = {a: a1, b: b1}
    const m0 = mid(was)
    const m1 = mid(now)
    if (Math.hypot(m1[0] - m0[0], m1[1] - m0[1]) >= this.o.twoSlop || Math.abs(span(now) - span(was)) >= this.o.twoSlop) g.ok = false
  }

  up(id, x, y, t) {
    const g = this.two
    if (!g || !g.down.has(id)) return null
    this.move(id, x, y)
    g.down.delete(id)
    if (t - g.t0 > this.o.twoUpMs) g.ok = false
    if (g.down.size) return null
    this.two = null
    if (!g.ok || g.from.size !== 2) return null
    const [a, b] = g.from.values()
    return mid({a, b})
  }
}

// A double-tap's second contact that drags: its first 8 px decide. Mostly up or down zooms
// about the tapped point, mostly sideways turns.
export function tapDragKind(dx, dy) {
  return Math.abs(dy) > Math.abs(dx) ? "zoom" : "orbit"
}

// The zoom of a double-tap-drag dy px down, > 1 in: up zooms in, 2x per 200 px (Apple Maps).
const DRAG_ZOOM_PX = 200
export function dragZoom(dy) {
  return 2 ** (-dy / DRAG_ZOOM_PX)
}

// Velocity over the last 60 ms, in px per ms.
export class Velocity {
  constructor(ms = 60) {
    this.ms = ms
    this.samples = []
  }

  add(x, y, t) {
    this.samples.push([x, y, t])
    while (this.samples.length > 2 && t - this.samples[1][2] >= this.ms) this.samples.shift()
  }

  get() {
    const s = this.samples
    if (s.length < 2) return [0, 0]
    const [x1, y1, t1] = s[s.length - 1]
    const [x0, y0, t0] = s.find(p => t1 - p[2] <= this.ms) || s[0]
    const dt = t1 - t0
    return dt > 0 ? [(x1 - x0) / dt, (y1 - y0) / dt] : [0, 0]
  }

  reset() {
    this.samples = []
  }
}

// Touch inertia (camera-nav spec 3.5): a flick of v px/ms coasts on from |v| - 0.25 px/ms,
// so it grows from nothing, and decays as e^(-t/100 ms) until it is under 0.02 px/ms or
// 600 ms have passed. A function of time, so 60 Hz and 120 Hz draw the same coast.
const COAST_LOSS = 0.25
const COAST_TAU_MS = 100
const COAST_STOP = 0.02
const COAST_MAX_MS = 600

// The coast after a release at v = [vx, vy] px/ms: {v, ms}, or null when too slow to coast.
export function coastFrom([vx, vy]) {
  const speed = Math.hypot(vx, vy)
  const v0 = speed - COAST_LOSS
  if (!(v0 > COAST_STOP)) return null
  return {v: [(vx * v0) / speed, (vy * v0) / speed], ms: Math.min(COAST_MAX_MS, COAST_TAU_MS * Math.log(v0 / COAST_STOP))}
}

// How far a coast has carried t ms after the release, [x, y] px. It stops at c.ms.
export function coastAt(c, t) {
  const s = COAST_TAU_MS * (1 - Math.exp(-clamp(t, 0, c.ms) / COAST_TAU_MS))
  return [c.v[0] * s, c.v[1] * s]
}

// Print mode and the guide turn a page on a touch flick: still at least 0.6 px/ms across
// at the release, 50 px across in all and more than twice as far across as down, so a
// drag that slows before it lifts never pages. 1 is the next page (a flick to the left),
// -1 the one before, 0 none.
const FLICK_PX_MS = 0.6
const FLICK_PX = 50
export function flickStep([dx, dy], vx) {
  if (Math.abs(dx) < FLICK_PX || Math.abs(dx) <= 2 * Math.abs(dy) || vx * Math.sign(dx) < FLICK_PX_MS) return 0
  return dx < 0 ? 1 : -1
}

// What each press does, per scheme (camera-nav spec 2.1 and 5.1). Paint modes paint with
// the left button and one finger, so they turn with the right button and two fingers;
// Shift+right still pans there, and a two-finger tap does nothing.
export const SCHEMES = {
  default: {left: "orbit", middle: "pan", right: "pan", twoFingers: "pan", twoFingerTap: true},
  paint: {left: "orbit", middle: "pan", right: "orbit", twoFingers: "orbit", twoFingerTap: false},
}

// A mouse press as "orbit", "spot" (orbit about the exact point under the pointer), "pan"
// or null (the back and forward buttons). mods are {shift, ctrl, meta, alt}; Alt changes
// nothing. macOS turns Ctrl+click into a secondary click, reported as button 0 or as
// button 2 with ctrlKey: on a Mac both are Mod+left.
export function actionFor(scheme, button, mods = {}, platform = "other") {
  const s = SCHEMES[scheme] || SCHEMES.default
  if (button === 2 && mods.ctrl && platform === "mac") button = 0
  if (button === 0) return mods.shift ? "pan" : mods.ctrl || mods.meta ? "spot" : s.left
  if (button === 1) return s.middle
  if (button === 2) return mods.shift ? "pan" : s.right
  return null
}

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v))
const mid = ({a, b}) => [(a[0] + b[0]) / 2, (a[1] + b[1]) / 2]
const span = ({a, b}) => Math.hypot(b[0] - a[0], b[1] - a[1])
// Screen y points down, so a positive angle is clockwise on screen.
const angle = ({a, b}) => Math.atan2(b[1] - a[1], b[0] - a[0])
const wrap = a => Math.atan2(Math.sin(a), Math.cos(a))
