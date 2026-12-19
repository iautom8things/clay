import test from "node:test"
import assert from "node:assert/strict"
import {Director, DIRECTOR_TWEEN_MS, DIRECTOR_MIN_GAP_MS, DIRECTOR_MAX_PER_MIN} from "../js/studio/director.js"
import {Captions, THINK_HINT} from "../js/studio/captions.js"
import {Presence} from "../js/studio/presence.js"
import {saveFeedState, readFeedState, recoveredPose} from "../js/studio/feed_state.js"

const state = {project_id: "p", turn_id: "t", feed_id: "draft", running: true, held: false, blocked: false}
function rig(options = {}) {
  let now = 0, next = 0
  const timers = new Map(), sent = [], shots = []
  const viewer = {cancelCamera() { this.tween = null }, show(view, options) { this.tween = options; shots.push({at: now, view, options}) }}
  const d = new Director({viewer, send: (...args) => sent.push(args), now: () => now,
    later: (fn, wait) => { timers.set(++next, {fn, at: now + wait}); return next }, cancel: id => timers.delete(id), ...options})
  d.update({...state})
  function advance(ms) {
    const end = now + ms
    while (true) {
      const ready = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0]
      if (!ready) break
      now = ready[1].at; timers.delete(ready[0]); ready[1].fn()
    }
    now = end
  }
  return {d, viewer, sent, shots, advance, timers}
}

// @tag spec: "clay.studio_director.touch_holds"
// @tag spec: "clay.drafting_views.flip_by_hand_stays"
// @tag spec: "clay.drafting_views.read_only_in_the_viewer"
test("touch cancels in this frame and no delayed acknowledgement or target resumes", () => {
  const r = rig()
  r.d.target({camera: {fit: ["a"]}})
  assert.ok(r.viewer.tween)
  r.d.hold()
  assert.equal(r.viewer.tween, null)
  assert.equal(r.sent.at(-1)[0], "hold")
  r.d.update({...state}) // old pre-hold state is still in flight
  r.d.target({camera: {fit: ["b"]}})
  r.advance(180_000)
  assert.equal(r.shots.length, 1)
  assert.ok(r.d.held())
})

// @tag spec: "clay.studio_director.rate"
// @tag spec: "clay.drafting_views.dwell"
test("a fake minute respects responsive shots, 1.2s gaps and 16 moves", () => {
  const r = rig()
  for (let n = 0; n < 60; n++) { r.d.target({camera: {fit: [String(n)]}}); r.advance(1000) }
  assert.equal(r.shots.filter(s => s.at < 60_000).length, DIRECTOR_MAX_PER_MIN)
  for (let n = 1; n < r.shots.length; n++) assert.ok(r.shots[n].at - r.shots[n - 1].at >= DIRECTOR_MIN_GAP_MS)
  assert.ok(r.shots.every(s => s.options.ms === DIRECTOR_TWEEN_MS))
  r.d.destroy()
  assert.equal(r.timers.size, 0)
})

// @tag spec: "clay.studio_director.handoff"
// @tag spec: "clay.studio_director.default_each_turn"
// @tag spec: "clay.drafting_views.turn_end_clears"
test("Resume uses the latest target, next turn follows and stale release cannot win", () => {
  const r = rig()
  r.d.hold()
  r.d.target({camera: {fit: ["latest"]}})
  r.d.release()
  r.sent.at(-1)[2]({ok: true, state: {...state}})
  assert.deepEqual(r.shots.at(-1).view.camera.fit, ["latest"])
  r.d.hold(); r.d.release()
  const stale = r.sent.at(-1)[2]
  r.d.update({...state, turn_id: "next"})
  r.d.target({camera: {fit: ["next"]}})
  stale({ok: true, state})
  assert.equal(r.d.state.turn_id, "next")
  assert.equal(r.d.held(), false)
  assert.deepEqual(r.shots.at(-1).view.camera.fit, ["next"])
})

