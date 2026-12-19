import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

const read = path => readFileSync(new URL(path, import.meta.url), "utf8")
// The declarations of the first rule whose selector is exactly `selector`.
function declarations(css, selector) {
  const at = css.indexOf(`${selector} {`)
  assert.ok(at >= 0, `no rule for ${selector}`)
  const body = css.slice(at + selector.length + 2, css.indexOf("}", at))
  return Object.fromEntries(body.split(";").map(d => d.split(/:(.*)/s).map(p => p.trim())).filter(([name]) => name))
}

// The toast's hook as Phoenix bundles it from its colocated script.
async function toastHook() {
  const source = read("../../lib/clay_web/components/ui/toast.ex")
  const script = source.match(/name="\.Toast">([\s\S]*?)<\/script>/)[1]
  return (await import(`data:text/javascript,${encodeURIComponent(script)}`)).default
}

const rect = (top, height) => ({top, height, bottom: top + height})

// A 390 x 844 phone: the Talk sheet rests at 439 px, and the viewer's dock sits
// 12 px above it holding Point, Fit and Section, 44 px tall. In the shell the
// tool bar is always in the dock (ui.js layout), so the dock's top is the line
// a toast keeps 8 px above. Flash toasts render after the <main> that holds the
// shell (Layouts.app), so they are fixed to the window and measure from it.
// @tag spec: "clay.studio_shell.floating"
test("a flash toast outside the shell clears the tool bar in the viewer's dock", async t => {
  const hook = await toastHook()
  const shell = {getBoundingClientRect: () => rect(0, 844)}
  const dock = {getBoundingClientRect: () => rect(383, 44)}
  const before = {document: globalThis.document, ResizeObserver: globalThis.ResizeObserver}
  globalThis.document = {documentElement: {clientHeight: 844}, querySelector: selector =>
    selector === "#viewer .cv-dock" ? dock : null}
  globalThis.ResizeObserver = class { observe() {} disconnect() {} }
  t.after(() => Object.assign(globalThis, before))
  const place = closest => {
    const toast = {el: {dataset: {place: "float"}, style: {removeProperty() {}}, closest}}
    hook.place.call(toast)
    return toast.el.style.bottom
  }

  // #flash-info and #flash-error sit outside .shell.
  assert.equal(place(() => null), `${844 - 383 + 8}px`)
  // The overlays' own toast sits inside it and lands on the same line.
  assert.equal(place(() => shell), `${844 - 383 + 8}px`)
  // Beside Talk in a wide layout, a flash toast keeps to the canvas like the shell's own.
  const css = read("../css/shell.css")
  assert.match(css, /\.shell \[data-place=float\],\s*:root:has\(\.shell\) \.k-toast-place\[data-place=float\] \{ right: var\(--k-inset-right, 0px\);/)
  // Over a modal sheet the toast keeps to the screen's bottom, flash toasts too.
  assert.match(css, /:root:has\(\.shell \.k-sheet-root\[data-modal=true\]:not\(\[hidden\]\)\) \.k-toast-place\[data-place=float\] \{\s*bottom: [^;]+ !important;/)
})

// @tag spec: "agents.proposals_multicam.shared_camera"
test("the per-part Take tray covers Talk's place beside the stage and no more", () => {
  const talk = declarations(read("../css/shell.css"), ".shell #project-sheet")
  const tray = declarations(read("../css/multicam.css"), "#comparison-pick-sheet[data-placement=panel]")
  for (const side of ["top", "right", "bottom", "width"]) assert.equal(tray[side], talk[side], side)
})

// Point, Fit and Section sit in the viewer's dock at the canvas's bottom edge,
// on the line the shell's job signals use. The way back to the round takes the
// round controls' place at the top instead.
// @tag spec: "agents.proposals.screens.end"
test("Back to live comparison sits where the round controls were, clear of the tool bar", () => {
  const css = read("../css/multicam.css")
  const pill = declarations(css, "#multicam-resume")
  assert.equal(pill.top, "calc(var(--k-inset-top, 0px) + var(--k-gap))")
  assert.equal(pill.bottom, "auto")
  assert.equal(pill.left, declarations(css.slice(css.indexOf("@media (min-width: 1024px)")), ".mc-controls").left)
  assert.equal(pill.translate, "-50% 0")
  // The viewer's collision chip starts on the pill's line, so while the pill
  // shows the chip drops below it: the pill's 12 px inset, its height and 8 px.
  const chip = declarations(css, ".shell:has(#multicam-resume) .cv-ambient")
  assert.equal(chip.top, "calc(var(--cv-inset-t) + 12px + var(--k-tap) + 8px)")
  assert.match(declarations(read("../css/viewer.css"), ".cv-ambient").top, /^calc\(var\(--cv-inset-t\) \+ 12px\)$/)
})

// @tag spec: "clay.studio_shell.conversation_window"
test("Talk fades content cut at a scroll edge and starts the round's estimate on the left", () => {
  const stage = read("../css/multicam.css"), chat = read("../css/chat.css")
  // Round details fade over their bottom padding, so the end of the content clears it.
  const details = declarations(stage, ".mc-details[open]")
  assert.equal(details["padding-bottom"], "var(--k-gutter)")
  assert.equal(details["mask-image"], "linear-gradient(to top, transparent, black var(--k-gutter))")
  assert.equal(declarations(stage, ".mc-details").border, undefined)
  assert.equal(declarations(stage, ".mc-details-slot").display, "contents")
  assert.equal(declarations(stage, ".mc-details-slot:has(> .mc-details) + .studio-talk-history")["border-top"], "var(--k-hairline) solid var(--k-separator)")
  // The feed fades under its top edge over its top padding (shell-polish.test.mjs has both edges).
  const feed = declarations(chat, "  .kc-scroll")
  assert.match(feed.padding, /^var\(--k-body-lh\) /)
  assert.match(feed["mask-image"], /^linear-gradient\(to bottom, transparent, black var\(--k-body-lh\),/)
  assert.equal(declarations(chat, "  .compare-board .kc-usage-estimate")["text-align"], "left")
})
