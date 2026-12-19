# Compliant joints: snaps, pins, clips, hinges and springs that bend

This doc explains how Clay handles printed parts that bend. It covers how you
declare a compliant joint, what Clay measures from the meshes, which checks it
runs and which library modules draw the features. It is for users who want to
know why a snap passes or fails, plugin authors who build on the compliant
library, and contributors who work on the mechanics checks. The cut connector
sections describe Snap and Press joints for cut parts, which are still in
development.

This is the contract for every joint in which printed plastic bends: snap
fits, snap pins and other connectors, clips, ring snaps, detents and
ratchets, grip fins and crush ribs, living hinges, printed springs and
bistable switches. It extends docs/ASSEMBLY.md section 3 and replaces its
flex rules where they differ: the `flex` fields of 3.1, "Flex" in 3.3, and
the snap allowance in 3.4. If code and this file disagree, fix one of them in
the same change.

## Cut connector development

Both cut plugins accept `joint:glue`, `joint:press`, `joint:snap` and
`joint:none`. Curve defaults to Glue. Plane preserves omitted-joint behavior,
including legacy `connector:none` meaning glue only. An explicit plane None
uses `joint:none, connector:none` and provides no retention. Explicit plane
Snap/Press also use `connector:none`; conflicting enums refuse. The legacy
positive-clearance `fit:press` remains a Glue preset.

Snap and Press currently generate **development plan geometry only**. Their
`run` requests refuse before producing outputs. Plans contain the final edited
hosts, a separate wear part, hashed cavity/stock/compressed-envelope artifacts,
actual triangle/barycentric registration and a finite search report. They set
`ready:false` and `production_apply:false`. These flags do not bypass the
existing output bounds, owner authorization or hosted restrictions. The
owner acceptance, scene transaction and UI stages remain pending.

Both planning producers retain their actual final files in immutable cut bundles.
The bundle includes source/render observations, full cap and original arrays,
print records, checks and actual exterior patches. Raw host-minus-source numerical
remnants stay recorded separately from the producer's subtractive construction.
File validity grants no qualification, freshness or Apply permission. Source/render
correspondence, a coherent snapshot and trusted settings/request generations remain
explicitly unavailable. Snap/Press keep `complete:false` and their existing refusals.
Version 2 candidate keys bind the first publication's lifetime and canonical
manifest. Identical-content reuse preserves that winner; expiry edits cannot
validate under the original key. Lookup/copy can also check the original descriptor
manifest hash. Unsupported version 1 records stay archived without migration.
Local `Clay.CutPlan` lookup/copy now transports those exact historical declarations
through the bounded CLI. It checks current project permission and the canonical
stored project root before work and before return. Its separate manifest file
keeps the 16 MiB metadata bound and compact stdout. This grants no owner state,
freshness, acceptance or qualification. Current real capture remains unavailable.
Semantic reads retain an exclusively created regular descriptor. Python verifies
that allocated empty file before writing, and copy verifies its allocation and
final safe path before transferring ownership. Displaced names can leave owned
remnants; stalled regular-file I/O retains the operating system's latency limits.

### Cut inspection

`Clay.CutPlan.Inspections` holds each open Curve split panel's inspection in
Clay Local's memory. Only the authenticated ProjectLive process opens one. It binds
that browser's session row (never its token), the canonical project root and a
generation; each request binds the part's pose as it is then. Each new request,
revocation, panel change, Back, Close and covered Scene, History or Settings write
advances the generation, so a late preview, check or browser answer can't attach.
Only a change to what Generating is for stops it. A covered write keeps the
inspection busy until its outer call returns; it doesn't stop Generating or a cut.
An import that is already done writes nothing and covers nothing.
Registration, the exact loaded-asset acknowledgement and acceptance each revalidate
the retained candidate in a task. Allow exterior changes stays OFF until acceptance.
A consumer read neither creates acceptance nor clears it, except when the candidate
itself no longer checks out. A consumer without authority learns nothing. A restart
discards every inspection.

Each of those checks, and Apply's read, also runs `Clay.CutConnections.freshness/2`.
The live scene must be, byte for byte, the canonical scene the candidate was planned
on, and every file its plan hashed must hash the same: the input's render, each
object's render, its sources, their dependencies and literal imports, the hardware
catalog and the generated library. Anything else refuses as `stale`, naming the
scene or the file, and the owner plans again. That rehash is how edits outside the
covered writers are caught: native, SCAD, assembly, source and MCP edits don't
revoke an inspection, but they change what it hashes. Settings have no hash here.
Every settings writer is covered, so a change revokes the inspection.

What the plan saw but couldn't hash isn't refused. Each such input becomes a notice
in the inspection's state, for the owner to judge: an `include` or `use` it couldn't
resolve in the project (an OpenSCAD library path), a dependency outside the project's
roots, an `import` or `surface` with a computed file name or a file that isn't there,
a source too big to scan, or a part whose mesh it couldn't read. The scan for
imports skips comments. A literal import resolves as OpenSCAD reads it, next to the
importing file and then next to the part's own file, and only the file found is
hashed. The text reads "Clay can't confirm BOSL2/std.scad, which lid includes
from a library path, is unchanged since the plan. If it changed, plan again." A plan
of meshes and project files has none. Python, OpenSCAD and the plugin code get no
notice: Apply commits the plan's own bytes, which the owner inspected, so a runtime
change can't alter them, and a Clay update restarts Clay Local, which discards every
inspection.

Acceptance approves inspected exterior geometry only: it qualifies no mechanics,
tool or repair. A test-only synthetic fixture skips the freshness check, and its
state says `synthetic: true`.

Check's growth gate refuses any output that reaches past its part's box by more
than the plugin's allowance. `Clay.CutConnections.allowance/4` can lift that for
a run's cut connector only. It looks the candidate up itself and needs the
owner's current accepted inspection of it, with Allow exterior changes on, read
through `checked_read/4`. The run's input must be the one the candidate was cut
from, the connector's bytes must hash as retained, and it may reach only into
the box of its actual `connector_added` patch. Model pieces
and other outputs keep the gate, and a plan never lifts it. A connector whose
profile isn't released for production (`production_apply` true) refuses there too,
whatever was accepted: "Snap connectors are still in development: their geometry is
checked, but printing and repair aren't qualified, so Clay doesn't apply one yet."
Every Snap and Press profile is development today, so nothing lifts the gate outside
a test's synthetic inspection. A cut plan the gate refuses keeps its candidate for
inspection only (docs/PLUGINS.md 4.3).

Apply (docs/PLUGINS.md 4.5.6) reads the same accepted inspection again while it
holds the History lock, and that read decides: a covered write that began before
it settles revokes the choice and the Apply refuses. Clay's own scene change
then ends the inspection, so a second Apply needs a new acceptance. Glue and None
candidates apply. Snap and Press refuse at the growth gate above until a released
profile exists. The Curve split panel's viewer doesn't send the loaded and accept
steps yet, and its Start cut still runs the plugin, so on Clay Local this path is
reached only through `Clay.Plugins.run/3` with the owner's scope.

`clay_py.cut_connectors` and `compliant/cut_key.scad` implement the canonical
R1 w3p3 H key. `cp_cut_h_key()`, `cp_cut_h_pocket()` and `cp_cut_h_stock()`
include the actual 0.6 mm root fillets, Z-facing ramps, lips, release channel
and seat. The measured beams are 9.62 × 1.2 × 3.3 mm, rather than their nominal
10 mm length. The key bounds are [-8.1,-7,-1.8] through [8.1,7,3.5] mm.
The separate stock envelope is 19 × 16.8 × 4.9 mm. Runtime and OpenSCAD parity
checks compare complete solids and boundary distances to the frozen canonical
key, compressed key and cavity. Development STL export removes CSG provenance
and simplifies below 0.00001 mm to prevent float32 rounding from collapsing
microscopic edges. Exported solids must remain closed and within parity bounds.

Key-local X follows the unchanged host pull. Z points inward from the exterior.
Y is Z cross X. Both latch declarations have `a=key`, `b=its host` and
`flex.body=key`. Canonical insertion is +Z and beam direction is +Y. Development
relation axes are transformed to the exported object coordinates; each record
also retains the canonical-key frame and opposite ±X latch bends. The wear part's proposed print rotation
undoes that frame so the canonical key Z prints upward. This is a development
pose, not a qualified process.

Automatic search shares 64 centers, four directions per center, 12 exact checks,
three CAD witnesses and 120 seconds across the request. Centers and exact checks
are allocated in stable round-robin order across contacts. The proposal budget
is 20 seconds and each exact check plus witness has a 30-second limit. Expired
work remains incomplete. A truncated proposal pool keeps its exhausted status,
including an empty pool or one with a potentially usable partial candidate.
Reports distinguish finite-pool misses, measured
placement failures and exhausted budgets. The original j/9 pool misses the
unchanged 22 mm shoulder's narrow stock/recess interval. The versioned
development sampler replaces 5/9 with 0.64, preserving eight samples per spoke.
The failed pool remains a test. A different 37-degree rotation of that narrow
shoulder also missed the finite pool; it is not evidence of impossibility.

Snap requires `allow_exterior_changes:true` even to assess the plan. OFF refuses.
The exterior recess stays within the 19 × 16.8 mm footprint and Z [-4,0]. Its
farther outward prism must be empty through the complete source bounds. Exact
stock, seated intersections and host connectivity are checked on actual full
hosts. The frozen synthetic fixtures in `test/fixtures/cut_connectors/` retain
the 150 mm torso/22 mm shoulder with a third-harmonic seam, the 160 mm figure/24
mm plane neck, and unchanged 5.5 mm arm/8 mm neck refusals. The nonplanar test
measures the actual generated cap's best-fit-plane residual.

Plane placement intersects the projected finished-cap triangles of both named
hosts. It preserves the original triangles and records barycentric registration
inside that shared footprint. Exact stock must belong to the original named
pair. Each named host must receive a bore. A Press rigid core must clear every
returned host; only its sacrificial ribs may interfere with its intended pair,
outside the smooth bores. Any overlap with an unrelated host refuses. The real
three-host/two-contact regression checks both named pairs. A mixed valid/failed
contact request refuses the whole result before writing outputs. Generated
connections remain diagnostic data when another required connection is incomplete.

The CAD witness closes complete hosts along the original pull, inserts the
compressed key from the exterior, then withdraws the surviving key before
moving a retained catch/latch into the empty channel and out. It checks full
translation volumes against both hosts. The failed head-first, unreleased
withdrawal and installed-host separation controls remain. Clean fracture faces
and prescribed 0.9 mm latch motion do not prove real fracture or elastic release.
Full actual pliers/finger geometry, approach, holding/reaction, jagged remnants
and broken grips/fins remain unresolved. The current witness explicitly reports
`complete:false`; CAD clearance is not full repair acceptance.
The complete-host translation starts at the actual seated pose with no initial
gap. Boolean overlaps up to 0.00001 mm³ count as numerical zero.

Press is independent. `cp_cut_press_plug()` and `cp_cut_press_bore()` use a
4.4 × 2.4 mm core, 13 mm per end, four 0.8 mm ribs per end across 8 mm, a 1 mm
lead and smooth 4.8 × 2.8 mm host bores. The 0.30/0.40/0.50 mm rib-height trials
remain development data. The initial 0.40 mm CAD point uses symmetric trapezoidal
collars; their layout is an explicit reversible choice. Its ribs intentionally
interfere with the smooth bores. No host-crushing-fin geometry, Snap capacity,
guessed friction or retention claim transfers to this plug. Actual extraction
and host wear remain unmeasured.

The Press development witness checks rigid core space through first insertion
with the second host opened, complete second-host closure/separation, and
extraction after either host retains the plug. Each applicable stage checks all
complete returned hosts. Travel includes the whole host span and enough room
to pull a second-host-retained core back toward the first host without hitting
it. Reports retain the host indices, pull, travel bounds and per-stage/per-host
overlaps. A core collision rejects that candidate within the shared search budget.
Undeformed whole-plug collisions remain separate rib controls. They never count
as a passing rigid path or a solved deformation. `core_clearance_pass` describes
only this core-space check; the witness stays `complete:false`.

The symmetric ribs do not determine which host retains the plug. Actual rib
crushing, first-seat positioning, grip, tool approach/actuation, holding/reaction,
forces and wear remain unknown. A flush core fracture can leave a remnant in
each blind bore with no protruding grip. An outward core route alone does not
prove its removal. Real fracture cleanup and spare installation remain gates.

Neither family has a released Basic or Matte row. The modeled w3p3 Matte 5.2 N
hold and 2.3 N insertion per latch are not physical capacities. Basic's analytical
hold stays null. A retained nominal coupled-play counterexample has 0.32 mm
relative lateral host motion with zero seated overlap, above the 0.3 mm target.
It stays unresolved, and so does exact worker, load and play admission. Before
candidate and transaction integration, Clay needs four printed nominal
assemblies (Snap and Press, each in Basic and Matte) and a tested spare
installation. Release also needs a costed matrix of printed tests. No CAD test,
checkbox or software profile stands in for those missing gates.

## Why

A football trophy (`football_trophy`) has a football in two halves joined by
two small snap pins, and a stand pin that snaps the football onto the stand.
Snaps sit only on the small pins, so a broken catch costs a two-minute reprint,
never a half of the football. That is the right design, and Slant 3D teaches
the same thing (their S bracket and double-sided C clamp connectors). An
earlier version of Clay's check failed it anyway:

- `check_assembly` said `no_sequence` ("ball_right can't come out:
  snap_pin_1 is in the way"). The sequencer measured a catch's depth as the
  whole spread of the overlap: a split pin's two prongs overlap the hole's neck
  on opposite sides, so 0.25 mm of real bend read as 5.7 mm.
- It looked up one joint per pair of parts, so a pin that clicks into two
  parts was half covered. The agent invented a "locator" pin with one plain
  end to please the checker.
- It never tried a snap's own insertion axis (the ball's pins run 35° off Z),
  and its fallback moved five snapped bodies as one step that nobody checked.
- Every snap carried the same hand-typed beam (1.6 x 3.5 x 5.95 mm, 0.25 mm,
  11.7 N), and the checker graded those numbers, not the pins.
- The agent asked the user three times to confirm the assembly order by hand.

So Clay now measures compliant features from the meshes, steps through a catch
the way a hand pushes a part past it, follows every catch, and provides a
library of paired compliant features. Check each use at its printed scale
and material. Marginal catches can warn even when the assembly sequence passes.

Seam blobs change fit too. Keep starts off snap contact faces, sockets and
sliding or mating surfaces. Inspect their assembled visibility with `look`,
then use print_extras for a hidden seam line in the source frame. Scarf seams
can spread the join over a longer stretch, so avoid them on precision fit
surfaces without checking the fit. See docs/ASSEMBLY.md, Seam placement.

## 1. Principles

1. **The agent declares intent; Clay measures geometry.** A joint says which
   object bends, what kind of feature it is, and whether it is used once,
   reused, or cycled. Beam length, thickness, width, the bend a catch needs,
   ramp angles, room to flex and forces all come from the meshes. Typed sizes
   are hints, and a hint that disagrees with the mesh is reported.
2. **Bend in the layer plane.** Slant 3D's rule under everything: a flexing
   member's length and bend directions both lie in the print's XY plane, or it
   splits along a layer at the root. The check reads the print orientation
   (`print.rotate`) and derates or fails across-layer bending.
3. **Snaps go on small, reprintable connectors.** Clay's default, following
   Slant's connector pieces: a catch that can break lives on
   a pin or clip that costs minutes to reprint, never on a big part, unless the
   user asks.
4. **Every catch is its own relation.** A double-ended pin has a catch at each
   end, a lid can have four hooks, and each one is measured and checked.
5. **A catch within its bend is passable.** Taking an assembly apart, a part
   may pass a catch along its insertion axis when the overlap sits on the
   bending feature, needs no more bend than there is room for, and its entry
   face is a ramp. Whether the bend overstrains the plastic is the flex
   check's job, with its own message.
6. **Words the user can act on.** A passable catch is never "in the way". A
   failure names the feature and the change that fixes it.

## 2. Kinds of compliant feature

Every compliant feature an agent designs for a functional print maps to one
`flex.kind`. Slant 3D's videos and the engineering references are the
sources; section "Sources" lists them.