// @tag spec: "clay.studio_director.touch_holds"
// @tag spec: "clay.drafting_views.holds"
test("active typing and edit modes send attention hold; hovering column pauses camera locally only", () => {
  let blocked = true
  const r = rig({blocked: () => blocked})
  r.d.target({camera: {}})
  assert.equal(r.shots.length, 0)
  // Hovering the chat column pauses camera locally without blocking server-side draft following.
  r.d.setAttention(true, {server: false})
  assert.equal(r.sent.length, 0)
  assert.equal(r.d.attention, true)
  // Active typing or edit mode sends server attention hold.
  r.d.setAttention(true, {server: true})
  assert.equal(r.sent.at(-1)[0], "hold")
  assert.equal(r.sent.at(-1)[1].reason, "attention")
  blocked = false; r.d.setAttention(false)
  assert.equal(r.sent.at(-1)[0], "release")
  assert.equal(r.shots.length, 1)
  assert.equal(r.d.held(), false)
})

// @tag spec: "clay.studio_director.framing"
// @tag spec: "clay.studio_cues.owner_bridge"
test("foreign projects, old turns and old feed generations cannot target the camera", () => {
  const r = rig()
  const cue = {project_id: "p", turn_id: "t", feed_id: "draft", generation: 2, kind: "part_completed", targets: ["lid"]}
  const page = {project_id: "p", turn_id: "t", cues: [cue]}
  r.d.cuePage({...page, project_id: "foreign"})
  r.d.cuePage({...page, turn_id: "old"})
  assert.equal(r.shots.length, 0)
  r.d.cuePage(page)
  r.d.cuePage({...page, cues: [{...cue, generation: 1, targets: ["stale"]}]})
  r.advance(5000)
  assert.equal(r.shots.length, 1)
  assert.deepEqual(r.shots[0].view.camera, {fit: ["lid"]})
})

// @tag spec: "clay.studio_director.framing"
// @tag spec: "clay.studio_director.rate"
test("a finished part frames its target, and re-renders of the same content spend no moves", () => {
  const r = rig()
  const cue = {project_id: "p", turn_id: "t", feed_id: "draft", generation: 1, kind: "part_completed", targets: ["clip"]}
  const page = n => ({project_id: "p", turn_id: "t", cues: [{...cue, generation: n}]})
  for (let n = 1; n <= 20; n++) { r.d.cuePage(page(n)); r.advance(3000) }
  assert.equal(r.shots.length, 1)
  assert.deepEqual(r.shots[0].view.camera, {fit: ["clip"]})
  assert.equal(r.d.moves.length, 1)
  // A copy still points at what landed, and a touch hands the next shot back.
  r.d.update({...state, feed_id: "main"})
  r.d.cuePage({project_id: "p", turn_id: "t", cues: [{...cue, generation: 21, kind: "copy", targets: ["clip"]}]})
  r.advance(3000)
  assert.deepEqual(r.shots.at(-1).view.camera.fit, ["clip"])
  r.d.stop()
  r.d.target({camera: {fit: ["clip"]}}, "main")
  r.advance(3000)
  assert.equal(r.shots.length, 3)
})

// @tag spec: "clay.studio_sheets.check_replay"
test("only a measured check starts a live replay, and it starts quietly", () => {
  const r = rig()
  const loads = []
  r.d.replay = {load: (...args) => loads.push(args), update() {}, destroy() {}}
  const check = state => ({project_id: "p", turn_id: "t", feed_id: "draft", generation: 1, kind: "check", targets: [],
    result: {replay_url: "/files/p/out/checks/a.json", h: "a", state}})
  r.d.cuePage({project_id: "p", turn_id: "t", cues: [check("unknown"), check(undefined)]})
  assert.equal(loads.length, 0)
  r.d.cuePage({project_id: "p", turn_id: "t", cues: [check("measured")]})
  assert.equal(loads.length, 1)
  assert.deepEqual(loads[0][1], {quiet: true})
})

// @tag spec: "clay.studio_director.captions"
// @tag spec: "clay.studio_director.rate"
// @tag spec: "clay.drafting_rule.thinking_progress"
test("all backend turns get immediate grammar and a scheduled count/hint without another frame", () => {
  for (const backend of ["claude", "codex", "antigravity"]) {
    const r = rig()
    r.d.update({...state, activity: {phase: "thinking", tokens: 1234, backend}})
    assert.equal(r.d.captions.value().text, "Working out the design")
    assert.match(r.d.captions.value().detail, /1,234 thinking tokens/)
    r.advance(90_000)
    assert.ok(r.d.captions.value().detail.includes(THINK_HINT))
    r.d.captions.cue({kind: "sheet", result: {}})
    assert.equal(r.d.captions.value().text, "Drawing the design")
    assert.equal(r.d.captions.value().detail, "")
  }
})

