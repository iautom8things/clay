# Finite connector profiles and physical qualification

Production readiness requires modeled geometry, a released manufacturing profile
and current project checks. None can stand in for either of the other two.

## Intent

Keep one checked-in finite table, without a profile service or calibration UI.
Qualify the weakest admitted stock, full actual tool and process once, then admit
fresh contained hosts automatically. Basic and Matte remain separate material
products with separate evidence. A Basic pass cannot conceal a Matte failure.

```yaml spec-meta
id: clay.connector_qualification
kind: policy
status: draft
summary: Released finite profiles require traceable printed capacity and host-preserving repair evidence.
surface:
  - py/src/clay_py/cut_connectors.py
  - docs/COMPLIANCE.md
  - docs/ASSEMBLY.md
decisions:
  - clay.decision.connector_repair_and_exterior
  - clay.decision.finite_connector_qualification
```

```yaml spec-requirements
- id: clay.connector_qualification.finite_profile
  priority: must
  statement: >-
    Each immutable released row must identify schema/revision/status, exact
    family/generator/geometry hashes, both host and connector material products,
    measured density upper bounds, printer/process/nozzle/layer/slicer identity,
    connector rotation and finite allowed host rotations/tolerances, seam/support/
    roof rules, measured directional dimensional-error intervals including
    first-layer growth, per-host required-stock solids and control-section frames,
    minimum ligaments/free-edge distances, full tool/reaction meshes/revision and
    measured reach/stroke bounds, raw directional force/moment and combined-load
    capacities, insertion/extraction maxima, measured temperature/conditioning/dwell
    bounds, repair method and evidence/package/specimen/calibration/reviewer hashes
    or records, all with units. Unknown/development/missing/out-of-range governing
    data must refuse production readiness. Profiles must remain a checked-in table.
- id: clay.connector_qualification.automatic_membership
  priority: must
  statement: >-
    Runtime must admit a fresh host only by exact profile identity/process/orientation
    match, finite measured bounds and conservative required-stock containment in
    the original host, plus final residual-stock/connectivity, exact-world, load,
    play and complete tool/repair checks. A thin shell or nearby free edge must
    not substitute for the qualified solid envelope. The actual print recipe must
    make the required stock solid; the initial one-printer experiment must cost
    its 0.4 mm nozzle, 0.20 mm layer and whole-host 100 percent infill assumption
    explicitly unless an implemented, proven alternative provides that stock.
    Generic pla must remain unresolved. New admitted cuts must need no per-cut
    CAD, manual placement, physical qualification or subjective coupon comparison.
    Every scope must consume the same validated immutable row and complete final
    emitted bodies/poses. Distinct original cut hosts and the original installed
    graph retain their separate stock and load roles. A passing load or stock
    subset must not erase unknown play, tool, repair or physical requirements.
- id: clay.connector_qualification.governing_capacity
  priority: must
  statement: >-
    All Snap rows must pass tight strain at most 85 percent of the applicable
    material limit and predicted simultaneous step insertion at most 40 N, plus
    all physical gates. Finite-ramp rows must also pass predicted loose hold at
    least max(5 N, factored service demand). A printed-positive-catch row may keep only its
    non-governing analytical cam-out estimate null and visibly unrated, while
    supplying measured minimum latch/lip capacity, independent host-pocket/waist
    capacities and every governing combined-load bound with process/stock/error/
    tool/evidence identity. Physical lower bounds must cover max(5 N, factored
    retention demand) and other factored interface demands; measured complete-step
    insertion must be at most 40 N. Basic permanent_catch must never become a
    guessed force or acknowledgment waiver. Press must use independent measured
    hold/extraction/host-wear capacity rather than invented friction or Snap data.
- id: clay.connector_qualification.nominal_before_integration
  priority: must
  statement: >-
    After S1a/S1b and before S2 candidate/transaction integration, S1c must cost
    and physically test four nominal complete assemblies: Snap and Press in PLA
    Basic and PLA Matte, each with its identical spare on useful-scale full hosts.
    Exact real-plugin development STLs, hashes, intended orientations and a
    recorded manual slice recipe may supply this screen. Actual seating,
    retention, first separation with the selected full tool/reaction method,
    complete remnant removal, unchanged-host inspection and stored-spare install
    must be recorded, including failure. A mechanism revision must repeat this
    gate; ambiguous repeats require investigation before expansion. Only a useful
    surviving family may freeze its stock/recipe and proceed; the screen must not
    release a row or imply statistical qualification.
- id: clay.connector_qualification.costed_full_gate
  priority: must
  statement: >-
    After finished S3 export and before S4 printing or S5/S6 UI work, the physical
    owner must record exact packages, equipment availability, filament/print time,
    hands-on cost and a specimen matrix with numeric nominal/maximum-loose/
    maximum-tight error corners defined from calibration. The baseline must be
    at least 56 two-host assemblies with connector and spare: 48 weakest-envelope
    assemblies across two families and eight complete useful assemblies
    covering both retained paths, both materials and both families. Fresh-transfer
    specimens must not replace either retained useful model and must increase
    the count wherever they need separate specimens. Per family this must
    include at least 18 force assemblies for two materials times three corners
    times three repeats, and 24 adverse repair specimens for four modes times
    three repeats times two materials, reusing force assemblies only when valid
    and adding at least six. Added orientations, required coverage, failed
    iterations or revisions must increase the recorded count/cost. Material cost
    or solid-host demands that change intended value must invoke the owner scope
    tripwire before expansion.
- id: clay.connector_qualification.printed_acceptance
  priority: must
  statement: >-
    S4 must slice exact production 3MF bytes and physically test the weakest
    required-stock hosts at worst tested reach/error corners, both actual host
    rotations and intended connector rotation, inspecting line counts, roots,
    lips/roofs, seams, supports, support removal and first-layer growth. Measurements
    must include complete insertion steps at most 40 N, retention at least
    max(5 N, factored demand), combined key/interface/root/ledge loads, the
    2-degree/0.3-mm complete-host play limits unloaded and loaded, and a 24-hour
    seated recheck within measured environmental bounds. Full actual-tool repair
    must cover bridge, catch, root and jagged-connected fragment modes, broken
    grips/fins and real force reaction, remove all remnants, preserve both hosts
    and accept the stored spare, then repeat seating/retention/load/play checks.
    Retained useful fixtures and a fresh automatically admitted transfer host
    must pass. Only passing rows may release; failed Matte rows remain visible.
- id: clay.connector_qualification.evidence_custody
  priority: must
  statement: >-
    Every fixed fixture must retain generator/source/cut/scale/transform/code/
    profile/output/package hashes, synthetic provenance, expected refusal stage
    and specimen IDs. The unchanged targets must include the 150 mm torso/22 mm
    genuinely nonplanar shoulder, 160 mm figure/24 mm explicit-plane neck,
    5.5 mm narrow-arm and 8 mm neck refusals, corrected/misregistered cylinder
    controls and retained mechanical/repair failures. Printed records must bind
    archive/build item/orientation, printer/spool/lot/conditioning, recipe/tool
    revision, dimensions, calibrated gauges, force/moment direction, temperature,
    dwell, photos and remnant/host condition, retaining failures. Automated
    projects/meshes/cache/runs/exports must stay under owned temporary roots,
    settle jobs/history and restore global settings/plugin registry with serial
    execution where needed. They must never fall back to Clay Local projects or
    meshes outside the owned roots. Screening evidence must not claim remote-model strength, impact,
    fatigue, cycle life or statistical reliability.
```

