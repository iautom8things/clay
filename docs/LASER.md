# Laser cutting: flat parts for the xTool P3

This doc covers laser-cut parts in Clay: the material catalog, how a laser
part is drawn in OpenSCAD, the check for what would stop it cutting cleanly,
and the SVG export for the xTool P3. It is for users who want to cut flat
parts and for contributors who work on the laser code.

This file is the contract for laser-cut parts. If code and this file
disagree, fix one of them in the same change.

## Why

A printed part fails on fit: a peg too fat for its hole, an overhang that
sags. A laser-cut part fails in its own ways. The beam takes material with
it (the kerf), so a part drawn at size comes out small and its slots come
out wide. A wall thinner than the beam chars through. The middle of a cut
O falls out. A piece under a centimetre drops between the bed's slats. And
the laser reads colour as an instruction, so a grey, a gradient or a shaded
picture is a job it can't run.

Clay treats a laser part the way it treats a print: drawn in OpenSCAD at
true size, checked for what would stop it cutting and engraving cleanly,
and exported as files the machine takes. The user says "I want a lasercut
coaster" and gets SVG they can import into xTool Studio and run.

Clay targets one machine, the xTool P3, and one format, SVG.

## 1. The machine and the materials

`priv/laser/materials.json` is the catalog, read by `Clay.Laser.catalog/0`:

- `machine`: the P3. 80 W CO2, a 915 x 458 mm bed, the slat bed as
  standard (the honeycomb panel is optional and covers half the bed), xTool
  Studio as its software. Bare metal needs the IR module, which Clay
  doesn't drive.