// @tag spec: "clay.studio_director.handoff"
// @tag spec: "clay.drafting_views.reload"
test("tab pose only recovers for the server-validated current project, turn and feed", () => {
  let stored
  const storage = {setItem: (_, value) => stored = value, getItem: () => stored, removeItem: () => stored = null}
  const pose = {position: [1, 2, 3], target: [0, 0, 0], zoom: 1}
  saveFeedState({...state, held: true}, pose, storage)
  const saved = readFeedState(storage)
  assert.deepEqual(recoveredPose(saved, state), pose)
  for (const patch of [{project_id: "foreign"}, {turn_id: "old"}, {feed_id: "main"}, {running: false}]) assert.equal(recoveredPose(saved, {...state, ...patch}), null)
  assert.equal(recoveredPose({...saved, pose: {...pose, zoom: Infinity}}, state), null)
  saveFeedState({...state, running: false}, pose, storage)
  assert.equal(stored, null)
})

// @tag spec: "clay.studio_director.reduced_motion"
test("still framing keeps targets, captions and explicit handoff", () => {
  const r = rig()
  // Viewer applies reduced motion. Director keeps its target and caption protocol.
  r.viewer.show = view => { r.viewer.pose = view; r.viewer.tween = null; r.shots.push(view) }
  r.d.target({camera: {fit: ["lid"]}})
  assert.equal(r.viewer.tween, null)
  assert.deepEqual(r.viewer.pose.camera.fit, ["lid"])
  r.d.hold(); r.d.target({camera: {fit: ["base"]}})
  assert.equal(r.shots.length, 1)
  r.d.release(); r.sent.at(-1)[2]({ok: true, state})
  assert.deepEqual(r.viewer.pose.camera.fit, ["base"])
  assert.ok(r.d.captions.value().text)
})

// @tag spec: "clay.studio_director.touch_holds"
test("a release acknowledgement cannot undo a later camera touch in the same turn", () => {
  const r = rig()
  r.d.hold(); r.d.release()
  const reply = r.sent.at(-1)[2]
  r.d.hold()
  reply({ok: true, state})
  assert.ok(r.d.held())
})

// @tag spec: "clay.studio_director.touch_holds"
test("a hold acknowledgement leaves the person's own camera key tween alone", () => {
  const r = rig()
  r.d.target({camera: {fit: ["agent"]}})
  r.d.hold()
  const personal = {key: "ArrowLeft"}
  r.viewer.tween = personal
  r.d.update({...state, held: true})
  assert.equal(r.viewer.tween, personal)
  r.d.target({camera: {fit: ["agent-late"]}})
  assert.equal(r.viewer.tween, personal)
})

// @tag spec: "clay.drafting_views.returns_after_a_copy"
test("copy targets Main even when its cue was published by the source draft", () => {
  const r = rig()
  r.d.update({...state, feed_id: "main"})
  r.d.cuePage({project_id: "p", turn_id: "t", cues: [{project_id: "p", turn_id: "t", feed_id: "draft", generation: 5, kind: "copy", targets: ["base"]}]})
  assert.equal(r.d.latest.feed, "main")
  assert.deepEqual(r.shots.at(-1).view.camera.fit, ["base"])
})

// @tag spec: "clay.studio_director.touch_holds"
test("assigning an ID to an already running turn cannot release a camera touch", () => {
  const r = rig()
  r.d.update({...state, turn_id: null})
  r.d.hold()
  const personal = {key: 'ArrowRight'}
  r.viewer.tween = personal
  r.d.update({...state, held: true})
  assert.ok(r.d.held())
  assert.equal(r.viewer.tween, personal)
})

// @tag spec: "clay.studio_director.handoff"
test("turn end clears the hold without cancelling the person's camera key", () => {
  const r = rig()
  r.d.target({camera: {}})
  r.d.hold()
  const personal = {key: 'ArrowLeft'}
  r.viewer.tween = personal
  r.d.update({...state, running: false, held: false, turn_id: null})
  assert.equal(r.d.held(), false)
  assert.equal(r.viewer.tween, personal)
})

