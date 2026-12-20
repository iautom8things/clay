# Ordered studio cues

D1 defines delivery and D2 produces real local work. Contender lifecycle,
usage and durable replay remain with F1 and H1 in the redesign plan.
This subject stays draft until the installed Local and real-turn checks run.

```yaml spec-meta
id: clay.studio_cues
kind: workflow
status: draft
summary: Authenticated work cues with bounded delivery and recovery.
surface:
  - lib/clay/studio
  - lib/clay/assembly.ex
  - lib/clay/assembly/stl.ex
  - lib/clay/agent.ex
  - lib/clay/workpad.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/mcp/tools/workpad.ex
  - lib/clay_web/controllers/file_controller.ex
  - lib/clay_web/live/project/live/cues.ex
  - lib/clay_web/live/project_live.ex
decisions:
  - clay.decision.test_suite_budgets
  - clay.decision.person_takes_to_main
  - agents.decision.compare_is_multicam
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.follow_defaults_each_turn
  - clay.decision.turns_are_broadcasts
  - clay.decision.draft_cues_reach_the_page
```

```yaml spec-requirements
- id: clay.studio_cues.usage
  priority: must
  statement: >-
    Local reported usage must emit at most once per five seconds per turn without
    changing payer, plan window, pricing source or unknown values. Terminal saved
    measurements retain the final report independently of that live cadence.
- id: clay.studio_cues.envelope
  priority: must
  statement: >-
    Each admitted cue must include authenticated parent project/feed identity,
    turn and render generation, per-turn sequence, monotonic at_ms, kind, targets
    and result. Sequence must preserve admitted producer order across reconnect
    and across feeds in one turn. Coalesced phase receives a sequence only on admission.
    Local tool lifecycle and its render cues must share a generated tool_call_id,
    bounded to 128 bytes, without accepting an identity from tool arguments.
    Standalone renders may omit it. Call identity must not cross projects,
    feeds or turns, and its process scope must restore after an exception.
- id: clay.studio_cues.owner_bridge
  priority: must
  statement: >-
    Only an authorized scope may subscribe to studio:<project-id> or publish
    on its Main and existing draft feeds. An authorized parent page may also subscribe
    to its open round's contender projects and their existing draft subfeeds.
    Geometry cue pages for a contender must carry its current Main manifest and
    separate snapshots of the named existing draft feeds after authorization,
    including copy cues and scene-mutating tool completions (update_object,
    remove_object, copy_objects, pin).
    A draft snapshot replaces that draft's objects, including removals, so a feed
    switch cannot carry geometry from the previously displayed draft.
    Closing or picking the round must remove these subscriptions. A supplied project or foreign feed ID
    must not replace that identity. Persisted ownership must be checked before
    delivery and a revoked subscriber must stop receiving private cues. Removed
    drafts must be omitted from subsequent delivery. The parent page must drop a
    contender's cues for a draft that is gone or being discarded when it handles
    the page, not only when the page is sent. Subscription handles must
    belong to their calling process and be removed when that process exits.
    Producers must resolve their parent and open draft against persisted ownership
    and the draft directory. Draft cue file URLs must use the authorized parent
    route, never the hashed draft key as a parent job or chat identity. The director
    must accept only the current authorized page turn and feed generation when
    selecting a live target; historical recovery pages must not move a live camera.
    Adding upload queue events, export_unsliced, Color Simplify events, and stage polish events
    (quick_color, stage_printer, auto_arrange, fit_to_bed) to ProjectLive event
    routing must preserve cue event ownership (studio_ack, studio_resume) and
    guard order.
- id: clay.studio_cues.per_object
  priority: must
  statement: >-
    Real render_part events must publish as unordered object work completes,
    before final PNG/render_done when possible. A cached part still sends its
    cue. Only a changed row may trigger a partial scene. Every render still
    publishes its settled scene. Local must mark work in progress on disk before
    evaluating parts so a page closed before the first change can recover on
    reload. The marker alone must not trigger a viewer update.
    Plugin input checks and export settings with
    unchanged geometry must leave the displayed model still while the job reports
    progress. Rows include raw STL SHA-256 h
    and matching gzip on Local. Local viewer URLs must name immutable meshes by
    this hash so a later render cannot replace bytes already on screen.
    Local must serve each Main or draft scene manifest from one open file
    without caching it, even when a render replaces the file mid-response.
    Hosted renders retain mutable STL URLs and regular checkpoint files without
    these local transport assets. Anchored clay_box dependents wait as ghosts until settled
    transforms exist. A new render generation must exceed the feed's persisted
    generation even after a BEAM restart resets the runtime counter.
    Failed work retains labelled last-good geometry; existing
    cache/adoption keys remain valid. Local phase, tool start/end/error, sheet,
    render start/part/done, check, note, measure, look, ask, copy, reply and stop cues must come
    from the corresponding production operation. A person-stopped turn must always emit
    turn_stopped and never turn_completed across every local backend and stop path. post_note remains a callout,
    never a tool step, and anchored note cues render as pinned stage callouts.
    Measure cues carry endpoints, part targets, and mm values for 3D dimension overlays;
    look cues carry camera focus and view label for the Agent View indicator. A sheet cue may carry owned URLs for validated structured data
    and the original agent PNG only after both files exist. The structured data must
    stay outside the bounded envelope. Check producers must also publish authenticated
    pointers to finite measured inputs outside the bounded envelope, retaining
    checked geometry hashes and explicit unknown state when inputs are unavailable.
    Producers must report refused lossless publication by logging it. A refused
    or slow cue must not fail or stall the tool, render or agent turn that
    produced it: a publisher waits at most five seconds for admission, and the
    agent process publishes without waiting. The server must refuse a publish it
    reaches after a deadline set a tenth of the wait before its publisher gives
    up, so a publisher that timed out is not admitted later unless the server
    stalls through that tenth. The copy and ask facts that follow
    a completed tool must carry the generation their feed is on when they publish.
    Completed update_object, pin and remove_object cues carry lightweight
    non-geometry patches or removed ids, and copy cues carry source, target,
    rename and removal metadata so contender tiles update without waiting for a
    render.
- id: clay.studio_cues.bounded
  priority: must
  statement: >-
    Delivery must forward at most 15 cue envelopes per second per subscription
    and coalesce phase at two per second per feed. Admitted terminal and part
    rows in retained turns must remain lossless in ordered batches of at most 64
    rows, advancing through every retained turn in project order. Slow consumers
    must hold at most one unacknowledged page. Cue storage, payload sizes, pending
    phases, subscriptions and retained turns must be bounded. Subscription admission
    must default to 256 handles, reject the next handle with backpressure and allow
    an injected lower cap without raising that default. limits must report the
    enforced subscriber cap alongside the row, byte and page limits. Capacity must return
    explicit backpressure before accepting a lossless row. An active turn must
    reserve termination capacity within the hard 4096-row and global 16 MiB limits.
    Completed turns must retire whole under byte, turn or project pressure so
    publication can recover; active turns must not retire. Empty journal projects
    must release their slots. Large cue lists must stay outside socket assigns.
    Admission must not wait on replay disk work or on the replay retention lock.
- id: clay.studio_cues.recovery
  priority: must
  statement: >-
    Reconnect must provide an authorized paged snapshot or continuation of a known
    cursor, detect gaps and duplicate envelopes, and discard stale render
    generations. Snapshot and continuation must agree on terminal state. Unknown,
    expired or ahead-of-stream cursors must restart a snapshot. Older-generation
    non-phase chapter facts must remain available in a separate bounded page field
    without reaching current geometry or director consumers. Browser resume
    must use Delivery's accepted cursor on its existing authorized subscription
    and never start work. Moving to the next retained turn must continue without
    a reset; a retired turn cursor must receive an explicit replacement snapshot.
    Browser acknowledgements must not wait for journal disk work or block the
    LiveView. Queued acknowledgements must retain subscriber ownership, exact
    cursor validation and the single unacknowledged-page bound.
```

