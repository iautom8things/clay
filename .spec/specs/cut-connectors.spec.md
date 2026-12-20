# Cut connector geometry and admission

Generate separate replaceable connectors through both existing cut plugins.
Automatic admission concerns the complete finished assembly, its surroundings
and its repair route. The fixed useful fixtures establish the product scope.

## Intent

Start Snap development from the canonical R1 `w3p3` two-latch H key. The measured
beams are 9.62 × 1.2 × 3.3 mm with 0.6 mm roots. The exposed key footprint is
16.2 × 14 mm, the prototype pocket is 3.7 mm deep and the comparison solid stock
is 19 × 16.8 × 4.9 mm. The grip and fins protrude 1.8 mm and 1.5 mm. These values
identify the starting prototype, not a released manufacturing profile. The
original generator and failed controls are not part of this repository.

The independent Press experiment starts with the connector plan's recipe: a 4.4 × 2.4 mm
core, 13 mm per end, four 0.8 mm ribs per end, 8 mm active length, a 1 mm lead,
4.8 × 2.8 mm smooth bores and 0.30/0.40/0.50 mm development rib heights. Freeze
one surviving point through the staged gates. Do not expose a geometry search
to the operator.

```yaml spec-meta
id: clay.cut_connectors
kind: module
status: draft
summary: Fixed replaceable connectors admitted against actual complete geometry and finite bounds.
surface:
  - py/src/clay_py/cut_connectors.py
  - py/src/clay_py/mechanics_world.py
  - py/src/clay_py/mechanics_pool.py
  - lib/clay/mechanics/spec.ex
  - plugins/curve_split/main.py
  - plugins/split/main.py
  - plugins/compliant/lib/compliant/compliant.scad
  - plugins/compliant/lib/compliant/cut_key.scad
decisions:
  - clay.decision.connector_repair_and_exterior
  - clay.decision.finite_connector_qualification
```

