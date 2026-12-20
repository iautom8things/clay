# Print with advice

C1 registers the prompt, Agent and eval policy. B5 owns durable turn badges
and Take. C2 registers the shared print pipeline and cancellation. C3 registers owned print sources and immutable draft packages. C4 registers physical blockers and two-press delivery. Real iPhone and Mac
operator checks remain required before release.

```yaml spec-meta
id: clay.print_flow
kind: workflow
status: draft
summary: Requested exports proceed with advice and Clay never starts a guard follow-up turn.
surface:
  - lib/clay_web/live/project/jobs.ex
  - lib/clay_web/live/project/stage.ex
  - lib/clay_web/controllers/file_controller.ex
  - lib/clay_web/live/export_components.ex
  - lib/clay_web/live/project/live/printing.ex
  - lib/clay_web/live/project/print_sheet.ex
  - lib/clay_web/live/print_components.ex
  - assets/js/studio/print.js
  - assets/js/viewer/plates.js
  - assets/css/print.css
  - assets/css/app.css
  - lib/clay/workpad/drafts.ex
  - lib/clay/export.ex
  - lib/clay/export/print_job.ex
  - lib/clay/plates.ex
  - lib/clay/process.ex
  - lib/clay/jobs.ex
  - lib/clay/mcp/tools/export.ex
  - lib/clay/application.ex
  - lib/clay/mechanics/text.ex
  - lib/clay/mcp/tools/mechanics.ex
  - lib/clay/eval/scenario.ex
  - lib/clay/agent.ex
  - lib/clay/agent/guard.ex
  - lib/clay/agent/prompt.ex
  - lib/clay/eval/run.ex
  - lib/clay/eval/assembly_checks.ex
  - lib/clay/eval/talk.ex
  - priv/eval/print_with_advice.json
decisions:
  - clay.decision.print_usage_polish
  - clay.decision.print_delivery
  - clay.decision.print_any_feed
  - clay.decision.draft_cues_reach_the_page
  - clay.decision.shared_print_jobs
  - clay.decision.checks_advise_never_block
  - clay.decision.clay_never_starts_unasked_turns
  - clay.decision.drafts_wait_without_follow_ups
```

