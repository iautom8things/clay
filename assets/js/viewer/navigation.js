import * as THREE from "three"
import {SCHEMES, TapTracker, Velocity, actionFor, coastAt, coastFrom, dragZoom, flickStep, pageZoom, tapDragKind, twoFingerSolveInputs, wheelPinch, wheelStep, wheelZoom} from "./nav_input.js"

// Camera navigation (the camera-nav spec): a turntable orbit about a pivot picked once per
// gesture, a pan that keeps the grabbed point under the pointer, and a zoom about the point
// under the pointer that dollies in to 1.1 D, then magnifies (camera.zoom), so the camera
// never enters the model. D is the diagonal of the content box.
//
// What the viewer and the modes use:
// - the pose: target, pose(), setPose(), placement() for a pose the viewer asks for,
//   rotateSpeed (touch) and maxDistance;
// - moves: orbitBy(), zoomAt(), freeCentre(), stopCoast(), forgetPivot(), and update()
//   once per drawn frame, which applies the pointer moves and the coast;
// - input: enabled, useScheme() and claim() for modes, moved() and taps for the viewer's
//   clicks and taps, settings and setting() for Reverse wheel zoom, touchLike() and coarse;
// - state: gesture, gesturing and inputAt, which a viewer tween yields to; depth() and
//   inFree() for the Fit chip; placeMarker() per frame;
// - events: "start" on a gesture's first camera move, so a bare click leaves the view
//   fitted; "end" when a gesture or coast is over, and again once the last finger that
//   moved the camera lifts; "change" for every other camera write; "flick" (Print mode,
//   the guide) and "tapdrag".
// On a phone it adds Maps' gestures: twist, double-tap-drag, two-finger tap and a coast
// after a flick (spec P3).

const Z = new THREE.Vector3(0, 0, 1)
// Mouse and trackpad drags turn 0.8° per px, Bambu's TRACKBALLSIZE, whatever the view's size.
const MOUSE_RAD = THREE.MathUtils.degToRad(0.8)
const SLOP = {mouse: 3, touch: 8}
const PINCH_GATE = 0.07
// A twist starts once the fingers have turned 12°, then catches up over 100 ms.
const TWIST_GATE = THREE.MathUtils.degToRad(12)
const CATCH_UP_MS = 100
// A two-finger pan coasts only when both fingers lift within this of each other.
const LIFT_MS = 50
// The camera keeps this many content diagonals from a zoom's anchor and an orbit's pivot.
const NEAREST = 1.1
const MAX_ZOOM = 250
const MAX_EL = THREE.MathUtils.degToRad(89.9)
// A run of wheel events holds one anchor while the gaps stay under WHEEL_GAP_MS and the
// pointer moves no more than WHEEL_PX between events.
const WHEEL_GAP_MS = 400
const WHEEL_PX = 4
// A line of a LINE-mode Shift+wheel, as a pan.
const LINE_PX = 16
// "Fully in view": inside the free rect grown by this share of it on each side.
const SLACK = 0.1
// A coarse pointer's pivot marker stays this long after the finger lifts off it.
const MARKER_STAY_MS = 600
const KEY_MS = 160
// Double-click, double-tap and two-finger tap zooms.
const ZOOM_MS = 250
const SETTINGS = "clay:navigation"

export class Navigation extends THREE.EventDispatcher {
  // pick(x, y, {coarse}) → {point, entry} or null; boxes() → {content, selection,
  // partOf(hit)}; freeRect() as Viewer.freeRect; animateTo(position, target, zoom, ms) eases
  // there; requestRender() asks for a frame; paging() says a touch flick turns a page
  // (Print mode, the guide), so it fires "flick" instead of coasting.
  constructor({camera, canvas, root, transform, pick, boxes, freeRect, reduceMotion, requestRender, animateTo, paging = () => false}) {
    super()
    Object.assign(this, {camera, canvas, root, transform, pick, boxes, freeRect, reduceMotion, requestRender, animateTo, paging})
    // The pose maths turn about world Z and lookAt() rolls by camera.up: they must agree.
    camera.up.set(0, 0, 1)
    this.target = new THREE.Vector3()
    this.rotateSpeed = 1
    this.maxDistance = Infinity
    // The pivot of the last turn and how it was chosen: "selection", "content", "part",
    // "surface", "last" or "ray".
    this.pivot = null
    this.pivotSource = null
    // Where step 6 of the pivot rule turns when nothing else applies; null is the content's middle.
    this.lastPivot = null
    this.scheme = "default"
    this.settings = {reverseWheel: false, ...readSettings()}
    this.on = true
    this.pointers = new Map()
    this.claims = new Set()
    this.movers = new Set()
    this.gesture = null
    // Double-click, double-tap and the two-finger tap; the viewer feeds it finished taps.
    this.taps = new TapTracker()
    // A flick's coast, and a two-finger pan waiting for its second finger to lift.
    this.coast = null
    this.lift = null
    // An "end" sent while a finger that moved the camera was still down (ended()).
    this.owed = false
    this.wheelRun = null
    this.safari = null
    this.ctrlHeld = false
    this.dirty = false
    this.inputAt = 0
    this.zoomSeen = camera.zoom
    this.mac = /mac|iphone|ipad/i.test(navigator.userAgentData?.platform || navigator.platform || "")
    this.coarse = window.matchMedia("(pointer: coarse)")
    this.marker = document.createElement("div")
    this.marker.className = "cv-pivot"
    this.marker.setAttribute("aria-hidden", "true")
    root.append(this.marker)
    this.unbind = new AbortController()
    this.bind()
  }