```yaml spec-scenarios
- id: clay.studio_cues.scenario.h4_preservation
  given: ["A selected draft has an admitted render and retained cues."]
  when: ["The person discards it while late render messages arrive."]
  then: ["The page falls back to Main; late messages and a new stale render cannot recreate the draft, while retained replay remains readable."]
  covers: [clay.studio_cues.owner_bridge]
- id: clay.studio_cues.scenario.usage
  given: [A contender reporting plan usage repeatedly during its turn.]
  when: [The five second boundary passes and the turn ends.]
  then: [Only the admitted live samples publish and final saved usage remains truthful.]
  covers: [clay.studio_cues.usage]
- id: clay.studio_cues.scenario.per_object
  given: [Three objects finishing out of order and an object pinned to a box-derived anchor.]
  when: [The first real STL publishes before a slow sibling and the final PNG.]
  then:
    - The first part arrives early with its raw hash and matching gzip. Dependent poses wait for settlement and failures retain labelled last-good geometry.
    - Repeating the render unchanged delivers every part cue and only the settled scene.
  covers: [clay.studio_cues.per_object]
- id: clay.studio_cues.scenario.envelope
  given: [Two generations and Main and draft work in one turn.]
  when: [The producer submits phase and lossless rows.]
  then: [Admitted rows identify their source and generation with ordered sequence and nondecreasing at_ms.]
  covers: [clay.studio_cues.envelope]
- id: clay.studio_cues.scenario.owner_bridge
  given: [Two tenants with private projects and drafts.]
  when: [A foreign caller requests a feed or persisted ownership changes.]
  then: [Foreign subscription and publication fail and the old page receives no private continuation.]
  covers: [clay.studio_cues.owner_bridge]
- id: clay.studio_cues.scenario.bounded
  given: [One hundred completed parts amid phase spam and a stalled tab.]
  when: [Subscribers acknowledge ordered pages and the journal reaches capacity.]
  then: [Every admitted part and terminal row arrives within the rate cap and rejected rows return backpressure.]
  covers: [clay.studio_cues.bounded]
- id: clay.studio_cues.scenario.capacity_recovery
  given: [A full active turn and completed journals at the byte or project limit.]
  when: [The producer terminates the active turn and retries new work.]
  then: [Termination is admitted within the hard caps and whole completed turns release capacity without retiring active work.]
  covers: [clay.studio_cues.bounded]
- id: clay.studio_cues.scenario.retained_turns
  given: [Two watching tabs and three retained completed turns.]
  when: [One tab holds its first page until the third turn completes.]
  then: [Acknowledging the first turn delivers the second and third turns in order without a reset.]
  covers: [clay.studio_cues.bounded, clay.studio_cues.recovery]
- id: clay.studio_cues.scenario.rejected_resume
  given: [A routed page and a snapshot spanning more than one delivery page.]
  when: [The browser requests a cursor ahead of the stream.]
  then: [The page applies the accepted replacement snapshot and acknowledges each page before receiving later cues.]
  covers: [clay.studio_cues.recovery]
- id: clay.studio_cues.scenario.recovery
  given: [Two watching tabs and a superseded generation.]
  when: [One tab stalls and resumes while another reconnects and a duplicate or gap arrives.]
  then: [Both rebuild the same current terminal state without stale geometry or duplicate effects.]
  covers: [clay.studio_cues.recovery]
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_cues.usage
    - clay.studio_cues.per_object
    - clay.studio_cues.envelope
    - clay.studio_cues.owner_bridge
    - clay.studio_cues.bounded
    - clay.studio_cues.recovery
```

