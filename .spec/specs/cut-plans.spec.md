# Immutable cut plans and atomic scene publication

A cut plan binds exact preview bytes, checks, print setup and trusted owner choice
to one scene commit. The plan ID is a lookup key. It grants no permission by itself.

## Intent

Stage expensive generation and rendering before the brief scene commit boundary.
Publish one complete connection and retain its bytes for Undo and compatible
replacement. Concurrency must preserve later edits and revoked choices.

```yaml spec-meta
id: clay.cut_plans
kind: integration
status: draft
summary: Immutable accepted candidate bytes become one guarded Local scene revision.
surface:
  - py/src/clay_py/__init__.py
  - py/src/clay_py/cut_candidate.py
  - py/src/clay_py/cut_connectors.py
  - py/src/clay_py/curve_split.py
  - plugins/curve_split/main.py
  - plugins/split/main.py
  - lib/clay/cut_plan.ex
  - lib/clay/cut_plan/inspections.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay/cut_connections.ex
  - lib/clay/plugins/run.ex
  - lib/clay/plugins/inputs.ex
  - lib/clay/plugins/place.ex
  - lib/clay/plugins/check.ex
  - lib/clay/scene.ex
  - lib/clay/scene/object.ex
  - lib/clay/history.ex
  - lib/clay/settings.ex
  - lib/clay/curve_split/preview.ex
decisions:
  - clay.decision.restore_writer_ordering
  - clay.decision.connector_repair_and_exterior
  - clay.decision.local_connector_transactions_and_exports
```

```yaml spec-requirements
- id: clay.cut_plans.immutable_bundle
  priority: must
  statement: >-
    A candidate must atomically publish an immutable cut-specific bundle containing
    the normalized request, actual final meshes and SHA256 hashes, role/ref outputs,
    actual cut frames and exterior patches, setup/profile, exact-world/context
    fingerprint, checks, full tool/repair witness and code/dependency hashes.
    Cache identity must include all seam/cap/plug/parts/connector/material/mechanics
    dependencies. Apply must name and copy or pin these exact bytes before preview
    pruning, without rebuilding nominal parameters. Missing, tampered, expired or
    mismatched bundle data must refuse before scene mutation.
    Historical Local lookup and exact copy must require the original complete key
    and manifest SHA256 plus current project read authorization and a canonical
    root matching the persisted project before work and return. The existing CLI
    must hand off the same validation pass's exact bounded manifest bytes outside
    stdout, without regeneration or any trusted owner-state claim.
    Semantic handoff must retain an exclusively created regular descriptor and
    verify its complete expected empty-file identity before Python writes.
    Copy must recheck its allocated directory identity and final safe bundle path
    before transferring ownership, preserving foreign replacements on refusal.
- id: clay.cut_plans.complete_freshness
  priority: must
  statement: >-
    Candidate freshness must cover the complete canonical scene, instantiated
    full-world matrices, parent/anchor/motion chains, relevant mesh content,
    contacts/relations and service assumptions, source bytes/render hashes,
    setup/settings generation, cut/request generation, profile revision, actual
    patches and owner-choice generation. Changes must clear readiness immediately,
    hide or label old overlays stale and block Apply. Source geometry must remain
    the bundle's immutable hash-addressed copy; a later source edit must mark
    pairing stale rather than change accepted bytes beneath it. After a stale
    Apply refusal, Inspections.status must report registered and accepted false.
- id: clay.cut_plans.owner_choice
  priority: must
  statement: >-
    Allow exterior changes must default OFF for every new cut and cover actual
    removed skin/recesses plus added grips/fins. Only authenticated Local owner
    events may record acceptance in trusted CutPlan state keyed by owner, project,
    source, candidate, patch, setup and choice generation, after the exact preview
    assets loaded. Agent booleans or plan IDs must not authorize it. OFF, changed
    openings/setup/request, Back or Close must revoke pending acceptance. The
    requested joint must stay selected when unavailable. Only an accepted trusted
    candidate's exact key role/hash/family/profile and authorized addition envelope
    may exceed source output bounds; model-piece bounds and unrelated outputs
    must keep the existing gate. CutConnections.allowance must refuse a read
    without both accepted and exterior flags, a binding to another candidate,
    or a family other than Snap or Press, with a distinct reason for each refusal.
    In Local owner mode, CutConnections.allowance permits applying development
    Snap or Press connectors with an advisory warning from
    CutConnections.development_warnings/1; hosted mode continues to refuse
    unreleased development profiles.
    That state must live only in Local server memory, bound to the ProjectLive
    process, its browser session row, the canonical project root and a generation
    that each request, revocation and covered scene, history or settings write
    advances; a restart must discard it. Registration, the exact loaded-asset
    acknowledgement and acceptance must each revalidate the candidate. A consumer
    read must neither create nor clear acceptance.
- id: clay.cut_plans.atomic_commit
  priority: must
  statement: >-
    Run/Place must stage and validate all meshes, renders, metadata, final
    collision-safe IDs and before/after history data in immutable isolated
    candidate/run paths before mutating the live scene. A documented ordered
    scene/settings/choice/history guard must recheck full freshness, byte hashes,
    ownership, setup and choice generation, then atomically publish both hosts,
    installed connector, both relations and run/checkpoint references in one
    scene revision. Source/render/settings publication and History.restore must
    share the guard or advance checked generations. A supervised History restore
    must keep its mutation scope busy through rendering even if its caller exits.
    Parameter source writes must share History's writer lock with restore validation,
    checkpointing and replacement. An overlapping restore must refuse before
    waiting for History and keep the first restore's Undo target.
    A restore queued behind a cut must refuse if the cut changes Main or adds a
    revision before restore acquires the guard, without writing a restore record
    or Before revision. A fresh request may restore the earlier revision and
    must retain the committed cut in its own Before revision for Undo.
    Rendering must not hold a
    reentered lock. Failed staging or a failed final compare-and-swap must leave
    the scene unchanged and preserve concurrent edits byte-for-byte.
- id: clay.cut_plans.crash_and_idempotency
  priority: must
  statement: >-
    The committed scene reference must be the cut commit record. A crash before
    publication must leave only unreferenced transaction-owned files eligible
    for cleanup; a crash after publication must finish history indexing and
    notifications idempotently from retained run data. Cleanup must respect
    scene/history/connection references. Duplicate Apply must return the existing
    committed run for that candidate/idempotency key. Cancel/OFF/Close before
    commit must advance generation so late work cannot commit or reopen inspection.
    If commit wins first, UI must show the committed result and one Undo. The cut
    path must never restore an old global scene snapshot over another edit.
- id: clay.cut_plans.result_references
  priority: must
  statement: >-
    Results must declare model-piece/connector roles, selected half and distinct
    installed/print counts. New references must use @cut/<cut-index>/<role>/<index>
    and be unique across the entire result before alias construction. Duplicate,
    reserved or unknown refs must refuse. Only schema-declared relation endpoints,
    flex.body, connection host/connector and selection fields may resolve after
    actual scene-ID uniquing. Prose and paths must remain literal. Each actual
    H-key latch relation must retain the key as a/flex.body and its own host as b,
    repeat:false and directions transformed in the correct local frame.
- id: clay.cut_plans.connection_lifecycle
  priority: must
  statement: >-
    The installed connector must store one typed optional cut_connection and
    derived.cut_role with resolved host IDs/hashes, connector hash, pair fingerprint,
    profile/process/orientations, run/candidate IDs and project-relative check/repair
    references. Hosts must discover that single record. Explicit print metadata
    must survive; integer print.spares must be nonnegative and default to 0 generally and 1 for the
    connector, without creating another scene body. Additive scene-v1 loading must
    keep existing scenes valid and reject unknown fields. Delete/unplace/rerun and
    external relation repoints must handle the whole connection; one Undo must
    restore its scene state and retained artifacts. Rerun must create a new cut
    rather than replace connector printing.
```

