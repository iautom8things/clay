import assert from 'node:assert/strict'
import test from 'node:test'
import {AreaSwitcher, areaHold} from '../js/area_switcher.js'

function switcher(t) {
  let resize
  const original = globalThis.ResizeObserver
  globalThis.ResizeObserver = class {
    constructor(callback) { resize = callback }
    observe() {}
    disconnect() {}
  }
  t.after(() => { globalThis.ResizeObserver = original })

  const previousStorage = Object.getOwnPropertyDescriptor(globalThis, 'sessionStorage')
  const stored = new Map()
  Object.defineProperty(globalThis, 'sessionStorage', {configurable: true, value: {
    getItem(key) { return stored.get(key) ?? null },
    setItem(key, value) { stored.set(key, String(value)) },
    removeItem(key) { stored.delete(key) },
  }})
  t.after(() => {
    if (previousStorage) Object.defineProperty(globalThis, 'sessionStorage', previousStorage)
    else delete globalThis.sessionStorage
  })

  const listeners = new Map()
  let width = 800
  let selected = 'codex'
  const positions = {main: [0, 60], codex: [500, 650]}
  const row = {
    dataset: {project: 'project', turn: 'first'},
    addEventListener(name, listener) { listeners.set(name, listener) },
    scrollLeft: 0,
    get clientWidth() { return width },
    getBoundingClientRect() { return {left: 0, right: width} },
    querySelector() {
      return {
        id: selected,
        getBoundingClientRect() {
          const [left, right] = positions[selected]
          return {left: left - row.scrollLeft, right: right - row.scrollLeft, width: right - left}
        },
      }
    },
    scrollTo({left}) { this.scrollLeft = left },
  }
  const hook = {...AreaSwitcher, el: row}
  hook.mounted()
  t.after(() => hook.destroyed())
  return {
    row,
    hook,
    resizeTo(value) { width = value; resize() },
    select(value) { selected = value; hook.updated() },
    pick(area) {
      listeners.get('click')({target: {closest() { return {getAttribute() { return area }} }}})
    },
  }
}

test('the selected chip stays fully inside the row after the viewport narrows', t => {
  const ui = switcher(t)
  assert.equal(ui.row.scrollLeft, 0)
  ui.resizeTo(390)
  const chip = ui.row.querySelector().getBoundingClientRect()
  assert.ok(chip.left >= 0)
  assert.ok(chip.right <= ui.row.clientWidth)
})

test('activity updates preserve a hand scroll, while a new selection is revealed', t => {
  const ui = switcher(t)
  ui.select('main')
  ui.resizeTo(390)
  ui.row.scrollLeft = 200
  ui.hook.updated()
  assert.equal(ui.row.scrollLeft, 200)
  ui.select('codex')
  const chip = ui.row.querySelector().getBoundingClientRect()
  assert.ok(chip.left >= 0)
  assert.ok(chip.right <= ui.row.clientWidth)
})

test('a hand-picked area survives resize and activity, then clears for the next turn', t => {
  const ui = switcher(t)
  ui.pick('codex')
  const held = areaHold()
  assert.deepEqual(JSON.parse(held), {project: 'project', turn: 'first', area: 'codex'})
  ui.resizeTo(390)
  ui.hook.updated()
  assert.equal(areaHold(), held)
  const chip = ui.row.querySelector().getBoundingClientRect()
  assert.ok(chip.left >= 0)
  assert.ok(chip.right <= ui.row.clientWidth)
  ui.row.dataset.turn = 'second'
  ui.hook.updated()
  assert.equal(areaHold(), null)
})