// @tag spec: "clay.studio_director.touch_holds"
test("two ArrowLeft events before a frame keep the pre-director destination, idle and held", async () => {
  const previousWindow = globalThis.window
  globalThis.window = {addEventListener() {}, devicePixelRatio: 1, matchMedia: () => ({matches: false})}
  const {Viewer} = await import("../js/viewer/viewer.js")
  const {Navigation} = await import("../js/viewer/navigation.js")
  const THREE = await import("three")
  const previousDocument = globalThis.document
  const element = () => ({style: {}, classList: {add() {}, remove() {}, toggle() {}}, setAttribute() {}, append() {}, addEventListener() {}, remove() {}})
  const canvas = {...element(), getBoundingClientRect: () => ({left: 0, top: 0, width: 1200, height: 800}), closest: () => null}
  globalThis.document = {activeElement: canvas, querySelectorAll: () => [], createElement: element, addEventListener() {}}
  try {
    function destination(mode, handoff = true) {
      const v = Object.create(Viewer.prototype)
      Object.assign(v, {root: {}, renderer: {domElement: canvas}, state: {hasContent: true},
        colors: {key: () => false}, split: {key: () => false}, plates: {on: false},
        camera: new THREE.PerspectiveCamera(), tween: null, reduceMotion: {matches: false}, requestRender() {}})
      v.controls = new Navigation({camera: v.camera, canvas, root: element(), transform: {},
        pick: () => null, boxes: () => ({content: new THREE.Box3(new THREE.Vector3(-20, -20, 0), new THREE.Vector3(20, 20, 40))}), freeRect: () => ({cx: 0, cy: 0, w: 1, h: 1}),
        reduceMotion: v.reduceMotion, requestRender() {}, animateTo: v.animateTo.bind(v)})
      v.controls.setPose({position: new THREE.Vector3(150, -150, 120), target: new THREE.Vector3(0, 0, 20), zoom: 1})
      const d = new Director({viewer: v, send() {}})
      d.update({running: mode !== "idle", held: mode === "held", blocked: false})
      if (mode === "following") { d.ownsShot = true; v.tween = {to: [new THREE.Vector3(9, 9, 9), new THREE.Vector3(), 1]} }
      if (handoff) v.onCameraInput = () => d.hold()
      const key = () => v.handleKey({key: "ArrowLeft", code: "ArrowLeft", target: canvas, preventDefault() {}})
      key(); key()
      const to = v.tween.to[0].toArray()
      d.destroy()
      v.controls.dispose()
      return to
    }
    const expected = destination("idle", false)
    for (const mode of ["idle", "held", "following"]) assert.deepEqual(destination(mode), expected, mode)
  } finally { globalThis.document = previousDocument; globalThis.window = previousWindow }
})

// @tag spec: "clay.studio_director.captions"
test("specific narrator-independent captions name tool, target part, step, and tone", () => {
  let now = 0
  const c = new Captions(() => now)
  c.setContext({names: {lid: "Lid", base: "Base", box: "Box"}})

  c.cue({kind: "tool_started", targets: ["lid"], result: {tool: "measure", summary: "lid"}})
  let v = c.value()
  assert.equal(v.text, "Measuring clearance on Lid")
  assert.equal(v.part, "Lid")
  assert.equal(v.step, "measure")

  c.cue({kind: "tool_started", targets: ["base"], result: {tool: "render", summary: "base"}})
  v = c.value()
  assert.equal(v.text, "Rendering Base")
  assert.equal(v.part, "Base")

  c.cue({kind: "tool_started", targets: ["box"], result: {tool: "set_params", summary: "box · wall_thickness = 2.4"}})
  v = c.value()
  assert.equal(v.text, "Editing wall thickness on Box")
  assert.equal(v.part, "Box")

  c.cue({kind: "measure", targets: ["lid", "base"], result: {label: "1.5 mm gap", tone: "pass"}})
  v = c.value()
  assert.equal(v.text, "Measured Lid and Base: 1.5 mm gap")
  assert.equal(v.tone, "pass")

  c.cue({kind: "look", targets: ["lid"], result: {label: "Front"}})
  v = c.value()
  assert.equal(v.text, "Inspecting Lid (front)")
  assert.equal(v.step, "agent view")
})

