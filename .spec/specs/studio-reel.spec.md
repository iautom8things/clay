# Turn summaries and retained working pictures

B5 registers turn summaries, D4 bounded cue chapters, H1 immutable Local frames,
and H2 seeking, hover, History and legacy chapter detail.

```yaml spec-meta
id: clay.studio_reel
kind: workflow
status: draft
summary: Bounded turn summaries, immutable Local frames and replay retention.
surface:
  - lib/clay/studio/reel.ex
  - lib/clay/studio/reel_retention.ex
  - lib/clay/studio/reel_writer.ex
  - lib/clay/studio/cues.ex
  - lib/clay_web/controllers/reel_controller.ex
  - assets/js/studio/replay.js
  - assets/js/studio/chapter_detail.js
  - assets/js/viewer/index.js
  - lib/clay_web/live/project/talk.ex
  - lib/clay_web/live/history_components.ex
  - assets/js/studio/turn_card.js
  - lib/clay_web/live/chat/turn.ex
  - lib/clay_web/live/chat/pad.ex
  - lib/clay_web/live/chat_components.ex
  - assets/css/chat.css
decisions:
  - clay.decision.reel_keeps_meshes_by_content
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.floating_chat_shell
```

```yaml spec-requirements
- id: clay.studio_reel.record
  priority: must
  statement: "Local replay must append ordered per-turn JSONL and hard-link immutable render_part inodes after atomic publication and before another generation overwrites them. Recording runs in cue admission order in its own writer, off the cue delivery path, and replay readers wait for cues already queued. A render frame names its manifest version; one the writer reaches after a later manifest write replaced that manifest must be kept as unavailable. A stored check keeps its publication pin until the writer has recorded the cue that names it; a check a report on disk owns releases its pin without waiting for the writer. render_done finalizes matrices. Authenticated lazy index/frame routes must preserve ownership and traversal refusals. The index must list turns newest first by when recording began; reading a turn must not move or relabel it. Disk-full/link failure must degrade recording without changing the original tool result. Replay stays outside design/History and hosted."
- id: clay.studio_reel.budget
  priority: must
  statement: "Replay retention must enforce a global 5 GB LRU budget and at most twenty turns per project, count exclusively retained inodes once, preserve active references/recordings and never delete source, export, History or connector artifacts to free space. Pruned data must have an honest unavailable state. Check JSON, collision copies and facet masks share this budget, including current report references. Admission must refuse new check bytes when protected references exhaust the budget. Turn eviction must reclaim sidecars once no retained turn or current report references them. Cue recording and check admission must share one sweep interval: a workspace sweeps at most once per 30 seconds, never on every cue, turn start or check. The interval counts from the end of the last sweep, and a sweep must rest nine times as long as it ran when that is longer. A sweep's cost must follow the replay data, not the workspace: it walks a turn's files again only after that turn recorded, reads reports and journals only in folders that hold check sidecars, and may answer an under-budget sweep with a size bound that never falls below the inode measure. The exception is a check whose bytes would pass the budget the last sweep measured, which must sweep at once. Between sweeps a new turn must still keep its project's turn limit by evicting least recently used turns, whose sidecars the next sweep reclaims. Recording between sweeps may pass the budget until the next sweep, which prunes or truncates the active turn."
- id: clay.studio_reel.turn_summary
  priority: must
  statement: >-
    A turn card must expose at most eight ordered tool summaries in plain words,
    while its active step list opens by default with live concurrent tool calls
    and its nested log retains every raw call. Existing working pictures,
    named drafts, notes and missing-picture detail must remain accessible through
    bounded live chapter chips and a lazy completed counts row opening nonmodal chapter detail.
- id: clay.studio_reel.cue_chapters
  priority: must
  statement: >-
    Talk must derive at most eight ordered cue chapters with status and part
    counts in the browser. Failed tool attempts and retries must remain distinct
    and Main and draft tools must not complete each other. Authorized snapshot
    and continuation pages must reconstruct the same chapters without duplicate
    counts. Render chapters must belong to the initiating tool call even when
    same-feed calls overlap. Settled render generations must ignore late part
    results without adding attempts, including after chapter eviction. Legacy
    cues without call identity may bind only a single pending render tool;
    ambiguous renders must use a separate Build parts chapter. Legacy and hosted
    summaries and lazy picture detail must remain available when no cue chapters exist.
- id: clay.studio_reel.chapters
  priority: must
  statement: "Talk must expose notable cue chapter chips with nested tools and bounded status/count updates. Failed/retried steps stay distinct, seeking works by keyboard and only replay shows a scrubber."
- id: clay.studio_reel.seek
  priority: must
  statement: "Seeking must never write design files or create revisions. Back to live must return to the latest generation even if new parts arrived during replay. Keys must stay scoped to the scrubber; pruned replay needs a clear fallback."
- id: clay.studio_reel.history
  priority: must
  statement: "Talk History index must load lazily and resolve real retained revisions, including old deep links. Restore must be explicit and preserve the existing 100-revision retention and correct Undo; chapter click alone must never restore."
- id: clay.studio_reel.legacy
  priority: must
  statement: "Old tool pictures, notes, options, questions and comments must remain readable in chapter detail with image zoom, names, values, failures and missing-file text/badges. Remove the PNG Drafting area modal only after compatibility works. A 200-item old turn must load lazily without dropping its data."
- id: clay.studio_reel.hover
  priority: must
  statement: "Hovering a chapter must highlight its touched geometry without seeking or changing the playhead. Phone and keyboard must offer explicit chapter activation without hover."
```

