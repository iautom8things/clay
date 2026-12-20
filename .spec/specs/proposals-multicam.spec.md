# Live contender progress

F1 registers transport, scheduling and measurements from the redesign plan.
F2 adds live Grid/Lead, shared framing, diff, blink and usable Talk. F3 adds the Take tray over the durable whole-pick engine. I3 adds labelled per-part choices and a disposable composed preview alongside whole Take. Partial/mixed picks use Proposals.preview_mixed/3 and Proposals.pick_mixed_async/4, preserve source provenance in saved review, and record no winner or agent switch. This subject
stays draft until real-provider and installed Local evidence exists.

```yaml spec-meta
id: agents.proposals_multicam
kind: workflow
status: draft
summary: Authorized live contender work with truthful scheduling and measurements.
decisions:
  - agents.decision.compare_is_multicam
surface:
  - lib/clay/proposals.ex
  - lib/clay/proposals
  - lib/clay/mcp/draft_calls.ex
  - lib/clay_web/live/project/comparison.ex
  - lib/clay_web/live/project/compare.ex
  - lib/clay_web/live/project/talk.ex
  - lib/clay_web/live/project/stage.ex
  - lib/clay_web/live/project/shell.ex
  - lib/clay_web/live/project/parts.ex
  - lib/clay_web/live/project/live/cues.ex
  - lib/clay_web/live/project_live.ex
  - assets/js/studio/multicam.js
  - assets/js/studio/tile_outcome.js
  - lib/clay_web/live/chat/question.ex
  - lib/clay/workpad/drafts/copy.ex
  - assets/js/viewer/index.js
  - assets/js/viewer/stage.js
  - assets/css/multicam.css
  - assets/css/app.css
```