  get enabled() {
    return this.on
  }

  // Off ends the gesture where it is and keeps following the pointers; back on, pointers
  // still down start afresh from where they are.
  set enabled(on) {
    on = !!on
    if (on === this.on) return
    this.on = on
    if (!on) return this.stop()
    for (const p of this.pointers.values()) {
      this.restart(p)
      if (!p.touch) this.prepare(p)
    }
    this.regroup()
  }

  // A gesture has moved the camera and isn't over yet: its coast, a two-finger pan waiting
  // for its second finger, and every finger still down after one that moved the camera,
  // since a finger landing or lifting ends one gesture and may start another.
  get gesturing() {
    return !!(this.gesture?.started || this.wheelRun?.started || this.safari?.started || this.coast || this.lift || this.touching(p => this.movers.has(p.id)))
  }

  touching(which = () => true) {
    for (const p of this.pointers.values()) if (p.touch && which(p)) return true
    return false
  }

  // A gesture, a coast or a computed move is over. The viewer runs what waits for the
  // user (a refit, the Fit chip) on "end" once nothing is gesturing; until then the "end"
  // is owed, and the last finger's lift says it again.
  ended() {
    this.dispatchEvent({type: "end"})
    this.owed = this.gesturing
  }

  useScheme(name) {
    this.scheme = SCHEMES[name] ? name : "default"
  }

  // A mode takes this press, so it never starts navigation. Honoured until the press
  // crosses the slop. Two-finger gestures don't ask.
  claim(pointerId) {
    this.claims.add(pointerId)
  }

  // Whether navigation moved the camera for this pointer's last press: its release is no click.
  moved(pointerId) {
    return this.movers.has(pointerId)
  }

  setting(key, value) {
    this.settings[key] = value
    try {
      localStorage.setItem(SETTINGS, JSON.stringify(this.settings))
    } catch {}
  }

  // Applies this frame's pointer moves and the coast at time `now`; the caller is drawing
  // the frame. True while the camera keeps moving on its own: a coast, or a twist still
  // catching up with the fingers.
  update(now = performance.now()) {
    if (this.dirty || this.gesture?.easing) this.apply(now)
    const coasting = this.glide(now)
    this.sync()
    return coasting || !!this.gesture?.easing
  }

  // Ends the gesture where it is, with nothing more applied and no coast; pointers still
  // down stay idle until they lift.
  stop() {
    this.lift = null
    this.stopCoast()
    this.finish(true)
    for (const p of this.pointers.values()) p.ready = false
  }

  // Ends a coast where it is: a press, a tween or navigation turned off.
  stopCoast() {
    if (!this.coast) return
    this.coast = null
    this.ended()
  }

  // The next turn with nothing else to go by goes about the content's middle again.
  forgetPivot() {
    this.lastPivot = null
  }

  dispose() {
    this.unbind.abort()
    clearTimeout(this.markerTimer)
    clearTimeout(this.wheelRun?.timer)
    this.marker.remove()
  }

  // ---- Moves the viewer asks for -------------------------------------------------------

  // Where a requested pose lands. Closer than 1.1 D to its target, the camera backs off to
  // 1.1 D and magnifies to match, so the framing holds and the camera stays out of the model.
  placement(position, target, zoom = 1) {
    const D = this.diagonal()
    const d = position.distanceTo(target)
    const s = D && d > 0 && d < NEAREST * D ? (NEAREST * D) / d : 1
    return {position: target.clone().addScaledVector(position.clone().sub(target), s), target: target.clone(), zoom: clamp(zoom * s, 1, MAX_ZOOM)}
  }

  // Turns by (dAz, dEl) radians, azimuth about world Z and elevation upwards, about the
  // pivot at the free rect's centre. An animated move eases from `from`.
  orbitBy(dAz, dEl, {animate = false, ms = KEY_MS, from = this.pose()} = {}) {
    const pivot = this.pivotAt(...this.freeCentre())
    this.orbitAbout(pivot.point, dAz, dEl)
    this.remember(pivot)
    this.land(from, animate, ms)
  }

  // Zooms by m (> 1 in) about the point under (x, y), client px: the keys, a double-click
  // and the Views menu.
  zoomAt(x, y, m, {animate = false, ms = ZOOM_MS, coarse = false, from = this.pose()} = {}) {
    this.zoomAbout(this.anchorAt(x, y, coarse), m)
    this.land(from, animate, ms)
  }

  freeCentre() {
    const f = this.freeRect()
    const r = this.canvas.getBoundingClientRect()
    return [r.left + ((f.cx + 1) / 2) * r.width, r.top + ((1 - f.cy) / 2) * r.height]
  }