```yaml spec-requirements
- id: clay.cut_connectors.choices
  priority: must
  statement: >-
    Both real cut plugins must support Glue plug, Press-fit plug, Snap connector
    and None. Curve must default to Glue. Plane must preserve omitted-joint
    legacy dowel/glue normalization, while explicit joint:none, connector:none
    produces no connector and no retention claim. Legacy connector:none must
    retain its glue-only meaning. Conflicting enums must refuse. The existing
    positive-gap press clearance must remain a Glue preset. New Snap and Press
    must each produce a separate replaceable part with sockets in both hosts
    and their own truthful retention semantics.
- id: clay.cut_connectors.fixed_families
  priority: must
  statement: >-
    Shared runtime and compliant-library generators must implement one versioned
    two-latch H-key family starting from canonical w3p3 geometry, plus one
    independently measured sacrificial ribbed Press plug with smooth host bores.
    Each H-key relation must have a=key, b=its respective host and flex.body=key,
    measured real latch geometry, the exterior insertion axis and beam directions
    in the correct key frame. Library/runtime parity must have symmetric-difference
    volume at most 0.001 mm^3 and boundary deviation at most 0.02 mm for all final
    key, pocket, root, ramp, lip, release and seating geometry. Family revisions
    must retain provenance and restart the applicable feasibility gates.
- id: clay.cut_connectors.actual_cap
  priority: must
  statement: >-
    Both plugins must register connector frames to actual finished cap triangles
    with recorded triangle/barycentric identity and preserve the checked cut and
    original pull. H-key X must follow that pull, Z the exterior entry direction
    and Y=Z cross X. Every key, pocket, required-stock solid, exterior patch and
    witness must share that registration. Admission must inspect actual full
    hosts and final cutters, including genuinely nonplanar caps, rather than
    admitting from a requested height, cap mean, nominal plane or proposal field.
- id: clay.cut_connectors.exact_world
  priority: must
  statement: >-
    Production admission must preserve upstream cut/thickness/contact/pull
    refusals and check exact complete hosts, final connectivity, residual stock,
    authorized exterior changes, setup, all seated intersections and every
    insertion/repair collision participant. Exactness must survive Mechanics.Spec,
    cache loading, packing and worker initialization, with content-plus-accuracy
    keys or strongest-accuracy promotion independent of first-use order. Bounds
    may discard distant pairs; simplified meshes must never decide a pass.
    Multi-cut and multi-contact results must pass every required connection
    together, with no partial commit or glued secondary connection hidden in Snap/Press.
    Load, final stock, world and play must share one immutable validated row,
    original context/setup and actual emitted host/key bytes, final print records,
    registrations and installed copies. Final-body native assessments must remain
    inside the owned worker deadline. Missing, stale, contradictory or unassessed
    scoped evidence cannot become complete admission; ordinary findings remain visible.
- id: clay.cut_connectors.bounded_automatic
  priority: must
  statement: >-
    Default useful cases must receive deterministic automatic placement without
    manual centers, directions, sockets or per-cut qualification. The finite
    search must stay within 64 center proposals, four discrete directions per
    center, 12 exact placements and three complete witnesses, with shared 20 s
    proposal, 30 s individual full-check and 120 s request budgets across all
    cuts in stable round-robin order. An unassessed connection must remain
    incomplete. Results must distinguish measured placement failure, no candidate
    in the finite pool and exhausted budget. Pool failure must not claim universal
    geometric impossibility. Reversible sampling/ranking changes may preserve
    these bounds and the unchanged fixed-fixture acceptance gates.
    A late placement refusal must resume those same ranked pools after restoring
    the rejected edit and rebuilding dependent edits. Every changed attempt must
    recheck all connections after actual export without resetting counters or the
    earliest deadline. Rejected identities/reasons stay separate from final artifacts.
- id: clay.cut_connectors.assembly_and_repair
  priority: must
  statement: >-
    Admission and the saved guide must use the same validated complete-host
    witness: close hosts along the unchanged pull, insert the H key from the
    accepted exterior direction and seat both latches, then release or sacrifice
    the key, withdraw its surviving body without driving fragments into a host,
    remove every retained fragment through the freed channel and then separate
    the hosts in the validated order. Checks must include
    simultaneous contacts, compressed insertion, overtravel, full actual tool
    and reaction/holding motion, broken grip/fin, connected-root and jagged-fragment
    cases against both hosts, the surviving key and surroundings. Press must have
    its own validated extraction/wear route. Repair must preserve both hosts
    without drilling, gouging, socket enlargement or an unlisted tool. A different
    coupon sequence, pad clearance or assumed Boolean head removal must not
    establish the intended witness.
- id: clay.cut_connectors.service_load
  priority: must
  statement: >-
    Each connector and each governing control section must be charged the entire
    original connected component, counting installed instances once and excluding
    print spares, with every gravity direction, no support/load-sharing credit
    and no moment cancellation. With g=9.80665 m/s^2, exact mass M in kg and
    R=sum(m_i*distance(COM_i,O)) in kg*m, admission must compare F=3*g*M N and
    B=3*g*R N*m against raw measured capacities and a conservative combined-load
    envelope at the stated origin. Factor 3 must apply once. Cycles and multiple
    ground contacts must retain complete component demand; disconnected neighbors
    affect collision only. Unknown density, unsupported material or unbounded
    moving attachments must refuse. Ordinary checker findings remain constraints.
- id: clay.cut_connectors.coupled_play
  priority: must
  statement: >-
    The complete two-host H-key assembly must have a conservative enclosure over
    worst loose dimensions and every allowed normal key float, using actual H
    lobes/pocket shoulders, side faces, both latch lips and floors. It must bound
    relative yaw, pitch and roll each at most 2 degrees and seam-center lateral
    displacement at most 0.3 mm, unloaded and at admitted static load, before and
    after repair. Saved limiting poses must pass independent Boolean checks and
    later physical measurement. A centered key, independent per-end scalars or
    inherited axial tongue/float formulas must not establish a pass. An unbounded
    revision must refuse without adding a general motion optimizer.
```

The original finite placement recipe in 06 is the reproducible S1a starting
experiment. Its 19 × 16.8 mm exterior patch, maximum 4 mm inward flattening and
clear outward prism through source bounds are development limits. Its radial
sampling may miss the 22 mm shoulder stock interval. Neither that warning nor a
manually placed 24 mm neck proves the automatic result. Preserve the useful
fixture and budget while measuring and correcting the reversible sampling choice.

S1a adds development-only shared runtime/SCAD generators and actual `main(req)`
plan checks on the frozen useful cases. The reversible sampler replaces 5/9
with 0.64 while preserving the request's 64-center budget. Canonical parity and
ordered clean-fragment CAD clearance do not complete full-tool, jagged-remnant,
worker, load, play or physical gates. The original pool miss and a nominal
0.32 mm lateral-play counterexample remain failures. No released row exists.

