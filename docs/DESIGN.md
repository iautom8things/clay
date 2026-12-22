# Kiln: Clay's design language

This doc describes Kiln, the design language behind Clay's interface, and how
each screen uses it. It is for contributors who change Clay's UI, CSS or
viewer chrome. If you use Clay and want the details of a screen, section 7
works as a tour of how each one behaves.

Kiln is how Clay looks, moves and speaks. This file is the contract for every
screen: the identity, the principles, the tokens, the component library
(`ClayWeb.UI`), and a blueprint for each screen. The tokens live in
`assets/css/tokens.css`; the living catalog is the `/design` page in the app.
When the code and this file disagree, fix one of them in the same change.

Contents:

1. Identity
2. Principles
3. Foundations: color, type, space and layout, shape, elevation and materials,
   icons, motion, touch and input, content and voice
4. The shell: phone, tablet, desktop
5. Component catalogue
6. Patterns
7. Screen blueprints
8. Visual targets
9. Building with Kiln: rules for code
10. Open questions

---

## 1. Identity

**What Clay is.** A calm workbench where you talk to a maker who shows you
what it builds. You describe a thing, or photograph the real one; the model
appears in front of you; you point at it, nudge it, and ask for changes until
it is ready to print.

**What it should feel like.** Quiet, precise and honest about what it is doing.
The model gets the space. Glass tools float around it.

Kiln keeps its components, type and spacing. Signal defines its colors:
studio ink for the canvas and text, tide blue for the person, violet for the
agent and cyan only for live state.

**What we borrow and what we do not.** From Apple (iOS 26): content first,
one glass layer for controls, concentric shapes, sheets with detents, springs,
a real type scale. From Meta (Threads, Instagram creation): near-monochrome
chrome, full-screen creation with tools floating on the media, the composer one
tap away from anywhere. From the best AI chat apps: tool work summarized into
one calm line, small inline cards with at most two actions. We do not copy any
app's chrome literally, and never the dense panel UIs of slicers and CAD tools.

---

## 2. Principles

Each principle is a test a screen passes or fails. Reviews quote them by number.

1. **The model is the hero.** On a phone at rest, the 3D model gets at least
   45% of the screen and is never covered by a panel that is not about it.
   Chrome floats over the canvas; it never frames it.
2. **Talk first, touch second, menus last.** The composer is reachable in one
   tap from any state. Direct manipulation (tap to select, drag a slider, type
   an exact value) handles small precise edits. Menus hold the rare things.
3. **Show the work, not the machinery.** Level 1 never shows a file name, a
   tool name, JSON, a slug, a backend name, a path or a raw log. Evidence (a
   picture, a number) is one tap away; machine output is two taps away.
4. **Every wait is visible, honest and interruptible.** Anything over 400 ms
   shows progress where the person is looking. Anything over 2 s can be
   cancelled or left running. Progress is determinate when we know the stages,
   and never jumps to 90% early.
5. **Calm by default, rich on request.** The first level shows the one thing
   you most likely want. Detail lives behind a disclosure, a taller sheet, or
   More. A badge that is the same on every item is not shown.
6. **Act, then offer undo.** Reversible actions happen at once and raise an
   Undo toast. Only irreversible actions ask first, and never with the browser's
   `confirm()`.
7. **One way to draw each thing.** If a component exists, screens use it. A new
   need becomes a component before it becomes a second copy.

---

## 3. Foundations

The values below are the ones in `assets/css/tokens.css`. Every token is a CSS
custom property prefixed `--k-`, so nothing collides with Tailwind's own
names. `assets/css/theme.css` maps them into Tailwind v4 with
`@theme inline`, which makes utilities such as `bg-surface`, `text-label-2`,
`text-body`, `rounded-card`, `shadow-float` and `ease-sheet`, plus the layout
steps `px-gutter`, `gap-gap`, `size-tap`, `h-control`, `h-control-lg`, `h-row`
and `h-row-2`, and the `glass` and `glass-strong` utilities (3.5). A
`text-<role>` utility sets size, line height, weight and tracking; large
title, title 1 and title 2 also take `font-display`. `assets/css/ui.css` holds
the library's component CSS (`k-*` classes) and the base styles: the canvas
color on `html` and `body`, the text family, and `touch-action:
manipulation` on everything tappable.

Appearance offers System, Light and Dark. The app shell stores the preference
separately from the resolved `data-theme="light|dark"` on `<html>`. System
changes update open panels, viewer colors and browser chrome live. There is
one light token block and one dark block, with no duplicate media-query palette.

Allowance controls use the same ring, bar, notice, card and grouped rows. A quiet
ring beside the composer links to the usage page. Estimates and saved pauses
replace the composer with one primary decision. Read-only accounts retain
viewing and downloads. Units and quantities come from the billing catalog;
fit allowance is separate and dollars stay on the usage page. Quantities show at
most one decimal place. Unmetered local Clay shows no allowance controls; its
usage page is one empty state.
Photo estimates appear in Media before a reference job starts. Focus brings the
decision into view while Keep editing preserves uploads. Payment confirmation
replaces the waiting notice after a verified checkout.

### 3.1 Color

Signal gives each color a role. Older Kiln token names remain as aliases
while components migrate.

| Role / token | Light | Dark |
|---|---|---|
| Page `canvas` | `#f7fbfd` | `#020d1c` |
| Stage `canvas-top` / `canvas-bottom` | `#f9fcfe` / `#dfeaf0` | `#0c1928` / `#020713` |
| `surface` / `surface-2` / `surface-3` | `#ffffff` / `#eff4f8` / `#e3ebf1` | `#071626` / `#0f1f30` / `#1a2a3c` |
| Body `label` / `label-2` | `#111b28` / `#414e5d` | `#edf3f7` / `#b4bfca` |
| Muted information `text-3` | `#596571` | `#93a0ae` |
| Disabled only `text-off` | `#9ea6ae` | `#5b646f` |
| Person `tint` / `accent` | `#0c69ce` | `#51a2f8` |
| `on-tint` | `#ffffff` | `#020d1c` |
| `tint-text` | `#0851a0` | `#73b6fa` |
| `tint-soft` | `#dae9fe` | `#163153` |
| Agent `agent` / `agent-text` | `#834cd4` / `#6537a8` | `#b082f7` / `#c1a0fb` |
| Live `live-mark` / `live-text` | `#0094a2` / `#0b5a68` | `#2cecf5` / `#2cecf5` |
| Pass text / warning text / failure text | `#105e3e` / `#78460f` / `#9c2427` | `#61d19a` / `#fac463` / `#ff847d` |
| Information text | `#1e5870` | `#7dc3de` |
| Meaningful `outline` / `field-border` | `#596571` | `#93a0ae` |
| Default part `role-part` | `#61a6a6` | `#9dc7c7` |
| Fixture / hardware | `#384b56` | `#566975` |
| Context / reference | `#86909b` | `#798898` |
| Stage selection `scene-selection` | `#0a41ad` | `#6baffa` |
| Agent geometry `s-agent` | `#611ba7` | `#b58afb` |

Person selections and actions use tide blue. Agent activity and newly changed
geometry use violet. Live indicators use cyan and a label or motion cue.
A cyan badge must represent a currently live state. Statuses retain their glyphs.
No CSS filter recolors agent pictures. `badge` supports `agent` and `live` tones.

Body text reaches 4.5:1 on glass even over pure black or white behind it.
Light colored text uses darker tones to meet this budget.
The theme check measures all seven colored text roles, the viewer's Ask button,
glass Print styling and badges on their actual backgrounds.
The old `label-3` alias uses `text-2` because existing metadata uses it on glass.
Disabled controls and placeholders use `text-off`.
Meaningful control and selection outlines reach 3:1. Decorative separators may
be quieter. Field borders use the stronger Signal text tone because a
quieter border fails on worst-case glass. The theme viewer check
writes measured contrast data with its desktop/phone light/dark screenshots.

Runtime reads drive chrome, role materials, selection, paint-tool overlays and
camera lights. Stored legacy role defaults keep their existing presentation
mapping. Explicit object colors, real filament swatches and saved facet paint
keep their literal values. Theme changes never write scene.json, paint or export
filament data. Thumbnails use the light Signal role defaults.

Axes use red, green and blue in both themes. Print plates retain their material
texture and use theme tokens for ink, edge, light and shade.

### 3.2 Typography

**Families.** System stacks, no web fonts: zero download, zero layout shift,
and Dynamic Type on iOS for free.

| Token | Stack | Use |
|---|---|---|
| `font-text` | `-apple-system, BlinkMacSystemFont, system-ui, "Segoe UI Variable Text", "Segoe UI", Roboto, "Helvetica Neue", sans-serif` | Everything by default |
| `font-display` | `ui-rounded, "SF Pro Rounded", -apple-system, system-ui, ...` | Large titles, titles 1 and 2, big numbers (stats, the activity percent), the wordmark |
| `font-mono` | `ui-monospace, "SF Mono", "Cascadia Code", Menlo, Consolas, monospace` | Level 3 only: logs, code, tool arguments |

The rounded display face is the deliberate identity choice: on Apple devices
SF Pro Rounded gives titles and numbers the soft, pressed-clay feel Apple uses
in Fitness and Weather. Elsewhere it falls back to the system face, which is
fine.

**Scale.** Named roles, phone sizes first. At 1024 px and wider the scale
steps down one notch, because desktop text sits closer to the eye.

| Role | Phone (px / line) | Desktop | Weight | Use |
|---|---|---|---|---|
| `large-title` | 34 / 41 | 30 / 36 | 700 display | Projects page title, desktop hero |
| `title-1` | 28 / 34 | 24 / 30 | 700 display | Empty states, big stats |
| `title-2` | 22 / 28 | 20 / 26 | 700 display | Sheet titles at the large detent, inspector object name |
| `title-3` | 20 / 25 | 17 / 22 | 600 | Section titles, card titles |
| `headline` | 17 / 22 | 15 / 20 | 600 | Row titles, the project title, question text |
| `body` | 17 / 24 | 15 / 22 | 400 | Chat text, assistant replies, row titles |
| `callout` | 16 / 21 | 14 / 20 | 400 | Buttons |
| `subhead` | 15 / 20 | 13 / 18 | 400 | Row subtitles, chips, segmented labels |
| `footnote` | 13 / 18 | 12 / 16 | 400 | Metadata, section headers, help text |
| `caption` | 12 / 16 | 11 / 14 | 500 | Badges, tool labels |
| `caption-2` | 11 / 13 | 11 / 13 | 600 | The floor: counts, tiny labels |

Rules:
- Nothing below 11 px. No `text-[9px]`, `text-[10px]`, `text-xs` in new code.
- Any text input is at least 16 px (`callout`), or iOS zooms the page on focus.
  Inputs use `body` (17 px) on the phone.
- Every number with a unit uses tabular figures (`tabular-nums`). Big numbers
  use `font-display`.
- Headings at 20 px and up use the negative tracking in the token; body text
  uses the token's tracking; never set `tracking-wider uppercase` section
  headers again. Section headers are `footnote` in `label-2`, sentence case.
- Sizes are in `rem`, so the browser's text size setting scales everything.

### 3.3 Space and layout

**Scale.** A 4 px base. Use Tailwind's spacing steps: 1 (4), 2 (8), 3 (12),
4 (16), 5 (20), 6 (24), 8 (32), 10 (40), 12 (48).

| Token | Phone | Desktop | Use |
|---|---|---|---|
| `gutter` | 16 | 24 | Screen edges, sheet content inset |
| `gap` | 12 | 12 | Between cards in a stack |
| `tap` | 44 | 44 | Minimum hit target, always |
| `control` | 44 | 36 (44 hit area) | Standard button, input and segment height |
| `control-lg` | 52 | 44 | Primary buttons, the composer, the canvas toolbar |
| `row` | 48 | 40 | One-line list row |
| `row-2` | 64 | 56 | List row with a subtitle |

Group with space and fills, not borders. Between groups: 20 to 24 px. Inside a
group: hairlines inset to the text start.

**Size classes and layout.**

| Class | Width | Layout |
|---|---|---|
| compact | under 640 px (phones) | Canvas full bleed, chrome floating, one bottom sheet with detents |
| regular | 640 to 1023 px (small tablets, phone landscape) | Portrait: as compact, sheet max 600 px wide and centered. Landscape: as wide with a 360 px panel |
| wide | 1024 px and up (desktop, iPad landscape) | Canvas full bleed, one inset panel on the trailing edge, 12 px from the window edges, `clamp(360px, 32vw, 440px)` wide |

**Safe areas.** Every floating element pads with `max(edge, env(safe-area-inset-*))`.
The sheet adds `safe-area-inset-bottom` under the composer. The header adds
`safe-area-inset-top`. Keep `viewport-fit=cover`.

### 3.4 Shape

| Token | Radius | Use |
|---|---|---|
| `r-tile` | 10 | Thumbnails in rows, color wells, small media, number fields |
| `r-control` | 14 | Inputs, inset cells, picture options, inner cards |
| `r-card` | 20 | Cards and grouped lists |
| `r-panel` | 26 | The desktop panel, menus, popovers |
| `r-sheet` | 30 | Top corners of bottom sheets |
| `r-capsule` | height / 2 | Buttons, chips, segmented controls, pills, toolbars, the composer |

**Concentric rule.** A shape inside another uses the parent radius minus the
padding between them. A 20 px card with 8 px padding holds 12 px media. The
library computes this where it nests shapes; screens do not invent radii.

Touch-first controls are capsules. Rectangles with small radii are for content
(images, cells), not for things you press.

### 3.5 Elevation and materials

**Two shadow levels.**

| Token | Use |
|---|---|
| `shadow-float` | Glass controls on the canvas, cards on the canvas color, the question card |
| `shadow-overlay` | Sheets, the desktop panel, menus, popovers, toasts |

Dark mode leans on surface lightness; the shadows there are darker but read
less. No other shadows.

**Glass.** One recipe, for the control layer only:

```css
background: var(--k-glass);                 /* Signal glass at 80% (light) / 88% (dark) */
backdrop-filter: var(--k-glass-blur);       /* blur(24px) saturate(180%) */
box-shadow: var(--k-glass-edge), var(--k-shadow-float);
```

`glass-strong` (96%) is for things that carry more text (toasts, the projects
"make" bar, tooltips).

Glass is allowed on: the header controls, the canvas rail and toolbar, the
selection bar, mode bars, the activity pill, menus and popovers, toasts,
tooltips. Glass is never used on: chat messages, cards, list rows, sheets'
content, inputs. Never glass on glass.

Fallbacks: under `prefers-contrast: more` or `prefers-reduced-transparency`
the tokens swap glass for the opaque surface and strengthen separators. The
library does nothing extra.

**Scrim.** Modal sheets dim the canvas with `scrim` (28% light, 45% dark). The
main chat sheet is nonmodal and never dims anything.

### 3.6 Icons

- **One entry point:** `<.glyph name="..." class="size-5" />`
  (`ClayWeb.UI.Glyph`) draws a Heroicon (`hero-*`) or a Kiln glyph (`k-*`);
  `label` makes it a named image, otherwise it is `aria-hidden`.
- **Set:** Heroicons v2 (already in the repo, `hero-*` classes).
  - Outline 24, stroke 1.5: chrome, toolbars, empty states.
  - Solid 20 (`-mini`): inside buttons, rows and status glyphs.
  - Micro 16 (`-micro`): inline with footnote text, chevrons in rows.
- **One family per surface.** No mixing outline and solid in one toolbar.
- **Kiln glyphs.** The viewer needs symbols Heroicons lacks. They are drawn on
  the same 24 grid with the same 1.5 stroke and round caps, so the canvas and
  the app look like one product. The path data is in Appendix A.

| Glyph | Use | Glyph | Use |
|---|---|---|---|
| `k-fit` | Fit to view | `k-move` | Move tool |
| `k-section` | Section cut | `k-rotate` | Rotate tool |
| `k-explode` | Explode | `k-isolate` | Isolate the selection |
| `k-measure` | Measure | `k-clay` | The Clay mark |
| `k-motion` | Motion path | `k-bucket` | Colors (paint by part) |
| `k-carve` | A hole carved into a part | | |

Heroicons cover the rest: Views `cube`, Labels `bookmark`, Wireframe
`cube-transparent`, Reference `photo`, Full screen `arrows-pointing-out` /
`arrows-pointing-in`, Hide `eye-slash`, Ask `sparkles`, Print `printer`, the
menu `ellipsis-horizontal`, back `chevron-left`, add `plus`, send `arrow-up`,
stop `stop` (solid).

- Icons sit in a 44 px target. A symbol carries a text label when the meaning
  is not obvious (Print, Ask about it, toolbar labels on desktop tooltips).
- No emoji and no text glyphs as icons (`⚠`, `↳`, `×`, `▍`).

### 3.7 Motion

Move only what means something: things arriving, leaving, or following a
finger. Springs, implemented as CSS `linear()` curves.

| Token | Spring (response, damping) | Duration | Use |
|---|---|---|---|
| `ease-smooth` | 0.35 s, 1.0 | `dur-base` 300 ms | Popovers, panels, segment switch, toasts in |
| `ease-snappy` | 0.30 s, 0.85 | 300 ms | Press release, toggles, the send/stop morph |
| `ease-sheet` | 0.40 s, 0.86 | `dur-sheet` 420 ms | Sheet detents, drag release, canvas insets |
| `ease-bouncy` | 0.45 s, 0.70 | 530 ms | Rare: the completion check, the changed-object pulse |
| `ease-out` | cubic-bezier(0.2, 0.8, 0.2, 1) | `dur-exit` 200 ms | Exits and fades |

`dur-instant` is 100 ms (press down) and `dur-fast` 150 ms (hover, fades).
Exits are faster than entrances. Animate `transform` and `opacity` only (plus
`filter` for glass fading in).

Behaviors:

| What | How |
|---|---|
| Press | `scale(0.97)` in 100 ms on `:active`, release on `ease-snappy`. Icon buttons also get `fill-2` while pressed. A pending press dims and sweeps after `dur-pending` (120 ms); it blocks another tap until acknowledgement |
| Sheet drag | Follows the finger 1:1. On release, project `y + velocity * 0.2 s` and snap to the nearest detent on `ease-sheet`. Past the lowest detent by 25%, or a flick over 0.6 px/ms, closes a modal sheet. Above the top detent the sheet rubber-bands at 0.3x |
| Menus and popovers | Scale from 0.92 and fade in from their trigger (`transform-origin` at the trigger), `ease-smooth`; exit is a 150 ms fade |
| Segmented switch | The selected capsule slides on `ease-snappy`; the content below cross-fades in 150 ms |
| Toast | Rises 12 px and fades in on `ease-smooth`; leaves with a 200 ms fade |
| Agent working | The activity line's text shimmers (a moving gradient, 2 s loop) and its ring turns once per 1.2 s |
| Render in progress | The previous model stays, desaturated 40%, with a slow light sweep across it. Presence uses at most 30 fps. Its rim becomes still at 10 s, its band at 30 s, then it draws no resting frames. A changed mesh crossfades for 200 ms |
| Real mesh arrival | A new or first-session, loaded and hash-verified STL prints in behind a violet edge for 800 ms. A changed part keeps its outgoing mesh during a 200 ms crossfade. Ghosts and missing bytes never trigger arrival. Reduced motion shows the loaded part still |
| Camera | Fit, view snaps and refits after explode or a new render ease over 400 ms; a double-click, double-tap, two-finger-tap or key zoom over 250 ms and a 15° key turn over 160 ms. Drags, scrolls and pinches move it 1:1 and it stops when they stop, except that on a phone a flicked turn or move coasts for up to 600 ms (7.8, Camera navigation) |

Never animate: every chat message arriving (only the newest assistant turn
fades in, 150 ms), list reorders from the server, tab content beyond a 150 ms
cross-fade.

**Reduced motion.** `tokens.css` turns every spring into a straight 150 ms
change. On top of that: no shimmer (static "Working..."), no pulse (a static
outline for 2 s), camera moves cut instantly and the camera never coasts, a
twist catches up with the fingers at once, the pivot marker hides as the turn
ends with no fade and no stay, sheets change detent with a fade.

### 3.8 Touch and input

- 44 x 44 px minimum hit area for everything you can tap. A visually smaller
  control (a 32 px clear button) keeps a 44 px hit area with an invisible pad.
- `touch-action: manipulation` on buttons; `none` on the canvas and sheet
  grabbers; `pan-y` on horizontal sliders.
- `-webkit-tap-highlight-color: transparent` everywhere, with real `:active`
  states (one passive `touchstart` listener on the document makes iOS fire
  `:active`).