  // A computed move: drawn at once, or eased there from `from`.
  land(from, animate, ms) {
    this.dispatchEvent({type: "start"})
    if (animate && this.animateTo && !this.reduceMotion?.matches) {
      const to = this.pose()
      this.setPose(from)
      this.animateTo(to.position, to.target, to.zoom, ms)
    } else this.changed()
    this.ended()
  }

  // ---- Pointers ------------------------------------------------------------------------

  bind() {
    const opts = {signal: this.unbind.signal}
    const c = this.canvas
    // The coast guard hears every press before anything else does (the viewer constructs
    // navigation before any mode).
    this.root.addEventListener("pointerdown", e => this.guard(e), {...opts, capture: true})
    c.addEventListener("pointerdown", e => this.down(e), opts)
    c.addEventListener("pointermove", e => this.move(e), opts)
    c.addEventListener("pointerup", e => this.up(e), opts)
    c.addEventListener("pointercancel", e => this.up(e), opts)
    c.addEventListener("lostpointercapture", e => this.up(e), opts)
    // OrbitControls did this; right-drag pans, and macOS Ctrl+click turns.
    c.addEventListener("contextmenu", e => e.preventDefault(), opts)
    // The back and forward buttons would leave the project.
    c.addEventListener("auxclick", e => e.button > 2 && e.preventDefault(), opts)
    c.addEventListener("wheel", e => this.wheel(e), {...opts, passive: false})
    for (const type of ["gesturestart", "gesturechange", "gestureend"]) this.root.addEventListener(type, e => this.safariGesture(e), opts)
    // A claim lasts one press, even one whose release never reaches the canvas.
    for (const type of ["pointerup", "pointercancel"]) window.addEventListener(type, e => this.claims.delete(e.pointerId), {...opts, capture: true})
    // Physical Control tells a pinch (ctrl+wheel without the key) from Ctrl+wheel. Blur and
    // hiding clear it, so a keyup lost to another window can't leave it stuck.
    window.addEventListener("keydown", e => e.key === "Control" && (this.ctrlHeld = true), opts)
    window.addEventListener("keyup", e => e.key === "Control" && (this.ctrlHeld = false), opts)
    window.addEventListener("blur", () => (this.ctrlHeld = false), opts)
    document.addEventListener("visibilitychange", () => (this.ctrlHeld = false), opts)
  }

  touchLike(e) {
    return e.pointerType === "touch" || (e.pointerType === "pen" && this.coarse.matches)
  }

  // A press that lands during a coast stops it at once. On the canvas it is navigation's
  // alone: never a tap, a double-tap's first tap or a mode's press, though past the slop
  // it starts a gesture of its own. It goes down before the coast's "end", so the viewer
  // waits for it to lift.
  guard(e) {
    if (!this.coast) return
    if (e.target !== this.canvas) return this.stopCoast()
    e.stopImmediatePropagation()
    this.down(e, true)
    this.stopCoast()
  }

  down(e, guarded = false) {
    this.ctrlHeld = e.ctrlKey
    if (e.button > 2) return e.preventDefault()
    const now = performance.now()
    const touch = this.touchLike(e)
    this.lift = null
    // A mouse only goes down with no button held, so a mouse press still here lost its release.
    if (!touch) for (const p of this.pointers.values()) if (!p.touch) this.drop(p)
    const solo = touch && ![...this.pointers.values()].some(p => p.touch)
    const p = {id: e.pointerId, touch, solo, x: e.clientX, y: e.clientY, button: e.button, mods: {shift: e.shiftKey, ctrl: e.ctrlKey, meta: e.metaKey, alt: e.altKey}}
    // TransformControls hears the press first: a handle under it is the gizmo's.
    p.gizmo = this.transform.dragging || this.transform.axis !== null
    if (touch) {
      p.vel = new Velocity()
      p.vel.add(p.x, p.y, now)
      // The second contact of a double-tap: a drag up or down zooms. A handle is the gizmo's.
      p.second = solo && !guarded && !p.gizmo && this.taps.pending(p.x, p.y, now)
      if (!guarded) this.taps.down(p.id, p.x, p.y, now)
    }
    this.pointers.set(p.id, p)
    if (guarded) this.movers.add(p.id)
    else this.movers.delete(p.id)
    this.restart(p)
    if (touch) this.regroup()
    else this.prepare(p)
  }

  move(e) {
    this.ctrlHeld = e.ctrlKey
    this.hover = [e.clientX, e.clientY]
    const p = this.pointers.get(e.pointerId)
    if (!p) return
    const now = performance.now()
    p.x = e.clientX
    p.y = e.clientY
    if (p.touch) {
      p.vel.add(p.x, p.y, now)
      this.taps.move(p.id, p.x, p.y)
    }
    const g = this.gesture
    if (g?.ids.includes(p.id)) {
      if (g.kind === "two") g.vel.add(...this.midpoint(g), now)
      this.dirty = true
      return this.requestRender()
    }
    if (!g && p.ready && !this.claims.has(p.id) && Math.hypot(p.x - p.x0, p.y - p.y0) > (p.touch ? SLOP.touch : SLOP.mouse)) this.begin(p)
  }

