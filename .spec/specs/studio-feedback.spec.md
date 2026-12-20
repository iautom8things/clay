# Studio startup and bounded conversation work

B1 registers the startup behavior from the redesign plan. The remaining
feedback requirements stay with their behavior owners. This subject remains
draft until browser, device and installed Local evidence is complete.

```yaml spec-meta
id: clay.studio_feedback
kind: workflow
status: draft
summary: A small shell retains early events and reports actual startup state.
surface:
  - lib/clay_web/components/ui/activity.ex
  - lib/clay_web/live/chat/turn.ex
  - lib/clay_web/live/chat/question.ex
  - assets/js/studio/turn_card.js
  - assets/js/studio/feedback.js
  - assets/js/app.js
  - assets/js/studio_loader.js
  - assets/js/viewer/index.js
  - assets/js/sketch_page.js
  - lib/clay_web/controllers/file_controller.ex
  - lib/clay_web/live/project/stage.ex
  - lib/clay_web/live/project/live/conversation.ex
  - lib/clay_web/live/chat/composer.ex
  - lib/clay_web/live/project/header.ex
  - lib/clay_web/live/project/live/editing.ex
  - lib/clay/chat.ex
  - lib/clay/agent.ex
  - lib/clay/projects.ex
  - lib/clay_web/components/layouts/root.html.heex
decisions:
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.follow_defaults_each_turn
  - clay.decision.floating_chat_shell
  - clay.decision.studio_chunk
  - clay.decision.restore_writer_ordering
```

```yaml spec-requirements
- id: clay.studio_feedback.startup
  priority: must
  statement: >-
    The shell must register viewer events and director studio:state/studio:cues
    before Studio imports resolve, replay
    early pushes in arrival order and discard pending work after destruction.
    Initial manifest and mesh transfers must start before socket join. Prefetched
    STL bytes must feed the existing resource cache without a second transfer.
    A scene push with a URL patch supplies the manifest. A URL patch alone must
    still fetch it. Local
    inline STLs up to eight MiB must use negotiated HTTP compression without
    changing geometry bytes, authorization or cache policy. Downloads and larger
    files must retain the file transport, and in-memory reads must remain bounded. A dead
    project render must load neither conversation nor History. Before Studio
    downloads, startup must show a backdrop or a fully assembled Main snapshot
    for this project, revision, theme and window size. The first visible mesh
    must use a fitted or restored camera even if compilation spans frames.
    Progress must remain until an actual 3D content frame. Use one visible
    indicator, the startup line until the viewer's dock exists (keeping
    #chat-studio-connecting screen-reader-only on dead mount so Connecting does
    not flash twice), then the viewer's own status. An empty model and failed
    import must state their actual state. Open-question option rows must wrap
    long titles across lines rather than clipping horizontally.
    A snapshot must never imply that the socket joined or geometry loaded.
- id: clay.studio_feedback.composer_debounce
  priority: must
  statement: >-
    The composer must debounce text changes by 400 ms, process attachment changes
    immediately and submit the current final text even before the debounce expires.
    Existing offline and uncertain-send delivery rules must remain unchanged.
- id: clay.studio_feedback.draft_persistence
  priority: must
  statement: >-
    Local streamed replies must accumulate without per-delta database writes.
    The first unpersisted delta must schedule a 500 ms flush, with no duplicate
    timer during a burst. Final replies replace the draft. Stop, CLI exit and
    agent termination must flush the latest received text before settling the
    turn. Both viewing tabs and reload must retain the final reply or interrupted
    text and Stop state. A process killed without termination may lose at most
    the unpersisted timer window.
- id: clay.studio_feedback.hot_path_reads
  priority: must
  statement: >-
    Viewing tabs must consume chat_draft text directly without reading the draft.
    Each job tick must replace only its job from the payload without Jobs.list,
    preserving other jobs. Catalog and effective choice data must be computed
    before rendering and reused until project metadata or the catalog changes.
    Project writes must invalidate cached choice data in every viewing tab.
    Quick filament swatch recoloring (quick_color using Clay.Filaments.popular/0)
    and non-scaling bed layout updates (auto_arrange and fit_to_bed via
    Clay.BedArrange) must patch scene.json and out/scene.json without triggering
    an OpenSCAD rebuild when manifest rows already exist.

- id: clay.studio_feedback.queued_turn
  priority: must
  statement: >-
    Live and logged views must use the same stable turn identity. Mid-turn messages
    queue below the active card without splitting it and show truthful delivery states
    (queued, sending, accepted, declined, cancelled, started_next_turn) alongside an editable,
    cancellable pending queue in Conversation. Plain Stop pauses queued messages rather than
    auto-restarting them; explicit Send now (`Clay.Agent.send_queued_now/2`) or a natural turn
    completion starts the next queued message one at a time. Replies to an open question
    must answer it immediately, including option picks, while keeping the current
    turn open. Picked replies retain a visible queue receipt without a duplicate
    reply bubble. Question state, visible rows, picks and receipts must agree after
    reconnect. A recorded start identifies
    the messages consumed by the next turn. Stop duration, late pictures on their
    original turn and payer/window/source usage disclosures must survive reload.
    Draft-only work shows named pending badges and Take. Take explicitly requests
    the agent to copy those parts, through the existing message path, until H4
    implements direct user landing.
- id: clay.studio_feedback.ack
  priority: must
  statement: "Every measured tap must produce a painted pressed, selected or pending state in less than 100 ms. A delayed spinner must not stand in for acknowledgement."
- id: clay.studio_feedback.pending
  priority: must
  statement: >-
    Pending controls must prevent duplicate jobs and show Still working/Retry
    after eight seconds without progress. Only a change in that job's stage or
    fraction restarts its timer. Retry must respect the
    existing operation identity. Reconnecting must disable server actions.
    Creating a part must publish its source and scene under the shared writer
    discipline before the page starts its render, with writer locks released
    before rendering.
- id: clay.studio_feedback.reconnect
  priority: must
  statement: "Only ordinary composer messages may queue offline. An uncertain Send must never replay automatically. The composer must debounce 400 ms, flush final text on submit and process attachment changes immediately; streamed text must persist every 500 ms with final, Stop and crash-safe flushes."
- id: clay.studio_feedback.bounded_updates
  priority: must
  statement: >-
    Local phase activity must use the cue delivery channel coalesced to at most
    two phase updates per second per feed and cause no turn stream reinserts. Active turns must default
    their step list open and stream independent concurrent tool calls (with call
    ID, tool name, args preview, elapsed time, and pass/fail state) through the
    lightweight turn:activity channel. Antigravity call_mcp_tool calls must unwrap
    to their human Clay tool name, internal .../mcp/<server>/*.json and
    .../mcp/<server>/instructions.md schema read_file calls (under cli-gemini,
    .gemini, .antigravity, or shortened mcp paths) must be suppressed from Talk
    and stage captions while keeping real project files like project.json or
    .clay/scene.json visible, file reads must use a
    read phrase rather than "Worked on it", and consecutive un-acted agent-switch
    status divider pills must coalesce to the latest switch. Accumulated tool,
    narration and picture updates must coalesce onto one pending timer with
    at least one second between ordinary turn inserts. Initial and terminal
    lifecycle boundaries must settle immediately and terminal settlement must
    cancel the pending insert. Socket state must retain no cue event history.
- id: clay.studio_feedback.question_closes
  priority: must
  statement: >-
    The open question card must offer Dismiss, which closes it unanswered and sends the agent nothing. A typed
    reply answers it, and the start of the next turn closes a question nobody answered. Every viewing tab and a
    reload must agree: the transcript shows a dismissed question as Dismissed and a passed one as Not answered.
```

