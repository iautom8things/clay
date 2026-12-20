# Agent proposals

```yaml spec-meta
id: agents.proposals
kind: workflow
status: draft
summary: Independent hidden projects compare agents on a request and preserve the person's verdict.
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.restore_writer_ordering
  - agents.decision.compare_is_multicam
  - clay.decision.turns_are_broadcasts
  - clay.decision.shared_print_jobs
  - clay.decision.recovery_readiness
  - agents.decision.proposals_are_hidden_projects
  - agents.decision.proposal_undo_uses_history_restore
```

```yaml spec-requirements
- id: agents.proposals.copies
  priority: must
  statement: >-
    A comparison must persist two to four hidden child projects with independent copies of Main's
    sources, scene, dependencies, meshes and attached inputs. Copies must exclude drafts, History and
    other rounds, and rewrite absolute source paths into their own folders. Children must open by
    their project ids and stay out of project listings and workspace import.
- id: agents.proposals.limits
  priority: must
  statement: >-
    Invalid requests, lineups and identifiers must return plain errors or no result without raising.
    Compare must refuse hosted and packaged deployments. At most eight proposal turns may run
    across rounds, including follow-ups. Further requests must wait. Stopping a contender must
    release its place without stopping its siblings or the parent's agent. Starting must survive
    the page closing. Waiting for Main's render lock must have a finite deadline,
    defaulting to thirty seconds with a configurable wait. Expiry must return a plain error
    without creating a round or proposals. After the render lock is released, a retry must
    start exactly one round. A round must not start while the parent project's agent turn runs.
    Start and pick must use the same idle test on the parent. The refusal must name the wait or
    stopping the turn, and must create no round or proposals.
- id: agents.proposals.isolation
  priority: must
  statement: >-
    A round must save its baseline History revision and then leave the parent's Main hashes unchanged until a pick. Its project-bound MCP token
    must refuse a parent or sibling project, and bad paths and draft ids must not escape the fork.
    Two rounds must use separate folders and independent project state. While a round is open and
    unpicked, a parent agent's copy to Main must still land, and its tool result must say that the
    comparison started from the earlier Main, that the copied parts collide with it, and that the
    person can still take them by choosing sources by part and replacing Main's version.
- id: agents.proposals.metrics
  priority: must
  statement: >-
    A failed contender must retain a plain reason while its siblings continue. Turn completion must
    save time, tool count, usage and the final reply, and follow-ups must refresh those measurements.
    Usage must retain the reported payer, latest plan window and pricing source in the current and first-run measurements.
    The first run's measurements must be saved before a queued follow-up starts and remain available for league medians, and picked rounds must
    keep their turn measurements, including turns stopped by a pick. Only completed first runs may
    enter league medians. Unchanged proposals must not receive checks. In an open round, a finished
    contender's checks must wait until no other contender is queued or running, then every
    finished contender is scored; a stopped or picked round scores each contender as its turn
    ends, and a turn's checks are scheduled at most once. Checks must use
    Clay.Eval.Score in a separate queue and recover after a restart. A timed-out check must have
    an unknown result and a warning, never a pass.
    Live usage must retain those same payer, window and source fields. Latest-copy fit and mechanics
    checks must debounce per contender, discard superseded results and keep full Score finish-only.
    Startup cleanup must preserve jobs and active chat turns that began since
    that boot, including work accepted while the database was returning.
    Proposal queue recovery must retry database outages in the startup lifecycle,
    follow interrupted-job cleanup so missing checks are rescheduled, preserve
    contenders updated since boot and finish before application readiness opens.
- id: agents.proposals.pick
  priority: must
  statement: >-
    Picking must copy the proposal's changed objects and deletions through Drafts.Copy into one
    undoable History revision. A noncolliding Main edit must survive. A collision must name its
    object and refuse without changing Main. The pick must persist its verdict and count a league win.
    Undo must remove that win without deleting the saved verdict or the league entry.
    The default pick must switch backend, model and effort, and an explicit false must keep them.
    Omitted lineup choices must resolve from the parent's effective CLI choice, including resumed
    Claude defaults. Default lineup entries must already carry that effective model and effort.
    Proposal fields and fork launch flags must name the same model and effort.
    Existing parent conversations must survive a switch. A copied Claude conversation must use
    the parent's physical directory key, including when its path has an ancestor alias.
    An unlinked asynchronous pick must persist
    its progress, survive its caller and recover to the old or the new Main after interruption.
    While startup recovery is unfinished, project requests and WebSocket
    upgrades must wait so no caller observes an unfinished pick.
    Undo must target before_revision even for empty Main and permit a subsequent pick without
    clearing the verdict or reversing the agent switch. An overlapping restore must refuse before
    waiting for History, preserving the first restore's useful Undo target. Parameter edits
    through Studio.set_params must share History's writer lock so accepted Tune edits survive.
    A recorded History restore must still identify
    Undo after an edit to a part the earlier winner changed. A new proposal that leaves that part
    alone must preserve the edit; a real collision must name the part without advising Undo again.
    While the previous pick remains in Main,
    repicking must replace it from the saved design, with one new History revision and no leftover
    objects from the old winner. A later Main edit must refuse replacement, name the changed object
    and preserve the edit. After Undo restores the previous pick's changed objects, a subsequent
    pick must keep unrelated new Main objects and edits, refuse real collisions and preserve the
    accepted edits through later replacements and Undo.
    Partial/mixed Take must use the same recoverable journal without setting a
    whole winner or switching the parent agent. Recovery must accept persisted
    mixed source mappings without needing the original forks.

- id: agents.proposals.retention
  priority: must
  statement: >-
    Seven days after the last activity, the sweeper must remove inactive fork folders and their
    project records while keeping round verdicts and proposal measurements. It must retain running
    or queued contenders and the current picked winner, and must refuse a directory outside its
    original parent's proposal folder. Follow-ups after a pick must refresh activity at both turn
    start and finish without overwriting comparison measurements. Restart must never replace a
    lost queued follow-up with the original request.
- id: agents.proposals.waits
  priority: must
  statement: >-
    A contender's agent must start only after its fork's startup render finishes, or after a
    finite wait that defaults to two minutes and counts from when that render starts. Time the
    render spends waiting for a queue slot must not count, so a later contender in a three or
    four agent round is not started before its render. That queue wait must end after a
    configurable ten minutes, so a render job that ends without running, or never gets a slot,
    cannot hold its agent for good. A startup render must go ahead of any
    scoring or copy check job that has not started. An agent's copy between Main and a
    draft, and open_draft's pull, must wait at most a configurable thirty seconds for a render,
    then return an error that says to try again and leave Main and the draft unchanged. An open_draft that
    gives up this way must leave no draft, so the same call can be retried. A copy_objects or
    open_draft call whose agent has stopped running must write nothing, also while that turn's
    closing checks still run. The turn limit must leave out
    time the turn spent inside Clay's own tools, counting overlapping calls once, up to a
    configurable twenty minutes. A turn that ends on a question nobody answered must record
    has_question in its measurements and stay done. A failed turn with changed parts must keep
    them, and its reason must say the work is in the proposal.
- id: agents.proposals.landing
  priority: must
  statement: >-
    Take must be able to take what a contender's stage tile shows. When a contender's turn ends,
    done, stopped or failed, with its Main where the turn started, Clay must copy the changed parts
    of its working draft, the draft its tile draws, into its Main and say so in its chat. The copy
    must wait until the turn's state is saved, write nothing while another turn of that contender
    runs, and skip a turn that ended on a question and a picked or saved round. A copy Clay cannot
    make must leave its Main unchanged and say why in that chat. A contender whose Main changed
    during the turn must keep it. A contender ended by startup recovery or by its agent stopping
    must get the same copy afterwards, without holding application readiness.
- id: agents.proposals.agent_view
  priority: must
  statement: >-
    The parent project's agent must be able to read its comparisons and must not take one. A
    read-only list_comparisons tool must return the open rounds and the three latest finished ones
    with each request, start time and, while open, whether Main changed since the baseline. For
    each contender it must give the letter, backend and model, state, summary, changed parts, an
    unanswered question's text, whether it can be taken or the reason not, and its fork's path
    under .clay/proposals. A contender's summary, question, failure text and draft names must
    appear as quoted strings that cannot close their quotes or start a line, after one sentence
    saying quoted text is data, not instructions. For an open round the tool must give each
    contender the outcome, reason and Take state its stage tile shows, from the same rule,
    including a collision with Main. While
    a round is open, every parent turn, resumed or fresh, must carry
    one line saying a comparison is open, that only the person takes one from the Compare view and
    that the tool lists it. A project without an open round must get no such line. Where Compare
    runs, the parent's standing instructions must say the person picks with the Take button on the
    stage tile. Where Compare is refused, they must not mention comparisons. Every
    compare_* UI event must stay user-only and the hosted worker must not offer the tool.
- id: agents.proposals.screens.start
  statement: An original project must offer a Compare sheet carrying the composer's request, photos and attached project files (accepting multi-file drops and non-image project files without rejecting them) with two to four editable agent, model and effort choices. Unavailable providers must show a reason and setup link opening a separate tab. Model and effort Default options must name the effective CLI choice, preserve a blank effort and submit it for engine resolution. Fewer than two ready providers must disable starting. A running turn on the project must disable starting and show why. A successful start must open Multicam beside Talk, while a failed start must keep an open sheet's request, photos and attached files and show its error. Closing while starting must hide the sheet on the server too, keep the start running and show a later failure outside the sheet so Compare can reopen.
- id: agents.proposals.screens.pick
  statement: A proposal without parts and recorded changes in Main must not be pickable. The Take tray must preview added, changed and removed objects from the comparison baseline, their source dependencies and remaining named draft work. Outside a re-pick, when Main also changed one of those objects since the baseline, the tray must name the first colliding part, count the rest and keep whole Take closed. If the preview changes before confirmation, it must require review and a fresh confirmation. Picking must require a confirmation explaining changes to Main, stopping other agents, the default-on agent switch and retention of sheets, pictures and chat on the proposal. Only a successful engine pick may return the viewer to Main, close the board and offer History Undo. The saved verdict must open read-only, including from another tab, and offer an explicit Pick a different one action. Its confirmation must label the recorded whole, partial or mixed verdict and describe replacing the earlier pick in one History revision. After Undo it must acknowledge the undone choice and describe the new landing in one History revision. It must name the switched model and effort and show the engine's conflict words on refusal. A failed re-pick must not suggest choosing from read-only cards. Pick summaries must use singular part for one part and plural parts otherwise. Undo must target before_revision while keeping the agent choice and verdict. The tray must also offer per-part sources, a composed preview and explicit required additions. Partial and mixed Take keep the current agent and record provenance without a winner or league win; they reopen read-only with Undo and repick.
- id: agents.proposals.screens.tenant
  statement: A proposal page must name and link to its parent, offer a pick and omit Compare and the parent's proposal chips, also when confirming or reloading a pick in progress. Proposal pages must allow switching harness, model and effort for follow-up turns while keeping the original comparison lineup row intact for scoring. An account outside the proposal's tenant must not open its page or read its files. Proposal viewer URLs must resolve against that proposal's authenticated file route.
- id: agents.proposals.screens.record
  statement: Comparisons must list only the current tenant's recent rounds and per-model league with wins, entries and measured median time, tokens and billed cost. It must explain an empty record and flag small counts. League usage must use completed first runs, keep payer groups separate and show their latest reported plan windows rather than median percentages. When History identifies an undone pick, including after later edits and reload, Recent comparisons must say Pick undone rather than Picked, and the league must exclude its win while retaining its entry and measured usage.
- id: agents.proposals.screens.usage
  statement: The board header, proposal cards, pick confirmation and Comparisons must show tokens and the reported plan window with a visible API equivalent dollar figure rounded to cents on plan turns. A closed disclosure labelled API-equivalent estimate, not billed must keep the precise figure and pricing source. API-key, Clay and Claude extra-usage payers must keep dollars primary without an API equivalent label. Missing payer must not imply a plan or billing and must label its disclosure API-equivalent estimate. Missing windows must name the known plan without inventing a percentage. Missing prices must retain measured tokens without inventing dollars. Round summaries must group providers and payers separately, say how many agents a line sums when it sums more than one, retain their pricing sources and distinguish partial measurements from zero, including partial API-equivalent figures. They may say recorded so far only while a proposal remains queued or running. Finished partial summaries must say other usage was not measured.
- id: agents.proposals.screens.durable_pick
  statement: A pick must continue after its page closes. Reloading must show the persisted picking, failed or picked state. Closing the busy confirmation must hide it on the server too. Failure must show the saved reason outside a closed sheet and allow the confirmation to reopen for retry. Undo must restore before_revision without changing the chosen agent or saved verdict. Pick a different one must allow a new verdict after Undo and reload. After Undo, the verdict and saved board must say Pick undone and omit Undo, including after reload. Confirmation must acknowledge the earlier Undo rather than claim an active pick is being replaced. Redo must restore the active verdict wording and Undo action. Opening and confirming Pick on an idle proposal page must reread the round, name an existing winner and require a fresh confirmation if the verdict changed. Swept comparisons must hide unavailable proposal chips and re-pick controls, retain recorded part counts and refuse picks of missing copies.
- id: agents.proposals.screens.review
  statement: Starting must keep the page responsive and prevent duplicate submission while Main renders. Cards must include available working draft pictures, require recorded Main changes before picking, name uncopied drafts, and show narration, check failure reasons and unanswered questions. A question with options must offer them on the card. A question without options must offer a text field and Send. Enter must send it, and blank text must send nothing. An answer chosen or typed on a card must go to that proposal's agent without holding the page, and the card must show the answer on its way until the agent replies. The server must refuse it once the round is saved, picking or picked outside Pick a different one, and the proposal's agent must check that rule again as it takes the answer, so a pick claimed in between starts no turn. An answer the agent did not accept must leave the question on the card, drawn anew, keep typed text in the field and say why. An answer Clay could not confirm must leave the card and say to check that proposal's conversation. Ending an inactive unpicked round must keep it closed after reload. Proposal Tune selection must survive updates and remain read-only. Job labels must use plain words, and the phone composer must use a compact Compare control. Multicam must retain full model and effort labels, offer visible focus and step controls above the phone sheet, and keep Talk usable while the round runs. Collapsing Talk must not dismiss the round.
- id: agents.proposals.screens.end
  statement: An open round that is not being picked must offer one visible way to end it in the Multicam controls, whatever Talk tab is open, and the same control in the round details header. While an area or print view pauses the stage, Back to live comparison must return to the round and its end control, and must sit clear of the stage's tool bar. While a proposal runs the control must read Stop all, on a stopped round too. Stop all must keep the round in view with Close, and its board must still open part choices. Once they have all finished the control must read End comparison, end the round at once when nothing can be taken, and otherwise ask first, say how many proposals can still be taken and let the person keep comparing. End comparison must leave the view, confirm the end with a toast and take the round's part choices off Parts, and a part choice sent for an ended round must not reopen it. A round ended or stopped without a pick must say Ended on its Talk row, with a mark that reads as finished rather than pending, and on its board. When a proposal started again or a pick began after the view last updated, End comparison must keep the round in view and say why. A picked or saved round, and a stopped round with nothing running, must offer only Close. While a pick is under way the stage must offer no end or Close control. Close and other navigation must never end a round. Starting a round must end each earlier round whose proposals have all finished, unless a pick is under way on it. The server must refuse an end or a stop while a pick is under way, after one is recorded or once the round is saved. A pick anywhere in the project defers Stop all and End comparison, which then keep the round in view and say why.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - agents.proposals.copies
    - agents.proposals.limits
    - agents.proposals.isolation
    - agents.proposals.metrics
    - agents.proposals.pick
    - agents.proposals.retention
    - agents.proposals.waits
    - agents.proposals.agent_view
    - agents.proposals.screens.start
    - agents.proposals.screens.pick
    - agents.proposals.screens.tenant
    - agents.proposals.screens.record
    - agents.proposals.screens.usage
    - agents.proposals.screens.durable_pick
    - agents.proposals.screens.review
    - agents.proposals.screens.end
```