```yaml spec-scenarios
- id: clay.studio_reel.scenario.record
  given: ["A source STL is replaced after a part cue, and another recording encounters a link failure."]
  when: ["The old frame is opened through its owner route."]
  then: ["The old bytes and final matrices remain correct; recording failure changes no tool result and a stranger cannot read the frame."]
  covers:
    - clay.studio_reel.record
- id: clay.studio_reel.scenario.budget
  given: ["Several projects share hardlinks and exceed twenty turns plus the global budget."]
  when: ["Retention runs concurrently with a frame read and source rename."]
  then: ["Only eligible replay data prunes with accurate inode accounting; active reads and non-replay bytes survive."]
  covers:
    - clay.studio_reel.budget
- id: clay.studio_reel.scenario.draft_checks
  given: ["Current draft fit and mechanics reports reference immutable checks through authenticated parent routes."]
  when: ["Their completed turn is evicted, then the current reports drop their references."]
  then:
    - Current collision and replay URLs resolve after eviction, including transitive JSON dependencies and draft-relative paths.
    - Unreferenced checks are reclaimed; foreign owners, external URLs, traversal and symlinks cannot retain artifacts.
  covers: [clay.studio_reel.budget]
- id: clay.studio_reel.scenario.turn_summary
  given: ["A turn with more than eight distinct steps and retained or missing pictures."]
  when: ["The person inspects the turn and opens its working material."]
  then: ["The summary stays bounded, the full log retains its calls and picture detail keeps its text and missing-file state."]
  covers: [clay.studio_reel.turn_summary]
- id: clay.studio_reel.cue_chapters.scenario
  given: ["A turn contains phase spam, a failed render, a retry and retained pictures."]
  when: ["The browser consumes live pages or replays a snapshot and continuation."]
  then: ["Both paths show identical bounded chapters with distinct failure and retry; legacy pictures remain accessible."]
  covers: [clay.studio_reel.cue_chapters]
- id: clay.studio_reel.scenario.render_ownership
  given: ["Same-feed scene, measure and two render calls overlap, then old part results arrive after settlement and chapter eviction."]
  when: ["The browser consumes live pages or reloads at any snapshot boundary."]
  then: ["Call identity assigns parts to their producer; old results add no attempts or parts to a pending retry, and eight visible chapters remain bounded."]
  covers: [clay.studio_reel.cue_chapters]
- id: clay.studio_reel.scenario.chapters
  given: ["A turn contains phase spam, tools, an error, retry and real mesh arrivals."]
  when: ["The operator opens Talk and enters a chapter."]
  then: ["Chapters reconstruct identically after reload and the scrubber appears only during replay."]
  covers:
    - clay.studio_reel.chapters
- id: clay.studio_reel.scenario.seek
  given: ["An old chapter is selected while a new live result arrives."]
  when: ["The operator seeks and chooses Back to live."]
  then: ["Main files/History do not change and the newest authorized live geometry appears."]
  covers:
    - clay.studio_reel.seek
- id: clay.studio_reel.scenario.overlapping_replay
  given: ["Measure starts after Build parts starts but before its retained render and part results arrive in the same feed."]
  when: ["The person hovers and opens each chapter, with and without a preceding retained scene."]
  then:
    - Build parts highlights its touched part and opens its retained render through completion.
    - Measure cannot borrow Build's hover target or later frames; it keeps only the preceding scene, if any.
    - Legacy cues without call identity retain the unambiguous render owner.
  covers: [clay.studio_reel.seek, clay.studio_reel.hover]
- id: clay.studio_reel.scenario.history
  given: ["An old History link and a replay chapter refer to different states."]
  when: ["The person seeks, then explicitly restores a revision and uses Undo."]
  then: ["Seeking changes no revision; restore and Undo use real stored baselines."]
  covers:
    - clay.studio_reel.history
- id: clay.studio_reel.scenario.legacy
  given: ["An old turn has option pictures, a note and a missing PNG."]
  when: ["The operator opens its detail and comments on a retained picture."]
  then: ["Names, text, badges, zoom and comment routing survive without a broken image or old modal."]
  covers:
    - clay.studio_reel.legacy
- id: clay.studio_reel.scenario.hover
  given: ["A past chapter names an object whose current generation differs."]
  when: ["The pointer hovers then leaves; the keyboard later activates the chapter."]
  then: ["Highlighting uses the correct identity and leaves playhead untouched until explicit activation."]
  covers:
    - clay.studio_reel.hover
```