| `kind` | what it covers (Slant's names first) | joint types | what Clay measures | model (section 6) |
|---|---|---|---|---|
| `cantilever` (default) | hook and tab snaps printed on their side, horizontal leaf-spring snaps, button and progressive snaps, four-way snaps, locking tabs, flexing tabs on horizontal pins, split pins and push pins (each prong), Christmas-tree pins, side-release buckles, S bracket and double-sided C clamp connector arms, detent beams, ratchet pawls, over-center magnet lips | `snap`, `detent` | each catch's bend and direction; each prong's length, section along its length (I and outer fibre), root radius, slot width; entry and return angles; residual bend at rest | numerical beam |
| `annular` | ring and bead snaps, snap-on caps, bottle-cap beads, continuous ring clips | `snap`, `detent` | diameter and wall at the catch, radial undercut, distance from the tube's end | Bayer annular (hoop strain, transverse force) |
| `clip` | C clips over a rod or pipe, pipe-fitting clips, cable clips, pegboard clips | `snap` | as a cantilever: each catch's bend, and the beam straight along the insertion axis from the catch to its root. A jaw that curves round a rod is not followed along its arc, so it reads short or `no_flex_found` (11) | numerical beam, straight |
| `torsion` | rocker latches on a torsion bar | `snap`, `detent` | the bar's section and free length about the declared axis | torsion bar (Bayer C, Roark) |
| `fins` | grip fins in holes, slots and lid rims, compliant lid side springs and U shoes, spring T slots, LEGO-style compliant studs (leaf springs cut free in the stud) | `press` | each fin's interference and beam, the freeing gap under it | each fin a cantilever, hold = Σ friction |
| `crush_ribs` | crush ribs around a hole, ribs that wear in to fit | `press` | each rib's interference and width | plastic by design: interference band only |
| `living_hinge` | thin-flap hinges, circular (C-loop) hinges, toothed and grooved circular hinges, multi-segment spring hinges | `flexure` | each thin web's thickness and length across the hinge, how many webs share the turn, the sheet's normal | ε = hθ / 2L per web |
| `spring` | flat serpentine (zig-zag) springs, leaf springs and parallel leaves, spiral springs, stabilizer rings | `spring`, `flexure` | run thickness and total run length from the flat section | beam table (cantilever, fixed-guided, spiral) |
| `bistable` | snap-through switches on pre-curved beams | `flexure` | beam thickness and span at the declared axis | Qiu, Lang and Slocum |

Neighbours that are not compliant joints:

- Print-in-place rotating hinges (pin through loops, cone and double-cone
  hinges) are one printed part with two bodies, or a `hinge` joint between
  two parts. The compliant library makes them (section 7). `printability`
  flags two separate pieces of one part that come closer than 0.1 mm
  (`fused`): the slicer closes that gap and they print stuck together. A
  hinge drawn with no gap at all renders as one solid, and no check can tell
  it from a part meant to be solid. No flex check applies.
- Kerf (lattice) hinges, whose slats twist rather than bend, are not
  modelled: Clay has no torsion model for a field of slats. The agent uses a
  C-loop or a PETG web instead, or offers a test piece.
- Tapered press fits and chamfered press-fit lids are `press` joints without
  `flex`.
- Bayonet lids are a `hinge` or `slide` path plus a `detent` for the nubs
  (`cp_lid("bayonet")`, 7.1; the detent is swept along the turn, 4.1).
- Threads are a `thread` joint (ASSEMBLY 3.1), not compliant: held every way
  at rest, taken off along their helix. `cp_lid("thread")` draws a cap and
  neck with BOSL2 threads (7.1).
- A break-away tie that holds small parts together on the bed is meant to
  break and is not declared.
- Lattice structures used as cushions (Slant's airless football) are not
  checked.

## 3. Declaring a compliant joint

### 3.1 Joint types and fields

`docs/ASSEMBLY.md` 3.1 changes as follows (`Clay.Scene.Joint`):

- New type **`flexure`**: a compliant feature inside one printed part (a
  living hinge, a printed spring, a bistable switch). `a` is that part. `b` is
  optional: the object the feature acts on, when there is one. It takes
  `axis`, `origin`, `travel` and `flex`, and requires `flex` with `kind`
  `living_hinge`, `spring` or `bistable`; a `living_hinge` also requires
  `axis` and `origin` (the hinge line, in a's frame) and `travel` in degrees.
  A flexure joins nothing and moves nothing in the check; it is measured and
  strain-checked only.
- `flex` is allowed on `snap`, `detent`, `press`, `spring` and `flexure`. A
  `spring` joint needs `hardware` (a catalog spring) or `flex` (a printed
  spring), not both, and takes `origin` (a point on the printed spring, in
  a's frame), so Clay measures that spring and not the whole part.
- `axis` is allowed on `snap` and `detent` too: the direction `a` moves to go
  on `b`, in a's own frame. It is optional; section 4.1 says how Clay finds it
  when it is missing.

`flex` fields:

| field | required | meaning |
|---|---|---|
| `body` | yes | the object that bends: `a` or `b`, or a part fixed to one of them by a glue, screw or press joint |
| `kind` | `snap` and `detent`: no (default `cantilever`); `press`, `spring`, `flexure`: yes | a kind from section 2 that the joint type takes |
| `repeat` | no | true when it is meant to come apart and go back (a removable lid, a reused connector); false when it snaps once. Default: true for `detent`, `flexure` and `spring`, false otherwise |
| `cycles` | no | how many flexes it must survive in its life, for features that cycle (detents, ratchets, hinges, springs). Defaults in 6.2 |
| `material` | no | as today: when given, it must be the body's `print.material` |
| `layout`, `theta`, `sharp_turns` | no | a printed spring's shape, which the beam table needs (4.5): `layout` one of `serpentine` (default), `cantilever`, `fixed_guided`, `spiral`, `coil`; `theta` a spiral's wind-up in degrees; `sharp_turns` true when its turns are not rounded (strain counts 1.5 times) |
| `length`, `thickness`, `width`, `deflection`, `axis`, `bend`, `lead_angle`, `return_angle` | no | **hints**: what the agent meant. Clay measures each one and reports a hint that disagrees (`flex_mismatch`). `axis` (root to tip, body frame) is the one hint the measurement uses, to choose the insertion axis (4.1). Old scenes that carry all of them still load. |

Joint kinds by type: `snap` takes `cantilever`, `annular`, `clip`,
`torsion`; `detent` takes `cantilever`, `annular`, `torsion`; `press` takes
`fins`, `crush_ribs`; `spring` takes `spring`; `flexure` takes
`living_hinge`, `spring`, `bistable`. Anything else is a validation error
naming the kinds that fit.

`resolve/2` fills `kind` and `repeat` and nothing else: it no longer writes
lead and return angles of 30 and 90, which looked declared and were not.

### 3.2 Connectors

A **connector** is a part that is the flex body of compliant joints to two or
more other parts: a snap pin, a double-sided clip, an S bracket. It needs no
flag; Clay sees it from the joints. Rules:

- **One joint per part it clicks into.** The connector is `flex.body` of
  each. Its **seat** is the part it goes into first: the joint where the
  connector is `a`. Every other part goes on the connector: the connector is
  `b` of that joint.
- **The flex body must be one of the joint's ends** (or fixed to one by
  glue, screw or press). A snap whose flex body is a third object is a
  validation error:
  `ball_halves: flex body snap_pin_1 is neither a nor b. A connector that clicks into two parts needs a snap joint to each: snap_pin_1 into ball_left (a: snap_pin_1, b: ball_left) and ball_right onto snap_pin_1 (a: ball_right, b: snap_pin_1), both with flex body snap_pin_1.`
- A double-ended pin has a catch at each end, and both ends are full snaps.
  There is no reason for a plain "locator" end.

The trophy, declared this way (the joints its copy must have for the
acceptance run, section 9):

```json
{"id": "pin_in_stand", "type": "snap", "a": "stand_pin", "b": "stand",
 "flex": {"body": "stand_pin", "axis": [0, 0, 1]},
 "purpose": "The stand pin pushes down into the top of the stand until its lower prongs click past the neck."},
{"id": "ball_on_pin", "type": "snap", "a": "ball_left", "b": "stand_pin",
 "flex": {"body": "stand_pin", "axis": [0, 0, 1]},
 "purpose": "The bottom half of the football presses down onto the stand pin and clicks on."},
{"id": "pin1_in_bottom", "type": "snap", "a": "snap_pin_1", "b": "ball_left",
 "flex": {"body": "snap_pin_1", "axis": [0, 0, 1]},
 "purpose": "Snap pin 1 pushes into the bottom half until its prongs click past the neck of its hole."},
{"id": "top_on_pin1", "type": "snap", "a": "ball_right", "b": "snap_pin_1",
 "flex": {"body": "snap_pin_1", "axis": [0, 0, 1]},
 "purpose": "The top half presses onto snap pin 1 and clicks shut."}
```

plus `pin2_in_bottom` and `top_on_pin2` for `snap_pin_2`. No sizes: Clay
measures them.

### 3.3 More examples

```json
{"id": "lid_hooks", "type": "snap", "a": "lid", "b": "box", "axis": [0, 0, -1],
 "flex": {"body": "lid", "repeat": true},
 "purpose": "Two hooks on the lid's long sides click under the box's rim; squeeze the sides to lift it off."}

{"id": "cap_on", "type": "snap", "a": "cap", "b": "tube",
 "flex": {"body": "cap", "kind": "annular", "repeat": true},
 "purpose": "The cap's inner bead clicks over the tube's ring."}

{"id": "handle_fins", "type": "press", "a": "handle", "b": "body", "axis": [0, 0, -1],
 "flex": {"body": "body", "kind": "fins", "repeat": true},
 "purpose": "Six grip fins round the socket hold the handle whatever the print's size."}

{"id": "lid_hinge", "type": "flexure", "a": "case", "axis": [1, 0, 0], "origin": [0, 40, 1],
 "travel": [0, 180], "flex": {"body": "case", "kind": "living_hinge", "cycles": 1000},
 "purpose": "A C-loop living hinge along the back edge folds the lid over the case."}

{"id": "latch_spring", "type": "spring", "a": "latch", "b": "housing", "axis": [1, 0, 0],
 "flex": {"body": "housing", "kind": "spring"},
 "purpose": "A flat zig-zag spring printed in the housing pushes the latch out."}
```

## 4. What Clay measures

Measurement runs on the rendered meshes in the world frame at rest, every
check. The agent never types a size.

### 4.1 Catches: the engagement sweep

For every `snap`, `detent` and `press` joint with `flex`, Clay sweeps `a` off
`b` with only those two bodies present (and the parts fixed to either), and
records every **catch**:

1. **Insertion axis**, first that applies: the joint's `axis`; `±flex.axis`
   (the flex body's beam axis, so a pin's own Z); the axis of the moving joint
   a detent retains (its slide, or its hinge as a rotation); else Clay tries
   the six world axes, then the flex body's three principal axes, both signs,
   and takes the one along which `a` gets clear with every catch passable and
   the smallest largest bend. A declared or hinted axis that fails falls back
   to that search. The report says which (`axis_from`). A detent whose joint
   names no slide but holds a hinge (`retained_by`) is swept as that turn
   (`mechanics_catch.Turn`): every step rotates `a` about the hinge's axis,
   each overlap piece bends against the way the turn carries it there, and
   the joint's `axis_w` is that heading at the first catch (a bayonet lid's
   nubs). A detent swept along
   its slide whose faces are walls one way and ramps the other is a ratchet:
   it goes on the free way, along the slide's travel, and its walls are its
   return faces (`permanent_catch`, "locks one way").
2. **Steps** of 0.25 mm along the axis (0.05 mm within 1 mm of a catch) until
   `a`'s box is 1 mm clear of `b`'s.
3. **Overlap pieces.** At each step, the overlap of the two solids is split
   into connected pieces. A piece under `catch_mm3` (0.02 mm³) is noise.
   Pieces within 0.5 mm of each other count as one catch, and a piece's
   position is its volume centre, so the zero-thickness sheets where two flat
   faces touch don't move it. Pieces are tracked from step to step by
   position: one track per catch, ending at the first step with no matching
   piece.
4. **Bend per piece**: the least shift, perpendicular to the axis, that clears
   that piece (16 directions in that plane, bisected to 0.01 mm): every
   sample's bend is that exact clearing shift. The direction of that least
   shift is the catch's `bend`. A piece that wraps more than 270° round the
   axis is a **ring** catch: its bend is the least radial growth or shrink of
   the moving side that clears it, and its kind is `annular` whatever was
   declared.
5. **Angles.** Going in (the sweep read backwards), the steepest rise of a
   catch's bend per mm of travel is `tan(lead angle)`; coming out, the
   steepest rise is `tan(return angle)`. Slopes are read over at least
   0.2 mm of travel, from the point where the catch first touches (bisected),
   so a small catch that only shows once it passes `catch_mm3` doesn't read
   as a wall.
6. **At rest**: a catch's bend at step 0 is `rest_mm` (still bent when
   seated: preload). The least gap between the flex body and the other side
   away from the catches is `rest_gap_mm` (how loose the connector sits).
7. **Can it go on?** The joint goes on (`ok`) when every catch's bend stays
   under 3 mm (more is a collision, not a catch) and every lead angle is under
   the self-locking angle `atan(1 / μ_high)` (63° for PLA). Otherwise
   `snap_blocked` (6.4) with the reason.

`mechanics_catch.passable/4` is the same per-piece test, used at each step of
the sequencer (section 5) and the moving-joint sweeps (ASSEMBLY 3.3): an
overlap piece is passable when it lies within 2 mm of the track of a measured
catch of a compliant joint between those two bodies, its bend is no more
than that catch's measured bend plus `flex_slack_mm` (0.1), the move runs
within 30° of that joint's insertion axis, and the joint goes on (`ok`).

This replaces `mechanics_world.overlap_depth`, which took the whole spread
of the overlap along one vector.

### 4.2 Beams (cantilever, clip, fins, torsion bars)

`mechanics_measure.beam_at` finds the beam that carries each catch in the flex
body:

1. Slice the flex body perpendicular to the beam axis (the catch's insertion
   axis) every 0.05 mm with Manifold's slicer, one shapely polygon per
   connected piece with its holes. Slices are cut only as a walk reaches them,
   up to 150 mm along the axis and 30 mm across it.
2. The **prong** is the slice piece nearest the catch point (within 2 mm).
   Walking each way along the axis, a walk ends where the piece runs out, where
   it merges with another piece of the previous slice (`merge: "sibling"`, a
   split pin's slot root) or where its area passes twice its running median
   (`merge: "body"`, a hook meeting its lid). The way that merges is the
   **root**; the other way is the **tip**. When both merge, the nearer is the
   root.
3. The **catch** is where the prong reaches farthest toward the catch side
   (within 3 mm of the catch point), at the end of that land nearest the root:
   the shortest, worst-case lever. `length` is root to catch.
4. Each slice from root to catch gives area, the second moment `I` about the
   axis perpendicular to the bend, the outer fibre `c` on the catch side (the
   tension side: the prong bends away from the catch), the depth `h` along
   the bend and the width `b` across it, as exact polygon moments. The
   reported thickness is the median `h` from 1 to 2 mm off the root, the beam
   away from its fillet. The bend side is `i_side`, I about the bend line.
5. **Root radius**: the first 1 mm off the root is deeper than the beam by
   `e(s)`; a round of radius R gives `(R - e)² + (R - s)² = R²`, so each slice
   gives R and the median is taken, capped at 1.5 times the deepest `e` plus
   0.05 mm (a taper deepens slowly and is not a fillet). A root is a **round
   slot root** when it merges with a sibling and R is at least 0.4 of the
   slot. Under 0.5 h without one is `sharp_root` (6.4).
6. **Slot and room**: in the catch's slice, a ray from the prong's back face
   along the way it bends. The nearest other piece it meets is another prong
   (a split pin, a buckle) when its area is under 3 times the prong's, and the
   gap is the `slot`; otherwise the gap is `room`. Nothing met: unbounded.
7. No piece within 2 mm, a piece that never merges, or a "beam" under twice
   as long as it is deep (a bead on a solid boss) is `no_flex_found`.
8. **Held at both ends.** When the walk merges both ways (`fixed_both`: a
   lid's skirt panel between its corner gussets, a solid U spring shoe), the
   beam is measured over its whole
   span and checked as fixed at both ends (`mechanics_flex.clamped`: a unit
   load at the catch, the far end's force and moment solved from the
   sections), and the report says "held at both ends".
9. **Bent across the insertion axis.** A snap, detent or press catch with no
   beam along its insertion axis (a lid's side spring or star arm bends
   across the way the lid goes in) is measured as a grip fin is
   (`beam_across`, below).

Grip fins (`fin_at`): each fin is a catch of the `press` joint. A fin in a
hole bends across the insertion axis, so its beam axis is read from the flex
body's section across that axis within 2 mm of the catch: the long side of
the least rectangle round the fin's piece. The beam is then measured as above
along that axis. The rod pushes the fin out from the hole's axis, but the fin
bends across its own face, so the fin's bend is the shift along its own bend
direction that clears the rod near the catch (`mechanics_catch.shift_along`),
not the catch's least shift in any direction.

A **torsion bar** (`bar_at`): slices along the declared `flex.axis` through
the joint's `origin`. Walking each way, the bar is the thinnest section met,
its free length how far the section stays within 1.2 times that area, and a
side counts as a bar when it ends in something more than 2.5 times thicker (a
support). The section gives the polar moment, its thin and wide sizes for
Roark's coefficients, and whether it is round.

### 4.3 Rings (annular)

`ring_at` slices the flex body through the catch every 0.1 mm. The ring is the
piece with a hole nearest the catch; `d_in` and `d_out` are the diameters of
circles of the hole's and the outline's areas, and the wall is half their
difference. The contact diameter `d` is the bore for a hub (the part it snaps
onto sits inside the hole) and the outside for a hollow shaft; the other part's
slice decides. The undercut `y` is twice the catch's radial bend (diametral).
Walking along the axis, the open end is where the ring runs out still hollow;
`from_end` is the catch's distance to it. A section with no hole (a solid
boss) is `no_flex_found`. A ring cut by slots into fingers is not a ring: each
finger is a separate catch and a cantilever with a ring-sector section.

### 4.4 Webs (living hinges)

`web` slices the part with planes perpendicular to the hinge `axis` at 5
stations along the stretch of hinge line within 12 mm of `origin`, and
rasterizes each section at 0.02 mm within 12 mm of the line. Per section:

1. The two **leaves** are the two biggest pieces left after removing a disc of
   10 mm round the hinge line (6, 3 or 1.5 mm when the leaves are shorter).
2. The web thickness `h` is the bottleneck between them: the largest distance
   transform value τ for which the pixels at least τ from the edge still join
   the leaves, so `h = 2τ`.
3. The **thin region** is what an opening by a disc of radius 0.75 h removes:
   everything under 1.5 h thick. Its pieces whose removal separates the
   leaves are **webs in series** (a toothed or multi-segment hinge splits the
   turn between them); other thin pieces (edges, fins) are ignored.
4. A web's length across the hinge is `L = ∫ dA / t`, with `t` the local
   thickness, so a constant web gives area / h and a C-loop its arc length.
5. The web's **sheet normal** is its direction of least spread, the
   **across** direction its direction of most spread, and it is **curved**
   (a C-loop) when it fills under 70 % of its own bounding rectangle.

The thinnest section's web is reported, with the most webs any section found.

### 4.5 Springs and bistable beams

`strip` cuts the part across print up at mid-height of the feature (30 mm
round the flexure's `origin`, or the whole part), rasterizes it, and takes the
run thickness `h` as the lower quartile of twice the distance transform on its
ridge, and the total run length as the area thinner than 1.5 h over h. Given
the joint's travel axis, it also counts the **runs** a line along the travel
crosses (the median of three lines) and their span across the travel: a
serpentine's run length. The layout (serpentine by default, or
`flex.layout`: `cantilever`, `fixed_guided`, `spiral`, `coil`) is a hint. A
`bistable` beam's apex rise is the `deflection` hint (Clay cannot tell the
second stable shape from the mesh); its thickness and span are measured.

### 4.6 Orientation

The flex body's print-up vector in its own frame comes from `print.rotate`
(`Clay.Hardware.Holes.print_up/1`, in the spec as `print_up`), turned into
the world by the body's placement. A body with no print orientation is taken
as modelled, with a note. Each measured feature has a stress direction `s`:
the measured beam axis (root to tip) for beams, fins and clips; the hoop
direction where it is most vertical for rings, so `f = 1 - (axis · up)²`
(`f = 1` when the ring lies on its side); the across direction of the web for
living hinges, or, for a curved web (a C-loop) whose hinge line is not
upright, the whole of up across the hinge line; the bar's axis for torsion.
`f = (s · up)²` is the share of the strain that crosses layers (6.2). A beam
whose axis is within 30° of up is `flex_upright`; a living hinge with
`f > sin² 15°` is `across_layers`.

### 4.7 Measured and declared, side by side

| quantity | measured from | declared |
|---|---|---|
| which object bends, the kind, once or reused, cycles | | yes |
| insertion axis | joint axis, the flex hint, or searched (4.1) | optional |
| each catch's bend (deflection) and bend direction | engagement sweep | hint only |
| entry and return angles | engagement sweep | hint only |
| preload at rest, how loose it sits | engagement sweep at step 0 | |
| beam length, section along it, width, root radius, slot or room | slices of the flex body | hint only |
| ring diameter, wall, undercut | slices | |
| web thickness and length, sheet normal | sections and distance transform | |
| spring run thickness and length | section raster | layout hints |
| hinge turn, bistable apex rise | | `travel`, `deflection` |
| print orientation | `print.rotate` | |
| material | `print.material` | |
| print tolerance | 0.1 mm XY or 0.2 mm print Z; snaps take the maximum of that directional allowance, measured fit slop and half the configured line width | |

`flex_mismatch` (warning) reports every hint that disagrees in one issue:
deflection by more than 0.1 mm, length, thickness or width by more than 20 %,
an axis or bend line more than 20° off (either sign). When no engagement or
no catch was measured, the hints are used with a constant rectangle, every
number is marked `"measured": false`, and `flex_unmeasured` (warning) says so;
without length, thickness, width and deflection hints there are no numbers.

## 5. Sequencing through compliant joints

Changes to docs/ASSEMBLY.md 3.4 (`mechanics_sequence.py`):

1. **Catches pass.** A move's interference with another body is allowed
   piece by piece (`passable`, 4.1): the piece lies on a measured catch's
   track, the move runs within 30° of that joint's insertion axis, and the
   joint goes on (`ok`: its entry faces are ramps). Overlap that is not on a
   measured catch still blocks, exactly as before. Strain does not block: an overstrained
   catch still lets the sequence through and is reported as `overstrained`.
2. **Every catch counts.** Allowances are looked up per pair as a list of
   every compliant joint between the two bodies (or a body fixed to one),
   never one joint per pair. The flex body's catches are allowed against
   whichever part each joint names, so a connector passes both its seat and
   the part that goes on it.
3. **Insertion axes first.** A body's directions start with the insertion
   axis (4.1) of each compliant joint in which it is `a` (or on `a`'s side),
   then its slide and spring axes and motion path, then "straight off what it touches" (a
   world axis within 25° of the mean contact normal, the exact mean, then the direction
   nearly all the contacts face), then the world axes.
4. **Compliant joints never lump bodies.** Snaps stay fixed joints for the
   freedom probes (ASSEMBLY 3.2), but a unit that moves as one step is only:
   a body with the riders glued, screwed, pressed or magnet-fixed in it (as
   today); or a **host with its seated connectors** (5, next); or, as the
   last resort, a group joined only by glue, screw, press or magnet joints.
   The fallback that moved a snapped group as one step is gone: it passed the
   trophy with five bodies in one step whose order nobody checked.
5. **Connectors ride with their seat.** When a part (not ground) has
   connectors seated in it (each is `a` of a compliant joint to that part),
   the planner tries the part and its connectors as one unit before it tries
   the connectors alone, once nothing else rides on the connectors. The unit
   is allowed only when a sub-plan takes each connector out of the part on its
   own (the part as its ground). The sub-plan's steps come out as **bench
   steps** right before the unit's step, marked `"bench": "<part id>"`: they
   happen in the hand, before the part goes on, in scene order. The unit's
   step lists the connectors under `"with"`. A connector is a part that is
   the flex body of compliant joints to two or more other parts.
6. **Forces per step.** A step lists the catches it pushes past and the push
   it takes:
   ```json
   {"n": 6, "objects": ["ball_right"], "action": "snap", "joints": ["top_on_pin1", "top_on_pin2"],
    "direction": [0, 0.5736, -0.8192], "distance_mm": 14.2,
    "catches": [{"joint": "top_on_pin1", "count": 2}, {"joint": "top_on_pin2", "count": 2}],
    "force_n": 30.8, "bench": null, "to": ["snap_pin_1", "snap_pin_2"], "into": false, ...}
   ```
   A step's `joints` are those it makes with what is already there (on the
   bench, with its part). `force_n` is the sum of their `push_n` (6.3).
   `to` is what the step goes on, and `into` is true when what moves bends
   and is narrow beside it (a pin into its hole), false otherwise (a half
   onto the pins, a lid onto its box); the words use them ("snaps into",
   "snaps onto"). A step over 40 N is `stiff` (warning) when the sum is what
   crosses 40 N; a single joint over it already says so itself.
7. **`no_sequence` words.** A body is never reported blocked by a catch the
   rules let it pass. When a catch is what blocks, its own sentence says why:
   "snap_pin_1 can't come out of ball_left: its catch needs 0.90 mm of bend
   here, and it bends 0.25 mm going on along pin1_in_bottom", or "lid can't
   come out of box: its catch's entry face is a wall (84°), so it can't be
   pushed on". When the blocker is a part that bends but has no joint for
   this pair: "The catch between pin_1 and plate_b has no joint: add a snap
   joint between them with flex body pin_1."
8. **Budget.** The trophy's check runs end to end in under 40 s cold on a
   recent Mac (it takes about 10 s in the check and 14 s with the render:
   the six engagement sweeps run in the workers in about 1.5 s); each
   fixture of section 9 under 10 s.

The revised matte trophy has this computed sequence. Printed seating and
retention still require the coupon:

| step | what | how |
|---|---|---|
| 1 | stand | base |
| 2 | stand_pin snaps into stand, from the top | 2 catches, about 8.6 N |
| 3 | snap_pin_1 snaps into ball_left (bench) | about 8.6 N |
| 4 | snap_pin_2 snaps into ball_left (bench) | about 8.6 N |
| 5 | ball_left, with its pins, snaps onto stand_pin from the top | about 8.6 N |
| 6 | ball_right snaps onto snap_pin_1 and snap_pin_2 along the pins' 35° axis | 4 catches, about 17.2 N |
| 7 to 9 | the plaque and its two colours, glued | |

The forces are beam/ramp estimates using provisional insertion friction
0.5. They cannot bound what a hand finds on a printed part. The acceptance
run in section 9 checks the computed sequence and force targets. Insertion and
pullout still need measuring on a printed coupon.

## 6. Checks

### 6.1 Materials

The catalog's `materials` (`priv/hardware/build_index.py`, written to
`index.json`) gains the fields the checks need. Values are for printed
specimens where a datasheet gives one; once and repeat follow Bayer's rule
(amorphous resins to 70 % of yield strain once, 60 % of that for repeated
use):

