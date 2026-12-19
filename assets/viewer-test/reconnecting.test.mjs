import test from "node:test"
import assert from "node:assert/strict"
globalThis.window = {matchMedia: () => ({matches: false})}
const {Viewer} = await import("../js/viewer/viewer.js")
const {ModelViewer} = await import("../js/viewer/index.js")

test("reconnecting refuses every hook server callback, including canvas and keyboard callers", () => {
  const pushed = []
  const hook = {liveSocket: {isConnected: () => false, main: {isConnected: () => true}}, pushEvent: (...args) => pushed.push(args)}
  for (const event of ["viewer:snapshot", "viewer:moved", "viewer:selected", "viewer:selection", "color_apply", "plates_place", "viewer:guide_tap", "curve_split_continue"])
    assert.equal(ModelViewer.pushServerEvent.call(hook, event, {}), false)
  assert.deepEqual(pushed, [])
  hook.liveSocket.isConnected = () => true
  ModelViewer.pushServerEvent.call(hook, "viewer:selected", {id: "lid"})
  assert.deepEqual(pushed, [["viewer:selected", {id: "lid"}]])
})

test("offline keyboard tools refuse mutations while local camera tools still run", () => {
  const called = []
  const v = Object.assign(Object.create(Viewer.prototype), {
    serverConnected: false, state: {},
    guide: {blocks: () => false}, plates: {blocks: () => false},
    colors: {blocks: () => false}, split: {blocks: () => false},
    sendSnapshot: () => called.push("send"), fit: () => called.push("fit"),
  })
  v.tool("send")
  v.tool("fit")
  assert.deepEqual(called, ["fit"])
})