```yaml spec-verification
- kind: tagged_tests
  covers: [clay.studio_reel.record, clay.studio_reel.budget]
- kind: tagged_tests
  covers: [clay.studio_reel.turn_summary]
- kind: tagged_tests
  covers: [clay.studio_reel.cue_chapters]
- kind: tagged_tests
  covers: [clay.studio_reel.chapters, clay.studio_reel.seek, clay.studio_reel.history, clay.studio_reel.legacy, clay.studio_reel.hover]
```

Run the B5 named ExUnit files and viewer unit checks. Browser evidence remains
separate from test bindings and does not establish installed Clay Local behavior.

D4 checks: `test/clay_web/live/studio_turn_test.exs` and
`assets/viewer-test/turn-card.test.mjs`. Installed Local and replay presentation remain
with J2 and H2. D4 registers its implemented cue chapter portion separately
from the staged `clay.studio_reel.chapters` seeking contract.

H1 checks real temporary files and inodes in `test/clay/studio/reel_test.exs`
and authenticated routes in `test/clay_web/controllers/reel_controller_test.exs`.
The index lists turns without loading frames, newest first by the time recording
began. Reading a turn refreshes its access time for retention and never moves or
relabels it in the list. Turn data pages at 64 cues. Frame
reads finalize matching generation/hash matrices from render completion and lease
byte URLs for one minute. Whole-turn pruning shares a lock with recording and
active read callbacks. A sweep's admission checks projected journal, metadata and
mesh growth for the cue that runs it. Active recordings survive budget pressure;
when protected turns prevent reclamation, recording stops for that turn and its index and turn data
report `truncated: true`. Existing frames remain readable and Cues keeps returning
the original result. Admission reserves shared mesh bytes before their source
links can disappear. Byte accounting
includes journal/metadata and counts an inode once only when all its links belong
to retained replay. Source, export, History and connector links do not cost replay
space until replay alone retains the inode. Account erasure removes the containing
project directory through the existing retention path. Installed Local evidence
remains with J2.

H2 checks: `test/clay_web/live/studio_replay_test.exs`, `test/clay/history_test.exs`
and headless `assets/viewer-test/replay-check.js` on desktop and phone.
Replay draws read-only retained bytes, buffers the latest live manifest and restores
it on Back to live. It calls no design or History mutation. A missing recording
keeps a visible fallback and Back to live. The History route/event adapter opens
the Talk index; only explicit confirmation restores a real revision.