// @tag spec: "clay.studio_director.framing"
test("targeted presence glow pulses only the touched part, not the entire assembly", () => {
  let now = 0
  const pulsed = new Map()
  const entries = [
    {id: "base", row: {role: "part", ghost: false}},
    {id: "lid", row: {role: "part", ghost: false}},
  ]
  const feed = {
    id: "main",
    state: {rendering: true, hasContent: true},
    objects: {
      sweep: {uRender: {value: 0}, uPhase: {value: 0}},
      list: () => entries,
      get: id => entries.find(e => e.id === id),
      owner: id => id,
      pulseOutline(ids, opacity) {
        for (const id of ids) pulsed.set(id, opacity)
      },
    },
  }
  const presence = new Presence(feed, {now: () => now, reduced: () => false})
  presence.setTargets(["lid"], 10_000)
  presence.before(now)
  assert.ok((pulsed.get("lid") || 0) > 0)
  assert.equal(pulsed.get("base") || 0, 0)
})

// @tag spec: "clay.studio_director.framing"
test("measure, look, and anchored note cues drive overlays and camera focus while respecting hold", () => {
  const seen = []
  const r = rig({overlays: {cue: c => seen.push(c), update() {}, destroy() {}}})
  r.d.cuePage({
    project_id: "p", turn_id: "t",
    cues: [
      {project_id: "p", turn_id: "t", feed_id: "draft", generation: 1, kind: "measure", targets: ["lid", "base"], result: {a: [0, 0, 0], b: [0, 0, 2], label: "2 mm gap"}},
    ],
  })
  assert.equal(seen.length, 1)
  assert.deepEqual(r.shots.at(-1).view.camera.fit, ["lid", "base"])

  r.advance(2000)
  r.d.cuePage({
    project_id: "p", turn_id: "t",
    cues: [
      {project_id: "p", turn_id: "t", feed_id: "draft", generation: 2, kind: "look", targets: ["lid"], result: {label: "Front", camera: {azimuth: -90, elevation: 15, fit: ["lid"]}}},
    ],
  })
  assert.equal(seen.length, 2)
  assert.equal(r.shots.at(-1).view.camera.azimuth, -90)

  // Hold prevents camera move on subsequent look/note cues while still updating overlays.
  r.d.hold()
  r.advance(2000)
  r.d.cuePage({
    project_id: "p", turn_id: "t",
    cues: [
      {project_id: "p", turn_id: "t", feed_id: "draft", generation: 3, kind: "note", targets: ["base"], result: {text: "Wall is 2 mm", note: "measurement", anchor: {object: "base"}}},
    ],
  })
  assert.equal(seen.length, 3)
  assert.equal(r.shots.length, 2)
})

// @tag spec: "clay.studio_director.handoff"
test("turn completion smoothly re-frames back to full-model overview when following, and leaves held camera alone", () => {
  const fits = []
  const r = rig()
  r.viewer.fit = (dir, box, opts) => fits.push({dir, box, opts})
  r.d.cuePage({
    project_id: "p", turn_id: "t",
    cues: [{project_id: "p", turn_id: "t", feed_id: "draft", generation: 1, kind: "look", targets: ["lid"], result: {camera: {distance: 20}}}],
  })
  assert.equal(r.shots.length, 1)

  // Turn completes while still following -> smooth hero overview re-frame fires once.
  r.d.cuePage({
    project_id: "p", turn_id: "t",
    cues: [{project_id: "p", turn_id: "t", feed_id: "draft", generation: 2, kind: "turn_completed", targets: [], result: {}}],
  })
  assert.equal(fits.length, 1)
  assert.equal(fits[0].opts.animate, true)
  assert.equal(fits[0].opts.ms, DIRECTOR_TWEEN_MS)

  // Subsequent running: false update for the same turn does not double-fit.
  r.d.update({...state, running: false, turn_id: null})
  assert.equal(fits.length, 1)

  // Next turn held by user -> turn end does NOT hijack camera.
  r.d.update({...state, running: true, turn_id: "t2"})
  r.d.target({camera: {fit: ["lid"]}})
  r.d.hold()
  r.d.update({...state, running: false, held: false, turn_id: null})
  assert.equal(fits.length, 1)
})