The connector plan and its qualification findings define the staged evidence
burden. Current w3p3 Matte values of 5.2 N modeled hold,
2.3 N insertion per latch and 1.335 percent tight strain do not satisfy S1c or S4.
The 0.9 mm proposed CAD release motion also needs its own measured force/reaction;
the 0.7 mm tight insertion bend cannot establish release behavior.

S1a's `development-v1.json` records canonical source hashes, unmeasured physical
capacities and the independent Press CAD choices. Frozen synthetic source recipes
and failed controls live in `test/fixtures/cut_connectors/`. Real plugin plans
produce development solids and refuse production run. There are no physical
specimens, released process rows or qualification passes in that record.
The S1b stock software retains distinct original hosts and checks each named
original and final host against explicit hashed per-corner stock/bound solids
from the same validated finite row. Directional and first-layer endpoint
combinations, control frames, final connectivity and later-contact material
loss are checked without a source/pair union. Both actual mains publish the
scoped result. Synthetic box or caller rows establish software membership
only. No production row, printed measurement, complete-world sequence or
coupled-play pass follows; ready/apply/complete remain false.

Coupled-play input binding now reuses the owned exact world's seated-key stages
through both actual mains. It records the complete final host/key identities,
registration and every installed copy, while refusing missing or contradictory
metadata. A clear rigid pose and a passing strength capacity do not establish a
conservative coupled enclosure, stiffness, wear or post-repair contact retention.
All play bounds and unloaded/loaded pre/post-repair states remain unavailable
without the reviewed argument and governing evidence. Press inherits no H-key
certificate. Production rows remain empty and physical qualification stays open.

