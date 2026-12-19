import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {captionLine, clockText, cueCaption, formatCost, formatDuration, fullTileHeight, modelRoom, oneScale, roomy, shortNames, tileText, wholeLines} from "../js/studio/tile_outcome.js"

const codex = {label: "Codex", source: "main", outcome: {label: "Needs your answer", reason: "It asked a question. No change to your design", take: false}}
const antigravity = {label: "Antigravity", source: "draft:a", outcome: {label: "Collides with Main", reason: "Main changed bell_50_bottom and 9 more since this comparison started. Choose sources by part to replace Main's version", take: false}}

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile reads its Take flag and reason from the server's outcome", () => {
  assert.deepEqual(tileText(codex), {label: "Codex", status: "Main · Needs your answer",
    reason: "It asked a question. No change to your design", take: false, tone: "neutral"})
  assert.equal(tileText(antigravity).status, "Draft · Collides with Main")
  assert.equal(tileText(antigravity).take, false)
  const ready = tileText({label: "Claude", source: "main", outcome: {label: "Ready", reason: "2 parts are ready to take", take: true}})
  assert.equal(ready.take, true)
  assert.equal(ready.status, "Main · Ready")
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile colours its reason by the outcome's tone, not by whether Take is open", () => {
  const working = {label: "Claude", source: "main", outcome: {label: "Working", reason: "Take opens when it finishes", take: false, tone: "neutral"}}
  assert.equal(tileText(working).tone, "neutral")
  assert.equal(tileText({...codex, outcome: {...codex.outcome, tone: "warn"}}).tone, "warn")
  assert.equal(tileText(null).tone, null)
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a full tile is tall enough that two reason lines clear the action row", () => {
  // The label, status and two reason lines end 12 + 4 × 16 = 76 px down. The
  // action row starts at 144 - 12 - 44 = 88 px, so a gap stays between them.
  assert.equal(fullTileHeight({line: 16, tap: 44, gap: 12}), 144)
})

// --k-caption-lh is 1rem on a phone and 0.875rem from 1024 px up (tokens.css).
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile's caption line reads the token in px at the root font size", () => {
  assert.equal(captionLine("1rem", 16), 16)
  assert.equal(captionLine(" 0.875rem", 16), 14, "a browser can keep the space before a custom property")
  assert.equal(captionLine("1rem", 20), 20, "a larger root font makes a taller line")
  assert.equal(captionLine("14px", 16), 14, "a px value is already in px")
  assert.equal(captionLine("", 16), 0)
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a compact tile hides its status line, so its reason leads with the outcome", () => {
  assert.equal(tileText(codex, {compact: true}).reason, "Needs your answer · It asked a question. No change to your design")
  assert.match(tileText(antigravity, {compact: true}).reason, /^Collides with Main · Main changed bell_50_bottom and 9 more/)
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("the Main tile says when Main changed after the comparison started", () => {
  assert.equal(tileText(null).label, "Main · reference")
  assert.equal(tileText(null, {mainLabel: "Main now, changed since this comparison started"}).label,
    "Main now, changed since this comparison started")
  assert.equal(tileText(null).take, null)
  assert.equal(tileText(codex, {seed: true}).status, "Starting from Main")
  const settingUp = {
    label: "Claude",
    source: "main",
    outcome: {label: "Copying the design", reason: "Take opens when it finishes", take: false, tone: "neutral", setup: true},
  }
  assert.equal(tileText(settingUp, {seed: true}).status, "Main · Copying the design")
})