```yaml spec-requirements
- id: agents.proposals_multicam.start
  priority: must
  statement: "Accepted Compare start must show seeded tiles within 420 ms, keep Talk responsive and prevent duplicate starts. Start is refused while the project's own agent turn runs, as agents.proposals.limits requires. Two to four lineup entries retain request, photos, attached project files, default choices and setup errors. Three contenders use Main as the fourth tile; four contenders use four tiles with Main as blink reference. In Grid the last of three tiles spans the bottom row at the others' height, so the stage has no empty cell."
- id: agents.proposals_multicam.shared_camera
  priority: must
  statement: "Grid and Lead must use one shared orbit pose with per-rect projection on the sole renderer. Contenders show active working draft feeds in Main coordinates rather than Main-only chips or a PNG board. A draft or contender card or a print source must pause the stage. Leaving it by any path, including Back to live comparison, must leave Print, keep a repick's Take open, show each contender's working draft as it is then and keep the view the person left: Grid or Lead, the focused contender, blink and Changes only. Lead must give the focused tile more height than each thumbnail. The per-part Take tray must cover no more of the stage than Talk does."
- id: agents.proposals_multicam.tile_source
  priority: must
  statement: >-
    A contender's tile must show its Main under the newest draft that has
    something to show, and its Draft or Main label must name what it shows. A
    draft opened and not rendered yet must leave the tile on the draft before
    it. A draft whose scene doesn't read must show Main.
    A draft part whose colour Clay picked must draw in its Main colour, as a
    Take lands it, so the same part draws alike on every tile.
    A cue that repeats the displayed rows must keep the resident tile and its
    GPU buffers while accepting the new version. A change to Main or the
    comparison mode must still refresh the differences.
    A discarded draft must never be drawn on its tile again, whatever order its
    cues, the discard, a round refresh, a second discard or a reconnect reach
    the page in. A reconnect that replays the turn's cues must leave the tile
    on the draft a fresh payload shows.
- id: agents.proposals_multicam.leader
  priority: must
  statement: "Grid leader changes must only light a tile and never reframe. Entering Lead with Follow leader enabled and no personal hold must select and frame the known leader. Lead must leave at least five seconds between reframes. Every camera input, including Fit and Views, must cancel pending leader framing and hold follow before moving the camera."
- id: agents.proposals_multicam.diff
  priority: must
  statement: "Changes-only must compare content hashes against Main and keep unchanged reference geometry distinguishable without confusing same-ID parts across feeds."
- id: agents.proposals_multicam.blink
  priority: must
  statement: "Blink must name its comparison partner and show Main as the reference for four contenders without a fifth visible view. Its partner picker must be as wide as the partner it shows, not its longest option."
- id: agents.proposals_multicam.phone_admission
  priority: must
  statement: "Phone must offer punch-in/swipe and visible equivalents of Grid, Lead, diff, blink and Take without hover. From 1024 px, where one row cannot hold the round controls, they must wrap rather than cut or hide a control. Resource refusal must offer explicit single-feed/step fallback, never silently exceed CPU/GPU or four-visible-view limits."
- id: agents.proposals_multicam.phone_stage
  priority: must
  statement: >-
    While a round is on the stage of a phone, under 640 px wide or portrait
    under 1024 px, Talk's sheet must rest at peek, so a 390 x 844 phone gives
    full Grid tiles at least 180 px tall and a full Lead tile at least 300 px.
    The person can still raise the sheet with one tap or drag. A send from
    the composer returns it to peek, and a canvas mode used inside the round
    leaves it there. When the round leaves the stage, by a pause, its end or
    Close, the sheet goes back to the detent it had before the round if it is
    still at peek. A wide layout keeps its panel as it is, and a phone turned
    upright during a round drops the sheet to peek.
- id: agents.proposals_multicam.review
  priority: must
  statement: The parent page must reopen an unpicked round that was not ended after reload, keep one round row in chat and update cards and that row on round broadcasts. Round details must open while a proposal of the round runs, and keep the person's own toggle after that. A round broadcast or a History change must refresh only round rows Talk has loaded and never add one out of order. The Multicam controls must carry the round's end control as agents.proposals.screens.end describes. Contender tiles must show the authorized active working draft in Main coordinates. Proposal pages and Tune remain read-only. Chat rows must name model and effort. Chips must retain effort when proposals share a provider and model. Each card must show available pictures, live status and measured results. The count must say how many proposals can be picked, including usable results from failed turns. The all-failed unchanged message must require no winner and no pickable result. Finished unpickable proposals must warn with draft names, an explicit unchanged outcome, unconfirmed Main changes or missing parts. Round details and record measurements must share compact number formatting. Missing measurements must stay unknown and print checks must use words and glyphs as well as colour. An unchanged Main reason must require a finished proposal and an explicit unchanged result.
- id: agents.proposals_multicam.queue
  priority: must
  statement: >-
    Queue UI must report actual scheduler slot/wait state, preserve eight turn
    slots and three global draft render slots with at most two held by contenders,
    release slots on crash and isolate sibling Stop. Finish Score stays in its
    existing queue of two and, in an open round, starts only after the round's
    last contender turn ends.
- id: agents.proposals_multicam.metrics
  priority: must
  statement: >-
    Live usage and latest-copy cheap measurements must retain payer/window/source
    truth and unknown values. Completed first-run measurements remain immutable;
    missing, timed-out and partial measurements must never become zero or pass.
    Pickability, failed-but-usable results and named uncopied drafts must remain
    honest after board replacement.
- id: agents.proposals_multicam.copy_checks
  priority: must
  statement: >-
    Cheap fit/mechanics checks must debounce against the latest contender copy,
    discard stale results and keep full Score finish-only. Live draft cues must
    reach the authorized parent before a copy. Event replacement must work before
    removing polling/card-data reads on activity.
- id: agents.proposals_multicam.whole_take
  priority: must
  statement: "Whole Take must use the existing durable pick engine, reread on confirmation, claim the pick, stop siblings, persist outcome and count a whole win with agent switch default-on. Only success closes the tray and settles Main. Preserve before_revision Undo, Pick undone/Redo, repick conflicts, Save as eval and swept-copy refusals. The shared recovery entry point must also restore or complete persisted partial/mixed journals with no whole winner, while retaining whole-pick winner and agent-switch behavior. The Take tray also offers a distinct per-part source path and composed preview through Proposals.preview_mixed/3 and Proposals.pick_mixed_async/4, without promising a winner or agent switch. Acceptance persists a pending plan identity before preparation; supervised work survives page closure and round broadcasts report completion or recoverable failure. Whole replacement confirmation names a recorded mixed or partial verdict and acknowledges an earlier Undo."
- id: agents.proposals_multicam.tile_outcome
  priority: must
  statement: >-
    Each contender must get one outcome computed on the server: a label, a reason
    and whether Take is open. The stage tile, the card and the count of pickable
    proposals must all read it. A saved round, a pick in progress and a recorded
    pick outside Pick a different one must close Take on every contender, and
    the tile, the cards, the count and every Compare event must read that one
    rule. The picked contender's tile must say it was the pick, unless the
    person undid it or another pick is under way. Where Take is closed, the count must give way to Saved comparison, or
    Picking… while a pick runs. An open question must read Needs your answer
    rather than Ready. A question is open while the contender's chat holds no
    message from the person after it, read when the outcome is built. The
    has_question a turn measured must not decide it, so an answer counts before
    the next turn ends. A failed or stopped turn with changed parts must say how
    many parts are ready to take. A proposal whose changed parts Main also
    changed since the baseline must read Collides with Main, name the first part
    and count the rest, and keep Take closed on the tile, the card and the Take
    tray before confirmation. The proposal page's Pick must close on it too and
    link to the comparison, the only place that offers per-part Take. A recorded
    pick must not count as a collision. While a pick runs, every tile must keep
    Take closed and say so. The
    tile's Take must work on every Talk tab and must not depend on a card button
    being rendered. A closed Take must show its reason as visible text on the
    tile, including on a compact phone tile, and name that text as its
    description for a screen reader. A brief tile (below) may show only the
    start of it. The reason must clear the tile's
    buttons and take its colour from the outcome's tone: Ready in the pass
    colour, a warning or failure in its own, and a contender still working
    neutral. A reason of two sentences must end each in a period. Each block
    of a tile's words must sit on a backing sized to it, so it reads over the
    model in every tone. Each tile must frame its model in the room its words
    and buttons leave: below the words, and above Focus and Take or beside
    them, whichever is larger. Fit in a round frames each tile's model in that
    whole room, so the words never sit on the framed model and the Main tile
    always shows its model. A tile whose words would leave its model less than
    a third of the tile must be brief: one line under a contender's label
    gives its outcome, its status or on a compact tile the start of its
    reason, and the Main tile keeps its label to one line. The label's title,
    Take's description and the Focus view keep the whole text. Grid's tiles,
    and Lead's thumbnails, must frame their models at one scale. Tile text must wrap between words, break a part id only after an
    underscore, and stop at the last whole line that clears Focus and Take, so
    a 390 px phone tile in Grid shows the outcome and the first part it names.
    A contender's label must stay on one line and carry its full text as a
    title, so it never takes the reason's lines. A label too long for its
    tile must name the contender by the short name below and still show
    Leading after it, except where the reason shares the label's line. A contender's tile too narrow
    for a column beside Focus and Take, such as a Lead thumbnail on a phone,
    must be drawn compact at any height and set its reason across the tile
    above them. When no whole line is left between its label and its buttons,
    the reason must share the label's line after a short name for the
    contender: its backend, or for contenders on one backend the label
    segments that differ, less the words they all start with, or the round
    letter when two labels are identical. There the short name keeps the
    label's room and shows whole: Leading is read only to a screen reader, and
    the leader's ring marks the lead.
    Rebuilding the tiles must keep keyboard focus on the same tile's button.
    The Main tile must say Main now, changed since this comparison started
    when Main differs from the baseline, and its label must wrap rather than
    be cut, except on a brief tile, whose label's title keeps it whole.
    During a streamed render of Main the page must check Main when the first
    part lands and when the render settles, not again for each part in between.
    A contender's open question with options must offer those options on its
    card and send the answer to that contender's agent.
- id: agents.proposals_multicam.tile_live
  priority: must
  statement: >-
    Each running contender's stage tile must display its live activity line,
    state pill (LIVE, LEADING, DONE, FAILED or STOPPED), newest note and
    thumbnail when present, and bottom stats bar (parts changed, measured
    checks, measured weight, ticking elapsed clock and live cost) via
    data-live and studio cues independently of mesh payload rebuilds. A
    finished, failed or cancelled contender must show its real failure or stop
    reason within seconds instead of waiting on post-turn measurement or
    showing only an unchanged-design message. Talk must keep a compact live
    Round card visible while a round is open. Property edits (color, transform,
    visibility), copies and removals must update contender tiles without
    waiting for a full render. Reloading a contender feed must keep its last
    valid 3D frame on screen instead of flashing Main, and mesh HEAD
    measurements must run in parallel with URL caching. Multicam must support
    Shift-F (Follow leader), D (Changes only), 1-4 (focus tile) and backtick
    (hold to blink) while ignoring keystrokes in editable fields.
```

