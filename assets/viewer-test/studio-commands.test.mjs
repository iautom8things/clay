import test from 'node:test'
import assert from 'node:assert/strict'
import {readFile} from 'node:fs/promises'

const source = await readFile(new URL('../js/studio/commands.js', import.meta.url), 'utf8')
const {StudioCommands} = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

test('Cmd-P and Ctrl-P invoke the enabled routed Print command and clean up the shortcut', () => {
  const listeners = new Map()
  const oldWindow = globalThis.window
  const oldDocument = globalThis.document
  const oldCustomEvent = globalThis.CustomEvent
  let enabled = true, clicked = 0
  globalThis.CustomEvent = class { constructor(type) { this.type = type } }
  globalThis.window = {
    addEventListener: (name, callback) => listeners.set(name, callback),
    removeEventListener: name => listeners.delete(name),
    dispatchEvent() {},
  }
  globalThis.document = {activeElement: null}
  const hook = Object.assign({el: {
    querySelector: selector => selector === 'input' ? {value: ''} : enabled ? {click() { clicked++ }} : null,
    matches: () => false,
    addEventListener() {}, removeEventListener() {},
  }}, StudioCommands)
  try {
    hook.mounted()
    for (const mods of [{metaKey: true}, {ctrlKey: true}]) {
      let prevented = false
      listeners.get('keydown')({key: 'p', ...mods, preventDefault() { prevented = true }})
      assert.equal(prevented, true)
    }
    assert.equal(clicked, 2)
    enabled = false
    let prevented = false
    listeners.get('keydown')({key: 'p', metaKey: true, preventDefault() { prevented = true }})
    assert.equal(prevented, false)
    assert.equal(clicked, 2)
    hook.destroyed()
    assert.equal(listeners.has('keydown'), false)
  } finally {
    globalThis.window = oldWindow
    globalThis.document = oldDocument
    globalThis.CustomEvent = oldCustomEvent
  }
})