// The canvas backdrop runs from --k-s-bd-top to --k-s-bd-bot behind every tile.
// Each tone the server sends reads at 4.5:1 or better on both, in both themes.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile's reason takes its tone's colour, and every tone reads on the canvas", () => {
  const css = file => readFileSync(new URL(`../css/${file}`, import.meta.url), "utf8")
  const tokens = css("tokens.css"), stage = css("multicam.css")
  const block = selector => tokens.slice(tokens.indexOf(`${selector} {`)).split("\n}")[0]
  const themes = {light: block(":root"), dark: block(':root[data-theme="dark"]')}
  const token = (theme, name) => themes[theme].match(new RegExp(`--k-${name}: (#[0-9a-f]{6});`))[1]
  const luminance = hex => [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16) / 255)
    .map(v => v <= .04045 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4)
    .reduce((sum, v, i) => sum + v * [.2126, .7152, .0722][i], 0)
  const ratio = (a, b) => { const [x, y] = [luminance(a), luminance(b)].sort((p, q) => q - p); return (x + .05) / (y + .05) }

  for (const tone of ["pass", "warn", "fail"]) {
    assert.match(stage, new RegExp(`\\.mc-reason\\[data-tone=${tone}\\] \\{ color: var\\(--k-${tone}-text\\); \\}`))
    for (const theme of ["light", "dark"])
      for (const backdrop of ["s-bd-top", "s-bd-bot"])
        assert.ok(ratio(token(theme, `${tone}-text`), token(theme, backdrop)) >= 4.5, `${tone} on ${backdrop}, ${theme}`)
  }
  assert.equal(tileText({label: "Claude", source: "main", outcome: {label: "Ready", reason: "1 part is ready to take", take: true, tone: "pass"}}).tone, "pass")
})

// On a 390 px phone the cube ran under "Picked · You picked this one" and the
// ornaments under the labels (round f5566767, forward/40 and 42). Each block of a
// tile's words sits on --k-glass, so it reads over any part, worst case black or
// white under the glass. The label's glass is on what it holds.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile's words sit on glass that keeps every tone readable over any part", () => {
  const css = file => readFileSync(new URL(`../css/${file}`, import.meta.url), "utf8")
  const tokens = css("tokens.css"), stage = css("multicam.css")
  assert.match(stage, /^\.mc-status, \.mc-reason, \.mc-label > \* \{ background: var\(--k-glass\);/m)
  const block = selector => tokens.slice(tokens.indexOf(`${selector} {`)).split("\n}")[0]
  const themes = {light: block(":root"), dark: block(':root[data-theme="dark"]')}
  const rgb = hex => [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16))
  const luminance = channels => channels.map(v => v / 255)
    .map(v => v <= .04045 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4)
    .reduce((sum, v, i) => sum + v * [.2126, .7152, .0722][i], 0)
  const ratio = (a, b) => { const [x, y] = [luminance(a), luminance(b)].sort((p, q) => q - p); return (x + .05) / (y + .05) }
  for (const [theme, text] of Object.entries(themes)) {
    const [r, g, b, alpha] = text.match(/--k-glass: rgba\(([\d.]+), ([\d.]+), ([\d.]+), ([\d.]+)\);/).slice(1).map(Number)
    for (const under of [[0, 0, 0], [255, 255, 255]]) {
      const glass = [r, g, b].map((v, i) => v * alpha + under[i] * (1 - alpha))
      for (const tone of ["pass-text", "warn-text", "fail-text", "text-1", "text-2"]) {
        const color = text.match(new RegExp(`--k-${tone}: (#[0-9a-f]{6});`))[1]
        assert.ok(ratio(rgb(color), glass) >= 4.5, `${tone} on glass over ${under}, ${theme}`)
      }
    }
  }
})

// The 390 px phone stage of round f5566767: tiles 85 px tall. A compact tile's
// text starts 4 px in at 13 px a line, its label takes one line, and its reason
// runs beside Focus and Take down to 4 px above the tile's edge. multicam.test.mjs
// checks the line count layoutHUD sets from these.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("the line count takes whole lines only, at most the cap", () => {
  const line = 13, inset = 4
  assert.equal(wholeLines(85 - inset - (inset + line), line), 4)
  assert.equal(wholeLines(25.6, line), 2, "a sub-pixel short still fits the line")
  assert.equal(wholeLines(12, line), 0)
  assert.equal(wholeLines(80, 14, 2), 2, "a full tile keeps its two reason lines")
  assert.equal(wholeLines(-3, line), 0)
})