  up(e) {
    // The back and forward buttons go back a page on their release unless it is prevented.
    if (e.button > 2) return e.preventDefault()
    const p = this.pointers.get(e.pointerId)
    if (!p) return
    const now = performance.now()
    const cancel = e.type === "pointercancel"
    const g = this.gesture
    let after = null
    if (e.type === "pointerup") {
      p.x = e.clientX
      p.y = e.clientY
      if (g?.ids.includes(p.id)) this.dirty = true
      if (p.touch) {
        p.vel.add(p.x, p.y, now)
        // The last moves land first: a flick whose slop crossing and lift share a frame has
        // started by then, so it still coasts or turns the page.
        if (this.dirty && this.apply(now)) this.changed()
        after = this.release(p, g, now)
      }
    } else {
      // A contact that ends without a lift (a cancel, a capture lost) is no tap, and no
      // two-finger pan waits for it.
      this.taps.reset()
      this.lift = null
    }
    this.drop(p, cancel)
    if (p.touch) this.regroup()
    after?.()
    // The hand is off the glass with nothing left moving: the "end" owed since a finger
    // that moved the camera was still down.
    if (p.touch && this.owed && !this.gesturing && !this.touching()) this.ended()
  }

  // What a lifting finger leaves behind once its gesture has ended: a flick turns a page in
  // Print mode and the guide; elsewhere a one-finger turn coasts, and so does a two-finger
  // pan whose fingers lift within LIFT_MS of each other. A pinch or twist never coasts. A
  // two-finger tap zooms out. The coast is planned before the gesture finishes, so the
  // gesture's "end" waits for the coast's.
  release(p, g, now) {
    const lift = this.lift
    this.lift = null
    // A twist keeps the midpoint and the span, but having turned the camera it is no tap.
    const tapped = this.taps.up(p.id, p.x, p.y, now)
    if (tapped && !this.movers.has(p.id) && this.on && SCHEMES[this.scheme].twoFingerTap) return () => this.zoomAt(...tapped, 0.5, {animate: true, coarse: true})
    const alone = ![...this.pointers.values()].some(q => q.touch && q.id !== p.id)
    if (!g?.ids.includes(p.id)) {
      if (lift?.id === p.id && alone && now - lift.t <= LIFT_MS) this.glideFrom("pan", lift.v, lift.anchor)
      return null
    }
    if (!g.started) return null
    if (g.kind === "orbit" && alone) {
      const v = p.vel.get()
      if (this.paging()) {
        const step = flickStep([p.x - p.x0, p.y - p.y0], v[0])
        return step ? () => this.dispatchEvent({type: "flick", step}) : null
      }
      this.glideFrom("orbit", v, g.pivot)
    } else if (g.kind === "two" && !g.turn && g.latched.pan && !g.latched.pinch && !g.latched.twist && !this.paging()) {
      g.vel.add(...this.midpoint(g), now)
      this.lift = {id: g.ids.find(id => id !== p.id), t: now, v: g.vel.get(), anchor: g.anchor}
    }
    return null
  }

  // Starts a coast at v px/ms: an orbit about `at` ({point, source}) or a pan holding the
  // point `at`. None under reduced motion, nor one too slow to show.
  glideFrom(kind, v, at) {
    const c = this.reduceMotion?.matches ? null : coastFrom(v)
    if (!c) return
    this.coast = {kind, at, ...c, t0: performance.now(), done: [0, 0]}
    // A tween started before it yields, as to any user move.
    this.inputAt = this.coast.t0
    this.requestRender()
  }

  // The coast's move up to `now`; whether it goes on.
  glide(now) {
    const c = this.coast
    if (!c) return false
    const t = now - c.t0
    const [x, y] = coastAt(c, t)
    const [dx, dy] = [x - c.done[0], y - c.done[1]]
    c.done = [x, y]
    if (c.kind === "pan") this.panBy(c.at, dx, dy)
    else {
      this.orbitAbout(c.at.point, -dx * this.rate(true), dy * this.rate(true))
      this.remember(c.at)
    }
    if (t < c.ms) return true
    this.stopCoast()
    return false
  }

  midpoint(g) {
    const [a, b] = g.ids.map(id => this.pointers.get(id))
    return [(a.x + b.x) / 2, (a.y + b.y) / 2]
  }

  drop(p, cancel = false) {
    if (this.gesture?.ids.includes(p.id)) this.finish(cancel)
    this.pointers.delete(p.id)
  }

  // The press point moves to where the pointer is now: slop and catch-up count from here.
  restart(p) {
    p.x0 = p.x
    p.y0 = p.y
    p.ready = false
  }

  // What a press will do once it crosses the slop, picked now so the raycast lands on the press.
  prepare(p) {
    p.ready = false
    if (!this.on || p.gizmo || this.claims.has(p.id)) return
    const action = p.touch ? "orbit" : actionFor(this.scheme, p.button, p.mods, this.mac ? "mac" : "other")
    if (!action) return
    p.action = action
    if (action === "pan") p.anchor = this.anchorAt(p.x0, p.y0, p.touch)
    else {
      p.pivot = this.pivotAt(p.x0, p.y0, {spot: action === "spot", coarse: p.touch})
      // Picked once, at the press: what the turn will go about, readable before it starts.
      this.pivot = p.pivot.point
      this.pivotSource = p.pivot.source
    }
    // A double-tap's second contact may yet zoom about the point it pressed.
    if (p.second) p.anchor = this.anchorAt(p.x0, p.y0, true)
    p.ready = true
  }