```yaml spec-scenarios
- id: clay.cut_plans.scenario.exact_preview_bytes
  given:
    - A real-plugin candidate with final mesh hashes and a preview cache that later prunes its entry.
  when:
    - Run pins the bundle and applies its candidate ID, then repeats after a final mesh is tampered or a connector dependency changes.
  then:
    - The successful scene references the exact accepted mesh bytes despite preview pruning.
    - Tampering and dependency mismatch refuse before mutation and never trigger a nominal regeneration.
  covers:
    - clay.cut_plans.immutable_bundle
- id: clay.cut_plans.scenario.historical_transport
  given:
    - A retained registered Run candidate whose original presentation output was removed.
  when:
    - An authorized Local caller looks up and exact-copies the original key and manifest digest through the CLI.
    - A separate synthetic manifest exceeds one stdout line while staying within the metadata bound.
    - Authorization, the persisted root, the copy allocation, the retained identity or the exported semantic bytes change.
  then:
    - Exact manifest and declared asset bytes survive without another producer invocation or enlarged process limits.
    - Wrong ownership, changed roots or copy allocations, unsafe paths, original identity mismatch and corrupt handoff bytes refuse.
    - Returned unavailable capture and development refusal flags remain unchanged and grant no owner state or qualification.
    - Normal returned failure cleans only still-identical owned stages; caller death or a displaced cleanup name may leave an unreferenced owned remnant.
  covers:
    - clay.cut_plans.immutable_bundle
- id: clay.cut_plans.scenario.context_changes
  given:
    - A candidate ready on a source whose parent/anchor chain and neighboring geometry are captured.
  when:
    - A neighbor moves, a thin obstacle is added, a parent anchor changes, or source/setup/profile bytes change before Apply.
  then:
    - Each change invalidates readiness and overlays and blocks the stale candidate.
    - The accepted immutable source remains unchanged and a later external edit marks the saved pair stale.
  covers:
    - clay.cut_plans.complete_freshness
- id: clay.cut_plans.scenario.exterior_permission_and_output_gate
  given:
    - A new H-key cut with Allow exterior changes OFF, a 1.8 mm protruding grip and actual recess/fins not yet loaded in the viewer.
  when:
    - An agent sends allow_exterior_changes:true, then the owner loads and accepts the exact candidate, then OFF or a setup change revokes it.
  then:
    - Agent input and unloaded assets cannot authorize Apply; exact owner acceptance can authorize only its displayed geometry.
    - Revocation blocks late commit and preserves the selected Snap with an unavailable reason.
    - Forged role/envelope, stale patch, model-piece expansion and unrelated extra output fail the bound gate.
  covers:
    - clay.cut_plans.owner_choice
- id: clay.cut_plans.scenario.concurrent_guard
  given:
    - A real Run candidate paused at an observable staging or final-commit barrier.
  when:
    - Another caller edits the scene, revokes choice, changes settings or restores history before the cut can publish.
    - A separate case pauses render, commits an unrelated edit and then fails candidate staging.
  then:
    - The cut revalidates inside the ordered guard and either commits one complete current connection or refuses unchanged.
    - The unrelated committed edit survives failed staging byte-for-byte, with matching history and no old-scene restoration.
    - Actual Run/Place/History callers and barriers establish the race without sleeps.
    - A restore queued behind a committed cut refuses as stale and leaves the cut and its revisions intact; a fresh restore succeeds and retains the cut for Undo.
  covers:
    - clay.cut_plans.atomic_commit
- id: clay.cut_plans.scenario.crash_duplicate_and_cancel
  given:
    - A staged cut with fault injection immediately before and after scene publication, plus two Apply calls sharing one candidate/idempotency key.
  when:
    - Recovery runs twice and cancellation competes with the final commit.
  then:
    - Before-publication cleanup removes only unreferenced owned files; after-publication recovery preserves the connection and indexes history once.
    - Duplicate Apply returns one committed run and produces one scene connection.
    - Cancel winning first blocks late commit/reopen; commit winning first exposes the committed result and one Undo.
  covers:
    - clay.cut_plans.crash_and_idempotency
- id: clay.cut_plans.scenario.resolved_multi_cut_refs
  given:
    - Two plane cuts with nested flex declarations and a scene prepopulated with colliding host, connector and relation IDs.
  when:
    - The real output gate and Place validate all reserved @cut references and allocate final IDs.
  then:
    - Every declared endpoint/flex/selection/connection field points to the intended final object, with two real key-to-host latch relations per connection.
    - Duplicate, reserved and unknown references refuse, while identical-looking prose and paths remain unchanged.
  covers:
    - clay.cut_plans.result_references
- id: clay.cut_plans.scenario.connection_undo_and_reload
  given:
    - A persisted connection, an external relation repoint and a pre-feature scene-v1 file.
  when:
    - The scene reloads, the cut is deleted/unplaced/rerun and one Undo restores it after preview pruning.
  then:
    - Existing scenes load; unknown fields and negative print.spares fail; the installed connector has one typed record and one print spare without a second scene body.
    - Hosts, connector, relations, selection, external repoints and retained bytes restore together.
    - Rerun receives a new candidate/run identity and does not masquerade as a one-copy replacement export.
  covers:
    - clay.cut_plans.connection_lifecycle
```

