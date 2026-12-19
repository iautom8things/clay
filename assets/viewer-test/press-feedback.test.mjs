import test from "node:test"
import assert from "node:assert/strict"
import {selectBeforePush} from "../js/press_feedback.js"

function fixture(t, current = false, closest = false) {
  const attr = current ? "aria-pressed" : "aria-selected"
  const option = selected => ({
    dataset: {serverSelected: String(selected)},
    attrs: new Map([[attr, String(selected)], ...(selected ? [["data-selected", ""]] : [])]),
    pending: false,
    setAttribute(name, value) { this.attrs.set(name, value) },
    toggleAttribute(name, on) { on ? this.attrs.set(name, "") : this.attrs.delete(name) },
    closest(selector) { return selector === "[data-server-selected]" ? this : container },
    classList: {contains() { return false }},
  })
  const first = option(true), second = option(false)
  second.classList.contains = () => second.pending
  let observer
  const originalDocument = globalThis.document
  const originalObserver = globalThis.MutationObserver
  const container = {querySelectorAll: () => [first, second]}
  globalThis.document = {querySelector: () => container}
  globalThis.MutationObserver = class {
    constructor(callback) { this.callback = callback; observer = this }
    observe() {}
    disconnect() { this.disconnected = true }
  }
  t.after(() => { globalThis.document = originalDocument; globalThis.MutationObserver = originalObserver })
  selectBeforePush({target: second, detail: {...(closest ? {closest: ".k-seg"} : {group: "#choices"}), attr, current, confirm: true}})
  return {first, second, observer}
}

test("selection answers before acknowledgement and restores a refused pick", t => {
  const {first, second, observer} = fixture(t, false, true)
  assert.equal(first.attrs.get("aria-selected"), "false")
  assert.equal(second.attrs.get("aria-selected"), "true")
  second.pending = true
  observer.callback()
  assert.equal(second.attrs.get("aria-selected"), "true")
  second.pending = false
  observer.callback()
  assert.equal(first.attrs.get("aria-selected"), "true")
  assert.equal(second.attrs.get("aria-selected"), "false")
  assert.equal(observer.disconnected, true)
})

test("plate acknowledgement keeps the confirmed selection and clears the old highlight", t => {
  const {first, second, observer} = fixture(t, true)
  assert.equal(first.attrs.has("data-selected"), false)
  assert.equal(second.attrs.get("aria-current"), "true")
  first.dataset.serverSelected = "false"
  second.dataset.serverSelected = "true"
  observer.callback()
  assert.equal(first.attrs.get("aria-pressed"), "false")
  assert.equal(second.attrs.get("aria-pressed"), "true")
  assert.equal(second.attrs.has("data-selected"), true)
})

async function feedbackShell(t, pending = []) {
  const {installFeedback} = await import("../js/studio/feedback.js")
  t.mock.timers.enable({apis: ["setTimeout"]})
  const on = (listeners, type, fn) => { (listeners[type] ||= []).push(fn) }
  const off = (listeners, type, fn) => { listeners[type] = (listeners[type] || []).filter(f => f !== fn) }
  const fire = (listeners, type, event = {}) => { for (const fn of listeners[type] || []) fn(event) }
  const windowListeners = {}, shellListeners = {}
  const node = () => ({hidden: true, addEventListener() {}, removeEventListener() {}})
  const parts = {"#shell-watchdog": node(), "#shell-reconnecting": node(), "#shell-retry": node()}
  const shell = {
    querySelector: selector => parts[selector],
    querySelectorAll: () => pending,
    addEventListener: (type, fn) => on(shellListeners, type, fn),
    removeEventListener: (type, fn) => off(shellListeners, type, fn),
    toggleAttribute() {},
    closest: () => null,
    contains: () => true,
    parentElement: {},
  }
  const before = {window: globalThis.window, MutationObserver: globalThis.MutationObserver}
  globalThis.window = {addEventListener: (type, fn) => on(windowListeners, type, fn), removeEventListener: (type, fn) => off(windowListeners, type, fn)}
  let observer, options
  globalThis.MutationObserver = class {
    constructor(fn) { observer = fn }
    observe(_, opts) { options = opts }
    disconnect() {}
  }
  const scan = (attribute = "data-job-progress") => {
    if (options.attributes && options.attributeFilter.includes(attribute)) observer()
  }
  t.after(() => Object.assign(globalThis, before))
  const feedback = installFeedback(shell, {main: {isConnected: () => true}})
  return {feedback, fire, shellListeners, windowListeners, scan, note: parts["#shell-watchdog"]}
}

// @tag spec: "clay.studio_feedback.pending"
test("only the job's own progress buys it another eight seconds", async t => {
  const job = {dataset: {jobProgress: "loading:0.2"}}
  const pending = [job]
  const {feedback, scan, note} = await feedbackShell(t, pending)
  t.mock.timers.tick(7000)
  job.dataset.jobProgress = "drawing:0.5"
  scan()
  t.mock.timers.tick(7000)
  assert.equal(note.hidden, true)
  scan("class")
  t.mock.timers.tick(1000)
  assert.equal(note.hidden, false)
  job.dataset.jobProgress = "drawing:0.7"
  scan()
  assert.equal(note.hidden, true)
  pending.length = 0
  scan()
  t.mock.timers.tick(8000)
  assert.equal(note.hidden, true)
  feedback.destroy()
})

// @tag spec: "clay.studio_feedback.pending"
test("a busy sibling cannot clear the warning for a stalled action", async t => {
  const job = {dataset: {jobProgress: "0.2"}}
  const pending = [{dataset: {}}, job]
  const {feedback, scan, note} = await feedbackShell(t, pending)
  t.mock.timers.tick(8000)
  assert.equal(note.hidden, false)
  job.dataset.jobProgress = "0.3"
  scan()
  assert.equal(note.hidden, false)
  pending.shift()
  scan("data-loading")
  assert.equal(note.hidden, true)
  feedback.destroy()
})

// A sideways swipe ends with pointercancel instead of pointerup.
// @tag spec: "clay.ui_feedback.pending_controls"
test("a press shade clears when a swipe ends the press in pointercancel", async t => {
  const {feedback, fire, shellListeners, windowListeners} = await feedbackShell(t)
  const button = {disabled: false, attributes: new Set(), closest() { return this },
    setAttribute(name) { this.attributes.add(name) }, removeAttribute(name) { this.attributes.delete(name) }}

  fire(shellListeners, "pointerdown", {target: button})
  assert.equal(button.attributes.has("data-pressed"), true)
  fire(windowListeners, "pointercancel")
  t.mock.timers.tick(120)
  assert.equal(button.attributes.has("data-pressed"), false)

  feedback.destroy()
  assert.deepEqual([windowListeners.pointerup, windowListeners.pointercancel], [[], []])
})