  // Touch: one finger turns; two pan and pinch, or turn and pinch in paint modes. Any change
  // in the count ends the gesture, and two fingers start afresh from where they are. A
  // finger left over from two does nothing until it lifts or another lands.
  regroup() {
    this.finish()
    const touches = [...this.pointers.values()].filter(p => p.touch)
    if (touches.length !== 1) for (const p of touches) p.solo = false
    if (!this.on) return
    if (touches.length === 1 && touches[0].solo) this.prepare(touches[0])
    if (touches.length === 2) this.beginTwo(touches)
  }

  begin(p) {
    // The second contact of a double-tap zooms when its first SLOP px go mostly up or down
    // (Maps), and turns otherwise; a first tap left over is used up either way.
    const zoom = p.second && tapDragKind(p.x - p.x0, p.y - p.y0) === "zoom"
    this.taps.reset()
    if (zoom) this.dispatchEvent({type: "tapdrag"})
    this.gesture = {kind: zoom ? "zoom" : p.action === "pan" ? "pan" : "orbit", ids: [p.id], touch: p.touch, last: [p.x0, p.y0], pivot: p.pivot, anchor: p.anchor, started: false}
    // A drag over the chat or off the window keeps turning.
    try {
      this.canvas.setPointerCapture(p.id)
    } catch {}
    this.dirty = true
    this.requestRender()
  }

  beginTwo([a, b]) {
    for (const p of [a, b]) this.restart(p)
    const mid = [(a.x + b.x) / 2, (a.y + b.y) / 2]
    const turn = SCHEMES[this.scheme].twoFingers === "orbit"
    this.gesture = {
      kind: "two",
      ids: [a.id, b.id],
      touch: true,
      turn,
      start: {a: [a.x, a.y], b: [b.x, b.y]},
      pose: this.pose(),
      anchor: this.anchorAt(...mid, true),
      pivot: turn ? this.pivotAt(...mid, {coarse: true}) : null,
      latched: {},
      vel: new Velocity(),
      started: false,
    }
    this.gesture.vel.add(...mid, performance.now())
  }

  // Ends the gesture: its last moves land first unless `drop` (a cancel) says otherwise,
  // a twist's catch-up included. "end" waits for a coast the release started.
  finish(drop = false) {
    const g = this.gesture
    if (!g) return
    g.ending = true
    if ((this.dirty || g.easing) && !drop && this.apply()) this.changed()
    this.dirty = false
    this.gesture = null
    this.hideMarker(drop, g.touch)
    if (g.started && !this.coast) this.ended()
  }

  // The moves since the last frame. Whether the camera moved.
  apply(now = performance.now()) {
    this.dirty = false
    const g = this.gesture
    if (!g) return false
    if (g.kind === "two") return this.applyTwo(g, now)
    const p = this.pointers.get(g.ids[0])
    const [dx, dy] = [p.x - g.last[0], p.y - g.last[1]]
    if (!dx && !dy) return false
    g.last = [p.x, p.y]
    this.started(g)
    if (g.kind === "pan") this.panBy(g.anchor, dx, dy)
    else if (g.kind === "zoom") this.zoomAbout(g.anchor, dragZoom(dy))
    else this.turn(g.pivot, -dx * this.rate(p.touch), dy * this.rate(p.touch), p.touch)
    return true
  }

  // Two fingers, absolute: each frame starts from the pose at the gesture's start, then
  // yaws and zooms about the anchor and moves it with the midpoint (or turns, in paint
  // modes), so the result doesn't depend on how the moves arrived. Yaw and zoom keep the
  // anchor where it was on screen, so the pan carries it exactly as far as the midpoint went.
  applyTwo(g, now) {
    const [a, b] = g.ids.map(id => this.pointers.get(id))
    const r = twoFingerSolveInputs(g.start, {a: [a.x, a.y], b: [b.x, b.y]}, {pan: SLOP.touch, pinch: PINCH_GATE, twist: TWIST_GATE, latched: g.latched})
    g.latched = r.latched
    if (!r.latched.pan && !r.latched.pinch && !r.latched.twist) return false
    this.started(g)
    this.setPose(g.pose)
    const twist = this.twistNow(g, r.twist, now)
    if (twist) this.yawAbout(g.anchor, twist)
    this.zoomAbout(g.anchor, r.scale)
    if (!r.latched.pan) return true
    if (g.turn) this.turn(g.pivot, -r.pan[0] * this.rate(true), r.pan[1] * this.rate(true), true)
    else this.panBy(g.anchor, ...r.pan)
    return true
  }

  // The twist to apply: the full angle since the gesture began, less what the gate let
  // through at once, which eases in over CATCH_UP_MS (at once under reduced motion or as
  // the fingers lift). Clockwise fingers turn the model clockwise as seen from above.
  twistNow(g, twist, now) {
    if (!g.latched.twist) return 0
    g.twisted ??= {at: now, by: twist}
    const k = g.ending || this.reduceMotion?.matches ? 1 : Math.min(1, (now - g.twisted.at) / CATCH_UP_MS)
    g.easing = k < 1
    return twist - g.twisted.by * (1 - k) ** 3
  }