The verification entry declares future production-caller test anchors. It makes
no current passing claim. Fault injection belongs at observable file/render/commit
barriers while the actual admission, placement and history logic runs.

Status, 22 October 2026: Run's Apply branch (docs/PLUGINS.md 4.5.6) now
pins the bundle, gates and stages its exact bytes, and commits under History,
the inspection read and Scene, with recovery, duplicate, cancel and Remove paths.
Tests tagged `immutable_bundle`, `atomic_commit`, `crash_and_idempotency` and
`connection_lifecycle` drive it through real plans and a test-only Run barrier.
Still open: real freshness (every real candidate refuses at the inspection read),
whole-connection delete and unplace with their one Undo, external relation
repoints, and the UI's Apply, Cancel and visible Remove.

Status, 23 October 2026: freshness is an Apply-time hash check, by design
decision. `Clay.CutConnections.freshness/2` runs at registration, the loaded
acknowledgement, acceptance and every consumer read, Apply's under the History lock
included. The live scene must be the canonical one the candidate was planned on and
every file the plan hashed must hash the same, or the step refuses as stale and
names what changed. What the plan couldn't hash becomes a notice for the owner, never
a refusal. Settings are not hashed: every settings writer revokes the inspection.
Development Snap and Press profiles refuse at Apply's growth gate. Tests tagged
`complete_freshness` and `owner_choice` drive a real Curve split candidate from the
panel through acceptance to a committed Apply, a stale refusal, the notices from a
real capture and the development refusal. Still open: the panel's viewer steps and
Apply button, and the remaining items above.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.cut_plans.immutable_bundle
    - clay.cut_plans.complete_freshness
    - clay.cut_plans.owner_choice
    - clay.cut_plans.atomic_commit
    - clay.cut_plans.crash_and_idempotency
    - clay.cut_plans.result_references
    - clay.cut_plans.connection_lifecycle
```
