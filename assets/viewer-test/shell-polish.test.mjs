import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

const read = path => readFileSync(new URL(path, import.meta.url), "utf8")
const shell = read("../css/shell.css"), chat = read("../css/chat.css")
const escape = text => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
// The declarations of the first rule whose selector starts its line and is exactly `selector`.
function rule(css, selector) {
  const match = new RegExp(`(?:^|\\n)\\s*${escape(selector)} \\{([^}]*)\\}`).exec(css)
  assert.ok(match, `no rule for ${selector}`)
  return Object.fromEntries(match[1].split(";").map(d => d.split(/:(.*)/s).map(p => p.trim())).filter(([name]) => name))
}
// The text of the @media block for `query`: the first one, or the one holding `anchor`.
function media(css, query, anchor) {
  const head = `@media ${query} {`
  const at = anchor ? css.lastIndexOf(head, css.indexOf(anchor)) : css.indexOf(head)
  assert.ok(at >= 0, `no @media ${query}`)
  let depth = 0
  for (let i = css.indexOf("{", at); i < css.length; i++) {
    if (css[i] === "{") depth++
    if (css[i] === "}" && --depth === 0) return css.slice(at, i + 1)
  }
  assert.fail(`unclosed @media ${query}`)
}
const phone = "(width < 640px), (width < 1024px) and (orientation: portrait)"
// The unlayered phone block of the Talk column's rules.
const talkPhone = () => media(shell, phone, ".shell-sheet[data-detent=peek] :is(.studio-talk-history")

// @tag spec: "clay.studio_shell.phone"
test("the Talk feed fades a full line at both edges, over padding of the same height", () => {
  const feed = rule(chat, ".kc-scroll")
  assert.equal(feed.padding, "var(--k-body-lh) var(--k-gutter)")
  assert.equal(feed["mask-image"], "linear-gradient(to bottom, transparent, black var(--k-body-lh), black calc(100% - var(--k-body-lh)), transparent)")
})

// @tag spec: "clay.studio_shell.phone"
test("the suggestion row shows only chips that fit whole; an empty chat wraps all of them", () => {
  const row = rule(shell, ".shell-sheet .kc-suggestions")
  assert.equal(row["flex-wrap"], "wrap")
  assert.equal(row.overflow, "hidden")
  assert.equal(row["mask-image"], "none")
  // One row: a chip in the shell is a full tap tall, inside the row's 2 px padding.
  assert.equal(row["max-height"], "calc(var(--k-tap) + 4px)")
  assert.match(shell, /\.shell button:not\(\[data-sheet-grabber\]\), \.shell a\.k-icon-btn \{ min-height: var\(--k-tap\); \}/)
  assert.equal(rule(chat, ".kc-suggestions").padding, "2px var(--k-gutter)")
  assert.equal(rule(chat, ".kc-panel:has(#chat-entries:empty) .kc-suggestions")["max-height"], "none")
})

// @tag spec: "clay.studio_shell.phone"
test("on a phone, open Round details shrink before the composer does", () => {
  const block = talkPhone()
  assert.equal(rule(block, ".shell-sheet:has(#comparison-details[open]) .kc-scroll-wrap").contain, "size")
  assert.equal(rule(block, ".shell-sheet:has(#comparison-details[open]) .kc-panel").flex, "1 0 auto")
  assert.equal(rule(block, ".shell-sheet:has(#comparison-details[open]) .kc-dock")["max-height"], "none")
  const details = rule(block, ".shell-sheet .mc-details[open]")
  assert.equal(details.flex, "0 1 auto")
  assert.equal(details["min-height"], "calc(var(--k-tap) + var(--k-gutter))")
  // multicam.css is unlayered, so this override has to be too, and more specific:
  // every @layer before the block has closed by the time it starts.
  const before = shell.slice(0, shell.indexOf(block))
  assert.equal(before.split("{").length, before.split("}").length, "the phone block sits outside any @layer")
})

// @tag spec: "clay.studio_shell.phone"
test("at rest on a phone the model line gives the feed its room and History drops its padding", () => {
  assert.match(shell, /@media \(width < 640px\), \(width < 1024px\) and \(orientation: portrait\) \{ \.shell-sheet:is\(\[data-detent=peek\], \[data-detent=medium\]\) \.shell-composer-meta \{ display: none; \} \}/)
  assert.equal(rule(talkPhone(), ".shell .studio-talk-history")["padding-block"], "0")
  assert.equal(rule(read("../css/chat.css"), ".studio-talk-history").padding, "var(--k-gap)")
})