  // Radians per px: a fixed rate for fine pointers; a finger turns 360° per view height
  // (rotateSpeed slows a short phone view).
  rate(touch) {
    return touch ? (2 * Math.PI * this.rotateSpeed) / (this.canvas.clientHeight || 1) : MOUSE_RAD
  }

  turn(pivot, dAz, dEl, coarse) {
    this.orbitAbout(pivot.point, dAz, dEl)
    this.remember(pivot)
    this.showMarker(pivot.point, coarse)
  }

  // The pivot of the latest turn, and step 6's "last pivot" for the next one.
  remember({point, source}) {
    this.pivot = this.lastPivot = point
    this.pivotSource = source
  }

  // Every user move: the gesture's pointers are no clicks, and a tween the viewer started
  // before inputAt yields to the user.
  started(g) {
    this.inputAt = performance.now()
    for (const id of g.ids || []) this.movers.add(id)
    if (g.started) return
    g.started = true
    this.dispatchEvent({type: "start"})
  }

  changed() {
    this.dispatchEvent({type: "change"})
  }

  // ---- Wheel, trackpad and Safari's gestures -------------------------------------------

  // Every wheel event on the canvas is prevented, so none scrolls, zooms or swipes the page.
  wheel(e) {
    e.preventDefault()
    const mode = e.deltaMode
    if (!this.on || this.gesture || (this.safari && e.ctrlKey)) return
    const at = [e.clientX, e.clientY]
    const pinch = wheelPinch(e, this.ctrlHeld)
    // Smart zoom (a two-finger double-tap) arrives as a pinch of 1.
    if (pinch != null) return pinch !== 1 && this.wheelZoom(at, pinch)
    if (e.shiftKey) {
      // Like scrolling a page: the view follows the scroll's axis, so macOS's sideways
      // Shift+wheel pans sideways.
      const unit = mode === 1 ? LINE_PX : mode === 2 ? this.canvas.clientHeight : 1
      return this.wheelPan(at, -e.deltaX * unit, -e.deltaY * unit)
    }
    // A sideways scroll can't be told from a thumb wheel, so it does nothing.
    if (!e.deltaY) return
    this.wheelZoom(at, wheelZoom(wheelStep(e, pageZoom(window.devicePixelRatio || 1)), this.settings.reverseWheel))
  }

  wheelZoom(at, m) {
    const run = this.wheelAnchor("zoom", at)
    this.zoomAbout(run.anchor, m)
    this.changed()
  }

  wheelPan(at, dx, dy) {
    if (!dx && !dy) return
    const run = this.wheelAnchor("pan", at)
    this.panBy(run.anchor, dx, dy)
    this.changed()
  }

  // A run of wheel events keeps its anchor while the pointer holds still, so a trackpad's
  // momentum zooms about one point; a mouse user steers by moving between notches.
  wheelAnchor(kind, [x, y]) {
    let run = this.wheelRun
    if (!run) run = this.wheelRun = {started: false}
    if (run.kind !== kind || Math.hypot(x - run.x, y - run.y) > WHEEL_PX) {
      run.kind = kind
      run.anchor = this.anchorAt(x, y, false)
    }
    Object.assign(run, {x, y})
    clearTimeout(run.timer)
    run.timer = setTimeout(() => {
      if (this.wheelRun !== run) return
      this.wheelRun = null
      if (run.started) this.ended()
    }, WHEEL_GAP_MS)
    this.started(run)
    return run
  }

  // Desktop Safari's trackpad pinch and rotate. iOS fires these for two-finger touches too,
  // which the pointers already handle, so they count only while no finger is down.
  safariGesture(e) {
    e.preventDefault()
    const touching = [...this.pointers.values()].some(p => p.touch)
    if (e.type === "gesturestart") {
      this.safari = null
      if (touching || !this.on) return
      const [x, y] = Number.isFinite(e.clientX) ? [e.clientX, e.clientY] : this.hover || this.freeCentre()
      this.safari = {pose: this.pose(), anchor: this.anchorAt(x, y, false), started: false}
      return
    }
    const g = this.safari
    if (!g || touching) return
    if (e.type === "gesturechange") {
      this.started(g)
      this.setPose(g.pose)
      // Clockwise fingers turn the model clockwise as seen from above.
      this.yawAbout(g.anchor, THREE.MathUtils.degToRad(e.rotation || 0))
      this.zoomAbout(g.anchor, e.scale > 0 ? e.scale : 1)
      return this.changed()
    }
    this.safari = null
    if (g.started) this.ended()
  }

  // ---- Pivot and anchors (camera-nav spec 3.1 to 3.3) ----------------------------------