| key | `e_mpa` | `strain_once` | `strain_repeat` | `z_frac` | `mu_low` | `mu_high` | `uts_mpa` | `rest_strain` | source |
|---|---|---|---|---|---|---|---|---|---|
| `pla_matte` | 2110 | 0.020 | 0.012 | 0.55 | 0 | 0.50 | 30 | 0.0025 | Bambu Matte V3; conservative/provisional values below |
| `pla` | 2750 | 0.020 | 0.012 | 0.30 | 0.25 | 0.50 | 50 | 0.0025 | Bambu PLA Basic, Prusament PLA |
| `petg` | 1800 | 0.035 | 0.021 | 0.39 | 0.25 | 0.50 | 45 | 0.005 | Prusament PETG, Bambu PETG Basic |
| `abs` | 2000 | 0.025 | 0.015 | 0.35 | 0.35 | 0.60 | 40 | 0.005 | Bayer friction table; printed data not fetched |

`pla_matte` uses the lower end of Bambu's 2360 +/- 250 MPa XY bending
modulus for the beam force and the Z/XY bending-strength ratio rounded to 0.55.
Density is 1.31 g/cm³. The specimens were solid and annealed; these are reference
values, not measurements of an ordinary printed pin. Once/repeat strain and
creep limits remain provisional PLA caps, not break elongation converted into
elastic strain. Fatigue also uses the PLA curve and is an estimate. `mu_low=0`
is a deliberately frictionless retention bound because the datasheet does not
supply matte-on-matte friction. Insertion friction remains a provisional 0.5.
Bambu's data shows lower stiffness than Basic PLA and higher XY elongation at
break. It does not support blanket claims that matte is stiffer, more brittle,
or lower friction. The coupon in `priv/examples/snap_matte_pla` measures them.

`z_frac` is interlayer strength over in-plane strength; `rest_strain` is the
strain a catch may hold at rest before creep loosens it (Dogan 2022). The old
`mu` stays for the code that uses it. PETG once drops from 4.0 % and ABS from
3.5 %, which were above 70 % of their yield. Reference values for materials
the export can't print yet (add them to the catalog when the printers'
filament presets have them): ASA as ABS; PC 2100, 4.0 / 2.4 %, z 0.36; nylon
1500, 4.0 / 2.4 %, z 0.4; PP 1200, 6.0 / 3.6 %, z 0.4; TPU 95A: strain never
limits, only hold force, and its stiffness depends on infill.

### 6.2 The strain limit

```
ε_allow = base × orient × (1.5 when the root is sharp: divides the limit)

base    = strain_once                      repeat false
        = strain_repeat                    repeat true
        = min(strain_repeat, ε_cyc(N))     cycles N given, or the kind's default
ε_cyc(N) = (0.1 · uts_mpa / e_mpa) · (2·10⁶ / N)^(1 / 5.5)          (Ezeh and Susmel, FDM PLA)
orient  = (1 - f) + f · z_frac             f from 4.6
```

Default cycles: `detent` 10 000, `living_hinge` 1 000, `spring` 10 000 (also
`bistable`), a ratchet (a detent whose return face is past `atan(1 / μ_low)`)
100 per tooth. Snaps and press fits use once or repeat unless `cycles` is
given. For PLA, ε_cyc is 1.1 % at 100, 0.72 % at 1 000, 0.47 % at 10 000
flexes. The PETG and ABS curves reuse the PLA rule with their own `uts_mpa`,
and the row's notes say it is an estimate.

The strain checked is at the **tight end of tolerance**: the measured bend
plus `tol`. The directional allowance is 0.1 mm in XY, one 0.2 mm layer
along print Z. Other compliant kinds may use a measured fit's `slop`.
Snaps take the maximum of the directional default, measured slop and half
`limits.line_width_mm`, default 0.4 mm. Thus an uncalibrated
snap uses at least 0.2 mm of combined mating allowance. Half a line is an
engineering assumption, not measured printer error. A slip coupon's `slop`
cannot certify a smaller snap envelope. Hold uses `max(bend - tol, 0)` and the
measured return angle. Zero remaining interference gives zero hold, even for
a locking face; an unknown return angle emits `hold_unmeasured`. `mu_low=0`
has a 90 degree self-lock threshold. A self-locking ramp cannot rate fracture
strength. Beam, annular and torsion snap rows report `loose_interference_mm`
and `mu_low` beside `tol_mm` and `hold_n`. A living hinge whose web lies flat is checked at its
thickness rounded up to whole layers. A strain within 15 % of its limit adds a
note: offer a test coupon.

### 6.3 Per kind

