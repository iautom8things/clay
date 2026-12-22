import assert from "node:assert/strict"
import {test} from "node:test"
import {composerDelivery, guardSubmits} from "../js/composer_delivery.js"

function composer({question = false, attachments = false} = {}) {
  const stored = new Map()
  globalThis.sessionStorage = {
    getItem: key => stored.get(key) || null,
    setItem: (key, value) => stored.set(key, value),
    removeItem: key => stored.delete(key),
  }
  globalThis.window = new EventTarget()
  const line = {hidden: true, textContent: "", dataset: {deliveryNote: ""}}
  let attachedLine = line
  line.remove = () => { attachedLine = null }
  globalThis.document = {getElementById: id => id === "open-question" && question ? {} : null, createElement: () => ({hidden: true, dataset: {}, setAttribute() {}, remove() { attachedLine = null }})}
  const field = Object.assign(new EventTarget(), {
    value: "", dataset: {project: "case"},
    matches: selector => selector === "#composer-form textarea[data-project]",
  })
  const sent = []
  let online = true
  const form = {
    id: "composer-form", dataset: {},
    matches: () => true,
    querySelector: selector => selector === "[data-delivery-note]" ? attachedLine : selector === ".kc-attachments" ? (attachments ? {} : null) : field,
    appendChild(line) { attachedLine = line },
    requestSubmit() {
      const event = new Event("submit", {cancelable: true})
      Object.defineProperty(event, "target", {value: form})
      window.dispatchEvent(event)
      if (!event.defaultPrevented) sent.push(field.value)
    },
  }
  field.form = form
  guardSubmits({main: {isConnected: () => online}})
  return {
    field, form, line, sent,
    online(value) { online = value },
    isConnected() { return online },
    type(text) {
      field.value = text
      const event = new Event("input", {bubbles: true})
      Object.defineProperty(event, "target", {value: field})
      window.dispatchEvent(event)
    },
    saved() { return JSON.parse(sessionStorage.getItem("clay:unsent:case")) },
  }
}

test("a confirmed connected send clears its delivery state and keeps the fixed note slot", () => {
  const c = composer()
  c.type("Make the lid thicker")
  c.form.requestSubmit()
  assert.deepEqual(c.sent, ["Make the lid thicker"])
  assert.equal(c.saved().state, "sent-unconfirmed")
  composerDelivery.confirm(c.field)
  assert.equal(c.saved(), null)
  assert.equal(c.line.hidden, true)
  assert.equal(c.form.querySelector("[data-delivery-note]"), c.line)
})

test("an unconfirmed warning survives lost DOM attributes and the next refresh", () => {
  const c = composer()
  c.type("Make the lid thicker")
  c.form.requestSubmit()
  c.field.value = ""
  composerDelivery.recover(c.field)
  c.field.dataset = {project: "case"}
  c.form.dataset = {}
  c.line.hidden = true
  c.line.textContent = ""
  composerDelivery.refresh(c.field)
  assert.equal(c.line.hidden, false)
  assert.match(c.line.textContent, /^Could not confirm your request/)
  assert.deepEqual(c.sent, ["Make the lid thicker"])
})

test("a first message the server still holds comes back as a draft, with the last edit", () => {
  const c = composer()
  c.type("Make the lid 3 mm")
  c.form.requestSubmit()
  c.field.value = "Make the lid"
  c.field.dataset = {project: "case", held: "r1"}
  composerDelivery.recover(c.field)
  assert.equal(c.field.value, "Make the lid 3 mm")
  assert.equal(c.saved(), null)
  assert.equal(c.line.hidden, true)
  assert.deepEqual(c.sent, ["Make the lid 3 mm"])
})

test("editing or clearing a recovered uncertain request dismisses it through later recovery", () => {
  for (const edit of ["", "A different request"]) {
    const c = composer()
    c.type("Make the lid thicker")
    c.form.requestSubmit()
    c.field.value = ""
    composerDelivery.recover(c.field)
    assert.equal(c.line.hidden, false)
    c.type(edit)
    assert.equal(c.saved(), null)
    assert.equal(c.line.hidden, true)
    composerDelivery.recover(c.field)
    assert.equal(c.field.value, edit)
    assert.equal(c.line.hidden, true)
    assert.deepEqual(c.sent, ["Make the lid thicker"])
  }
})

test("empty and whitespace submissions leave no request to overwrite a later edit", () => {
  for (const empty of ["", " \n "]) {
    const c = composer()
    c.type(empty)
    c.form.requestSubmit()
    assert.equal(c.saved(), null)
    c.type("Make the walls 2 mm")
    composerDelivery.recover(c.field)
    assert.equal(c.field.value, "Make the walls 2 mm")
    assert.equal(c.saved(), null)
    assert.equal(c.line.hidden, true)
  }
})

test("a rejected or unconfirmed request cannot replace different unsent text", () => {
  const c = composer()
  c.type("Earlier request")
  c.form.requestSubmit()
  c.type("Make the walls 2 mm")
  composerDelivery.recover(c.field)
  assert.equal(c.field.value, "Make the walls 2 mm")
  assert.equal(c.saved(), null)
  assert.equal(c.line.hidden, true)
})