```yaml spec-requirements
- id: clay.print_flow.advice
  priority: must
  statement: >-
    Fit, mechanics, assembly and printability findings must advise without
    withholding a requested export. A turn-end Main check must run as a visible
    advisory job, including in eval, reusing current reports and checking missing
    or stale ones. Checker failure must appear as a job error. Connector admission,
    qualified orientations, exterior consent and Apply refusals remain enforced.
- id: clay.print_flow.asked_export
  priority: must
  statement: >-
    The prompt must direct the agent to report advice once and export when asked,
    with open findings and without asking for warning acceptance. Neither assembly
    nor uncopied-work guards may start a turn the person did not ask for, in Agent
    or eval. Draft-only turns must leave Main's fingerprint unchanged and save no
    revision. CLI Main-write protection, copy baselines and technical retries
    within the asked turn must remain enforced. Never call unlanded work done.
- id: clay.print_flow.pending_work
  priority: must
  statement: >-
    Pending work must retain the retired follow_up_once work-hash classification:
    only authored changes since turn start count, never unchanged pulled or copied
    objects, context, source or reference objects, or render output. A later pull
    must not clear an earlier edit. Editing another object must not revive unchanged
    option work. Pending work keeps its object and draft names without a guard turn.
- id: clay.print_flow.chain
  priority: must
  statement: "App Print and export_print must share one parent-scoped render/orient/layout/slice job, join duplicate same-plan requests and reuse valid outputs/orientations. Plate edits invalidate package identity, relayout without auto-slicing and hash inputs off the LiveView process."
- id: clay.print_flow.cancel
  priority: must
  statement: "Cancel must terminate Bambu and clay-py descendants and prevent late publication. Each plan may hold one running slice plus at most one latest queued slice. A superseding plan cancels stale slicing and cannot publish stale results after crash/reload."

- id: clay.print_flow.source
  priority: must
  statement: "Print must validate and show explicit owned Main/draft/contender source. Auto-follow defaults to Main; a hand-picked draft defaults to itself; contender choice is explicit. Draft snapshots/jobs/packages live under parent .clay/out/drafts/<id>/ outside sweep, never a hashed draft key. A draft snapshot copies the draft's inputs and leaves out its render output, history and exports. Main/history/source hashes must not change. Print remains reachable for empty Main and explains missing printable content. Operational failures retain available scoped STL downloads."
- id: clay.print_flow.scope
  priority: must
  statement: "Full, replacement and draft packages must retain immutable source, plan and integrity identity. Concurrent exports, reload, source expiry or tamper must never substitute a latest full package for a scoped result. Every non-Main Print view must remain read-only on the server and in the viewer after source expiry. Leaving it must restore Main's actual scene. Tenant access must refuse foreign bytes."
- id: clay.print_flow.two_presses
  priority: must
  statement: "Opening Print must start the chain; one primary Download/Open action must download when ready or arm delivery if pressed early, and stay visible and enabled whenever any 3MF exists on disk (even when stale or bearing warnings). Print mode and the project menu must also expose a 1-click Quick download escape hatch for an unsliced 3MF (export_unsliced), an all-STLs ZIP (/files/:slug/stls.zip), and direct links to rendered STLs. Source, printer, plates, real stages and advice remain visible; Parts/STLs, filament, BOM, MakerWorld, guide and replacement Back remain reachable."
- id: clay.print_flow.ios_save
  priority: must
  statement: "iOS must expose a ready Save action supplying its required user gesture. Actual saved bytes must match the scoped package; Open in Bambu Studio requires both a Mac browser reported at mount and a Mac server. iPhone, iPad (including desktop mode) and other clients must never expose Open, and the server must refuse their Open requests."
- id: clay.print_flow.too_big
  priority: must
  statement: >-
    A part the planner finds too big for the printer's bed (a bed_overflow
    issue in the layout) must be named in a Print mode warn notice beside the
    plates, with a Dismiss control. Dismissing keeps that notice hidden for the
    project, across reloads, until the parts, their sizes or the printer it
    names change. Bed problems are said only here: the design stage never warns
    about the bed, because a design laid out for assembly is not a print layout.
- id: clay.print_flow.errors
  priority: must
  statement: "Only empty printable content may physically block package generation. Oversized parts drop support clearance or centre on their own plate with a bed_overflow warning so the person can scale or cut in Bambu Studio. A prime tower never blocks printing: a plate of several colours with no corner clear for a full tower must export with a smaller tower, or with the tower off when even the smallest does not clear, and a slice Bambu refuses for its tower must be retried with the tower off (tower_blocked warning). Unknown process settings are skipped with a warning, missing filament presets fall back to PLA with a material_fallback warning, excess AMS colours clamp/merge into the nearest slots with an ams_slots_clamped warning, failing print_extras hooks are omitted with an extras_failed warning while keeping the 3MF, and slicing failures emit slice_failed as a warning while keeping the written 3MF downloadable. Any remaining export failure retains available STL recovery, retry/cancel and preserved scope. Findings must never hide or disable Download or Open in Bambu Studio. UI errors, export progress and Talk job recovery details must not expose tool names, parameters or JSON."
```