// A squeezed phone tile has about 61 px for its contender's name. These labels
// are Catalog.label/3's for real pairs a round can hold, two on one backend.
// Each carries the letter the server gives it, here for a round whose every
// proposal has a tile.
const named = (...labels) => shortNames(labels.map((label, i) => ({label, letter: "ABCD"[i]})))

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a squeezed tile names a contender by its backend when no other shares it", () => {
  assert.deepEqual(named("Claude · Opus 5.5 · High", "Codex · GPT-6.1 Sol · Medium", "Antigravity · Gemini 4 Argon · High"),
    ["Claude", "Codex", "Antigravity"])
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a squeezed tile names same-backend contenders by what tells them apart", () => {
  assert.deepEqual(named("Claude · Opus 5.5 · High", "Claude · Sonnet 5.5 · High"), ["Opus 5.5", "Sonnet 5.5"])
  assert.deepEqual(named("Claude · Opus 5.5 · High", "Claude · Sonnet 5 · High"), ["Opus 5.5", "Sonnet 5"])
  assert.deepEqual(named("Claude · Opus 5.5 · High", "Claude · Opus 5.5 · Max"), ["High", "Max"])
  assert.deepEqual(named("Codex · GPT-6.1 Sol · Medium", "Codex · GPT-6.1 Terra · Medium"), ["Sol", "Terra"])
  assert.deepEqual(named("Claude · Opus 5.5 · High", "Claude · Sonnet 5.5 · Low", "Codex · GPT-6.1 Sol · Medium"),
    ["Opus 5.5 · High", "Sonnet 5.5 · Low", "Codex"])
  // Words drop only where every contender on the backend starts with them and
  // each keeps a word after them.
  assert.deepEqual(named("Claude · Opus 5.5 · High", "Claude · Opus 5 · High", "Claude · Sonnet 5.5 · High"),
    ["Opus 5.5", "Opus 5", "Sonnet 5.5"])
  assert.deepEqual(named("Claude · Opus · High", "Claude · Opus 5.5 · High"), ["Opus", "Opus 5.5"])
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a squeezed tile names contenders with identical labels by their round letter", () => {
  assert.deepEqual(named("Claude · Opus 5.5 · High", "Codex · GPT-6.1 Sol · Medium", "Claude · Opus 5.5 · High"),
    ["A", "Codex", "C"])
  // The round's first proposal lost its copy, so it has no tile. The other two
  // keep the letters the Take tray and the agent's briefing give them.
  const twins = [{label: "Claude · Opus 5.5 · High", letter: "B"}, {label: "Claude · Opus 5.5 · High", letter: "C"}]
  assert.deepEqual(shortNames(twins), ["B", "C"])
})

// Client rects as a browser lays a tile out, from its top left in px.
const rect = (left, top, width, height) => ({left, top, width, height, right: left + width, bottom: top + height})

// A 390 px phone's Grid tile at peek is 195 x 229: words to 76 px, Focus and
// Take 114 px wide at the bottom right. The model gets the band between them,
// the full width of the tile. A Lead thumbnail with Talk at medium, 390 x 100
// with its words to 30 px, leaves more room beside the buttons than above them.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile's model draws below its words, above or beside Focus and Take", () => {
  const tile = rect(0, 100, 195, 229), words = [rect(12, 112, 120, 16), rect(12, 128, 160, 48)]
  assert.deepEqual(modelRoom(tile, words, rect(77, 281, 114, 44)), {x: 0, y: 76, w: 195, h: 105})
  const wide = rect(0, 0, 390, 100)
  assert.deepEqual(modelRoom(wide, [rect(4, 4, 200, 26)], rect(286, 52, 100, 44)), {x: 0, y: 30, w: 286, h: 70})
  // The Main tile has no buttons: its model gets everything below its words.
  assert.deepEqual(modelRoom(tile, words, null), {x: 0, y: 76, w: 195, h: 153})
  // A tile with no layout, as under a hidden HUD, has no room to frame.
  assert.equal(modelRoom(rect(0, 0, 0, 0), [], null), null)
})

// @tag spec: "agents.proposals_multicam.tile_outcome"
test("a tile is roomy while its words leave the model a third of it", () => {
  const tile = rect(0, 0, 195, 144)
  assert.equal(roomy({x: 0, y: 76, w: 195, h: 20}, tile), false)
  assert.equal(roomy({x: 0, y: 44, w: 195, h: 52}, tile), true)
  assert.equal(roomy(null, tile), true)
})