## B2 implementation note

Contender projects use the same metadata invalidation as Main. B2 changes
only metadata notification and Local stream persistence, under
`clay.agent_runtime.cached_project` and
`clay.studio_feedback.draft_persistence`. Round admission, picks and queue
semantics keep their existing contracts.

```yaml spec-scenarios
- id: agents.proposals.scenario.h4_preservation
  given: ["A person Take occurs outside a comparison."]
  when: ["The agent later copies a draft and a comparison later makes a whole pick."]
  then: ["Agent copies still add no immediate revision; whole picks retain their existing win, backend choice and Undo behavior."]
  covers: [agents.proposals.pick]
- id: agents.proposals.scenario.d1_cue_supervision
  given: [The control supervisor includes bounded studio delivery with legacy and tool-call-tagged cues.]
  when: [The shared validator accepts bounded optional call IDs and rejects malformed IDs and the production startup recovery list runs.]
  then: [Delivery remains control-only; proposal cleanup and pick recovery still precede resumption and existing retention remains unchanged.]
  covers: [agents.proposals.metrics, agents.proposals.retention]
- id: agents.proposals.scenario.shared_print_jobs
  given: ["A proposal retains measured print metrics and this boot has live durable jobs."]
  when: ["Shared print hashing runs or an older lost job is recovered."]
  then: ["The current geometry determines print staleness. Recovery preserves this boot's live work and never replays a lost export."]
  covers: [agents.proposals.metrics]
- id: agents.proposals.scenario.b2_metadata_and_streams
  given: ["Contender metadata changes after the page cached its choice."]
  when: ["Projects.update saves a complete replacement."]
  then: ["Viewing tabs refresh model data without changing contender identity or queue semantics."]
  covers: [agents.proposals.copies]
- id: agents.proposals.scenario.i1_portable_inputs
  given: ["Owned contender copies refer to equal shared SCAD bytes, including absolute project includes; a replacement refers to saved absolute inputs."]
  when: ["Whole-pick portable hashing and read-only copy preview use the dependency extraction shared with mixed source planning."]
  then:
    - "Equal object inputs retain equal portable hashes across project folders."
    - "A saved replacement preview rewrites its dependencies without changing Main, and a missing or conflicting input refuses."
  covers: [agents.proposals.copies, agents.proposals.pick]
- id: agents.proposals.scenario.recent_rounds_query
  given: ["A tenant owns more than forty saved comparison rounds across projects."]
  when: ["The comparisons page loads its recent rounds and league record."]
  then: ["Only the forty newest rounds are fetched in SQL and their undo state is reused for the league record without scanning every workspace project or fork folder."]
  covers: [agents.proposals.screens.record]
- id: agents.proposals.scenario.queued_dispatch_recovery
  given: ["Pre-boot never-started queued contenders and a post-boot queued contender exist when startup recovery hits a database failure during dispatch handoff."]
  when: ["RuntimeRecovery runs proposal resumption inside its retry boundary and retries after the database recovers."]
  then:
    - "Readiness stays closed until queued dispatch handoffs succeed without waiting for agent turns to finish."
    - "Already-accepted running or slot-waiting contenders are never replayed on retry, and mid-handoff database failures duplicate no chat message or queue slot."
    - "Queued contenders updated after boot stay untouched."
  covers: [agents.proposals.metrics, agents.proposals.retention]
```

