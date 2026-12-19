# Scenes: parts, the things they hold, and how they move

This doc describes a Clay scene: the `.clay/scene.json` file that lists a
project's parts, the objects they hold and how each one moves. It covers how
Clay renders, carves and checks a scene, the generated OpenSCAD library, the
Python CLIs, the viewer's events and how studio updates reach the browser. It
is for users who write scene-aware OpenSCAD, plugin authors, and contributors
who work on rendering or the viewer.

This is the contract every piece of Clay builds against. If code and this file
disagree, fix one of them in the same change.

## Why

Most real prints support something else: a tape measure on a French cleat, a
track saw guide on a wall, a drill in a holster. The part is defined by its
negative space, the shape of the held object plus clearance, swept along the
path you take it out on. A scene holds all of it: the parts you print, the
objects they hold, the context they mount to, and how each one moves.

## Units and conventions

- Millimetres and degrees everywhere. Z is up. The print bed is z = 0.
- A transform is `{"translate": [x, y, z], "rotate": [rx, ry, rz]}`, applied the
  OpenSCAD way: rotate about X, then Y, then Z, then translate. As a matrix:
  `M = T(translate) · Rz · Ry · Rx`. This is exactly `translate(t) rotate(r) child();`.
- Matrices travel as 16 numbers, **row-major**: `[m00, m01, m02, m03, m10, ...]`.
  - OpenSCAD: `multmatrix([[m00,m01,m02,m03],[m10,...],...])`.
  - numpy: `np.array(m).reshape(4, 4)`.
  - three.js: `new THREE.Matrix4().set(...m)` (NOT `fromArray`, which is column-major).

## `.clay/scene.json`

```json
{
  "version": 1,
  "objects": [
    {
      "id": "holder",
      "name": "Tape measure holder",
      "role": "part",
      "source": {"type": "scad", "file": "holder.scad", "defines": {}},
      "parent": null,
      "anchor": null,
      "transform": {"translate": [0, 0, 0], "rotate": [0, 0, 0]},
      "color": "#f59e0b",
      "visible": true
    },
    {
      "id": "tape",
      "name": "25 ft tape measure",
      "role": "fixture",
      "source": {"type": "library", "name": "tape_measure", "params": {"width": 80, "height": 85, "depth": 40}},
      "parent": "holder",
      "anchor": "pocket",
      "transform": {"translate": [0, 0, 0], "rotate": [0, 0, 0]},
      "clearance": 0.5,
      "motion": {"path": [{"translate": [0, 0, 90]}]},
      "color": "#60a5fa",
      "visible": true
    }
  ]
}
```

### Fields

| field | meaning |
|---|---|
| `id` | `[a-z0-9_]+`, unique in the scene |
| `name` | human label |
| `role` | `part`: printed. `fixture`: an object a part holds or fits around; never printed; source of negative space and fit checks. `context`: environment such as a wall, plywood or cleat rail; never printed; checked for collisions with parts. `reference`: a scan or photo mesh to model against; ghost only. `hardware`: a bought screw, insert, nut, magnet, bearing, pin or spring from the catalog; never printed; carves its holes and goes in the BOM (docs/ASSEMBLY.md 2.2). `volume`: a primitive pinned to a printed part that changes it, a hole carved into it or a block added to it (see Volumes); never printed on its own. |
| `volume` | volumes only: what it does to its part, `{"kind": "carve", "fit": "slip"}` or `{"kind": "add"}` (see Volumes). Written right after `role`. |
| `source` | where the geometry comes from (below) |
| `parent` | id of the parent object or `null`. A child moves with its parent: this is how you pin one object to another, and how sub-objects work. |
| `anchor` | optional name of an anchor on the parent (see Anchors). The child's transform is applied in that anchor's frame. |
| `at` | optional name of one of the object's own anchors: a mate. That anchor, rather than the object's origin, is what sits at `transform` in the parent's (or anchor's) frame, so a cleat part hung by its `seat` stays on the rail when a slider moves its seat. Written only when set. |
| `transform` | pose relative to the parent's frame (or the anchor frame). Missing keys mean zero. |
| `clearance` | fixtures only: gap in mm between the fixture and any part built around it. Default `0.4`, moved by the measured slip fit of the carving part's material (`0.4 + slip - 0.2`, see `/fit`). Any other clearance is used as is; one set to exactly `0.4` reads as the default and moves too. |
| `motion` | optional removal or insertion path, see Motion. |
| `color` | `#rrggbb`, optional; the role picks a default: part `#f59e0b`, fixture `#60a5fa`, context `#a8a29e`, reference `#a78bfa`, volume `#a1a1aa` (a volume takes no other: its look comes from what it does). A new part without one takes the first of `#f59e0b #10b981 #ec4899 #f97316 #14b8a6 #eab308 #8b5cf6` that no other part has, so two parts never read as one. The viewer and `look` both draw every object in its own colour. |
| `visible` | default `true`. |
| `holes` | hardware only: `{part_id: feature}`, the holes it carves in each part (docs/ASSEMBLY.md 2.2, 2.3). Written only when set. |
| `tolerance` | hardware only: mm added to every hole diameter it carves (docs/ASSEMBLY.md 2.2). Written only when set. |
| `print` | parts only: `{rotate, plate, material, test, spares}`, how the part prints (docs/ASSEMBLY.md 4.1). `spares` is how many spare copies print beside the installed one, a whole number >= 0; absent, it is 1 for a cut connector and 0 for any other part. A spare is never another body in the scene. Written only when set. |
| `cut_connection` | cut connectors only (a part whose `derived.cut_role` is `connector`): the one record of how it joins its hosts, below. Its hosts don't keep a copy; they find it by the connectors that name them. Written only when set. |
| `laser` | parts only: `{material, sheet, test}`, a part laser cut from a sheet instead of printed (docs/LASER.md 2). Not with `print`. Written only when set. |

A cut connector's `cut_connection` comes from staging a retained cut candidate
(docs/PLUGINS.md, "Staging a cut"). Every key is required and no other is taken:

| key | meaning |
|---|---|
| `candidate` | `{id, manifest_sha256}`: the retained candidate's key and the hash of its whole manifest |
| `run` | the run whose `out/` held the bytes when the cut was staged |
| `connection` | the connection's index in the candidate's record |
| `hosts` | `[{id, sha256}]` in the record's order: parts whose `derived.cut_role` is `model-piece`, each once, with their mesh hashes when staged |
| `connector_sha256` | the connector's mesh hash |
| `pair_sha256` | SHA256 of the connector hash and then the host hashes, one per line |
| `profile` | `{status: "development", family, revision, sha256}`: the connector profile the candidate retained |
| `process`, `orientations` | `{status: "unavailable", reason}` until a qualified row exists |
| `references` | `{check, repair}`: each null or a path inside the run's folder. `check` is the run's `run.json`, whose `data` holds the connection's checks; `repair` is null, since no repair record exists yet |

Validation checks the shape, the run, the hosts and the fingerprint. It
can't see bytes: staging checks every hash against the retained candidate,
and whatever uses the pairing later compares them with the current bytes. A
cut piece or connector keeps its `cut_role` through a later transform, so a
host whose bytes changed still validates with a stale pairing. A cut
connector can't be cut again. The record is provenance only. It is not
admission, owner consent or qualification.

An applied cut (docs/PLUGINS.md, "Applying a cut") is recorded by the scene
itself: its pieces' `derived.run`, its connectors' `cut_connection.run` and
`candidate`, and mesh sources under that run's `out/`. A scene or revision that
names the run keeps its folder from pruning, so restoring a revision with the
cut brings back its exact bytes after the candidate itself has expired.

The scene also has a top-level `joints` list, how objects connect and move,
written only when it isn't empty (docs/ASSEMBLY.md 3.1). An `anchor` ending in
`*` (`screw_*`) gives a hardware object one copy per matching anchor
(docs/ASSEMBLY.md 2.2).

Clay validates every load and every change, and reports all problems at once:

- Unknown fields in an object or its source are errors, so a typo such as
  `clearence` fails loudly instead of silently taking the default.
- `source.file` is project-relative, without `..`, and ends in `.scad` (scad)
  or `.stl` (mesh).
- A broken `scene.json` is never written over. The UI pauses edits and offers
  to hand the error to the agent or set the file aside; MCP scene tools answer
  with the error until the file is fixed.
- A joint that saved fine but breaks a rule added since (the connector rule
  of docs/COMPLIANCE.md 3.2, say) doesn't break the scene: it loads, saves
  back unchanged until it is changed or removed, is listed by
  `Clay.Scene.broken/1`, shows as a `!` line in `scene`, and the mechanics
  check leaves it out with an `invalid_joint` error. Changing it to something
  that still breaks a rule is refused like any new joint.
- Removing an object moves its children to its parent and anchor; they keep
  their place in the world. A part's volumes go with it instead, and so do
  the volumes on the plugin sources it takes along. A cut connector or one of
  its hosts can't be removed on its own; the cut comes out whole
  (docs/PLUGINS.md, "Applying a cut").