```yaml spec-scenarios
- id: clay.studio_feedback.scenario.startup
  given: ["A cold project page, delayed Studio import and early scene/show pushes."]
  when: ["The import resolves, or navigation destroys the page first."]
  then:
    - Live pushes replay once in order only on their own page. Dead mount omits history.
    - A matching preview stays in place until the first framed draw clears progress.
    - When the view changes or storage fails, the backdrop remains available.
  covers: [clay.studio_feedback.startup]
- id: clay.studio_feedback.scenario.burst
  given: ["A running Local turn and two viewing tabs."]
  when: ["The agent emits 100 deltas and 100 job ticks, then finishes or stops."]
  then: ["Reads and writes remain bounded; both tabs and reload retain the final state."]
  covers: [clay.studio_feedback.draft_persistence, clay.studio_feedback.hot_path_reads]
- id: clay.studio_feedback.scenario.final_characters
  given: ["A person types faster than the 400 ms debounce."]
  when: ["They attach a file or immediately press Send."]
  then: ["Attachments update immediately and Send includes the final characters."]
  covers: [clay.studio_feedback.composer_debounce]

- id: clay.studio_feedback.scenario.queued_turn
  given: ["A running turn with queued text, partial usage and a late picture after Stop."]
  when: ["The operator reloads after Stop and the queued request starts."]
  then: ["The original card retains its identity, duration, picture and honest usage. Queued text stays below it and its receipt identifies the next requested turn."]
  covers: [clay.studio_feedback.queued_turn]
- id: clay.studio_feedback.scenario.queued_question_reply
  given: ["An open question while the current CLI is still running."]
  when: ["The person replies through the composer or clicks an option, then reconnects before the CLI settles."]
  then: ["Both views show the answered question, the same picked state and visible rows, one still-running card and the queue receipt. When the next requested turn starts, the receipt changes in both views and remains after reload."]
  covers: [clay.studio_feedback.queued_turn]
- id: clay.studio_feedback.scenario.ack
  given: ["A connected shell with an action whose server response is delayed."]
  when: ["A trusted pointer taps the action."]
  then: ["Trace and filmstrip show acknowledgement under 100 ms while the job remains pending."]
  covers:
    - clay.studio_feedback.ack
- id: clay.studio_feedback.scenario.pending
  given: ["A slow job and then a disconnected socket."]
  when: ["The person taps repeatedly. The job advances, then stalls for eight seconds."]
  then: ["One job exists. The watchdog offers recovery only after the stall. Disconnected actions cannot be sent."]
  covers:
    - clay.studio_feedback.pending
- id: clay.studio_feedback.scenario.reconnect
  given: ["A person types final characters and presses Send as the socket drops."]
  when: ["The page reconnects after an uncertain acknowledgement."]
  then: ["The final text survives and the page does not silently resend; non-composer actions never queue."]
  covers:
    - clay.studio_feedback.reconnect
- id: clay.studio_feedback.bounded_updates.scenario
  given: ["A running requested turn emits one hundred phase updates and a tool burst."]
  when: ["The page consumes activity and tool messages and then the turn ends."]
  then: ["Phase produces no inserts, tool inserts remain bounded and terminal state cancels pending work."]
  covers: [clay.studio_feedback.bounded_updates]
- id: clay.studio_feedback.scenario.question_closes
  given: ["An open question in two tabs, then one asked after a queued message that waits for the next turn."]
  when: ["The person taps Dismiss on the first, and the next turn starts under the second."]
  then: ["Each card closes in every tab and after reload. The transcript shows Dismissed and Not answered rows, and Dismiss queued no message."]
  covers: [clay.studio_feedback.question_closes]
- id: clay.studio_feedback.scenario.fast_style_and_delta_streaming
  given: ["A connected project page has a rendered scene manifest and receives streamed tokens, partial renders, style-only edits and bed-layout edits."]
  when: ["Tokens stream, partial manifests arrive during a render, and the user edits part color via quick_color or arranges parts on the bed."]
  then: ["Draft deltas flush via chat:draft_delta without full-text re-renders, streaming partial manifests skip printability mask hashing until settle, and quick_color or non-scaling bed layout updates patch scene.json and out/scene.json without starting an OpenSCAD rebuild."]
  covers: [clay.studio_feedback.hot_path_reads, clay.studio_feedback.bounded_updates]
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_feedback.queued_turn
    - clay.studio_feedback.startup
    - clay.studio_feedback.composer_debounce
    - clay.studio_feedback.draft_persistence
    - clay.studio_feedback.hot_path_reads
    - clay.studio_feedback.ack
    - clay.studio_feedback.pending
    - clay.studio_feedback.reconnect
- kind: tagged_tests
  covers: [clay.studio_feedback.bounded_updates]
- kind: tagged_tests
  covers: [clay.studio_feedback.question_closes]
```