// Grid's tiles, or Lead's thumbnails, compare models side by side, so they share
// a scale: the shortest room's height, each centred in its own room. Lead's
// focused tile keeps its own.
// @tag spec: "agents.proposals_multicam.tile_outcome"
test("tiles in one group frame their models at one scale", () => {
  const frames = oneScale([
    {group: "focus", room: {x: 0, y: 76, w: 390, h: 189}},
    {group: "rest", room: {x: 0, y: 44, w: 195, h: 52}},
    {group: "rest", room: {x: 0, y: 60, w: 195, h: 84}},
    {group: "rest", room: null},
  ])
  assert.deepEqual(frames, [{x: 0, y: 76, w: 390, h: 189}, {x: 0, y: 44, w: 195, h: 52}, {x: 0, y: 76, w: 195, h: 52}, null])
  // A room with no height frames the whole tile, and so does its group.
  assert.deepEqual(oneScale([{group: "rest", room: {x: 0, y: 70, w: 195, h: -6}}, {group: "rest", room: {x: 0, y: 30, w: 195, h: 40}}]), [null, null])
})

// @tag spec: "agents.proposals_multicam.tile_live"
test("a running contender shows its letter, LIVE badge, live line, note, thumbnail, and stats", () => {
  const contender = {
    label: "Claude Opus 5.5",
    letter: "A",
    state: "running",
    source: "draft:latch",
    outcome: {label: "Working", reason: "Take opens when it finishes", take: false, tone: "neutral"},
    stats: {parts: 4, changed: 1, checks: {pass: 3, warn: 1, fail: 0}, grams: 11.2},
  }
  const live = {
    line: "Checking the fit",
    since: "2026-12-18T19:32:45Z",
    note: "Widened latch by 1 mm",
    picture: "/files/fork/note.png",
    ended: null,
    stats: {cost_usd: 0.30, since: "2026-12-18T19:32:45Z"},
  }
  const full = tileText(contender, {live})
  assert.equal(full.label, "A · Claude Opus 5.5")
  assert.equal(full.status, "Draft · Checking the fit")
  assert.equal(full.reason, "Widened latch by 1 mm")
  assert.equal(full.picture, "/files/fork/note.png")
  assert.deepEqual(full.badge, {text: "LIVE", tone: "live"})
  assert.equal(full.working, true)
  assert.equal(full.since, "2026-12-18T19:32:45Z")
  assert.equal(full.stats.cost_usd, 0.30)
  assert.equal(full.stats.grams, 11.2)

  // Compact working tile hides status and moves live line into reason.
  const compact = tileText(contender, {compact: true, live})
  assert.equal(compact.reason, "Checking the fit")
  assert.equal(compact.picture, null)

  // Immediate failure before measurement replaces Working with the real error and FAILED badge.
  const failed = tileText(contender, {
    live: {...live, ended: {label: "Could not finish", reason: "Clay refused call_mcp_tool.", tone: "fail"}},
  })
  assert.equal(failed.status, "Draft · Could not finish")
  assert.equal(failed.reason, "Clay refused call_mcp_tool.")
  assert.equal(failed.tone, "fail")
  assert.deepEqual(failed.badge, {text: "FAILED", tone: "fail"})
})

test("clockText, formatDuration, formatCost, and cueCaption format live telemetry", () => {
  const start = Date.parse("2026-12-18T19:30:00Z")
  assert.equal(clockText("2026-12-18T19:30:00Z", start + 99_000), "1:39")
  assert.equal(clockText("2026-12-18T19:30:00Z", start + 3_720_000), "1 h 2 min")
  assert.equal(formatDuration(104), "1:44")
  assert.equal(formatCost(0.3), "$0.30")
  assert.equal(cueCaption({kind: "tool_started", targets: ["lid"], result: {tool: "update_object"}}), "Editing Lid")
  assert.equal(cueCaption({kind: "tool_started", targets: [], result: {tool: "check_fit"}}), "Checking the fit")
  assert.equal(cueCaption({kind: "phase", targets: [], result: {phase: "thinking"}}), "Thinking")
})
