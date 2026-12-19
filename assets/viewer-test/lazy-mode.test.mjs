import test from "node:test"
import assert from "node:assert/strict"
import {LazyMode} from "../js/viewer/lazy_mode.js"

function rig() {
  let finish, fail, loads = 0, constructions = 0
  const sent = [], applied = []
  const viewer = {state: {selected: "part"}, objects: {get: () => ({kind: "object", row: {role: "part"}, url: "part.stl", meshes: [{geometry: {}}]})},
    notify(text) { this.state.notice = text }, chrome(state) { Object.assign(this.state, state) }, set() {}}
  class Mode {
    constructor() { constructions++ }
    set(payload) { applied.push(payload) }
  }
  const load = () => { loads++; return new Promise((resolve, reject) => { finish = () => resolve(Mode); fail = reject }) }
  const mode = viewer.split = new LazyMode(viewer, "split", {onOpen: id => sent.push(id), onClose: () => sent.push("close")}, load)
  return {viewer, mode, applied, sent, finish: () => finish(), fail: () => fail(new Error("offline")), loads: () => loads, constructions: () => constructions}
}

// @tag spec: "clay.perf_budgets.bundle"
test("first paint skips the tool and a tool request starts its import", async () => {
  const r = rig()
  r.viewer.set = () => assert.fail("inactive tools must not resync the stage")
  r.mode.stop()
  assert.equal(r.loads(), 0)
  r.viewer.set = () => {}
  assert.ok(r.mode.editable(r.viewer.objects.get("part")))
  r.mode.toggle()
  assert.deepEqual(r.sent, ["part"])
  assert.equal(r.loads(), 1)
  const loading = r.mode.loading
  r.finish()
  await loading
  assert.notEqual(r.viewer.split, r.mode)
  assert.deepEqual(r.applied, [])
})

// @tag spec: "clay.perf_budgets.bundle"
test("one import applies the latest payload and replaces the facade", async () => {
  const r = rig()
  const pending = r.mode.set({on: true, object: "part", command: 1})
  const latest = {on: true, object: "part", command: 2}
  assert.equal(r.mode.set(latest), pending)
  assert.equal(r.loads(), 1)
  assert.match(r.viewer.state.notice, /Loading/)
  assert.equal(r.mode.blocks("move"), true)
  r.finish()
  await pending
  assert.deepEqual(r.applied, [latest])
  assert.notEqual(r.viewer.split, r.mode)
  assert.equal(r.viewer.state.notice, null)
})

// @tag spec: "clay.perf_budgets.bundle"
for (const cancel of ["stop", "close", "destroy", "selection", "readOnly"]) {
  test(`${cancel} during import cannot activate a late tool`, async () => {
    const r = rig()
    const pending = r.mode.set({on: true, object: "part"})
    if (cancel === "selection") r.mode.sync({selected: "other"})
    else if (cancel === "readOnly") { r.viewer.readOnly = true; r.mode.stop() }
    else r.mode[cancel]()
    r.finish()
    await pending
    assert.equal(r.constructions(), 0)
    assert.equal(r.mode.on, false)
  })
}

// @tag spec: "clay.perf_budgets.bundle"
test("a failed import allows a later retry and preserves a newer notice", async () => {
  const r = rig()
  const first = r.mode.set({on: true, object: "part"})
  r.fail()
  await first
  assert.match(r.viewer.state.notice, /Couldn't load/)
  const retry = r.mode.set({on: true, object: "part"})
  r.viewer.state.notice = "A newer message"
  r.finish()
  await retry
  assert.equal(r.loads(), 2)
  assert.equal(r.applied.length, 1)
  assert.equal(r.viewer.state.notice, "A newer message")
})