  // The point a turn goes about, picked once per gesture at (x, y): while the scene, or the
  // selection, is fully in view, its middle; zoomed in, the part under the pointer if it
  // fits, else the spot. `spot` (Mod) always turns about the spot. {point, source}
  pivotAt(x, y, {spot = false, coarse = false} = {}) {
    const {content, selection, partOf} = this.boxes()
    if (content.isEmpty()) return {point: this.target.clone(), source: "content"}
    let hit
    const under = () => (hit === undefined ? (hit = this.pick(x, y, {coarse})) : hit)
    if (spot && under()) return {point: hit.point.clone(), source: "surface"}
    if (selection && this.fits(selection)) return {point: selection.getCenter(new THREE.Vector3()), source: "selection"}
    if (this.fits(content)) return {point: content.getCenter(new THREE.Vector3()), source: "content"}
    if (under()) {
      const box = partOf(hit)
      if (box && !box.isEmpty() && this.fits(box)) return {point: box.getCenter(new THREE.Vector3()), source: "part"}
      return {point: hit.point.clone(), source: "surface"}
    }
    const last = this.lastPivot || content.getCenter(new THREE.Vector3())
    if (this.inFree(last)) return {point: last.clone(), source: "last"}
    return {point: this.rayPoint(...this.freeCentre(), this.fallbackDepth()), source: "ray"}
  }

  // What a pan or zoom holds on to under (x, y): the surface there, else the point on that
  // ray at the content's depth.
  anchorAt(x, y, coarse) {
    const hit = this.pick(x, y, {coarse})
    return hit ? hit.point.clone() : this.rayPoint(x, y, this.fallbackDepth())
  }

  // All 8 corners in front of the camera and inside the free rect, with SLACK to spare.
  fits(box) {
    const free = this.freeRect()
    const [w, h] = [free.w * (1 + 2 * SLACK), free.h * (1 + 2 * SLACK)]
    const v = new THREE.Vector3()
    for (let i = 0; i < 8; i++) {
      v.set(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z)
      if (this.depth(v) <= this.camera.near) return false
      v.project(this.camera)
      if (Math.abs(v.x - free.cx) > w || Math.abs(v.y - free.cy) > h) return false
    }
    return true
  }

  inFree(point) {
    if (this.depth(point) <= this.camera.near) return false
    const free = this.freeRect()
    const v = this.ndc(point)
    return Math.abs(v.x - free.cx) <= free.w && Math.abs(v.y - free.cy) <= free.h
  }

  // The content's middle along the view axis, but never nearer than D/2.
  fallbackDepth() {
    const {content} = this.boxes()
    if (content.isEmpty()) return this.camera.position.distanceTo(this.target)
    return Math.max(this.depth(content.getCenter(new THREE.Vector3())), content.getSize(new THREE.Vector3()).length() / 2)
  }

  rayPoint(x, y, depth) {
    const r = this.canvas.getBoundingClientRect()
    const C = this.camera.position
    const dir = new THREE.Vector3(((x - r.left) / r.width) * 2 - 1, -((y - r.top) / r.height) * 2 + 1, 0.5).unproject(this.camera).sub(C).normalize()
    return C.clone().addScaledVector(dir, depth / Math.max(1e-6, dir.dot(this.axes().f)))
  }

  diagonal() {
    const {content} = this.boxes()
    return content.isEmpty() ? 0 : content.getSize(new THREE.Vector3()).length()
  }

  // ---- Pose maths (camera-nav spec 6) ---------------------------------------------------

  pose() {
    return {position: this.camera.position.clone(), target: this.target.clone(), zoom: this.camera.zoom}
  }

  setPose({position, target, zoom}) {
    this.camera.position.copy(position)
    this.target.copy(target)
    this.camera.zoom = zoom
    this.sync()
  }

  // The camera looks at the target with Z up, never rolling; a new zoom re-projects.
  sync() {
    const c = this.camera
    c.lookAt(this.target)
    if (c.zoom !== this.zoomSeen) {
      c.updateProjectionMatrix()
      this.zoomSeen = c.zoom
    }
    c.updateMatrixWorld()
  }

  // The view's forward f, horizontal right r and up u.
  axes() {
    const f = this.target.clone().sub(this.camera.position).normalize()
    const r = f.clone().cross(Z)
    if (r.lengthSq() < 1e-12) r.setFromMatrixColumn(this.camera.matrixWorld, 0)
    r.normalize()
    return {f, r, u: r.clone().cross(f)}
  }

  depth(point) {
    return point.clone().sub(this.camera.position).dot(this.axes().f)
  }

  ndc(point) {
    return point.clone().project(this.camera)
  }

  // A turntable about F: azimuth about world Z, elevation about the view's horizontal axis,
  // so F holds its place on screen. Elevation stops at ±89.9°; a view already past it (the
  // bottom view) may only turn back.
  orbitAbout(F, dAz, dEl) {
    this.backOff(F)
    const {f, r} = this.axes()
    const el = -Math.asin(clamp(f.z, -1, 1))
    dEl = clamp(el + dEl, Math.min(el, -MAX_EL), Math.max(el, MAX_EL)) - el
    const q = new THREE.Quaternion().setFromAxisAngle(Z, dAz)
    q.premultiply(new THREE.Quaternion().setFromAxisAngle(r.applyQuaternion(q), -dEl))
    for (const v of [this.camera.position, this.target]) v.sub(F).applyQuaternion(q).add(F)
    this.sync()
  }