Run `MIX_TEST_PARTITION=d1 mix test test/clay/studio/cues_test.exs test/clay_web/live/studio_cues_test.exs`.
The final headless two-tab browser trace must show snapshot and ordered continuation
on a disposable project. J2 still owes the installed Local check. This volatile
journal is not the durable replay archive. The remaining owner_bridge fork, round
closure clauses stay staged for F1. D4 owns Talk diff cadence.

D2 also runs `test/clay/studio/render_cues_test.exs`, `test/clay/assembly/adopt_test.exs`
and `test/clay_web/controllers/file_controller_test.exs`. Event names retain D1
compatibility: part_completed is render_part, render_completed is render_done.
The foundation bridge publishes partial manifests for the selected feed while
ordered cues reach every authorized subscriber. Resident GPU feeds belong to E3.

D4 preserves older-generation non-phase chapter facts in `chapter_cues`, separate
from the current-generation `cues` used by geometry and the director. Both lists
together contain at most the original 64-row page. Authorization, sequence and
acknowledgement apply to both. Reconnect can therefore reconstruct earlier
failures, retries and counts without replaying old geometry.

## G1 structured drawings

A sheet cue can carry authenticated pointers to its validated structured drawing
and original agent PNG after both files exist. The bounded cue stays below 8 KiB;
shape and label data lives in the owned file instead of enlarging the envelope.
The usual recorded-picture cue still follows its durable pad_item. A real
part_completed identity must match a successfully loaded STL before registration.
The shared Workpad.run/3 dispatch preserves post_note and its owned anchor checks.