- `materials`, by id: `title`, `kind`, nominal `thickness`, typical `kerf`,
  `min_feature` (the thinnest wall or finger that survives), `min_gap` (the
  narrowest slot that stays open), `min_hole`, `fit` (`press`, `slip`,
  `free` defaults, section 2), `stock` (sheet sizes it's sold in, the first
  being the default), `color` (the sheet in the 3D view), `engrave_color`
  (the burn), `waste_color`, `preset` (xTool Studio's material name),
  `settings` (power, speed and passes or density for cut, score and
  engrave, with their `source`) and `notes`. A material with `cut: false`
  is engrave and score only: slate, glass, anodised aluminium.
- `forbidden`, by id: materials that must never go in the laser, each with
  `why`. PVC and vinyl, polycarbonate, ABS, HDPE, polystyrene and
  polypropylene foam, fibreglass, coated carbon fibre, chrome-tanned
  leather, PTFE and bare metal. The scene refuses them by name.

The settings are starting points from published P3 numbers. The P3 cut
3 mm basswood with a 0.134 mm kerf in measured tests; acrylic runs nearer
0.2 mm.

## 2. A laser part and its sheet

A part is laser cut when it has `laser`:

```json
{"id": "coaster", "role": "part", "source": {"type": "scad", "file": "coaster.scad"},
 "laser": {"material": "basswood_3", "sheet": "Coasters", "test": false}}
```

- `material`: a catalog id. Required.
- `sheet`: a name that groups parts onto their own sheets in the export.
  Optional.
- `test`: true for a test cut (the kerf coupon), which goes on the first
  sheet so it's cut before anything else.

Only parts take `laser`, and a part is printed (`print`) or laser cut, not
both. A laser part takes its material's `color` in the scene.

### The sheet the user has

Real sheets aren't their nominal thickness, and kerf varies by material and
machine. `Clay.Laser.sheet/2` gives the sheet of a material as the user has
it: `thickness`, `kerf`, and `press`, `slip`, `free` (mm added to the
thickness for a slot that takes the sheet: it stays put, slides in by hand,
or is loose). `source` is `"measured"` once the user recorded any of them,
else `"default"`, the catalog's values.

`Clay.Laser.put_sheet/3` records them in `Clay.Settings` under `laser`:

- `thickness`: the sheet measured with calipers, within 40% of nominal.
- `kerf`: 0 to 0.6 mm, or `length`: the kerf coupon's 100 mm strip as cut.
  Cut with kerf `k`, it comes out `100 + k - true_kerf` long, so
  `kerf = cut_kerf + 100 - length`.
- `press`, `slip`, `free`: -0.5 to 1 mm, read off the coupon's slots.
- `note`.

The hosted worker doesn't record them; its parts use the catalog values.

### In OpenSCAD

`.clay/clay.scad` gives a laser part two functions:

- `clay_sheet()`: the thickness.
- `clay_slot(kind = "press")`: a slot's width, the thickness plus the
  `press`, `slip` or `free` fit.

They read the `_clay_laser` table, `[[id, [thickness, press, slip, free]]]`,
which `Clay.ScadLib` writes for every laser part that calls them. Changing
the measured sheet re-renders those parts.

## 3. Rendering a laser part

A laser part's .scad draws 2D at true size on three layers:

```openscad
include <.clay/clay.scad>
clay_cut() difference() { offset(r = 3) square([80, 50], center = true); circle(d = 5); }
clay_engrave() text("MAPLE", size = 12, halign = "center", valign = "center");
clay_score() offset(delta = -4) square([80, 50], center = true);
```

- `clay_cut()`: the material that stays. Every outline and hole of it is a
  closed path cut through the sheet.
- `clay_engrave()`: areas burned into the top face, all at one setting.
- `clay_score()`: shapes whose outlines the laser traces lightly. Give it
  the shape, not a frame, or both edges get scored.

Each module shows its children only while `clay_layer` (a `-D` define)
names its layer, or always at the default `"all"`, so the file still opens
in the OpenSCAD app. Something 3D comes in through `projection()`.

`Clay.Laser.render/4` (called by `Clay.Assembly` for laser parts) exports
four 2D SVGs from OpenSCAD in parallel, with `clay_layer` set to `cut`,
`engrave`, `score` and `none`. It's an error when:

- the `none` run draws anything: a shape sits on no layer;
- a layer the file uses exports nothing: it holds 3D shapes;
- nothing is drawn at all.

Then `clay-py laser-part` reads the SVGs (OpenSCAD writes y negated; holes
are rings nested an odd number of times) and writes:

- `<id>.stl`: the cut region extruded from z = 0 to the thickness, with
  engraving recessed up to 0.3 mm and scores grooved, so the 3D view shows
  the part as it comes off the bed. A part that only marks shows on a blank
  5 mm larger than its marks.
- `<id>.marks.stl`: a 0.02 mm film on the floor of the engraving and
  scores. The viewer and `look` draw it in the material's `engrave_color`.
  Absent when nothing is marked.
- `<id>.laser.json`: the three layers as polygons with holes, its bounding
  box and stats (cut length, engraved area, pieces).

A laser part's frame is the sheet lying flat, top face up: the face the
laser engraves. The render's cache key includes the material, its
thickness and the laser code, so recording a sheet re-renders.

### Cuttability and etchability

`Clay.Laser.check/2` runs `clay-py laser-check` on the layers. It returns
numbered issues, errors first, each with a point in the part's own 2D
frame, a summary and a picture (cuts red, scores blue, engraving dark,
issues numbered). The report carries `laser: true`; `printability` on a
laser part returns the same.

| kind | severity | what |
|---|---|---|
| `empty` | error | nothing on any layer |
| `cannot_cut` | error | a cut on an engrave-only material |
| `too_big` | error | bigger than the bed either way round |
| `thin_wall` | warning | a wall, finger or tip under `min_feature`: what an opening of that width erases |
| `thin_bridge` | warning | the same, holding two otherwise separate areas together |
| `narrow_gap` | warning | a slot or gap under `min_gap`, which the kerf closes |
| `small_hole` | warning | a round-ish hole under `min_hole` (long ones are slots) |
| `drop_out` | warning | a piece inside another's hole, which falls out once cut |
| `tiny_piece` | warning | a piece under 10 mm, which falls between the slats |
| `fine_engrave` | warning | engraving thinner than 0.15 mm, the beam's spot |
| `engrave_outside` | warning | engraving off the part, over a hole or the waste |
| `score_outside` | warning | score lines running off the part |

## 4. The export

`Clay.Laser.Export.run/2` renders the scene, checks each laser part, then
runs `clay-py laser-export` with a spec:

```json
{"title": "...", "slug": "...", "machine": {"id": "p3", "title": "xTool P3", "bed": [915, 458]},
 "sheet": null, "spacing": 3, "margin": 6,
 "parts": [{"id": "...", "name": "...", "layers": ".../<id>.laser.json",
            "material": {...the material with the user's sheet...}, "sheet": null, "test": false}]}
```

It takes `objects` (default every laser part) and `sheet` (`[w, h]` mm,
the user's stock, which must fit the bed; default each material's first
`stock` size that fits).

### Kerf

The beam removes about a kerf's width centred on its path. Clay moves every
cut path half the kerf out of the material (a mitred buffer of `kerf / 2`),
so outlines grow, holes shrink, and the part comes out the size it was
drawn. A slot narrower than the kerf vanishes; that's a `kerf_lost`
warning. Studio's own Kerf offset and Resize slots stay off.

### Nesting

Parts are grouped by test cut (first), material and `laser.sheet` name, and
each group is packed with MaxRects (best short side fit), each part upright
or turned a quarter, 3 mm apart and 6 mm from the sheet's edge. Packing
starts in the top left corner, where the user lays the stock against the
bed's corner. A part too big for the stock gets a sheet of its own, up to
the bed's size; one too big for the bed is a `too_big` error.

### The SVG

Each sheet and each part becomes an SVG that xTool Studio imports at size:

- `width` and `height` in mm, with a matching `viewBox`, one user unit per mm.
- Three groups in the order the auto-plan runs them: `engrave` (filled and
  outlined `#000000`, even-odd), `score` (`#0000ff` hairlines), `cut`
  (`#ff0000` hairlines). Strokes are 0.1 mm.
- Cuts run holes first, then pieces nested inside others' holes, then
  outlines, each in rows from the bottom left, so nothing is cut free
  before its holes and the head doesn't zigzag.
- Every path is closed (`Z`). No greys, opacity, gradients, images, text,
  clips, filters or transforms: Studio drops text and ignores clips. No
  path is drawn twice, since Studio cuts it twice.

`audit_svg` checks each sheet for all of that; anything it finds is an
`svg_audit` error in the report.

Studio makes one layer per colour but doesn't know which operation each is,
so the user sets red to Cut, blue to Score and black to Engrave. The
settings card says so.

## 5. Export files

In `<project>/export/laser/`:

- `sheets/<stem>_sheet<n>_<material>.svg`: one per sheet.
- `sheets/sheet<n>.png`: each sheet drawn, and `sheets/sheets.png`, all of
  them on one contact sheet.
- `parts/<id>.svg`: each part on its own, at the origin, kerf compensated.
- `settings.md`: the Studio steps (import at 96 DPI and keep its size, set
  the three layers, leave Kerf offset at 0 and Resize slots off, keep Auto
  order, lay the sheet in the top left corner, use the honeycomb panel for
  small pieces), each material's settings table, and the sheets.
- `report.json`: `sheets` (each with `n`, `name`, `test`, `material`,
  `material_title`, `size_mm`, `file`, `image`, `parts`, cut and score
  lengths, engraved area, `time_s`, `settings`), `parts`, `issues` (the
  export's and each part's check, in the shape of docs/ASSEMBLY.md 1),
  `contact_sheet`, `total_time_s`, `colors`, `materials`, `machine`,
  `input_hash`, `at`.

`Clay.Laser.Export.last/1` reads the report with `stale`: true when the
scene, a laser part's layers, a measured sheet, the catalog or the
exporter changed since.

Laser time is a rough estimate: cut and score lengths at their speeds (and
cut passes), engraving line by line across each cluster (a word, a logo)
with 5 mm of run-up at each end, plus a fifth for moves between them.

`Clay.Laser.Export.start/2` runs it as a job of kind `laser`.

## 6. MCP tools

`Clay.MCP.Tools.Laser` (lib/clay/mcp/tools/laser.ex):

- `laser_materials`: the machine, every material (with the user's sheet
  and whether it's measured) and the forbidden list. With `material` and
  any of `thickness`, `length`, `kerf`, `press`, `slip`, `free`, `note`, it
  records the user's sheet and re-renders.
- `laser_check`: the cuttability check of one laser part (default the
  first), with its picture.
- `export_laser`: section 4, with `objects` and `sheet`. Posts a chat card
  with the sheets and downloads that opens the Laser sheet. Not on the
  hosted worker.

`printability` on a laser part runs `laser_check`. `export_print` leaves
laser parts out and points at `export_laser`. `new_part` takes `material`
to make laser parts from a laser template. `show_user` with `tab: "laser"`
opens the Laser sheet. `check_fit` pairs every laser panel with every
other, so finger joints are checked like any fit.

## 7. The agent

The system prompt's "Laser cutting" section (`Clay.Agent.Prompt`) teaches:
what makes a request a laser part ("lasercut", "xTool", a part of plywood
or acrylic), asking for the material, refusing forbidden ones, the three
layers, flat colours only, never compensating the kerf by hand,
`clay_slot()` for joints and the kerf coupon to measure them, the box
template, `laser_check` after every change, and `export_laser` (or, on the
worker, that the user exports on the Mac). While the scene has a laser
part, the turn reminder repeats the rules.

## 8. Templates

A template is a laser template when its header has `// laser: <material>`,
the default material of the parts it makes. `// panels:` makes it one
laser part per panel, all from the same file:

```
// panels: bottom; front@front glue bottom; lid@lid rests front if lid
```

Each entry is `name[@anchor] [glue|rests other] [if param]`. The first
panel is the root (`<id>_<name>`, at the origin); each other is pinned to
the root's anchor of its name, with `defines: {"panel": name}`, and joined
to `other` by a `glue` or `rests` joint. `if param` makes the panel only
when that parameter is non-zero.

- `laser_kerf_coupon`: a 100 mm strip with seven slots at the thickness
  -0.15 to +0.2 mm, each engraved with its offset, and a tab to try in
  them. A test cut.
- `laser_box`: a finger-jointed box, `width` x `depth` x `height` outside,
  with an optional lift-off lid and engraved `lid_text` and `front_text`.
  The front and back own the corners; every edge has an odd number of
  fingers.

## 9. In the app

- The header's Cut button and the menu's "Laser files" open the Laser
  sheet (`laser_open`); both show only while the scene has a laser part.
  Opening it starts an export when there's none or the last is out of
  date.
- The Laser sheet (`ClayWeb.LaserComponents`) shows the running stage, or
  the last export: a carousel of sheets, the sheet count, laser time and
  material, whether it's ready to cut (or what to look at, or out of date
  with Export again), a page of Studio settings per material, each sheet's
  SVG to download, the settings card, and a page of each part's own SVG.
  Read-only accounts can download but not export.
- The inspector's check row on a laser part reads "Cuts cleanly",
  "Checking it cuts", or the issues, and the identity line names the
  material.
- The 3D view shows the burn mesh in the part's `engrave_color`.
- The Print sheet lists only printed parts.