- `user-select: none` on chrome; never on chat text.
- **Haptics.** Only on direct taps (iOS 26.5 rule): a hidden native switch
  under the tap target for toggles, the grabber detent tap, picking a question
  option and Send. Never for job completion.
- **Keyboard (desktop).** `/` focuses the composer, `Esc` closes the topmost
  menu, sheet or mode, `F` fits, `S` section, `X` explode, `M` measure, `L`
  labels, `W` and `E` move and rotate, `⌘K` opens search on the
  projects page. Tooltips show the shortcut in a `kbd` chip.
- **Camera keys (desktop).** Only while the model view has focus. The canvas
  is a Tab stop labelled "Model view", with a tint focus ring when reached by
  keyboard. A press on it focuses it, and so does a scroll over it while
  nothing else holds focus, without a ring. Fit, the Views items and the axis
  gizmo hand focus back to it. So after a click in the chat the arrows scroll
  the chat, and a focused slider, tab list or radio group keeps its arrows.
  The keys: the arrows turn 15° (Shift: a quarter turn at once), `=` and `-`
  zoom 1.25x, `0`, `7` and `Home` show the iso view, `1` to `6` top, bottom,
  front, back, left and right, and `Z` fits the selection (everything when
  nothing is selected). The zoom keys go by the character typed and are read
  before the digits, which go by the key's position. AZERTY's `-` (the 6 key)
  zooms out and its digits pick views; on a German keyboard Shift+0 types `=`
  and zooms in. Colors and Curve split keep Enter, Backspace and Delete while
  the view has focus. The Views menu shows the keys in `kbd` chips.
- **Phone keyboard.** iOS ignores `interactive-widget`, so the shell keeps the
  composer above the keyboard with a `visualViewport` hook (section 4.1).

### 3.9 Content and voice

**Three levels of disclosure.**

| Level | Where | What |
|---|---|---|
| 1 | Visible at rest | One primary action and the current state, in plain words |
| 2 | One tap: a taller detent, a disclosure, More, Details | The full options, the steps of a turn, settings, measurements |
| 3 | Two taps: Show log, Developer details | File names, tool names and arguments, logs, revision ids, the backend |

**Naming rules.**
- Parameters show a humanized name: `trophy_size` becomes "Trophy size",
  `art_h` uses the customizer comment if there is one ("Art height"), else the
  humanized name. The raw name is level 3.
- No file names on cards, headers or the Tune tab. A project is its title; a
  part is its object name.
- Units always: `47.1 × 40.8 × 85.0 mm`, `52 g`, `2 h 26 min`, `3 cm³`. One
  decimal for millimetres under 100, none at or above 100 unless it matters.
- Times are relative when recent ("12 min ago", "Yesterday", "Sep 28").
- Sentence case everywhere. No exclamation marks. No full stop on toasts,
  buttons or single-line labels.
- The agent is Claude in local Clay and Clay when hosted: copy that names it
  takes `ClayWeb.ChatOnly.agent_name/0`. The examples here use local's words.

**Voice.** Short, specific, friendly verbs that say what happens next:
"Rendering the stand", "Checked fit and printability", "Overlaps the plaque
by about 3 cm³", "Taking longer than usual". Errors say what happened, why if
we know, and what you can do: "The model didn't render. Line 42 uses
`plaque_w`, which isn't defined." with "Ask Claude to fix it".

---

## 4. The shell

### 4.1 Phone (compact)

The stage fills the window. Back/title/place float together at the top left;
Print and the menu float at the top right. Talk, Parts and Checks share one
inset conversation column. On desktop it is 400 px wide and inset 12 px.
On phone it is a bottom sheet with peek, medium and large detents.
The grabber reserves 24 px, controls reserve 44 px and inputs use at least 16 px.

`Project.Shell` owns the frame and keyboard insets. `Project.Header` owns the
capsules and place menu. `Project.Stage` keeps job stages, errors, Why and
Dismiss visible outside Talk. Collapse keeps the conversation mounted and
restores focus through the Talk pill. No permanent top, bottom or feed bar frames
the stage. `assets/css/shell.css` owns the geometry.

- **Frame.** `#project` is `position: fixed`, as tall as the visible viewport
  (`var(--k-vvh, 100dvh)`), with `contain: layout`, so every fixed child (the
  sheets, toasts, the connection notice) positions inside what you can see,
  above the keyboard.
- **Canvas.** `#viewer` is full bleed behind everything. The viewer frames the
  model inside the free rectangle the shell reports (4.4): top inset = header
  bottom, bottom inset = the sheet's height. The rail and the selection or mode
  bar are the viewer's own, inside that rectangle.
- **Header.** Back (glass circle), the title (headline) with a one-line status
  under it only when there is something to say, in this order: "Needs your
  answer" (with a tint dot), "Working · 0:12" (ticking in the browser),
  "Rendering", and "Offline, reconnecting" while the socket is down. Then
  **Print** (`#print-button`, a glass capsule with the printer icon and the
  word in tint; `export_open`; only once there is a printed part), **Cut**
  (`#laser-button`, the same capsule with scissors; `laser_open`; only while
  the scene has a laser part) and ⋯ (glass circle, `aria-label="Menu"`). The file name and the backend are gone from the header.
  Below 640 px Print and Cut show only their icon, with the word kept as
  their accessible name, and the title takes the room up to them.
- **The sheet.** One nonmodal `sheet` (`#project-sheet`, `placement: :panel`)
  that never dims the canvas. Three detents:
  - `peek`: grabber, segmented control hidden, one line of the latest message
    or the open question's title, and the composer. About 150 px with the safe
    area. Pending attachments and snapshot notes raise this minimum only enough
    to keep the complete composer visible. The canvas inset follows the sheet.
    Rotating into a wide panel restores the tabs and full conversation. In
    short landscape windows, the lower panel scrolls when pending attachments
    need more room. Picture choices keep their touch targets, and scrolling
    reaches the full composer without discarding the draft.
  - `medium`: 52% of the visual viewport. The default, and where the sheet
    returns after sending, unless a canvas mode or a live comparison holds it
    at `peek`. The model line hides here as at `peek` and shows
    at `large`, where you type (Model and effort stays in the ⋯ menu), and
    History and restore drops its row padding, so the feed keeps a useful
    height.
  - `large`: up to 8 px under the header. Reached by dragging, by tapping the
    grabber (it cycles detents), or automatically when the composer is
    focused.
  - Entering a canvas mode (Section, Measure, Move, Select surface, Explode)
    drops the sheet to `peek`; Done restores the previous detent. The viewer
    announces the mode with `clay:mode` and the shell's hook moves the sheet
    with `k:set-detent` (4.4). Going straight from one mode to another keeps
    it at `peek`.
  - While a live comparison is on the stage the sheet rests at `peek` too,
    so the tiles get the height above it: at 390 x 844, Grid tiles of 229 px
    and a 313 px Lead tile instead of 84 and 101 px at `medium`. A tap on the
    grabber or the peek line still raises it, a send brings it back to
    `peek`, and a canvas mode inside the round leaves it there. When the round
    leaves the stage (a pause, its end or Close) the sheet goes back to the
    detent it had, if it is still at `peek`. The round controls keep their two
    rows, so every control stays in view.
  - At `peek` the segmented control, the suggestions, the transcript and the
    pinned question or error card hide. One line takes their place: the open
    question, "Working on it" while the agent works, or the first line of the
    latest reply (`last_reply`, from `ChatComponents.last_reply/1`). A tap on
    it raises the sheet to `medium`.
- **Sections.** Talk retains `tab=chat`. Parts retains `objects`, `area`,
  `tune` and `media` adapters. Checks uses `tab=checks`, names the selected
  feed and geometry, and separates unknown and stale findings. Parts contains
  Tune, media/references and selected-part Tools. Draft fields remain read only.
  Guide, Print and Paint retain their takeover panels and exit controls.
- **Commands.** Cmd-K or Menu > Commands opens the searchable registry.
  Destinations resolve existing server events with real arguments or the
  viewer's availability-checked actions. The stage cluster contains Point,
  Fit and Section; display, navigation and selected-part tools remain in Commands.
  History and Guide commands enter their named Main context before inspection.
- **Jobs and feedback.** An operation entry in Talk shows its real stage and
  fraction. An active tool uses its own progress instead. Failures keep Why and
  Dismiss in the entry. One failure count opens Talk from any tab, collapsed
  column or tool takeover. Each run has one progress presentation. Every
  clickable paints a press immediately and retains pending feedback while
  awaiting acknowledgement. After eight seconds without progress, Still working offers Retry
  connection, which reads the existing operation and never resubmits it.
  Reconnecting disables server actions, including native viewer controls and
  keyboard/canvas callbacks. Local camera actions remain usable. Only the ordinary composer keeps its
  existing offline queue; an uncertain Send never replays automatically.
- **Hosted.** The same column retains existing runner captions and turn cards.
  Geometry updates at checkpoints. Allowance, authentication, read-only viewing
  and individual STL downloads remain. Local drafts, Compare, pins, recording,
  layout/slicing and model selection remain unavailable.
- **Toasts.** One `toast` (`#toast`, `place="float"`), centered just above
  the sheet's edge (`--k-inset-bottom`), 4 s, or 30 s with Undo. Flash
  messages are toasts too (`#flash-info`, `#flash-error`): an info flash
  leaves after 4 s, an error stays until dismissed, and they stack above the
  toast instead of covering it (5.5).
- **Keyboard.** The frame's colocated `.Viewport` hook listens to
  `visualViewport` `resize` and `scroll`, sets `--k-vvh` (visible height) and
  `--k-kb` (keyboard height) on `<html>`, and scrolls the window back to 0
  when iOS moved it. While `#composer` has focus the sheet goes to `large`;
  on blur it returns to the detent it had (`medium` if it was at `peek`), or
  to `peek` while a canvas mode or a live comparison holds it there.
  Sending on a phone blurs the composer, so the keyboard drops and the sheet
  settles at `medium` with the model in view, or at `peek` as above. While
  the keyboard is up the hook sets `data-keyboard` on `<html>`, which zeroes
  `--k-safe-b`: the home indicator is under the keys, so the composer sits
  right on them. The
  `interactive-widget=resizes-content` meta stays for Android.
- **State in the URL.** The tab, the selected object and the open sheet live in
  the URL (`/p/:slug?tab=objects&sel=stand&sheet=history`). `handle_params`
  applies them (an unknown tab, object or sheet falls back and drops out of
  the URL); after any render whose state differs from the URL, an
  `after_render` hook patches the URL to match with `push_patch(replace:
  true)`, so every way of changing the tab or the selection is covered and
  tab switches don't pile up in the back history. `sheet` takes `history`,
  `plugins`, `add`, `laser` and `export` (older links: it opens Print mode,
  `tab=print`). A reload or a reconnect returns you to where
  you were; the selection reaches the viewer through `viewer:select` after
  mount. Event names do not change.
- **Landscape phone.** Same as wide, with a panel capped at 42% of the viewport. The shell's CSS,
  its `.Viewport` hook, the sheet and the viewer share one test for wide:
  `(min-width: 1024px), (min-width: 640px) and (orientation: landscape)`.

### 4.2 Desktop (wide)

The canvas fills the window under independent floating controls. The glass
conversation column is 400 px wide and inset 12 px. It shares the phone's Talk,
Parts and Checks destinations, while its composer stays at the bottom of Talk.
Collapse replaces the column with a Talk pill and restores its prior focus.

Back/title/place float at the top left. Print and the menu float at the top right
of the free canvas. From a draft, Print names Main explicitly and switches to
that context. Printing straight from a draft is not supported yet. The model and effort
entry stays beside the composer at every viewport size, including during jobs.

The bottom-right glass cluster contains Point, Fit and Section. Commands keeps
Views, navigation, display and selected-part tools available without a permanent
rail. The Views menu opens below the header so it clears the menu and Print.
Job stages and errors sit in the stage, with Why and Dismiss outside Talk.

History, Plugins, Add and Trace retain their modal sheets. Print, Guide, Texture,
Colors and Curve split retain their takeovers. A destination command leaves a
tool takeover safely. The place menu remains available during a takeover.

### 4.3 Projects page

See 7.1. It uses the same canvas color and glass "make" bar; there is no
viewer on it.

### 4.4 The contract between shell and viewer

The shell owns where the sheet, header and rail are. The viewer owns the
camera. They talk through one event and a few CSS properties:

- The shell dispatches `window` event `clay:insets` with
  `{top, right, bottom, left, animate}` in CSS pixels whenever the header, the
  sheet detent, the panel or the keyboard changes, and only when a value
  changed. The viewer reframes so the model stays centered in that rectangle,
  easing on `ease-sheet` when `animate` is true.
- The numbers are measured from the frame (`#project`), which is the visible
  viewport:
  - `top`: the header's bottom edge (about safe area + 52 px on a phone,
    + 56 px on desktop). The draft switcher's second row adds about 44 px.
    The header's ResizeObserver measures it, so the canvas and rail move
    below the whole header.
  - `bottom`: on compact and regular widths, the height the sheet settles at
    for its detent (measured on a hidden twin, so it is the target, not the
    height mid-animation); 0 on wide.
  - `right`: on wide, from the panel's leading edge to the window's right edge
    (panel width + 12 px); 0 otherwise.
  - `left`: 0.
  - `animate` is true for a detent change and false for everything else
    (header size, viewport resize, keyboard, the panel appearing).
- The shell also writes `--k-inset-top`, `--k-inset-right`,
  `--k-inset-bottom` and `--k-inset-left` on `<html>`, so CSS-positioned
  chrome (selection bar, mode bar, toasts, the activity pills) can sit on the
  sheet edge. The viewer reads them once at mount, since the first
  `clay:insets` may fire before it listens.
- The viewer turns the window-edge numbers into distances from its own box
  and keeps them as `--cv-shell-t`, `-r`, `-b` and `-l` on `#viewer`; its
  chrome sits 12 px inside them (the rail under the header, the dock and the
  gizmo on the sheet edge). Until the user turns, moves or zooms the camera,
  an insets change frames the model again; after that it only slides the
  view so what was in the middle stays there, keeping the zoom and the
  magnification. The switch happens on the first camera move the user makes
  (a drag past its slop, a scroll, a pinch, a camera key or a zoom), so a
  bare click or tap leaves the view framed. Once a slide lands the viewer
  checks the Fit chip again (7.8). Under reduced motion the camera cuts
  instead of easing.
