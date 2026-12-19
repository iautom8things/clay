import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

// The frame's .Viewport hook as Phoenix bundles it from its colocated script. It
// reads document.documentElement when it loads.
async function viewportHook() {
  globalThis.document ||= {documentElement: {style: {setProperty() {}, removeProperty() {}}}, activeElement: null}
  const source = readFileSync(new URL("../../lib/clay_web/live/project/shell.ex", import.meta.url), "utf8")
  const script = source.match(/name="\.Viewport">([\s\S]*?)<\/script>/)[1]
  return (await import(`data:text/javascript,${encodeURIComponent(script)}`)).default
}

// A phone's frame with the Talk sheet at `detent`. The sheet moves at once when
// the hook asks it to, as the Sheet hook does for an open sheet.
async function phone(detent = "medium") {
  const hook = Object.create(await viewportHook())
  const panel = {dataset: {detent}}
  Object.assign(hook, {
    el: {dataset: {sheet: "project-sheet"}}, holds: new Set(), wide: {matches: false},
    panel: () => panel, setDetent: next => { panel.dataset.detent = next },
  })
  const composer = {id: "composer"}
  const type = () => { document.activeElement = composer; hook.focus({target: composer}) }
  const send = () => { document.activeElement = null; hook.blur({target: composer}) }
  const round = on => hook.mode({mode: "comparison", on})
  return {hook, detent: () => panel.dataset.detent, type, send, round}
}

// @tag spec: "agents.proposals_multicam.phone_stage"
test("a Section inside a round leaves Talk at peek, and the round's end brings back medium", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {hook, detent, round} = await phone()
  round(true)
  assert.equal(detent(), "peek")
  hook.mode({mode: "section", on: true})
  hook.mode({mode: "section", on: false})
  t.mock.timers.tick(80)
  assert.equal(detent(), "peek")
  round(false)
  t.mock.timers.tick(80)
  assert.equal(detent(), "medium")
})

// @tag spec: "agents.proposals_multicam.phone_stage"
test("a send during a round returns Talk to peek; without a round it settles at medium", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {detent, type, send, round} = await phone()
  round(true)
  type()
  assert.equal(detent(), "large")
  send()
  t.mock.timers.tick(120)
  assert.equal(detent(), "peek")
  round(false)
  t.mock.timers.tick(80)
  assert.equal(detent(), "medium")
  // From peek with nothing holding the canvas, a send shows the reply at medium.
  const quiet = await phone("peek")
  quiet.type()
  quiet.send()
  t.mock.timers.tick(120)
  assert.equal(quiet.detent(), "medium")
})

// @tag spec: "agents.proposals_multicam.phone_stage"
test("a round that starts while the person types keeps large until the send, then rests at peek", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {detent, type, send, round} = await phone()
  type()
  round(true)
  assert.equal(detent(), "large")
  send()
  t.mock.timers.tick(120)
  assert.equal(detent(), "peek")
  round(false)
  t.mock.timers.tick(80)
  assert.equal(detent(), "medium")
})

// @tag spec: "agents.proposals_multicam.phone_stage"
test("a wide panel keeps its detent in a round, and turning the phone upright drops Talk to peek", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {hook, detent, round} = await phone()
  hook.wide.matches = true
  round(true)
  assert.equal(detent(), "medium")
  hook.wide.matches = false
  hook.hold()
  assert.equal(detent(), "peek")
  round(false)
  t.mock.timers.tick(80)
  assert.equal(detent(), "medium")
})

// @tag spec: "agents.proposals_multicam.phone_stage"
test("a sheet the person raised during a round stays where they left it when the round ends", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {hook, detent, round} = await phone()
  round(true)
  hook.setDetent("large")
  round(false)
  t.mock.timers.tick(80)
  assert.equal(detent(), "large")
})