// @tag spec: "clay.studio_shell.floating"
test("the header menu fades its bottom edge while more of it sits below", () => {
  const cue = rule(shell, ".shell-menu::after")
  assert.equal(cue.position, "sticky")
  assert.equal(cue.bottom, "0")
  assert.equal(cue.opacity, "0")
  assert.equal(cue["animation-timeline"], "scroll(nearest block)")
  assert.match(cue.animation, /^shell-menu-more /)
  assert.match(shell, /@keyframes shell-menu-more \{ from, 85% \{ opacity: 1; \} to \{ opacity: 0; \} \}/)
})

// @tag spec: "clay.studio_feedback.startup"
test("the startup line stands where the viewer's status pill will, and goes once the dock exists", () => {
  const stage = read("../../lib/clay_web/live/project/stage.ex")
  assert.match(stage, /<p data-studio-progress class="shell-startup">Connecting…<\/p>/)
  const line = rule(shell, ".shell-startup")
  assert.equal(line.position, "absolute")
  assert.equal(line.left, "calc((100% - var(--k-inset-right, 0px)) / 2)")
  assert.equal(line.bottom, "calc(var(--k-inset-bottom, 0px) + 12px)")
  // Before the shell's JS writes the insets, it keeps clear of where the sheet first paints.
  assert.match(shell, /\.shell-startup \{ bottom: calc\(var\(--k-inset-bottom, calc\(var\(--k-vvh, 100dvh\) \* 0\.52\)\) \+ 12px\); \}/)
  const wide = "(min-width: 1024px), (min-width: 640px) and (orientation: landscape)"
  const header = media(shell, wide, "--k-shell-panel-inset:")
  const startup = media(shell, wide, "left: calc((100% - var(--k-inset-right, var(--k-shell-panel-inset)))")
  assert.equal(rule(read("../css/tokens.css"), ":root")["--k-shell-panel-width"], "min(400px, 42vw)")
  assert.equal(rule(shell, ".shell #project-sheet").width, "var(--k-shell-panel-width)")
  assert.equal(rule(header, ".shell")["--k-shell-panel-inset"], "calc(var(--k-shell-panel-width) + max(12px, var(--k-safe-r)))")
  const inset = "var(--k-inset-right, var(--k-shell-panel-inset))"
  assert.equal(rule(header, ".shell-header").right, "calc(" + inset + " + 12px)")
  assert.equal(rule(startup, ".shell-startup").left, "calc((100% - " + inset + ") / 2)")
  assert.equal(line.translate, "-50% 0")
  assert.equal(rule(shell, ".cv-root:has(.cv-dock) .shell-startup").display, "none")
  // The viewer builds its dock, with the status pill in it, when Studio mounts.
  assert.match(read("../js/viewer/ui.js"), /h\("div", \{class: "cv-dock"\}, \[status,/)
})

// @tag spec: "clay.studio_shell.floating"
test("on a phone Print and Cut keep their icon and give the title the room", () => {
  const header = read("../../lib/clay_web/live/project/header.ex")
  assert.match(header, /<span class="shell-action-word">Print<\/span>/)
  assert.match(header, /<span class="shell-action-word">Cut<\/span>/)
  const block = media(shell, "(width < 640px)")
  assert.equal(rule(block, ".shell-place")["max-width"], "none")
  assert.equal(rule(block, ".shell-place")["min-width"], "0")
  assert.equal(rule(block, ".shell-actions .k-btn:has(> .shell-action-word)").width, "var(--k-tap)")
  const word = rule(block, ".shell-action-word")
  assert.equal(word.position, "absolute")
  assert.equal(word["clip-path"], "inset(50%)")
})

// Latest floats over the feed's foot, and it sat on words: "Run the [Latest] eck" in
// a bubble at 1440 and the Turn card's estimate line at 1024
// (stage/27-b9888939-grid-reasons-1440.png). While it shows, the feed fades out a
// line above it and is gone by its top.
// @tag spec: "clay.studio_shell.phone"
test("while Latest shows, the feed has faded out under it", () => {
  const wrap = rule(chat, ".kc-scroll-wrap"), jump = rule(chat, ".kc-jump")
  assert.equal(wrap["--kc-jump-foot"], "10px")
  assert.equal(wrap["--kc-jump-h"], "36px")
  assert.equal(jump.bottom, "var(--kc-jump-foot)")
  assert.equal(jump.height, "var(--kc-jump-h)")
  const fade = rule(chat, ".kc-scroll-wrap:has(> .kc-jump[data-shown=true]) > .kc-scroll")["mask-image"]
  assert.match(fade, /^linear-gradient\(to bottom, transparent, black var\(--k-body-lh\),\s+black calc\(100% - var\(--kc-jump-foot\) - var\(--kc-jump-h\) - var\(--k-body-lh\)\), transparent calc\(100% - var\(--kc-jump-foot\) - var\(--kc-jump-h\)\)\)$/)
})
