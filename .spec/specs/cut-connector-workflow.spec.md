# Local cut connector workflow

Keep the operator in the existing curve and plane flows. A requested unavailable
joint stays visible while the person inspects the cause and chooses a recovery.

## Intent

Complete the six-step job on the same fixed useful fixtures used by geometry and
physical qualification. Extend authenticated project panels and Kiln components.
This release adds no route, plane editor or hosted feature.

```yaml spec-meta
id: clay.cut_connector_workflow
kind: workflow
status: draft
summary: Both Local cut paths expose qualified connectors, exact inspection and compatible repair printing.
surface:
  - lib/clay/curve_split.ex
  - lib/clay/curve_split/preview.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay_web/live/curve_split_components.ex
  - lib/clay_web/live/cut_plan_components.ex
  - lib/clay_web/live/plugin_components.ex
  - lib/clay_web/live/scene_components.ex
  - lib/clay_web/live/print_components.ex
  - lib/clay_web/live/project/header.ex
  - lib/clay/mcp/tools/view.ex
  - lib/clay/mcp/tools/plugins.ex
  - lib/clay/mcp/tools/export.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/guide/steps.ex
  - lib/clay/guide/context.ex
  - lib/clay/guide/page.ex
  - assets/js/viewer/curve_split.js
  - assets/js/viewer/index.js
  - assets/js/viewer/ui.js
  - assets/css/panels.css
  - assets/css/viewer.css
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.print_usage_polish
  - clay.decision.print_any_feed
  - clay.decision.shared_print_jobs
  - clay.decision.connector_repair_and_exterior
  - clay.decision.local_connector_transactions_and_exports
  - clay.decision.finite_connector_qualification
```

```yaml spec-requirements
- id: clay.cut_connector_workflow.curve_and_setup
  priority: must
  statement: >-
    Existing Objects inspector and viewer K entry must reach Adjust cut surface
    with a vertical four-label Joint picker. Glue must retain its applicable
    Fill/Height/Taper/Area/Plug controls. Snap/Press must show fixed automatic
    geometry, first host, actual qualification/setup, counts and Repair; None
    must make no retention promise. A reachable Choose a tested print setup
    action beside refusal/setup status must open finite released rows for both
    host products, connector material, printer/nozzle/layer recipe and allowed
    orientations before Apply. Generic pla must not infer Basic/Matte. Selection
    must preserve marks/request, advance generation and reassess. No rows must
    show No tested setup is available yet with Glue/None reachable. Controls
    must use ClayWeb.UI and existing tokens/layout conventions.
- id: clay.cut_connector_workflow.plane_request_and_apply
  priority: must
  statement: >-
    Plugins > Fit and size > split must keep the Chat launcher and reach one
    shared cut-plan inspector with all four Joint request choices. Each choice
    must request its normalized plan, with explicit joint:none, connector:none
    for None and omitted-joint legacy behavior documented separately. Explicit
    and automatic bed cuts and multi-contact graphs must use the same common
    candidate/apply contract. The inspector must retain the latest request and
    refusal while a cancellable Jobs/plugin successor loads. Local Use this plan
    must call guarded Run Apply only for the exact loaded accepted plan. Manifests,
    examples, tool descriptions and agent prompt must agree with these semantics.
- id: clay.cut_connector_workflow.panel_lifecycle
  priority: must
  statement: >-
    cut_plan must participate in View.one_panel validation/payload/false-to-close
    and result text, ProjectLive mount/show_user/job/open/close/overlay handling
    and header/stepper behavior. Opening it must close Texture/Colors/Curve split,
    and opening each older panel must close it. Back/Close must cancel only this
    inspector's pending request, revoke choice, clear its overlays and restore
    Chat; late replies must not reopen it. Reopening a stored plan must require
    fresh acceptance. Inspection must stay out of URL tabs, show Split title with
    no Objects/Print segment active and restore existing curve/print/guide mappings.
    All content must remain on authenticated /p/:slug with current_scope and
    existing project-file authorization, using stable unique element IDs.
- id: clay.cut_connector_workflow.visible_states_and_access
  priority: must
  statement: >-
    Both paths must expose reachable incomplete/no-render, finding/assessment/
    sequence-checking with Cancel, modeled/unreleased, assets-ready, exterior-OFF,
    geometry/wall/collision/tool/load/setup refusal, partial multi-contact failure,
    dirty/stale/late, cancel, timeout, compute failure, missing-asset Retry, apply
    error/success/one Undo, print empty/busy/error/stale/success and replacement
    available/missing/incompatible states. They must distinguish cut validity,
    predicted force and printed evidence, with development text Geometry checked.
    Printing and repair are not yet qualified. Refusal must name stage/host/value/
    bound and concrete recovery when applicable, preserve marks/requested joint
    and block Apply alone; infrastructure failure must not claim geometric failure.
    Actual sockets, removed/added exterior patches and separate key must load
    before acceptance. Reprint must be reachable from either surviving host,
    connector and Local Print > Parts, with explicit replacement title/Back scope.
    Rendered interactive targets must be at least 44 by 44 CSS px, including
    pickers, exterior switch, Back, Retry and Apply, verified on phone portrait/
    landscape and desktop with dark/reduced-motion visual proof.
- id: clay.cut_connector_workflow.operator_and_release
  priority: must
  statement: >-
    The Local release must prove all six operator steps on the unchanged useful
    curve and plane fixtures: mark, choose automatically sized self-retaining
    joint, inspect actual geometry/status, Apply once and export four parts,
    print/seat/assemble without CAD/glue, and reprint the stored connector without
    recutting hosts. S1a/S1b/S1c/S2/S3/S4/S5/S6/S7 dependencies and physical gates
    must hold, with UI after S4. The implementer must check useful scope,
    manual-work, holding Press and value/cost tripwires at S1b/S1c/S4/S7, retaining
    failures and concrete alternatives before scope change. Final review must
    include an independent verifier, mix precommit, touched Python/viewer gates,
    evidence audit, the repository release workflow and observed Clay Local behavior
    after bin/clay update on disposable fixtures. Unrun CI/physical/production
    checks must remain explicit; merged code must not be called running or done.
- id: clay.cut_connector_workflow.local_only_guard
  priority: must
  statement: >-
    Local authenticated LiveView and MCP must share candidate/apply and stored-byte
    replacement functions. Existing hosted show_user/export_print restrictions
    must remain enforced. reprint_connector must be excluded from worker tool
    discovery in @not_on_worker and refused by direct WorkerActor dispatch through
    the actual loopback path. New tool adapters and LiveView actions must refuse
    hosted control requests through the existing Hosted/ChatOnly boundary before
    starting a job. The export_print without_extras option and the Print recovery action must retain this hosted refusal before starting any work. This release must add no H1/H2 Runner transport/events,
    hosted authorization tables, worker artifact promotion, export-worker work
    or hosted request/download UI, and promise no hosted follow-up task.
```