```yaml spec-scenarios
- id: agents.proposals_multicam.scenario.tile_outcome
  given: ["A round where one contender finished unchanged with an open question and another ran out of time with ten changed parts, and Main changed those parts after the baseline."]
  when: ["The person looks at the stage tiles on a desktop or a phone, on any Talk tab."]
  then: ["The first tile reads Needs your answer with its reason and a closed Take. The second reads Collides with Main, names the first part and the count, and keeps Take closed. The Main tile says Main changed since the comparison started."]
  covers: [agents.proposals_multicam.tile_outcome]
- id: agents.proposals_multicam.scenario.start
  given: ["A ready lineup with a request and pictures."]
  when: ["The person starts a round, collapses Talk and reloads."]
  then: ["Tiles appear within 420 ms and the active round survives; collapse does not dismiss it and failed setup preserves inputs."]
  covers:
    - agents.proposals_multicam.start
- id: agents.proposals_multicam.scenario.shared_camera
  given: ["Three contenders render divergent draft parts before copying Main."]
  when: ["The person orbits in Grid."]
  then: ["Every tile follows the same pose and each authorized draft visibly updates beside usable Talk."]
  covers:
    - agents.proposals_multicam.shared_camera
- id: agents.proposals_multicam.scenario.tile_source
  given: ["A contender renders a draft, opens a second one and discards the first while the stage is busy loading meshes."]
  when: ["The round refreshes, the socket drops and the page remounts."]
  then: ["The tile never draws the discarded draft again and settles on what a fresh payload shows."]
  covers: [agents.proposals_multicam.tile_source]
- id: agents.proposals_multicam.scenario.leader
  given: ["Leader scores change rapidly in Grid then Lead."]
  when: ["The active leader changes several times."]
  then: ["Grid camera stays fixed and Lead respects the five-second framing gap and hold."]
  covers:
    - agents.proposals_multicam.leader
- id: agents.proposals_multicam.scenario.diff
  given: ["A round includes one changed and one unchanged object per contender."]
  when: ["Changes-only toggles."]
  then: ["Only actual changes are emphasized and reference context remains correctly labelled."]
  covers:
    - agents.proposals_multicam.diff
- id: agents.proposals_multicam.scenario.blink
  given: ["A four-contender round and hidden resident Main."]
  when: ["The person blinks a chosen contender against Main."]
  then: ["The named reference and chosen feed alternate without increasing the visible tile count."]
  covers:
    - agents.proposals_multicam.blink
- id: agents.proposals_multicam.scenario.phone_admission
  given: ["A 390 x 844 phone loads admitted and greater-than-40 MB round fixtures."]
  when: ["The person inspects and chooses using visible controls."]
  then: ["The admitted round is usable and the oversized round clearly offers fallback without allocating beyond limits."]
  covers:
    - agents.proposals_multicam.phone_admission
- id: agents.proposals_multicam.scenario.phone_stage
  given: ["A 390 x 844 phone with Talk at medium and a two-contender round about to start."]
  when: ["The round comes on the stage, the person switches to Lead, sends a message, uses Section, then the round ends."]
  then: ["Talk rests at peek with Grid tiles of at least 180 px and a Lead tile of at least 300 px, stays at peek after the send and the Section, and returns to medium when the round ends."]
  covers: [agents.proposals_multicam.phone_stage]
- id: agents.proposals_multicam.scenario.review
  given: ["A saved round with failed-but-usable results, uncopied drafts and unknown measurements."]
  when: ["The person opens round details, a read-only proposal, or reloads the parent."]
  then: ["Pickability, labels, pictures, failure reasons and unknown measurements remain truthful, with one retained chat row."]
  covers: [agents.proposals_multicam.review]
- id: agents.proposals_multicam.scenario.queue
  given: [Four contenders competing for draft render slots and an ordinary draft.]
  when: [Two contenders render and another caller crashes or stops.]
  then: [Real wait order advances without exceeding three global slots or stopping siblings.]
  covers: [agents.proposals_multicam.queue]
- id: agents.proposals_multicam.scenario.metrics
  given: [Reported plan usage and a follow-up after a completed first run.]
  when: [Live usage changes and a cheap check times out.]
  then: [Payer and source stay reported, unknown stays unknown and first-run measurements remain unchanged.]
  covers: [agents.proposals_multicam.metrics]
- id: agents.proposals_multicam.scenario.copy_checks
  given: [An authorized parent watching contender drafts and two successive copies.]
  when: [The older check completes after a newer copy and activity arrives.]
  then: [Only the latest copy result applies and live progress needs no polling or chat-history reread.]
  covers: [agents.proposals_multicam.copy_checks]
- id: agents.proposals_multicam.scenario.whole_take
  given: ["A whole Take runs while its page closes and a later unrelated revision exists."]
  when: ["The person reloads, undoes, redoes and repicks."]
  then: ["Persisted state and honest verdict survive; failure never appears successful and Undo targets the stored before_revision."]
  covers:
    - agents.proposals_multicam.whole_take
- id: agents.proposals_multicam.scenario.tile_live
  given: ["An open comparison round with running contenders emitting tool, note, usage, property edit, copy and terminal cues."]
  when: ["The person watches the stage tiles, edits or copies occur without a render, and the person uses Shift-F, D, 1-4 or backtick."]
  then: ["Each tile shows its live activity, state pill, note/thumbnail, ticking clock and live cost without rebuilding data-round; property edits and copies land without flashing Main; failures show their real reason; and Talk shows the compact live Round card."]
  covers: [agents.proposals_multicam.tile_live]
- id: agents.proposals_multicam.scenario.bounded_hud_and_league
  given: ["An active comparison round is open while the user orbits and wheels on the canvas."]
  when: ["Repeated wheel ticks arrive after hold is active and the comparisons record loads."]
  then: ["Multicam narrows DOM observation to #multicam-state and #stage-signals, skips redundant HUD rebuilds while already held, and league totals reuse cached undo flags without changing pick accounting."]
  covers:
    - agents.proposals_multicam.tile_outcome
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - agents.proposals_multicam.start
    - agents.proposals_multicam.shared_camera
    - agents.proposals_multicam.tile_source
    - agents.proposals_multicam.leader
    - agents.proposals_multicam.diff
    - agents.proposals_multicam.blink
    - agents.proposals_multicam.phone_admission
    - agents.proposals_multicam.phone_stage
    - agents.proposals_multicam.review
    - agents.proposals_multicam.queue
    - agents.proposals_multicam.metrics
    - agents.proposals_multicam.copy_checks
    - agents.proposals_multicam.whole_take
    - agents.proposals_multicam.tile_outcome
    - agents.proposals_multicam.tile_live
```