| kind | strain | push and pull | also |
|---|---|---|---|
| `cantilever`, `clip`, `fins` | numerical beam: `C = ∫ (L - s)² / (E I(s)) ds`, `P = y / C`, `ε = max over s of P (L - s) c(s) / (E I(s))` | `W = P (μ + tan α) / (1 - μ tan α)` at the measured bend, push with `μ_high` and the lead angle, pull with `μ_low` and the return angle, hold the same at the loose end; `None` when it self-locks; a joint's `push_n`, `pull_n` and `hold_n` add up the catches engaged over the same stretch of its travel (`span_mm` overlapping by half: a pin's prongs, a lid's hooks) and take the largest of those sums, so a ratchet's teeth count one at a time. Fins hold by friction: `pull = μ_low · P` at the bend they rest at | side play `δ = 2 N · L³ / (3 E I_side)` (`flex_lateral` over half the width); split pins: the slot must exceed the two facing prongs' bends at the tight end (`slot_closes`), a hook's bend the room behind it; a beam under 4 times as long as it is deep gets a note (the model reads low) |
| `annular` | `ε = y / d` (one side rigid), `d` the contact diameter (4.3); the row also gives `strain_nominal` at the bend itself | transverse `P = y · d · E · X` with Bayer's X for an elastic hub or a hollow shaft; push and pull as above; up to 3x (linear from 1.8 to 3.6 `√(d t)`) when the bead sits more than `1.8 √(d t)` from the open end | the fix names slitting the skirt into fingers; a ring on its side is `flex_upright` |
| `torsion` | `γ = r φ / l` (round), `γ = φ t (β / α) / l` (rectangle, Roark's α, β), `φ = asin((y + tol) / arm)`; the row's `limit` is `1.35 ε_allow` and `shear` is true | `P = T / arm`, `T = G J φ / l` per bar, both bars | a bar within 30° of up is `flex_upright` |
| `crush_ribs` | none (they yield by design) | none | interference per rib between 0.05 and 0.4 mm: under is `catch_shallow`, over is `stiff`; `repeat: true` is `weak_hold` (they grip once) |
| `living_hinge` | `ε = h θ / (2 L)` per web, θ (`travel` span) split over webs in series | | it must bend in the layer plane: `f` of 4.6 over `sin² 15°` is `across_layers` (error), so a flat web on the bed or a C-loop with its hinge line upright passes; a web under two layers (flat) or two lines (upright) is `too_thin_to_print` |
| `spring` | beam table: cantilever `ε = 3 y c / L²`, fixed-guided `6 y c / L²`, spiral `h θ / (2 L)` (θ from `flex.theta`); serpentine: `6 (y / n) c / L_run²` with n the runs counted; `flex.sharp_turns` divides the limit by 1.5 | `rate_n_mm`: `12 E I / L_run³ / n` (serpentine), `3 E I / L³`, `12 E I / L³`, or `E I / L` per radian; `push_n` the force at full travel | `flex.layout: coil` is always `across_layers`; runs under 0.85 mm are `too_thin_to_print` |
| `bistable` | `ε ≈ 2π² · h_apex · t / L²` (estimate) | snap-through `≈ 740 E I h_apex / L³` as `push_n`, back `≈ 370 E I h_apex / L³` as `pull_n` | bistable only when `h_apex / t > 2.31`; a note always advises a test piece |

### 6.4 Issue codes

New and changed codes (docs/ASSEMBLY.md 3.7 lists them all):

| code | severity | when | message and fix (shape) |
|---|---|---|---|
| `overstrained` | error | strain at the tight tolerance over `ε_allow` | "snap_pin_1 (its end in ball_left): its prongs bend 0.35 mm at the tight end of print tolerance, 2.4 % strain, over the 2.0 % PLA takes once." Fix: lengthen the slot, shrink the bulb, use PETG, or (for a hinge) a longer loop |
| `flex_upright` | warning | a beam's axis (or a torsion bar) within 30° of print up, or a ring lying on its side, even when it passes the derated limit | "lid: its hooks point along the print's Z, so they bend across layer lines (limit 0.6 % instead of 2 %)." Fix: print it on its side, or move the catch to a snap pin printed flat |
| `across_layers` | error | a living hinge whose bending crosses layers (4.6), or a printed coil spring | Fix: print the part flat with the hinge on the bed, or turn it so the hinge line stands upright |
| `snap_blocked` | error | the engagement sweep can't push it on (entry face self-locks, or a bend over 3 mm) | "ball_right can't be pushed onto snap_pin_1: the bulb meets a flat face (82°)." Fix: chamfer the hole's mouth or the bulb at 30 to 45° |
| `no_flex_found` | error | a catch sits on solid material: nothing there bends | Fix: cut the slot through the bulb, or give the hook room behind it |
| `slot_closes` | error | the prongs' total inward bend is more than the slot, or a hook's bend more than the room behind it | Fix: widen the slot to the number given |
| `too_thin_to_print` | error | a beam, hinge web or spring run bending in XY thinner than 0.85 mm (two lines), one bending along Z under two layers, or a slot or room under 0.3 mm | Fix: the size to use |
| `sharp_root` | warning | root radius under 0.5 h and no round slot root; strain counted 1.5x | Fix: fillet the root to half the beam's thickness |
| `stiff` | warning | a joint's push, or a sequence step's total, over 40 N; crush ribs over 0.4 mm | names the step and its catches |
| `weak_hold` | warning | a snap's `hold_n` (pull at the loose tolerance) under max(5 N, 3 x the weight of `a`); a detent's under 2 N; crush ribs marked `repeat` | as today, with the numbers |
| `hold_unmeasured` | warning | a surviving catch has an unknown measured return angle | model a measurable return face and print a coupon |
| `catch_shallow` | warning | the catch's bend minus `tol` under 0.1 mm: it may not click on another printer; crush ribs under 0.05 mm | Fix: deepen the catch to the number given |
| `permanent_catch` | warning when `repeat` is true, else info | the return face self-locks (`atan(1/μ_low)`, 76° for PLA): it comes apart only by squeezing the prongs or breaking them | for a detent: "locks one way" |
| `preloaded` | warning | the catch is still bent at rest with strain over `rest_strain`: PLA creeps and the grip fades, faster when warm | Fix: give the catch the room it springs back into |
| `tight_fit` | warning | the connector's shank sits closer to its hole than the printer's measured `slip` (or 0.15 mm without one) | "snap_pin_1 sits 0.05 mm from ball_left's hole wall; this printer needs 0.2 mm to slide it in." |
| `flex_on_big_part` | warning | the flex body is a part over 10 cm³ (about an hour of PLA) and is not a connector; not on `press` joints, since grip fins and crush ribs grip rather than catch and sit in the host's hole by nature | "ball_left carries the bending catch and is a 38 cm³ print: a broken catch means reprinting it." Fix: move the catch to a snap pin or clip from the compliant library |
| `flex_mismatch` | warning | hints disagree with the measurement (4.7) | each hint and its measured number, in one issue |
| `flex_unmeasured` | warning | nothing could be measured; the hints were used | Fix: declare `axis`, or build it from the compliant library |
| `flex_lateral`, `flex_unrooted` | warning, error | as today, with measured numbers | |

### 6.5 What the agent and the user read

`check_assembly`'s joint line for a compliant joint gives the measured
numbers in one clause:

```
Joints: pin1_in_bottom ok (snap_pin_1: 2 prongs 10.2 mm, bends 0.50 mm, 1.6 % of 2.0 % once at the tight end, 8.6 N in, 11.5 N out); ...
Assembles in 9 steps: 1 stand (base); 2 stand_pin snaps into stand from the top (8.6 N); 3 snap_pin_1 snaps into ball_left, in the hand (8.6 N); 4 snap_pin_2 ...; 5 ball_left with its pins snaps onto stand_pin from the top (8.6 N); 6 ball_right snaps onto snap_pin_1 and snap_pin_2 (4 catches, 17.2 N); ...
```

The user sees the same numbers in the Assemble tab's step text. Issue
messages stay one or two sentences that start with the object's id, and every
fix names a size or an action. A connector's flex issues name the end they are
about ("snap_pin_1 (its end in ball_left): ..."), since each end is measured
on its own.

The report's joint row carries the numbers under `flex`:

```json
{"kind": "cantilever", "measured": true, "axis_from": "flex.axis", "catches": 2,
 "length_mm": 10.22, "thickness_mm": 1.4, "width_mm": 3.5,
 "deflection_mm": 0.496, "tol_mm": 0.2, "loose_interference_mm": 0.296,
 "strain": 0.01572, "limit": 0.020, "basis": "once", "orient": 1.0,
 "across_layers": false, "push_n": 8.6, "pull_n": 11.5, "hold_n": 6.9,
 "mu_low": 0, "lead_deg": 40.8, "return_deg": 72.6, "rest_strain": 0.0,
 "side_play_mm": 0.05, "root_radius_mm": 1.12, "slot_mm": 2.2, "room_mm": null,
 "region_w": [[-3.2, 12.26, 99.27], [3.2, 21.98, 111.06]],
 "prongs": [{"length_mm": 10.22, "deflection_mm": 0.496,
             "strain": 0.01572, "force_n": 1.8}, {"length_mm": 10.22,
             "deflection_mm": 0.496, "strain": 0.01572, "force_n": 1.8}],
 "declared": {"axis": [0, 0, 1]}}
```

This is a selection of snap_pin_1's measured fields at its end in ball_left
in the revised matte trophy.
`strain` is the worst catch's at the
tight end, `limit` its allowed strain, `hold_n` the pull at the loose end, and
`prongs` one entry per catch with its force at the measured bend. Kinds add
their own keys: `annular` `d_mm`, `wall_mm`, `from_end_mm`,
`strain_nominal`; `torsion` `bars`, `shear`; `living_hinge` `angle_deg`,
`webs`, `cycles`, `normal_w`; `spring` `rate_n_mm`, `runs`,
`run_length_mm`, `layout`; `bistable` `apex_mm`. `basis` is `once`, `repeat`
or `cycles <N>`. `region_w` is the measured feature's world box (the
printability exemption uses it, section 10); it is null when hints were used.

## 7. Generators: the compliant library (`plugins/compliant`)

A `library` plugin (docs/PLUGINS.md 4.9): OpenSCAD modules on the include
path, in `plugins/compliant/lib/compliant/compliant.scad`, that draw paired compliant
features. Check each design at its printed scale and material. The revised
matte pin has at least 15 % strain margin, but the hook is close to its repeat
limit and the marginal bead warns at loose tolerance. A library module does
not certify every parameter choice or printed catch. The agent never hand-rolls a hook, pin or hinge.

```
include <BOSL2/std.scad>          // only for the web and print-in-place hinges
include <BOSL2/hinges.scad>
include <compliant/compliant.scad>
include <.clay/clay.scad>
```

Conventions every module follows:

- **A spec, then both halves.** A function returns the feature's parameters
  as one list of `[key, value]` pairs (`P = cp_snap_pin(d = 5, depth = 11);`,
  read with `cp_get(P, "lip")`), and the modules that draw each half take it
  (`cp_snap_pin_part(P)`, `cp_snap_pin_socket(P)`), so the pin and its hole
  can't drift apart.
- **Placed by `at` and `rot`, never wrapped.** A host feature takes its frame
  (`at`, `rot`) in the part's frame, draws itself there and publishes its
  anchors with `clay_anchor` at the right place. Wrapping it in `translate`
  would move the geometry and not the anchors. `at` may be a list of points
  (and `rot` a list of rotations): the anchors are then `<name>_1`,
  `<name>_2`, ... `name = ""` publishes none, for a feature drawn inside a
  file's own transforms (the trophy's holes).
- **Anchors.** A connector part publishes `seat` (its middle, +Z along its
  insertion into the part it goes into first), so the agent pins it with
  `pin ... at: "seat"` onto the host's anchor (`pin_1`, `clip_1`, ...), which
  the host's socket module publishes. Two halves that meet share one frame:
  `hook_1` on the lid and `window_1` on the box, `bead_1` and `groove_1`,
  `detent_1` and `dimples_1`, `pawl_1` and `rack_1`. A flexure publishes its
  joint's origin: `hinge_1` (on the hinge line, half way up it) and
  `spring_1` (the spring's middle).
- **Cutters, additions and wrappers.** Sockets, slots, windows, grooves, fins,
  ribs and dimples are subtracted from the host; pins, clips, hooks, beads,
  racks and springs are drawn as solids. A feature cut from its host's body
  takes the body as its child: `cp_detent_beam(P) slider();`,
  `cp_pawl(P) slider();`, `cp_living_hinge(P) leaves();`.
- **Clearances from the measured fit**: `clay_fit("slip")` between a
  connector and its hole (Slant's 0.25 mm; Clay's default 0.2); 0.3 mm or more
  frees anything that must flex.
- **Repeated geometry is one polygon or one polyhedron.** Fins, ribs, dimples,
  rack teeth and spring turns are a single patterned polygon extruded once,
  never a loop of booleans.
- **Orientation built in.** Each module's comment gives the print
  orientation that keeps its flex in the layer plane, and the guide gives the
  `print.rotate` for the part it is on.

Modules:

| feature | modules | from | joint the guide tells the agent to declare |
|---|---|---|---|
| double-ended snap pin (the default connector) and its sockets | `cp_snap_pin`, `cp_snap_pin_part`, `cp_snap_pin_socket` | own, the trophy's split pin: d 5 mm (3 minimum), 11 mm each end, a solid middle 2 mm long across the joint, prongs 0.28 d thick with a round slot root, a bulb 0.3 mm past the neck with a 45° return, a legacy 0.1 mm seating reserve in the hole, printed lying on a flat (`print.rotate [0, 90, 0]`) | one `snap` per host, flex body the pin, `flex.axis [0, 0, 1]` |
| double-sided clip connector (Slant's C clamp) and its slots | `cp_clip`, `cp_clip_connector`, `cp_clip_slot` | own: the pin's split, barbed ends on a flat bar 4 mm thick, for parts too thin for a pin; printed flat (`[90, 0, 0]`) | one `snap` per host, flex body the clip, `flex.axis [0, 0, 1]` |
| cantilever hook and its window, printed on its side | `cp_hook`, `cp_hook_window` | own: one polygon with root fillets; the window cuts a 45° relief in the rim clear of the outer fillet | `snap`, flex body the part with the hook (warned when it is big: prefer the clip) |
| annular bead and groove | `cp_bead`, `cp_groove` | own: d 60, 0.2 mm bead, 15° lead, groove 0.05 mm round the bead | `snap`, kind `annular` |
| grip fins round a hole | `cp_grip_fins` | own: one polygon of six fins 75° off radial, 1 mm thick, 8 mm long, 9 mm tall, roots filleted to 0.6 of the fin, tips on the 0.24 mm squeeze circle, a 15° lead over the tips; past the fins a 0.3 mm gap and a 45° roof back to the bore, so the host prints with the mouth on the bed and no support | `press`, kind `fins` |
| crush ribs | `cp_crush_ribs` | own (one polygon, 0.25 mm per rib) | `press`, kind `crush_ribs`, `repeat: false` |
| detent beam and its dimples | `cp_detent`, `cp_detent_beam`, `cp_dimples` | own: a beam cut from the slider's side by a slot with a keyhole root (radius = the beam's thickness), a 50° bump | `detent` (added first), then the `slide` with `retained_by` |
| ratchet rack and pawl | `cp_ratchet`, `cp_ratchet_rack`, `cp_pawl` | own: rack one polygon, pawl cut like the detent beam | `detent` with `repeat: false` (the square face self-locks: one way) |
| living hinge | `cp_living_hinge` | own: `loop` (default; Slant's circular hinge, axis along print Z, in PLA or PETG) or `web` (PETG only; BOSL2 `living_hinge_mask` with the web as wide as the strain needs); both sized from `travel` and `cycles` with 20 % margin | `flexure`, kind `living_hinge`, origin the `hinge_1` anchor |
| flat serpentine spring | `cp_flat_spring` | own (one polygon, round turns, runs 1 mm) | `flexure` (or `spring`), kind `spring`, origin the `spring_1` anchor |
| print-in-place hinge | `cp_hinge_in_place` | BOSL2 `knuckle_hinge(in_place = true)` with the BOSL2 guide's knuckle rules. That layout brings each knuckle's 45° arm to 0.1 mm of the other leaf's top edge, so each leaf's inner top edge is chamfered 0.5 mm where the other leaf's knuckles pass: 0.21 mm at the tightest spot | none inside one part; printability counts two bodies and flags pieces under 0.1 mm apart (`fused`) |

Two BOSL2 joiners were tried and left out. `snap_pin` splits the pin through
its middle into a loop whose prongs meet at the tips, so nothing solid crosses
the joint between the parts and its catch sits where the measured beam has no
root. `rabbit_clip`'s ears root at the clip's tip, right where its catch is,
and the beam measurement (4.2) reads `no_flex_found`.

Living hinges in PLA are short of travel: a loop folds 30° for 1,000 folds
within the limit, a PETG web 45° (its length must stay inside the 10 mm the
web measurement looks at, 4.4). Further than that is the print-in-place
hinge's job.

`guide.md` gives, per module: the include lines, a
tested snippet, the `print.rotate` for the part, the exact `joint` calls with
no size hints for flex measurement, and coupon guidance. The measured regression
numbers are recorded below. `tests/` renders every
snippet (closed, manifold, the bodies and anchors expected, under 3 s) and
runs `clay_py.mechanics` on each one placed and joined as the guide says.
What the snippets measure (PLA unless noted):

| snippet | measured |
|---|---|
| revised snap pin, two plates | depth 13, bend 0.5, return 75, seating reserve 0.4 mm; 10.2 mm prongs. The matte trophy below is checked separately |
| clip, two blocks 8 mm thick | 8.22 mm prongs, bend 0.305 mm, 1.525 % of 2.0 %, 16 N in, 18.3 N nominal out, 6.3 N loose hold |
| hook lid, two hooks | 10.7 mm beams, bend 0.5 mm, 1.1 % of 1.2 % reused with the wider snap allowance, 9.9 N in, 11 N out; coupon advised for strain margin |
| bead, d 60 cap | bend about 0.2 mm, 33 N in, 49 N nominal out; loose retention now warns `weak_hold` with the conservative snap envelope |
| crush ribs | 6 ribs, 0.24 mm each |
| detent | 15.8 mm beam, bend 0.35 mm, 0.38 % of 0.48 % for 10,000 clicks, 22 N |
| C-loop hinge, 30° | 0.88 x 39 mm, 0.58 % of 0.72 % for 1,000 folds |
| web hinge, PETG, 45° | 0.4 x 20 mm, 0.79 % of 1.0 % for 1,000 folds |
| flat spring, 3 mm travel | runs 1 mm, 0.25 % of 0.48 % for 10,000 flexes, 1.1 N/mm |
| grip fins, d 8 rod | six 7.0 mm fins, bend 0.30 mm, 1.2 % of 2.0 % once, 31 N in, 5.8 N hold |
| ratchet | pawl 16.2 mm, 0.42 % of 1.1 %, 9 teeth, 1.3 N a click, locks one way |

There is no `generate` plugin that adds connectors and writes their joints in
one call. `pin ... at` and two `joint` calls do the same job.

### 7.1 Compliant lids and plugs (`compliant/lids.scad`)

"A box with a snug lid" is Slant 3D's most repeated lesson, and the lid is
where hand-rolled designs fail: a solid plug fits one printer. `lids.scad`
(`include <compliant/lids.scad>`, which brings `compliant.scad`) draws the lid,
and the box's mouth, from one spec:

```
L = cp_lid("fins", size = [60, 40]);      // or d = 50 for the round styles
cp_lid_part(L);                           // the lid: plate at z in [-plate, 0], plug up +Z
cp_lid_opening(L, at = [0, 0, 30], rot = [180, 0, 0]);   // cut from the box, publishes lid_1
cp_lid_box(L, height = 30);               // or a whole box, mouth cut
```

The lid pins at `seat` onto `lid_1` and prints as modelled
(`print.rotate [0, 0, 0]`), plate on the bed, so every spring bends in the
layer plane. Everything that flexes stands `gap` (0.4 mm, two layers) off the
plate with a 45° underside, so neither part needs support. Defaults are PLA on
the X1C at the tight end of tolerance (`clay_fit("free")` between plug and
wall). `round`, `shed` and `loop` options and every size are in the spec.

| style | Slant's technique | joint | measured (60 x 40 box, d 50 jar) |
|---|---|---|---|
| `plug` | thin skirt panels freed from the plate, a drafted nub mid-panel, corner reliefs in the box | `press`, kind `fins`, flex body the lid | 4 panels held at both ends, 15.8 mm, bend 0.35 mm, 0.9 % of 1.2 % reused, 37 N in, 10.4 N out |
| `star` | the skirt folded into a four-point star; `star_depth` (6) is how far each V sits in from the wall, `t` (1.6) the wall | `press`, kind `fins` | 8 arms 12.9 mm, bend 0.53 mm, 1.0 % of 1.2 %, 36.8 N in, 9.7 N out |
| `fins` | grip fins all round a thin skirt | `press`, kind `fins` | 24 fins 8.9 mm, bend 0.32 mm, 0.7 % of 1.2 %, 34 N in, 9.3 N out |
| `springs` | side springs: two leaf springs a side on a sprue, low nubs | `press`, kind `fins` | 8 leaves 10.3 mm, 0.9 % of 1.2 %, 38 N in, 10.2 N out |
| `shoes` | U spring shoes, solid (held at both ends) or `split = true` (two thumbs) | `press`, kind `fins` | solid 12.6 mm, 0.9 %, 28.9 N in; split 8 thumbs 11.3 mm, 0.9 %, 30.4 N in |
| `latch` | internal spring latches: a head on a long leaf, 1.8 mm travel, catches in the long walls | `snap`, flex body the lid | 2 prongs 21.7 mm, bend 1.51 mm, 0.9 % of 1.2 % reused, 15.5 N in, 14.6 N out |
| `bayonet` | nub and slide: two lugs in L channels, a quarter turn, a detent beam in the skirt whose bump climbs a nub in the counterbore | `detent` `lid_click` (flex body lid), then `hinge` `lid_twist` (axis Z, origin 0, travel [0, 90], removable, retained by `lid_click`) and a path of a quarter turn then a lift | 2 prongs 18.6 mm, bend 0.26 mm, 0.2 % of 0.3 % for 10,000 clicks, 9 N in, 5 N out; turns 90° clear |
| `thread` | trapezoidal 45° threads (BOSL2, `thread_angle = 90`, blunt start), the neck printed upright and the cap face down; needs `include <BOSL2/std.scad>` and `<BOSL2/threading.scad>` | `thread` (axis Z, origin 0, pitch 4, travel [0, 810]) | held every way; unscrews along its helix; both parts print without support (export with support off) |
| `shed = true` | the water-shedding lid: a drip skirt over a gutter round the box, drained at the corners | the style's | as the style |
| `loop = true` | lid loops in the layer plane at the edge of the face on the bed, on lid and box | none | prints as one loop, no support |

`print.rotate [0, 0, 0]` for both parts; the box prints upright. A bayonet
lid's detent beam is an arc of the skirt: its root radius reads low (4.2 slices
a straight axis through a curved beam), so `sharp_root` warns and the strain
counts 1.5 times and still passes.

Slant's lid catalogue, with what Clay does for each (the captions are the
source; ids are YouTube video ids):