Stable inspection IDs include `#curve-split-joint`, `#cut-plan`,
`#cut-plan-joint`, `#cut-plan-openings`, `#cut-plan-setup`, `#cut-plan-back`,
`#cut-plan-close`, `#cut-plan-retry` and `#cut-plan-apply`. Curve opening/setup
controls receive equivalent unique IDs. Relation-backed
`#connector-reprint-<id>` and `#print-part-<copy-id>` use resolved object/copy
identity. Existing `#curve-split-open`, `#menu-plugins` and `#plugin-split`
remain discovery entrypoints. The exterior label is **Allow exterior changes**.

```yaml spec-scenarios
- id: clay.cut_connector_workflow.scenario.h4_preservation
  given: ["A Local tool result also carries a person landing notice."]
  when: ["The agent inspects a cut connector workflow result."]
  then: ["Connector setup, admission and qualified-orientation requirements still apply; the notice cannot qualify a connector or authorize Apply."]
  covers: [clay.cut_connector_workflow.curve_and_setup]
- id: clay.cut_connector_workflow.scenario.c3_source
  given: ["The local export tool accepts an explicit draft source."]
  when: ["The shared adapter handles reprint_connector or a worker calls it directly."]
  then: ["Stored replacement admission and the worker refusal still apply; source selection creates no new hosted cut action."]
  covers: [clay.cut_connector_workflow.local_only_guard]

- id: clay.cut_connector_workflow.scenario.shared_print_jobs
  given: ["export_print now joins the app print job; stored replacement remains Local only."]
  when: ["A worker asks for connector printing or hosted control tries to start Local work."]
  then: ["Existing discovery and direct-dispatch refusals run before geometry or process work starts. No new hosted transport is introduced."]
  covers: [clay.cut_connector_workflow.local_only_guard]
- id: clay.cut_connector_workflow.scenario.curve_discovery_setup
  given:
    - An authenticated disposable Local project with the frozen useful nonplanar shoulder and unresolved pla setup.
  when:
    - The operator opens Objects cut controls or viewer K, selects Snap and opens Choose a tested print setup.
  then:
    - The four Joint labels, exact geometry, counts and Repair are reachable through existing controls.
    - Unresolved setup blocks Apply; choosing a finite tested row preserves marks, advances generation and reassesses.
    - With no released rows, No tested setup is available yet appears and Glue/None remain selectable.
  covers:
    - clay.cut_connector_workflow.curve_and_setup
- id: clay.cut_connector_workflow.scenario.plane_all_requests
  given:
    - An authenticated Local project with the frozen 24 mm neck plane, explicit/automatic bed cut requests and a multi-contact case.
  when:
    - The operator clicks menu-plugins then plugin-split, requests each Joint choice, inspects a refusal and deliberately reselects through Chat and the actual plugin/MCP path.
  then:
    - The shared inspector retains the requested choice/refusal while successor planning runs and None sends explicit joint:none, connector:none.
    - Only the exact loaded accepted candidate reaches guarded Run through Use this plan.
    - Existing omitted-joint requests retain legacy normalization and multi-contact failure cannot apply partly.
  covers:
    - clay.cut_connector_workflow.plane_request_and_apply
- id: clay.cut_connector_workflow.scenario.panel_cancel_and_late_reply
  given:
    - A routed project with Texture, Colors, Curve split and cut_plan entries, and a paused cut-plan job.
  when:
    - Each panel opens in both orders, then Back or Close occurs before the paused response arrives.
  then:
    - Only one panel stays open, Split uses the intended header/segments and Back restores Chat without a new route/tab.
    - Only this inspector's work/overlays/choice clear, and the late response cannot reopen it.
    - A deliberate reopen requires fresh loaded assets and acceptance under the same authenticated account scope.
  covers:
    - clay.cut_connector_workflow.panel_lifecycle
- id: clay.cut_connector_workflow.scenario.state_and_target_proof
  given:
    - Routed curve/plane sessions with development rows, OFF choice, small geometry, blocked tool, stale candidate, partial connection, missing asset and timeout/error controls.
  when:
    - The operator follows controls through assessment/cancel/retry, Apply error/success/Undo, Print states and replacement availability states on phone portrait/landscape and desktop.
  then:
    - Requested joint/marks survive failures; readiness and recovery match the real condition, with no infrastructure error relabeled Too small.
    - Development displays Geometry checked. Printing and repair are not yet qualified. and cannot become a production pass.
    - Actual meshes and added/removed patches are visible, replacement scope is explicit and all relevant targets measure at least 44 by 44 CSS px.
    - Screenshots/video cover dark and reduced-motion behavior and receive a visible-result critique.
  covers:
    - clay.cut_connector_workflow.visible_states_and_access
- id: clay.cut_connector_workflow.scenario.complete_job_and_local_release
  given:
    - Frozen useful fixtures, actual S1c/S4 physical evidence and completed dependency gates for both families/material investigations.
  when:
    - Independent verification follows all six operator steps through both real Local paths and repeats the installed behavior after the release workflow and bin/clay update.
  then:
    - Both paths automatically plan, inspect exact outputs, Apply once, export hosts/key/spare, support printed assembly and export one stored replacement without recutting.
    - Any missing useful case, per-cut manual work, unqualified holding Press or value-changing cost invokes the scope tripwire before a reduced release claim.
    - The release record names passed local checks, physical evidence and observed Clay Local behavior, and names every unavailable check honestly.
  covers:
    - clay.cut_connector_workflow.operator_and_release
- id: clay.cut_connector_workflow.scenario.worker_and_hosted_refusal
  given:
    - Real Local and hosted-control callers plus worker tool discovery and direct loopback WorkerActor dispatch.
  when:
    - Each caller inspects or invokes reprint_connector and the new cut-plan/Print actions.
  then:
    - Local callers use common candidate/replacement code; workers never advertise the replacement tool and direct dispatch refuses it.
    - Hosted control/tool/UI requests refuse before any job starts, preserving existing show_user/export_print boundaries.
    - No H1/H2 transport, hosted authorization/export-worker or hosted UI capability is introduced.
  covers:
    - clay.cut_connector_workflow.local_only_guard
```

The verification entry declares future tagged production-caller anchors. Real
geometry, physical records and browser proof establish different parts of the
contract. Fixture-only UI success cannot prove readiness or a printed result.

Acknowledgment, 22 October 2026: `reprint_connector` is in `@not_on_worker`, so
worker discovery leaves it out and a direct WorkerActor call through the loopback
path refuses it. Its adapter and `Clay.CutConnections.reprint/3` refuse hosted Clay
before any read, job or file. Tests tagged `local_only_guard` cover both. The
LiveView reprint action is still open.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.cut_connector_workflow.curve_and_setup
    - clay.cut_connector_workflow.plane_request_and_apply
    - clay.cut_connector_workflow.panel_lifecycle
    - clay.cut_connector_workflow.visible_states_and_access
    - clay.cut_connector_workflow.operator_and_release
    - clay.cut_connector_workflow.local_only_guard
```

C3 extends export_print source selection only. reprint_connector still uses its stored replacement admission and export report. Draft printing does not run a cut, apply a connector or change Main.

The export_print adapter accepts explicit omission of saved print extras for a full or draft package. reprint_connector retains its existing stored-byte admission and Local-only guard. This option does not apply a cut, change Main or alter connector qualification.