S1b stock assessment now consumes the profile/load unit's validated row and
the actual generator's separately retained original hosts plus all final hosts.
It checks per-host original/final envelopes and retained bound shapes at every
declared directional/first-layer corner, with hashes and actual registration
frames. Unknown data remains unavailable, failed membership refuses the whole
stock result, and synthetic positive controls grant no qualified choice.
Exact-world sequence, complete actual repair and coupled play remain unresolved.

An early review found a plane request that registered a connector on the
wrong contact and a proposal timeout reported as a pool miss. The repair clips
registration to both named hosts' finished-cap footprints, requires pair-owned
stock and clears the rigid Press core against every returned host. Real
three-host/two-contact and mixed-result refusals now cover those paths. Proposal
exhaustion stays incomplete. These repairs do not satisfy the missing complete
actual-tool or adverse-remnant witness.

Press now records partial rigid-core first-seat, complete-host closure/separation
and both retained-host extraction branches against all returned hosts. A core
path collision rejects the candidate within the existing shared budgets.
Undeformed rib collisions remain separate controls. This adds no deformation,
grip, tool, force, wear or flush-fracture recovery evidence. The witness remains
incomplete and production Apply remains unavailable.

```yaml spec-scenarios
- id: clay.cut_connectors.scenario.four_choices_and_legacy
  given:
    - Real curve and plane requests for the fixed source meshes, plus a saved omitted-joint plane request.
  when:
    - Each explicit Joint choice runs through main(req), including joint:none with connector:none and conflicting joint/snap enums.
  then:
    - Curve initially selects Glue; all four labels map to distinct intended behavior in both paths.
    - Explicit None produces no connector; legacy connector:none still yields glue-only behavior; omitted joint preserves the saved legacy output.
    - Conflicting enums refuse and the old positive-gap press preset makes no new holding-Press claim.
  covers:
    - clay.cut_connectors.choices
- id: clay.cut_connectors.scenario.generator_parity
  given:
    - Canonical w3p3 meshes and the named runtime/library key and paired-pocket generators.
    - The independent frozen Press recipe and both real-plugin plan branches.
  when:
    - Independent Booleans and boundary comparisons inspect the actual generated final solids and relation frames.
  then:
    - Key/pocket/root/ramp/lip/release/seat differences stay within 0.001 mm^3 and 0.02 mm.
    - Each H-key relation uses key as a and flex.body, its own host as b and the actual exterior insertion direction.
    - Press uses smooth bores and its own replaceable ribbed plug, with no transferred latch/friction claim.
  covers:
    - clay.cut_connectors.fixed_families
- id: clay.cut_connectors.scenario.actual_cap_and_nonplanar
  given:
    - The unchanged 150 mm torso/arm with 22 mm shoulder and genuinely nonplanar sleeve cut, and the 160 mm head/torso with 24 mm neck and explicit plane cut.
    - The corrected cylinder cap at Z=29.508195877 mm and its deliberately misregistered Z=30 mm control.
  when:
    - Both real plugin entrypoints generate candidate frames from actual cap triangles without supplied datum or direction.
  then:
    - Every accepted output records actual triangle/barycentric registration and the unchanged pull in a shared frame.
    - The curved acceptance target has measured nonplanarity after cap generation; varying height alone does not satisfy it.
    - The historical corrected cylinder still passes its original checker and the misregistered collision still refuses.
  covers:
    - clay.cut_connectors.actual_cap
- id: clay.cut_connectors.scenario.exact_worker_obstruction
  given:
    - A neighbor above 20000 faces with a thin insertion blocker, a clear control and repeated content requested first at coarse and then exact accuracy.
  when:
    - Actual Mechanics.Spec loading, packing and one-worker/multi-worker execution assess both controls in both load orders.
  then:
    - Every route rejects the blocker and accepts the clear geometry consistently using exact collision participants.
    - No cached coarse solid or path-dependent first-use result can grant readiness.
  covers:
    - clay.cut_connectors.exact_world
- id: clay.cut_connectors.scenario.multi_contact_and_search_limits
  given:
    - The fixed useful cases, 5.5 mm narrow-arm and 8 mm neck controls, plus two-cut work with one incomplete connection.
  when:
    - Automatic assessment runs with captured proposal/exact/witness counts and shared wall-clock budgets, including a deliberately exhausted request.
  then:
    - Counts stay within 64 centers, four directions, 12 exact placements and three witnesses, and budgets stay within 20/30/120 seconds as applicable.
    - No request multiplies its total budget by cut count or admits a partial multi-contact result.
    - Measured stock refusal, finite-pool miss and Check incomplete remain distinct; no manual center or model rescaling supplies the useful-case pass.
  covers:
    - clay.cut_connectors.bounded_automatic
    - clay.cut_connectors.exact_world
- id: clay.cut_connectors.scenario.complete_repair_witness
  given:
    - Complete useful-scale hosts, the final H key, full measured tool and reaction envelopes, and bridge/catch/root/jagged/broken-grip adverse cases.
    - The failed head-first control in which a retained fragment intersects the surviving key.
  when:
    - The intended hosts-first insertion and ordered body/fragment withdrawal are checked against both hosts and all surroundings.
  then:
    - Only the guide's exact complete sequence can pass; a valid alternate coupon sequence cannot substitute.
    - Every remnant has an actual accessible removal path, and the failed head-first control stays failed.
    - Host gouging, drilling, enlarged sockets or an inaccessible broken grip refuses repair readiness.
  covers:
    - clay.cut_connectors.assembly_and_repair
- id: clay.cut_connectors.scenario.independent_load_oracle
  given:
    - Analytic masses 0.100 kg at 0.050 m and 0.020 kg at 0.010 m from the profile origin.
    - A development capacity box of 6 N and 0.20 N*m with an explicit combined envelope.
  when:
    - Both real plugin paths compute service demand and repeat with 0.200 kg at 0.100 m plus 0.020 kg at 0.010 m.
  then:
    - The first case produces 3.530394 N and 0.15298374 N*m and passes only when the combined envelope contains the pair and the separate 5 N retention floor passes.
    - The second produces 6.472389 N and 0.59428299 N*m and refuses that box.
    - A three-node cycle, two ground contacts and changed parent/world rotation preserve full-component worst-gravity demand.
  covers:
    - clay.cut_connectors.service_load
- id: clay.cut_connectors.scenario.play_at_extreme_float
  given:
    - The complete two-host H-key assembly at the released row's worst loose bounds and both extremes of normal key float.
  when:
    - Independent saved limiting-pose Booleans and the contact enclosure bound all relative rotations and seam-center displacement.
  then:
    - A ready assembly stays within 2 degrees yaw/pitch/roll and 0.3 mm lateral play unloaded and at the admitted load.
    - Any unbounded or excessive pose refuses even when the centered nominal key looks aligned.
    - The same directions become measurements before and after physical repair.
  covers:
    - clay.cut_connectors.coupled_play
```