- Changes through Clay (the phone, the agent's MCP tools) are serialized per
  project, so neither loses the other's edit.
- Once the scene is an assembly (two printed parts, any hardware or any joint),
  the `scene` tool's text ends with its joints, the parts no joint holds, the
  hardware to buy and whether `check_assembly` has run since the last change,
  and every change that renders adds "Assembly not checked since this change"
  until it has (docs/ASSEMBLY.md 6).
- **Compatibility.** A scene is only as new as the build that reads it. A
  build from before volumes reads `role: "volume"` as a broken scene and
  pauses edits, so rolling Clay back past them leaves such a project paused
  until it is rolled forward or its volumes are deleted by hand. Each kind a
  later build adds (`Clay.Scene.Volume.kinds/0` grows by phase) and each
  pairing it lifts (a volume on a part a plugin made) does the same to an
  earlier build. A `cut_connection`, `derived.cut_role` or `print.spares`
  is an unknown field to a build from before them, with the same effect.
  Hosted control and the worker ship from one release, so they always
  agree.

### Sources

| type | fields | geometry |
|---|---|---|
| `scad` | `file` (project-relative), `defines` (map, optional) | OpenSCAD render of that file |
| `mesh` | `file` (project-relative STL, mm, Z-up) | the mesh as is |
| `primitive` | `shape`: `box` (`size` [x,y,z]), `cylinder` (`d`, `h`), `sphere` (`d`); boxes and cylinders sit on z = 0 with the box centred in XY | generated |
| `library` | `name`, `params` | a parametric model from `priv/library/<name>.scad` (see Library) |
| `hardware` | `item` (catalog id), `length` (a stock length, mm), `params` (parametric items) | the item's generator in `priv/hardware/` (docs/ASSEMBLY.md 2.1) |
| `outline` | `points` `[[x, y], ...]` (at least 3), `holes` (optional list of such rings), `thickness` (mm, default 10), `camera` and `sides` (optional: the trace's camera and whether the tool is that thick all along, which takes its parallax back out) | a traced shape extruded up from z = 0, holes cut out (docs/TRACING.md) |

When `.clay/scene.json` does not exist, the scene is implicit: one `part` with
id `main` from the project's main `.scad`. Whenever `.clay/reference.stl`
exists and no object has id `reference`, an object `reference` with role
`reference` and source `{"type":"mesh","file":".clay/reference.stl"}` is added
at load time and never written back. The first save writes the implicit main
part as a real object (otherwise it would vanish once `scene.json` exists); the
implicit reference is written only when something is pinned to it.

### World matrices

```
world(obj, t) = world(parent, t) · A(anchor) · L(transform) · inverse(S(at)) · D(motion, t)
```

- `A(anchor)` is the anchor's matrix in the parent's frame (identity when there's no anchor).
- `L` comes from `transform`.
- `S(at)` is the object's own anchor `at` in its own frame (identity without
  `at`). Its anchors come from its own render, so the mate follows its
  sliders; an `at` it doesn't publish counts as the identity, with a warning.
- `D(motion, t)` is the motion offset at time `t` (identity when there's no motion).
- A root object has `world(parent) = I`.

The MCP `pin` tool's `at` writes `at` and the offset as `transform`; pinning
without `at`, or re-pinning from the phone, clears it.

### Motion

`motion.path` is a list of keyframes `{"translate": [...], "rotate": [...]}`
in the object's own frame (after `L`). `t` runs from 0 to 1. At `t = 0` the
offset is the identity (the seated pose). With n keyframes, keyframe `i`
(1-based) is reached at `t = i/n`, and translate and rotate are interpolated
linearly between neighbours. Motion describes how a fixture comes out:

- A tape measure lifting out of a pocket: `[{"translate": [0, 0, 90]}]`.
- A ruler sliding out sideways, then lifting: `[{"translate": [-60, 0, 0]}, {"translate": [-60, 0, 40]}]`.

Children follow their parent's motion.

### Anchors

A `scad` part publishes named frames with the `clay_anchor` module from the
generated library:

```openscad
include <.clay/clay.scad>
clay_anchor("pocket", [0, 0, floor_t], [0, 0, 0]);  // name, translate, rotate
```

It echoes `ECHO: clay_anchor = ["pocket", [0, 0, 2.4], [0, 0, 0]]`. Clay reads
these echoes when it renders and stores them per object. Because anchors come
from parameters, a pinned child follows when you drag a slider.

A mesh may carry anchors beside its STL: `box.stl` can have a
`box.anchors.json` file containing its named anchor frames. Clay merges those
frames with the mesh's inherited anchors. A frozen neighbour in a draft uses
this sidecar to keep its original anchors, so a part pinned to `box@lid` fits
the same way when copied back onto main's `box`. The frozen mesh keeps its
world pose at time zero, without the original parent or motion.

Call `clay_anchor` at the top level of the file, outside any `translate` or
`rotate`, and put the offset in its `at` and `rot` arguments. OpenSCAD can't
tell a module the transform it sits in, so inside `translate([0, 0, 40])` the
echo still says `[0, 0, 2.4]`, and whatever is pinned there lands 40 mm low.

## Negative space

Inside a `part` source, `clay_negative("tape")` is the tape measure's solid,
grown by its `clearance` and swept along its whole motion path, placed in the
part's own frame. The standard pattern:

```openscad
include <.clay/clay.scad>
difference() {
  body();
  clay_negative("tape");
}
```

- `clay_fixture("tape")` places the fixture itself in this part's frame. Use it
  with `%` for a ghost while debugging.
- Clay renders every scad object with `-D clay_self="<object id>"`, so the
  library knows which part's frame to use.
- Clay precomputes each negative as an STL, in the fixture's seated frame:
  1. Sample the fixture's pose in the part's frame at `t = 0, 1/24, ..., 1`
     and at every keyframe time on both chains (so a path's corner is never
     cut). Both objects move at the same `t`:
     `pose(t) = inverse(world(part, t)) · world(fixture, t)`.
     A fixture riding a moving part (a tool in a drawer) keeps one pose, so it
     gets a plain pocket; a part that moves past a still fixture sweeps it the
     other way.
  2. Split it into the placement `P = pose(0)`, where the fixture sits in the
     part, and the motion deltas `D(t) = inverse(P) · pose(t)`, the fixture's
     motion relative to its own seat. Repeated poses are dropped, so a fixture
     without motion is one identity pose.
  3. `clay-py negative` grows the fixture by `clearance` and sweeps it along
     `D(t)`. It writes `.clay/out/negative/<fixture>__<hash>.stl`, named by a
     hash of the fixture's STL bytes, the deltas, the clearance, the code of
     `negative.py` and `py/uv.lock` (which pins manifold3d). How it sweeps:
     - Where the fixture keeps its rotation (no motion, a path that only
       translates, or the straight runs of a path that also turns): the exact
       Minkowski sum of the fixture with the clearance ball swept along each
       straight segment, so a hollow or a notch the fixture never passes
       through stays empty (an L's inner corner, a mug's handle, the bore of a
       mug lifted off a rack peg). It is built as the fixture plus each of its
       triangles swept over the ball, one Qhull hull per triangle. Fixtures
       over 25k triangles are simplified first.
     - A convex fixture: hulls of consecutive poses with the ball baked in;
       rotations get extra poses until the arc bulges less than 0.05 mm.
     - Where a non-convex fixture turns: plane-split convex pieces (at most
       256), hulled pose to pose. A piece's hull fills its hollows; the split
       goes on until no piece's hull reaches more than 0.25 mm past it, or the
       pieces run out, and `method` gives the deepest fill left. A thin shell
       takes many pieces: a mug with 2 mm walls uses all 256 and keeps hollows
       under 2 mm. Fixtures over 25k triangles are simplified first.
     - Open scans are hole-filled first. A simplified fixture's measured
       deviation is added to the growth.

     Hulls come from Qhull (Manifold's own hull can leave a point it was given
     0.15 mm outside). The clearance ball is a 42-vertex icosphere scaled out
     until its faces touch the sphere, so the real gap is between 1 and 1.07
     times `clearance`. Every approximation errs toward cutting more. Enclosed
     voids in the result are filled, since each would print as a loose lump
     inside the pocket: the exact sum leaves one in any hollow it seals, and
     where a patched scan's patches fold inside out. Then the fixture is
     measured inside the result, at up to 8 poses of its path. When the gap
     comes out a little short (a simplified scan moved more than its samples
     showed), the sweep runs once more, grown by the shortfall. A gap under
     half the clearance is a bug or a broken mesh, not a small miss, so it is
     only reported.

     The done event's `method` names each approximation, `clearance_mm` is the
     measured gap, and `warnings` names, in plain words, what loosens or
     tightens the pocket enough to matter: a simplified mesh, filled hollows,
     a patched or hulled scan, or a gap under 0.93 times `clearance`. Clay
     keeps the report beside the STL (`<fixture>__<hash>.json`) and adds the
     warnings to the carving part's `warnings`, so the manifest, the render
     summary and the agent all see them.
  4. The generated library imports it under `multmatrix(P)`. Growing commutes
     with rigid moves, so this is exactly the part-frame negative. Moving the
     part, the anchor or the fixture's seat only changes `P`, so slider drags
     never sweep again, and parts that carve the same fixture share the file.

## Volumes (role `volume`)

A volume is a primitive pinned to a printed part that changes the part.
"Carve a 5 mm hole for an LED in the lamp's side" is one, and "Add a 12 mm
block on top of the Stand" another:

```json
{"id": "stand_hole", "name": "Hole", "role": "volume",
 "volume": {"kind": "carve", "fit": "slip"},
 "source": {"type": "primitive", "shape": "cylinder", "d": 6, "h": 3.2},
 "parent": "stand", "anchor": "base",
 "transform": {"translate": [0, 0, -0.2], "rotate": [0, 0, 0]},
 "color": "#a1a1aa", "visible": true}

{"id": "stand_block", "name": "Block", "role": "volume",
 "volume": {"kind": "add"},
 "source": {"type": "primitive", "shape": "box", "size": [12, 12, 12]},
 "parent": "stand", "anchor": null,
 "transform": {"translate": [18, 0, 21.8], "rotate": [0, 0, 0]},
 "color": "#a1a1aa", "visible": true}
```

It isn't code. Clay bakes it into the part after the part renders, so it
works on scad, mesh, scan, library and primitive parts alike, and a rewrite
of the part's `.scad` can't lose it. Every rule lives in `Clay.Scene.Volume`.

- **Kinds.** `volume.kind` is one of `Volume.kinds/0`, what this build can
  apply: `carve`, cut out of the part, and `add`, joined to it. Later builds
  add kinds, so a scene never holds one its build can't apply (see
  Compatibility above).
- **Where it sits.** Its pose is an ordinary pin (World matrices). Pinned to
  a `clay_anchor`, it follows the sliders that move that anchor. What Clay
  cuts with is its seat in the part's own frame, so moving the part with its
  volumes renders nothing new.
- **Fit.** Without `fit` a carve cuts exactly its size. `fit` (`press`,
  `slip` or `free`) grows it on every face by the measured fit of the
  material its part prints in (`Clay.Settings.fit/3`, docs/PLUGINS.md 4.11),
  and a cylinder's diameter also by the fit's `hole` allowance, as catalog
  holes are (`Volume.gap/3`). The scene keeps the nominal size; the volume's
  own STL is the grown cutter. Magnets, pins, inserts and screws stay catalog
  hardware with their own pockets (docs/ASSEMBLY.md 2.2).
- **Order.** `final = (body ∪ ⋃(addᵢ − R)) − ⋃carveⱼ`. Carves win over
  everything, so the order of volumes in the scene never changes the result.
- **Protected cuts (R).** An add never fills a pocket or a screw hole the
  part's code cuts with the Clay library. R holds the part's `clay_negative`
  pockets (the swept, grown fixture at its seat, the same STL the code cut)
  and, when the part calls `clay_holes()`, its hardware holes, drawn alone
  by a holes-only render (see Render pipeline). R trims the adds only:
  material the code put back inside a pocket, a detent or a lip, stays. A
  swept pocket keeps the fixture's whole way out open, so `check_fit` stays
  clean. Clay never invents pockets: a part that calls neither has an empty
  R, and a hole cut by hand in a `difference()`, or with what `clay_fixture`
  imports, isn't protected, since Clay can't tell those cuts from the rest
  of the code. A mesh, scan, library or primitive part makes neither call,
  so its R is empty too, and so is a plugin-made part's (Plugins below). The
  add's inspector says which of these it is (docs/DESIGN.md 7.4).
- **Rules,** checked on every load and change with the others
  (`Volume.errors/1`):
  - only a volume takes `volume`, and a volume needs one, with a kind this
    build applies; a carve takes only `fit`, and only a carve takes it
  - its parent is a printed part that isn't laser cut, or the plugin source
    such a part was made from (Plugins below); a laser part takes no
    volumes, since its export cuts the 2D drawing
  - its source is a primitive box, cylinder or sphere
  - it takes no `at`, `motion`, `clearance`, `holes`, `tolerance`, `print`,
    `laser` or `derived`; it is always visible ("delete it instead") and
    keeps its role's colour
  - no glob anchor, and nothing pins to a volume
  - also refused: a joint end on a volume ("join stand"), changing a role to
    or from `volume`, and `printability` of a volume ("check stand")
- **Plugins.** A plugin is given the part's final STL, so its result keeps
  the part's carves and adds (docs/PLUGINS.md 2.5). When it derives the
  part, its volumes move to the part's source `<id>_src`, which bakes them
  the same way: moving one stales the part ("Re-run Surface texture to carve
  Hole and add Block"), and a revert moves them back (docs/PLUGINS.md 4.5.2,
  4.6). A volume made after the plugin pins to the part and changes the
  plugin's result. That part is a mesh with no code, so its R is empty: an
  add made then fills the source's pockets and screw holes wherever it
  covers them. A rerun keeps the volumes on every piece it puts back.
  `mirror` and `fit_bed` refuse a part with volumes, since their result
  would move or shrink them.
- **Removing and copying.** Removing a part removes its volumes and those
  on the plugin sources it takes along, and `remove_object` names every one
  ("Removed knob and its volumes knob_led, knob_hole."). Duplicating a part,
  in the app or with `add_object`'s `copy`, copies its volumes under fresh
  ids (`stand_2_hole`), all or nothing (`Clay.Studio.copy_family/4`). The
  volumes its sources carry stay behind: the copy shares the plugin's
  result, which already has their cut.
- **Never a partial result.** When baking its volumes fails, the part fails
  and keeps its last good STL, so an export can't ship a volume that wasn't
  applied. The part's errors, worded with today's names:
  - "The Stand didn't render: its Hole didn't."
  - "Clay couldn't keep the Stand's screw holes open: ..." when its
    holes-only render fails.
  - "Hole lost its spot: the Stand no longer has a Base anchor. Pin it
    again, or ask in the chat to put the anchor back." Compose writes
    nothing in any settle round where the anchor is missing, so no round
    cuts a hole at the part's origin.
  - "Clay can't carve the Stand: its surface has gaps it couldn't close (14
    open edges). Ask in the chat to repair it, or remove what's carved and
    added." and "... its surface is inside out. Ask in the chat to repair
    it."
  - "Clay couldn't carve the Stand cleanly: its surface crosses itself. Ask
    in the chat to repair it."
  - "Carving takes away all of the Stand."
  - Hosted, a body over the 50 MB mesh limit: "The Stand is too big to carve
    in hosted Clay (54 MB)."
- **Notes on the part:** "Clay closed 3 small gaps in the Stand's surface
  before carving it." (an opening 5 mm or wider reads "Clay closed a 40 mm
  opening in the Stand's surface before carving it: check it looks right."),
  "Clay turned the Stand's surface right side out before carving it.", and
  "Carving cuts the Stand into 2 pieces."
- **Words for what the part has** (`Volume.verb/1`): the errors and notes
  above are a part with carves. A part with only adds is added to ("Clay
  can't add to the Stand: its surface is inside out.", "too big to add to in
  hosted Clay", "before adding to it"), and one with both is changed ("Clay
  can't change the Stand: ...", "before changing it"). Only carves take
  material away or cut a part in pieces, so "Carving takes away all of the
  Stand." and "Carving cuts the Stand into 2 pieces." keep their words.
- **No agent's name.** The manifest stores this copy for local and hosted
  Clay alike, so it says "ask in the chat", never Claude or Clay.
- **Warnings on the volume:** "Carves nothing" (it removes under 1 mm³ and
  under 2% of itself, so a 1 × 1 mm pin hole is never flagged), "Already a
  hole in the Stand" (a fit carve over a hole the part already has, which it
  only widens), and "Sealed inside the Stand" (it reaches no face, so it
  prints as a hidden hollow). An add reads "Adds nothing: the Stand already
  fills it." (or "Adds nothing: it stops at the Tape's pocket.") and "Floats
  free of the Stand: it would print as a loose piece.", and an add R trimmed
  says where it stops: "Stops at the Tape's pocket." or "Stops at the
  Stand's screw holes." Floating is a contact test: an add that touches the
  body, or another add that does, is joined, and one 0.3 mm above it floats,
  though the 1 mm piece rule would count them as one piece. These reach the
  manifest's `warnings`, the render summary, `scene` and the volume's row and
  inspector. The render that changes one also says what changed, once
  ("stand_hole is now sealed inside the Stand (was open)", "stand_block now
  floats free of the Stand (was joined)").

## Generated library `.clay/clay.scad`

Part sources `include` it. It defines:

- `clay_self = "";`: overridden by `-D`.
- `module clay_anchor(name, at=[0,0,0], rot=[0,0,0])`: echoes the anchor. A
  number for `rot` means a turn about Z. Call it at the top level (see Anchors).
- `module clay_negative(id)`: imports the negative row for `(clay_self, id)`
  under its placement matrix.
- `module clay_fixture(id)`: imports the fixture's STL at its placement in
  `clay_self`'s frame (t = 0).
- `module clay_object(id)`: imports any object's STL in its own frame.
- `function clay_box(id)`: `[[minx, miny, minz], [maxx, maxy, maxz]]`, the box
  around object `id` where it sits in `clay_self`'s frame at t = 0, or `undef`
  when it isn't known. A part sizes itself from what it holds with it, instead
  of copying numbers into sliders:
  ```openscad
  b = clay_box("chisel");
  plate = is_undef(b) ? [100, 60] : [b[1][0] - b[0][0] + 2 * margin, b[1][1] - b[0][1] + 2 * margin];
  ```
  It's the object's own bounding box placed in the part's frame: exact when
  the object is only moved or turned in quarter turns, a little large at
  other angles. It is `undef` until the object has rendered, so handle
  `undef`. An anchor may come from it (see Render pipeline), but not one that
  carries what it measures: that object would move the box it sits on. Its
  size may, though (a shadow board deepens its pockets from its tools'
  thickness): a box's size doesn't move with the anchor.
- `function clay_clearance(id)`: the gap fixture `id`'s negative leaves
  around it (its `clearance`; 0 for other roles), or `undef` until it has
  rendered. A pocket's floor is at `clay_box(id)[0][2] - clay_clearance(id)`,
  which is where magnet holes under a pocket go, so they don't seal when the
  clearance changes.
- `function clay_fit(kind)`: the user's measured clearance in mm per side for
  this part's `print.material` on the default printer (docs/PLUGINS.md
  4.11): `"press"`, `"slip"`, `"free"`, `"hole"` or `"slop"`. Unmeasured, it
  returns Clay's defaults (0.05, 0.2, 0.4, 0, 0.15). Write fits with it
  instead of numbers: `gap = clay_fit("slip");`, and `$slop =
  clay_fit("slop");` after BOSL2's include. An unknown kind echoes
  `clay_missing_fit` and returns `undef`.

Each module and `clay_box` echo `clay_uses = [kind, id]` (`clay_clearance`
echoes the `box` kind, since it reads the same row; `clay_fit` echoes
`["fit", "*"]`), which is how the
anchors pass learns what a part needs, even when the id is computed or the
call sits in an included file. When one finds no row, it echoes
`clay_missing_<kind>` and emits nothing (`clay_box` returns `undef`); the
render reports that as a warning.

`module clay_holes(id = undef)` and `module clay_hardware(id)` cut the holes
hardware needs in this part and draw that hardware; their rows are a fifth
table, `_clay_holes` (docs/ASSEMBLY.md 2.3). `clay_fit` reads a sixth,
`_clay_fit`, with one `[self, [press, slip, free, hole, slop]]` row for each
part that calls it, so a recorded fit re-renders exactly those parts.

A laser part (docs/LASER.md 3) draws 2D inside `module clay_cut()`,
`clay_engrave()` and `clay_score()`, which show their children only while
`clay_layer` (`-D`, default `"all"`) names their layer.
`function clay_sheet()` and `function clay_slot(kind)` return its sheet's
thickness and a slot's width from a seventh table, `_clay_laser`, with one
`[self, [thickness, press, slip, free]]` row for each laser part that calls
them (both echo `["laser", "*"]`).

The rows live in four tables: `_clay_negatives` and `_clay_fixtures` hold
`[self, id, matrix, stl]` rows, `_clay_objects` holds `[id, stl]` rows, and
`_clay_boxes` holds `[self, id, [min, max], clearance]` rows.
When Clay renders a part, it passes only that part's rows as `-D` overrides of
these tables, so the part's output depends on exactly what its cache key
covers. The file on disk is rewritten after every render with all rows and
absolute paths, so it also works in the OpenSCAD desktop app. There
`clay_self` is `""`, and an id that only one part uses still resolves.

## Render pipeline (`Clay.Assembly.render/2`)

1. Load the scene. A broken `scene.json` is an error, not an implicit scene.
   An empty one renders to an empty manifest, which clears the viewer. Make
   sure `.clay/clay.scad` exists.
2. Anchors pass: evaluate every `scad` source that mentions `clay_` (itself
   or anything it includes) with `-D clay_self=...` and `--export-format echo`,
   which builds no geometry. Collect its `clay_anchor` and `clay_uses` echoes.
   A source that fails to evaluate keeps its last anchors, so what is pinned
   to it stays put. `clay_box` returns the boxes of the part's last render
   here (they are passed as `-D`, and are in the evaluation's cache key).
3. Render every object to `.clay/out/objects/<id>.stl` in its own frame, in
   waves: an object renders after every object it uses, and objects that use
   each other in a loop fail. Before a part renders, the negatives it uses
   are computed. Up to 4 renders run at a time.
   - `scad` and `library` sources go through OpenSCAD with Manifold.
   - `primitive` and `outline` sources render from generated scad.
   - `mesh` sources are copied.
   - A laser part's layers render as 2D and become a flat part, its sheet
     extruded (`Clay.Laser.render/4`, docs/LASER.md 3).
   - A part with volumes renders after their primitives, as its body, and
     `clay-py compose` joins its adds to it and cuts its carves out of it
     (`Clay.Assembly.Compose`, below).

   When a part's boxes came out different from the ones its anchors pass
   saw, it is evaluated again with the new ones. If that moves its anchors
   (a shadow board's hook, placed from its plate), every object renders once
   more, mostly from cache, so what is pinned there follows in the same
   render. That repeats up to 3 times: a hung shadow board's pocket floor
   follows its tools' thickness, which moves the tools, whose boxes then
   move but keep their size, so it settles in the second round. A part whose
   boxes still move after that measures what is pinned to its own box-made
   anchors; it gets a warning.
4. Write the manifest to `.clay/out/scene.json` and `.clay/clay.scad` with
   every row. For back-compat, copy the first `part` to `.clay/out/model.stl`
   (removed when the scene has no part).
5. Broadcast `{:viewer, :scene, manifest}` on the project topic, and
   `{:render_error, text}` when an object failed.
6. Draw `.clay/out/views.png` with `look` (skipped with `views: false`, or when
   nothing rendered).

Each object is cached by its source's inputs and the library rows it reads,
so a slider change re-renders only the parts it affects. An object that
fails keeps its last good STL and gets an `error` in the manifest.

Fresh render sidecars also hold `portable`, a content hash with project paths
made relative. A copy can stage an object's STL and sidecar in `out/adopt/`.
On a cache miss, a matching portable hash lets the destination reuse that STL
and write its own key and rows. Includes, imports, defines and fixture inputs
must match. Existing cache keys stay valid without a portable hash. Volumes
reuse only the body and bake again. Laser parts render their own layers.
Every render clears `out/adopt/`, including a failed render.

A part with volumes (Volumes, above) renders in steps:

- **The body,** `out/objects/<id>.body.stl` and `<id>.body.json`, under the
  key the part always had. The first volume on a rendered part copies its
  files there, so it costs only the cut, and removing the last copies them
  back. Both copy only when the source's sidecar has the body key, which a
  final sidecar never has.
- **The holes render,** only for a part with an add whose code calls
  `clay_holes()` for holes that cut something: `out/gen/<id>.holes.scad`
  includes the library and repeats the part's own `clay_holes()` calls that
  draw something, one per call (`clay_holes();` for all,
  `clay_holes("magnet");` for hardware that holes the part; a call naming
  none of it is left out), rendered with `-D clay_self="<id>"` and the
  part's hole rows to `out/objects/<id>.holes.stl` and `<id>.holes.json`.
  Its key hashes those rows, those calls, `ScadLib.version/0` and
  `Clay.Plugins.library_fingerprint/0` (thread holes draw with BOSL2), so
  moving an add renders no holes again. Its old sidecar goes before the
  render, as in the final STL below. A failed holes render fails the part.
- **The final STL,** `<id>.stl` and `<id>.json`: the body with every add, less
  its protected cuts, joined, minus every carve. Its key hashes the body key,
  each volume's id, `volume` map, seat in the part's frame and own render key
  (its fit's growth included), sorted; with an add, the protected cuts (each
  pocket's fixture, seat and negative STL's name, sorted, and the holes
  render's key); and `Compose.version/0`, a hash of `compose.py`, the
  `clay_py` modules on its path that change what it makes and `py/uv.lock`.
  A part with only carves leaves the protected cuts out of its key and never
  draws its holes alone. Compose writes `<id>.stl.<n>.tmp.stl` and renames
  it, so a failure leaves the last good STL. The old sidecar goes before the
  rename and the new one is written after it, as in the copies, so a write
  cut short leaves an STL no key vouches for. The sidecar keeps the body's
  `echo`, `warnings`, `notes` and `rows`, takes `bbox` and `stats` from the
  final STL, and adds `body_key`, `pieces`, `repaired` and each volume's raw
  effects under `volumes`. The spec is `out/gen/<id>.compose.json`.
- **What an edit costs:** moving or turning a volume reruns only compose;
  resizing it or changing its fit reruns its primitive and compose; moving
  the part with its volumes reruns nothing; a slider on the part reruns its
  body and compose, and its holes render when its hole rows change.
- A part whose carving failed still settles: its boxes come from its body's
  sidecar. Pruning removes a part's body and compose spec once it has no
  volumes, and its holes render once no add needs it. Hosted, the mirror
  skips `*.body.stl` and `*.holes.stl`, which no page reads; the worker's
  checkpoint keeps them for the next turn.

A project with no volumes renders as it did before them, with the same keys
and files, so adding the feature re-rendered nothing.

### Manifest (`.clay/out/scene.json`, and the `viewer:scene` payload)

```json
{
  "version": 1712345678,
  "objects": [
    {
      "id": "tape", "name": "25 ft tape measure", "role": "fixture", "color": "#60a5fa",
      "visible": true, "parent": "holder",
      "url": "/files/<slug>/.clay/out/objects/tape.stl?v=...",
      "matrix": [16 numbers: world at t = 0],
      "times": [0, 0.0417, ...],
      "frames": [[16], ...],
      "bbox": {"min": [..], "max": [..], "size": [..]},
      "anchors": {"pocket": [16]}
    }
  ],
  "negatives": [{"part": "holder", "fixture": "tape", "url": "...", "matrix": [16]}],
  "collisions": [{"id": "tape__holder", "other": "tape", "part": "holder", "url": "...", "label": "tape hits holder: 120 mm³ at t = 0.4"}]
}
```

- `frames` holds world matrices, one for each entry of `times`. The times are
  `t = i/24` plus every keyframe time on the object's chain, so the scrubber
  passes exactly through the corners of a path. The viewer blends between the
  two frames around `t`, and falls back to even spacing when `times` is
  missing. Both are only present when the object or an ancestor has motion.
- `bbox` is in the object's own frame, at the STL's own precision (rounded to
  1e-6 mm), because explode and framing compute with it. Round it where it's shown.
- `url` of a mesh object that isn't a part points at the `.glb` beside its STL
  when there is one (the reference scan, imported scans), so the viewer can
  show photo colours. It is the same mesh in the same frame.
- An object also has `anchor` when it is pinned, `error` when its last render
  failed, and `warnings` when it has any.
- Each `negatives` entry is a negative a part carved. `matrix` places its STL
  in the world at t = 0.
- `collisions` is empty after a render; `check_fit` fills it.
- A hardware row adds `hardware` `{item, length, count, label}` and, with
  more than one copy, `instances`: each copy's matrix relative to `matrix`
  (docs/ASSEMBLY.md 2.6).
- A laser part adds `laser` (its material id) and, when it engraves or
  scores, `marks` `{url, color}`: the burn's STL in the part's frame and the
  colour to draw it.
- A volume row adds `volume` `{kind, of}`: `of` is the part it changes
  (`Clay.Scene.Volume.of/2`). Its `url` is its own STL, the cutter with its
  fit; its `warnings` carry what the last carve said about it. Volumes never
  go in `negatives`. The viewer doesn't draw them, since the part's STL is
  already cut: selecting one outlines its part, and the chip names the
  volume while its title adds what it does ("Hole · Carves"). Move is off,
  Hide isn't offered, and Isolate and `show_user`'s `camera.fit` act on the
  part.
- A part whose carving failed adds `"carve_failed": true` to its `error`:
  its body rendered, so removing its volumes renders it again.

## Fit check (`Clay.Assembly.check_fit/1`)

Each check is a pair of a mover and a body:

- every fixture and context object against every part;
- every fixture against every context object (a tape measure lifting out into
  the rail above, a speed square pushed into the wall);
- two fixtures when one of them moves, unless one is pinned under the other
  (its sub-object);
- every laser part against every other: panels slotted or finger-jointed
  together must meet without overlapping.

Context objects aren't checked against each other. Hardware isn't checked at
all: screws sit in their holes on purpose. What holds each piece, how moving
parts move, and whether the screws grip is the mechanics check
(`check_assembly`, docs/ASSEMBLY.md 3).

Everything that moves is followed at the same `t`, sampled at
`t = 0, 1/24, ..., 1` plus every keyframe time on any chain involved, so a
part's own motion counts too: a drawer sliding out into a stop, or a fixture
riding it. Between two samples the check adds poses until no point of the mover
travels more than 0.5 mm relative to the body, so a thin fixture can't pass a
thin lip unseen. A path longer than 2000 steps is checked in longer steps, and
the verdict says so. Each pair reports:

- `max_interference_mm3` and `worst_t`
- `min_clearance_mm` at `t = 0`, and where it happens
- `status`:
  - `interferes`: interference is more than 1 mm³
  - `tight`: a fixture in a part, with minimum clearance below half the
    fixture's `clearance`
  - `ok`: otherwise

Colliding pairs write a collision STL in the world frame, at the worst `t`,
which the manifest lists under `collisions` and viewers draw in red. The MCP
`check_fit` tool also returns a look at the worst `t` with each overlap drawn
solid red, everything else ghosted, and a numbered marker per problem.

A fixture's pocket follows the fixture: moving a fixture moves the negative it
carves, so it never collides with the part that carves it at rest. What
`check_fit` catches is geometry the negative doesn't cover: a lip or a latch
added after the `difference()`, another part, a fixture's path into the wall
or another fixture, or a moving part running into context.

## Python CLIs (JSON lines, same protocol as the rest of clay-py)

```
clay-py negative --mesh F.stl --poses P.json --clearance 0.4 --out N.stl
    P.json: {"matrices": [[16], ...]}   the motion deltas D(t) (see Negative space); the first is the identity
    -> done {"output", "volume_mm3", "triangles", "method", "clearance_mm", "warnings": ["text"]}
clay-py compose --spec S.json
    S.json: {"body": B.stl, "out": F.tmp.stl,
             "carve": [{"id", "stl", "matrix": [16], "exact": {"shape", "size"} | {"shape", "d", "h"}}],
             "add": [{"id", "stl", "matrix": [16]}],
             "protect": [{"id": "<fixture id>" | "clay_holes()", "stl", "matrix": [16]}], "holes": null}
    matrices are row-major, in the part's frame; `exact`, fit carves only, is the nominal shape;
    `protect` is read only when there is an add
    -> done {"triangles", "volume_mm3", "pieces": {"body", "U", "F"}, "hollows",
             "repaired": {"loops", "widest_mm", "flipped"} | null,
             "effects": {"<carve id>": {"removed_mm3", "sealed", "already"},
                         "<add id>": {"added_mm3", "trimmed_by": ["<protect id>"], "floats"}}}
    -> error {"code": "not_closed" | "inverted" | "empty" | "unreadable" | "self_intersecting" | "too_large",
              "message", "open_edges" | "id" | "mb"}
clay-py fit --spec S.json --out-dir DIR
    S.json: {"times": [t, ...],
             "objects": [{"id", "role", "stl", "clearance", "frames": [[16], ...]}],
             "pairs": [["mover id", "body id"], ...]}
    `frames` are world matrices, one per entry of `times`, or a single one for an object
    that doesn't move. `times` defaults to [0]; `worst_t` comes from it.
    -> done {"pairs": [{"other", "part", "role", "part_role", "max_interference_mm3", "worst_t",
                        "min_clearance_mm", "closest_point": [x,y,z], "status", "collision_stl",
                        "steps"}], "verdict": "text"}
    `other` is the mover and `part` the body, which may be a context object or a fixture;
    `steps` counts the poses checked.
clay-py look --spec S.json --out G.png
    S.json: {"objects": [{"id", "label", "stl", "matrix": [16], "color", "alpha", "highlight": false}],
             "views": [{"title", "azimuth", "elevation", "fit": ["ids"] | null, "zoom": 1.0, "ortho": false,
                        "center": [x,y,z], "size": mm}],
             "section": {"axis": "x"|"y"|"z", "offset": mm, "keep": "below"|"above"} | null,
             "size": [w, h], "legend": true,
             "markers": [{"at": [x,y,z], "label": "1", "color": "#hex"}]}
    -> done {"path", "cameras"}   cameras: the OpenSCAD --camera strings
clay-py printability --mesh P.stl --out-dir DIR [--min-wall 1.2] [--max-overhang 45] [--on-bed]
    -> done {"summary", "issues": [{"kind", "detail", "where": [x,y,z]}], "image", "stats"}
```

`compose` is one fresh process per part, on manifold3d. It reads binary STL
with numpy (ASCII through trimesh) and welds corners that are bit for bit the
same. A body that isn't closed is repaired with `clay_py.mesh_repair.close`
(the repair `negative.py`'s scans get, never its hull fallback), one inside
out is turned over, and the counts land in `repaired`. Then
`A' = add - union(protect)` for each add, `U = union([body] + A')` and
`F = U - union(carves)`, checked against the volumes they should have (a
body that crosses itself fails `self_intersecting`). Per carve, `removed_mm3`
is what it took from U, `sealed` says it reaches no face, and `already` (fit
carves only) says the body has no material where the nominal hole is. Per
add, `added_mm3` is what A' adds to the body, `trimmed_by` the protected cuts
the add reaches by more than 1 mm³, in the spec's order (Compose sorts the
pockets by fixture id and puts the part's `clay_holes()` last, so the code's
order of cuts never shows), and `floats` whether some of A' sits in a
piece of U that holds none of the body. `pieces` counts positive shells (by
`clay_py.pieces`' 1 mm rule when the carves raise F's count) and `hollows`
the sealed voids the carves made. This build doesn't cut catalog holes yet:
a non-empty `holes` is refused.
Hosted, the spec's meshes are checked like any upload, and a body over the
50 MB cap fails `too_large`. trimesh loads only for an ASCII STL, an open
body or a carve that splits the part.

`look` renders with OpenSCAD in preview mode, one PNG per view, and composes
them into a grid with a legend of object colours and names. `size` is the
whole image, grid and legend, default 1200 x 1200.
- No `views`: iso (azimuth -60, elevation 30), front, right and top (ortho).
  With a `section`: "Section iso" and "Cut face", looking straight at the cut.
- When any object has `"highlight": true`, highlighted objects render solid
  and the rest become faint ghosts.
- `markers` are numbered dots drawn on top of every view, even where hidden.
- `azimuth` is degrees around Z from +X, counterclockwise seen from above.
- `elevation` is degrees above the XY plane.
- `fit` frames the named objects; `null` frames everything.
- `zoom` > 1 moves the camera in, about the middle of what `fit` frames.
- `center` aims the view at a world point instead, and `size` sets how many mm
  span the panel's shorter side there. To inspect a spot, pass the "near"
  point `check_fit` or `measure` reported, and a size like 30.
- Elevation is clamped to ±89.9°, so azimuth still decides which way is up:
  azimuth -90, elevation 90 is the usual top view with +Y up.

The MCP `look` tool passes `center` and `size` through, and `ortho` makes a
custom azimuth/elevation view orthographic, as the named views are (best for
close-ups, where perspective turns walls behind a cut into bands). Its
`section` may name an object with `"in"`: `offset` is then in that object's
own frame (the numbers in a part's .scad), and Clay converts it to the world
plane it reports back. That works while the object's axis lies along a world
axis, even a different or reversed one: a shadow board hung by its seat is
turned a quarter about X, so its z = 10 is a world y plane, and the kept side
flips with the axis.

`printability` measures the mesh as it sits: the bed is its lowest point. With
`--on-bed` it first moves the mesh so that lowest point is z = 0, so every z in
the report is a height above the bed; the MCP tool does that for a part turned
with `rotate`. Pieces with nothing to print (a flat sheet or a needle a boolean
left behind, thinner than 0.01 mm on average) are left out of every check and
of the bed, and only counted. At the limit is fine: a face within 0.5° of
`--max-overhang` (a gridfinity foot's 45° chamfer) isn't an overhang, and a
wall within 0.02 mm of `--min-wall` isn't thin. A mesh counts as closed when every edge has an even number of
faces: parts cut with a swept negative often have a few pinch edges (two sheets
meeting along an edge), which print fine. `stats` carries the numbers behind the
summary (overhang area, thinnest wall, bed contact, floating pieces, mid-air
starts, closed, slivers, fused pairs). Two separate pieces of one part that come
closer than 0.1 mm are `fused`: the slicer closes that gap, so a print-in-place
hinge drawn that tight prints stuck (docs/COMPLIANCE.md 2).
## Library (`priv/library`)

Each `<name>.scad` defines a module `<name>(...)` with named parameters that
have defaults, all in mm. The model sits on z = 0, centred in XY, in the pose
it rests in (the tape measure is centred on its case, not its bounding box, so
`width`, `depth` and `height` are exactly its pocket). Parameters are numbers;
toggles are 1 or 0. A model may echo `clay_anchor` frames, as
`french_cleat_rail` does (`seat`, `top`, `above`); Clay reads them like a
part's. `priv/library/index.json` is generated by
`python3 priv/library/build_index.py` from each file's `// title:`, `// role:`,
`// description:` and optional `// notes:` header and its commented parameters.
The description is one sentence the user reads in the phone's library; notes
(the pose, anchors, what was measured) are for the agent:

```json
[{"name": "tape_measure", "title": "Tape measure", "role": "fixture",
  "description": "...", "notes": "...", "params": {"width": {"default": 80, "description": "..."}}}]
```

A `library` source renders by generating:

```openscad
use <ABS/priv/library/<name>.scad>
<name>(k = v, ...);
```

## Viewer events (LiveView hook `ModelViewer`)

Server to client:

| event | payload |
|---|---|
| `viewer:scene` | Main's manifest, or a draft's manifest with its asset URLs mapped through the real project's file route |
| `viewer:select` | `{id \| null}` |
| `viewer:camera` | `{view: iso \| front \| right \| top \| fit}` |
| `viewer:t` | `{t}` |
| `viewer:notice` | `{text, kind: info \| ok \| error}`: a transient status, such as the fit result |
| `viewer:guide` | the assembly guide's step (docs/ASSEMBLY.md 5.2) |
| `viewer:plates` | Print mode (docs/DESIGN.md 7.13): `{on: true, busy, read_only, plate, bed, spacing, tower_gap, plates, parts}`, `Clay.Plates`' layout with the plate in view, or `{on: false}` to put the parts back. `bed` is `{size, height, usable, exclude}` in mm; each plate is `{n, name, kind, fill, tower, moved, objects}`, its `objects` `{id, at, turn_z, custom}` and `tower` the prime tower's corner or null; each part has its `name`, `matrix` (row-major, its STL to its print pose over the bed point `at`), `footprint`, `pad`, `color` and the colours its print extras paint, `paint`, when there are any. While `busy` with no `plates`, one plate shows under the model, on the catalog's bed. With `read_only` nothing drags or turns. After the viewer's own drop or plate tap the server sends nothing back; it sends again when it refuses one. |
| `viewer:color` | Colors mode (docs/DESIGN.md 7.7, 7.8): `{on: true, object, base: {color, material}, current: {color, material, name}, strokes, locked, show, busy, command}`, or `{on: false}` to end it. A stroke is `{color, material, name, erase, part, twin?}` with a part rule (docs/PLUGINS.md 2.7); `twin`, when Mirror made one, is the list index of its mirror twin. `strokes` comes when Colors opens (the part's stored strokes, the ones closed unapplied this session, or the agent's proposal), again with an agent's proposal while it is open, and again when the part's stored paint changed while it is open (the agent painted it) and the person has no strokes of their own; it is null otherwise. The viewer keeps the strokes it replaced on its Undo stack. `locked` are the paint entries that aren't part rules, as 1-based owners in the part's paint view: their faces stay and the strokes replay over them. `current` is the colour to paint with, and recolours a selected marker when it changes. `show: false` hides the paint. `command` `{name: clear \| recolor, n, from?, to?}` runs once per `n`; `recolor` moves every stroke in `from` (`{color, material}`) to `to` (`{color, material, name, erase}`). |
| `viewer:curve_split` | Curve split (docs/DESIGN.md 7.7, 7.8): `{on: true, object, step: mark \| surface \| cut, method: tap \| draw, sign: take \| keep, snap, seeds, curve, preview, fresh, params, busy, command}`, or `{on: false}` to end it. A seed is a part rule plus `keep` (docs/PLUGINS.md 8.1); `curve` is loops of points in the part frame. `seeds` and `curve` come when the server sets them (on open, the agent's proposal) and are null after: the viewer owns the marks it makes. `preview` is null until Generating ran, then `{base, result}`: `base` is the folder's URL ending in `/` (add `piece.bin`, `caps.bin`, `field.bin`), `result` the `clay-py curve-split` result (docs/PLUGINS.md 8.1), a refusal included. `fresh` is true when `preview` was made for the marking the server holds now; the viewer draws Generating's added seams and a refusal's `where` markers only while it is. `params` is what Start cut makes, every auto filled in: `{fill, plug_on: piece \| rest, stop, area, height, taper, tolerance}`. `command` `{name: undo \| clear \| close \| smaller \| bigger \| show_attached \| continue, n}` runs once per `n`. The server sends `continue` with the agent's `show_user` proposal (not hosted): the viewer waits until the part is prepared, the marks adopted and the render hashed, then flushes the marking and sends `curve_split_continue`. |
| `viewer:show` | the agent's `show_user` (docs/AGENT.md, "Showing the user"): `{camera?, section?, explode?, t?, tab}`. `camera` is `{azimuth?, elevation?, distance?, size?, center?, fit?}` in `look`'s terms; `section` is `{axis, offset, keep}` or `false`; `tab` is a tab to open (`print` opens Print mode, `laser` the Laser sheet) or null. The hook opens it with the `tab`, `export_open` or `laser_open` event, only while no text field has the focus. |

Client to server (`pushEvent`):

| event | payload |
|---|---|
| `area_pick` | `{area: "main" \| draft_id}`: flip the 3D view. A draft is read-only; canvas modes ignore the flip. A tap during a turn holds that view until the turn ends. |
| `viewer:selected` | `{id \| null}` |
| `viewer:moved` | `{id, matrix}` (new world matrix at t = 0; the server converts it to the local transform) |
| `viewer:snapshot` | `{png: "data:image/png;base64,...", camera: {position, target}, selected, t, section, measure}`. `section` is `{axis, offset, keep: above \| below}` or null, in `look`'s terms. `measure` is `{a: [x,y,z], b: [x,y,z], mm}` or null. |
| `viewer:alerts` | `{}`: the collision warning was tapped. The Objects tab opens at the fit card and runs a check if there's none. |
| `viewer:guide_tap` | `{dir: next \| prev}`: a swipe in guide mode (docs/ASSEMBLY.md 5.2) |
| `plates_pick` | `{n, viewer?}`: Print mode turned to plate n; `viewer: true` when the canvas turned it, so the server doesn't echo it |
| `plates_place` | `{id, plate, at: [x, y], turn_z}`: a part dropped or turned in Print mode, already checked for spacing in the browser. A plate past the last opens a new one. Refused, with the plates pushed back, while a layout runs, for a read-only account or when the layout is stale. Not sent hosted. |
| `toggle_visible` | `{id}`: Hide on the viewer's rail, the same event as the eye in Objects |
| `viewer:color_strokes` | `{object, strokes, areas?}`, debounced 250 ms after each change in Colors mode, the strokes in `viewer:color`'s shape. `areas` is `[{color, material, area_mm2}]`, what each colour covers now. The reply is `{ok: true}` or `{error}`, which the viewer shows. |
| `color_open` | `{object, strokes?}`: the Colors tool (key C) on the selected part. After a reconnect the viewer sends the strokes it painted and hadn't applied, and Colors opens with them. |
| `color_close` | `{}`: Esc or C leaves Colors; the strokes stay for the session |
| `color_apply` | `{}`: Enter applies the strokes, the panel's Apply. Refused hosted. |
| `viewer:curve_split_mark` | `{object, method, seeds, curve, closed, drawing, attached, piece: {count, size, share}}`, debounced 250 ms after each tap or point in Curve split's step 1. `curve` holds the closed loops and `drawing` counts the points of the loop still being drawn. `attached` counts the places a drawn curve still leaves the piece on. The reply is `{ok: true}` or `{error}`, which the viewer shows. |
| `viewer:curve_split_flip` | `{plug_on: piece \| rest}`: the plug's arrow tapped in step 2. Ignored while it cuts, and for a side with no room. |
| `curve_split_open` | `{object}`: the Split off tool (key K) on the selected part |
| `curve_split_close` | `{}`: Esc leaves Curve split |
| `curve_split_continue` | `{}`: Enter on step 1 runs Generating, the panel's Continue. Refused hosted. |
| `curve_split_inspection` | `{}`: the panel's inspection (docs/COMPLIANCE.md "Cut inspection"). The reply is `{state: {generation, registered, loaded, accepted, exterior, required_assets, notices, binding, synthetic, busy}, refusal}`, where `refusal` is `{code, stage, fields}` for the last check that refused, or null. A stale candidate's refusal is `{code: "stale", stage: "freshness", fields}`, `scene` or `file` for each change. `notices` lists `{object, source, text}` for each input the plan couldn't hash, to show as is with a way to plan again. Presentation only. No viewer sends it yet. |
| `curve_split_inspection_loaded` | `{candidate, pose, patch, generation, assets}`: the registered `binding`'s candidate, pose and patch at the current `generation`, with every `required_assets` `{file, sha256}` loaded, each once. The reply is `{pending: true}` or `{error}`; the checked answer stays on the server. |
| `curve_split_inspection_accept` | The same acknowledgement, after loading: Allow exterior changes for exactly what was inspected. |
| `curve_split_exterior_off` | `{}`: Allow exterior changes OFF. Revokes the inspection. |

The panel's sliders also send the window event `clay:curve-split-live` `{name, value}` while they drag (`height`, `taper`, `area` as its stop number 1 to 6, `tolerance`), so the preview follows the finger before the server hears it.

On mount, the hook reads `data-scene-url` and loads the manifest. When LiveView
changes the URL and pushes `viewer:scene` together, the hook uses the pushed
manifest without fetching the same file again.
It still accepts `data-model-url` and `data-ref-url` for projects without a
manifest. `data-area` names a selected draft and is absent on Main. The hook
calls `Viewer.setReadOnly/1` when it changes. While it is set, the hook drops
an in-flight Main fetch and ignores changes to Main's scene URL; the server
pushes the draft with `viewer:scene`. Clearing it loads Main's newest URL.
Main's assigns keep updating while the draft is on screen, without canvas
pushes. A flip clears selection and fits the camera; `viewer:show` waits for
the new scene to load before applying the agent's view.

The hook also reads `data-rendering` (`"true"` while the displayed Main or
draft render runs),
so an empty view says "Rendering the model" instead of looking broken, and a
model on screen desaturates under a light sweep until the new one arrives.
Plugin input checks and print settings that leave the model unchanged show
progress on the job and keep the model still.
Hosted, `data-undrawn` is `"true"` while the mirrored version has objects but
no manifest (the worker's settle was cut, or the manifest was too big to
mirror), and an empty view says "This version
isn't drawn" instead of "No model yet".
The viewer also talks to the page shell through window events (`clay:insets`
in, `clay:mode` out); docs/DESIGN.md 4.4 has that contract.

Shared by the viewer and `look`, so the agent sees what the user sees:

- Default framing leaves out `context` objects (a wall or a long rail would
  shrink the part to a speck), unless nothing else is shown.
- Explode moves roots away from the middle of the scene and children away from
  their parent's centre, on top of the parent's own offset; an object with its
  own removal path moves along it instead, so a fixture comes out of its
  pocket. A fixed push of a fifth of the scene's size separates objects whose
  centres coincide.

## Studio cue delivery

`Clay.Studio.Cues.publish(actor, parent_id, attrs)` admits work only under an
existing authorized parent. `feed_id` is `main` or `draft:<open-draft-id>`.
It never uses a draft's hashed runtime key as a parent ID. Supported kinds are
`phase`, `part_completed`, `part_failed`, `render_completed`, `render_failed`,
`turn_completed`, `turn_stopped`, `turn_failed`, `sheet` and `check`. The producer
supplies `turn_id`, `feed_id`, nonnegative `generation`, `kind`, `targets` and
`result`. Admission adds the real parent `project_id`, shared per-turn `seq`
and elapsed monotonic `at_ms`. Generations increase independently per feed.

`subscribe(actor, parent_id)` opens the authenticated `studio:<parent-id>` topic.
ProjectLive forwards `studio:cues` with a bounded `cues` page and `from_seq`,
`through_seq`, `turn_id`, `generations`, `project_id`, `topic` and `snapshot`.
The browser must apply the page then send `studio_ack` with `turn_id` and
`through_seq`. Until then, no second page queues for that subscription. Envelopes
are at least 70 ms apart, at most fifteen in any second. Phase admits at most twice
per second per feed; a burst keeps only its latest waiting phase. Other admitted
rows remain ordered and lossless. A part or terminal boundary supersedes a waiting
phase for that feed. Turn termination clears every waiting phase.

`studio_resume` accepts a known turn/sequence cursor or requests a fresh snapshot
when absent, expired or ahead. It never accepts a new project/feed identity. Fresh
snapshots page from zero, followed by ordered continuation through every retained
turn in project order. A new retained turn starts at sequence one without a reset.
During turn-to-turn continuation, only a retired cursor causes a reset. Delivery returns
`{:ok, accepted_cursor}` from `resume`; ProjectLive uses that cursor, including nil
when Delivery rejected the requested position. `through_seq` advances
over stale generations and removed drafts omitted from `cues`, so intentional
omissions are not gaps. Consumers discard duplicate envelopes and request a snapshot
on gaps. The server rechecks persisted ownership before sending private rows.

The volatile journal holds at most 20 turns per project, 128 projects, 256 watching
subscriptions, 4096 admitted rows per turn and 16 MiB of encoded row and waiting-phase bytes globally.
Each active turn reserves its final row and 10 KiB for termination inside those
production limits. The first 4095 rows may carry work; `turn_completed`,
`turn_stopped` or `turn_failed` can always close an admitted active turn, including
when a tab has not acknowledged. Pending phases cannot consume that reservation.
Completed turns retire whole, oldest first, when row bytes, project count or the
20-turn budget need room. Empty journal projects leave the project map. Active
turns never retire. A cursor on a retired turn receives an explicit current-turn
snapshot; retained snapshots keep every admitted row. Acknowledged completed turns
can therefore release capacity on the next admission without waiting for 20 turns.
Each input payload is at most 8 KiB with at most 100 targets. Full capacity returns
`{:error, :backpressure}` before accepting a lossless row. Producers log a
refused row and carry on, since a cue never fails the work it describes. A publisher
waits at most five seconds; the agent process does not wait. The test
options `max_rows` and `max_bytes` lower the ordinary admission watermarks; reserved
termination still fits inside the production hard caps. This journal is not a
durable replay archive and does not survive a BEAM restart. LiveView stores only
a subscription handle and cursor.

### Local per-object studio delivery

An active Local turn publishes ordered studio cues through `Clay.Studio.Cues`.
The existing names `part_completed` and `render_completed` mean render_part and
render_done. Tool start, completion and failure, phase, sheet, check, note, ask,
copy, reply and turn stop carry the same turn and owned feed identity.

Assembly consumes unordered results as each real STL finishes. Each completion
keeps its cue. When a row changes, Assembly publishes a partial manifest before
waiting for other objects or PNG output. Repeating an unchanged render sends
only the settled scene. Partial rows for new pending objects have `ghost:
true`, no mesh and no guessed matrix. Previously displayed pending objects keep
their last settled pose. Objects whose anchors depend on `clay_box`, and their
dependency closure, wait until settlement. An anchor that never converges stays
a labelled ghost at its last settled mesh and pose when available. New unresolved
objects have no mesh or guessed matrix. Legacy mutable URLs are pinned to their
old bytes before new tasks can replace them. A failed render keeps its labelled last-good STL and raw hash.

Every locally rendered STL has raw-byte SHA-256 `h` in its sidecar and manifest and a
matching `.stl.gz` beside it. Old cache entries gain these lazily without changing
render or portable adoption keys. Authenticated inline file requests negotiate
precompressed gzip; downloads retain raw bytes. Legacy files without `h` still
use the existing transport. The controller refuses a symlinked or stale gzip. Viewer STL URLs use immutable
content-addressed hard links. Current and one preceding version stay available
per object; the mutable STL remains the render/adoption input.
Hosted renders keep mutable STL URLs and regular checkpoint files without these
local transport assets.

Draft cues use `draft:<id>` beneath the persisted parent UUID and tenant. Cue
mesh URLs use `/files/<parent>/.clay/drafts/<id>/...`. Draft manifests keep their
existing internal URLs for compatibility with `Drafts.viewer_manifest/2`.
Partial bridge notifications always name the draft. They refresh only the
selected feed and do not start following. Ordered subscribers can receive hidden
feed rows; "Resident feeds and views" below covers how the client draws them. Private scratch renders
and hosted workers emit no local studio cues. No draft cue writes a parent job,
chat event or history entry under the draft's derived key.

## Director authority

The lazy shell registers and queues `studio:state` and `studio:cues` before the
Studio import resolves, then replays them in arrival order.

On each asked turn the server publishes `studio:state`: `project_id`, `turn_id`,
`feed_id`, `running`, `held`, `blocked`, latest target and activity. The page sends
`feed_pick`, `hold` and `release` with its current project, turn and feed identity.
Feeds validates all three against the authorized project and current turn.
`area_pick` stays as a compatibility adapter. No camera pose enters the server.
The tab requests recovery through `area_hold` connect params. The server validates
project, turn and open feed before restoring it. The browser restores a finite
pose only when that accepted identity matches its tab-local saved pose.

`studio:cues` is acknowledged after director admission, including pages from
historical turns that cannot steer the current camera. Generations are tracked
per feed. A late target or completed scene load cannot restart a held tween.
A scene change waits for the latest manifest and meshes. Same-box feed changes
keep pose; changed boxes request framing using the existing look camera math.
The caption occupies reserved space in the viewer's free rectangle.

The first camera pointer, wheel or camera key cancels the tween locally before
sending hold. Pending server replies cannot release that hold. Resume and Shift-L
request release and use the latest live target. There is no timed resume.
Temporary attention holds cover typing, the conversation column and editing.
They never release a personal hold. Shots take two seconds, with at least 2.5
seconds between automatic moves and no more than eight per minute. Reduced
motion sets the same target without travel. Turn end clears hold and keeps the
feed in place. The next asked turn follows again.

### Stage, Feed and View

`Viewer` keeps the existing mode and callback API. It delegates rendering to a
single `Stage`, scene state to one primary `Feed`, and projection/navigation and
DOM chrome to `View`. A view records its rectangle in CSS pixels. Stage applies
that rectangle as the renderer viewport and scissor, with the renderer handling
pixel ratio. Modes still use `viewer.renderer`, `objects`, `camera`, `controls`
and `state`; those properties point at their owners rather than duplicate state.

Stage owns the only WebGLRenderer/context and the demand scheduler. Invalidations
coalesce into one callback. Personal camera motion and active modes can request
another frame. Presence alone is capped at thirty frames per second and its
sweep becomes still after thirty seconds. Reduced motion keeps the sweep still
immediately. A settled view, including a held pending render, schedules no frames.
`stage.frames` counts draws and `stage.callbacks` counts scheduler callbacks.

Feed owns SceneObjects, its role palette and sweep uniforms, section plane,
selection, transforms, paint and marks. Materials never borrow another feed's
mutable role colors or uniforms. A plain `Viewer` draws one primary feed.
"Resident feeds and views" below covers multiple feeds, shared immutable
resources and Multicam. Drafts retain the existing read-only inspection behavior.

Every draw resets renderer state, selects the target and view rectangle, clears
color/depth/stencil with writable masks and sets the shadow update flag for that
draw. Section caps still clear their per-object stencil counts. Snapshot rendering
uses the same Stage path and preserves the existing legend and camera metadata.

A lost context suspends drawing and scheduling. Three reconstructs its GL caches
on restoration. Feed releases old shadow targets during loss, before the new context exists.
On restoration it invalidates retained geometry attributes, materials and
textures, then requests a new draw. Mesh identities stay
stable so active editing modes keep their handles, paint, section and selection.
Loads still use SceneObjects generation checks. Destroying a feed advances its
generation so late resources cannot repopulate a disposed scene. Destroying Stage
cancels its timer/frame, removes context listeners and disposes the renderer.

Run `make viewer-unit` and `make viewer-check CHECK=stage DEVICE=desktop|phone`
for ownership, demand scheduling, real context loss/restoration with visible paint
and section, and ten-second idle observations without a measuring rAF loop.
The Stage check advances only the presence start timestamp to simulate a held
sixty-second job, then observes another real ten-second idle window. Run the
existing areas, coloring, curve-split, curve-split-drag, selection, plates, volumes
and touch checks on both profiles to verify the compatible Viewer API.

The mesh worker computes smooth outline normals alongside the STL edges. It
stores three signed bytes per vertex in facet order. Selection and rendering
draw the rim with the same geometry as the part. Large uploads share a one MiB
frame budget across each geometry's attributes.

### Resident feeds and views

`Viewer.registerFeed(id, manifest)` retains a manifest already authorized by the
server. `updateFeed(id, manifest)` updates that feed even while hidden, and
`showFeeds(ids)` admits one to four distinct IDs. `main` is the compatible Viewer
scene and stays resident as the CPU primary when four contenders hide it. These
methods do not authorize URLs or replace the server's project/feed checks.
Compare's Grid and Lead controls use this API (docs/DESIGN.md).

Stage draws each view through its existing renderer, viewport and scissor. Tile
cameras follow Main's pose with their own aspect ratios. Materials, section planes,
selection and render sweeps belong to each feed. `setFeedDiff(id,
{onlyChanges, ghosts})` compares verified geometry identity, transforms and paint,
and loads Main ghosts through separate resource leases. The existing mode APIs
exit Multicam and restore Main's full rectangle before entering Colors, Curve
split, Texture, Guide, Plates or a volume selection. Draft keyboard edits stay
inert. Tile selection never calls Main's selection callback.

The client listens to authenticated `studio:state` and `studio:cues` window events.
Only current project/turn rows for explicitly registered feeds can replace resident
objects. Generation and sequence checks reject stale or repeated updates. Hidden
updates do not change the selected view or Main. The existing selected-feed and
Main `viewer:scene` adapters remain in place.

View leases protect visible feeds. Unreferenced feeds evict in LRU order; their
manifests survive for a later reload. Disposal invalidates in-flight generations
and cancels partial GL uploads immediately. Phone tiles keep context-owned GPU
attributes and pick through a one-pixel ID/depth target in the same renderer.
They release STL, BVH, parts and paint CPU leases after upload. Verified GPU
geometry can be shared between tile owners; releasing one owner cannot dispose
a survivor's buffers. Context loss invalidates all old tile identities before
refetching their manifests and restoring section/selection state. Dispose old
GL handles while the context is lost, before Three replaces its caches. Keep
Main's shadow rebuild pending until Main actually draws.

Admission measures authenticated raw URL lengths before starting workers.
For project files, HEAD uses the existing authenticated raw-download path to
bypass gzip without downloading bytes. Unknown or compressed HEAD lengths refuse with the explicit single-feed/step
fallback. Phone Multicam refuses over 40 MB; resident caps are 128 MB GPU and
96 MB CPU on phones, 512 MB each on desktop. Preparation reserves space before
loading. The ledger includes source transfers, mode caches, ghost geometry,
completed staged uploads, textures and actual/reserved shadow targets. Never
estimate memory from STL bytes alone. Large single-feed inspection remains a
separate case from four-feed admission.

Run `node --test assets/viewer-test/feed-cache.test.mjs` and the tagged ExUnit
wrapper `test/clay/feed_cache_contract_test.exs`. The final browser check requires
the existing viewer fixtures and the perf fixtures in the ignored
`assets/viewer-test/fixtures/perf` directory. Prepare those with
`prepareFixtures` and `feedFixtures` from `assets/perf/studio/fixtures.mjs`, saving
`{fixtures, feeds}` as `manifest.json`. Then run
`make viewer-check CHECK=feeds DEVICE=desktop` and repeat with
`DEVICE=phone`. Both configurations are headless and close the named session.
The check records real four-feed draws, shared pose, picking, section isolation,
context recovery, ten-second idle, memory for hashed p50/p90/26-part fixtures,
hidden Main, twenty eviction rounds and the real phone refusal fixture.
Headless cadence is diagnostic only. This check doesn't cover hardware frame
rates, real iPhone process memory or an installed Clay Local; those need runs on
real devices.

The `__studioPerf` opt-in enables the `__clayPerf` adapter with `enterFeeds`,
`leaveFeeds`, `snapshot`, scheduler/render counters and batches listing every
view drawn in each frame. Normal sessions retain no frame trace. Snapshot CPU/GPU
peaks come from the Stage allocation ledger; absent device process memory stays
unknown.


## Measured check replay inputs

Local fit, mechanics and printability producers publish a `check` cue with `kind`,
`state`, `replay_url` and the JSON content hash `h`. The authenticated URL points
to `.clay/out/checks/<sha256>.json`. Large frame arrays and facet masks stay in
that file, outside the 8 KiB cue limit. These files are producer artifacts, not
design files or History revisions. They share the global 5 GB replay budget and
twenty-turn limit per project. Admission counts JSON, immutable collision copies
and facet masks before publication. Current reports and retained turn journals
keep their referenced bytes. Whole-turn eviction also reclaims sidecars once no
report or retained turn needs them. A short publication pin protects in-flight
writes; expired pins and unused masks are reclaimed. Refused admission leaves
replay unknown without changing the check verdict.

Version 1 JSON binds each object's `id` to the checked raw STL SHA-256 `h`.
Fit includes checked `times`, object world `frames`, resolved joint axes/origins
and `travel`, stationary and moving object/ancestor motion definitions, and each pair's exact `worst_t` and `worst_frames`. An interfering
pair carries a collision descriptor with owned `path`, authenticated `url` and
raw-byte `h`. The collision is in world coordinates at those exact matrices.
The producer copies it to a hash-named STL before the next fit check can replace
its working directory. A clean pair has no collision artifact.

Assembly includes the actual solver `sequence`, checked seated `copies`, resolved
`joints` and sampled world `frames`. The sequence retains measured directions,
distances and motion-path references. Absent collision volumes or exact worst
motion times remain null. A diagnostic image cannot supply those values.

Printability's `facet_mask` carries `mesh_h`, the original STL `facet_count`,
`rotate` in OpenSCAD Euler degrees, row-major `print_transform`, the measured
`max_overhang_deg`, original zero-based `facets`, print-space unit `normals` and
`angles_deg` from vertical. Python applies the rotation before analysis and,
when requested, translates the filtered part's lowest Z to zero. Sliver removal
retains a mapping to original indices. The mask follows the measured overhang
selection, including the existing floating-body exclusion and angle tolerance.
It does not change advice, mechanics verdicts or connector admission.

`Clay.Assembly.validate_check/3` rejects changed mesh bytes, scene poses/joints,
missing or foreign collision artifacts and malformed/nonfinite measurements.
Validation compares motion definitions and requires all moving objects and the
producer's complete sample times, including newly introduced keyframes.
An overlay consumer must pass its expected `rotate` and `print_transform` to
reject a mask measured in another print pose. Rejected producer data publishes
`state: "unknown"` without drawing invented motion or reporting a clean check.
docs/DESIGN.md covers how the viewer animates a replay, including its amber and
coral styling, grayscale and reduced motion.