```yaml spec-scenarios
- id: clay.print_flow.scenario.advice
  given: [A printable assembly has open findings.]
  when: [The person asks for print files and the turn ends.]
  then:
    - The requested package remains available and the Main check appears as advisory job progress.
    - No extra CLI prompt starts. Checker failures remain job errors.
  covers: [clay.print_flow.advice, clay.print_flow.asked_export]
- id: clay.print_flow.scenario.pending
  given: [A turn changes a draft without copying it.]
  when: [The asked turn settles in Agent or eval.]
  then:
    - Pending work keeps its names; Main and its revision list remain unchanged.
    - No extra CLI prompt starts, even with open assembly findings.
  covers: [clay.print_flow.asked_export, clay.print_flow.pending_work]
- id: clay.print_flow.scenario.chain
  given: ["The app and MCP request the same plan concurrently."]
  when: ["MCP supplies an explicit arrangement identical after normalization while the app's job runs, then a plate is dragged."]
  then:
    - "Both callers share the original job ID and rendering runs once; stage progress is visible."
    - "The identical arrangement preserves stored bytes and invalidates nothing; the edited layout requires an explicit new slice."
  covers: [clay.print_flow.chain]
- id: clay.print_flow.scenario.cancel
  given: ["Rapid plate edits queue new slices while Bambu runs."]
  when: ["The operator cancels and retries the latest plan."]
  then: ["No cancelled descendant survives and only the latest immutable plan publishes."]
  covers: [clay.print_flow.cancel]

- id: clay.print_flow.scenario.source
  given: ["A person follows a draft automatically, then picks it by hand."]
  when: ["Print opens and exports the selected source."]
  then:
    - "Auto-follow defaults to Main, a manual draft pick defaults to that draft, and contenders require explicit selection."
    - "The owned snapshot prints its geometry without changing Main, History or the source."
  covers: [clay.print_flow.source]
- id: clay.print_flow.scenario.scope
  given: ["A draft print package exists under its parent."]
  when: ["The draft is swept or discarded, the parent moves, a stranger requests bytes, or package bytes change."]
  then:
    - "The owner can read unchanged package bytes after reload and move. A stranger receives 404 and tamper fails integrity."
    - "Retrying an expired source refuses in its own scope. Operational errors retain scoped STL recovery."
    - "First navigation to a pinned package URL establishes the read-only source view before any edits, including while the source still exists."
    - "A pinned reload after discard refuses forged edits even when Main and the package share object IDs. Main's fingerprint and scene stay unchanged, downloads work, and leaving Print restores Main's scene."
  covers: [clay.print_flow.source, clay.print_flow.scope]
- id: clay.print_flow.scenario.two_presses
  given: ["A printable warning-bearing source has a cold pipeline, then a cached package."]
  when: ["The person opens Print and presses its primary action early."]
  then:
    - "Exactly one chain finishes and delivers its package without another confirmation; the cached case downloads immediately."
    - "The real Render, Orient, Lay out and Slice states, plate summary and delivery appear first in normal flow. Advice starts as one quiet closed disclosure with a count. Errors remain visible and distinct."
  covers:
    - clay.print_flow.two_presses
- id: clay.print_flow.scenario.ios_save
  given: ["An iPhone print finishes after delivery was armed."]
  when: ["The person taps the ready Save action."]
  then: ["The scoped package saves through the real platform UI with recorded byte identity."]
  covers:
    - clay.print_flow.ios_save
- id: clay.print_flow.scenario.too_big
  given: ["Main's plate layout names a part too big for the X1C's bed."]
  when: ["The person opens Print, dismisses the notice, reloads, and then the part's size changes."]
  then:
    - "The notice names the part and stays hidden after Dismiss and the reload."
    - "The changed overflow brings the notice back."
  covers:
    - clay.print_flow.too_big
- id: clay.print_flow.scenario.errors
  given: ["Cases include empty content, oversized geometry, missing preset and slicer failure. Cold Main cases start without cached plates or a prior export."]
  when: ["Print attempts each package."]
  then:
    - "Physical blockers name the impossible content; operational errors retain honest STL recovery and do not offer a fake successful package."
    - "If support clearance alone prevents placement, both Print and Talk name the allowance. A print attempt retains its own reason and dismiss action. Talk folds earlier failed exports together when a later attempt finishes."
    - "Placement rounds each offset away from the excluded corner and prime tower to keep the required gap on the 0.1 mm grid."
    - "A hand-made plate of two colours that leaves no corner for a full prime tower exports and slices with a smaller tower, or with none, and only a tower_blocked warning."
    - "Opening Why in Talk reveals that job's reason above the composer, including when the transcript was already at the bottom."
    - "Real stale seam extras and saved paint exceeding the printer's slots offer one press to deliver a new scoped package without those extras, without changing the saved source. The agent retains the precise preparation or hook error."
    - "When cold omission succeeds without a Main layout, the viewer leaves the failed plate state and shows that immutable package's geometry. Reopening reuses the package without planning the saved extras again. Leaving Print restores Main's scene."
    - "A base part using an unsupported material retains STL recovery without offering extras omission."
  covers:
    - clay.print_flow.errors
```

```yaml spec-verification
- kind: tagged_tests
  covers: [clay.print_flow.advice, clay.print_flow.asked_export, clay.print_flow.pending_work, clay.print_flow.chain, clay.print_flow.cancel, clay.print_flow.source, clay.print_flow.scope, clay.print_flow.two_presses, clay.print_flow.ios_save, clay.print_flow.errors]
```