The verification entry below declares future tagged production tests. It records
no existing pass. Geometry, load and play oracles use independent values or solids.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.cut_connectors.choices
    - clay.cut_connectors.fixed_families
    - clay.cut_connectors.actual_cap
    - clay.cut_connectors.exact_world
    - clay.cut_connectors.bounded_automatic
    - clay.cut_connectors.assembly_and_repair
    - clay.cut_connectors.service_load
    - clay.cut_connectors.coupled_play
```


Both production plugin main functions now report a scoped finite-profile and component-load assessment after their final emitted print rotations. Independent analytic software fixtures cover both demand pairs, original graph cycles/grounds, exact copies, canonical origins and refusal paths. The result retains complete:false, ready:false and production_apply:false. Qualified-stock containment, full-world sequence collision, play, complete repair and physical evidence remain open.

The subsequent world software check reads final emitted host/key bytes, replaces the original source collision body, preserves every captured instance and evaluates fixed continuous translation stages through real one/multiple-worker initialization. Its geometric subset may clear or refuse; complete assembly/repair stays unavailable. Unsupported runtime fragments, actual tool/contact/reaction, Press deformation/wear, coupled play and physical qualification remain open. No exploratory fragment route is accepted. All overall readiness/application/completion flags remain false.

The shared coupled-play result now binds each required connection/copy to the
same complete final host/key solids inside the owned world's seated-key worker
stage. Actual-cap registration, installed frames and final-byte/loaded geometry
identities remain evidence of inputs only. No reviewed free-key/full-float
coupled enclosure, retained non-collinear contact argument, error/contact
coverage or complete-seam reference exists. Numeric yaw/pitch/roll and lateral
bounds, loaded displacement and repaired-contact preservation stay unavailable.
Both real mains publish those proof gaps without changing collision semantics
or promoting synthetic rows. The retained lateral and angular negative controls,
production refusals and all physical gates remain open.

The ExUnit manifest test anchors the menu choices and default normalization in
`clay.cut_connectors.choices`. It does not establish emitted geometry, retention
or physical qualification. Python tests exercise geometry and admission; printed
measurements remain separate gates.