B2 registers its portions of planned reconnect and bounded_updates here. D4 registers phase handling and bounded tool-boundary Talk updates. B4 owns the remaining
offline controls. Run the B2 focused chat, agent and turn activity tests, then
walk through fast typing, immediate Send and Stop with two tabs.

Run `node --test assets/viewer-test/studio-loader.test.mjs` and
`mix test test/clay_web/live/studio_mount_test.exs test/clay_web/live/stopped_turn_live_test.exs`.
Run the A1 cold/warm harness, reload and navigate away during import. Capture
screenshots and video on desktop and 390 x 844 in both themes. Repeat absent
and matching-theme poster cases. Actual iPhone and installed Clay Local evidence
remain required; a test tag does not establish those checks.







## B4 shell registration

B4 extends acknowledgement and pending behavior across the floating shell. Retry reconnects and reads existing operation state without replaying a mutation.

## B5 turn registration

B5 records turn boundaries and consumed request IDs. Old logs retain their
consecutive-activity fallback. Run the named turn_activity_live, stopped_turn_live,
chat_components and agent_usage tests. The bounded summary is registered as
clay.studio_reel.turn_summary. D4 and H2 still own cue chapters and replay.

D4 checks: `test/clay_web/live/studio_turn_test.exs` and
`assets/viewer-test/turn-card.test.mjs`. Installed Local and durable replay remain
with J2 and H1/H2. D4 registers its implemented cue chapter portion separately
from the staged `clay.studio_reel.chapters` seeking contract.

## Speed overhaul

`Conversation` buffers incoming `{:chat_delta, chunk}` tokens and flushes them
every 60 ms via `chat:draft_delta` without re-rendering `@draft`. `Editing`
applies style-only edits (`color`, `visible`, `name`) by saving `scene.json`
and patching `out/scene.json` via `Assembly.patch_manifest_style/3` without
triggering OpenSCAD rebuilds or `rendering: true`, and skips heavy
scene/params/printability refreshes on streaming partial manifests until settle.
`installFeedback` ignores non-pending mutations inside `#viewer`.