test("encoded Stop refuses offline before setting Stopping and remains usable after reconnect", () => {
  const c = composer()
  const attrs = {
    id: "composer-stop", class: "kc-stop", type: "button",
    "phx-click": JSON.stringify([
      ["set_attr", {attr: ["data-stopping", ""], to: "#composer-form"}],
      ["push", {event: "stop"}],
    ]),
  }
  const stop = {
    getAttribute: name => attrs[name] ?? null,
    closest(selector) {
      if (selector === "form") return c.form
      if (selector.startsWith(".")) return attrs.class.split(/\s+/).includes(selector.slice(1)) ? this : null
      const attr = selector.match(/^\[([^=\]]+)(?:="([^"]*)")?\]$/)
      return attr && Object.hasOwn(attrs, attr[1]) &&
        (attr[2] === undefined || attrs[attr[1]] === attr[2]) ? this : null
    },
  }
  const square = {closest: selector => stop.closest(selector)}
  const pushed = []
  // LiveView's click handler runs after the capture guard, even when its push cannot send.
  window.addEventListener("click", event => {
    const button = event.target.closest("[phx-click]")
    for (const [op, args] of JSON.parse(button.getAttribute("phx-click"))) {
      if (op === "set_attr") {
        assert.equal(args.to, "#composer-form")
        assert.deepEqual(args.attr, ["data-stopping", ""])
        c.form.dataset.stopping = ""
      } else if (op === "push" && c.isConnected()) pushed.push(args.event)
    }
  })
  const press = () => {
    const event = new Event("click", {cancelable: true})
    Object.defineProperty(event, "target", {value: square})
    window.dispatchEvent(event)
    return event
  }

  assert.equal(square.closest('[phx-click="stop"]'), null)
  assert.equal(square.closest(".kc-send"), null)
  assert.equal(square.closest(".kc-stop"), stop)
  c.online(false)
  assert.equal(press().defaultPrevented, true)
  assert.equal(c.line.textContent, "Offline. Stop works when Clay reconnects.")
  assert.equal(Object.hasOwn(c.form.dataset, "stopping"), false)
  assert.deepEqual(pushed, [])

  c.online(true)
  composerDelivery.recover(c.field)
  assert.equal(c.line.hidden, true)
  assert.deepEqual(pushed, [])
  assert.equal(press().defaultPrevented, false)
  assert.equal(c.form.dataset.stopping, "")
  assert.deepEqual(pushed, ["stop"])
})

test("a queue made before hooks mount sends later edits once, while clearing cancels it", async () => {
  for (const edit of ["Make it 3 mm and blue", ""]) {
    const c = composer()
    c.online(false)
    c.type("Make it 30 mm")
    c.form.requestSubmit()
    assert.deepEqual(c.sent, [])
    assert.equal(c.line.textContent, "Sends when Clay reconnects")
    c.type(edit)
    c.online(true)
    composerDelivery.recover(c.field)
    composerDelivery.recover(c.field)
    await new Promise(queueMicrotask)
    assert.deepEqual(c.sent, edit ? [edit] : [])
    assert.equal(c.field.value, edit)
    if (!edit) assert.equal(c.line.hidden, true)
  }
})


test("offline question answers and messages with attachments never queue", () => {
  for (const state of [{question: true}, {attachments: true}]) {
    const c = composer(state)
    c.type('Choose the rounded lid')
    c.online(false)
    c.form.requestSubmit()
    assert.equal(c.saved(), null)
    assert.deepEqual(c.sent, [])
    assert.equal(c.field.value, 'Choose the rounded lid')
    assert.match(c.line.textContent, /Offline/)
  }
})

test("a queued message becomes review-only when a question appears before recovery", async () => {
  const c = composer()
  c.type('Make the base thicker')
  c.online(false)
  c.form.requestSubmit()
  assert.equal(c.saved().state, 'queued')
  document.getElementById = id => id === 'open-question' ? {} : null
  c.online(true)
  composerDelivery.recover(c.field)
  await new Promise(queueMicrotask)
  assert.deepEqual(c.sent, [])
  assert.equal(c.saved().state, 'held')
  assert.match(c.line.textContent, /Review this message/)
})


test("editing a held answer survives the next recovery without restoring old words", async () => {
  const c = composer()
  c.type('Make the base thicker')
  c.online(false)
  c.form.requestSubmit()
  document.getElementById = id => id === 'open-question' ? {} : null
  c.online(true)
  composerDelivery.recover(c.field)
  await new Promise(queueMicrotask)
  assert.equal(c.saved().state, 'held')
  c.type('Keep the rounded lip instead')
  composerDelivery.recover(c.field)
  assert.equal(c.field.value, 'Keep the rounded lip instead')
  assert.equal(c.saved(), null)
  assert.deepEqual(c.sent, [])
})