// @tag spec: "clay.studio_director.handoff"
test("turn completion re-frames enlarged model even when ownsShot is false", async () => {
  const THREE = await import("three")
  const {Viewer} = await import("../js/viewer/viewer.js")
  const {Navigation} = await import("../js/viewer/navigation.js")
  const previousWindow = globalThis.window
  const previousDocument = globalThis.document
  globalThis.window = {addEventListener() {}, devicePixelRatio: 1, matchMedia: () => ({matches: false})}
  const element = () => ({style: {}, classList: {add() {}, remove() {}, toggle() {}}, setAttribute() {}, append() {}, addEventListener() {}, remove() {}})
  const canvas = {...element(), getBoundingClientRect: () => ({left: 0, top: 0, width: 1200, height: 800}), closest: () => null}
  globalThis.document = {activeElement: canvas, querySelectorAll: () => [], createElement: element, addEventListener() {}}
  try {
    let currentBox = new THREE.Box3(new THREE.Vector3(-5, -5, 0), new THREE.Vector3(5, 5, 10))
    const fits = []
    const v = Object.create(Viewer.prototype)
    Object.assign(v, {
      root: element(),
      renderer: {domElement: canvas},
      state: {hasContent: true, fitChip: false},
      camera: new THREE.PerspectiveCamera(40, 1200 / 800, 0.1, 5000),
      tween: null,
      reduceMotion: {matches: false},
      fitted: false,
      fittedDir: null,
      chrome() {},
      editMode() { return false },
      requestRender() {},
      contentBox() { return currentBox.clone() },
      freeRect() { return {cx: 0, cy: 0, w: 1, h: 1} },
    })
    v.camera.up.set(0, 0, 1)
    v.controls = new Navigation({
      camera: v.camera,
      canvas,
      root: element(),
      transform: {},
      pick: () => null,
      boxes: () => ({content: currentBox.clone()}),
      freeRect: () => ({cx: 0, cy: 0, w: 1, h: 1}),
      reduceMotion: v.reduceMotion,
      requestRender() {},
      animateTo: v.animateTo.bind(v),
    })
    const origFit = v.fit.bind(v)
    v.fit = (dir, box, opts) => {
      fits.push({dir, box, opts})
      return origFit(dir, box, opts)
    }
    // Start framed tightly on a 10 mm reference cube.
    v.fit(new THREE.Vector3(1, -1, 0.8).normalize(), currentBox, {animate: false})
    const initialDist = v.camera.position.distanceTo(v.controls.target)
    fits.length = 0

    const d = new Director({viewer: v, send() {}})
    d.update({...state, running: true, turn_id: "t-grow"})
    assert.equal(d.ownsShot, false)

    // Model grows to 50x35x20 mm without the director ever owning a shot.
    currentBox = new THREE.Box3(new THREE.Vector3(-25, -17.5, 0), new THREE.Vector3(25, 17.5, 20))
    d.update({...state, running: false, turn_id: null})

    assert.equal(fits.length, 1)
    assert.equal(fits[0].opts.animate, true)
    assert.equal(fits[0].opts.ms, DIRECTOR_TWEEN_MS)
    assert.ok(v.tween, "smooth camera tween should be started")
    const [destPos, destTarget] = v.tween.to
    assert.ok(destPos.distanceTo(destTarget) > initialDist * 2.5, "camera should pull back for 50x35x20 model")

    // Hovering chat (server: false) clears ownsShot, yet turn_stopped still reframes.
    d.update({...state, running: true, turn_id: "t-hover"})
    d.setAttention(true, {server: false})
    assert.equal(d.ownsShot, false)
    d.cuePage({
      project_id: "p",
      turn_id: "t-hover",
      cues: [{project_id: "p", turn_id: "t-hover", feed_id: "draft", generation: 1, kind: "turn_stopped", targets: [], result: {}}],
    })
    assert.equal(fits.length, 2)
    // Subsequent idle update for the same turn does not double-fit.
    d.update({...state, running: false, turn_id: null})
    assert.equal(fits.length, 2)

    d.destroy()
    v.controls.dispose()
  } finally {
    globalThis.document = previousDocument
    globalThis.window = previousWindow
  }
})
