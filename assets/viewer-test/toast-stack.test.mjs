import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

const read = path => readFileSync(new URL(path, import.meta.url), "utf8")
const shell = read("../css/shell.css")
const escape = text => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
// The declarations of the first rule whose selector starts its line and is exactly `selector`.
function rule(css, selector) {
  const match = new RegExp(`(?:^|\\n)\\s*${escape(selector)} \\{([^}]*)\\}`).exec(css)
  assert.ok(match, `no rule for ${selector}`)
  return Object.fromEntries(match[1].split(";").map(d => d.split(/:(.*)/s).map(p => p.trim())).filter(([name]) => name))
}

// The toast's hook as Phoenix bundles it from its colocated script.
async function toastHook() {
  const source = read("../../lib/clay_web/components/ui/toast.ex")
  const script = source.match(/name="\.Toast">([\s\S]*?)<\/script>/)[1]
  return (await import(`data:text/javascript,${encodeURIComponent(script)}`)).default
}

function fakeToast(hook, {expire, text}) {
  const card = {leaving: false, toggleAttribute(_name, on) { this.leaving = on }}
  const label = {textContent: text}
  const closed = []
  const toast = Object.create(hook)
  toast.el = {
    dataset: expire ? {expire: String(expire)} : {},
    getAttribute: name => (name === "data-on-close" ? "[[\"push\",{\"event\":\"lv:clear-flash\"}]]" : null),
    querySelector: selector => (selector === ".k-toast-text" ? label : selector === ".k-toast" ? card : null),
  }
  toast.js = () => ({exec: command => closed.push(command)})
  return {toast, label, card, closed}
}

// @tag spec: "clay.studio_shell.toasts"
test("an info flash closes itself 4 s after its text last changed; an error flash stays", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const hook = await toastHook()

  const info = fakeToast(hook, {expire: 4000, text: "Comparison ended."})
  info.toast.arm()
  t.mock.timers.tick(3000)
  // A patch that leaves the text alone does not hold the toast up longer...
  info.toast.arm()
  t.mock.timers.tick(999)
  assert.equal(info.closed.length, 0)
  t.mock.timers.tick(1)
  assert.equal(info.closed.length, 1)
  assert.equal(info.card.leaving, true)

  // ...and a new message gets its own 4 s.
  const replaced = fakeToast(hook, {expire: 4000, text: "Comparison ended."})
  replaced.toast.arm()
  t.mock.timers.tick(3000)
  replaced.label.textContent = "Saved as eval."
  replaced.toast.arm()
  t.mock.timers.tick(3999)
  assert.equal(replaced.closed.length, 0)
  t.mock.timers.tick(1)
  assert.equal(replaced.closed.length, 1)

  const error = fakeToast(hook, {text: "Preview the draft parts again."})
  error.toast.arm()
  t.mock.timers.tick(60_000)
  assert.equal(error.closed.length, 0)
})

// @tag spec: "clay.studio_shell.toasts"
test("floating toasts stack upward: the shell's toast, then the error flash, then the info flash", () => {
  const step = "calc(48px + 8px)"
  assert.equal(rule(shell, ".k-toast-place[data-place=float]").translate, "0 calc(-1 * var(--k-toast-lift, 0px))")
  // Registered, so the hook reads a resolved length such as "56px" from getComputedStyle.
  assert.match(shell, /@property --k-toast-lift \{ syntax: "<length>"; inherits: false; initial-value: 0px; \}/)
  assert.match(shell, new RegExp(`:root:has\\(\\.shell #toast\\) :is\\(#flash-error, #flash-info\\),\\s*:root:has\\(#flash-error\\) #flash-info \\{ --k-toast-lift: ${escape(step)}; \\}`))
  assert.equal(rule(shell, ":root:has(.shell #toast):has(#flash-error) #flash-info")["--k-toast-lift"], "calc(2 * (48px + 8px))")
  // A toast is one line, 48 px tall (ui.css), so a row is that and the 8 px gap.
  assert.match(read("../css/ui.css"), /\.k-toast \{[^}]*min-height: 48px;/)
  assert.match(read("../css/ui.css"), /\.k-toast-text \{[^}]*white-space: nowrap;/)
})

// A 1440 x 900 window: Point, Fit and Section sit in the dock at 836 px. The Take
// tray is a centred dialog ending at 705 px. On a 390 x 844 phone a modal sheet
// rises from the bottom edge.
// @tag spec: "clay.studio_shell.toasts"
test("over a dialog that ends above the dock a toast keeps its place; over a bottom sheet it drops", async t => {
  const hook = await toastHook()
  const before = {document: globalThis.document, ResizeObserver: globalThis.ResizeObserver, getComputedStyle: globalThis.getComputedStyle}
  t.after(() => Object.assign(globalThis, before))
  globalThis.ResizeObserver = class { observe() {} disconnect() {} }
  const rect = (top, height) => ({top, height, bottom: top + height})
  const place = ({height, dockTop, sheet, lift = 0}) => {
    globalThis.document = {documentElement: {clientHeight: height}, querySelector: selector =>
      selector === "#viewer .cv-dock" ? {getBoundingClientRect: () => rect(dockTop, 48)}
        // A sheet still sliding in paints a whole height lower than its layout box.
        : selector.includes(".k-sheet-root[data-modal=true]") && sheet
          ? {offsetTop: sheet.top, offsetHeight: sheet.height, getBoundingClientRect: () => rect(sheet.top + sheet.height, sheet.height)}
          : null}
    globalThis.getComputedStyle = () => ({getPropertyValue: name => (name === "--k-toast-lift" ? `${lift}px` : "")})
    const props = {}
    const toast = Object.create(hook)
    toast.el = {dataset: {place: "float"}, offsetHeight: 48, closest: () => null,
      style: {setProperty: (k, v) => { props[k] = v }, removeProperty: k => { delete props[k] }}}
    hook.place.call(toast)
    return {bottom: toast.el.style.bottom, over: props["--k-toast-over-sheet"]}
  }

  assert.deepEqual(place({height: 900, dockTop: 836, sheet: rect(196, 509)}), {bottom: "72px", over: "72px"})
  // Two rows up the stack it would reach the dialog, so it goes to the screen's bottom.
  assert.deepEqual(place({height: 900, dockTop: 836, sheet: rect(196, 509), lift: 112}), {bottom: "72px", over: undefined})
  assert.deepEqual(place({height: 844, dockTop: 383, sheet: rect(300, 544)}), {bottom: "469px", over: undefined})
  assert.deepEqual(place({height: 900, dockTop: 836}), {bottom: "72px", over: undefined})

  const modal = rule(shell, ":root:has(.shell .k-sheet-root[data-modal=true]:not([hidden])) .k-toast-place[data-place=float]")
  assert.equal(modal.bottom, "var(--k-toast-over-sheet, calc(max(16px, var(--k-safe-b)) + 8px)) !important")
  // Beside Talk the toast stays centred on the canvas, not the window.
  assert.equal(modal.right, undefined)
})