The repaired evidence pack adds an actual two-contact Press request found in
review, a mixed-contact whole-result refusal and a proposal-only timeout. Prior
packs and the failed review findings remain retained. These are software geometry records,
with no new printed or complete-tool evidence.

```yaml spec-scenarios
- id: clay.connector_qualification.scenario.complete_released_row
  given:
    - A development row for w3p3 and a candidate released row with exact material/process/tool evidence.
  when:
    - Runtime evaluates development status, a missing directional bound, an unknown physical capacity and a fully populated measured row.
  then:
    - The first three return explicit unavailable results without production Apply.
    - The populated row can proceed only through its exact geometry/process/error/environment/capacity bounds and current project checks.
  covers:
    - clay.connector_qualification.finite_profile
- id: clay.connector_qualification.scenario.fresh_stock_membership
  given:
    - A released weakest-stock envelope, a fresh same-scale host containing it, a connected thin shell and a generic pla material assignment.
  when:
    - Runtime transforms required stock and tests original/final stock plus the exact recorded print setup.
  then:
    - The fresh contained host needs no manual CAD or per-cut print and can pass the remaining checks automatically.
    - The shell and unresolved pla refuse; a different nozzle, layer, infill, orientation or tool cannot borrow the row.
    - The initial 0.4 mm/0.20 mm solid-host recipe and any changed cost remain explicit.
    - A changed emitted body, print record, row, context or registration invalidates dependent evidence; missing or malformed scoped results stay unavailable or incomplete.
  covers:
    - clay.connector_qualification.automatic_membership
- id: clay.connector_qualification.scenario.positive_catch_and_press
  given:
    - Basic reports permanent_catch with null analytical hold; Matte has a finite-ramp model; Press has no latch evidence.
  when:
    - A positive-catch row supplies measured governing capacities and another omits a lip capacity, while finite-ramp and Press rows are assessed independently.
  then:
    - Basic's analytical estimate stays null/unrated and only complete printed capacities can satisfy its floor, combined envelope and process/stock bounds.
    - Missing governing capacity refuses; no guessed 5 N value or owner checkbox grants qualification.
    - All Snap rows, including positive catches, retain 85-percent tight-strain and 40 N predicted summed-insertion checks; finite-ramp rows also retain loose hold, and Press needs its own hold/extraction/wear evidence.
  covers:
    - clay.connector_qualification.governing_capacity
- id: clay.connector_qualification.scenario.nominal_first_separation
  given:
    - Four costed nominal real-plugin assembly/spare packs for Snap/Press times Basic/Matte and an available human printer/operator.
  when:
    - S1c prints and measures seating/hold, first full-tool separation, remnant cleanup and saved-spare installation in unchanged useful hosts.
  then:
    - All observations and failed specimens are retained before S2 may start for a surviving useful family.
    - A tool that cannot make the first separation fails the gate; no transaction/UI work or 56-assembly expansion substitutes for it.
    - No nominal pass marks a released profile and a revised mechanism repeats the screen.
  covers:
    - clay.connector_qualification.nominal_before_integration
- id: clay.connector_qualification.scenario.full_matrix_and_cost
  given:
    - S3's actual immutable packages, measured numeric error intervals and a proposed one-printer/orientation-pair matrix for two families and materials.
  when:
    - The physical owner slices and costs the complete qualification plan before S4 prints or S5/S6 begin.
  then:
    - The plan accounts for at least 48 weakest-envelope plus eight retained-useful assemblies, each with its connector/spare, and all three repeats/corners and four repair modes.
    - Fresh-transfer specimens cannot replace either retained useful model; equipment, filament, print hours and hands-on hours include every extra specimen, orientation and failed iteration.
    - A value-changing cost invokes the owner scope tripwire with concrete packages before expansion.
  covers:
    - clay.connector_qualification.costed_full_gate
- id: clay.connector_qualification.scenario.printed_release_or_failure
  given:
    - Exact 3MF specimens at numeric nominal/loose/tight corners, weakest stock and maximum tested reach, plus retained useful and fresh transfer hosts.
  when:
    - The human operator measures full-step insertion, pullout, combined loads, play, 24-hour dwell and all adverse full-tool repairs, then installs each stored spare.
  then:
    - A released row has at least 5 N or greater factored retention, at most 40 N insertion and at most 2 degrees/0.3 mm play before and after repair under admitted conditions.
    - Cracking, gouging, drilling, enlarged sockets, inaccessible debris, unsupported manufacture or a failed transfer case prevents that row's release.
    - A Basic pass leaves failed Matte visibly unsupported and no software override erases the failure.
  covers:
    - clay.connector_qualification.printed_acceptance
- id: clay.connector_qualification.scenario.fixture_and_specimen_custody
  given:
    - The frozen shoulder/neck sources and refusal controls, synthetic manifests, scoped temporary project roots and exact package hashes.
  when:
    - Automated real-plugin/worker/export tests run and printed specimen results, including failed repairs, are attached.
  then:
    - Every source/cut/transform/profile/package/build-item/specimen relationship is traceable and failures retain measured setup and host/remnant condition.
    - All generated paths stay under the owned root, jobs settle and global state restores, with no access to Clay Local projects or invented stand-in meshes.
    - The record describes screening at a qualified interface/control section without lifetime or arbitrary remote-model strength claims.
  covers:
    - clay.connector_qualification.evidence_custody
```

The verification entry declares future tagged anchors for executable admission,
profile and evidence-manifest checks. Those tests must point to actual physical
records when a released row is admitted. Tagged tests alone cannot replace human
printing and measurement, and no physical pass is recorded by this draft.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.connector_qualification.finite_profile
    - clay.connector_qualification.automatic_membership
    - clay.connector_qualification.governing_capacity
    - clay.connector_qualification.nominal_before_integration
    - clay.connector_qualification.costed_full_gate
    - clay.connector_qualification.printed_acceptance
    - clay.connector_qualification.evidence_custody
```


The finite-row software validator now checks governing identity, named products/density, process/orientation, directional errors, stock/tool custody, raw combined capacities, environment and evidence records. Snap explicitly maps its product to the captured existing material model and cannot raise strain_once. Synthetic rows live only in test-owned fixtures. Production qualified_processes remains empty; no physical or qualification gate is satisfied by this software result.