- Modes: the viewer dispatches `window` event `clay:mode` with
  `{mode, on}` when a canvas mode starts or ends; `mode` is one of `section`,
  `explode`, `motion`, `move`, `measure`, `surface`. Multicam sends
  `comparison` when a round comes on the stage and when it leaves. On a phone
  the shell keeps the sheet at `peek` while any mode is on and puts back the
  previous detent when the last one ends, by dispatching `k:set-detent` with
  `detail: {detent}` on `#project-sheet` (the current detent is
  `#project-sheet-panel`'s `data-detent`). The sheet answers with a bubbling `k:detent`, and the shell reports the new insets.
- Theme changes: the viewer watches `data-theme` on `<html>` and the
  `prefers-color-scheme` media query, and re-reads `--k-grid`, `--k-scene-selection`,
  `--k-fail`, `--k-canvas-bottom`, `--k-label`, `--k-light-*` and the `--k-role-*` colors
  with `getComputedStyle`. The 3D backdrop is the `.cv-root` CSS gradient
  from `--k-canvas-top` to `--k-canvas-bottom` behind a transparent clear, so
  it follows the theme with no JS.
- LiveView patches `data-*` attributes on the `phx-update="ignore"` hook
  element from the server, so the viewer marks its own state on `#viewer`
  with classes (`cv-compact`, `cv-wide`, `cv-full`, `cv-guide`), never
  `data-*`. `data-rendering` and the scene URLs stay the server's.

---

## 5. Component catalogue

Every component is a Phoenix function component with `attr` and `slot`
declarations and docs, one module per file under
`lib/clay_web/components/ui/`, imported through `use ClayWeb.UI`, which
`ClayWeb.html_helpers/0` pulls into every LiveView and component module.
Behavior lives in colocated hooks. Each component renders on the `/design` page in every state, light and
dark.

**Rules for every component.**
- Components never invent event names. Anything clickable takes the event or
  a `JS` command from the caller (`phx-click`, `on_close`, ...) through
  `attr :rest, :global`. This keeps `Clay.MCP.Parity` honest.
- Components do not use daisyUI classes. Their CSS is `k-*` classes in
  `assets/css/ui.css`; screens do not use those classes directly.
- A dynamic `phx-hook` (one behind an `:if` or an expression) names the
  colocated hook in full, such as `ClayWeb.UI.Field.TextField`; the `.Name`
  shorthand only resolves in a literal attribute.
- Each takes `class` for layout tweaks (margins, width), not for restyling.
- Each has an accessible name: icon-only controls require `label`.

Each "Replaces" line names the older markup the component took over from. A
number in parentheses counts the copies of that markup it replaced.

### 5.1 Actions

Every clickable control answers a press in the browser. `phx-click-loading`
dims and sweeps icon buttons, rows, chips, menu items, segments, toolbar
buttons and the composer controls after `--k-dur-pending` (120 ms). Fast
replies show no pending flash. Buttons keep their spinner. Icon buttons have
the same decorative spinner slot. Durations live in `tokens.css`.

A menu push uses `loading: "#<menu id>-trigger"`, since its item disappears
when the menu closes. The library supplies that target when the caller does
not supply one. A sheet opens with `show_sheet` before its push, and keeps
its skeleton until `assign_async` returns. Tabs, area chips and plate rows
set their ARIA selection in the browser before pushing.

Async actions keep a server loading flag or a running job until completion.
Use `loading={...}` on buttons, icon buttons, rows, chips or menu triggers.
The component renders `data-loading` and `aria-busy`; the result or failure
clears it. Closing a sheet does not cancel the work. Stop shows Stopping
immediately, retains it across tabs and reloads, and clears it on agent idle.

**`button`** (`ClayWeb.UI.Button`)
- Anatomy: capsule, optional leading icon, label, optional trailing icon, a
  spinner that replaces the leading icon while `loading`.
- Variants: `filled` (tint; the one primary), `tinted` (tint-soft), `gray`
  (fill-2; the default secondary), `plain` (text only, tint-text),
  `destructive` (fill-2 with fail text), `glass` (over the canvas).
- Sizes: `lg` 52 (primary actions in sheets, block width), `md` 44, `sm` 34
  visual with a 44 hit area.
- States: rest, pressed (scale 0.97), focus-visible (2 px tint ring, 2 px
  offset), disabled (label-3 text, no fill change), loading
  (`phx-click-loading` shows the spinner and blocks double taps).
- Renders `<.link>` when given `navigate`, `patch` or `href`.
- Do: one filled button per region; verbs ("Download print file").
  Don't: two filled buttons side by side; filled buttons in chat cards.
- Replaces: `btn btn-warning` (28), `btn btn-primary` (5), `btn`, `btn-sm`,
  `btn-ghost border`, `btn-soft`, `btn-outline`, `btn-ghost text-error`.
- API: `variant` (filled, tinted, gray default, plain, destructive, glass),
  `size` (lg, md, sm), `icon`, `trailing_icon`, `loading`, `block`, `tint_text`
  (the glass Print button), `type`, `navigate`/`patch`/`href`, `class`; rest
  includes `disabled`, `form`, `name`, `value`, `popovertarget`, `phx-*`.

**`icon_button`** (`ClayWeb.UI.Button`)
- 44 px circle with one icon. `label` is required (aria-label and tooltip).
- Variants: `plain`, `gray`, `glass`, `filled`, `dark` (the stop button).
- `pressed` for toggles (`aria-pressed`, tint fill).
- Replaces: `btn-square btn-ghost` (23), `cv-icon`.
- API: `icon` and `label` (both required), `variant`, `size` (md, sm),
  `loading`, `pressed` (nil: not a toggle), `tooltip` (default true: `label` as the native
  title), `type`, `navigate`/`patch`/`href`, `class`, rest as `button`.

**`menu`** (`ClayWeb.UI.Menu`)
- A `popover` element anchored to its trigger (CSS anchor positioning with a
  plain absolute fallback). Light dismiss and Esc come from the platform; it
  opens without a server round trip.
- Slots: `:item` with `icon`, `label`, `detail` (trailing label-2), `checked`,
  `destructive`, `section`, `navigate`/`href`/`phx-click`.
- Rows are 48 px (44 on desktop), `r-panel` corners, `glass-strong`.
- Do: group by meaning (Project, Export, Agent, Appearance). Don't: put more
  than 12 rows in a menu, or put the primary action of the screen in one.
- Replaces: the daisyUI `menu` popover in the project header.
- API: `id`, `label` (the trigger's name, default "Menu"), `icon`, `variant`,
  `size` (the trigger's), `placement` (bottom-end default, bottom-start,
  top-end, top-start), `class` (trigger), `menu_class`; slots `trigger` (custom
  trigger content), `header` (a footnote line), `item`, `footer` (a row under
  the items, such as the Appearance `segmented`).
- Deviation: sections are an item attribute, not a `:section` slot (HEEx keeps
  no order between two slots). Each `item` takes `label`, `icon`, `detail`,
  `checked`, `destructive`, `section` (a header shows when it changes from the
  item before), `navigate`/`patch`/`href`, `id`, and any `phx-click`,
  `phx-value-*` or `popovertarget`. A button item also closes the menu; an
  item with `popovertarget` opens that popover instead (New conversation opens
  its `action_sheet`).

**`action_sheet`** (`ClayWeb.UI.Menu`)
- The confirm for irreversible actions: a small modal sheet (phone) or popover
  (desktop) with a one-line title, an optional footnote, one destructive
  button and Cancel.
- Replaces: `data-confirm` / `window.confirm()` for New agent session and
  Start over (scene reset).
- API: `id`, `title`, `message`, `confirm_label`, `cancel_label` ("Cancel"),
  `on_confirm` (event name or `JS`), `class`. It is a `popover`: open it from
  any button with `popovertarget={id}`; the confirm button runs `on_confirm`
  and closes it. The confirm button's id is `<id>-confirm`.

### 5.2 Navigation and containers

**`sheet`** (`ClayWeb.UI.Sheet`)
- Anatomy: grabber (a `button` with `aria-label="Resize sheet"` that cycles
  detents), optional `nav_bar`, a scrolling body with
  `overscroll-behavior: contain`, optional pinned `footer`.
- Attrs: `id`, `modal` (true: scrim, focus trap, `aria-modal`; false: the
  chat sheet), `detents` (`[:peek, :medium, :large]` or a subset; `:fit` sizes
  to content), `detent` (initial), `placement` (`:bottom`, `:center` on
  desktop, `:panel` for the desktop inset panel), `on_close` (event or `JS`).
- Behavior (colocated `.Sheet` hook):
  drag with pointer capture, velocity snap, rubber band, flick to close,
  Esc, backdrop tap, focus to the title on open and back to the trigger on
  close. The detent lives in the client; the server only knows open or
  closed. Patches never reset a sheet mid-drag. It opens with `JS.show` in the
  same binding that pushes the server event, so it moves before the server
  answers, with a skeleton until the content arrives.
- Only one modal sheet at a time. A sheet never opens a sheet; it pushes a
  page inside itself (`nav_bar` with back) or closes first.
- Replaces: the four copies in history, add, export, plugins and the trace
  overlay.
- API: `id`, `show` (the server's open state; default false), `modal` (true),
  `detents` (default `[:large]`), `detent` (initial; the first by default),
  `placement` (`:bottom`, `:center`, `:panel`), `on_close` (event name or `JS`,
  run only when the person closes it), `title` (labels the dialog and, without
  a `header` slot, draws a `nav_bar` with Done), `label` (the name without a
  title), `class`, `body_class`; slots `header`, `footer` (pinned), `skeleton`,
  inner block. `show_sheet(js \\ %JS{}, id)` and `hide_sheet(js \\ %JS{}, id)`
  open and close it in the browser. The panel's id is `<id>-panel`.
- The hook dispatches a bubbling `k:detent` event (`detail: {detent, open}`)
  whenever the detent or the open state changes, for the shell's `clay:insets`.
  Heights: `peek` reads `--k-sheet-peek` (at least 150 px plus the safe area,
  growing to fit pending composer content in the project shell), `large`
  leaves `--k-sheet-top` (safe area plus 12 px) above it; the shell sets both.
  A flick closes a modal sheet only from its lowest detent; from higher up it
  snaps lower.
- Dispatching `k:set-detent` (`detail: {detent}`) on an open sheet's root
  moves it to that detent, if it has it. The shell uses it for the composer
  and the viewer for canvas modes.

**`nav_bar`** (`ClayWeb.UI.Sheet`)
- 52 px bar: `leading` slot (back with label, or Cancel), centered `title`
  (headline), `trailing` slot (Done, ⋯). `large` puts a `title-2` under it.
- Never Cancel, Done and Back together.
- API: `title`, `title_id`, `large`, `class`; slots `leading`, `trailing`. The
  bar is a drag handle for its sheet.

**`segmented`** (`ClayWeb.UI.Segmented`)
- 2 to 6 options in a `fill-2` capsule track; the selected one is a raised
  `surface` capsule that slides.
- Attrs: `options` (list of `{value, label}` with optional `count`, `icon`,
  `id`, `dot`), `value`, `event` or per-option `JS`, `name` (renders radio
  inputs for forms instead of buttons). `role="tablist"` when it switches
  panels.
- States: selected, a count (label-2, tabular), an attention dot (tint, 6 px),
  an error glyph.
- Replaces: the underlined tab bar, the Add sheet mode switch, `cv-seg`,
  Move/Rotate, section axis, texture categories.
- API: `options`, `value`, `label` (required), `event` (the caller's event name
  or `JS`), `param` (the `phx-value-*` key, default `value`; `param="tab"`
  keeps `phx-value-tab`), `name` (radio inputs), `tabs` (tablist), `id`,
  `class`. Option maps take `value`, `label`, `id`, `count`, `icon`, `dot`,
  `error`, `disabled`, `controls`, `click` (a `JS` that replaces `event` for
  that option). Without `tabs` or `name` the options are toggle buttons
  (`aria-pressed`).

**`stepper`** (`ClayWeb.UI.Stepper`)
- Where a multi-step tool is: numbered 22 px dots joined by lines. A done
  step is a check on `tint-soft`, the current step a number on `tint` with
  its label in semibold `label`, a later step a number on `fill-2`. Lines up
  to the current step are tint.
- Compact: under 28rem of width (a phone, the desktop panel) only the current
  step's label shows, so three steps fit a panel header at 390 px; every
  label stays in the accessibility tree.
- It only shows. Going back is the screen's own control (a `nav_bar` back,
  such as "Edit split line"); the stepper takes no events.
- An `<ol>` with `aria-current="step"` on the current item and ", done" for
  screen readers on the done ones.
- Not the number field's − and + (`number_field stepper`).
- API: `id` (required; each step is `<id>-<n>`), `steps` (the labels),
  `current` (1-based; past the last step every step is done), `label` (the
  list's accessible name, "Steps"), `class`.

**`group`** and **`list_row`** (`ClayWeb.UI.List`)
- `group`: an inset grouped container (`r-card`, `surface` on the canvas,
  `surface-2` inside a sheet) with an optional `header` (footnote, label-2)
  and `footer` (help text).
- `list_row`: `leading` slot (icon in a 30 px tile, an `object_dot`, a
  thumbnail), `title`, `subtitle`, `trailing` slot (a value in label-2, a
  switch, a badge, a button), `chevron`, `selected` (tint-soft background),
  `destructive` (fail text), `navigate`/`patch`/`phx-click`. Height `row` or
  `row-2` with a subtitle. Hairlines inset to the title.
- Do: one line of title, one of subtitle. Don't: put two buttons in a row.
- Replaces: object rows, history rows, plugin catalog cards, menu rows in
  sheets, fit pair rows, plate part rows, step rows, upload rows.
- API, `group`: `header`, `footer`, `id`, `class`. It is `surface-2` inside a
  sheet or any element with class `k-on-surface`, `surface` elsewhere.
- API, `list_row`: `title`, `subtitle`, `icon`, `icon_tone` (neutral, tint,
  pass, warn, fail, note), `chevron`, `selected`, `destructive`, `as` (div,
  button, label, summary), `navigate`/`patch`/`href`, `id`, `class`, rest
  (`phx-click`, `popovertarget`, `disabled`, ...); slots `leading`, `trailing`,
  inner block (extra lines under the subtitle). It renders a link with a
  navigation attr, a button with `phx-click` or `popovertarget`, else what `as`
  says, else a div.

**`disclosure`** (`ClayWeb.UI.Disclosure`)
- A `list_row` with a rotating chevron that reveals content beneath it.
  `<details>`/`<summary>` underneath so it works without JS; `open` attr.
- Replaces: Rotation and Motion in the inspector, "Full report", "Parts and
  hardware".
- API: `id`, `title`, `subtitle`, `icon`, `open` (initial only; the person's
  choice survives patches), `class`; slots `trailing`, inner block.

### 5.3 Content

**`card`** (`ClayWeb.UI.Card`)
- Anatomy: optional `media` slot (edge to edge, concentric corners), `title`
  (subhead semibold or headline), `meta` (footnote label-2), body slot, up to
  two `action` slots.
- Variants: `on_canvas` (surface with `shadow-float`) and `inset` (surface-2,
  no shadow; inside sheets and chat).
- Do: at most two actions, no nested scroll, no tabs inside, no card in a
  card. Don't: use a card to frame something that is not one unit you act on.
- Replaces: files card, plugin run card, fit card, printability card, broken
  scene card, trace card, guide status cards, plate card, plugin catalog card.
- API: `variant` (`inset` default, `on_canvas`), `title`, `meta`, `id`,
  `class`; slots `media` (with `class` for its aspect), `trailing` (beside the
  title), inner block, `action` (only the first two render).

**`stat`** (`ClayWeb.UI.Card`)
- A big number (`title-1`, `font-display`, tabular) with a small unit and a
  footnote caption. Used in a row of two to four separated by hairlines.
- Replaces: the Print sheet stat tiles.
- API: `value`, `unit`, `label`, `class`; the inner block replaces value and
  unit ("2 h 26 m"). `stat_group/1` is the row with hairlines.

**`thumbnail`** (`ClayWeb.UI.Thumbnail`)
- A model picture on the studio backdrop (`canvas-top` to `canvas-bottom`),
  `r-card` (or `r-tile` in rows), square or 4:3. Slots for a corner `badge`
  and a determinate `progress` ring (uploads, thumbnails being made).
- Replaces: project card images, history thumbs, plate pictures, template
  pictures.
- API: `src`, `alt`, `size` (card, tile), `aspect` (1:1, 4:3, 3:2, 16:10),
  `fit` (contain keeps the model whole; cover fills, for photos), `progress`
  (0..1), `class`; slots `badge`, inner block (shown without `src`).

**`object_dot`** (`ClayWeb.UI.Chip`)
- The object's color in a 12 px circle (rows) or a 28 px rounded square
  (inspector header, doubles as the color well's face). A 1 px inner ring keeps
  any color visible on any surface, including navy on dark.
- API: `color` (default Signal part color), `role` (with it, a color that is still the
  role's old server default, such as the amber part, shows as the Kiln role
  color, as the viewer draws it), `size` (sm, lg), `label` (decorative without
  it), `class`. Pictures the server draws use the same rule
  (`Clay.Scene.Object.shown_color/1`); the stored color, and so the 3MF's
  filament slots, stay as they are.

**`badge`** (`ClayWeb.UI.Chip`)
- A capsule, `caption-2` semibold, tones `neutral`, `tint`, `pass`, `warn`,
  `fail`, `note`, with an optional solid-20 glyph.
- Only for things that vary: a collision, a stale guide, "Ready to print". A
  badge never repeats on every item: no `MODEL`, no `PART` on every row.
- Replaces: daisyUI `badge` everywhere, role badges, source pills.
- API: `tone`, `icon`, `class`, inner block.

**`chip`** (`ClayWeb.UI.Chip`)
- 36 px capsule, `subhead`, `fill-2`. Variants: `suggestion` (outline),
  `filter` (`selected` turns tint-soft), `attachment` (an image or file glyph,
  a remove button with a 44 px hit area, a progress ring while uploading),
  `picker` (a dot and chevron-up-down; opens a menu).
- Replaces: quick prompts, tune object chips, snapshot chips, settings chips,
  example prompt chips, hardware and tool chips.
- API: `variant` (default, suggestion, filter, attachment, picker), `selected`,
  `icon`, `dot`, `image`, `progress`, `on_remove` (event name or `JS`),
  `remove_label`, `name`/`type`/`value` (a checkbox or radio chip for forms),
  `navigate`/`patch`/`href`, `id`, `class`, rest (`phx-click`, `popovertarget`,
  `disabled`).

**`status`** (`ClayWeb.UI.Status`)
- A 30 px circular glyph on the soft tone (check, triangle, cross, clock,
  info) used as a `list_row` leading item, plus `status_text/1` for inline
  footnote status ("Checked 4 min ago").
- Replaces: fit/printability headlines, guide status dots, `cv-status` kinds.
- API: `status`: `tone` (neutral, tint, pass, warn, fail, note), `glyph`
  (check, triangle, cross, clock, info; from the tone by default), `size` (md
  30 px, sm 20 px), `label`, `class`. `status_text`: `tone`, `glyph`, `class`,
  inner block.

**`notice`** (`ClayWeb.UI.Status`)
- An inline banner inside a sheet or panel: soft tone background, glyph, one
  or two lines, optional single action. For "Showing the last good version",
  "The design changed since this guide was made", "Offline, reconnecting".
- Replaces: `alert`, the render error banner, flash messages for connection.
- API: `tone` (note default, neutral, pass, warn, fail), `title`, `icon`, `id`,
  `class`; slots inner block, `action`. `fail` is `role="alert"`, the rest
  `role="status"`.

**`empty_state`** (`ClayWeb.UI.EmptyState`)
- A 56 px glyph in a `fill-2` circle (or an illustration slot), `title-3`
  title, `subhead` label-2 body (two lines at most), up to three
  `suggestion` chips or one button.
- Replaces: chat empty, Objects empty, Plugins "no run yet", Assemble empty.
- API: `title`, `icon`, `id`, `class`; slots `illustration`, inner block (the
  body), `actions`.

### 5.4 Inputs

**`field`** (`ClayWeb.UI.Field`)
- The row that holds a control: `label` (body), optional `value` slot
  (trailing), `help` (footnote label-2), `error` (footnote fail with a glyph).
  Layouts: `inline` (label and control on one line) and `stacked` (control
  below, for sliders and text).
- Replaces: param rows in Tune, form rows in Add, export and trace.
- API: `label`, `for`, `help`, `error` (a message or a list), `layout`
  (stacked, inline), `id`, `class`; slots `value`, inner block.

**`text_field`** (`ClayWeb.UI.Field`)
- 48 px, `r-control`, `fill-2`, `body` text (17 px phone, never under 16),
  optional leading icon, a clear button when it has text, `search` variant
  (capsule, 40 px). Works with `Phoenix.HTML.FormField`.
- Replaces: core `input`, `input input-sm` (12 px, the iOS zoom bug),
  `textarea-bordered` outside the composer.
- API: `field` or `id`/`name`/`value`, `type`, `label` (required, the
  accessible name), `placeholder`, `icon`, `variant` (default, search),
  `clearable` (true for search; needs `id`), `errors`, `class`, rest
  (`phx-debounce`, `autocomplete`, `maxlength`, ...). Errors from a form field
  show once the input was used.

**`number_field`** (`ClayWeb.UI.Field`)
- A value you can type: `inputmode="decimal"`, right-aligned tabular number,
  `unit` suffix in label-2, `r-tile`, `fill-2`; focused it turns `surface`
  with a 2 px tint ring. Optional `stepper` (− and + as 40 px halves of a
  capsule) and `step`, `min`, `max`. Enter or blur commits.
- Replaces: inspector position fields, Add sheet sizes, rescale mm, the
  read-only slider value in Tune.
- API: `field` or `id`/`name`/`value`, `unit`, `label` (required), `step`
  ("any"), `min`, `max`, `stepper`, `errors`, `class`, rest (`phx-blur`,
  `readonly`, ...). Enter and the stepper need `id`; the hook's element is
  `<id>-wrap`.

**`slider`** (`ClayWeb.UI.Slider`)
- The `.Range` hook, packaged: a 44 px track that takes the finger (tap to set,
  sideways drag, vertical swipe still scrolls), a 6 px bar, a tint fill to the
  value, a 28 px white thumb. Optional `ticks` (detents a drag snaps to), a
  `start` mark (where the value was when the tab opened), and an `editable`
  `number_field` bound to it.
- For a tool's settings (Curve split's Height, Taper angle, Area): a reset
  button beside the label (`hero-arrow-path-mini`, label 2), a `display`
  readout in the caller's words ("18%" for Area's stop 3, also the input's
  `aria-valuetext`), and `blocked` ranges hatched on the bar in `label-3`.
  While the value sits in a blocked range, its reason shows under the track
  in `warn-text` with a triangle ("Walls under 1.2 mm"); the line keeps its
  place, so nothing below moves mid-drag. A range's edges are allowed values,
  except at the slider's own ends: `%{from: 4.5, to: 6}` blocks stops 5 and 6.
- Replaces: `.clay-range`, the texture panel's sliders. The viewer's scrubbers
  are the same `k-range` input (class `k-range cv-range`), driven natively, with
  detent marks in `--k-range-ticks`.
- API: `id`, `field` or `name`/`value`, `min`, `max`, `step`, `label`
  (required, shown above the track), `hide_label`, `help`, `unit`, `start`,
  `ticks` (snap within 2%), `editable`, `display` (replaces the number; not
  with `editable`), `reset` (an event name or `JS`, sent with
  `phx-value-name` set to the slider's name; the button is `<id>-reset`),
  `blocked` (`[%{from, to, reason}]`, atom or string keys), `debounce`
  ("150"), `class`, rest on the range input. The range input's id is
  `<id>-input`; the hook is on `id`, so `id="param-NAME"` keeps the Tune test
  ids.

**`switch`** (`ClayWeb.UI.Switch`)
- 51 x 31, on = `pass` green (Apple convention; the tint stays for selection).
  A real `<input type="checkbox" switch>` underneath, so iOS gives the haptic.
  Keeps the hidden-input pattern for false values in forms.
- Replaces: `toggle toggle-warning`, `checkbox checkbox-sm` for on/off
  settings.
- API: `field` or `id`/`name`, `checked`, `value` ("true"), `unchecked_value`
  ("false"), `label` (required), `class`, rest (`disabled`, `form`).

**`picker`** (`ClayWeb.UI.Field`)
- A styled native `<select>`: it looks like a `list_row` trailing value with
  chevron-up-down, and opens the platform's own menu (pleasant on iOS, keyboard
  friendly on desktop). Keeps `phx-change` as is.
- Replaces: `select`, `select-sm` (role, pinned to, anchor, axis, options).
- API: `field` or `id`/`name`/`value`, `options` (as `options_for_select/2`),
  `prompt`, `label` (required), `variant` (row, filled), `block`, `errors`,
  `class`, rest.

**`color_well`** (`ClayWeb.UI.Field`)
- An `object_dot` face that opens a popover of the scene palette swatches plus
  "Custom" (the native color input).
- Replaces: the inspector color input.
- API: `id` (required), `name`, `value`, `palette` (defaults to
  `ClayWeb.UI.Field.palette/0`), `label`, `class`, rest on the color input.
  Picking fires `input` and `change` on the color input, so the form's
  `phx-change` sees it.

**`filament_page`** (`ClayWeb.FilamentComponents`, a domain page built from
the library)
- The filament picker a tool pushes inside its sheet (Colors, 7.7), laid
  out as a compact colour popover. A `nav_bar` with "Colors" back and "Choose a color",
  then the current colour: a 56 px `r-tile` swatch, the hex in a
  `text_field` and the name under it ("PLA Basic Beige", or "Custom color").
  "Suggested filaments" are `filter` chips of the three nearest catalog
  colours (`Clay.Filaments.nearest/2`). A tablist `segmented` switches
  **Filament** | **Custom**.
- Filament: a search field (line, name or hex, every word must match), "Used
  in this project", then one swatch grid per line from
  `Clay.Filaments.lines/0` (PLA Basic, PLA Matte, PETG HF, ABS), 6 across on
  a phone and 8 on a desktop. Swatches are `r-tile` squares with a hairline
  inner ring; the picked one has a tint ring and its name beside the line's
  title, since a phone shows no tooltips. "No filaments match" when nothing
  does.
- Custom: a `group` with a `color_well` and the part's own material, then
  "Use this color" (`button filled lg`) and "Used in this project".
- The caller keeps the state and names the events, so it works for any tool
  that picks a filament.
- API: `id` (required), `current` (`%{"color", "material", "name"}`),
  `material` (the part's own, for Custom), `tab` ("filament", "custom"),
  `query`, `used` and `suggested` (lists of `%{"color", "material", "name"}`;
  `suggested` defaults to the three nearest), `back`, `pick` (sent with
  `phx-value-color`, `phx-value-material`, `phx-value-name`), `tab_event`
  (`phx-value-tab`), `search` (form field `q`), `hex` (form field `hex`), each
  an event name or `JS`; `class`. Ids: `<id>-back`, `<id>-hex`,
  `<id>-tab-filament`, `<id>-tab-custom`, `<id>-search`,
  `<id>-swatch-<material>-<hex>`, `<id>-used-…`, `<id>-suggested-…`,
  `<id>-well`, `<id>-use`, `<id>-empty`.

**`segmented`** with `name` is the form version (see 5.2).

### 5.5 Feedback and progress

`activity_line` accepts a `:tray` slot for working pictures that stay visible below the steps disclosure. The drafting area uses a tile row while a turn runs and a counts row when it ends. Both appear in `/design`. Below 1024 px, picture tiles are 128 px wide with 64 px pictures. On desktop they are 112 px wide with 56 px pictures. Both sizes follow the `row-2` token.

**`progress`** (`ClayWeb.UI.Progress`)
- `ring`: 14, 18 or 28 px; determinate when given `value` (0..1), otherwise a
  quarter arc that turns. `bar`: 4 px, `r-capsule`.
- `skeleton`: rounded blocks in `surface-3` for content that is loading; no
  shimmer under reduced motion.
- Never a spinner over the model, never a spinner that becomes a bar.
- Replaces: `loading-spinner`, `loading-dots`, `progress progress-warning`, the
  spinning arrow on project cards.
- API: `ring`: `value` (0..1 or nil), `size` (sm, md, lg), `tone` (tint,
  current, label), `label`, `class`. `bar`: `value`, `label`, `class`.
  `skeleton`: `shape` (line, block, circle), `lines`, `class`.

**`activity_pill`** (`ClayWeb.UI.Activity`)
- The one place long jobs show: render, plugin run, slicing and export,
  reconstruction, fit and mechanics checks, guide drawing. Glass capsule at the
  top center of the canvas: ring (determinate when the job reports a
  fraction), a verb phrase ("Slicing for the A1 mini"), a trailing time or
  percent, and Cancel when the job can be cancelled.
- Several jobs: the shell stacks one pill per job, newest first (two at once
  is rare, and each keeps its own Cancel). `more` ("+2") remains for a screen
  that wants a single pill.
- Done: the ring becomes a check for 1.2 s and the pill collapses. Failed: the
  pill turns fail-tinted with "Failed · Why?" and stays until dismissed; "Why?"
  opens the error card in chat or the job's sheet.
- Honest pace: stages map to measured weights; when a stage runs twice its
  usual time the copy becomes "Taking longer than usual".
- `role="status"`; the ring is a `role="progressbar"` with `aria-valuenow`.
- Replaces: the job banners above the tabs, the header render spinner.
- Warn: a standing state, not a job: warn-tinted with a triangle ("Showing
  the last good version").
- API: `id`, `label`, `state` (working, done, warn, failed), `value`, `meta`, `since`
  (unix ms or ISO 8601; the meta ticks elapsed time; needs `id`), `more` (the
  "+2"), `class`, rest; slot `action`. The expanding job list is the shell's to
  build from it.

**`activity_line`** (`ClayWeb.UI.Activity`)
- One per agent turn in the chat (6.2). Working: a tint ring, the current
  step as a verb phrase with the shimmer, elapsed time ticking in the client.
  Done: a check and "Worked for 41 s · checked fit and printability". Tap to
  expand the steps (each a row: status glyph, phrase, duration); a "Show log"
  link at the end opens level 3 (tool names and arguments in mono). A
  `detail` line under the label, in footnote `label-3`, says what is
  happening this second, with its own ticking time.
- Replaces: one monospace tool row per call, the "working" dots line.
- API: `id`, `state`, `label`, `meta`, `since`, `detail`, `detail_since`,
  `open` (initial), `class`, rest; slots `step` (`label`, `state`: done, now, pending, failed; `meta`) and
  inner block (after the steps: Show log). Without steps or inner block it is a
  plain line.

**`toast`** (`ClayWeb.UI.Toast`)
- One shell toast at a time. A `glass-strong` capsule: glyph, one line,
  optional single action (Undo, View), a close button on desktop. Phone:
  centered just above the sheet edge, where the thumb is. Desktop: bottom
  center of the canvas, above the toolbar. Auto-dismiss after 4 s, 30 s when it offers Undo,
  paused while touched; swipe down to dismiss. `aria-live="polite"`.
- Flash messages follow one rule with it. An info flash leaves after 4 s,
  like a toast. An error flash stays until dismissed, so an error a background
  job raised is still there to read. Floating toasts never cover each other:
  the shell's toast sits nearest the bottom edge, an error flash above it and
  an info flash above both, 8 px apart, and the rest drop down as one leaves.
  A new toast replaces an info flash, never an error.
- Keeps `id="toast"` and `data-place`.
- Replaces: `HistoryComponents.toast`, the Phoenix flash group in the project.
- API: `id` ("toast"), `place` (float, viewer, inline), `icon`, `busy`,
  `on_close` (event name or `JS`; draws the close button and runs on swipe
  down), `close_label`, `expire` (ms; the browser runs `on_close` that long
  after the text last changed, for a toast no server times, such as an info
  flash), `class`; slots inner block, `action`. Timing stays with
  the screen that shows it. `float` sits on `--k-inset-bottom` when the shell
  sets it, and over a project's canvas the hook lifts it 8 px above the
  viewer's dock (mode bars, the selection bar, the desktop toolbar), so it
  never covers them. While a modal sheet is open it sits at the bottom of the
  screen instead (`shell.css`), unless the sheet ends above the toast's spot,
  as a dialog does on a wide screen; then it stays there, beside Talk.

### 5.6 Canvas chrome (HEEx parts; the viewer draws the rest)

**Draft switcher** (`ClayWeb.Project.Areas.switcher/1`)
- A second header row, `.shell-areas`, with horizontally scrolling filter
  chips: Main, then open drafts in opening order. Chips keep their 36 px
  height and full hit area on phone and desktop.
- `selected` marks the view; a violet `dot` marks where the agent is working.
  Its accessible label names the draft and says the agent is working there.
  The row is absent with no open drafts or in a canvas mode.
- API: `areas` (`[%{id:, name:}]`), `area` (nil for Main, or `%{id:}`),
  `area_agent` (nil or an id), `id` (default `area-switcher`). Chips send
  `area_pick` with `area: "main"` or the draft id.
- This new row flips what the canvas shows. `/design` uses one switcher to
  show Main, a draft, the agent's dot and an empty draft without repeated ids.

**`glass_bar`** (`ClayWeb.UI.Toolbar`)
- A glass capsule container for canvas controls, horizontal or vertical
  (`axis`), with `tool_button` children and `separator`.
- **`tool_button`**: 44 px, icon, `label` (tooltip on desktop; shown under the
  icon only in the More popover), `pressed`, `shortcut` (shown in the tooltip).
  Pressed mode tools are a filled tint capsule.
- The viewer's JS builds the same markup with the same classes (`cv-*` names
  are kept, restyled from tokens), so HEEx and JS chrome look identical. The
  Guide mode step player is HEEx and uses this component.
- API, `glass_bar`: `label` (required), `axis`, `id`, `class`. `tool_button`:
  `icon`, `label`, `shortcut`, `pressed`, `show_label`, `id`, `class`, rest.
  `tool_separator/1` draws the separator.

**`kbd`** (`ClayWeb.UI.Toolbar`)
- A small `fill-2` key cap in `caption-2`, for tooltips and menu hints.
- API: `class`, inner block.

### 5.7 Chat components (built by the chat owner from the primitives)

These are domain components built from the library. They live beside the
chat (`lib/clay_web/live/chat_components.ex` and `lib/clay_web/live/chat/`),
the Chat segment is `ClayWeb.Project.ChatPanel`
(`lib/clay_web/live/project/chat_panel.ex`), their CSS is
`assets/css/chat.css` with `kc-*` class names (daisyUI owns `chat-*`), and
`/design` draws every state in its Chat section.

- **Messages** (`ChatComponents.entry/1`): `user` is a tint-soft bubble, 20 px
  corners with a 6 px tail corner, trailing, max 82%, `body` size; photos sent
  with it are 76 px tiles that open the picture sheet; lines written for the
  agent (a view snapshot, an attached file) become one footnote, "Sent with a
  view of the Stand". `assistant` is plain prose at `body`, full width,
  `text-wrap: pretty`, markdown styles from `chat.css`. `note` (Clay to the
  agent) is a `notice`; `status` is a centered footnote, a `fail` notice
  when it is an error. `image` (the agent's looks) is full width with
  `r-control` corners; a tap opens the picture sheet (pinch, trackpad pinch
  or double tap to zoom) and the caption sits behind "About this picture".
- **Turn** (`ClayWeb.Chat.Turn`): one `activity_line` per run of tool calls,
  as 6.2 describes.
- **Question** (`ClayWeb.Chat.Question`): `open_question/1` is a `surface`
  card with `shadow-float`, pinned between the transcript and the composer
  (max 48% of the screen, scrolling inside past that). Headline question;
  picture options in a wrapping row (up to 150 px wide, 3:2 pictures,
  `r-control`, label and a two-line detail under each, a glass button to see
  the picture larger); text options as `list_row`s. A tap rings the option in
  tint with a check at once and sends it (`answer`). A new question glows once.
  `answered/1` in the transcript is a compact capsule, "You chose One plaque"
  with the picked picture as a 28 px thumbnail; it stands in for your reply,
  so that bubble is not drawn. An answer in your own words shows the question
  and your bubble follows; a replaced question reads "Asked again". A tap
  lists the question and every option, the picked one checked.
- **Result cards** (`ClayWeb.Chat.Cards`, each a `card` with at most two
  actions): `files_card` ("Print files ready", the plate strip, "3 plates ·
  2 h 26 min · 52 g PLA", Download and Open Print, or Step by step for the
  guide); `plugin_card` (a verb headline, "Textured the Knob", before and after
  when the version before has a thumbnail, the plugin's summary, warnings as
  `warn` notices, Settings in words under a disclosure, Undo and Details; a
  failed run is a `fail` notice); `revision_card` (the version the turn saved,
  "Saved as version 14" with its thumbnail (a cube glyph holds the tile until
  the render draws it, so the card never shifts), Show opens History on it, Undo
  only on the newest, which hosted says "To undo, ask Clay in the chat."
  instead); `template_card` (the template router's offer before
  the first agent turn, "A template can make this", the template's picture
  leading like a version card, "Gridfinity bin · no AI turn needed" and its
  description; Use the template opens Add on it, Ask Claude instead sends the
  request to the agent and goes once anything is said after the offer; the
  starter suggestions hide while it is open); `render_error` (6.5).
- **Composer** (`ClayWeb.Chat.Composer`): `+` in a 44 px `fill-2` circle on
  the leading side (photos, video, a scan; a pasted image joins too); a
  capsule `fill-2` field at `body` size that grows to five lines; the send
  button (a 36 px tint circle with `arrow-up`, `fill` with `label-3` while
  empty) inside the trailing edge. While the agent works the trailing button
  is Stop (a `label` circle with a solid square); typing shows Send beside it
  and the footnote "Sends when the agent finishes this step". Enter sends on a
  hardware keyboard. Attachments and view snapshots are `attachment` chips
  above the field, with a ring while uploading; the snapshot explanation is
  one footnote. Placeholders: "Describe what you want to make" (no model),
  "Ask for a change", "Ask for another change" (working), "What should change
  here?" (a view attached), "Or type your own answer" (a question is open).
  The server keeps the field's text as you type (`validate_media`) and the
  field clears when the server pushes `composer:sent`, so a Send while a file
  is still uploading waits for it and goes with the text. A request sent from
  the make bar with files (7.1) arrives as a handoff: the project holds its
  text (`Clay.Projects.hold_request/3`), so the field shows it from the first
  render. The hook adds the files (`send_when_attached` gives the server the
  text and the file count) and submits when the server pushes `composer:send`
  once they are all up. The send claims the held text, so one page sends it
  once. Taking a file off leaves the sending to the user. A `warn` notice above
  the field (`#held-notice`) says what holds the message up. After 20 s with no
  upload progress: "rail.png not uploaded yet", Try again and Send without it;
  it goes away, and the message still sends, if the upload moves again. After a
  reload, when the files are gone: "rail.png didn't arrive" and Send without
  it. A message that had no files and couldn't be sent: "Couldn't confirm your
  message went out".
The dock can shrink at the phone sheet's medium detent. The question scrolls within the remaining height while the composer and suggestions keep their height, so every choice and the custom-answer field stay reachable. Open Round details on a phone shrink to what the dock leaves and scroll, with their summary always showing; the feed takes any room beyond that.
The feed fades a full line at its top and bottom edges, over padding of the same height, so a line or card cut by a scroll edge fades out and content at rest loses nothing.

- **Suggestions** (`Composer.suggestions_for/1`): up to three `suggestion`
  chips above the composer, from the project's state: Describe it, Photograph
  it, Start from a template for an empty project (wrapped and centered under
  the empty state); Model it from my photos when there are photos; Model and
  Compare to the reference with a reference; Texture a part, Make it
  printable, Explain the settings once there is a model. Hidden while you type,
  while the agent works and while a question is open. In the sheet the row
  shows only chips that fit whole; a chip that does not fit waits for a wider
  panel rather than showing cut.

---

## 6. Patterns

### 6.1 Long jobs

Every job reports through `Clay.Jobs` and shows in the `activity_pill`. The
pill never blocks: you can keep chatting, orbiting and editing. The canvas
keeps the previous model visible and marks it stale (desaturated, light sweep)
while a render runs. A toast on completion only when you are not looking at the
result (another tab, the sheet at `large`, the page hidden).

### 6.2 The agent's turn

1. Send: your message appears at once, the composer clears, and an
   `activity_line` reads "Thinking" with the time ticking from the moment you
   sent, before the agent has even started. No silent 16 seconds.
2. Each tool call updates the same line in place with a human phrase. A run
   of consecutive calls is one turn (one stream item, `chat-activity-<first
   call>`), built the same way from the log on mount
   (`ChatComponents.arrange/2`) and live from `{:chat, entry}`; whatever the
   agent says next ends it. The map from tool to phrase is
   `ClayWeb.Chat.Turn.phrase/2`; object ids read as the scene's names:

   | Tool | Working | Done |
   |---|---|---|
   | `render` | Rendering the {object or model} | Rendered the ... |
   | `look`, `show_user` | Looking at it (from {n} angles, at a cross-section) | Looked at it |
   | `draw_sheet` | Drawing it up | Drew it up |
   | `check_fit` | Checking how the parts fit | Checked how the parts fit |
   | `printability` | Checking the {object} prints as it is | Checked the {object} prints |
   | `check_assembly` | Checking how it holds together | Checked how it holds together |
   | `variants` | Drawing {n} options | Drew {n} options |
   | `set_params` | Setting {param} to {value} / Changing {a} and {b} | Set ... / Changed ... |
   | `update_object` | Changing the {object} | Changed the {object} |
   | `add_object`, `new_part`, `remove_object` | Adding / Removing the {object} | Added / Removed ... |
   | `pin`, `joint`, `set_motion` | Connecting the parts | Connected the parts |
   | `plugin_run` | Running a plugin | Ran a plugin |
   | `export_print` | Slicing the print files | Sliced the print files |
   | `Edit`, `Write` | Editing the model | Edited the model |
   | `Read`, `Grep`, `scene`, `project_status` | Looking through the files / Reading the project | Looked ... / Read ... |
   | `Bash` | Running a check | Ran a check |
   | `ask_user` | (not shown; the question card appears) | |
   | `post_note` | A note in the drafting area, never a step | |

3. Narration (`Clay.Agent.Narrator`). A small fast model beside the agent
   (Claude Haiku with Claude, GPT luna with Codex) reads the request and what
   the agent does, and writes one plain line at a time: "Sketching a 60 mm
   flexi bat with printed-in-place hinge pins", then "Comparing hinge options
   for the wing joints". The first comes seconds after you send, from the
   request alone; then one every 8 seconds or more while there is something
   new: a tool call, its result, a file as it is written. The newest line is
   the turn's label, up to two lines, sliding in as it changes; the steps list
   them all. No line names a tool, a file or code. A turn without narration
   (hosted, or a narration that failed) reads the tool phrases as before.
4. Under the label, a quieter line says what is happening this second, from
   the CLI's own stream (`Clay.Agent.Activity`): "Thinking it through · 32k tokens · 1:12",
   "Writing the model · 214 lines", "Rendering the bat · 0:08", "Waiting on
   the model", "The model is busy, trying again (2 of 10)". A long think or a
   long file keeps its timer. Thinking also shows the token count the CLI reports. After 90 seconds
   in thinking, the head becomes "Working out the design" and a line below says: "Big designs can take
   several minutes to think through. Stop starts the thinking over." The timer schedules this change
   even without another CLI frame. Live detail isn't saved and drops when it only repeats the label.
5. Pictures. Every picture a Clay tool takes shows under the line as a tile,
   the moment it is taken, newest first. Checks show their result as a badge.
   A tap opens the drafting area with the picture large and the turn’s other
   pictures below. Tap again to pinch in. Local turns only.
6. Notes. The agent posts what it measured, decided, assumed or found wrong, one line each, into the same strip. Each note shows its kind's glyph and at most two lines of text. The sheet shows the full text and optional picture. They are tool calls, so the reply stays two sentences.
7. The header status reads "Working · 0:12". The canvas pulses the objects the
   turn changed when their new render arrives.
8. Done: the line reads "Worked for 41 s · edited the model and checked how
   the parts fit" (the two most telling tool steps). A tap lists the steps,
   each with its glyph and duration: the narration, or without it the tool
   phrases (repeated calls merge); Show log under them lists the raw calls,
   tool names and arguments in mono (level 3). When the agent goes idle, the
   version it saved shows as a result card at the end of the turn, an open
   question pins above the composer, and Stop goes back to Send. Under the
   line, one row counts the working material, such as “12 pictures, 3 notes”.
   A tap opens the same sheet.
9. Stopped: when Clay ends a turn (the agent went quiet for 5 minutes, or the
   turn reached its limit), the chat says so in a fail notice and Continue
   leads the suggestions above the composer. It sends "Continue where you
   left off.", which resumes the same conversation.

Talking back. In the drafting area you can comment on any picture or note. It reaches the agent inside its current run, in the result of its next Clay tool call. The row under the line says "The agent reads this at its next step", then "The agent has it". One that no tool call took goes out as your next message. Stop is still the only way to end the turn.

Draw first. A new design starts with a dimensioned sheet: plan and side views at the same mm scale, with the sweep of anything that moves. It needs no OpenSCAD render. Once drawn, it lands in the strip captioned "Drew it up", and the agent reads the same picture. A tap opens the drafting area's large view with the dimensions and sweep; tapping the picture opens the existing picture viewer for pinch zoom. The completed turn folds it into the picture count, and opening that row brings the sheet back. Tweaks skip the sheet, and drawing introduces no approval step. The `/design` example shows the activity phrases without a sample sheet picture.

Drafts. The local agent builds and changes designs in separate drafts, then copies named objects into the main design. The person's own edits apply to main directly. If work remains in a draft when the turn ends, the chat says `Not in your design yet:` and names the leftover objects with their drafts. Separate drafts carry a letter on each tile and a scrolling legend below the strip. A letter fits where a name cannot. The first eight drafts keep their letters for the turn; later tiles name their draft in their accessible label. The completed row counts drafts, pictures and notes. A completed copy names removed objects in its activity, such as "removed the starter box". Joint removals and omitted joints use their endpoint names. Landing omissions stay in that copy's activity row even when the turn has narration. Partial pulls do not add red chat rows. A tile opens that draft's pictures and notes across turns. The completed row and overflow button open all of this turn's material. The sheet's scrolling filter chips show All and each draft's letter and name. Discarding a draft keeps its chat material and chip. Without a draft, no chip, legend or filter appears.

During a turn your view follows the agent from draft to draft, and
comes back to Main when it copies. Flip by hand and it stays where you put
it until the turn ends. A draft is read-only, and turning, sections and
measuring all work. The switcher appears when the first draft opens.


A parameterized set stays together in one wider tile, with up to three previews and its option count. The sheet labels every option with its values and lets each picture enlarge. Its pictures are at most 42% of the viewport height, so the label remains close to the picture. A failed option keeps its label and reason. Comments name the draft in the form and their chat row. The `/design` examples show two drafts, a set of three options, partial failures and the completed count.

### 6.3 Undo instead of confirm

Delete, duplicate, restore, plugin runs, parameter resets: act at once, then
an Undo toast for 30 s. Every such action takes a history checkpoint first so
Undo is a restore. Irreversible things (New agent session, Start over) use the
`action_sheet`.

### 6.4 Selection and modes

- A draft is a read-only viewing state. Texture, Colors, Curve split,
  Assemble and Print cannot enter it, and their canvas modes prevent a
  flip. Selection highlights stay in the viewer; Main's selection stays
  unchanged. Chat and comments keep working.
- Tapping an object (canvas, list, tag) selects it everywhere: tint outline in
  the canvas, tint-soft row in Objects, the selection bar
  (`● Stand ×` and **Ask about it**) above the sheet edge, and the rail swaps to
  the selection's tools (Move, Rotate, Hide, Isolate, More).
- **Ask about it** opens Chat with an attachment chip for the current view and
  the selection, and the composer focused.
- A mode (Section, Measure, Move, Explode, Motion, Select surface) shows a
  glass **mode bar** in the selection bar's place: the mode's controls and a
  Done button. The sheet drops to `peek`. One mode at a time; Esc or Done
  exits. Guide mode and Print mode are bigger: they take the sheet's place
  with their own panel (7.10, 7.13).
- A tool mode (Colors) is a mode with a panel: its mode bar on the canvas
  holds the tools that act on the model, and its panel (7.7) replaces the
  sheet's tabs with the choices and Apply. The sheet drops to `peek` while
  it paints, where the panel shows its title bar, Apply and the palette, so a
  colour is one tap away and the canvas keeps at least 70% of the screen.
  Esc closes the mode and the panel together; what was painted stays for the
  session until Apply.

### 6.5 Errors

- In the thread: a `result_card` of the error kind. Plain headline, the first
  useful line of the log in words, Ask Claude to fix it, Details (the log in a
  sheet, mono). Never the raw log on the canvas.
- On the canvas: the last good model stays, with a `warn` pill "Showing the
  last good version".
- Connection: "Offline, reconnecting" while the socket is down. On the
  project page it is the header's status line; elsewhere a warn `notice`
  (`#connection`, from `Layouts.flash_group/1`) floats under the top edge. The
  composer stays usable. Send while disconnected or joining keeps the text in this tab's session storage
  and shows "Sends when Clay reconnects". Editing a queued field updates the queued text; clearing it cancels the send. On reconnect Clay submits the latest queued text once. A send
  that went out without confirmation comes back after reconnect or reload with "Could not confirm
  your request. Check your conversation before sending it again." It is never resent automatically. The recovered warning lives in a fixed ignored slot and survives composer patches. Editing or clearing that recovered request dismisses its warning and stored text, so later reconnects and reloads leave the current field alone. Empty submits store no pending text. Recovery leaves different unsent text alone. A server refusal clears pending delivery state and keeps the field text.
  Offline Stop says "Offline. Stop works when Clay reconnects." It requires another tap after reconnect.
  Other forms show "Offline. Try again when Clay reconnects." A confirmed send clears the stored text.
  The LiveSocket join timeout is 30 seconds. Long-poll requests skip the dev code reload check; ordinary
  page requests still compile changes. No "We can't find the internet".

### 6.6 Empty states

Say what this place is for and offer the first step. The empty project shows a
soft clay placeholder on the canvas and, in the sheet, "Start with a
description or photos" with three suggestions: Describe it, Photograph it,
Start from a template. The photo count is the same everywhere (8 or more all
around for a 3D reference; one photo gives a rough guess). A new project's
starter box (`Clay.Projects.placeholder?/2`) counts as empty: the chat offers
these three and the header has no Print button until there is a real part.

---

## 7. Screen blueprints

### 7.1 Projects page

`ClayWeb.ProjectsLive`, styled in `shell.css`.

Phone (`phone-1-projects`):
- Large title "Projects" (rounded), ⋯ (Settings) at the top right: Appearance
  (System, Light, Dark) and, at level 3, the workspace folder in the menu's
  header (local Clay only; it wraps at path separators). The menu identifies
  the signed-in email and offers Sign out.
- Search field under the title, sticky when scrolling, filtering as you type.
  The colocated `.Search` hook filters in the browser with no server event (a
  style rule hides the cards whose title doesn't match, so a patch can't undo
  it); "No projects match" when nothing does. `⌘K` or `/` focuses it.
- **Continue** card: the most recent project, full width, a 16:10 studio
  thumbnail, title (headline), "9 parts · edited 12 min ago", and a badge only
  when it says something. Today that is "Collision", from the last render's
  manifest; "Ready to print" waits for a cheap readiness flag.
- **Recent** grid: two columns (three from 640 px), square studio thumbnails
  (`r-card`), title (subhead semibold, two lines), "1 part · Yesterday". The
  meta line counts parts from the manifest ("No model yet" without one) and
  says when the project last changed: "just now", "12 min ago", "3 h ago",
  "Yesterday", a weekday within the week, then "Sep 28".
- **Make bar**: a `glass-strong` capsule pinned to the bottom (it rides above
  the keyboard): `+`, "What do you want to make?", send (faded while empty).
  Send is the form's only submit button, since Enter submits through the
  first one. Sending keeps the `create` event: the first words (up to six, 40
  characters) become a draft title, `Clay.Projects.create` makes it ("New
  project 2" when the name is taken), `Clay.Agent.send_message` gets the whole
  text, and the project opens. On Clay Local, a few seconds into the first
  turn, the small model names it from the request (`Clay.Agent.Namer`): "I want to print
  something for" becomes "Halloween critters" in the header, the tab and the
  grid, and its export files take the name. Its folder follows once the turn
  is over and nothing else runs (`halloween_critters/`), and the agent's next
  turn hears where it went. Hosted, an account at its project limit gets a toast
  instead: "10-project limit: open one of yours" (a trial: "Trial covers one
  project: buy credits").
- **Files in the make bar**: `+` takes what the composer's `+` takes (5.7,
  `Composer.check_attachment/3`), up to eight (`Composer.max_entries/0`); an
  image pasted outside the search field, or a file dropped anywhere on the
  page, joins them, and the bar lights its edge while a drag is over the page.
  They wait as `chip` attachments on top of the bar, which opens from a
  capsule into an `r-card`. A file the bar can't take gets a toast: "notes.txt
  isn't a photo, a video or a scan." (hosted: "a photo or a scan"), "… is too
  big to send.", "… is empty.", or "Up to 8 files at a time." The files stay
  in the browser (the `.Make` hook) and the server keeps what the chips show.
  Sent with files (text optional), the project opens with the request handed
  to its composer: the project holds the text, the files upload as
  attachments, and once they are up the composer sends them as its own Send
  would (photos go with the text; a video or a mesh sent without words builds
  a reference). The files live in the tab's memory, so a full page load on
  the way loses them: the text comes back in the composer, unsent, with a
  notice that names the files that didn't arrive (5.7).
- Empty: `empty_state` "Make your first part", the make bar focused.

Desktop (`desktop-2-projects`): a top bar with the Clay mark, search (`⌘K`
shown in a key cap) and settings; a centered hero "What do you want to make?"
with a line of explanation, the make field (solid `surface`, `shadow-float`)
and three suggestion chips (Start from photos, A Gridfinity bin, A wall hook;
the last two replace whatever is in the field). Start from photos creates "New
project" and opens it on Media (`?tab=media`) for a photo set to build a
reference from; files the bar holds stay behind. A phone has no chips, so it
reaches Media from the project. Then Recent as a grid of
180 px minimum columns (six at 1280). There is no Continue card on desktop: the newest project leads
the grid.

Not built yet: the sort picker, the segmented filter (All, Assemblies, Ready
to print), and long press for Rename, Duplicate and Delete.

Thumbnails: `Clay.Thumbnails` draws `card.png` on white with an axis glyph in
the corner. The page lays it on the studio backdrop with `mix-blend-mode:
multiply` in light mode and crops the corner with a slight zoom; in dark mode
the picture shows as drawn. A transparent render (10, question 2) would let
both themes composite it. The workspace path, file names and the `MODEL`
badge are gone from the cards.

### 7.2 Project shell

As 4.1 and 4.2. The header menu (⋯) is a `menu` popover (`#project-menu`)
that opens in the browser with no server event; its header line is the scene
in a few words. Sections:
- **Project:** History (`#menu-history`), Plugins (`#menu-plugins`), Assembly
  guide (`#menu-guide`, when the scene is an assembly; `tab=assemble`), Render
  again (`#menu-render`, `render`; Tune has no Render button any more)
- **Export:** Download STL (one part) or Download parts (`#menu-export`,
  several parts: opens Print mode, where single parts live), Download the
  model (.scad), Laser files (`#menu-laser`, "SVG for xTool", opens the Laser
  sheet; while the scene has a laser part), Open in Bambu Studio (Mac;
  `slicer`; local Clay only)
- **Agent:** Claude, Codex (the current one checked; local Clay only), New conversation
  (`#menu-new-chat`, opens the `action_sheet` `#confirm-new-chat`, whose
  confirm runs `reset_chat` and toasts "Started a new conversation")
- **Appearance:** a `segmented` row in the menu's footer (System, Light,
  Dark; `Layouts.theme_picker/1`). The theme lives in the browser, so the
  radios sit in an ignored container and a hook checks the stored one.

Print is not in the menu; it is the header's Print button. A menu taller than
the screen scrolls, and while more of it sits below, its bottom edge fades
over the rows.

### 7.3 Chat

Phone (`phone-2-chat`), desktop (`desktop-1-project`).
- Transcript: user bubbles, assistant prose at `body`, one `activity_line` per
  run of tool calls, result cards, compact answered-question rows. Pictures
  from the agent are full width with `r-control`; a tap opens them in the
  picture sheet with zoom. Their debug legends are still in the pictures
  (10.3); the chat does not hide them with CSS.
- The open question pins above the composer, with the composer placeholder
  "Or type your own answer". A failed render pins in the same place (6.5):
  "The stand didn't render", the first useful log line in words ("Line 42
  uses plaque_w, which isn't defined."), Ask Claude to fix it (a `quick`
  message with the log), Details (the log in a sheet, mono) and a close
  button (`dismiss_render_error`).
- Composer and suggestions as 5.7.
- Plugin cards: "Textured the Knob", before and after, Undo and Details.
  Settings appear under a disclosure as rows in words ("Enable support:
  off"), never `{"enable_support":"0"}`. The plugin's own summary shows only
  when it reads as words; one with snake_case or JSON in it stays in Details.
- Files card: one card "Print files ready" with the plate strip and the three
  facts, Download and Open Print. Parts list and MakerWorld live in Print
  mode.
- Empty chat: `empty_state` (6.6) with the clay glyph, "Start with a
  description or photos", and the starting suggestions under it.
- Scroll: sticks to the bottom while you are at the bottom, also when the
  sheet or the keyboard resizes it. Scrolled up, new content shows a glass
  "Latest" button at the bottom center instead of pulling you down; the
  ticking clock is not new content.

### 7.4 Objects and the inspector

Phone (`phone-3-inspector`).
- **Objects list:** a `group` of `list_row`s: `object_dot`, name, a subtitle
  only when it says something (size, "Fixture", "Hidden", "Pinned to Stand"),
  trailing eye toggle. Tree depth is indentation of the dot (16 px per level),
  not a `↳` glyph. A badge only for problems (collision, stale fit). Above the
  list: Add object (`gray` button with `plus`) and Check fit (only when there
  is something to check).
- **Tapping a row** selects it on the canvas and pushes the inspector inside
  the sheet (`nav_bar` with "‹ Objects", which deselects, and a ⋯ menu for
  Duplicate, Hide or Show, Texture and Delete). Delete and Duplicate act at
  once, take a History checkpoint and raise an Undo toast; the old `nudge`
  and `printability_close` events are gone.
- **Inspector order:** identity (28 px color well, name in `title-2`, role and
  material in label-2, a "Tune ›" button when it has parameters); checks
  (`status` rows: printability, fit, with a Check button when stale; on a
  part with a metered account, the fit claim: "Printed and didn't fit? ›"
  opens the Didn't fit? sheet, which takes a photo of the part on the Clay
  mat, then "Fit claim open" with Describe fix, then "Fit claim settled".
  Hosted, once `"hosted"` is on in the fit-claims config, the row and the
  sheet say "The fix is on us", and the sheet shows Checking the photo until
  the control plane's answer arrives in the chat);
  Size
  (three `number_field`s: width, depth, height); Placement (Pinned to as a
  `picker`, Anchor as a `picker`, X/Y/Z `number_field`s with steppers, the
  axis letter in its axis color); Rotation and Motion as `disclosure`s;
  Delete is in the ⋯ menu with Undo, never a button in the flow.
- **Fit check result:** one `card` in Objects (headline "1 collision" or
  "Everything fits", pairs as `list_row`s with status glyphs and the overlap in
  words, Ask Claude to fix it), and one ambient collision chip on the canvas.
  The count appears once, not four times.
- **Printability result:** the verdict is the headline with its glyph ("Prints
  as it is"); overhangs, walls and bed contact are `list_row`s; the CLI report
  is level 3. The checker reports every region, so findings that repeat
  (same kind, same words) read once with a count ("4 overhangs"), and its
  "z = 8.0" reads "8.0 mm high".
- An object that has gone since a check (a stale fit card) reads by its
  humanized id, never the slug.
- **A volume row** (a hole carved into a part or a block added to it,
  docs/SCENES.md "Volumes") indents under its part. Its leading is the kind's
  glyph (`k-carve`; an add borrows `hero-plus-circle` until `k-add`) in the
  30 px `k-row-icon` tile, indented 16 px a level like the dot, and its
  hairline starts at the title. The tile goes inside the leading slot after
  the row's stretched button, not through `list_row`'s `icon`: the button has
  to stay the row's first child to take the tap, and its label is "Show
  Hole": the inspector it opens reads only. Its subtitle says what it does
  ("Carves the Stand", "Adds to the Stand", never "Volume"); the volume's own
  error or warning replaces it with its first clause ("Carves nothing") and
  tones the tile `fail` or `warn`, and with neither, its part's error does
  ("Hole lost its spot"), toned `fail`. No eye: a volume always acts on its
  part. The Objects count leaves volumes out.
- **A volume's inspector reads only** until the app edits volumes: "‹ Stand"
  goes back to its part and the ⋯ menu holds Delete alone. Identity is the
  kind's tile, the name in `title-2` and what it does. Then each warning as a
  `warn` notice, and the volume's own error, else its part's, as a `fail`
  notice. The notice offers "Delete Hole" only where that clears the
  failure: the volume's own error, a carve or add that failed on the part's
  only volume (removing it puts the part back to its body), or a part error
  that names the volume ("Hole lost its spot: ..."). Any other part error is the
  part's to fix, so it shows its first clause ("Clay can't carve the Stand")
  with no action. What it does is a row ("Carves", with its fit: Exact size,
  Press fit, Slides in, Loose) over a footer in numbers ("Carved out of the
  Stand, 0.20 mm bigger each side so it slides in. Clay's default until you
  measure a fit."); a round carve adds the hole allowance ("... and 0.10 mm
  wider across"), and a fit measured at 0 reads Exact size. An add's row is
  "Adds", with no fit, over the Adds footer, which says only what Clay keeps
  open (docs/SCENES.md, "Protected cuts (R)"). Baked into a scad part, or the
  scad source a plugin's part was made from: "Joins the Stand. The pockets
  Clay cuts for what the Stand holds and its hardware holes stay open. A hole
  cut by hand in its code gets filled." Baked into any other part, such as a
  mesh, a primitive or a plugin-made part: "Joins the Knob. It fills any hole
  it covers, since Clay can't keep the Knob's holes open." Size shows the
  dimensions as text, and Placement where it sits ("On the Stand at Base",
  "0, 0, -0.2 mm") and how it's turned, when it is. It has no Role, Motion,
  checks, colour, Texture, Pinned to, Hide, Duplicate or Tune. Hosted, Delete
  is disabled with the chat hint.
- A volume is never offered as a role, a pin or something to tune: the role
  pickers leave out `volume` and `source`, both Pinned to pickers leave out
  volumes (the Add sheet's also sources), and Tune's picker lists none. A
  selected volume tunes as its part. On the canvas, selecting a volume
  outlines its part, and the chip names the volume ("● Hole", the dot in the
  part's colour) while its title adds what it does ("Hole · Carves"). Move
  is off, Hide isn't offered, and Isolate isolates the part.

### 7.5 Tune

Phone (`phone-4-tune`).
- Object picker as a `chip` with the dot and chevron-up-down (a menu), not a
  scrolling chip row. Units are guessed from the name and comment: degrees,
  percent, or millimetres for sizes, depths, walls, chamfers, fillets, rims
  and offsets; counts and ratios have none. Tapping an exact value selects it,
  so typing replaces it (`number_field` and the editable `slider` both do). "Reset" (plain) when anything changed in this session.
- Parameters in `group`s by customizer group, each a `field`: humanized name,
  an editable `number_field` with unit, a `slider` under it, the help text
  from the customizer comment. 0/1 and booleans are `switch`es; options are
  `picker`s; strings are `text_field`s at 17 px.
- A change previews immediately: the canvas marks the model stale and the
  `activity_pill` shows "Rendering the stand". No Render button in the flow
  (it stays in ⋯ for a manual re-render); Printability check moves to the
  inspector's checks; Slicer and STL move to Print mode.
- No `Parameters of file.scad` header.
- On a draft, the tabs are Chat, Draft and Tune when a part has parameters.
  `Areas.panel/1` lists the draft's parts with name, role, size and warning
  or error badges. Context objects say "Context". Its newest options show
  labelled pictures and values; a tap opens the item in the drafting sheet.
  Pictures and notes opens that draft's whole history and comment form.
  This separate panel has no editing controls. An empty draft says
  "Nothing here yet"; an unreadable manifest says "This draft doesn't render
  right now". `/design` shows parts, options and the empty state.
- The same `TunePanel.panel/1` takes `read_only` on a draft. It says "This
  draft is read-only", disables the fields and sends no parameter changes.
  Its object picker changes only the draft's Tune selection. Values refresh
  when the agent's call ends. `TunePanel.state/4` builds the values from
  `(project, scene, selected, tune_id)` for either Main or a draft. `/design`
  shows the read-only panel with its groups and values.

### 7.6 Media

- First: "Photos, video or a scan" as a large drop tile (camera icon, one
  line, the 8-photo hint); accepted formats are level 2 (in the picker).
- Upload rows show a determinate ring on each thumbnail; the two options
  ("Build a 3D reference", "Let Claude start when it's ready") are `switch`es.
- Clay mat tracing is a `list_row` "Trace tools on the Clay mat ›" that opens
  the trace sheet; it no longer leads the tab on every project.
- Reference mesh: size as text, "Real size" as a `picker` (axis) and a
  `number_field` (mm).
- Photos: a 4-column grid with `r-tile` corners, tap to view.

### 7.7 Sheets

All on the one `sheet` component. Modal sheets use the scrim; only one at a
time.

- **Print** (`ClayWeb.ExportComponents`): the print file, under the plates
  in Print mode's panel (7.13); it is no longer a sheet. The canvas shows the
  plates, so it has no plate pictures. Three `stat`s: plates, time,
  filament. A `group`: readiness (`status` row: "Ready to print", "Out of
  date" with Export again, or what is not), the printer and nozzle,
  filament (dots and count, opens a page). Primary `filled lg` "Download
  print file"; `gray lg` "Open in Bambu Studio on the Mac" (local Clay only).
  A `group` of pages: Assembly guide, Parts (STLs), Parts list, MakerWorld
  page; a page gets a `nav_bar` whose Back reads "Plates". While exporting,
  the stage shows and the rest stays usable. The exporter writes its messages
  for the agent too, so the file drops a "plugin_id: " prefix, reads object
  ids as their names and snake_case as words. A failed export has no file:
  the readiness row says why and the download buttons hide.
- **Laser** (`#laser-sheet`, `ClayWeb.LaserComponents`): the print file's
  twin for laser parts, detent `large`. A carousel of sheets (picture, name,
  laser time; the line under it: material, size, parts). Three `stat`s:
  sheets, laser time, material. A `group`: readiness ("Ready to cut", what to
  look at, or "Out of date" with Export again) and "Set up xTool Studio" with
  the three layer colours as dots, which opens a page: per material, a
  `group` of its thickness and kerf, then Cut, Score and Engrave rows with
  the colour dot and power, speed and passes or density, and the note to
  leave Kerf offset at 0 and Resize slots off. One `lg` download per sheet
  (the first `filled`), then a `group` with Parts (a page of each part's
  SVG) and the settings card. While exporting: a skeleton sheet and a `ring`
  with the stage. Before any export: an `empty_state` with "Make laser
  files".
- **History:** detent `medium` (fit to content up to large). A timeline of
  `list_row`s: thumbnail, a name (the saved name, or a short summary of what
  changed, not the agent's first sentence), relative time, a source glyph
  (you, Claude, a plugin). Tap pushes the detail (picture, what changed,
  Restore as `filled`, Name this version). Restore acts and offers Undo.
  "Saved as version 2" toast, no `#`, no full stop.
- **Plugins:** a launcher, not a manual. A search field, then categories as
  `group`s of `list_row`s with a picture or glyph, the plugin's verb ("Add a
  texture", "Split for the bed", "Repair the mesh"), one line of what it does.
  Tapping either opens the plugin's own panel (Texture; Colors for print
  extras, "Paint colors"; Curve split, "Split off a piece") or puts a ready
  request in the composer and closes the sheet. "In this project" lists past runs only when there are some.
- **Add object:** `segmented` modes (Library, Shape, Scan, New part). Library
  items show their picture (rendered once, like templates), not a generic
  cube; no `FIXTURE` badge on every item. Size fields are `number_field`s with
  units, label once. Role is a `picker` with short names ("Reference").
- **Texture** (`ClayWeb.TextureComponents.panel/1`): it replaces the tabs
  inside the project's nonmodal sheet (phone, `medium` and `large`, so the
  canvas shows the textured preview above it) or the desktop panel. One
  column: a title bar ("Texture", the part's name, a round Close), a
  scrolling body, and a pinned footer with what you picked, the triangle
  estimate and Apply, the one `filled` button. The body: families as a
  sideways row of `filter` chips (nine are too many for a `segmented`), a
  picture row of swatches (a 4-column grid on desktop; `r-control`, a tint
  ring when picked, two-line names), then a `group` with Size and Depth as
  editable `slider`s and Raised, Cut in or Both as a form `segmented`.
  "Where it goes" holds two `switch` rows and "Paint where it goes", which
  opens the paint tools in place: Brush, Fill and Face as a `segmented`, Erase
  as a pressed `icon_button`, Undo, All and Clear as `plain` buttons, and
  "Only there" or "Everywhere else" as a `segmented`. The agent's own rules
  show as a `notice` with Clear. Rotation, offsets, soft edges, smoothing,
  angle masks, wrap, axis, detail and the triangle budget sit under a
  `disclosure` "More" that keeps its own open state. While Apply runs, a
  `ring` with the stage and Cancel sits above the footer.
- **Colors** (`ClayWeb.ColorComponents.panel/1`, `#colors-panel`): it
  replaces the tabs like Texture, while Colors mode (7.8) paints on the
  model. A title bar (the part's `object_dot`, "Colors", the part's name,
  Show paint as a pressed `icon_button` eye, a round Close); a scrolling
  body; a pinned footer. The body, top to bottom:
  - Until the first stroke, a `note` notice: "Click a part to paint it.
    Colors follow the model's creases."
  - **Paint with:** a sideways row of colour tiles, a 36 px swatch
    (`r-tile`) over a two-line name ("PLA Basic", "Beige"; a colour the
    catalog doesn't have shows its hex), a tint ring on the current one. This
    part's paint comes first, then the colours picked this session, then the
    rest of the project's (each part's own colour, "Part's own / No paint" on
    this part's, and every part's paint). "More colors" (`+`) ends the row.
  - **On this part:** a `group` with a `list_row` per colour the strokes
    paint: dot, the filament's name, "22% · 4 strokes", and Change, which
    opens the filament page to move every stroke of that colour to another.
  - Paint made any other way (a selection, a box, a colour volume) can't be
    edited here: a `note` notice says "{n} areas {agent} painted stay under
    your strokes".
  - Clear all (`plain sm`, trash glyph).

  The footer: "5 filaments in this print" and, past four, a `warn`
  `status_text` "One AMS holds 4"; Apply (`filled lg`), enabled once the
  strokes differ from what is stored. While Apply runs, a `ring` with the
  stage and Cancel. Apply is one print_extras run (`repaint`), so it ends
  with the panel closing and a toast "Painted {part} in {n} colors" with
  Undo. The filament page (`ClayWeb.FilamentComponents.filament_page/1`)
  pushes inside the sheet with a back button to "Colors": the big swatch,
  hex and name, suggested filaments, Filament | Custom, search, "Used in this
  project" and a swatch grid per line. At `peek` on a phone the panel shows
  only the title bar, where Apply and a ⋯ (Show paint, Close) take the
  trailing end, and the palette row.
- **Curve split** (`ClayWeb.CurveSplitComponents.panel/1`,
  `#curve-split-panel`): cuts a piece off a part along a seam on its surface
  (an arm at the shoulder) with a tapered plug and socket. It replaces the
  tabs like Texture, while the viewer's Curve split mode (7.8) marks and
  previews on the model. A `nav_bar` "Curve split" with a round Close, its
  leading end "Edit split line" from step 2; under it a `stepper`: Mark the
  piece, Adjust cut surface, Cut. A scrolling body and a pinned footer: the
  piece's size or the plug's summary, and the one `filled lg` button.
  - **Mark the piece:** Tap a piece | Draw a curve as a form `segmented`.
    Tapping: Take off | Keep (`hero-plus-circle-mini`, `hero-minus-circle-mini`;
    shift-click or a long press keeps), the Piece row ("12 × 13 × 32 mm · 8%
    of Boy") with Smaller and Bigger, and "2 taps to take off" with Undo tap
    and Clear. Drawing: the Draw curve row ("Click the first point to close
    it", Close curve once there are three points), Snap to creases as a
    `switch` row, and the points with Undo point and Clear. Then a `pass`
    notice "Comes off in one piece", or a `note` "Still attached in 2 places:
    2 small cuts will be added" with Show; the tip as a footnote. Continue
    runs Generating: a `ring`, "Generating curve: finding the seam" (then cut
    surface, room for a plug) and Cancel above the footer. Seams it added
    hold step 1 for one look: a `note` "Added 2 cuts" with "Draw them
    myself"; Continue keeps them. A refusal is a `fail` notice with its text
    (Repair for a part that isn't closed).
  - **Adjust cut surface:** Planar fill | Bulge fill (Bulge disabled, with
    "Bulge fill is not available for this region." and why, when no stop has
    room). With Bulge, a `group` of `slider`s, each with a reset button:
    Height (2 to 10 mm, editable, hatched above the room behind the cut),
    Taper angle (0 to 30°), Area (six stops read as "18%", the stops with no
    room hatched with their reason, "Walls under 1.2 mm") and Tolerance (0.05
    to 0.6 mm, detents at the printer's Press, Slip and Free fits, hatched
    under 0.10 mm, "Measured on X1C, PLA" or "Default fits"); then Plug on
    Piece | Rest, a side with no room disabled. They move the preview as they
    drag; Taper and Tolerance change the stops, so Generating runs again
    ("Updating the cut") and Start cut waits for it. A `disclosure` "Checks"
    (Slides off straight, Cut stays inside, Thick enough behind the cut,
    walls, the gap, Both pieces fit the printer) is folded when all pass.
    Preview warnings appear below Checks as `warn` notices, outside its
    disclosure, so they are visible before Start cut in either fill mode.
    The footer reads "Plug 2.9 mm on the piece · 18% of the cut · walls 2.7
    mm · 0.20 mm gap" ("Glued flat" for planar) beside Start cut.
  - **Cut:** the stepper reaches 3 and the footer shows a `ring` with
    "Cutting" and Cancel. The run is curve_split's `plugin_run` with what the
    panel shows; it ends with the panel closing, the piece cut off selected
    and the toast "Split into 2 pieces" with Undo. A refusal returns to step
    2 with the settings kept. Hosted, Continue and Start cut show disabled
    with the chat hint.
- **Trace:** modal, `large`. The rectified photo with outlines, the picks as
  `list_row`s with switches, "Add {n} fixtures" as the `filled` footer button.
- **Fit check, printability:** results live in Objects and the inspector (7.4),
  not in sheets. On a laser part the printability row is its cut check:
  "Cuts cleanly", "Checking it cuts", or what to look at.

### 7.8 Viewer toolbar and modes

The viewer draws this chrome in JS (`assets/js/viewer/ui.js`) with the
library's classes (`k-glass-bar`, `k-tool`, `k-tip`, `k-kbd`, `k-seg`,
`k-btn`), so it matches the HEEx components; `assets/css/viewer.css` places
it, and keeps the `cv-*` names. Every value comes from a `--k-*` token.

- **Phone rail** (compact; vertical glass bar on the trailing edge, 12 px
  under the header, icons only, 44 px targets, at most five slots with More
  after a hairline):
  - Nothing selected: the head of the priority list Fit, Views, Section,
    Explode (2 or more objects), Measure, Motion, Labels, Wireframe,
    Reference, Photo, Full screen, Send this view. That is Fit, Views,
    Section, Explode and More for an assembly; with one object Measure takes
    Explode's slot.
  - Selected: Move, Rotate, Hide, Isolate, More. Move and Rotate are greyed
    for roles that don't move (reference, hardware).
  - A short canvas (the keyboard up) drops to three or four slots.
  - **More** is a glass popover grid with labels, next to the rail, holding
    everything the rail doesn't (with a selection: Select surface first, then
    the list above). A mode left on inside More marks More with a tint dot.
- **Desktop toolbar** (wide: 1024 px and up, or a landscape window from
  640 px): a horizontal glass bar at the bottom centre of the visible canvas,
  grouped with hairlines: Fit, Views, Send this view | Move, Rotate, Hide,
  Isolate, Select surface (with a selection) | Section, Explode, Measure,
  Motion | Labels, Wireframe, Reference, Photo | Full screen. Hover shows a
  glass tooltip with the name and its key in a `kbd` (F, S, X, M, L, W, E);
  a tool that is on hides its tooltip. A canvas too narrow for every group
  moves the display group, then the modes, under More.
- **Pressed looks:** modes (Section, Explode, Measure, Motion, Move, Rotate,
  Isolate, Select surface) fill with the tint. Display toggles (Labels,
  Wireframe, Reference, Photo) fill gray, since Reference is on by default
  and a tint there would read as a mode.
- **Hide** sends the existing `toggle_visible` event (the eye in Objects), so
  it persists; a notice says where to show it again. **Isolate** hides
  everything outside the selection and its children in the view only, and
  ends when the selection changes or clears.
- **Views:** a glass menu of Iso, Top, Front, Right and, with a selection,
  Selected, each with its key in a `kbd` chip on a desktop pointer (`0`, `1`,
  `3`, `6`, `Z`). Under a **Navigation** heading: Zoom in (`=`) and Zoom out
  (`−`), which leave the menu open so a few clicks zoom a few steps, and on
  a desktop pointer a **Reverse wheel zoom** switch, kept per browser. The
  bottom, back and left views are keys only, so the menu stays short on a
  phone; a menu taller than the view scrolls. The **axis
  gizmo** (bottom leading, 44 px glass circle) draws the world axes from the
  camera every frame; a tap snaps to the nearest of the six straight-on views,
  and a tap on a straight-on view goes back to Iso. It lifts above a mode bar
  wide enough to reach it.
- **Selection bar:** a glass chip "● Stand ×" (the object's colour, its name,
  a clear button with a 44 px hit area) and **Ask about it** (glass, tint
  text, sparkles), on the sheet edge. Ask about it is the existing send-view
  path: `viewer:snapshot` with the selection in it. Plugin modes add their
  pill beside them (Texture, Colors; icon only on a phone). The bar hides while a mode
  is on.
- **Mode bars:** glass, on the sheet edge, Done on the trailing end. One mode
  at a time from the tools (the agent's `show_user` may still combine a
  section and an explode). Esc leaves the mode, then isolate, then full
  screen, then the selection.
  - Section: X/Y/Z `segmented`, the position in mm, flip, Done; the slider
    full width under them.
  - Explode: the glyph, the slider and the percentage. The camera refits as
    the parts spread, without easing, so it keeps up with the finger.
  - Motion: play/pause and the step name ("Seed tray in place", "Seed tray,
    step 2 of 4", "Seed tray, 40% out", "Seed tray out") instead of `t 0.00`,
    then the scrubber full width with detents at the path's corners.
  - Move: Move/Rotate `segmented` and the live delta ("X +12  Z −3 mm",
    "Turned 30°") while dragging, the hint otherwise.
  - Measure: "Tap two points on the model", then the result in the bar and as
    a dark pill (label colour on surface text) on the canvas, with Clear.
  - Colors (`k-bucket`, key C; with the toolbar's Select surface, enabled
    for one part with a mesh; on a phone in More after Select surface, and
    from the inspector's ⋯ menu and the Plugins sheet's "Paint colors"):
    Add | Remove as a `segmented` with `hero-plus-circle-mini` and
    `hero-minus-circle-mini` (Remove keeps the plain selected look: taking
    paint off isn't destructive), Smaller and Bigger, Mirror (only on a
    symmetric part), Undo and, on desktop, Redo; with no strokes the hint
    "Click a part to paint it · ⇧ scroll: bigger or smaller" ("Tap a part to
    paint it" on a phone). Hover (a press on a phone) previews the part a
    click takes in the current colour with a tint border and a glass chip
    "1,486 mm² · 12% of the part". A stroke leaves a marker, a dot in its
    colour; a tapped marker gets a tint ring and a pill with Smaller, Bigger
    and Delete, and a palette tap recolours it. Outlines in `label-3` part
    the colours. "Preparing the parts…" shows after 300 ms on a big mesh,
    with the canvas still live. Enter applies; Esc or C leaves.
  - Curve split (`hero-scissors`, "Split off", key K; beside Colors, and
    from the inspector's ⋯ menu "Split off a piece" and the Plugins sheet):
    the panel (7.7) holds the controls; the canvas marks and previews. Step
    1 is a canvas mode (`clay:mode`, the phone's sheet drops to peek): a tap
    takes the part under it off, a long press or shift-click keeps it, and
    the piece shows as a tint overlay with its seam in tint; drawn points are
    cream dots joined along the surface, the first one closing the curve.
    Seams Generating added draw dashed in `note`. Step 2 dims the model and
    shows the cut surface in translucent tint, the six stop rings, the plug
    and the socket's mouth, and an arrow from the plug's side that flips it.
    Enter continues; Esc leaves.
  - Select surface: the hint, Clear, Ask about it (filled, the only send) and
    Done, with the painted faces in tint.
- **Ambient chips:** collisions are one glass chip at the top leading edge in
  the fail colour with the triangle glyph ("Stand hits Plaque" for one,
  "3 collisions" for more); a tap sends `viewer:alerts`, which opens Objects.
  Notices ("Attaching the view", "View attached") are a glass pill above the
  bars. No size readout and no selected-object card on the canvas: the
  inspector has them.
- **Labels (tags):** glass capsules with the object dot; the selected tag is
  tint. They stack clear of the rail, the bars, the header and the sheet.
- **Full screen:** the viewer covers the header and the sheet
  (`--k-z-fullscreen`), keeps the safe areas, and shows a glass exit button
  at the top trailing corner with the rail under it.
- **Scene look:** a soft contact shadow under parts, a 10 mm floor grid with
  50 mm majors in `--k-grid` that fades out around the model, Neutral tone
  mapping, and the role looks in 3.1. A row still carrying its role's old
  default colour (amber `#f59e0b` for a part, and the old fixture, context,
  reference and hardware defaults) is drawn in the Kiln role colour; any other
  colour is the user's or the agent's and wins.
- **Selection look:** a tint outline 2.5 px wide at any zoom (the back faces
  of a hull pushed out along smoothed normals) and a faint tint glow. The
  outline draws only outside the silhouette: the outlined object's meshes set
  a stencil bit (`OUTLINE_BIT`, `helpers.js`) and the hull skips those pixels,
  so a knurl's creases or a fan of top faces never show through. Section caps
  count in the low stencil bits and ignore it.
- **Rendering:** while `data-rendering` is true the model stays, desaturated
  40%, and a band of light sweeps across it every 2.8 s. The rim stops at ten
  seconds and the band at thirty, with no resting render callbacks even for a
  held job. Plugin checks and export settings that leave the model unchanged
  use the job's progress alone. New real parts and the first loaded parts
  print in behind a violet edge for 800 ms. A part that returns from a pending
  state with the same hash stays whole. Changed hashes crossfade for
  200 ms with a retained outgoing mesh. Reduced motion uses still geometry.
- **Camera:** eases over 400 ms (cut under reduced motion). It refits after
  explode, when the view resizes while framed, and as 4.4 says when the
  insets change. After a re-render it refits when the view is still framed,
  when the scene's box changed by more than 10% of its diagonal, or when the
  model left the free part of the view altogether; a close-up survives a
  small edit. A refit waits until nothing is moving the camera: on a phone
  until the last finger has lifted and any coast has stopped, after a scroll
  until 400 ms have passed without one.
- **Empty canvas:** the Clay mark in `label-3` and "No model yet", or
  "Rendering the model" with a shimmer while the first render runs. Hosted,
  a version the worker didn't finish drawing, or one too big to show,
  reads "This version isn't drawn", and the
  empty canvas centres in the free rectangle (4.4), above the phone's sheet.

#### Drafts and following

- A draft keeps orbit, pan, zoom, fit, camera presets, section, explode,
  measure, motion play and scrub, labels, wireframe, isolate, reference,
  photo, full screen and selection highlight. Section, explode and measure
  stay set across a flip; selection clears.
- Move, Rotate, Hide, Select surface, Colors, Split off, Texture, Send to
  chat, plate tools and Guide disappear. Their keyboard shortcuts do
  nothing. The server refuses events outside the draft allowlist before
  saving a version or checking allowance, with "Drafts are read-only. Go to
  Main to edit". A refused drag restores the draft's manifest.
- The header says "Draft: Sliding lid". Print and Cut hide; the menu keeps
  agent choice and New conversation, and loses History, Plugins, Assembly
  guide and Render again. Main's sheets close and Undo hides.
- Following starts as soon as the agent touches a draft (first sheet, part,
  edit, or tool cue), without waiting for a full render. A thin violet frame
  borders the stage while a draft is shown, and Main's replaced parts appear as
  translucent ghosts beneath the draft's changed parts. Automatic moves frame
  the active part and keep the tab and composer.
- Automatic moves have a 5 s dwell. A copy into Main returns there at once
  and starts the dwell again. Another tab, a Main sheet, trace, fit claim or
  canvas mode holds following until the next update after it closes.
  Pictures and notes does not hold it.
- Tapping any switcher chip during a turn, including Main or the selected
  chip, holds that view for the turn. The back button leaving a draft does
  too. The dot still follows the agent. Neither a copy nor `show_user`
  moves a held page to another draft. Turn end clears the hold and dot,
  leaving the current view in place.
- Reload starts on Main, unless the running turn's newest working item
  names an open, rendered draft. Reload forgets a manual hold. The URL
  never names a draft. Discarding the selected draft returns to Main with
  "That draft is gone". Hosted has no drafts or switcher.

#### Camera navigation

The viewer drives the camera itself (`assets/js/viewer/navigation.js`).
Mouse and trackpad follow Bambu Studio; the phone follows Maps
where Maps fits an object. Every drag moves the camera 1:1 and stops with the
pointer. Nothing moves until a mouse travels 3 px or a finger 8 px, and a
press that moved the camera is never a click or a tap.

- **Mouse.** Drag turns, 0.8° per px. Right-drag, middle-drag and
  Shift-drag move the view, and the point you grabbed stays under the
  pointer. Cmd-drag or Ctrl-drag turns about the exact spot under the
  pointer, on any platform. The wheel zooms toward the cursor, 12% a notch
  however the browser reports one; Shift-wheel moves the view. Double-click a part to zoom in 2x toward
  the point clicked; double-click empty space to fit. A click selects at
  once but tells the server only after the 300 ms double-click window, so a
  double-click never switches the phone sheet.
  The back and forward buttons do nothing over the canvas.
- **Trackpad.** Two-finger scroll zooms toward the cursor and Shift-scroll
  moves the view. A pinch zooms 1:1 with the fingers. In Safari a two-finger
  rotate turns the model about the upright line under the cursor. A sideways
  scroll does nothing, so it can't swipe back a page either. A pinch over the
  viewer's bars, notices or Fit chip never zooms the page.
- **Touch.** One finger turns. Two fingers move the view, and a pinch zooms
  1:1 about the point between them, which stays under the fingers. A twist
  turns the model about the upright line under the fingers, clockwise
  fingers clockwise as seen from above; it starts once the fingers have
  turned 12°, so a pinch never twists, and catches up over 100 ms, or at
  once if the fingers lift first. A finger left over from two does nothing
  until it lifts or another lands. As in Maps: double-tap a part to zoom in
  2x toward it, double-tap empty space to fit, double-tap and drag up or
  down to zoom (up zooms in), and tap with two fingers to zoom out 2x,
  unless those fingers turned the camera. A tap selects at once but tells
  the server only after the 300 ms double-tap window, so a double-tap never
  switches the sheet. A flicked one-finger turn, or a two-finger move whose
  fingers lift within 50 ms of each other, coasts to a stop within 600 ms; a
  pinch or twist never does. A finger that lands during a coast stops it and
  never selects, paints or marks; dragged past 8 px it starts a new gesture.
- **Pivot.** While the whole scene is in view, a turn goes about its middle,
  or about the selection's middle when that is in view. Zoomed in, it goes
  about the part you grab when that part is in view, else the spot you grab.
  It is picked once, at the press. A tint ring with a centre dot and a light
  halo marks it while you drag to turn (not for arrow keys): 14 px, or 28 px
  on a phone, where it stays 600 ms after the finger lifts. It appears at
  once and fades out over 150 ms, which draws no frames. It hides at once,
  with no stay, under reduced motion or a cancelled touch.
- **Magnification.** Every zoom keeps the point under the pointer, the
  fingers or the middle of the view where it is. The camera stops 1.1 scene
  diagonals from what it zooms toward or turns about; from there on it
  magnifies, up to 250x, as Bambu does. Close up the view is a telephoto, and
  the camera never enters a part.
- **Fit chip.** When less than half of the scene's box lies in the free
  part of the view, a glass **Fit** button (the fit glyph, tint text, 36 px
  with a 44 px hit area) sits at the bottom centre of the dock: above the
  bars on a desktop, on the sheet edge in reach of a thumb on a phone. It is
  checked when a drag or pinch ends (on a phone, once the last finger has
  lifted and any coast has stopped), after each scroll, when an animated
  move lands, after an instant camera move and after a resize. A fit hides
  it, and so does bringing the model back. It rises in without fading, so it
  is there from its first frame.
- **First-use hint.** Once per browser for each kind of pointer, a toast on
  the dock says how to get around, for 6 s. With a mouse or trackpad: "Drag
  to turn. Right-drag or Shift-drag to move. Scroll or pinch to zoom.
  Double-click empty space to fit." On a phone: "Drag to turn. Two fingers
  move, pinch and twist. Double-tap to zoom in, double-tap empty space to
  fit." It breaks the line between moving and zooming (footnote size on a
  phone, so it keeps to two lines), turning the model leaves it up, and a
  tap dismisses it. It shows when the first model appears, and again the
  first time a different kind of pointer presses the canvas. While the tab
  is hidden or a load error shows it waits, and appears on the first press.
- **Modes.** In Colors, and in Texture with a tool, one finger or the left
  button paints: right-drag turns, Shift-right-drag moves, two fingers turn
  and pinch, and Cmd-drag still turns. Print mode and the guide turn a page
  on a horizontal touch flick still moving at 0.6 px/ms as it lifts, so a
  drag that slows first only turns the view, and nothing coasts there.
  Double-click and double-tap zoom only where a click or tap selects, and
  not in the guide, where a tap still selects. Zoom in and Zoom out in the
  Views menu work in every mode.

### 7.9 Desktop panel specifics

The panel hosts the same segments. Texture, the object inspector and History
detail push inside it. Width is draggable between 360 and 520 px (stored in
`localStorage`).

### 7.10 Guide mode (was the Assemble tab)

The assembly guide is a canvas mode, entered from Print mode, the ⋯ menu,
or the Objects tab when the scene is an assembly. The `tab` event with
`assemble` still drives it. The sheet shows the step (number, title, the
hardware and tools as chips, the text) at `medium`, and a pinned **step
player** at the bottom like a media player: Previous, the step counter
"2 of 4", Replay, Next (`filled`). The canvas narrates the step (labels, the
moving part). Status ("Not checked since the last change", "The design changed
since this guide was made") is one `notice` above the step with its action.
The sheet's segmented control hides in Guide mode: the guide has its own
`nav_bar` "Assembly guide" with Done (back to Objects). The "Assembly check"
row under the steps shows only once the check passed, since the notice
already covers the unchecked and failing states.

### 7.11 Founder reservation list

`/founders` is a public interest page. It uses the canvas, Kiln type roles,
`group` and `list_row` for workshop examples, and an `on_canvas` card for the
single email form. Desktop puts positioning and signup in two columns. Phone
puts signup directly after the positioning and leaves supporting rows off the
compact layout. Trust copy follows below and describes planned launch checks.

The free-list action is the one `filled lg` button. The email is a
`text_field`; Turnstile sits below it. Loading has visible text, failed or
expired challenges offer Retry, and submission failures keep the form usable.
A successful signup replaces the form with a `pass` notice and confirmation
copy in a status region. The unavailable state uses a `warn` notice and a
disabled action. No payment or account flow belongs on this screen.

### Public gallery and fit downloads

`/gallery` and `/fit-coupon` are plain public pages built with `ClayWeb.UI`.
The founder page links to both. A quiet header has the Clay mark and two
navigation buttons; the current section uses `tinted` and `aria-current`.
Gallery cards use `on_canvas`, studio thumbnails and one walkthrough action.
On a phone they stack; on desktop they form two columns. All four seed demos
are labeled as examples with unverified physical print fit.

Walkthroughs give the cached model stage 45% of viewport height through
`--k-replay-height`. Previous and next are named icon buttons; Play is the
single filled action. Playback starts only on request, pauses when the page
hides, and stops at the last step with a Replay action. A live status names
the step. Native buttons retain keyboard focus. Without JavaScript, the
written steps and download links remain available. An in-place loading line
keeps the stage at the same height. A failed image gives a
reload instruction while downloads stay available.

The fit page pairs two coupon cards and print instructions, followed by
Letter and A4 Clay mat PDF buttons. Download names describe the part; source
format and machine details stay behind the editable-source action. The
pages follow the viewer's system theme and any previously chosen Clay theme.
They use checked-in images and files, so visiting them never starts a render
or design turn.

### Printer fit

`/fit` is the first-print onboarding. The projects page shows one tinted
`list_row`, "Find your printer's fit", under the make bar until the tenant saves
a fit; the Settings menu keeps a "Printer fit" item after that. The page follows
the usage page's column: a plain back button, a large title and one line on why.
A "Before you start" group links the coupon page and says how to try the peg.
One `on_canvas` card holds the form: printer and material pickers, then two
ladders of filter chips labeled as the coupon is (0, .05 ... .40), four to a
row on a phone and eight on desktop. The press ladder starts with "Didn't try".
In Clay Local a group between the pickers and the ladders reads the coupon
from a photo: a label row, "Read the holes from a photo", opens the camera or
file picker (a drop target on desktop), with a "Print the Clay mat" link row
and a footer on how to take the photo: the peg left in the tightest hole it
slides into, not one it was pressed into, a second peg (if printed) in the
tightest it presses into, handles off the front edge, the whole mat from
straight above. While the photo uploads and is read, the row shows a ring and
says so; a file Clay won't take (it takes JPEG, PNG and HEIC photos) leaves
the row as it was, with a `fail` notice under it. A read picks the holes on
the ladders and puts a `pass` notice, "Read from your photo", under the group
("Slides into .10, press not tried. Check the holes below, then save.");
picking other holes drops it. Picking holes or saving while the photo is read
drops the read, and another photo clears the holes the last one picked. A
photo Clay can't read is a `fail` notice, "Clay couldn't read the coupon",
with how to retake it (naming the file as the user did), or, when the reading
itself failed, "Take another photo, or pick the holes below yourself."; the
row then says "Try another photo".
Hosted Clay shows only the ladders.
"Save fit for PLA" is the one filled action and stays disabled until a slide
reading is picked. A bad pair of readings is a `fail` notice above it; a save
is a `pass` notice in a status region that says Clay now makes parts for that
printer (saving a fit makes it the default). The "Saved fits" group names the
printer in use in a footnote and lists each printer and material, newest first,
with "press not tried" when the press ladder was skipped, and an empty state
that names the defaults.

### 7.12 Errors and empty states per screen

| Where | Empty | Error |
|---|---|---|
| Projects | "Make your first part" with the make bar focused | List failed to load: `notice` with Retry |
| Chat | 6.6 | Error `result_card` (6.5) |
| Objects | "No objects yet" with Add object and Ask Claude | Broken scene card: plain headline, why, Ask Claude to fix it (filled), Start over (action sheet) |
| Tune | "No parameters yet" with one line on customizer hints, level 2 | Render error as in 6.5 |
| Media | The drop tile is the empty state | Upload errors inline on the row |
| Canvas | Soft clay placeholder, "No model yet" | Last good model plus the warn pill |

---

### 7.12 Accounts

`ClayWeb.UserLive.Registration`, `Login`, and `Confirmation` share
`ClayWeb.AccountComponents.frame/1`. A narrow column sits on the canvas with
the Clay mark, a large title, one explanatory line and one primary action.
It fits phone and desktop widths and follows the stored or system theme.

Registration says "Make something yours", with a labeled email `text_field`
and a filled "Create account" button. A shared Turnstile field sits between them,
with loading text and a Retry action for failed or expired challenges. Missing
configuration shows an unavailable notice and disables signup. Admission errors
keep the email and give a retry instruction. The widget follows theme changes
and reserves its loading space. Sign-in says "Welcome back", with
"Send sign-in link". Validation errors appear beside the field. Neither screen
uses passwords. Footer links move between signup and sign-in.

Successful requests replace the form with a `notice`, "Check your email",
the fifteen-minute expiry, and a recovery action. Signup shows the recipient;
sign-in uses the same notice for known and unknown addresses. Delivery failures
say how to retry. Known and unknown addresses also share the same request
allowance and retry toast. A successful retry clears the previous error toast.

The email link opens a confirmation screen. The email wraps within the column,
and a labeled `switch` offers "Keep me signed in on this device", off by default.
"Sign in" confirms and opens the requested project or the projects page.
Expired or used links return to sign-in with a recovery toast. Sign out lives in
the projects Settings menu and returns to sign-in.

Hosted, an account keeps four signed-in pages open at once
(`ClayWeb.OpenPages`). One more opens `/open-pages` in the same frame, a
static page with no socket: "Clay is open in 4 other pages", one line on the
limit, a filled "Open here" with "The page you opened first closes" under
it, and "Closed one?" with a plain "Try again" in the footer, as sign-in puts
text before its footer button. The page "Open here" closed says "This page
closed" and offers only "Open here". A project page or the projects page
whose account already has two pages loading and eight waiting
(`ClayWeb.PageLoads`) opens `/page-loads` in the same frame: "Clay is
loading your other pages", one line on the limit and a filled "Try again".

---

### 7.13 Print mode (was the Print sheet)

Print is a canvas mode, as the guide is. `export_open` (the header's Print
button, `show_user` with tab `print`, Download parts, an old `?sheet=export`
link) switches to the hidden `print` tab, `?tab=print` in the URL. The canvas
lays every printed part out on the printer's plates; the panel holds the
printer, the plates and the print file. Done goes back to the tab Print came
from, the Assemble tab included. Hosted, every way in (the URL's `?tab=print`
too) is refused like the other edits, and the server starts nothing there.

**Delivery**: opening Print continues from layout into the shared export
job. A current package is reused. One primary action downloads the named package
or arms delivery while the real stage is shown. Mac users can select Open in
Bambu Studio. iOS receives a ready Save link for its required gesture. No slice
percentage is shown when the CLI reports only a stage. Plate edits say Slice
and download and require that explicit press. Cancellation disarms delivery;
retry runs Export.again inside the shared cancellable job and keeps its source
and full/replacement/draft scope. Advice rows with object IDs frame those parts.
Parts/STLs, filament, BOM, MakerWorld and the guide remain reachable.

**The canvas** (`viewer:plates`, `assets/js/viewer/plates.js`):

- The plates stand in a row under the model as it rests, with a sixth of a
  bed between them. Each is a slab of textured PEI (`--k-plate`, its steel
  edge `--k-plate-edge`, its speckle, etching and shadow `--k-plate-speck`,
  `--k-plate-ink` and `--k-plate-shade`) with the usable area dashed, the printer's no-go
  corners hatched and its number etched in the back corner, over a soft
  shadow. The floor grid fades out: the plates are the floor. The plate in
  view shows its build volume as four faint posts and a rim.
- Entering, the plates rise in (450 ms) and every printed part flies out of
  the assembly on an arc, turning into its print orientation, onto its spot:
  largest first, 70 ms apart, landing with one settle (3.7). Fixtures,
  context, hardware, references and unprinted parts fade away. The camera
  frames the plate in view from the front, a little left, well above.
- While Clay lays out, one plate slides under the model, the model
  desaturates under the render sweep, and the chip reads "Laying out the
  plates" (the shell's activity pill stays away: the panel has the stage).
  When the layout arrives the plate stays (plates are kept by the bed's size
  and height) and the rest rise in. With no layout and nothing running, the
  chip reads "No plates". The chip is a polite live region.
- The chip, top left: ‹ "2 of 5", the plate's name, its fill ›. Its buttons
  (44 px targets), the arrow keys, a touch flick across empty space, a tap on
  another plate or on its row in the panel turn to that plate, the camera
  gliding (600 ms).
- A tap on a part selects it; a drag past 6 px lifts it 5 mm and carries it.
  A second finger cancels the drag and orbits instead. Its footprint shows on
  the plate where it will land, filled faintly in the tint; where it can't
  land, an outline in `fail` under the pointer. A spot a little short of room
  (within 14 mm) lands on the nearest one with room. While carrying, a dashed
  "New plate" waits past the last plate; dropped there, a part finds room
  within 40 mm. A plate left empty closes up and the parts after it fly
  over; the camera follows the part when it changes plates. A drop with no
  room flies home with a canvas notice, "Too close to another part or the
  edge" ("Drop it clear of the edges" on the new plate).
- The selected part carries two glass turn buttons (44 px, clockwise and
  anticlockwise); `R` and `Shift-R` too, not repeating while held. A turn is
  15°; without room where the part stands, it slides to the nearest spot
  with room (within 40 mm), else the notice "No room to turn it here". The
  buttons stay up while their own turn animates.
- Nothing drags or turns while Clay lays out or for a read-only account; a
  tap still selects.
- The browser checks spacing as the part moves, as `Clay.Plates` does: the
  usable area inset by the part's own pad, the excluded areas, the plate's
  prime tower and its gap, and the plate's other parts grown by the spacing
  and their support pads, against the part's footprint, at 2 px/mm, every
  obstacle half a pixel larger so rounding only widens a gap. The server
  keeps each spot (`plates_place`) without sending the plates back, and the
  arrangement is then the user's.
- Move, Rotate, Hide, Isolate, Section, Explode, Motion, Measure and Select
  surface are off (a hidden part would still print), their keys too; the top
  bar hides. Idle, the canvas draws nothing.
- Done: the parts fly back into the assembly as the plates sink away, the
  camera returns to where it was, and the faded objects and the floor come
  back (700 ms). Starting the guide mid-way ends the way back at once. Under
  reduced motion every move is a cut.

**The panel** (`#print`, `ClayWeb.PrintComponents`) takes the sheet's place,
as the guide's does, and the segmented control hides:

- `nav_bar` "Print" with Done (`#print-done`).
- The first group (`#print-delivery-card`) holds the real Render, Orient,
  Lay out and Slice stages, plate totals and the primary Download action.
  A secondary Mac action opens the file in Bambu Studio. Completed unsliced
  packages leave Slice for Bambu Studio and say so. No slice percentages
  are invented. Delivery and iOS ready Save occupy normal document flow.
- Advice starts as one closed disclosure, "Advice never blocks a print"
  with a count. Its detail rows frame geometry. Operational errors and
  physical refusals stay visible outside the disclosure.
- Source, printer, plate selection and Arrange follow delivery. Filament,
  Parts/STLs and the other file details follow those controls.
- A `group` with the printer `picker` (`#print-printer`), the account's
  printer, disabled while laying out and for a read-only account. Choosing
  one saves it and lays the plates out again; the old plates stay on the
  canvas until the new ones arrive. Each printer's layout is cached on its
  own, so switching back is instant.
- While laying out: a `list_row` with a `ring` and the stage, "Turning each
  part to print well", in place of the plates and Arrange.
- The plates: a `group` of `list_row`s (`#print-plate-N`, the plate in view
  selected), "2. Roof right", "1 part · 53% full · 1 h 12 min" (the time once
  the print file is current and for this printer), a small `ring` of the
  fill. The names are the planner's; a drop from one plate to another names
  those two after their parts ("Base, Lid", or "5 parts").
- `#plates-moved`, a `warn` notice "Moved to fit", when the planner had to
  move a part the user placed (off the plate, too close, in a no-go corner).
- `#plates-tower`, a `warn` notice "No room for the prime tower", when a
  plate prints several colours and no corner of it is clear. A drop that
  gives a plate its second colour lays the plates out again, so the planner
  places that plate's tower.
- **Arrange** (`#plates-arrange`, `tinted`) packs the plates again and
  forgets the user's arrangement. Undo rides on the "Plates arranged" toast
  once the plates are in; if the layout fails, Undo Arrange (`#plates-undo`)
  sits beside Try again instead. `#plates-who` says whose arrangement it is:
  "Arranged by Clay. Drag a part to put it somewhere else." or "Arranged by
  you. Drag a part to move it, or let Clay pack them again." A read-only
  account has no Arrange, and the canvas doesn't let it drag.
- `#plates-failed`, a `fail` notice "No plates" with the job's message in
  words and Try again (`#plates-retry`); a read-only account sees
  `#plates-read-only` with Add an allowance.
- The plates follow what they depend on. A drop made on plates laid out
  before the scene changed is put back with the toast "The parts changed, so
  Clay is laying the plates out again", and a layout that finished stale is
  run once more. The agent's arrangement (`export_print`'s `plates`) and a
  drag in another tab show as they land.
- The arrangement is an input to the print file (7.7). Moving a part
  restores the primary action to "Slice and download" at once.

### Compare

The composer offers Compare beside Send on an original project when proposals
are available. Phones use a named scale icon so the message field keeps room.
The request sheet carries the text and photos. Two to four entries each choose
an agent, model and effort. Default choices name the CLI's effective model and
effort. Unavailable providers keep their reason and setup
link visible. Starting runs away from the page's event loop. The sheet keeps
the request, disables a second start and says Starting until the result arrives.
There is no estimated price without enough recorded measurements.

The board uses the existing chat panel. Cards stack on phones. The area switcher
keeps Main and drafts and adds a chip per proposal. Proposal chips use the
existing read-only viewer and the proposal's authenticated file route. Tune
uses the proposal project and keeps its selected part during live updates.
The phone sheet leaves room for the whole header, including proposal chips
and the parent banner. Chips scroll sideways and reveal the selected chip
again after a viewport resize.

Each card shows the newest picture from the proposal's Main. Draft pictures
stay on the proposal's own page. The card uses the chat's shared activity line,
including narration and thinking progress. An unanswered question reads Asked
a question and shows its text beside Open. A question with options offers them
on the card. One without options offers a text field and Send, and Enter sends.
Metrics show recorded time, usage, tool calls and parts. Plan turns lead with
tokens and their reported plan window.
API equivalent dollars appear beside the window, rounded to cents. The closed
API-equivalent estimate, not billed disclosure keeps the precise figure and its
pricing source. API-key, Clay and Claude extra-usage payers keep dollars primary.
Unknown payers show tokens with an API equivalent, without claiming a plan or
billing. Missing prices show tokens without inventing dollars. A known plan with no
window names the plan without a percentage. Missing measurements say Not measured. Checks use
Pass, Warn and Fail with glyphs. Unknown check results show their reason instead
of counts, and other warnings and failures have named details.
Board and record measurements use compact numbers, such as 2.1M tokens and
1.2K tool calls. Small prices retain cents. Confirmed unchanged Main reads
No change to your design. Draft-only work names its drafts. The count says
how many proposals can be picked, including finished work from a failed turn.
A saved round reads Saved comparison in its place, and a pick in progress
reads Picking….
Only a round with no winner and no pickable result can say the design is unchanged.

A proposal needs changes in Main and parts before Pick this one becomes
available. The confirmation names drafts still outside Main, says that picking
stops other agents, and defaults Keep talking to the chosen agent, model and
effort to on. The
engine owns the pick. The page renders Picking, failure and success from the
round's stored state, so a reload does not cancel it. Undo targets the stored
Before picking a proposal revision, never the latest History entry.

The verdict row says You picked the chosen agent and offers Undo and Pick a
different one. Undo restores the design while leaving the agent choice and
verdict intact. The row then says Pick undone, retains the earlier choice and
omits Undo. The saved board and next confirmation acknowledge that Undo too,
including after reload. Redo restores the active wording and Undo action.
Open reviews the saved comparison. Pick a different one opens
the choices for another verdict. A refused replacement shows the engine's
words without telling the person to choose from read-only cards. Expired copies
lose their chips and re-pick controls while their measured part counts remain.
Ending a finished comparison keeps it out of the way on the next visit. Its
chat row still opens it. Close only leaves the view, and the round reopens on
the next visit until someone ends it.

On Clay Local, the board offers Save as eval. An inline form suggests a name
and accepts lowercase letters, digits and underscores. Save eval confirms
the name only after the request, starting design and current pick are saved.
Errors keep the name in the form. Cancel closes it without exporting.

A proposal page names its parent and agent in a banner, with a link back and
Pick this one. Its model chip is a plain label. It has no Compare or agent-setting controls and refuses forged
setting changes. Pick rereads the verdict when opening and confirming. A verdict
changed in another tab names the existing pick and requires confirmation again.
The projects page links to Comparisons.
Its table reports wins, entries and measured median time, tokens and billed cost per agent,
model and effort. Usage groups keep providers and payers separate. Plan windows
show the latest report for the group, never a median percentage. Fewer than five
entries shows Too few rounds to say much. Partial totals say recorded so far
while an agent is working. Finished partial totals say recorded; other usage not
measured. Recent comparisons keep estimate disclosures outside the link so they
can open without navigating. Page-cap redirects retain Comparisons as
the return destination.

## 8. Visual targets

High-fidelity static mockups, built only from the tokens, set the visual
target for the key screens at 390 x 844 and 1280 x 800, each in light and
dark. The mockup files are not part of this repository. Section 7 cites them
by the names below, and the `/design` page is the living reference:

| Mockup | Shows |
|---|---|
| `phone-1-projects` | Projects page: Continue card, Recent grid, the make bar |
| `phone-2-chat` | Project shell, chat at `medium`, a finished turn, a picture question pinned above the composer |
| `phone-3-inspector` | A selected object: tint outline, selection bar, the selection rail, the inspector pushed in the sheet |
| `phone-4-tune` | Tune with an exact value being typed, the stale model, the activity pill |
| `phone-5-print` | The Print sheet over the scrim (since replaced by Print mode, 7.13) |
| `desktop-1-project` | Desktop shell mid-turn: activity pill with Cancel, grouped toolbar with a tooltip, the inset panel with an expanded activity line and Stop |
| `desktop-2-projects` | Desktop projects page with the hero make field |

The mockups' reference CSS kit became the base of `assets/css/ui.css`.

---

## 9. Building with Kiln: rules for code

- **Tokens:** `assets/css/tokens.css` is the only place a color, size, radius,
  shadow, duration or easing value is written. Components and screens use the
  Tailwind utilities from `theme.css` or `var(--k-*)`. No hex values, no
  `text-[11px]`, no `opacity-60` for text, no `rounded-[13px]`.
- **Library first:** screens draw with `ClayWeb.UI` components. A one-off
  becomes a component when it appears twice.
- **Events are a contract:** keep every `phx-*` event name. Adding or removing
  an event means adding or removing its row in `Clay.MCP.Parity`
  (`test/clay/mcp_parity_test.exs` enforces both directions). Client-only
  behavior (opening a menu popover, detents) needs no event.
- **Test ids:** keep the ids tests rely on: `#open-question`, `#question-N`
  with `data-answer` and `data-picked`, `button[aria-label=Menu]`,
  `#menu-history`, `#menu-plugins`, `#menu-export` (with several parts),
  `#project-menu`, `#project-sheet`, `#print-button`, `#revision-N`,
  `#history-list`, `#history-sheet`, `#history-restore`, `#history-confirm`,
  `#toast` with `data-place`, `#tab-chat`, `#tab-objects`, `#tab-tune`,
  `#tab-media`, `#tab-assemble`, `#trace-show`, `#trace-tN`, `#trace-add`,
  `#param-NAME`, `#composer`, `#chat`, `#chat-entries`, `#viewer`,
  `#job-ID`, `#cancel-job-ID`, `#print`, `#print-done`, `#print-plate-N`,
  `#plates-arrange`, `#export-body`. When a structure change makes
  a selector wrong, update the test in the same change and keep the id.
- **No component kit:** daisyUI is gone. Don't add it or another
  kit back; a new need becomes a `ClayWeb.UI` component.
- **Viewer CSS:** the `cv-*` class names stay; their values come from
  `--k-*` tokens in `assets/css/viewer.css`. The `--cv-*` palette goes away.
- **Accessibility:** every interactive element has a name; sheets are dialogs
  with focus management; segmented panels are tablists; status changes are
  `aria-live`; focus rings are visible on keyboard focus only.

---

## 10. Open questions

1. **Chat as a sheet over the canvas** carries the most risk: keyboard,
   detents and camera reframing on iOS Safari. Try changes to the shell hook
   and the sheet on a real iPhone, not only in a desktop browser at phone size.
2. **Thumbnails** need a server-side render with a fixed camera and a
   transparent background (likely `clay-py views`).
3. **Agent pictures** (looks, variants) carry debug legends; the chat should
   get a clean version (a `look` option) rather than hiding them with CSS.
4. **Version names** in History: a short summary of what changed needs either
   the agent to name its revision or a cheap summary at save time.
5. **Real iPhone pass.** The keyboard ride, safe areas, sheet drag and flick
   feel, popover anchoring and the thumbnail key filter were checked in
   desktop Chromium and WebKit at phone size only.

---

## Appendix A. Kiln glyph paths

Each glyph is the inner markup of an
`<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5">`.

```html
<!-- k-fit -->
<path stroke-linecap="round" stroke-linejoin="round" d="M4 8.5V6a2 2 0 0 1 2-2h2.5M15.5 4H18a2 2 0 0 1 2 2v2.5M20 15.5V18a2 2 0 0 1-2 2h-2.5M8.5 20H6a2 2 0 0 1-2-2v-2.5"/>
<path stroke-linecap="round" stroke-linejoin="round" d="m12 8 3.5 2v4L12 16l-3.5-2v-4L12 8Z"/>

<!-- k-section -->
<path stroke-linecap="round" stroke-linejoin="round" d="M3 12h18"/>
<path stroke-linecap="round" stroke-linejoin="round" d="M6.5 9V7a2.5 2.5 0 0 1 2.5-2.5h6A2.5 2.5 0 0 1 17.5 7v2"/>
<path stroke-linecap="round" stroke-dasharray="1.5 2.5" d="M6.5 15v2A2.5 2.5 0 0 0 9 19.5h6a2.5 2.5 0 0 0 2.5-2.5v-2"/>

<!-- k-explode -->
<rect x="9" y="9" width="6" height="6" rx="1.2" stroke-linejoin="round"/>
<path stroke-linecap="round" stroke-linejoin="round" d="M4 4l2.8 2.8M20 4l-2.8 2.8M4 20l2.8-2.8M20 20l-2.8-2.8M4 4h3M4 4v3M20 4h-3M20 4v3M4 20h3M4 20v-3M20 20h-3M20 20v-3"/>

<!-- k-measure -->
<path stroke-linecap="round" stroke-linejoin="round" d="M3.5 16.5 16.5 3.5l4 4-13 13-4-4Z"/>
<path stroke-linecap="round" d="m7 13 1.8 1.8M10 10l1.8 1.8M13 7l1.8 1.8"/>

<!-- k-motion -->
<circle cx="6" cy="18" r="2.5"/>
<path stroke-linecap="round" stroke-linejoin="round" d="M8.5 18H16a3 3 0 0 0 0-6H8a3 3 0 0 1 0-6h7.5"/>
<path stroke-linecap="round" stroke-linejoin="round" d="m13.5 3.5 2.5 2.5-2.5 2.5"/>

<!-- k-move -->
<path stroke-linecap="round" stroke-linejoin="round" d="M12 3v18M3 12h18M9.5 5.5 12 3l2.5 2.5M9.5 18.5 12 21l2.5-2.5M5.5 9.5 3 12l2.5 2.5M18.5 9.5 21 12l-2.5 2.5"/>

<!-- k-rotate -->
<path stroke-linecap="round" stroke-linejoin="round" d="M19.5 12a7.5 7.5 0 1 1-2.2-5.3"/>
<path stroke-linecap="round" stroke-linejoin="round" d="M19.5 4v3.5H16"/>

<!-- k-isolate -->
<circle cx="12" cy="12" r="3.5"/>
<path stroke-linecap="round" stroke-dasharray="1.5 2.6" d="M12 3.5a8.5 8.5 0 1 1 0 17a8.5 8.5 0 0 1 0-17Z"/>

<!-- k-clay (the Clay mark) -->
<path stroke-linecap="round" stroke-linejoin="round" d="M7 9.5C7 7 9.2 5 12 5s5 2 5 4.5c0 1.3-.5 2.1-1 3 .9 1 1.5 2.3 1.5 3.6C17.5 18.8 15 20 12 20s-5.5-1.2-5.5-3.9c0-1.3.6-2.6 1.5-3.6-.5-.9-1-1.7-1-3Z"/>

<!-- k-carve (a hole carved into a part: the part, and the hole dashed) -->
<path stroke-linecap="round" stroke-linejoin="round" d="M7 4h10a3 3 0 0 1 3 3v10a3 3 0 0 1-3 3H7a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3Z"/>
<path stroke-linecap="round" stroke-dasharray="1.5 2.54" d="M12 7.5a4.5 4.5 0 1 1 0 9a4.5 4.5 0 0 1 0-9Z"/>

<!-- k-bucket (Colors: a tipped paint bucket and a drop) -->
<path stroke-linecap="round" stroke-linejoin="round" d="M10 4.5 17.5 12 11 18.5Q10 19.5 9 18.5L3.5 13Q2.5 12 3.5 11L10 4.5Z"/>
<path stroke-linecap="round" stroke-linejoin="round" d="M3 12h14.5M6 3l4.5 4.5"/>
<path stroke-linecap="round" stroke-linejoin="round" d="M20.5 15s-2 2.3-2 3.6a2 2 0 0 0 4 0c0-1.3-2-3.6-2-3.6Z"/>
```

### Screening review

`/screening` is the admin page for reviewing screened requests. It uses Kiln groups, switches, disclosures,
badges, buttons and the empty state. At desktop width, settings occupy one column
and pending reviews occupy two. On phones, the mode group and collapsed category
protections precede the review queue. The mode group has the "Enforce in chat"
and "Enforce at the gateway" switches, each with a subtitle saying what it does now.
The two mandatory protections remain checked
and disabled. Category rows use `list_row` with `wrap_title` so long names remain readable
inside the disclosure. Each review has the original text, action and mode, category flags,
the time, account kind and source (Chat or Gateway), provider details behind a
disclosure, and Safe, Unsafe or Unsure labels. Saving a
label removes that review and shows a toast; it never releases a held request.
A held or blocked request also gets a filled Release button, behind a confirm,
ahead of the label group, and a "Review requested" note badge when the person asked.
A gateway row's Release confirms "Mark this safe and reopen their session?" and
appears once both checks finished. Request text wraps anywhere, so canonical JSON
from the gateway never widens the page.
The settings column adds a "False blocks, last 30 days" group with a Chat row and
a Gateway row: the rate as trailing text (a range while flagged requests wait for
labels), and the counts, the number still to label and the days covered as the subtitle.

In the project chat, a stopped request is a notice under the person's message:
warn tone with a plain reason and a tinted "Ask for a review" button, then note
tone once asked, pass tone ("Cleared after review") once released, neutral once
reviewed without release. A minors flag keeps the warn tone with its own copy and
no button. The button sits under the text, not in the notice's
action slot, so it fits the phone sheet. A gateway stop uses the same notice and
states for Clay's own work: "Clay stopped partway through" (or "paused" when a
check couldn't finish), "Cleared after review" with "Send a message to pick up
where Clay left off", and "Reviewed, still stopped". It sits in the chat at the
time it happened. `/design` draws each state in its Chat section.

A hand-picked draft stays held through a LiveView reconnect for the same turn. The tab stores the project, turn and draft together, and the server checks all three before restoring it. A later turn ignores that hold. Opening or closing a working-picture sheet does not release it. Switching to Main pushes Main's scene immediately. If its manifest cannot load, the viewer uses Main's legacy model or empties instead of keeping draft meshes. Tune stays open on return when its selected object also exists on Main.

### Studio startup

The app.js bootstrap imports an ESM shell that owns LiveView and registers viewer events before the Studio
import resolves. Only viewer routes import Studio and three.js. The shell queues
early pushes in order and discards them when the hook is destroyed. The dev
Sketch entry keeps its own lazy hook and never joins the normal page bundle.
Vendor scripts still enter through these bundles, never a CDN or inline template.
The shell controls share one entry. Mesh workers reuse Studio's cached entry and
install their message handler only in worker scope. Minified builds use esbuild
and Terser. The viewer's unchanged glyph paths load from a cached SVG sprite.

A dead project render starts manifest and STL prefetch before joining LiveView.
The viewer consumes those bytes through its existing resource cache, keeping
original asset URLs and avoiding a second transfer even with HTTP caching off.
Local inline STLs up to eight MiB use the server's negotiated response compression.
Reads stay bounded if a file grows. Downloads and larger files retain file transport.
It reads neither conversation history nor revisions. The connected page reads
about forty conversation entries, extending to the initiating user message so
an activity turn is never truncated. Load older conversation prepends complete
pages. The History index still loads on request; the initial conversation only
reads the newest revision and its Undo predecessor.

Startup shows Connecting, then Loading model after join, in a status pill
where the viewer's own status pill sits. Once the viewer's dock exists, its
pill speaks instead, so one shows at a time. A saved Main snapshot
is keyed by project and resolved theme, with at most ten browser snapshots.
Without one the canvas backdrop paints immediately. A snapshot is a previous
view, never proof of loaded geometry. Progress clears only after the renderer
draws actual content. An empty design says No model yet; import failure offers
reload. A failed snapshot or unavailable browser storage uses the backdrop.

The bundle budgets are 120 KB gzip for the shell and 300 KB for all Studio
imports. Cold and warm load timings and checks on a real iPhone decide whether
a change is fast enough. Offline compression estimates say nothing about wire
or paint timing.

## Director and first-touch handoff

The camera follows the agent on every asked turn. Touching the canvas, scrolling
or using a camera key takes it immediately. The floating control reads
“Following paused · Resume”. Resume or Shift-L gives it back to the latest live
target. Turn end clears the hold. Clay starts no extra turn to continue a design.
Typing, hovering the conversation column and editing prevent unwanted motion.
All non-Main feeds keep Main read-only and use their own Parts, Tune and Checks.

Plain stage captions appear at bottom center with a small Stop. Cue grammar
supplies text when a backend has no narration. Thinking captions retain token
counts and show the 90-second hint without waiting for another CLI frame.
Captions, pin controls, check status and replay controls share the viewer dock.
Point stays in the toolbar on Main and drafts. The pin composer scrolls within the
space left by the other controls, keeping the header and camera frame clear.
They stack without overlap, reserve camera space and keep toasts clear. Replay
hides live pin controls until Back to live restores editing. Reduced motion keeps captions,
targets and Resume while moving directly to a still pose. Two-second shots,
2.5-second minimum spacing and eight moves per minute limit automatic travel.

Protocol tests and headless desktop and phone viewer checks cover this behavior.
Walkthroughs with real agent backends are a separate manual check.


### Live Compare

Compare uses the stage's one renderer and resident feeds. Grid gives each contender
one tile in Main coordinates. Two or three contenders keep a Main reference tile.
Four contenders use four tiles and compare against Main through the named Blink
control. A tile starts with resident Main while its authorized working feed loads.
Round details keep the pictures as supporting material.

The round-only capsule offers Grid, Lead, Follow leader, Changes only, a named
blink partner, Previous/Next and the round's end control. Grid marks a measured
leader without moving the camera. Lead shares the orbit pose, waits five seconds
between reframes and stops following on the first camera input. Focus and Take have visible buttons on phone.
Resource refusal keeps the admitted view and offers a single-feed step mode.

Talk stays available during a round. Round details hold progress, measurements,
questions, failure reasons, proposal links and Take confirmation. They open on
their own while a proposal runs; after that the person's toggle wins. Collapsing
Talk does not dismiss the round.

The capsule and the round details header carry one control that ends the round.
It reads Stop all while a proposal runs and End comparison once all have
finished. End comparison ends the round at once when nothing can be taken.
Otherwise it asks first, says how many proposals can still be taken and offers
Keep comparing. A picked or saved round, and a stopped one with nothing
running, shows only Close. Close and other navigation never end a round. When
the one-row capsule runs out of room, the view controls scroll in their own
strip beside the end control, which stays in view. A refusal message wraps the
controls onto more rows.

### Measured check signatures

Fit replay follows the checked world frames. It travels for 1200 ms and holds
its exact measured worst pose for 300 ms. Only the hash-verified collision STL
appears there, with a coral fill and a contrasting contour visible in grayscale.
A corrected check replays without the previous collision. Assembly follows the
solver's measured order, copy poses and removal paths. Each step separates and
settles in 700 ms. Missing, stale or unsupported inputs show an unavailable label
and never imply a pass.

Printability uses the original facet indices from the checked mesh, in the
checked print orientation. Amber fill and dark/light edges show the measured mask,
and a label gives its maximum angle. Back to model clears the diagnostic. Reduced
motion holds an exact diagnostic pose without requesting animation frames. Every
signature changes only temporary draw state. It restores live matrices and
materials after each render and never edits saved transforms.
Ending a turn or changing project/feed removes a visible still with one repaint,
then rests. Cleanup during a draw needs no extra frame. Saved printability reports
expose their immutable mask through Checks, with hash, part and orientation checks.

Tests drive the mounted viewer with real output from the checks. A headless
desktop and 390 × 844 phone harness covers both themes, grayscale, reduced
motion and a real sixty-second held render. A manual walkthrough on a running
app, with two real agent turns and the Checks interactions, covers the same
moments at desktop and phone sizes in both themes. Performance on physical
devices is checked separately.

## Talk replay and retained material

Talk keeps notable cue chapters with nested tool logs. Hover highlights only
matching touched geometry; click or Enter opens read-only replay. A slim
scrubber and Back to live appear only during replay. Arrow keys outside the
scrubber do not seek. Live scene arrivals retain their newest generation while
replay is open. Back to live restores that generation without writing a source
file or a History revision. Pruned recordings explain that pictures, notes and
saved versions remain available.

The History and restore control in Talk loads the real saved-version index on
request. Legacy History URLs use the same index. Restore retains explicit
confirmation and Undo. The old Drafting area PNG modal is replaced by chapter
detail, a nonmodal region with Back to Talk. Working chapters carry draft names;
completed turns keep one lazy counts row without image bytes or paths. Detail
keeps the old pictures, full notes, problem counts, named option values, failed
options, missing-picture text, comments and the existing pinch-zoom image view.
The place capsule retains the hand-pick hold adapter without strip scrolling.

### Compare source choices

Parts and Compare offer **Choose sources by part** beside whole-contender Take.
The Parts tab offers them for the newest open round only. A round stopped with
Stop all keeps them on its board.
Each changed part has a labelled native source picker, including Keep Main.
The same controls work with a keyboard and at 390 × 844 without hover.
**Preview selection in 3D** composes the exact source closure in disposable output,
shows required additions and dependencies, names dropped joints, and runs checks
as advice. The preview uses the sole renderer inside the deferred Studio entry.
Its controls are created when a composed selection arrives.
Back to contenders restores Multicam. Loading and failed mesh admission retain
visible recovery actions.

**Take selected parts** requires explicit consent for required additions and
revalidates the immutable plan before one journaled History edit. Conflicts keep
choices editable and Main unchanged. Partial and mixed verdicts retain the agent,
record no winner or league win, and save source provenance in chat, review and
eval. Undo and Pick a different one remain available after reload. Whole Take
keeps its default-on agent switch and ordinary winner accounting.