  // Closer than 1.1 D to the point it turns about, the camera backs away from it and
  // magnifies by as much: the view stays, and the turn can't swing it into a part.
  backOff(F) {
    const D = this.diagonal()
    const d = this.camera.position.distanceTo(F)
    if (!D || !d || d >= NEAREST * D) return
    this.dolly(F, (NEAREST * D) / d)
    this.magnify(F, (NEAREST * D) / d)
  }

  // Zoom by m (> 1 in) about A, which keeps its place on screen. In, the camera dollies
  // toward A until it is 1.1 D away, then the rest magnifies up to 250x; out runs the
  // stages backwards, out to maxDistance. The ray through A met nothing before A, so the
  // dolly never enters the model.
  zoomAbout(A, m) {
    if (!(m > 0) || m === 1) return
    const C = this.camera.position
    const D = this.diagonal()
    if (m > 1) {
      const d = C.distanceTo(A)
      const t = Math.max(1 / m, D && d ? (NEAREST * D) / d : 0)
      this.dolly(A, t)
      return this.magnify(A, m * t)
    }
    const z = this.camera.zoom
    this.magnify(A, m)
    const rest = (m * z) / this.camera.zoom
    if (rest < 1) this.dolly(A, Math.max(1, Math.min(1 / rest, this.maxDistance / C.distanceTo(this.target))))
  }

  dolly(A, t) {
    for (const v of [this.camera.position, this.target]) v.sub(A).multiplyScalar(t).add(A)
    this.sync()
  }

  // Narrows the view by k about A: camera.zoom, then a pan puts A back where it was.
  magnify(A, k) {
    const z = clamp(this.camera.zoom * k, 1, MAX_ZOOM)
    if (z === this.camera.zoom) return
    const p = this.ndc(A)
    this.camera.zoom = z
    this.sync()
    this.panTo(A, p)
  }

  // Moves camera and target across the view so A projects to p (NDC), exactly at any depth
  // and magnification.
  panTo(A, p) {
    const q = this.ndc(A)
    const {f, r, u} = this.axes()
    const k = (A.clone().sub(this.camera.position).dot(f) * Math.tan(THREE.MathUtils.degToRad(this.camera.fov) / 2)) / this.camera.zoom
    // A framed camera (View.frame) spans a window of its frame, wider or taller.
    const view = this.camera.view?.enabled ? this.camera.view : null
    const [sx, sy] = view ? [view.width / view.fullWidth, view.height / view.fullHeight] : [1, 1]
    const shift = r.multiplyScalar((q.x - p.x) * k * this.camera.aspect * sx).addScaledVector(u, (q.y - p.y) * k * sy)
    this.camera.position.add(shift)
    this.target.add(shift)
    this.sync()
  }

  // A pointer moved (dx, dy) px: the grabbed point A follows it.
  panBy(A, dx, dy) {
    const p = this.ndc(A)
    this.panTo(A, {x: p.x + (2 * dx) / (this.canvas.clientWidth || 1), y: p.y - (2 * dy) / (this.canvas.clientHeight || 1)})
  }

  // Yaw about the vertical line through A.
  yawAbout(A, angle) {
    const q = new THREE.Quaternion().setFromAxisAngle(Z, angle)
    for (const v of [this.camera.position, this.target]) v.sub(A).applyQuaternion(q).add(A)
    this.sync()
  }

  // ---- The pivot marker ----------------------------------------------------------------

  showMarker(point, coarse) {
    clearTimeout(this.markerTimer)
    this.markerAt = point
    this.marker.classList.toggle("cv-pivot-coarse", coarse)
    this.marker.classList.remove("cv-pivot-cut")
    this.placeMarker()
    this.marker.classList.add("cv-pivot-on")
  }

  // Fades out (CSS, no frames drawn), after MARKER_STAY_MS for a finger; `cut` and reduced
  // motion hide it at once.
  hideMarker(cut, coarse) {
    if (!this.markerAt) return
    clearTimeout(this.markerTimer)
    const off = () => {
      this.markerAt = null
      this.marker.classList.toggle("cv-pivot-cut", cut)
      this.marker.classList.remove("cv-pivot-on")
    }
    if (coarse && !cut && !this.reduceMotion?.matches) this.markerTimer = setTimeout(off, MARKER_STAY_MS)
    else off()
  }

  // Per drawn frame: the marker over the pivot. Accepts precomputed CSS dimensions
  // from renderFrame so orbiting never forces a synchronous layout read after DOM writes.
  placeMarker(w = this.canvas.clientWidth, h = this.canvas.clientHeight) {
    if (!this.markerAt) return
    const p = this.ndc(this.markerAt)
    const x = ((p.x + 1) / 2) * w
    const y = ((1 - p.y) / 2) * h
    const tx = `translate(${Math.round(x * 10) / 10}px, ${Math.round(y * 10) / 10}px)`
    if (this.marker.style.transform !== tx) this.marker.style.transform = tx
  }
}

function readSettings() {
  try {
    return JSON.parse(localStorage.getItem(SETTINGS)) || {}
  } catch {
    return {}
  }
}

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v))