| technique | videos | in Clay |
|---|---|---|
| round every vertical edge; a slight draft so the plug starts loose and wedges | Qvti6s6l2wI, IZKh6lo9SP4 | every style's outline is rounded (`r`), the opening has a 15° lead |
| corner reliefs in the box so corners don't press | mwG-VQ46mNY, DYnvg47Dn9E, hrpYulJLnQY | `plug`'s opening |
| thin skirt instead of a solid plug, freed by a 0.3 mm gap | XKrDUnZCmQQ, O_jN3jJAR3s, IZKh6lo9SP4 | every style (`gap` 0.4) |
| star skirt: each wall folded into a V that flexes into the opening | xXI3Qg_D8eU | `star` |
| side springs in the layer plane, nubs on them | IZKh6lo9SP4 | `springs` |
| U spring shoes, split or solid | IZKh6lo9SP4 | `shoes` |
| grip fins all round | uZyj7rBNWbk, IZKh6lo9SP4, XKrDUnZCmQQ, xXI3Qg_D8eU | `fins` |
| internal spring latches, about 2 mm of travel | IZKh6lo9SP4 | `latch` |
| bayonet (nub and slide), channel under 2 mm deep, nubs to lock | 7YAylxQFe3k, DyhghwQDGAA | `bayonet` |
| threaded lids: triangular or trapezoidal threads | nqv4qFK-Ivw, 7YAylxQFe3k | `thread` |
| press-fit chamfer of 0.5 mm or less | ec5QLqGftus | the opening's 15° lead-in over the springs' squeeze; both parts' first layers chamfered 0.5 mm (`chamfer`) |
| chamfer the lid's underside and the box's top instead of a lip, so neither needs support | 6DEm_OKj2fg | 45° undersides and the 15° lead |
| lid loops in the layer plane, through the part | oYEV-ndgwdk | `loop` |
| water-shedding lid without a gasket | prMUfQ9y7Rk | `shed` |
| print a box upright, or at 45° with no support; chunky flanges | 8NKVNwVaZU0 | upright by default; 45° not built |
| enclosures: thick walls, mounting flanges, rounded bodies | 3WvN8uVnSpU, lGnpz8q4STw, jNguIjkLo6g, SSHoQLuVJFk, m20UPm0TOto, MiCRp2uV1MM | not a lid: the agent's own box, with any style's opening |

## 8. Agent rules

`Clay.Agent.Prompt` carries this rule under "Parts that go together" (rule 3,
after the snap sentence). docs/AGENT.md and docs/ASSEMBLY.md 6 mirror it:

> Snaps and other bending catches go on small separate connectors (a snap
> pin, a clip), so a broken one is a few minutes to reprint, never on a big
> part, unless the user asks. Build them with the compliant library
> (`plugin_describe compliant`), oriented so they bend in the layer plane.
> Record one snap joint for each part a connector clicks into, with `flex:
> {body: <connector>}`; never type flex sizes: Clay measures the beam, the
> catch and the forces. When `check_assembly` finds no order, it says what
> blocks; fix that. Never ask the user to confirm an assembly order.

The assembly reminder line (`Prompt.reminder/1`) adds: "Snaps on small
connectors from the compliant library."