Required final evidence remains a real three-provider round where providers are
available, followed by J2's installed Local verification. ExUnit does not prove
provider availability or the later Multicam rendering.

`ClayWeb.Project.Stage`'s moduledoc holds the stage's update model: each event
that moves a contender's tile, and what the payload and the browser hold after
it.

F2 runs comparison_live_test and assets/viewer-test/multicam-check.js on desktop Chromium and phone WebKit (`make viewer-check CHECK=multicam DEVICE=phone`, then `DEVICE=desktop`). The check lays a contender's tile out at each size a phone draws it, for three real Catalog.label/3 pairs on one backend (Opus 5.5 High with Sonnet 5.5 High, Opus 5.5 High with Opus 5.5 Max, GPT-6.1 Sol Medium with GPT-6.1 Terra Medium). It fails when a tile whose reason shares the label's line cuts either contender's short name, when the two labels show no letter past the text they share, or when the reason hides, meets Focus or Take, leaves the tile or breaks inside a word. It also lays the round out at 390 x 844 with the shell's insets for Talk at peek and fails when a Grid tile is under 180 px, the Lead tile under 300 px, or either is drawn compact. With Talk raised to medium, a 167 px stage, it fits the model and fails when a pick under a tile's words, Focus or Take finds a part, or when a tile, Main's included, draws no model. The shell's side, the sheet resting at peek during a round, is `assets/viewer-test/sheet-holds.test.mjs`. `CHECK=multicam-dock` with `ROUND_URL` runs the reach checks on a project page with a completed round. Seeded projections use resident Main while E3 admits actual contender feeds. Provider and installed Local evidence remain separate from the headless checks.

## Shared recovery backend

I2 extends the journal recovery used by Whole Take to accept partial/mixed
verdicts with no whole winner. Whole Take keeps its existing winner, agent-switch
and render-cache behavior. Mixed Take restores or completes the composed input
set from its journal even when the source forks are gone. Its backend contract
lives in `agents.proposals_mixed_pick`; I3 owns verdict presentation.

## Speed overhaul

`Multicam` narrows its `MutationObserver` to `#multicam-state` and
`#stage-signals` (skipping `#viewer` mutations on fallback) and coalesces
`hold()` when already held so wheel ticks during orbit do not rebuild the HUD.
`Proposals.league/2` keeps its existing league accounting with optional undo
caching for `/comparisons`.