D1 adds a control-only studio delivery service before startup recovery. Proposal
cleanup, pick recovery, resumption and retention keep their existing order. D1
refuses child-project cue identities; D2/F1 still own contender bridges. Run
recovery_service_test, recovery_order_test and the studio cue protocol tests.

The D4 follow-up adds an optional bounded tool_call_id to the shared cue
validator. It identifies an initiating tool within the existing project, feed
and turn envelope. It grants no contender access and stores no proposal state.
The tagged cue validation and supervision test checks that the control-only
delivery service still precedes recovery and stays absent from workers.
Proposal metrics and retention retain their existing contracts.

## I1 shared input planning

`Drafts.Copy.project_hashes/1` and the mixed planner share the same portable
input extraction. The extraction still follows the existing copy dependency
walk and rewrites absolute project paths before hashing. Whole-pick three-way
comparisons retain their existing identities and conflict rules.

`agents.proposals_mixed_pick` owns read-only partial/mixed source planning.
A mixed plan does not invoke the whole-pick verdict, league or agent switch.
The staged mixed landing and UI work remain with I2 and I3.

## Speed overhaul

`Proposals.recent_rounds/2` loads only the newest 40 tenant rounds with preloaded
proposals in SQL and resolves only their parent projects, avoiding workspace-wide
project scans and per-proposal fork reads on `/comparisons`. `Proposals.league/2`
accepts an optional `undone_cache` map so `/comparisons` reuses already-computed
undo checks while keeping `Proposals.league/1` unchanged for callers.