The `joint` tool's text says: `flex: {body, kind?,
repeat?, cycles?}`, the kinds per type, "Clay measures the sizes; length,
thickness, width, deflection, bend and angles are optional hints", and the
connector rule of 3.2.

When the agent explains a compliant joint to the user, it is one line in the
reply: what clicks into what and what to do if it breaks ("Both halves click
onto two snap pins; a broken pin is a 2-minute reprint.").

## 9. Acceptance

The fixtures live in `py/tests/fixtures/compliant/` (`make.py`, `lib.scad`
and their STLs). Each is a pytest run through `clay_py.mechanics.mechanics` on
a spec. The starred ones also run for real through MCP `check_assembly` on a
disposable `zt_` project.

| fixture | before this design | expected |
|---|---|---|
| F1 pin into block* | `no_sequence` | ok, 2 steps; deflection 0.25 ± 0.03 measured |
| F2 two plates, two pins, a joint per pin end | `no_sequence` | ok, 4 steps, no lumped step |
| F2b the same with one bridging joint | `no_sequence`, then a false lumped pass | scene: the connector validation error (3.2); spec level: `no_sequence` naming the missing joint, never a lumped step |
| F3 lid with two opposed hooks* | `no_sequence` | sequence ok; as drawn its hooks print upright, so `flex_upright` and `overstrained` (printed on its side it passes, `test_the_same_hook_printed_on_its_side_passes`) |
| F3b lid with one hook | ok | ok |
| F3c hook printed upright, axis hint wrong | "0.9 % of 2 %" | measured axis used; `flex_upright` and the derated limit (0.6 %), `flex_mismatch` on the axis |
| F5 lip 0.8 mm, hint 0.25 | "ok 1.3 %" and `no_sequence` | sequence ok; `overstrained` at about 4 % (0.70 mm measured); `flex_mismatch` |
| F6 d 3 pin | overstrained and a false `no_sequence` | sequence ok; `overstrained` |
| F7 annular cap* | cantilever numbers and `no_sequence` | sequence ok; `annular`, hoop strain about 3.0 % (`overstrained`), fix names slitting the skirt |
| F4 living hinge flat, PLA, 0.4 mm web | joint refused, `thin_wall` | `flexure` accepted; strain by 6.3 for its L |
| F4b the same printed upright | joint refused | `across_layers` |
| F8 hook with a 90° entry face | | `snap_blocked` |
| F9 "snap" whose catch sits on a solid boss | | `no_flex_found` |
| F10 split pin with a 0.3 mm slot | | `slot_closes` |
| F11 60 cm³ lid carrying the hooks | | `flex_on_big_part` |
| F12 grip fins in a hole* | | as drawn the fins stand on the hole's floor and are fused to it along their whole height, 1.9 mm long and 0.8 mm thick: `no_flex_found`, once for the joint. The library's `cp_grip_fins` (free fins) is the good case: ok, hold force reported |
| F13 ratchet rack and pawl | | as drawn the pawl's beam stands on the frame's base plate, fused to it along its length: `no_flex_found`, once. The library's ratchet (a pawl cut free) is the good case: sequence ok along the slide, 9 teeth one at a time, `permanent_catch` as "locks one way" |
| every compliant library snippet* | | no errors; no warnings except the marginal bead's expected `weak_hold` at loose tolerance |

**The matte trophy**: check a disposable `zt_` copy, never the original
(`priv/examples/snap_matte_pla/verify.py` makes one). The original design's
six end joints and nine-step sequence passed, but its full-size 5 mm pins had only 0.292 mm interference and 5.5 N predicted
hold under generic PLA and 0.1 mm tolerance. With the matte profile and wider
allowance the original geometry warns `weak_hold` on all six ends, about 1.2 N,
even though the sequence remains valid. The revised paired geometry uses
13 mm depth per end, 0.5 mm bend, 75 degree return and 0.4 mm seating reserve.
At trophy_size 50 it measures 10.22 mm beams, 0.496 to 0.501 mm interference,
about 1.58 percent tight strain against a provisional 2 percent limit, and
6.9 to 7.0 N frictionless loose hold. It has no errors or warnings and still
assembles in nine steps. These are model results. A printed coupon and a
printed revised trophy must confirm retention. The fixture, coupon and recheck
script are in `priv/examples/snap_matte_pla`. Coupon socket frames must match the rendered
host anchors composed with the host print rotation. The ball-on-stand
socket axis is 55 degrees above the bed. Its S sample crops the trophy's
curved skin and uses the same 5 mm mouth cut; U and D cover the other
orientations.

## 10. Code layout and integration

This section maps compliant joints onto the code. It names the modules for
sequencing (SEQUENCE), flex measurement (FLEX) and the compliant library
(GENERATORS), the interfaces between them, and where the work reaches the rest
of Clay.

### 10.1 SEQUENCE (label `seq`)

Sequencing through compliant joints lives in:
- `py/src/clay_py/mechanics_catch.py` (`engage`, `passable`),
  `mechanics_sequence.py`, `mechanics_joints.py`, `mechanics.py`,
  `mechanics_common.py`, `mechanics_world.py`, `mechanics_states.py`,
  `mechanics_pool.py`
- `py/tests/test_mechanics.py`, `test_mechanics_catch.py`,
  `test_mechanics_sequence.py`, `py/tests/fixtures/compliant/**`
- `lib/clay/scene/joint.ex`, `lib/clay/mechanics.ex`,
  `lib/clay/mechanics/**`, `lib/clay/mcp/tools/mechanics.ex`, their tests
- its contract: docs/ASSEMBLY.md section 3 and sections 3 and 5 of this file

### 10.2 FLEX (label `flex`)

Flex measurement and checks live in:
- `py/src/clay_py/mechanics_flex.py` (materials, limits, every kind's
  equations, `flex_checks`), `mechanics_measure.py` (beams, rings, webs,
  springs)
- `py/tests/test_mechanics_flex.py`, `test_mechanics_measure.py`,
  `py/tests/fixtures/flex/**`
- the `MATERIALS` table in `priv/hardware/build_index.py`, the `materials`
  it writes to `priv/hardware/index.json`, and the materials example in
  docs/ASSEMBLY.md 2.1
- its contract: sections 4 and 6 of this file

### 10.3 GENERATORS (label `gen`)

The compliant library is `plugins/compliant/**` (manifest,
`lib/compliant/*.scad`, `guide.md`, `tests/`). Section 7 of this file is its
contract.

### 10.4 Interfaces (fixed here, so nobody waits)

All plain dicts and lists, so they cross the worker pool.

`mechanics_catch.engage(joint, bodies, limits, fits) -> dict` (SEQUENCE),
one per compliant joint, computed in `mechanics.py` before the sequence
starts:

```json
{"joint": "pin1_in_bottom", "flex_body": "snap_pin_1", "host": "ball_left",
 "axis_w": [0, 0.5736, -0.8192], "axis_from": "flex.axis",
 "ok": true, "reason": null, "travel_mm": 9.5, "rest_gap_mm": 0.18,
 "catches": [{"point_w": [x, y, z], "bend_w": [x, y, z], "deflection_mm": 0.25, "ring": false,
              "lead_deg": 28.0, "return_deg": 45.0, "rest_mm": 0.0, "at_mm": 6.2, "span_mm": [4.1, 7.9]}]}
```

`axis_w` is the way `a` moves to go on `b`; `at_mm` is how far out the catch
is deepest, and `span_mm` the stretch of the sweep it is engaged over. A detent's engagement follows its moving joint, so its catches may
be many (one per tooth).

`mechanics_catch.passable(piece_solid, move_axis_w, engagements, limits) ->
(bool, dict | None)` (SEQUENCE): the per-piece test of 4.1, returning the
catch it matched.

`mechanics_measure` (FLEX), all in world mm, `None` when nothing is found:

```python
beam_at(solid, axis_w, point_w, bend_w) -> {"length_mm", "root_w", "tip_w", "sections": [[s, area, i_mm4, c_mm, h_mm, b_mm], ...],
                                             "root_radius_mm", "slot_mm", "room_mm", "i_side_mm4", "region_w"}
ring_at(solid, axis_w, point_w) -> {"d_mm", "wall_mm", "from_end_mm", "region_w"}
web(solid, axis_w, origin_w, up_w) -> {"thickness_mm", "length_mm", "webs", "normal_w", "region_w"}
strip(solid, up_w, region_w) -> {"thickness_mm", "run_length_mm", "region_w"}
```

`mechanics_flex.flex_checks(groups, bodies, joints, materials, limits,
engagements, fits) -> (numbers, issues)` (FLEX): `numbers` is
`{joint_id: <the flex row of 6.5>}`; `issues` in the ASSEMBLY 1 shape with
the codes of 6.4 except `snap_blocked` and `tight_fit` (SEQUENCE raises
those from `engage`) and `stiff` on steps (SEQUENCE sums `push_n` per step).

The spec (`Clay.Mechanics.Spec`, SEQUENCE) adds to each compliant joint
`axis_w` (from the joint's `axis`), `flex.axis_w` when a hint axis is given,
`origin_w` for flexures, and a top-level `"fits": {material: {"slop", "slip",
"source"}}` from `Clay.Settings.fit/2`. `print_up` and `material` per body
are there already.

### 10.4.1 Landed during the build (from SEQUENCE)

`lib/clay/scene/joint.ex` and `Clay.Mechanics.Spec` implement 3.1, 3.2 and
10.4 as follows:

- Scenes can carry joint type `flexure`, where `b` is optional. A flexure without `b` reaches the CLI with no `"b"` key.
- `flex` is accepted on snap, detent, press, spring and flexure joints. `flex.kind` is validated per type, and `flex.cycles` is accepted.
- Sizes in `flex` are optional hints. Resolve fills only `kind` and `repeat`, with no 30 or 90 degree angle defaults. So `flex_checks` must not assume length, thickness, width, deflection or the angles exist.
- Spec: a joint's `axis_w` comes from `axis`, including for snap, detent and flexure. `flex.axis_w` and `flex.bend_w` are present only when that hint exists. Flexures carry `origin_w`. There is a top-level `"fits": {material: {slop, slip, source}}`.

### 10.5 Integration

Where compliant joints reach the rest of Clay:

- The rule of section 8 in `Clay.Agent.Prompt` ("Parts that go together",
  rule 3) and its reminder line, mirrored in docs/AGENT.md and docs/ASSEMBLY.md
  6; the plugin list in the prompt and docs/PLUGINS.md 7 names the compliant
  library, docs/PLUGINS.md 8 has its row, ARCHITECTURE.md its plugins line and
  the mechanics modules.
- Printability leaves out thin walls inside a measured flex feature's
  `region_w` from the last mechanics report (`Clay.Mechanics.flex_boxes/3`,
  `clay-py printability --flex-boxes`) and says how many it left out.
- The guide (and so the Assemble tab) names what a snap goes into or onto,
  says "in your hand" for a bench step, and gives each snap step's force.
- A scene saved before the connector rule (such as a trophy with one
  bridging `ball_halves` joint) loads: the joint that breaks the rule is kept
  as it was, shown in `scene`, and reported by the check as `invalid_joint` until the
  agent replaces it (docs/SCENES.md).
- A part whose anchors come only from a library module (`cp_snap_pin_socket`
  and the rest) publishes them: `Clay.Assembly.Sources` treats a file that
  includes `.clay/clay.scad` as one that uses Clay.
- Eval: `Clay.Eval.ComplianceChecks` (docs/EVAL.md) and three scenarios,
  `trophy_snap_pins` (the trophy with one bridging joint and typed flex
  sizes), `living_hinge_box` and `battery_cover_latch`.

Not done yet:

- The catalog's extra materials (6.1) once the printers' filament presets
  have them.

### 10.6 Order

A check runs in this order. `Clay.Mechanics.Spec` builds the spec with the
joint fields of 3.1, and `mechanics.py` computes each compliant joint's
engagement (`engage`) before the sequence starts. `flex_checks` measures and
checks each joint from those engagements, and the sequencer uses them to pass
catches and sum each step's push. Unit tests on both sides use hand-written
dicts in the shapes of 10.4. The compliant library's tests run each snippet
through `clay-py mechanics`, and the starred fixtures and snippets also run
through MCP `check_assembly`.

## 11. Limits

- Euler-Bernoulli beams: fine for length over 4 times the thickness, low by
  some amount on stubbier prongs.
- PETG and ABS fatigue reuse the PLA curve; ABS's printed constants are
  estimates; the PLA on PLA friction band (0.25 to 0.5) is an estimate.
- Snap tolerance is an uncalibrated engineering allowance. Measured fit
  slop may enlarge it, but cannot reduce its directional or half-line floors.
  Other compliant kinds still use measured fit slop or the directional default.
- A bistable switch's second shape and a spring's layout are partly declared.
- A `clip` is measured as a straight beam along its insertion axis; a C jaw
  is not followed round its arc.
- A part's own geometry that runs into the far end of a connector during the
  engagement sweep (a flange that hooks under the other part) is read as a
  catch, so a part that can't go on that way gets `snap_blocked` and
  `no_flex_found` on the connector besides the `no_sequence` that names the
  real blocker.
- A beam that curves (a bayonet lid's detent arc) is sliced along a straight
  axis, so its depth and root radius read high and low: `sharp_root` may warn
  on a round root.
- A `thread` joint is held, not measured: no strip or torque check; the
  sequence only proves it unscrews clear.
- Nothing here replaces a test print of a new catch; the agent offers a
  coupon (ASSEMBLY 6, rule 8) for a joint whose strain is within 15 % of its
  limit.

## Cut development context

Snap and Press planning requests from `Clay.Plugins.Run` carry
`context.cut_connectors = {path, sha256}`. The file lives in the owned run's
`in/cut-context/`. It captures the full scene and anchors, source input and
render identity, unrounded source world matrix and every actual instance,
normalized request, printer recipe and fit, and an exact mechanics spec.
The scene retains raw installed relations, including unverified or broken
relations. A parent alone does not establish a physical connection.

Every part, hardware item, context object and jointed fixture has a body row.
Test prints stay out. Export spare counts create no mechanical instances.
Each body records its original object metadata, world matrices, material and
owned mesh hash. Missing, failed or uncopied geometry stays in the snapshot
with an explicit status. Python refuses that incomplete context before either
cut plugin writes outputs. Changed snapshot/source/body bytes, identity,
setup or invalid affine transforms also refuse. A standalone request without
host context may generate development geometry with `context.status=unbound`.

Input STLs and cut points stay in the input object's local frame. The legacy
rounded `inputs.object.matrix` remains separate from the exact world matrices.
Parent anchors, the object's mating anchor and actual glob-anchor copies use
`Scene.world_matrix` and `Scene.instance_matrices`; print rotations do not
move assembled geometry. The plane plugin uses the strict 64-bit source
loader only for Snap and Press. Existing Glue, None and omitted-joint paths
keep their loader.

Exact body loading welds only equal coordinates. It never repairs, replaces
with a hull or simplifies. Content and accuracy select separate cache entries.
The existing worker transport retains float64 vertices and instance matrices
through `Mesh64` packing and initialization. Ordinary mechanics keeps its
20,000-triangle simplification policy.

Binding context establishes custody, not scene collision, service-load, play
or manufacturing admission. `complete`, `ready` and `production_apply` remain
false. Physical capacities, actual tool/reaction and repair evidence remain
unknown. The admission and physical qualification gates remain open.


## Finite profile and service-load software

Both mains also publish `connector_development.admission`. It combines the
existing scoped checks without treating their partial successes as complete
admission. A frozen row, original context/setup, actual registrations/copies,
final print records and emitted hashes identify one attempt. Changed or missing
identities, unassessed connections, contradictory results and nonfinite evidence
refuse. Ordinary findings and earlier scope failures remain visible.

The cut worker runs load and final-stock checks on the same exact emitted bodies
that its world and play stages consume. Original cut-host arrays already produced
by each caller travel separately for original-stock checks. The original scene
graph still defines supported mass. Neither print rotation nor the original
source body adds another installed instance. Qualified stock/tool mesh loading,
original reconstruction and final-body assessments stay inside the owned
worker. Original-array hashing and cut-request JSON encoding check the same
absolute deadline between small encoding chunks. No scope resets that deadline.

A placement-specific refusal resumes the retained ranked pools. The process
restores the state before the rejected edit, rebuilds dependent edits and checks
all connections against the next complete emitted result. It retains the same
proposal/exact/witness counters and earliest witness deadline. Rejected reasons
and identities remain separate; replacement artifacts overwrite only after the
previous owned artifacts are removed. Exhausted continuation reports incomplete
search or a finite-pool miss while keeping the last assessed failure visible.
Request-wide missing qualification does not trigger new geometry. All readiness,
production Apply and completeness flags remain false. Empty production rows,
coupled-play proof gaps, full tool/repair and physical gates remain governing.

Both cut plugins now append `connector_development.profile_load` after the
final host rotations and connector print records exist. Its `status` is
`unavailable` when a required fact is unknown or mismatched, `refused` when
known demands exceed a bound, or `passed` for this scoped software check.
Every result keeps `complete`, `ready` and `production_apply` false.
Qualified-stock containment, exact-world assembly collision, coupled play,
complete actual-tool repair and physical qualification remain unresolved.
`require_plan` still refuses production Snap/Press. The production
`qualified_processes` table remains empty.

Each finite row in that table has `schema:1`, immutable `revision`, released
`status`, `joint`, `family`, `generator_sha256`, and `geometry_sha256` for
`key`, `compressed`, `cavity` and `stock`. Geometry identity uses float64 mesh
vertices in the canonical registration frame, rounded to 1e-9 mm to remove
inverse-transform arithmetic noise, plus indexed faces. Actual emitted file
hashes remain separate custody records. The remaining required fields are:

| Field | Required data |
|---|---|
| `materials`, `host_materials`, `connector_material` | Explicit named product IDs, measured `density_upper_g_cm3` and hashed evidence for every charged material, including hardware. Snap names an explicit `model_material` in captured mechanics materials. Its `material_strain_limit` must equal the existing `strain_once`; a profile cannot raise that limit. Generic `pla` remains unresolved. |
| `process` | Exact captured printer `id`, `machine`, `process`, nozzle/layer in mm, slicer/recipe SHA256, whole-host `infill_percent:100`, seam/support/roof rules. |
| `orientations` | Two finite host rotation sets and one canonical connector rotation set, each with measured axis tolerances in degrees. The actual emitted rotations must match. Missing rotation is unknown. |
| `errors_mm`, `error_evidence` | Finite measured lower/upper intervals for x/y/z and first-layer x/y/z, plus hashed evidence. |
| `stock` | Two hashed closed stock solids, canonical control origins/axes, minimum ledge/root/window ligaments and free-edge distances in mm. Identity/completeness here does not prove host containment. |
| `tool` | Named tool/revision, hashed complete tool/reaction/window meshes, reaction method, canonical window frame, measured reach/stroke intervals, required stroke and actuation/reaction bounds. |
| `environment` | Measured closed temperature/moisture bounds, conditioning and at least 24 hours seated dwell. The captured setup must explicitly identify its current environment; no room-temperature default supplies evidence. |
| `repair`, `evidence` | Repair method/revision, artifact hashes, exact package/calibration/record files, specimen IDs, reviewer and calendar date. Artifact paths stay under the profile directory and their bytes must match. |
| `capacities` | `raw_measured` basis, insertion/extraction maxima, independent per-section force/moment/hold lower bounds and an explicitly measured `all_direction_combined_box` with its own evidence. Independent maxima cannot substitute for that combined envelope. |

Snap has separate host_0/host_1, connector and latch_0/latch_1 sections.
Press has host_0/host_1 and connector sections, plus independent measured wear
and its bound/evidence. Each section names its canonical origin and axes.
Finite-ramp Snap also checks analytical loose hold. Printed-positive-catch
Snap may leave only its analytical cam-out estimate null and visibly unrated.
Tight strain stays at most 85% of the existing material limit. Predicted and
measured insertion stay at most 40 N. Unknown governing values refuse.
Unsupported capacity fields and nonfinite numbers anywhere in a row refuse.
Stock, tool and section frames require numeric elements before conversion;
strings and booleans cannot stand in for measurements. Integers outside the
supported finite calculation return a structured refusal. Success and refusal
reports both support strict JSON serialization.

The assessment consumes the captured setup and explicit final print records.
An explicit `setup.connector_material` is copied into connector print metadata;
its absence never inherits a product from a generic source or a slicer preset.
The ordinary host capture currently has no qualified recipe, connector product
or environment evidence. Clay has no persisted setting or setup UI for it.

Service accounting traverses the original raw installed relation graph and
captured hardware grip links. It charges each actual copy once, including
coincident copies, through cycles and multiple grounds. It replaces the source
with all final hosts and installed connectors. It excludes test prints and
print spare counts. A disconnected neighbor still belongs to collision context
but contributes no supported mass. A parent or anchor places geometry without
creating a mechanical edge. Unknown/broken connectivity and unsupported moving
attachments refuse. Ordinary checker issues remain separate constraints.
Relevant raw relations remain subject to validation when either endpoint is
missing or null. Deliberate test-print exclusion still applies.

For each exact transformed local solid, volume is mm³ and COM is the real volume
centroid. Mass in kg is `volume * density_upper_g_cm3 / 1_000_000`.
For every connection copy and governing section, its installed source matrix
and canonical registration transform the origin O. With distances in metres,
`F=3*9.80665*sum(m)` N and `B=3*9.80665*sum(m*distance(COM,O))` Nm.
The factor applies once to demand against raw capacities. The calculation
sums absolute lever arms and takes no support, sharing or cancellation credit.
Print rotation affects manufacturing membership only, never assembled COM/O.
Snap retains its separate 5 N retention floor. Reports retain each instance's
volume, material/density, COM, mass, lever arm and each origin's comparison.

`test/fixtures/cut_connectors/profile_load.py` creates isolated synthetic rows
and analytic boxes under test-owned paths. Its retained constants are
3.530394 N / 0.15298374 Nm and 6.472389 N / 0.59428299 Nm. Both actual plugin
main functions exercise these constants with only development generation
substituted. Their matcher, load calculation and final orientation selection
remain real. Separate ordinary entrypoint tests retain actual geometry and
confirm the production profile stays unavailable. These tests establish no
printed capacity, geometry qualification or released choice.

## Stock membership software

The shared profile/load call also publishes `connector_development.stock_membership`
from the same validated finite row. The generator retains each pre-edit host
separately. Membership checks that host's original required solid and its
retained final solid against the complete final result after every connection
edit. A source or pair union cannot supply material missing from a named host.
Every final host must have one connected positive-volume component. Enclosed
negative-volume void shells do not count as separate pieces of material.

Each `stock` record keeps its canonical `origin_mm` and numeric orthonormal
`axes`. Its `membership` has `units:"mm"`, the same origin/axes, and explicit
`corners`. Every distinct endpoint combination of the six `errors_mm` intervals,
including first-layer X/Y/Z, must appear exactly once. A corner names its six
values plus separate hashed `original` and `final` solids. The solids use the
stock control frame, which the actual cap registration places into source
coordinates. A changed frame, missing or repeated corner, unsupported value,
missing artifact or mismatched hash returns unavailable.

Each corner also binds retained solid shapes to `ledge_mm`, `root_mm`,
`backing_mm`, `receiver_mm`, `window_ligament_mm` and `free_edge_mm`.
Every bound record has its exact `minimum_mm` and a hashed `solid`; the shape
must belong to the corner's retained final envelope and, independently, the
actual complete final host under its registered control frame. Each bound keeps
both observed missing volumes in mm³ and the unchanged 0.00001 mm³ threshold.
The two containment allowances cannot be composed. Those frozen shapes encode
the qualified coupon's material and edge margins. Scalar minimum metadata alone
cannot establish membership. These keys describe the checked-in finite table;
they add no persisted scene or setup schema and no new physical dimensions.

Checks retain the actual connection/host assignment and registration, control
frame, error corner, envelope/bound hashes, original/final host mesh hashes and
missing volumes in mm³. Missing volume above the existing 0.00001 mm³ Boolean
tolerance refuses. A geometric failure refuses the whole required stock result;
missing data remains unavailable. Rigid placement must preserve a positive,
representable envelope volume; nonfinite Boolean results cannot become zero
missing stock. An extreme finite origin that collapses the solid returns
unavailable. Connection-level errors report no host until a valid host has been
selected. Every result keeps `complete`, `ready` and
`production_apply` false. Exact-world sequence, coupled play, actual-tool repair
and physical qualification remain separate unresolved checks. Existing scalar-only
software rows remain stock-unavailable. Production `qualified_processes` stays empty.

`test/fixtures/cut_connectors/stock_membership.py` supplies isolated software
solids. Its original hosts are 180 mm³ each. Their required original stock is
48 mm³; a planned 4 mm³ cavity leaves 44 mm³ of required stock in a 176 mm³
final host. Tests retain independent cavity, shell, wrong-host, later-cut,
disconnected-host, free-edge, frame/hash and finite-corner controls. Both actual
plugin mains also generate the fixed useful hosts without a generation override
and consume a synthetic finite row. These rows and bounds are software data,
not printed capacity, qualified weakest coupons or released choices. Canonical
play failures and missing actual tool/contact/reaction evidence remain open.

## Fixed cut witnesses in the captured world

Both cut mains bind final output hashes before the shared assessment. A matched
finite row permits a scoped `exact_world` check. It strict-loads the emitted
hosts, keys and compressed/cavity artifacts. The original source stays an
identity record and leaves the collision set. Every final host/key receives
every exact source-copy matrix. Captured neighbors, hardware, context and
jointed fixtures retain their own matrices and identities, including coincident
copies. Print rotations do not move assembled geometry.

Fixed scripts check complete continuous translation envelopes and seated
intersections against those bodies. H-key hosts close before compressed-key
entry and both latch seats. Press checks first seating, closure and both
retained-host core branches. Earlier installed keys remain obstacles during
later connection stages. A narrowly identified Press rib region may explain
seated contact with its declared host; it cannot exempt rigid-core, unrelated
body or host/host interference. Unsupported motion stays unavailable.
Conditional Snap separation retains each completed host/copy endpoint during
later stages. Repeated host identities start from their current poses. This
branch assumes all keys removed and stays separate from assembly and Press
retention alternatives.

The same stages use float64 Body packing and the real forkserver initializer
with one or multiple workers. The fixed route owns its pool and enforces the
remaining shared request/individual deadline, including one-worker mode.
The request owns a separate launcher session too. Exact final-body loading,
instance validation, job construction, packing and initialization run inside
that cancellable boundary. Cancellation stops only that request's processes.
A close-on-exec lifetime pipe also binds the launch session to its actual
caller. An independent OS-only guard starts before native imports and stops
that session on pipe EOF, including caller SIGKILL without finally cleanup.
Other requests do not inherit the caller's writer. The guard remains active
through cooperative deadline TERM and launcher shutdown. The launcher ignores
TERM before forking the guard, then immediately restores its prior disposition.
Only whole-session KILL retires the guard. Normal caller cleanup stops the
session and closes the pipe ends.
Timeout, worker failure and missing stages report incomplete. Ordinary
mechanics keeps its existing pool and simplification behavior. Captured issues
remain separate from this scoped result.

`geometric_subset_passed` describes only supported modeled paths. The result
stays unavailable for complete repair even when that subset clears. Runtime
surviving-key and fragment removal, actual tool/contact/reaction, broken grips,
jagged/connected-root remnants, Press deformation/wear, coupled play and
physical qualification remain open. Conditional host separation after assumed
key removal is not evidence that removal works. No exploratory cap-first,
remnant-first or cleaned-fragment route becomes an accepted witness.
`ready`, `production_apply` and `complete` remain false.

## Coupled play and unavailable proof

Both actual cut mains publish `coupled_play` beside the existing profile, stock
and world results. Each key's existing seated worker stage records the complete
final host pair and key, emitted and loaded geometry hashes, exact copy matrices,
actual-cap registration and installed key frame. The same owned world launcher
loads and checks those solids. Play adds no second capture or parent geometry
loading. Its unavailable status does not change the world's collision results.
Missing, duplicate, nonfinite or contradictory connection/copy metadata cannot
establish complete input coverage. Earlier profile, stock, load and world
failures remain visible.

No reviewed conservative fixed-H-family enclosure exists. The result therefore
reports unavailable yaw, pitch, roll and seam-center lateral bounds against the
unchanged 2-degree and 0.3-mm limits. It assumes no numeric normal-float interval
or contact span and publishes no limiting-pose certificate. The required proof
must keep the complete key free, couple both complete hosts, identify opposing
owned H-lobe/shoulder, side-face, both-lip and floor constraints with non-collinear
retained spans, and cover full normal float and directional/first-layer errors.
Stock containment at error corners does not establish those contact changes or
the intervals between extremes. A table assertion cannot replace that proof.

The recorded key frame has X along the unchanged cut pull, Z along exterior
entry, and Y=Z cross X. Relative angles use Rz(yaw) Ry(pitch) Rx(roll) in that
frame. Lateral motion uses its Y/Z axes. The complete-seam reference remains
unavailable; the connector registration point cannot substitute for it or erase
rotational lever-arm motion. Passing strength capacity supplies no stiffness or
loaded displacement. Wear and contact preservation after actual repair remain
unknown. Unloaded/loaded and before/after-repair states stay unavailable. Press
requires its own independent proof and cannot inherit an H-key certificate.

The retained independent 0.32-mm and 0.3998-mm clear lateral witnesses and the
continuous retained 2.2-degree relative Y path remain failures. Tangency is not
positive clearance, a colliding pose is not an excess-play witness, and a
straight-withdrawal blocker proves no all-pose enclosure. No explored patch or
repair route is adopted. Synthetic caller data establishes software input
binding and refusal only. Production rows stay empty, production Apply refuses,
all readiness/completion flags remain false, and physical qualification remains
open.

## Sources

- Slant 3D (youtube.com/@slant3d), from the channel's captions: rsfZgT3ZEI8
  "6 Ways To Make Snap Fits", 6DkCCOc5O1Y "Design Snap Fits for Mass
  Production", djm5tCFn9S0 "Connect 3D Printed Parts" and vsHpiHhB3RU
  "Ultimate Guide to Connecting 3D Printed Parts" (S bracket, C clamp
  connector, locking tabs), uMA-Wt-z_BU and Iyxp_Rjz3wo (pins), Bd7Yyn61XWQ,
  XKrDUnZCmQQ, IZKh6lo9SP4, ip70-Tw6tBE (grip fins, compliant lids, 0.3 mm
  freeing gaps), TiEyFle6lTM, BWsUk1xSSn4, AAKsl8zW-Ds (living and
  print-in-place hinges), wpriGP45Unw (flat springs), 4wRKmcWXEkw (print in
  place latch), cFKBqpFDHrY (detent ring), BwUzOJ8B_H0 (over-center
  retention), 1n_R8shlGcs (design rules), and the Teleport design spec at
  slantpod.com.
- Bayer MaterialScience (Covestro), Snap-Fit Joints for Plastics: cantilever,
  annular and torsion equations, permissible strains, friction.
- Ezeh and Susmel, fatigue of FDM PLA; Dogan 2022, short-term creep of FDM
  polymers; Bambu and Prusament datasheets.
- Howell, Compliant Mechanisms; Qiu, Lang and Slocum, a curved-beam bistable
  mechanism (JMEMS 2004); Roark's Formulas for Stress and Strain.
- Wilson and Latombe, and Homem de Mello and Sanderson, on assembly by
  disassembly; Bonenberger, The First Snap-Fit Handbook (locators and locks).
