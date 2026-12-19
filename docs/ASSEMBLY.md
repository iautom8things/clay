# Assemblies: hardware, joints, print export and the assembly guide

This doc covers everything Clay does once a design has more than one piece:
the screws, inserts and magnets that hold pieces together, how pieces connect
and move, the check that tries to put them together, the Bambu-ready print
files, and the step-by-step assembly guide. It is for contributors who work on
that code and for plugin authors who read its formats. Users can read it to
learn what the checks report and what an export contains.

This file is the contract for that behaviour. If code and this file disagree,
fix one of them in the same change.

`Clay.Assembly` (scene to STLs, `docs/SCENES.md`) is the render pipeline and is
a different thing. Everything here builds on the scene format in SCENES.md.

## Why

A bird feeder designed in Clay printed in six plates and about 20 hours. Then:

- The roof was meant to be screwed to the frame. The agent cut 3.4 mm holes in
  the roof and 2.5 mm holes in the frame, but never said which screws, never
  asked how they bite into PLA, and never listed what to buy.
- A swappable detent spring sat in a pocket at its root, free at its front.
  Nothing held it down except the tray above. With the tray out it lifted out
  and fell through the floor grid; its tip drifted 3 mm sideways. The agent
  found this only when asked "what was your plan with this?", after the
  8-hour frame print.
- The agent wrote a 157-line `export_3mf.py` by hand to get plates for the
  X1C, and fought Bambu's CLI for an hour to make it slice.
- There was no assembly order, no picture of which piece goes where, and no
  list of hardware.

So Clay now treats an assembly as something to plan and prove, every time:

1. **Plan** the joints and the hardware before modelling (the agent's rules,
   section 6).
2. **Model** with real hardware: a catalog of standard parts, placed in the
   scene, whose holes the parts carve with `clay_holes()` (section 2).
3. **Record** how every piece is held or moves, as joints (section 3).
4. **Check** by trying to put it together: what holds each piece in each
   direction, whether moving parts move and stay put, whether flexing
   features survive, whether the screws are long enough, and in what order
   the pieces can go together at all (section 3).
5. **Export** a 3MF for the X1C that opens and slices in Bambu Studio, one
   plate per large part, with names, print orientations and each part's own
   colour from the AMS, plus the hardware list with where to buy it and a
   sheet for uploading to MakerWorld (section 4).
6. **Guide** the user through assembly in the app, and export the guide as
   pictures, a web page and a PDF, with the hardware list (section 5).

## 1. Conventions

- Millimetres, degrees, Z up, as in SCENES.md. The scene shows the assembly
  **as it is used**: gravity is world -Z. A part's print orientation is
  separate (`print.rotate`, section 4.1).
- Ids match `[a-z0-9_]+`, for objects and joints alike.
- Matrices are 16 numbers, row-major, as in SCENES.md.
- "Front" is -Y, "back" +Y, "left" -X, "right" +X, "up" +Z.
- Clay's own outputs for this feature live in `.clay/out/mechanics/`
  (check), `.clay/guide.json` (the guide's editable steps) and the project's
  `export/` folder (everything the user takes away: 3MF, STLs, BOM, guide).

### Issues

The fastener check, the mechanics check and the export share one issue shape,
so the agent, the app and the eval read them the same way:

```json
{
  "code": "free",
  "severity": "error",
  "objects": ["detent"],
  "joint": null,
  "state": "tray removed",
  "message": "detent: with the tray removed, nothing holds it down. It lifts straight out of its pocket (+Z) and tips up about its root.",
  "fix": "Glue the root (a glue joint), or add a snap tab or a screw.",
  "where": [0, -112, 14],
  "direction": {"type": "translate", "axis": [0, 0, 1]},
  "moved": {"objects": ["detent"], "delta": [16 numbers]},
  "image": ".clay/out/mechanics/issue_1.png"
}
```

- `severity`: `error` (the design doesn't work as stated), `warning` (it
  works but the agent must fix it or ask the user), `info`.
- `message` is one or two plain sentences that start with the object's id;
  `fix` is one sentence or null. Neither has markdown.
- `where` is a world point to aim a look at, or null.
- `direction` is `{"type": "translate", "axis": [x,y,z]}` or
  `{"type": "rotate", "axis": [x,y,z], "pivot": [x,y,z]}` (right hand), world
  frame, or null.
- `moved` is a world delta matrix that shows the problem when applied to
  those objects (10 mm or 10° along the free direction), for pictures. Null
  when it doesn't apply.
- `image` is filled by the Elixir side after it draws the issue (section 3.6).

## 2. Hardware

### 2.1 The catalog (`priv/hardware/`)

```
priv/hardware/index.json         the catalog, read by Elixir and Python
priv/hardware/build_index.py     writes index.json from the standards tables in it
priv/hardware/bambu_store.json   Bambu Maker's Supply snapshot: part code -> product page,
                                 variant, pack, price, stock, material, and the date checked
priv/hardware/<module>.scad      geometry generators: screw, nut, washer, insert, magnet,
                                 bearing, pin, spring
```

`index.json` is generated, so the tables (ISO numbers, print allowances) live
in one readable place and the JSON never drifts by hand:

```json
{
  "version": 1,
  "materials": {
    "pla":  {"title": "PLA",  "e_mpa": 2750, "strain_once": 0.020, "strain_repeat": 0.012, "z_frac": 0.30, "mu": 0.35,
             "mu_low": 0.25, "mu_high": 0.50, "uts_mpa": 50, "rest_strain": 0.0025, "density": 1.24},
    "petg": {"title": "PETG", "e_mpa": 1800, "strain_once": 0.035, "strain_repeat": 0.021, "z_frac": 0.39, "mu": 0.30,
             "mu_low": 0.25, "mu_high": 0.50, "uts_mpa": 45, "rest_strain": 0.005, "density": 1.27},
    "abs":  {"title": "ABS",  "e_mpa": 2000, "strain_once": 0.025, "strain_repeat": 0.015, "z_frac": 0.35, "mu": 0.30,
             "mu_low": 0.35, "mu_high": 0.60, "uts_mpa": 40, "rest_strain": 0.005, "density": 1.04}
  },
  "practice": ["one sentence per rule, see 2.8"],
  "items": [
    {
      "id": "m3_shcs",
      "kind": "screw",
      "title": "M3 socket head cap screw",
      "standard": "ISO 4762",
      "size": "M3",
      "d": 3.0,
      "short": "M3 SHCS",
      "lengths": [{"mm": 10, "label": "10 mm", "sources": [source, ...]}, "...", {"mm": 40, "label": "40 mm", "sources": []}],
      "length_default": 12,
      "dims": {"head_d": 5.5, "head_h": 3.0, "core_d": 2.4, "pitch": 0.5, "key": 2.5},
      "mass_g_per_mm": 0.055,
      "buy": "M3 x {label} socket head cap screw, ISO 4762 / DIN 912, A2 stainless",
      "tool": {"name": "2.5 mm hex key", "d": 6.5, "length": 80},
      "color": "#cbd5e1",
      "render": {"module": "screw", "params": {"d": 3.0, "core_d": 2.4, "head": "socket", "head_d": 5.5, "head_h": 3.0, "key": 2.5}},
      "features": {
        "clearance":   {"type": "through",     "d": 3.5, "note": "passes freely (ISO 273 medium + 0.1 for printing)"},
        "close":       {"type": "through",     "d": 3.3, "note": "locates the part, little play"},
        "counterbore": {"type": "counterbore", "d": 3.5, "head_d": 6.5, "note": "head sits below the surface; anchor the screw at the counterbore floor"},
        "relief":      {"type": "blind",       "d": 3.5, "extra": 1.0, "note": "a clearance hole that stops 1 mm past the tip"},
        "tap":         {"type": "blind",       "d": 2.5, "extra": 1.0, "min_engage": 6.0, "note": "threads straight into PLA; fine for a few assemblies"}
      },
      "default_holes": ["counterbore", "tap"]
    }
  ]
}
```

Fields of an item:

| field | meaning |
|---|---|
| `id` | `<size>_<form>`: `m3_shcs`, `m3_button`, `m3_flat`, `wood8_flat`, `m3_nut`, `m3_washer`, `m3_insert`, `magnet_6x3`, `bearing_608`, `dowel_4`, `filament_pin`, `spring_compression` |
| `kind` | `screw`, `wood_screw`, `nut`, `washer`, `insert`, `magnet`, `bearing`, `pin`, `spring` |
| `title`, `standard`, `size`, `d` | what it is; `d` is the nominal diameter |
| `short` | the short name in labels: `M3 SHCS`, `M3 insert`, `6x3 magnet` |
| `lengths`, `length_default` | stock lengths (screws, pins), each with its own `sources`. Items without a length leave these out. |
| `sources` | where to buy it (items without lengths; below). `[]` when nobody verified one |
| `hole_tested` | `false` on Bambu's own inserts: their hole size is a guess until a test print proves it |
| `params` | parametric items only (`spring_compression`): `{name: {"default": n, "description": "..."}}` |
| `dims` | the standard dimensions the generator and the checks use |
| `mass_g_per_mm` or `mass_g` | for the stability check |
| `buy` | the purchasable wording; `{label}` is the length's label, `{name}` a param |
| `tool` | what installs it, and the size of the tool for the access check (`d` across, `length` reach), or null |
| `install` | one sentence on installing it (inserts, nuts, magnets, bearings, pins), for the guide |
| `pull_n` | magnets: approximate pull force at contact, N |
| `color` | viewer colour |
| `render` | the generator module in `priv/hardware/<module>.scad` and its fixed params; Clay adds `length` and the instance's `params` |
| `features` | the hole features a printed part can carve for it (2.3), by name. A size may name a param: `{"param": "od", "add": 0.6}` (the spring's pocket). |
| `default_holes` | the usual pair, first for the part the item enters from, last for the part that grips it |

A source is one place to buy a stock length or an item, as checked on the
date it carries:

```json
{"vendor": "bambu", "code": "AA188", "title": "M3x10 FHCS Machine Screw (20PCS)",
 "url": "https://us.store.bambulab.com/products/m3-flat-head-cap-machine-screws-fhcs?id=42376310128776",
 "pack": 20, "price_usd": 1.18, "material": "carbon steel", "fit": "close",
 "differs": "carbon steel, not A2 stainless", "checked": "2026-10-03"}
{"vendor": "mcmaster", "code": "92125A130", "url": "https://www.mcmaster.com/92125A130/",
 "pack": null, "material": "18-8 stainless steel", "fit": "exact", "checked": "2026-10-03"}
```

- `bambu`: a Bambu Lab Maker's Supply part. `code` is the part code
  MakerWorld's BOM picker takes as the product ID; `url` opens the US store
  page with that size preselected (`?id=<variant>`); `pack` is pieces per
  pack; `in_stock: false` appears when it was out of stock. The codes per
  item and length are the `BAMBU` table in `build_index.py`; pack, price,
  stock and material come from `bambu_store.json`. Where Bambu sells both,
  the stainless part is listed (M2 flat heads 6 to 12 mm, M2.5 x 10 SHCS,
  M2.5 x 6 button head, the M2.5 nut and washer). AA001 (M5 x 12) isn't
  mapped: its head type is unclear.
- `mcmaster`: a McMaster-Carr part number, only where one was verified
  (M3 x 5 and M3 x 8 SHCS, M3 x 10 flat head, the M3 insert so far).
- `fit`: `exact`, or `close` with `differs` saying how: Bambu's full-range
  screws, nuts and washers are **carbon steel**, not the A2 stainless the
  `buy` text asks for; its dowels are stainless, not hardened; its bearings
  ZZ shielded, not 2RS sealed; its M2.5 and M3 washers 5 and 6 mm across,
  not ISO 7089's 6 and 7.
- Amazon is never stored: product ids change and listings change contents.
  The BOM builds a search link from the line's `buy` text instead (2.5).

Bambu has nothing for M4, M5 and M6 screws other than M4 button heads and
M6 x 35 SHCS, nor for wood screws, ruthex inserts, M5 nuts, M4 and M5
washers, 4 and 6 mm dowels, filament pins or the parametric spring, and the
M8 to M12 items carry no Bambu source yet (nobody has checked the store for
them); those
lines buy from McMaster-Carr or the Amazon search.

Feature names are shared across items, so the checks can read them:
`clearance`, `close`, `counterbore`, `countersink`, `relief` (the item passes
or seats; `relief` is a clearance hole that stops 1 mm past a screw's tip, for
the part under an insert or a screw that ends in a part without gripping it),
`tap`, `pilot`, `thread`, `insert`, `trap`, `slot`, `press`, `glue`, `captive` (the
part **grips** the item), and `slip`, `free`, `pocket` (it sits there but
isn't held).

#### What's in it

Print allowances are for the X1C with a 0.4 mm nozzle in PLA, holes printed
vertically (holes come out 0.1 to 0.2 mm small, so the CAD sizes below are
the ones to model). The `tolerance` field of a hardware object (2.2) adds to
every diameter it carves, for when a fit comes out wrong on the user's
printer. The measured fit's `hole` (docs/PLUGINS.md 4.11), from the
tolerance plugin's coupon, adds to every diameter in every part of that
material; it is 0 until measured.

Metric machine screws, M2, M2.5, M3, M4, M5, M6, M8, M10, M12, each as `shcs` (ISO 4762
socket head), `button` (ISO 7380 button head) and `flat` (ISO 10642 90°
countersunk):

| size | SHCS head d x h, key | button head d x h, key | flat head d, key | clearance | close | tap (PLA) | counterbore d (SHCS) |
|---|---|---|---|---|---|---|---|
| M2 | 3.8 x 2.0, 1.5 | 3.5 x 1.3, 1.3 | 4.4, 1.3 | 2.5 | 2.3 | 1.7 | 4.4 |
| M2.5 | 4.5 x 2.5, 2.0 | 4.7 x 1.5, 1.5 | 5.5, 1.5 | 3.0 | 2.8 | 2.1 | 5.5 |
| M3 | 5.5 x 3.0, 2.5 | 5.7 x 1.65, 2.0 | 6.72, 2.0 | 3.5 | 3.3 | 2.5 | 6.5 |
| M4 | 7.0 x 4.0, 3.0 | 7.6 x 2.2, 2.5 | 8.96, 2.5 | 4.6 | 4.4 | 3.4 | 8.0 |
| M5 | 8.5 x 5.0, 4.0 | 9.5 x 2.75, 3.0 | 11.2, 3.0 | 5.6 | 5.4 | 4.3 | 10.0 |
| M6 | 10.0 x 6.0, 5.0 | 10.5 x 3.3, 4.0 | 13.44, 4.0 | 6.7 | 6.5 | 5.1 | 11.0 |
| M8 | 13.0 x 8.0, 6.0 | 14.0 x 4.4, 5.0 | 17.92, 5.0 | 9.1 | 8.5 | 6.7 | 14.5 |
| M10 | 16.0 x 10.0, 8.0 | 17.5 x 5.5, 6.0 | 22.4, 6.0 | 11.1 | 10.6 | 8.4 | 17.5 |
| M12 | 18.0 x 12.0, 10.0 | 21.0 x 6.6, 8.0 | 26.88, 8.0 | 13.6 | 13.1 | 10.1 | 19.5 |

Clearance and close are ISO 273 medium and fine plus 0.1 mm. A button head's
counterbore is its head d + 1.0; a flat head's countersink is its head d +
0.4 at 90°. Tap holes thread the screw straight into PLA; they need at least
2 d of engagement (`min_engage`) and suit a few assemblies, not many.

M3 to M12 also have `thread`: a modelled ISO coarse thread (pitch 0.5, 0.7,
0.8, 1.0, 1.25, 1.5, 1.75 mm) printed into the part, which `clay_holes` cuts
with BOSL2 at the measured `$slop` (docs/PLUGINS.md 4.11). It needs 1.5 d of
engagement, takes many assemblies, and prints best from M5 up; below that a
tap hole or an insert is the better choice.

Heat-set inserts (CNC Kitchen / ruthex style, which Bambu's own parts use):

| item | thread | hole d | insert length | hole depth |
|---|---|---|---|---|
| `m2_insert` | M2 | 3.2 | 4.0 | 5.0 |
| `m2_5_insert` | M2.5 | 3.6 | 5.7 | 6.7 |
| `m3_insert` | M3 | 4.0 | 5.7 | 6.7 |
| `m4_insert` | M4 | 5.6 | 8.1 | 9.1 |
| `m5_insert` | M5 | 6.4 | 9.5 | 10.5 |

The insert needs at least 1.6 mm of wall around its hole and goes in from the
top of the print with a soldering iron at about 220 °C for PLA. Its `buy`
line says to check the hole size on the bag, since makers differ.

Bambu's own inserts (Maker's Supply round threaded brass inserts) are other
items, since their shape differs (the M3 one is 5 mm across, not 4.6):

| item | thread | OD x length (Bambu's spec sheet) | hole d | code |
|---|---|---|---|---|
| `m2_bambu_insert` | M2 | 4.0 x 4.0 | 3.4 | AB009 |
| `m2_5_bambu_insert` | M2.5 | 4.0 x 4.0 | 3.4 | AB011 |
| `m3_bambu_insert` | M3 | 5.0 x 4.0 | 4.4 | AB012 |
| `m4_bambu_insert` | M4 | 6.0 x 6.0 | 5.4 | AB016 |

Bambu publishes no hole size, so each hole is the OD minus 0.6 mm, as for
the ruthex inserts, and untested: the items say `hole_tested: false` and
the feature's note says to print a test coupon first. The M2 one's store
title says 3.5 mm across where the spec sheet says 4.0; the 6 mm long M2
one (AB010) isn't in the catalog.

Hex nuts (ISO 4032, across flats x height) and washers (ISO 7089, id / od x t):

| size | nut s x m | nut trap s x m (printed) | washer |
|---|---|---|---|
| M2 | 4.0 x 1.6 | 4.3 x 1.9 | 2.2 / 5 x 0.3 |
| M2.5 | 5.0 x 2.0 | 5.3 x 2.3 | 2.7 / 6 x 0.5 |
| M3 | 5.5 x 2.4 | 5.8 x 2.7 | 3.2 / 7 x 0.5 |
| M4 | 7.0 x 3.2 | 7.3 x 3.5 | 4.3 / 9 x 0.8 |
| M5 | 8.0 x 4.7 | 8.3 x 5.0 | 5.3 / 10 x 1.0 |
| M6 | 10.0 x 5.2 | 10.3 x 5.5 | 6.4 / 12 x 1.6 |
| M8 | 13.0 x 6.8 | 13.3 x 7.1 | 8.4 / 16 x 1.6 |
| M10 | 16.0 x 8.4 | 16.3 x 8.7 | 10.5 / 20 x 2.0 |
| M12 | 18.0 x 10.8 | 18.3 x 11.1 | 13.0 / 24 x 2.5 |

Wood screws (for mounting to wood: fences, walls, cleats), flat and pan head:

| item | major d | head d | pilot in PLA | clearance | lengths |
|---|---|---|---|---|---|
| `wood6_flat`, `wood6_pan` | 3.5 | 6.9 (82°) / 6.7 | 2.6 | 3.9 | 1/2 to 1-1/2 in |
| `wood8_flat`, `wood8_pan` | 4.2 | 8.2 (82°) / 8.0 | 3.2 | 4.6 | 5/8 to 2 in |

A wood screw into PLA needs at least 2.5 d of engagement. Into the user's
wood (a context object) it needs no hole in the context; the BOM says
"exterior" when the scene is outdoors (the agent sets it in the hardware
object's `name`).

Magnets (neodymium discs, N35, axially magnetized):

| item | d x t | pull, approx. | glue pocket | press pocket | captive pocket |
|---|---|---|---|---|---|
| `magnet_6x2` | 6 x 2 | 6 N | 6.2 x 2.2 | 6.05 x 2.1 | 6.3 x 2.2, 0.6 cover |
| `magnet_6x3` | 6 x 3 | 8 N | 6.2 x 3.2 | 6.05 x 3.1 | 6.3 x 3.2, 0.6 cover |
| `magnet_8x3` | 8 x 3 | 12 N | 8.2 x 3.2 | 8.05 x 3.1 | 8.3 x 3.2, 0.6 cover |
| `magnet_10x2` | 10 x 2 | 13 N | 10.2 x 2.2 | 10.05 x 2.1 | 10.3 x 2.2, 0.6 cover |
| `magnet_10x3` | 10 x 3 | 19 N | 10.2 x 3.2 | 10.05 x 3.1 | 10.3 x 3.2, 0.6 cover |
| `magnet_12x3` | 12 x 3 | 25 N | 12.2 x 3.2 | 12.05 x 3.1 | 12.3 x 3.2, 0.6 cover |

A captive magnet is sealed in by printing over it: the export adds a pause
at the layer above its pocket (4.3), and the guide tells the user which way
up each magnet goes. Two magnets that attract need opposite faces up; the
hardware object's `name` says which ("N up").

Bearings (od x id x width; housing press is od + 0.1, slip od + 0.25):
`bearing_608` 22 x 8 x 7, `bearing_625` 16 x 5 x 5, `bearing_623` 10 x 3 x 4,
`bearing_688` 16 x 8 x 5.

Pins: `dowel_3`, `dowel_4`, `dowel_5`, `dowel_6` (ISO 8734 hardened, press
hole d + 0.05, slip hole d + 0.25, lengths 8 to 40), and `filament_pin`, a
length of 1.75 mm filament cut as a hinge pin (press 1.8, free 2.0), which
costs nothing. A pin's features are `bore`s: both parts it joins carve the
same bore, each the half it holds.

Washers have one feature, `pocket` (od + 0.4, flush), for a seat; most
washers need none. Bearings' `press` and `slip` pockets are flush with the
bearing's seat face (depth 0), since a bearing sits on the pocket floor.

`spring_compression`: params `od`, `wire`, `free_length`, `coils` (active),
and `solid_length` = wire x (coils + 2) derived (closed ends); rate
`k = G d^4 / (8 D^3 n)` with G = 79 GPa, D = od - wire
(`Clay.Hardware.params/1` returns both as `solid_length` and `rate_n_mm`).
Pocket od + 0.6. Its generator is one polyhedron: the wire swept along the
helix.

### 2.2 Hardware in a scene

Hardware is a new role, `hardware`: a real, bought object that is never
printed, is shown in the model, carves the holes it needs in the parts it
passes through, and is counted in the BOM.

```json
{
  "id": "roof_l_screws",
  "name": "Roof screws, left",
  "role": "hardware",
  "source": {"type": "hardware", "item": "m3_shcs", "length": 12},
  "parent": "roof_l",
  "anchor": "screw_*",
  "transform": {"translate": [0, 0, 0], "rotate": [0, 0, 0]},
  "holes": {"roof_l": "counterbore", "main": "clearance"},
  "tolerance": 0,
  "color": "#cbd5e1",
  "visible": true
}
```

- `source`: `{"type": "hardware", "item": id, "length": mm, "params": {}}`.
  `length` is required for items with `lengths` and must be one of them;
  `params` only for parametric items (missing ones take their default).
- **The item's frame.** Every item sits in its own frame with **+Z pointing
  out of the hole, the way it came in**, and the origin where it seats:
  - screws and wood screws: the bearing face under the head (for flat heads,
    the top of the countersink, flush with the surface). The head is at
    z >= 0 (flat heads z <= 0), the shank runs down to the tip at z = -length.
    ISO lengths are measured that way, so a 12 mm screw's tip is at z = -12.
  - nuts: the face that bears on the part, nut body at z in [-m, 0].
  - inserts: the top face, flush with the part's surface; insert at z in [-L, 0].
  - washers: the face against the part, washer at z in [0, t].
  - magnets: the face toward the mating part, magnet at z in [-t, 0].
  - bearings: the face that seats on the pocket floor, centred on the bore, bearing at z in [0, w].
  - pins: the middle of the pin, which is usually the joint plane, pin at z in [-L/2, L/2].
  - springs: the seated end, spring at z in [0, free_length], compressed by the joint (3.1).
- **Copies.** `anchor` may end in `*`: the object then has one copy at every
  anchor of the parent whose name matches (`screw_*` matches `screw_1`,
  `screw_2`, ...), sorted naturally. A part publishes them with
  `clay_anchor` in a loop, which is fine since it only echoes:
  `for (i = [0 : len(pts) - 1]) clay_anchor(str("screw_", i + 1), pts[i]);`.
  The copies follow the part's sliders. A hardware object pinned to another
  hardware object gets one copy per copy of its parent (a washer under each
  screw head, a nut on each screw tip). Without a `*`, it is one copy.
- **World matrices.** Copy i of object o:
  `world_i(o, t) = world_i(parent, t) · A(anchor_i) · L(transform) · D(motion, t)`,
  where `world_i(parent)` is the parent's own world matrix unless the parent
  is a hardware object with copies. `Clay.Scene.instance_matrices/4` returns
  them (one for ordinary objects); `world_matrix/4` keeps returning the
  first. A glob that matches nothing gives one copy at the identity anchor,
  as a missing anchor does. `at` isn't allowed on hardware.
- `holes`: `{part_id: feature_name}` for each part this object passes
  through or sits in. Keys are objects with role `part`; values are names in
  the item's `features`. Empty is allowed (the hardware sits against a
  surface, or in a hand-modelled pocket); the fastener check then says if it
  runs into material.
- `tolerance`: mm added to every diameter this object carves (default 0,
  between -0.3 and 0.5). The measured fit's `hole` for the carved part's
  material (2.3) comes on top.
- `name` is free text; Clay's default is the item's title with the length.
- `motion` works as for any object (a spring plunger, a sliding pin).
- Validation (all at once, like other objects): the item exists; the length
  is a stock length ("M3 x 13 isn't a stock length: 12 or 16"); every `holes`
  key is a part, every value a feature of the item; `parent` is set (hardware
  always pins to what it is mounted in); a `*` anchor matches on the last
  render (a warning, as with other anchors, when it matches nothing).
- Removing a part drops it from every `holes` map; removing a hardware object
  drops it from every joint's `hardware` list (3.1).

`check_fit` (SCENES.md) leaves hardware out: screws sit in their holes on
purpose. The fastener check (2.4) and the mechanics check (3) cover it.

### 2.3 Carving holes: `clay_holes()`

The generated library gains:

```openscad
// Every hole that hardware passing through this part needs, in this part's frame.
// `id` limits it to one hardware object. Subtract it once, after the body:
//   difference() { body(); clay_holes(); }
module clay_holes(id = undef)

// Hardware object `id` (every copy) where it sits in this part's frame at t = 0.
// `%clay_hardware("roof_l_screws");` ghosts it while you model.
module clay_hardware(id)
```

Both echo `clay_uses = ["holes", id or "*"]` / `["hardware", id]` like the
other modules; finding no row, they echo `clay_missing_holes` /
`clay_missing_hardware`, which the render reports as a warning. Outside Clay
(the desktop app, `clay_self = ""`) they use the rows only when they all
belong to one part. Rows live in a fifth table:

```
_clay_holes = [[self, hardware_id, matrix16, shapes], ...]   one row per copy
```

`matrix16` places the copy's frame in `self`'s frame at t = 0. `shapes` is a
list of primitives in the item's frame, already including the item's
allowances, the object's `tolerance`, the measured fit's `hole` for the
part's `print.material` on the default printer (`Clay.Settings`,
docs/PLUGINS.md 4.11; 0 until measured, and then the rows are exactly as
before) and a teardrop flag:

```
["cyl",  d, z0, z1, tear]          cylinder along Z
["cone", d0, d1, z0, z1, tear]     d0 at z0, d1 at z1
["hex",  s, z0, z1]                hexagonal prism, s across flats, a flat facing +X
["hexslot", s, z0, z1, len]        that hex swept len mm along +X (side-loaded nut)
["thread", d, pitch, z0, z1, tear, slop]   an ISO internal thread of nominal d from z0 to z1
```

`tear` is null, or the angle in degrees (in the item's XY plane) of "up" in
the part's print orientation (`print.rotate`, 4.1; a part without it prints
as modelled, so up is its +Z). A cylinder or cone whose
axis lies within 60° of horizontal when printed is cut as a teardrop: the
circle plus a 45° point toward that angle, one polygon extruded once, so the
hole prints without a sagging roof.

How each feature type becomes shapes (z in the item's frame; `L` the length,
`top` = +50, `deep` = -50 below the tip; a part only loses material it has,
so a shape that runs past it is harmless):

| type | params | shapes |
|---|---|---|
| `through` | `d` | cyl d from `deep` to `top`. Used by both the entry part and any part in between. |
| `counterbore` | `d`, `head_d` | cyl d from `deep` to 0, cyl head_d from 0 to `top`. Anchor the screw on the counterbore's floor. |
| `countersink` | `d`, `head_d`, `angle` | cyl d from `deep` to 0, cone from d at -(head_d - d)/2/tan(angle/2) to head_d at 0, cyl head_d from 0 to `top` |
| `blind` | `d`, `extra` | cyl d from -L - extra to `top`: tap and pilot holes in the gripping part |
| `insert` | `d`, `depth` | cyl d from -depth to `top` (insert frame; the iron comes in from above) |
| `trap` | `s`, `h` | hex s from -h to 0 plus hex s from `deep` to -h: a nut pocket open on the far side, the nut bearing on its roof |
| `slot` | `s`, `h` | hexslot s from -h to 0, len 50: a nut pushed in from the side (+X of the nut frame) |
| `pocket` | `d`, `depth` | cyl d from -depth to `top`: magnets, bearings, half a dowel, a spring seat |
| `captive` | `d`, `depth` | cyl d from -depth to 0, closed above: a magnet sealed in by the layers printed over it |
| `bore` | `d`, `extra` | cyl d from -L/2 - extra to L/2 + extra: a pin's hole, the same in both parts it joins |
| `thread` | `d`, `pitch`, `extra` | thread d from -L - extra to 0, bevelled at 0, then cyl d + 4 slop from 0 to `top`: a printed thread in the gripping part. `slop` is the measured fit's for the part's material. `clay_holes` cuts it with BOSL2's `threaded_rod(internal = true)`, which widens it by 4 slop, as a teardrop when it lies down. `.clay/clay.scad` includes BOSL2 only while the scene has a `thread` hole (it costs every part about 0.14 s to load). |

The holes are a handful of cylinders per copy, the "few holes" case the
OpenSCAD rules allow. A part with more than about 40 copies should say so in
a comment; the render isn't the bottleneck there.

`Clay.Hardware.hole_rows(scene, anchors, part_id, drawn \\ [])` builds the
rows, when the part calls `clay_holes` or `clay_hardware`. Hardware in
`drawn` (what the part draws with `clay_hardware`) that doesn't name the part
in its `holes` gets rows with no shapes, so it can still be drawn. The render
passes them as `-D _clay_holes=...` with the part's other rows, so the
part's cache key covers them, and `clay.scad` on disk holds every row. A
part's rows depend only on anchors (known after the anchors pass), never on
another object's STL, so holes add no render waves (`clay_hardware` does
wait for the hardware's STL, as `clay_object` does).

### 2.4 The fastener check

`Clay.Hardware.check(project)` measures every copy of every hardware object
against the rendered parts, along its own axis, and returns
`{:ok, %{"fasteners" => [...], "issues" => [...]}}`. It renders first (from
cache when nothing changed), so it never measures stale STLs. `check(project, objects: [ids])` keeps only those
hardware objects' fasteners and issues (what `add_hardware` reports); every
object is still measured, so screws find their nuts. Spec and result are
kept in `.clay/out/fasteners/`. It runs inside `check_assembly` (3.5). The
geometry runs in Python (about 1 s for the birdhouse's 19 copies):

```
clay-py fasteners --spec S.json --out-dir DIR
  S.json: {"parts": [{"id", "role": "part" | "context", "stl", "matrix": [16], "print_up": [x,y,z] | null}],
           "hardware": [{"id", "item": {catalog item}, "length", "params", "stl",
                         "copies": [[16], ...], "holes": {"part": "feature"},
                         "shapes": {"part": [shapes]}, "parent", "joint": "id" | null}]}
  -> done {"fasteners": [{"id", "copy", "axis": [x,y,z], "at": [x,y,z],
                          "parts": [{"id", "feature", "material_mm": [[z0, z1], ...],
                                     "min_wall_mm", "engage_mm"}],
                          "pair": "hardware id" | null}],
           "issues": [issue, ...]}
```

Parts are the printed parts (test prints left out) and the context: a wood
screw grips the user's wood, so context counts as its thread, and context is
never checked for interference. Each part entry also carries
`interference_mm3`; each issue carries `copies`, the copy numbers it is
about.

For each copy, along its axis (world), it samples the parts' material: where
each part is solid along the axis (8 rays on a ring just outside the hole,
solid where 6 of them are, ends snapped to the faces the rays cross), the
thinnest wall around each hole (rays out of the axis at 12 angles, at 1 mm
steps; each angle's wall is its median over the heights, so a ray grazing a
sloped face isn't a thin wall but a hole too near an edge is), and the
interference of the item's core geometry (threads modelled at the core
diameter, shrunk by 0.1 mm) with each part. A screw pairs with the nearest
nut or insert whose axis is within 10° and 3 mm of its own. Issues are one per
hardware object, part and code. A copy that touches nothing is `floating` and
gets no other screw checks. Issue codes:

| code | severity | when |
|---|---|---|
| `hole_missing` | error | the item runs into a part's material: no hole there, too small, or `clay_holes()` isn't called (more than 0.3 mm³ per copy) |
| `no_thread` | error | a screw passes only clearance holes and nothing grips it: no tap, pilot or thread feature, and no nut or insert on its axis |
| `short_engagement` | error | thread engagement under `min_engage` (tap 2 d, pilot 2.5 d, thread 1.5 d), or under 80 % of an insert's length, or less than the nut's height plus one pitch |
| `bottoms_out` | error | a screw's tip passes the end of its insert's hole and the screw has no hole of its own in that part (a `relief`), so it jams before it clamps |
| `protrudes` | warning | the tip comes out of the far side of the last part (says by how much, and the stock length that fits). Past a nut, 3 pitches plus 1.5 mm is allowed; inside its insert's hole it never protrudes. |
| `thin_wall` | warning | less than 1.6 mm of wall around an insert, or 1.2 mm around any other hole |
| `misaligned` | error | a screw and the nut or insert meant for it (the nearest on the same axis) are more than 0.3 mm or 2° apart |
| `floating` | warning | a copy touches no part at all |
| `stock_length` | warning | beside a `short_engagement`, `protrudes` or `bottoms_out` that a stock length fixes: the length that would fit isn't the one chosen (suggests one) |

### 2.5 BOM

`Clay.Hardware.bom(project)` returns `{:ok, lines}`; identical items and
lengths across objects are one line:

```json
[{"item": "m3_shcs", "kind": "screw", "length": 12, "count": 8,
  "title": "M3 x 12 mm socket head cap screw",
  "buy": "M3 x 12 mm socket head cap screw, ISO 4762 / DIN 912, A2 stainless",
  "tool": "2.5 mm hex key", "objects": ["roof_l_screws", "roof_r_screws"],
  "outdoor": false, "sources": [source, ..., {"vendor": "amazon", "url": "https://www.amazon.com/s?k=...", "pack": null, "fit": "search"}],
  "buy_from": {"vendor": "bambu", "code": "AA038", "pack": 20, ...}, "packs": 1,
  "note": "Bambu AA038 is carbon steel, not A2 stainless."},
 {"item": "glue", "kind": "consumable", "count": 1, "title": "Medium superglue (cyanoacrylate)",
  "buy": "Medium-viscosity cyanoacrylate glue", "tool": null, "objects": ["detent_root", "truss_glue"],
  "outdoor": false, "sources": [amazon search], "buy_from": {amazon search}, "packs": null, "note": null}]
```

Where to buy each line is `Clay.Hardware.Sources.pick/5`: `sources` is the
catalog's for the item or its stock length (2.1) plus an Amazon search
built from `buy` (parentheses dropped, commas and " / " turned to spaces).
`buy_from` is, in order:

1. the Bambu part, when there is one, it was in stock, and the design
   doesn't go outdoors with a carbon steel part;
2. else the McMaster-Carr part, when there is one;
3. else the Amazon search.

`packs` is `ceil(count / pack)` for `buy_from` (nil without a pack size).
`note` says why Bambu's wasn't picked ("Bambu AA188 is carbon steel, which
rusts, and this design goes outdoors: buy stainless.", "Bambu CA009 was out
of stock on 2026-10-03.") or, when it was, how it differs ("Bambu AA038 is
carbon steel, not A2 stainless."). Clay never swaps a stainless part for a
carbon steel one without saying so. A design goes outdoors (`outdoor`, on
every line) when any hardware object's `name` says "exterior" or "outdoor"
(`Clay.Hardware.Bom.outdoor?/1`), the same words that make a wood screw an
exterior one.

Joints of type `glue` add the consumable line (`objects` lists the joints).
Lines come in kind order (screws, wood screws, nuts, washers, inserts,
magnets, bearings, pins, springs, then glue). A wood screw whose object's
`name` says "exterior" or "outdoor" buys as an exterior wood screw, on its
own line. Copies are counted at the last render's anchors.
`Clay.Hardware.bom_text(lines, title \\ nil)` is the plain text the agent
and the 3MF's description use ("Hardware to buy:" without a title, "No
hardware to buy." without lines). Under each line, `Buy:` is
`Clay.Hardware.Sources.buy_text/1` and `Note:` the line's note:

```
Hardware to buy for birdhouse:
- 8 × M3 x 12 mm socket head cap screw, ISO 4762 / DIN 912, A2 stainless (roof_l_screws, roof_r_screws)
  Buy: Amazon search: https://www.amazon.com/s?k=M3+x+12+mm+socket+head+cap+screw+ISO+4762+DIN+912+A2+stainless
  Note: Bambu AA038 is carbon steel, which rusts, and this design goes outdoors: buy stainless.
- 8 × M3 heat-set insert, 5.7 mm long, for a 4.0 mm hole (check the bag) (roof_l_inserts, roof_r_inserts)
  Buy: McMaster-Carr 94459A140: https://www.mcmaster.com/94459A140/
- 3 × #8 x 1-1/4 in flat head exterior wood screw (mount_screws)
  Buy: Amazon search: https://www.amazon.com/s?k=%238+x+1-1%2F4+in+flat+head+exterior+wood+screw
- 1 × Medium superglue (cyanoacrylate) (detent_root, truss_glue)
  Buy: Amazon search: https://www.amazon.com/s?k=Medium-viscosity+cyanoacrylate+glue
Tools: 2.5 mm hex key, #2 Phillips screwdriver, soldering iron with an insert tip.
```

Indoors the same screws read `Buy: Bambu AA038, 1 pack of 20, $1.18:
https://us.store.bambulab.com/products/m3-socket-head-cap-machine-screws-shcs-1?id=...`
with the note that they are carbon steel. The export writes the BOM as
Markdown, JSON and PDF (4.4); the guide's "What you need" lists the buy link
and packs under each line (5.3).

### 2.6 In the viewer and in looks

- The manifest row of a hardware object adds `"hardware": {"item", "length",
  "count", "label": "8 × M3 x 12 SHCS"}` and, when it has more than one copy,
  `"instances": [[16], ...]`: each copy's matrix relative to the row's
  `matrix` (the first copy's world matrix), so motion frames move them all.
- The viewer draws each copy, in the row's colour with a metal look
  (metalness 0.8, roughness 0.35), and names the object once as
  "`name` · `label`". Explode pulls hardware out of its holes along its own
  +Z, by 2 x factor x (length + 10 mm): its length plus 10 mm at the default
  50 %, on top of its parent's offset, instead of away from the scene's
  middle. Hardware can't be dragged with Move.
- `look` draws every copy, as one mesh per hardware object holding all its
  copies (`Clay.Hardware.Copies`, cached beside the object's STL), so the
  legend names it once; its explode matches the viewer's.
- Role colour default `#cbd5e1`; the catalog's `color` wins (brass inserts
  `#c8a24a`, magnets `#6b7280`).

### 2.7 MCP tools (`Clay.MCP.Tools.Hardware`, lib/clay/mcp/tools/hardware.ex)

`hardware_catalog`
: `{kind?: string, size?: string}`. Text: the matching items, one per line,
  with stock lengths, features (name, type, diameter) and default holes,
  then the practice rules (2.8). With no filter, every item, grouped by kind.

`add_hardware`
: `{id, item, length?, params?, parent, anchor?, transform?, holes?, tolerance?, name?, render?: true}`.
  Adds a hardware object (same checks as `add_object`). `holes` defaults to
  the item's `default_holes`: an item with one default feature (an insert,
  a magnet) carves it in `parent`; a pair needs `parent` to be in a joint
  with exactly one other part, and goes first in `parent`, last in that
  part; otherwise `holes` is required. Then renders, runs the fastener check
  for this object, and returns:
  ```
  Added roof_l_screws: 4 × M3 x 12 mm socket head cap screw at roof_l@screw_*.
  Holes: roof_l counterbore 6.5 / 3.5, main clearance 3.5.
  Fasteners: 4 copies; ! no_thread: nothing grips them in main (add m3_insert copies under them, or make main's feature tap).
  ```
  plus a look close up on the copies, everything else ghosted. With
  `render: false` it only adds the object ("not checked").

`bom`
: `{}`. The `bom_text` (with the `Buy:` and `Note:` lines), and the same
  lines as JSON after a blank line, without `sources` (the export's
  `bom.json` has them).

`update_object` and `remove_object` work on hardware objects as on any other
(`holes`, `tolerance` and `source.length` included).

### 2.8 Practice the catalog teaches (printed by `hardware_catalog`)

1. Fewer parts and fasteners is better (Boothroyd's DFA): a piece earns its
   own part only when it moves, is a different material, must come apart for
   service, or can't print as one.
2. Use printed features (snap fits, dovetails, pins, hooks) for light loads
   and few assemblies; use hardware for real loads, outdoor use, or parts
   that come apart often.
3. Threading into plastic: tap into PLA for a few assemblies; heat-set
   inserts when it comes apart often or carries load; a nut trap when the far
   side is reachable.
4. Engagement: at least 2 d into a tap hole, 2.5 d for a wood screw into
   PLA, the insert's full length, or a nut plus one pitch past it.
5. Walls: at least 1.6 mm (four perimeters) around an insert, 1.2 mm around
   other holes. A boss around an insert is at least twice the insert's
   diameter.
6. Holes print round when vertical. Horizontal holes get teardrops (Clay does
   this from `print.rotate`), or are drilled out after printing. Inserts and
   captive magnets go in from the top of the print.
7. Layers are weakest in Z. Never let a screw's clamp pull layers apart; lay
   flexing beams flat, so the layers run along the beam.
8. Printed fits per side: sliding 0.2 to 0.3 mm, free running 0.4, press
   0.05 to 0.1; snap catches 0.1 to 0.2 beyond the undercut.
9. Exact constraint: hold each part in all six directions, each once. Three
   points on a plane, two on a line, one on a point; two press fits fighting
   each other bind or crack.
10. A slide is guided along at least 1.5 times its width, or it jams like a
    sticky drawer.
11. Every moving part: how it moves, what stops it at both ends, and what
    holds it still when nobody is moving it.
12. Assemble in one direction if you can, top down, with room for the tool.

## 3. Joints and the mechanics check

Compliant joints (snaps, snap pins and other connectors, clips, ring snaps,
detents, grip fins, living hinges, printed springs) are specified in
docs/COMPLIANCE.md: what Clay measures from the meshes, how the sequence
steps through a catch, and the checks per kind. This section gives the joint
format and the check's shape; the `flex` details live there.

### 3.1 Joints in `scene.json`

The scene gains a top-level list; it is written only when it isn't empty:

```json
{"version": 1, "objects": [...], "joints": [
  {"id": "roof_l_fix", "type": "screw", "a": "roof_l", "b": "main",
   "hardware": ["roof_l_screws", "roof_l_inserts"],
   "purpose": "Four screws into inserts hold the left roof on the frame's bearing band."},
  {"id": "tray_slide", "type": "slide", "a": "tray", "b": "main",
   "removable": true, "retained_by": "tray_click",
   "purpose": "The tray slides out the front for refilling and cleaning."},
  {"id": "tray_click", "type": "detent", "a": "tray", "b": "detent",
   "flex": {"body": "detent", "cycles": 1000},
   "purpose": "A sprung bump clicks into the tray floor so a squirrel can't drag the tray out."},
  {"id": "detent_root", "type": "glue", "a": "detent", "b": "main",
   "purpose": "The spring's root is glued into its pocket in the back floor beam, with the tray home."}
]}
```

`a` is the piece that moves or is put on; `b` is what it goes on (a part, or
context such as a fence or wall). Every joint needs a `purpose`: one plain
sentence of what it does and how. That sentence is what the guide shows, and
writing it is how the agent states its plan for the piece.

A part is **held** when it is the `a` of some joint, or either side of a
fixed joint (`glue`, `screw`, `press`, `snap`, `magnet`, `thread`). Being the `b` of a
slide or a detent only says what moves against the part, not how the part
itself is held: the birdhouse's detent was the `b` of `tray_click` and still
held by nothing. A part that isn't held (and isn't ground) is `unjoined`.
Two parts that share solid at rest with no joint between them are
`overlaps`: one runs into the other.

| type | holds | free motion it intends | needs | the check verifies |
|---|---|---|---|---|
| `glue` | everything | none | | at least 20 mm² of a's surface within 0.5 mm of b (a glue gap, not a void) |
| `screw` | everything | none | `hardware`: screws, plus any nuts or inserts | the fastener check has no error for those objects, and they pass through both a and b |
| `press` | everything | none | optional `hardware` (dowels, bearings, pressed magnets); optional `axis`, the press direction | play of 0.1 mm or less in every direction but the press direction (the `axis`, else the direction with the most play). When either part's material has a measured fit, the limit is that fit's `press` plus 0.05 mm (the looser part's). With `flex`, springs all round (a lid's grip fins or side springs) are tight in a direction when a move that way grows the overlap ahead of the group's middle: the net overlap can't show it, since the springs behind ease as much. |
| `snap` | everything until released | none | `flex` | its catches measured and within limits (docs/COMPLIANCE.md 4 and 6); with the joint taken away, every straight move of a off b runs into something (the modelled catch, counted from 0.02 mm³ of overlap), so a snap whose catch isn't there or doesn't engage fails |
| `magnet` | pull up to the magnets' force | none | `hardware`: the magnets (one side may be steel, named in `purpose`) | the magnets come within 1 mm of what they pull on, and without the joint a comes off b in one direction at most (the pull): sideways the geometry holds it |
| `rests` | gravity, downward | lifting off: any move, turns included, in which no point of a goes down, or a turn that raises a's centre of mass | | nothing else is free; reported as `gravity_only`, a warning the user must accept |
| `slide` | geometry, across the axis | translation along `axis` within `travel` | | no collision along the way; held across the axis at mid travel (and at the end unless removable); guided; retained at rest |
| `hinge` | geometry, all but the axis | rotation about `axis` through `origin` within `travel` | `axis`, `origin` | as for slide, with rotation |
| `detent` | holds a slide or hinge at rest, by a spring | (it is what clicks) | `flex` | its catches measured along the moving joint and within limits |
| `spring` | pushes a along `axis` | translation along `axis` | `hardware` (a `spring_compression`) or `flex` (a printed spring), not both | a catalog spring: compressed within its solid length at rest and at the end of travel; a printed one: docs/COMPLIANCE.md 6.3 |
| `flexure` | nothing (a feature inside a) | none in the check | `flex` with kind `living_hinge`, `spring` or `bistable`; a living hinge also `axis`, `origin` and `travel` (degrees); `b` optional | measured and strain-checked only (docs/COMPLIANCE.md 4.4, 4.5) |
| `thread` | everything | unscrewing: a turn about `axis` through `origin` while a backs out `pitch` mm a turn | `axis` (the way a screws on), `origin`, `pitch` (mm a turn, negative for left-hand), `travel` `[0, degrees]` it turns to come off | with the joint taken away, every straight move of a off b runs into the threads (as for a snap); a gets a motion path that unscrews it, and the sequence takes it off along that helix without growing the overlap, so a thread of the wrong hand, or one that binds, is `no_sequence` |

Fields:

| field | joint types | meaning |
|---|---|---|
| `id`, `type`, `a`, `b`, `purpose` | all | required. `a` and `b` are objects; `b` may be context, `a` may not. |
| `hardware` | screw, magnet; optional for press, hinge, spring | hardware object ids |
| `axis` | slide, hinge, spring, press, snap, detent, flexure, thread | unit-ish vector in **a's own frame** (the frame its motion path uses). A slide or spring without `axis` takes the direction of a's first motion keyframe. On a snap or detent it is the way a goes on b, optional (Clay finds it, docs/COMPLIANCE.md 4.1); on a flexure the hinge line. |
| `origin` | hinge, flexure, spring, thread | a point on the axis (on a spring: on the printed spring), a's own frame |
| `pitch` | thread | mm the thread climbs a turn; negative for a left-hand thread. |
| `travel` | slide, hinge, spring, flexure, thread | `[min, max]` mm or degrees from rest (a thread: the degrees it turns before it comes off, required). Default: from a's motion path (the last keyframe's distance along the axis, or its turn about a hinge's axis), else `[0, 0]`. |
| `removable` | slide, hinge, rests | true when a comes off past the end of travel. Default false; true for rests. |
| `retained_by` | slide, hinge | what keeps a at rest: a joint id (a detent, snap or magnet joint on a), `"gravity"`, `"friction"`, or `"none"`. Missing means `"none"`. Add the retaining joint first, then name it. |
| `flex` | snap, detent, press, spring, flexure | what bends, below |

A field a type doesn't take is an error, as are unknown fields, so a typo
never passes silently.

`flex` says which object bends, what kind of feature it is and how often it
flexes; Clay measures the sizes from the meshes (docs/COMPLIANCE.md 3.1):

| field | meaning |
|---|---|
| `body` | the object that bends: a or b, or a part fixed to one of them by a glue, screw or press joint. A snap pin or clip is the body of each of its joints (connectors, docs/COMPLIANCE.md 3.2). |
| `kind` | snap: `cantilever` (default), `annular`, `clip`, `torsion`; detent: `cantilever` (default), `annular`, `torsion`; press: `fins`, `crush_ribs`; spring: `spring`; flexure: `living_hinge`, `spring`, `bistable`. Required for press, spring and flexure. |
| `repeat` | true when it comes apart and goes back. Default true for detent, flexure and spring, false otherwise. |
| `cycles` | how many flexes it must survive, for what cycles (detents, ratchets, hinges, springs) |
| `material` | material key; when given it must be the body's `print.material` (else `pla`), the material the export prints it in, so a beam can't pass the check in PETG and print in PLA |
| `length`, `thickness`, `width`, `deflection`, `axis`, `bend`, `lead_angle`, `return_angle` | hints, all optional: what the agent meant, compared with the measurement (`flex_mismatch`). `axis` (root to tip, the body's frame) is also tried as the insertion axis. |

Validation (`Clay.Scene.Joint.errors/2`, every problem at once, each
prefixed with the joint's id): unique joint ids; known type; known fields,
and only the fields the type takes; `a` and `b` exist and differ; `a` isn't
context; hardware ids are hardware objects; a type's required fields are
present (a slide or spring needs `axis` or a motion path on `a`); vectors
are three numbers (`axis` and the flex directions not all zero); `travel` is
`[min, max]` with min <= max; `retained_by` names a joint whose `a` is this
joint's `a`, or one of the words; the flex kind fits the joint type; the flex
hints, when given, are positive sizes, angles between 0 and 180 and its
material a catalog key, the same one its body prints in; `cycles` is a whole
number; a spring has hardware or flex, not both; and the flex body is a or b
or fixed to one by glue, a screw or a press fit. A snap between two parts
whose flex body is a third is refused with the connector rule
(docs/COMPLIANCE.md 3.2: one snap joint per part the connector clicks into).
`Clay.Scene.Joint.resolve/2` fills the defaults above; of `flex`, only `kind`
and `repeat` (the sizes and angles are measured, never filled in). Removing an object
drops the joints that name it as `a` or `b`, and those joints from any
`retained_by`; removing a joint with the `joint` tool also drops it from any
`retained_by`.

### 3.2 What "held" means

The check builds **groups**: objects that can't move relative to each other.
`glue`, `screw`, `press`, `snap` and `magnet` joints join their two objects
and the joint's hardware into one group, except a snap or magnet that a slide
or hinge names in `retained_by`: like a detent, it only holds that piece at
rest, so the slide is still swept and probed (otherwise a tray latched by a
snap would join the frame, and its slide would never be checked); so does hardware with a gripping
feature (tap, pilot, insert, trap, slot, press, glue or captive pocket) with
the part it grips, and hardware pinned to other hardware with its parent. A
screw joint is trusted only if its fasteners pass (2.4); a press, glue, snap
or magnet joint only if the geometry agrees (3.1's table). A joint that fails
verification doesn't join anything, and the failure is its own issue
(`joint_unverified`).

**Ground** is every context object. Without context, ground is the first root
part of the scene (usually the main body). The group containing ground is
fixed.

A group **carries** the groups that ride on it: every joint but a retainer
(a detent, or a snap or magnet named in `retained_by`) points from `a`
(what is put on) to `b` (what it goes on), and when a group moves, the
groups whose joints lead to it move along (the tray rides on the frame; a
detent only holds the tray in place, so the tray doesn't ride on the
spring).

Snaps join groups here, for the freedom probes; the sequence (3.4) never
moves snapped pieces as one step.

Every other group is probed for freedom, in several **states**:

- `rest`: everything at t = 0.
- For each `slide`, `hinge` and `spring` joint: `<joint> mid` (a at half its
  travel) and `<joint> end` (a at the end of its travel), with what it
  carries, others at rest.
- For each removable joint: `<a> removed` (a and what it carries taken away).

Only the groups a state changes are probed again in it (they are within
6 mm of something that moved or was removed).

In each state, for each group G (other than ground), together with what it
carries:

1. **Contacts.** Surface samples of G (one per mm²) within 0.5 mm of another
   group, clustered into patches (points under 10 mm apart share one).
   Pivots: G's centroid, each patch's centroid, and each patch's two ends
   along G's long axis (a piece held at one end turns about the edge that
   holds it), at most 8; plus each hinge's own axis.
2. **Probe moves.** Translations along ±X, ±Y, ±Z and along every axis of
   G's joints; rotations about the same axes through each pivot. Each move
   grows in steps that move G's farthest point 0.25 mm, up to 5 mm (a
   rotation goes on to at least 3°, so the play of an ordinary fit on a long
   part isn't mistaken for freedom). It doubles its step until blocked, then
   bisects back to the first blocked step.
3. **Blocked or free.** A step is blocked when G's interference with some
   other group grows by more than 0.5 mm³ over its interference at the start
   (so press fits, thread cores and modelling overlaps that are there on
   purpose don't count, and one neighbour giving way doesn't hide another
   pushing back). A move that gets all the way unblocked is **free**. A
   blocked move's last clear step is its **play**, measured at G's farthest
   point. The body it ran into is recorded.
4. **Joint allowances.** The free moves G's joints intend are allowed: a
   slide's axis within its travel (and past the end when removable), a
   hinge's rotation (about its axis, or a parallel line within 5 mm of it,
   such as a knuckle's bearing surface), a spring's axis, and for `rests`
   any move gravity undoes: one in which no point of G goes down, or a turn
   that raises G's centre of mass (a gridfinity tile rocking on a puzzle
   seam, its tab dipping as its far end lifts, falls back flat).
5. **Report.** Any other free move is `free` (or `falls_out` at a moving
   joint's mid and end); free moves only `rests` allows are one
   `gravity_only`; and in a group with no intended motion and nothing free,
   play over 0.5 mm is `loose` (an error over 2 mm). A group's `free` issue
   names one state: rest when it is free at rest, else the state with the
   fewest free moves, so the message reads like the real failure ("with tray
   removed, nothing holds it down").

A piece held at one end shows up as a free or loose rotation about the pivot
at the end that holds it. The birdhouse's detent, with the tray out, lifts
out of its pocket and tips about its root, its far end dropping through the
floor grid. With the tray home, its bump sits in the tray's socket, which
lets the tip move about 1 mm before it stops it.

### 3.3 Moving joints, flex and stability

**Sweeps.** Each slide, hinge and spring is swept over its travel (both ways
when `travel` spans rest), with what it carries, in steps that move its
farthest point 0.5 mm, against every other group, with the same baseline
rule:

- interference beyond the baseline is `binds`, except overlap pieces that
  are measured catches of a compliant joint between the two groups
  (`mechanics_catch.passable`, docs/COMPLIANCE.md 4.1): the click, recorded
  with the deepest bend met;
- a group no joint holds (it is `unjoined`) isn't an obstacle, unless it
  is the flex body that clicks against the moving group: it has no defined
  place, and the issue already names it;
- at `mid`, and at `end` unless the joint is removable, a free move other
  than along the joint is `falls_out` (the tray tips off its rails half way
  out); free along the joint past `end` is `falls_out` too, worded as a
  missing end stop;
- the guided length along the axis under 1.5 times the distance between
  the side guides is `jams`, at rest and mid travel, and at the end unless
  removable. For a slide that runs level the side guides are the contacts
  with b's group facing sideways, and the distance is the closest pair facing
  opposite ways, so a centre rib in a slot that fits it counts as guides a
  few mm apart; the length is how far along the axis those side contacts
  reach. Otherwise every contact counts, and
  the distance is their extent across;
- at rest, a slide or hinge with `retained_by` missing or `"none"` is
  `unretained`: it moves on its own when the assembly tilts. So is one whose
  named retainer doesn't stop its outward move at rest (the catch doesn't
  engage), one held by `"gravity"` that moves out sideways, and one held by
  `"friction"`: the probes can't measure friction and a printed sliding fit
  has little, so the user decides. A slide or hinge held by gravity whose
  outward move lifts it (for a hinge, lifts its centre of mass) is
  `gravity_only`.

**Flex.** Every compliant joint is measured from the meshes and checked
against its material, by kind, as docs/COMPLIANCE.md 4 and 6 specify
(`mechanics_catch.engage` for the catches, `mechanics_measure` for beams,
rings, webs and springs, `mechanics_flex.flex_checks` for strain, forces and
the codes). A flex body alone in its group (its root fixed to nothing) is
`flex_unrooted` (error), unless it is ground or the `a` of a joint other than
a detent.

**Springs.** Each copy of the joint's `spring_compression` is measured from
its seat along its +Z to a's surface, at rest and at the end of travel; a
spring squeezed below its solid length is `spring_solid`. Rate and force at
both ends are reported.

**Stability.** When ground is a part (no context), the assembly's centre of
mass (catalog density times part volume, plus catalog masses) must project
inside the convex hull of where it stands (its lowest 0.5 mm), or it is
`tips_over`.

### 3.4 Assembly sequence

The check then takes the assembly apart, and the guide reverses it
(`mechanics_sequence.py`; compliant joints as docs/COMPLIANCE.md 5):

1. Bodies are parts and hardware objects (all copies of one object move
   together, each along its own +Z; a pin, which has no head, may also go
   along its own -Z, so a pin in a bore open at one end only comes out of
   that end). Ground (and context) stays. Flexures join and move nothing.
2. Before the sequence, every snap, detent and press joint with `flex` is
   swept on its own (`mechanics_catch.engage`): its insertion axis, and every
   catch with where it is, its bend, and its entry and return angles.
3. Repeat until only ground is left: find a unit that can be removed. A body
   with something still riding on it waits (a goes on b, so b can't come out
   while a is there; hardware comes out before either of the pieces it
   fastens, except the piece it is fixed in, and a magnet joint's magnets
   hold nothing back: they only face each other across the gap). Units:
   - **a part with its seated connectors**, tried first: a part (not
     ground) with snap pins or clips seated in it (each the `a` and flex body
     of a compliant joint to the part) comes off with them, when nothing else
     rides on them and a sub-plan takes each connector out of the part on its
     own (the part as its ground). The sub-plan's steps come out as **bench
     steps** just before the part's step: they happen in the hand.
   - **a body**, with the riders glued, screwed, pressed (without flex) or
     magnet-fixed in it (a lid with glued magnets still goes on its hinge).
   - **last resort**: a group that only glue, screw, press or magnet joints
     join, as one unit. Snapped pieces are never lumped: a lumped step is
     one whose order nobody checked.
   Among the bodies, try first what comes off for service (the `a` of a
   removable joint), then what touched the body just removed, then hardware,
   then the fewest contacts, then scene order (on the bench, connectors go in
   in scene order). That keeps each part's hardware right after it in the
   assembly order. Directions tried, in order: back along the way each of
   its compliant joints goes on (the measured insertion axis), its slide and
   spring axes, its motion path, straight off what it touches (the mean of
   its contact normals snapped to a world axis within 25°, the exact mean,
   then the direction nearly all its contacts face, which finds a plug glued
   into a slanted cut), then +Z and the other world axes. A move succeeds
   when it carries the unit clear of the remaining bodies' boxes plus 5 mm,
   in 0.5 mm steps (checked coarse to fine), with no interference beyond the
   baseline, except the allowed ones: hardware against parts it grips, and
   overlap pieces that are measured catches of a compliant joint between the
   two bodies (or a body fixed to one), within 30° of that joint's axis,
   needing no more bend than measured plus 0.1 mm, on a joint whose entry
   faces are ramps (`mechanics_catch.passable`). Every compliant joint
   between a pair counts, so a connector passes both its seat and the part
   on it.
4. A body that can't come out straight gets two-leg moves: out of its pocket
   first (+Z, or straight off what it touches, 3, 8 or 15 mm), then along a
   world axis (the birdhouse's detent: up 8 mm, then out the front). The
   body next to the one just removed tries these before the search moves
   on.
5. If nothing comes out, the issue is `no_sequence`: "roof_r can't come out:
   roof_l is in the way going up; main is in the way going left...", one
   sentence per remaining body, the directions tried in words and grouped by
   what blocks them (the user reads it on the phone, where raw vectors mean
   nothing), and the sequence has no steps. A catch the rules let
   pass is never "in the way"; a catch that blocks says why in its own
   sentence: "lid can't come out of box: its catch's entry face is a wall
   (84°), so it can't be pushed on", "snap_pin_1 can't come out of
   ball_left: its catch needs 0.90 mm of bend here, and it bends 0.25 mm
   going on along pin1_in_bottom", or "The catch between pin_1 and plate_b
   has no joint: add a snap joint between them with flex body pin_1."
6. **Tool access.** When a screw comes out, a cylinder of the tool's `d` and
   `length` along each copy's +Z from the top of its head must clear every
   body still there, or it is `no_tool_access`.

Steps come out in assembly order, each with the direction the unit moves
**into place** (the opposite of how it came out), how far away it starts,
its joints (those it makes with what is already there), the catches it
pushes past and the push it takes (`force_n`, the sum of its joints'
`push_n`; over 40 N is `stiff` when the sum is what crosses it).

### 3.5 Running it: `clay-py mechanics` and `Clay.Mechanics`

`Clay.Mechanics.check(project, opts)` renders, runs `Clay.Hardware.check/1`,
builds the spec (`Clay.Mechanics.Spec`), runs `clay-py mechanics`, draws a
picture for each issue (up to 6, three at a time), writes
`.clay/out/mechanics/report.json`, broadcasts `{:mechanics, report}` on the
project topic, and returns `{:ok, report}`. When the last report's
`input_hash` matches, it returns that report with `"cached": true` instead
of running. `opts`: `sequence: true`, `objects: [ids]` (only probe the
groups holding these ids; sweeps, flex and the sequence still cover
everything), `force: true` (run even when current).

`Clay.Mechanics.applies?(scene)`: true when the scene has two or more
printed parts (test prints don't count), any hardware, or any joint.
`Clay.Mechanics.report(project)`: the last report with `"stale": true` when
its inputs changed since, or nil. `input_hash` covers the scene, the
anchors, every body's rendered STL, the catalog file, the code of
`py/src/clay_py/mechanics*.py` and the options. A volume counts without its
name and colour, so a carve edited without a render stales the report and
renaming one doesn't.

```
clay-py mechanics --spec S.json --out-dir DIR
  S.json: {
    "name": "project slug",
    "bodies": [{"id", "role": "part"|"hardware"|"context"|"fixture", "stl", "copies": [[16], ...],
                "print_up": [x,y,z] | null, "mass_g": n | null, "material": "pla", "length": mm | null,
                "item": {"id", "kind", "tool", "dims", "values", "grips": [part ids]} | null}],
    "links": [{"a", "b", "joint": "joint id" | null}],
    "ground": ["object ids"],
    "joints": [{...as in scene.json with defaults filled, "axis_w", "origin_w" (world),
                "flex": {..., "axis_w", "bend_w" (only for the hints given)},
                "press_play_mm": press joints with a measured fit only, overrides the limit}],
    "fits": {"pla": {"slop", "slip", "source": "measured" | "default"}},
    "frames": {"tray": {"times": [..], "matrices": [[16], ...]}},
    "unverified": ["joint ids the Elixir side already failed"],
    "fasteners": [the fastener check's "fasteners"],
    "issues": [issues found before the CLI: the fastener check's, screw joints that fail],
    "materials": {catalog materials},
    "limits": {"contact_mm3": 0.5, "free_mm": 5, "step_mm": 0.25, "loose_mm": 0.5,
               "press_play_mm": 0.1, "glue_area_mm2": 20, "push_n": 40, "hold_n": 2},
               (the CLI's own defaults add "catch_mm3": 0.02 and "flex_slack_mm": 0.1)
    "sequence": true,
    "probe": ["object ids"] | null
  }
  -> done {"summary": "text", "issues": [issue, ...], "ground": [...], "groups": [...], "states": [...],
           "bodies": [...], "joints": [...], "sequence": {...}, "engagements": [...], "notes": [...],
           "copies_stl": {"hardware id": "one world-frame STL of all its copies"},
           "timings": {...}, "elapsed_s"}
```

`bodies[].mass_g` null means: compute it (parts, from volume and the
material's density). `engagements` are `mechanics_catch.engage`'s results,
one per compliant joint (docs/COMPLIANCE.md 10.4, without the catch tracks). `links` are the fixed joints and hardware grips the
Elixir side knows; the CLI drops a glue or press joint's link when the
geometry doesn't verify it. Each issue may carry `arrow` (an arrow STL along its
direction, from `where`) and `hidden` (objects its state removes), which the
pictures use and `report.json` leaves out.

Meshes over 20k triangles are simplified first (as `negative` does). The
probes and the sequence run in a pool of up to 6 worker processes
(`CLAY_MECHANICS_WORKERS` overrides; 1 runs everything in one process). The
pool is a forkserver, since Manifold's threads don't survive a plain fork,
and the workers get the parent's simplified meshes as arrays. The birdhouse
(ten bodies, about 100k triangles before simplifying) checks in about 14 s
in the CLI and 18 s end to end with the render and six pictures; an
unchanged scene answers from the cache in about 1 s.

`report.json` (what the app, the guide and the eval read):

```json
{
  "version": 1,
  "at": "2026-10-03T14:00:00Z",
  "input_hash": "sha256 hex",
  "options": {"sequence": true, "objects": null},
  "summary": "3 errors, 4 warnings. 7 parts, 3 hardware, 7 joints; assembles in 10 steps.",
  "counts": {"error": 3, "warning": 4, "info": 0},
  "ground": ["fence"],
  "groups": [{"id": "g1", "objects": ["mount", "fence", "mount_screws"], "ground": true}],
  "states": ["rest", "main_mount mid", "main_mount end", "main removed", "tray_slide mid", "tray_slide end", "tray removed"],
  "bodies": [
    {"id": "detent", "group": "g4",
     "states": {"rest": {"free": [], "blocked": {"+z": "tray", "-z": "main", "+x": "main", "-x": "main", "+y": "main", "-y": "tray"}, "play_mm": 1.0},
                "tray removed": {"free": ["+z", "+rx@centroid", "+rx@p1a", "-rx@p1b"], "blocked": {"-z": "main"}, "play_mm": 4.25}}}
  ],
  "joints": [
    {"id": "tray_slide", "type": "slide", "status": "failed",
     "checks": [{"name": "sweep", "ok": true, "detail": "slides 160 mm clear"},
                {"name": "guided", "ok": false, "detail": "held at 0, 80 mm; guided 46 mm along, side guides 153 mm apart"},
                {"name": "retained", "ok": true, "detail": "held by tray_click (detent stops it)"}]},
    {"id": "tray_click", "type": "detent", "status": "failed", "checks": [],
     "flex": {"body": "detent", "kind": "cantilever", "measured": true, "catches": 1, "deflection_mm": 1.5,
              "strain": 0.0014, "limit": 0.0047, "basis": "cycles 10000", "push_n": 0.99, "pull_n": null, ...}}
  ],
  "issues": [issue, ...],
  "sequence": {
    "ok": true,
    "steps": [
      {"n": 1, "objects": ["mount"], "action": "place", "base": true, "joints": ["mount_fence"], "direction": [0, 1, 0], "distance_mm": 5, "then": null, "path": null, "tool": null,
       "catches": [], "force_n": null, "bench": null, "to": ["fence"], "into": false},
      {"n": 2, "objects": ["mount_screws"], "action": "screw", "joints": ["mount_fence"], "direction": [0, 1, 0], "distance_mm": 30.4, "then": null, "path": null, "tool": "#2 Phillips screwdriver"},
      {"n": 9, "objects": ["detent"], "action": "place", "joints": [], "direction": [0, 1, 0], "distance_mm": 134.8, "then": {"direction": [0, 0, -1], "distance_mm": 8}, "path": null, "tool": null},
      {"n": 10, "objects": ["tray"], "action": "slide", "joints": ["tray_click", "tray_slide"], "direction": [0, 1, 0], "distance_mm": 160, "then": null, "path": {"object": "tray", "from_t": 1}, "tool": null}
    ],
    "stuck": null
  },
  "engagements": [{"joint": "tray_click", "axis_w": [0, 1, 0], "axis_from": "moving joint", "ok": true, "catches": [...]}],
  "notes": ["roof_l simplified to 20000 triangles (surface moved up to 0.05 mm)"],
  "copies_stl": {"roof_l_screws": "/abs/.clay/out/mechanics/copies_roof_l_screws.stl"},
  "timings": {"load_s": 1.9, "engage_s": 1.2, "probe_s": 3.8, "joints_s": 2.7, "sequence_wait_s": 5.2, "check_s": 14.1, "pictures_s": 2.5, "total_s": 17.9, "workers": 6}
}
```

The joint row's `flex` is docs/COMPLIANCE.md 6.5's, with `body`. A body's
state lists its free moves and, for each blocked translation, the body that
stopped it. Move labels: `+x`..`-z` translate, `+rx@p1a` turns
about +X through pivot `p1a` (`centroid`, `p<n>` a contact patch, `p<n>a`
and `p<n>b` its ends, or a hinge's id).

`action` is the verb from the step's joints: `place`, `screw`, `heat_set`
(inserts), `press`, `glue`, `snap`, `slide`, `hinge` (fit the pin), `drop`
(rests). `base` marks step 1: the ground part, which doesn't move (no
direction), or when ground is context, the first piece put on it. `then` is
the last leg of a two-leg move: the body comes in along `direction` for
`distance_mm`, then moves `then.distance_mm` along `then.direction` into its
seat. `catches` lists the compliant joints it pushes past with how many
catches each, `force_n` the push (null without compliant joints), `bench`
the part a connector goes into in the hand (null otherwise), `with` the
connectors a part carries in when they went in on the bench, `to` what the
step goes on, and `into` whether it goes into it (a pin into its hole) or onto
it (a half onto the pins). `path` is set when the body comes in along its own motion path (from
`t = from_t` back to 0) instead of a straight line. When the sequence fails,
`ok` is false, `steps` is empty and `stuck` holds the `no_sequence`
sentences.

### 3.6 MCP tools (`Clay.MCP.Tools.Mechanics`, lib/clay/mcp/tools/mechanics.ex)

`joint`
: `{id, type?, a?, b?, purpose?, hardware?, axis?, origin?, travel?, removable?, retained_by?, flex?, remove?: false, render?: true}`,
  with `flex: {body, kind?, repeat?, cycles?}` (the sizes are optional hints;
  the tool's text gives the kinds per type and the connector rule).
  Creates or replaces joint `id` (all fields given at once), or removes it
  with `remove: true`. Returns every joint as one line each (defaults
  filled), the parts and hardware nothing holds, then with `render` a look:
  a and b highlighted, the rest ghosted, a red arrow along any intended
  motion.
  ```
  Joint tray_slide: slide tray on main, -Y 0..160 mm, removable, retained by tray_click.
  (a compliant joint reads: tray_click detent tray on detent, detent bends (cantilever, 1000 flexes))
  Joints (7): mount_fence screw mount on fence [mount_screws]; main_mount slide main on mount, +Z 0..50 mm, removable, held by gravity; ...
  Not held by any joint: detent (part).
  Run check_assembly when the joints are in.
  ```
  `Clay.Mechanics.Joints.describe/1` gives the joint lines for other tools.

`check_assembly`
: `{objects?: [ids], sequence?: true}`. Runs `Clay.Mechanics.check/2` and
  returns this text, then the issue pictures (errors first) and one overview
  look of the sequence: each step's pieces drawn back along the way they
  come in (up to 40 % of the scene's size), numbered by step. The example is
  the birdhouse as it was printed: roof and fence screws as hardware, joints
  for everything but the detent's root:
  ```
  Assembly check of birdhouse: 3 errors, 4 warnings. 7 parts, 3 hardware, 7 joints.
  Errors:
  1. detent: with tray removed, nothing holds it down. It lifts straight up (+Z) and tips about its contact with main, its far end swinging down. [free, tray removed] Fix: add a joint that holds it (glue, a screw or a snap), or shape it so something blocks that move.
  2. detent: it is meant to flex, but its root isn't fixed to anything, so the whole piece moves instead of bending. [flex_unrooted] Fix: fix its root with a glue, screw or press joint, or print it as one piece with what it springs from.
  3. detent: no joint says how it is held; tray_click only says what moves against it. [unjoined] Fix: add a joint that says how it is held: glue, screw, press, snap, or rests.
  Warnings:
  4. detent: it moves 1.0 mm, sliding forward (-Y), before tray stops it. [loose, rest] Fix: guide the far end, or tighten the fit where it sits.
  5. tray: tray_slide guides it along 46 mm but its side guides are 153 mm apart (tray_slide mid), under 1.5 to 1, so it can rack and stick like a drawer. [jams, tray_slide mid] Fix: lengthen the guides, or guide it from closer together, such as a rib down the middle in a slot that fits it (both sides touching), or ask the user.
  6. main: only gravity keeps it on mount (main_mount); it lifts off if pushed up or the assembly is turned over. [gravity_only, rest] Fix: add a catch or a screw, or ask the user to accept it.
  7. detent: the beam is 6 mm by 4 mm over 98 mm, so 2 N sideways moves its tip 7.1 mm, more than half its width; the tip wanders. [flex_lateral] Fix: guide the tip between two walls, or widen the beam.
  Joints: mount_fence ok; main_mount ok (slides 50 mm clear, held at 0, 25 mm; guided 135 mm along, side guides 50 mm apart, held by gravity); ...; tray_click has problems (detent: 1 prong 98 mm, bends 1.5 mm, 0.1 % of 0.5 % for 10,000 flexes at the tight end, 1 N in, locks); ...
  Assembles in 10 steps: 1 mount goes on from the front (base); 2 mount_screws screws in from the front; 3 main slides in from the top; 4 roof_r goes on from the top right; 5 roof_r_screws screws in from the top right; 6 truss is glued on from the front; 7 roof_l goes on from the top left; 8 roof_l_screws screws in from the top left; 9 detent goes in from the front, then down 8 mm; 10 tray slides in from the front.
  Findings are advice. Report them once and export when asked, even with open findings; explain each moving part's job in the guide.
  (checked in 17.85 s)
  ```
  A compliant joint's clause gives the measured numbers (docs/COMPLIANCE.md
  6.5), and snap steps read "2 stand_pin snaps into stand from the top
  (15.1 N); 3 snap_pin_1 snaps into ball_left from the top front, in the hand
  (15.2 N); ...; 5 ball_left, with snap_pin_1 and snap_pin_2 in it, snaps
  onto stand_pin from the top (15.4 N); 6 ball_right snaps onto snap_pin_1
  and snap_pin_2 from the top front (4 catches, 30.8 N)".
  The reminder line is always there when there are errors or warnings. The
  last line says how long the check took, or that nothing changed since the
  check at a given time. `Clay.Mechanics.Text` builds this text, and
  `Text.errors/2` the short form for check summaries.

Issue pictures (`Clay.Mechanics.Pictures`): `Clay.Assembly.look` with
`highlight` on the issue's objects, `hide` on what its state removes, a
`markers` dot at `where`, and as `extra` the same objects at `moved` (alpha
0.35) plus a red arrow STL along `direction` (`.clay/out/mechanics/arrow_<n>.stl`,
written by `clay-py mechanics`). Saved as `.clay/out/mechanics/issue_<n>.png`;
the overview as `.clay/out/mechanics/overview.png`.

### 3.7 Issue codes

| code | severity | from |
|---|---|---|
| `unjoined` | error (part), warning (hardware) | a part no joint holds (3.1), or hardware no joint lists, that isn't ground |
| `overlaps` | error | two parts that share more than 1 mm³ of solid at rest with no joint between them: one runs into the other (a pin with no socket in the part it should go into). Joined parts may overlap on purpose; their joint checks them |
| `free` | error | a free move no joint intends |
| `gravity_only` | warning | free only in ways that lift it, allowed by a `rests` joint, or a slide or hinge with `retained_by: "gravity"` that lifts to come out: the user must accept it |
| `loose` | warning; error over 2 mm | play over 0.5 mm in a group with no intended motion |
| `joint_unverified` | error | a joint the geometry or the fasteners don't back (press with play, glue without contact, screw with failing fasteners or screws that miss a piece) |
| `invalid_joint` | error | a joint that loaded from scene.json but breaks a rule added since it was saved (docs/SCENES.md, validation); the check leaves it out until it is replaced |
| `binds`, `falls_out`, `jams`, `unretained` | error, error, warning, warning | sweeps and retention (3.3) |
| `snap_blocked`, `tight_fit` | error, warning | the engagement sweep (docs/COMPLIANCE.md 4.1, 6.4): a joint that can't be pushed on; a connector closer to its hole than the slip fit |
| `overstrained`, `flex_upright`, `across_layers`, `no_flex_found`, `slot_closes`, `too_thin_to_print`, `sharp_root`, `stiff`, `weak_hold`, `catch_shallow`, `permanent_catch`, `preloaded`, `flex_on_big_part`, `flex_mismatch`, `flex_unmeasured`, `flex_lateral`, `flex_unrooted` | as docs/COMPLIANCE.md 6.4 | flex (3.3); `stiff` also on a sequence step whose catches sum past 40 N |
| `spring_solid` | error | a spring compressed past its solid length |
| `tips_over` | warning | stability (3.3) |
| `no_sequence` | error | the sequence (3.4) |
| `no_tool_access` | warning | the sequence (3.4) |
| `fastener_check_failed` | warning | the fastener check didn't run; the screws are unchecked |
| fastener codes | | 2.4 |

## 4. Print export

### 4.1 The `print` field of a part

```json
"print": {"rotate": [0, -90, 0], "plate": "Roof", "material": "pla", "test": false}
```

All keys optional; written only when set. Validated in `Clay.Scene`:
`rotate` three numbers; `plate` a non-empty string; `material` a key of the
catalog's `materials`; `test` a boolean; `spares` a whole number >= 0. Only
parts take it.

- `rotate`: the part's print orientation, turned like OpenSCAD
  `rotate([rx, ry, rz])` and set on the bed at its lowest point, exactly as
  the `printability` tool's `rotate`. Missing means the export picks one
  (4.2) and reports it, except for a part with hardware holes: holes cut with
  `clay_holes()` take their teardrops from `rotate`, as modelled when it is
  missing, so such a part prints as modelled (info `holes_orientation`).
  Set it with `print_orientation` before modelling the holes.
- `plate`: a plate name; parts with the same name print together.
- `material`: picks the filament preset and the flex limits (default `pla`).
- `test`: a test print (a coupon cut from a real part), not part of the
  assembly: the mechanics check and the guide skip it, the export puts it on
  a first plate called "Test prints (print first)". A coupon must print the
  way the part it was cut from prints, or it tests a different fit, so give
  it `rotate` too: a dovetail coupon left to the export can come out turned
  on its side.
- `spares`: how many spare copies print beside the installed one
  (`Clay.Scene.Object.spares/1`). Each is a build item of its own,
  `<id>-spare-<k>`, from the same STL with the same material, rotation and
  print extras (`Clay.Export.Spec.copies/5`); the scene still holds one
  object, and no spare joins the mechanics. A cut connector has 1 when the
  key is missing (staging writes it), any other part 0. Print mode lays out
  the same items, so a spare's spot shows on its plate, and `export_print`'s
  `plates` can place it by its id.

### Seam placement

A part's `print.extras.print_extras.seam` records `position`, a plain `note`
with the expected location and reason, and optional source-frame `enforce` and
`avoid` face sets. Set it with the print_extras plugin, whose guide describes
view inspection, regions, clearing and scarf limits. No extra scene print key
is needed. Inspect front, iso and back assembled views with `look` before
choosing a corridor; two identical print rotations can have different assembly
poses. Prefer concave corners or hidden edges, and keep blobs away from fit faces.

Bambu modes are `nearest`, `aligned`, `back`, `random`. Back is bed +Y after
print rotation and packing, not the assembled rear. Aligned alone can select
an unwanted corner. Painting is a preference, not a promise about every wall
start: raised details and separate islands can need additional starts.

The hook writes `seam_position` per object in `Metadata/model_settings.config`
and `paint_seam="4"` for enforced faces, `paint_seam="8"` for avoided faces
in the 3MF mesh. Face centroids move by the source-to-print-mesh matrix; the
build item's plate yaw stays separate and must not be applied twice. Paint can
coexist with AMS and fuzzy-skin paint. Stale hashes or incomplete seam face
mapping stop export; rerun print_extras, or reselect stale viewer faces.

`report.json` has `seams`, each with object, name, position, note,
enforced_faces and avoided_faces. Export tool text and Print mode show
expected placement and its reason. `printability` adds a seam note or flags a
missing plan without changing geometric issues. Slicing proves acceptance of
the 3MF; only inspecting sliced paths proves their placement, and a physical
print is still needed to judge bead visibility.

Bambu format and mode references: [3MF reader/writer](https://github.com/bambulab/BambuStudio/blob/master/src/libslic3r/Format/bbs_3mf.cpp),
[mode definitions](https://github.com/bambulab/BambuStudio/blob/master/src/libslic3r/PrintConfig.cpp),
[seam placer](https://github.com/bambulab/BambuStudio/blob/master/src/libslic3r/GCode/SeamPlacer.cpp).
These were checked against Bambu Studio 02.08.02.61.

### 4.2 Orientation

`clay-py orient --mesh P.stl --out-dir DIR [--spec S.json] [--rotate RX RY RZ] [--image]`
tries the six quarter-turn orientations and the part's largest convex-hull
faces (up to 12 in all, each putting a different direction down, each hull
face turned about Z so the footprint's smallest box lines up with X and Y),
sets each on the bed, and scores it:

```
S.json (optional): {"flex": [{"id", "axis": [x,y,z]}], "holes": [{"id", "axis": [x,y,z], "feature": "insert" | "captive"}]}
  axes in the part's own frame: joints' flex.axis where flex.body is the part, and +Z of each
  hardware copy whose hole in the part is an insert or captive pocket (Clay.Export.Spec)
-> done {"candidates": [{"rotate": [rx,ry,rz], "score": n, "overhang_area_mm2", "bed_contact_mm2",
                         "height_mm", "size_mm": [x,y,z], "fits_bed": bool, "notes": ["text"]}],
         "best": [rx,ry,rz], "shown": candidate, "stl": "oriented.stl", "image"?: png, "summary"?: text}
```

`shown` is `--rotate` scored, or the best; `oriented.stl` is it, on the bed,
centred; `--image` adds its printability picture and summary. Meshes over
40k triangles are simplified for scoring.

The score adds, in mm² equivalents: overhang area needing support (x1, by the
printability check's rules: slopes past 45°, except bridges up to 30 mm and
ledges up to 2 mm), minus bed contact (x0.5, capped at 2000), height (x2 per
mm), +5000 for a flex beam whose axis is within 45° of Z, +3000 for an insert
or captive pocket that doesn't open upward (its axis more than 45° from +Z),
+100000 when it doesn't fit the usable 244 x 244 x 250 mm. Lower is better.
The MCP tool `print_orientation` (4.6) saves the pick in `print.rotate`.

### 4.3 The 3MF

`Clay.Export.run(project, opts)` renders, writes the hardware list
(`Clay.Export.Bom`: `bom.md`, `bom.json`, `<stem>_bom.pdf`), builds the spec
(`Clay.Export.Spec`), runs `clay-py export3mf --spec S.json --out-dir
<project>/export/.tmp-<export id>`, writes the MakerWorld sheet
(`Clay.Export.MakerWorld`), `report.json` and `manifest.json`, publishes the
package (4.4) and returns `{:ok, report}`. `opts`: `objects` (part ids, default all parts),
`printer` (a `Clay.Settings.printers/0` id, default the default printer), `slice`
(default true), `on_progress`, `predecessor` (the export it follows) and
`replacement` (what `Clay.CutConnections.reprint/3` checked: one stored
connector, no render, hook, spare, BOM line or MakerWorld sheet).
`Clay.Export.start/2` runs it as a `Clay.Jobs` job of kind `export`.

```
S.json: {"root": project dir, "title", "designer", "bom_text" | null,
         "bambu_cli" | null, "bambu_profiles_root" | null, "bambu_version" | null, "bed_type",
         "file": "<root>/export/.tmp-<export id>/<stem>.3mf", "publish_dir": "<root>/export/<export id>", "slice": bool,
         "process_settings": {"wall_generator": "arachne", ...},
         "attachments": [{"kind": "bom" | "guide", "path": PDF}],
         "printer": {"id", "title", "bed": [x, y, z], "machine", "process", "filaments": {material: preset}},
         "hooks": [{"plugin", "version", "dir", "command": [argv], "env": {name: value}, "objects": {part_id: entry}}],
         "parts": [{"id", "name", "stl" (own frame), "color", "material", "rotate" | null, "holes_as_modelled", "plate" | null,
                    "test", "flex": [...], "holes": [...] (as in 4.2), "source_object_id", "copy", "copy_role",
                    "captive": [{"object", "point", "axis", "depth", "label": "6x3 magnets", "note": "N up" | null}]}],
         "layout": {"plates": [{"objects": [{"id", "at": [x, y], "turn_z"}]}]} | null, "cache_dir" | null}
-> done: report.json's fields from "file" to "attachments" (4.4), plus "contact_sheet"
```

The report names files where they will be once the package is published
(`publish_dir`), not in the temporary folder. A spec that lists one id twice
is refused before anything is written: each build item needs its own id.

A part's carves (docs/SCENES.md, "Volumes") are already in its `stl`: Clay
cuts them into the part's final STL when it renders, and `Export.run` stops
on a part whose carving failed, as on any failed render. So the spec lists no
volumes and nothing in the 3MF changes: no Bambu negative parts, no new
writer code. A hole prints exactly as the viewer and `look` show it.

Export defaults live in `config/config.exs`, with environment overrides in
`config/runtime.exs`. `CLAY_BAMBU_CLI`,
`CLAY_BAMBU_PROFILES_ROOT` and `CLAY_BAMBU_VERSION` set `:clay, :bambu_cli`,
`:bambu_profiles_root` and `:bambu_version`. The profile root is the BBL
directory containing `machine`, `process` and `filament`, independent of the
CLI's location. On Mac, the defaults use
`/Applications/BambuStudio.app/Contents/MacOS/BambuStudio` and
`/Applications/BambuStudio.app/Contents/Resources/profiles/BBL`; Python reads
the installed bundle's `Info.plist` for the version when none is configured,
with `02.08.02.61` as the existing fallback. Linux has no default CLI or
profile root. Configure all three explicitly for a Bambu export, for example:

```sh
export CLAY_BAMBU_CLI=/opt/bambu/bin/bambu-studio
export CLAY_BAMBU_PROFILES_ROOT=/opt/bambu/resources/profiles/BBL
export CLAY_BAMBU_VERSION=02.08.02.61
```

With `:bambu_cli` set to `nil`, or `CLAY_BAMBU_CLI` set to an empty string,
the exporter writes a plain core 3MF and oriented `stl/<id>.stl` files in
the package. It still uses the selected printer's bed for orientation, packing and
previews. The 3MF contains named meshes and build transforms laid out by
plate, but no slicer settings, filament colours, hardware pauses, export
extras or embedded PDFs. Configure these and arrange the plates in your
slicer before printing. The BOM and guide files remain beside the export.
The report includes a `plain_3mf` warning, `extras_skipped` warnings for
omitted hooks, `sliced: false`, no time or weight totals, and null Bambu
version, process and filament presets. Plain plates report `support: false`,
`support_required: true` when orientation predicts overhangs, and
`filament_changes: null`. Print mode and the tool response ask users to
enable required supports; they do not claim the package enables them or
assigns material swaps. A configured CLI with a missing
binary or profile directory fails with a configuration error.

`bin/check-bambu-export` runs the configured native CLI integration and plain
export tests. Set all three `CLAY_BAMBU_*` variables above and put OpenSCAD
and uv on `PATH`. Linux environments that need a display can run
`xvfb-run -a bin/check-bambu-export`. The Mac-default test remains separate
and skips on Linux.

**Process settings.** Every export prints with a fixed set of process
changes laid over the presets below. They live in one place,
`Clay.Export.Spec.process_settings/0` (lib/clay/export/spec.ex):

| key | value | preset's value |
|---|---|---|
| `wall_generator` | `arachne` | `classic` |
| `wall_sequence` | `inner-outer-inner wall` | `inner wall/outer wall` |
| `wall_loops` | `4` | `2` |
| `sparse_infill_pattern` | `crosshatch` | `grid` |

Keys and values are Bambu Studio's own names in
`project_settings.config` (the values are in the app's profiles and
binary). A key the project config doesn't have stops the export ("Bambu
Studio's project config has no setting ...") rather than being ignored.
The exporter also lists the changed keys in
`different_settings_to_system[0]`, as Bambu Studio does for an edited
process, so the GUI shows "0.20mm Standard @BBL X1C" as modified. They are
global, not per project.

**Printers.** `printer` picks the presets and the bed from
`Clay.Settings.printer/1`: the X1C (default) or the A1 mini (machine "Bambu
Lab A1 mini 0.4 nozzle", process "0.20mm Standard @BBL A1M", "Bambu PLA Basic
@BBL A1M" and "Bambu PETG HF @BBL A1M"; it has no ABS preset, so an ABS part
stops the export). Messages name the printer ("the A1 mini bed is 180 mm"),
and the A1 mini's AMS lite caps the slots at 4.

**Plates.** Usable bed: the machine profile's `printable_area` (256 x 256
mm on the X1C, 180 x 180 on the A1 mini) minus 6 mm at each edge and its
`bed_exclude_area` (the X1C's 18 x 28 mm corner at the origin; the A1 mini
has none); height `printable_height`, 250 mm (180). A part that prints with
support is packed with 8 mm more room on each side: tree supports reach past
the part, and Bambu refuses a plate where they meet another part ("gcode path
conflicts found between Handle and Bracket").

Parts pack by their footprint: the part's silhouette seen from above in its
print orientation, holes kept, so a small part can sit in a ring or in the
inside corner of a bracket. `footprint` (`export3mf_plates.py`) takes the
0.25 mm cells the part's triangles touch, traces them and simplifies the
outline onto a 0.1 mm grid: within about 0.5 mm outside the silhouette and
0.15 mm inside it, in about 0.1 s for 200k triangles. A mesh with no area
seen from above falls back to its XY box. A part may also turn about Z by
any multiple of 15°, which never changes how it prints.

Every plate keeps these rules, on the footprints grown by their supports'
room, checked exactly after packing: inside the usable bed; at least 8 mm
from the excluded area and from every other part; at least 5 mm from the
prime tower's square on a plate that prints more than one filament (below).

1. Parts with `print.test` go on plate 1, "Test prints (print first)".
2. Parts sharing a `print.plate` name go on one plate with that name
   ("Roof", then "Roof 2" if they need more).
3. A part whose footprint, grown by half the spacing, covers more than half
   the usable bed gets its own plate, named by the part's `name`, centred on
   the bed and nudged clear of the excluded corner, in the first turn that
   fits (quarter turns first).
4. The rest are packed onto as few plates as fit, one material and one
   colour per plate, so a plate prints without filament changes. A colour
   whose parts cover under 5 % of the usable bed (a hinge pin, a clip) joins
   the largest plate of the same material when it still fits: alone it
   would cost a warm-up and a plate swap, while on a shared plate it costs a
   few filament changes in its own layers. It keeps its own colour from its
   own AMS slot.
   A packed plate's name is its parts' names joined with ", "
   when three or fewer, else "Small parts 1", "Small parts 2", ...
5. A part that fits no plate in any turn stops the export with
   "roof_l is 350 x 40 mm: it doesn't fit the X1C's usable 244 x 244 mm bed
   at any turn. Split it." (or "... mm tall printed this way: the X1C prints
   250 mm. Turn it or split it."). A 280 mm part can fit: turned, it prints
   across the X1C's diagonal.
6. Order: test prints, then the rest by largest part first.

**Packing.** The packer rasterizes the bed in 1 mm cells. A part's
footprint, grown by its supports' room, half the spacing and 0.1 mm, takes
every cell it touches, in each of its 24 turns, so a raster only ever widens
a gap. For each turn, an FFT cross-correlation of the plate's taken cells
(its parts, the excluded area, the prime tower's corner) with the part's
cells finds every free spot at once. The spot that leaves the plate's parts
in the smallest box wins. A turn off the quarter turns must beat the best
quarter turn by more than 1 mm all round that box, so a tie keeps the plate
tidy. Then the spot nearest the front wins, then the one furthest right, so
the left corners (the X1C's excluded corner, the tower's first corner) fill
last. Each part goes on the first plate that takes it, largest first. Three
orders of "largest" are tried (footprint area, longest side, box area), and
the one with the fewest plates, then the smallest boxes, wins. Then each
plate's parts slide together toward the bed's middle, or to the nearest spot
from there clear of the excluded area and the tower. `at` is rounded to
0.1 mm. The same parts always give the same plates. A plate's `fill` is its
parts' footprint area over the usable bed area.

Five L brackets (110 mm arms, 25 mm wide) and ten 22 x 16 mm blocks take
one plate, where their boxes took two; eight right triangles of 150 x 90 mm
take two plates, where their boxes took four. 30 mixed parts pack in about
1 s.

**A hand-made layout.** The spec's `layout` is an arrangement the user made
in the app. Its plates come first, in order, and each placement stays as
given (`custom: true`, any turn) while it still prints there: on the usable
bed, 8 mm from the excluded area, and 8 mm from the parts kept before it on
its plate, pads included. Otherwise the part moves, and the plate it lands
on lists it in `moved` with the reason: `outside`, `excluded` or `overlap`.
Moved parts and parts the layout doesn't name go first onto the layout's
plates, each on the first that takes it among those whose parts are all of
its material (and all test prints, or none). The rest get new plates by the
rules above, after the layout's. Entries for parts that no longer exist are
dropped, and so are plates left empty. A hand-made plate isn't slid to the
middle: new parts pack around what it keeps.

**Filament slots.** One slot per (material, colour) of the parts, so every
part keeps its scene colour; the slot whose parts cover the most bed is
slot 1. Each object's `extruder` is its own part's slot, on whatever plate
it lands, and a plate's `filaments` are the slots of its parts. The slot
keeps the part's hex as `filament_colour` and is named after the nearest
of Bambu's own solid colours for that filament line (CIE L\*a\*b\*
distance), read from the colour table Bambu Studio ships
(`profiles/BBL/filament/filaments_color_codes.json`; `pla` is "PLA Basic",
`petg` "PETG HF", `abs` "ABS"): #10b981 is "Mistletoe Green". Colours that
print extras paint with (an entry's `filaments`, docs/PLUGINS.md 4.10) get
slots after the parts' own, one per (material, colour) unless a part already
prints in it; a slot lists the parts `painted` with it, and a plate's
`filaments` include its parts' paint. More than 16 slots (four AMS units; 4 on
the A1 mini) stops the export.

**Prime tower.** A plate that prints more than one filament (its parts'
colours, or a colour print extras paint on a part) keeps a 45 x 45 mm square
for its prime tower in the first free corner of the usable bed: back left,
back right, front right, front left, not on the excluded area. The packer
takes that corner when the plate first gets a second colour, and a part that
needs it when no corner is free goes to another plate. A hand-made plate of
several colours keeps the first corner its kept parts leave free. The export
puts the tower in the first corner still clear of the plate's footprints
(grown by their pads and 5 mm), 3 mm in from the corner, as `wipe_tower_x`
and `wipe_tower_y` (one value per plate). With no full corner clear it tries
a smaller tower, down to 15 mm wide, and sets `prime_tower_width` to match.
With no corner clear at all it sets `enable_prime_tower` off, so the file
still slices, and says so. The CLI's own
default, (15, 220), is off the A1 mini's bed, where slicing fails with "Found
G-code outside of the printable area".

**Laying out without exporting.** `clay-py plates --spec S.json --out
OUT.json` orients the parts, decides their supports and packs the plates as
`export3mf` does, with the same code, then writes them as JSON for the app
to show and rearrange. It writes no 3MF, STLs or pictures and doesn't slice:
17 parts take about 3 s with the orientation cache warm, 16 s cold. S.json
is export3mf's; it reads `printer`, the Bambu configuration (for the bed),
`hooks` (for supports and paint), `parts`, `layout` and `cache_dir`.
Progress stages: "orienting parts", "oriented <id>", "laying out plates",
"writing the plates".

```
OUT: {"printer_id", "spacing": 8, "tower_gap": 5,
      "bed": {"size": [x, y], "height", "margin", "usable": [x0, y0, x1, y1], "exclude": [[x0, y0, x1, y1]]},
      "plates": [{"n", "name", "kind": "test" | "named" | "single" | "packed", "fill", "moved": [{"id", "reason"}],
                  "objects": [{"id", "at": [x, y], "turn_z", "custom"}], "tower": [x0, y0, x1, y1] | null}],
      "parts": {id: {"name", "matrix": [16 numbers, row-major], "size": [x, y, z], "rotate", "auto", "support", "pad",
                     "material", "color", "paint"?: [colour], "footprint": [{"outer": [[x, y], ...], "holes": [[[x, y], ...], ...]}]}},
      "issues": [issue]}
-> done {"path", "plates": count}
```

`matrix` takes the part's STL (its own frame) to its placed frame: on the
bed, centred on its XY box at x = y = 0. An object turns that `turn_z`
degrees about Z, then moves to `at`. `footprint` is the outline the packer
used, in the placed frame and without the pad, so the browser checks a drag
against the same outlines. `paint` lists the colours a part's print extras
paint on it, when there are any: with its `color` they are the filaments it
brings to a plate. `tower` is the prime tower's square on a plate
that prints more than one filament. `issues` are the export's
`auto_orientation`, `holes_orientation`, `supports` and `tower_blocked` (4.4).

**Orientation cache.** With `cache_dir` in the spec, both commands keep
orient's scores for each part as JSON in `<cache_dir>/orient/<key>.json`.
The key is a SHA-256 of the STL's bytes, the given `rotate`, the bed, the
part's flex and hole hints, the printer and the scoring code (`orient.py`,
`printability.py`), so a changed part or scorer scores again. A hit gives
the same part as a miss.

**Export hooks.** The exporter writes the 3MF's files into a temporary
folder, runs each hook of `Clay.Plugins.export_hooks/1` there
(docs/PLUGINS.md 4.10), then zips it and slices. A hook's warnings become
`extras` warnings; a hook that fails is an `extras_failed` error, nothing is
zipped or sliced and the old 3MF is removed, and `export_print` returns the
error.

Two warnings in the report:

- `ams_slots`: more than 4 filaments, one AMS's worth: "This design uses 6
  filaments: one AMS holds 4, so it needs a second AMS unit or a spool swap
  by hand."
- `filament_changes`: a plate with more than 20 filament changes. The count
  is the G-code's when it was sliced (Validation, below), else an estimate: at each
  layer, one fewer than the slots of the parts that reach that height. The
  plate only gets there when parts of several colours share it through
  `print.plate`. For example, a feeder's three parts in three colours slice
  on one plate with 130 changes in 9 h 54 min; on three plates they take
  6 h 13 min with none. The fix it offers: give
  each colour its own plate with `print.plate`, or give small parts the big
  part's colour.

**Contents**:

- `3D/3dmodel.model`: one object per part with its mesh inline, oriented and
  centred, `printable="1"` items placed on Bambu Studio's plate grid
  (columns of ceil(sqrt(n)), stride 1.2 x bed). Metadata: `Application`
  (`BambuStudio-<version>`, configured or read from the Mac app's Info.plist; this is what
  makes Bambu Studio load the file as its own project),
  `BambuStudio:3mfVersion`, `Title` (the project title), `Designer` (config
  `:clay, :designer`, default "Clay"), `Description` (a line on what it is,
  the BOM text, one line per plate), `CreationDate`, `ModificationDate`,
  `ProfileTitle` (printer and process), `ProfileDescription`.
- A part whose mesh holds separate pieces is an object of `<components>`,
  one mesh object per piece, so Bambu Studio lists each piece under the
  part, to give it a filament of its own or move it there. A piece is a
  group of bodies within one part that prints as one thing
  (`clay_py/pieces.py`): bodies less than 0.5 mm apart, like the bones of a
  print-in-place skeleton, are one piece, and so is a chain of them; bodies
  more than 1.7 mm apart never are, and in between it depends on where they
  fall on the half-millimetre grid the check uses. A cavity, a shell facing
  inward like a sealed magnet pocket, belongs to the body around it, and
  fragments (shells under 1 mm³, or under 0.1 mm thick) join the piece
  nearest them. `export3mf_volumes.py` counts the pieces of the mesh the
  export hooks left and writes each as a `normal_part` named "Skeletons 1",
  "Skeletons 2"… in reading order as the part sits on its plate (back row
  first, then left to right), with no `extruder`, so it prints in the
  part's filament. Each triangle keeps its attributes (print_extras' paint).
  When print_extras has made the object components for its colour volumes,
  the pieces take the body's place, before the modifiers, because a
  modifier changes only the parts listed before it; other volumes go after
  them (`export3mf_volumes.order/1`: Bambu Studio's order of subtypes,
  modifiers largest first), though nothing adds any yet. A part of more than 64 pieces stays one mesh,
  with a `pieces_whole` info issue. The plain 3MF keeps one mesh per part.
- `Metadata/model_settings.config`: per object `name` and `extruder` (its
  own part's slot), and `enable_support` = 1 with `support_type` =
  `tree(auto)` when its orientation still needs support; per plate
  `plater_id`, `plater_name`, `locked=false`, `thumbnail_file` and its
  instances.
- `Metadata/project_settings.config`: Bambu's own project config, made by
  its CLI (`--export-3mf` of one STL with `--load-settings` machine;process
  and `--load-filaments` one preset per slot), with the resolved presets laid
  over it (inherits and includes flattened, list values trimmed to the
  project's length). Presets: machine "Bambu Lab
  X1 Carbon 0.4 nozzle", process "0.20mm Standard @BBL X1C", filament per
  material (`pla`: "Bambu PLA Basic @BBL X1C", `petg`: "Bambu PETG HF @BBL
  X1C", `abs`: "Bambu ABS @BBL X1C"). Then `filament_colour` from the slots,
  `filament_ids`, `filament_settings_id`, `curr_bed_type` "Textured PEI
  Plate", and last the process settings above.
- `Auxiliaries/Bill of Materials/<stem>_bom.pdf` and
  `Auxiliaries/Assembly Guide/<stem>_assembly.pdf`, when they exist: the
  files Bambu Studio's Project tab shows under those folders (it accepts
  pdf there). The BOM PDF is written just before; the guide PDF is whatever
  `export_guide` last wrote, so export the print files again after making
  the guide to carry the current one. These are attachments for the
  project, not MakerWorld's bill of materials (4.4).
- `Metadata/plate_<n>.png` (512 x 512) and `plate_<n>_small.png`
  (128 x 128): the plate from the front and above, framed on its parts (at
  least 90 mm across), transparent around the bed, drawn with `clay-py
  look`'s OpenSCAD renderer. `_rels/.rels` points the package thumbnail and
  Bambu's `cover-thumbnail-middle` / `cover-thumbnail-small` at plate 1's.
- `Metadata/custom_gcode_per_layer.xml`: a pause (`type="1"`, `M400 U1`,
  the message in `extra`) per plate and height, at the print_z of the first
  layer printed over a captive pocket's top (from the process's layer
  heights), with the message "Insert 4 × 6x3 magnets into box, N up". The
  plate's report lists them.

What Bambu Studio 02.08.02.61 accepts, found by slicing:

- The CLI's `--export-3mf` leaves values a preset inherits unresolved: with
  two filaments it writes one `filament_colour` and one `filament_type`.
  The overlay fixes that; every per-filament list gets one value per slot.
- It always writes a 4 x 4 `flush_volumes_matrix` and 8 `flush_volumes_vector`
  entries. Slicing fails with "Flush volumes matrix do not match to the
  correct size!" unless the matrix is n x n and the vector 2n long for n
  filaments (as Bambu Studio itself saves them for one nozzle), so the
  export writes them that way.
- Pauses: the XML above makes the slicer write `; PAUSE_PRINTING` then
  `M400 U1` right before the layer at `top_z` (checked: a pocket topping out
  at 6.0 mm paused before the 6.2 mm layer).
- Per-object `enable_support` and `support_type` in `model_settings.config`
  are honoured: a part that overhangs every way up slices with support.
- The thumbnails and relationships load without complaint; the GUI draws
  its own plate pictures, and MakerWorld's use of them is not verified.
- Process settings in `project_settings.config` are what the CLI slices
  with: the G-code's config block says `wall_generator = arachne`,
  `wall_loops = 4`, `wall_sequence = inner-outer-inner wall`,
  `sparse_infill_pattern = crosshatch`.
- Per-object `<metadata>` in `model_settings.config` is honoured for
  `wall_loops`, `sparse_infill_density`, `sparse_infill_pattern`,
  `top_shell_layers`, `bottom_shell_layers`, `brim_type`, `brim_width`,
  `ironing_type`, `fuzzy_skin` (with `fuzzy_skin_thickness` and
  `fuzzy_skin_point_distance`) and `layer_height`, each checked by slicing
  with and without it (a 40 mm cube: `wall_loops` 6 took 20.0 g to 23.6 g).
  An unknown enum value (`sparse_infill_pattern = bogus`) is silently replaced,
  so print_extras allowlists the values.
- Per-triangle `paint_color` on `<triangle>` paints AMS colours: the code is
  PrusaSlicer's TriangleSelector for a whole triangle, "4" for extruder 1,
  "8" for 2, "0C" for 3, "1C" for 4, and so on (uppercase). `paint_fuzzy_skin
  = "4"` paints fuzzy skin on a triangle with the object's `fuzzy_skin` left
  at none.
- An object of `<components>` with a `modifier_part` carrying its own
  `extruder` (in `model_settings.config`'s `<part>` entries) prints the part's
  material inside the modifier in that filament: a flush inlay.
- The order of an object's `<part>`s means something: a modifier changes
  only the normal parts listed before it.
- An object of `<components>` with several `normal_part`s slices as one
  object, and each part keeps its triangles' `paint_color`: two boxes in
  one part, the second painted filament 2, change filament in the G-code
  (`test_export3mf_volumes.py`).
- Objects of one plate on different extruders slice as an AMS colour
  print: each load is `M620 S<n>A` in the G-code (the first loads the
  starting filament, every other one is a change), and the header's
  `total filament weight [g]` lists one weight per filament
  ("64.00,22.32"), which the export sums.
- `Auxiliaries/*.pdf` entries don't stop the CLI from slicing.

**Validation.** The CLI slices the file:
`<:bambu_cli> --slice 0 --outputdir <tmp> <file.3mf>` (about 30 s for the
birdhouse's seven plates; the arm64 binary runs headless). Each plate's
`plate_<n>.gcode` header gives its time (`; total estimated time:`) and
weight (`; total filament weight [g]`, summed over filaments); the body says
whether it printed support (`; FEATURE: Support`), how many pauses
(`M400 U1`) and how many filament changes (`M620 S<n>A` loads minus one) it
has.
`result.json` is only rewritten for a one-plate slice, so it isn't trusted
for `--slice 0`; each slice uses a fresh directory. A non-zero exit, a
missing plate, or a plate with fewer pauses than planned is a
`slice_failed` issue with the CLI's `[error]` lines. The gcode is thrown
away.

**Opening.** The default command that opens Bambu Studio is
`open --arch x86_64 -b com.bambulab.bambu-studio <file>`. Config `:clay,
:bambu_open` is that command as a list, executable first, the path appended
(`Clay.Export.open_path/1`); `:clay, :bambu_cli` is the CLI binary. Each
`open` starts another Bambu Studio, so a file one already has open isn't
opened again (`{:ok, :already_open}`; the app and the tool say to reopen it
there).
`Clay.Export.open/1` opens the 3MF, exporting first (without slicing) when
there is no current export of every part. `Clay.Studio.open_in_slicer/1`
uses it when the scene has two or more parts that aren't test prints
(`Clay.Studio.path_for_slicer/1` says which), and opens the single part's STL
the same way otherwise, as one mesh without its pieces.

### 4.4 Files

Every export is a package of its own, `export/<export id>/`, and nothing
writes into a package once it exists:

```
<project>/export/
  <export id>/             one export: <YYYYMMDD-HHMMSS>-<full | replacement>-<8 hex>
    <stem>.3mf             the Bambu project (<stem>_<connector>_replacement.3mf for a replacement)
    stl/<id>.stl           each build item in its print orientation, on the bed, centred
    plates/plate_<n>.png   the plate pictures (the 512 px thumbnails)
    plates/plates.png      every plate side by side, numbered, for the agent
    bom.md                 the hardware list: each line with its buy link, packs and note
    bom.json               {"title", "outdoor", "lines"}: the BOM lines with every source (2.5)
    <stem>_bom.pdf         the hardware list printed by headless Chrome (5.3), for the 3MF
    makerworld.md          the MakerWorld upload sheet, below (full exports only)
    input/<connector>.stl  a replacement's stored connector, copied before it printed
    report.json            below
    manifest.json          every other file's SHA256 and size, written last
  latest.json              {"id", "manifest_sha256"}: the latest full package
  open/<export id>/        the copy of a package's 3MF that Bambu Studio opens
  .tmp-<export id>/        an export running, or one a crash stopped; never served
  guide/step_<nn>.png      the guide's pictures (section 5)
  <stem>_assembly.html     the guide page
  <stem>_assembly.pdf      the guide PDF
```

`Clay.Export.run/2` writes a package in `.tmp-<export id>/`, then
`report.json`, then `manifest.json` over every file the folder holds (the
report's included), and renames the folder into place: a package is whole or
absent, and a failed export leaves neither. A full export of every part then
points `latest.json` at its package, one rename, so the last one to finish
is the latest. An export of some parts (`objects`, as `export_print` can
ask) never moves it. Two exports running at once each write only their own folder.
Packages are kept: an old chat card's links keep fetching the files it named.
Files an export wrote straight into `export/` before packages (`report.json`,
`<stem>.3mf`, `stl/`, `plates/`, `bom.*`, `makerworld.md`) predate them and
can be deleted.

Reads of a package check it against its manifest. `Clay.Export.get/2` (a
package's report) and `Clay.Export.last/1` (the latest full one, without
`latest.json` the old `export/report.json` marked `legacy`) check the
manifest's id and scope and the report's bytes; a download
(`/files/<slug>/export/<export id>/<file>`, `ClayWeb.FileController`) hashes
the bytes it read against the listing and sends those bytes. The route
resolves the path inside the project first, so no other spelling of it (a
`..`, an encoded `/`, another case on a case-blind disk) skips the check. The
assembly guide still reads the latest package's plate pictures straight from
disk. Open hands
Bambu Studio `open/<export id>/<file>.3mf`, a copy written from checked bytes
the first time, because Bambu Studio saves in place
(`Clay.Export.open_report/2`). A file the manifest doesn't list is 404, and a
listed file that is gone or changed is 409 with the package's own refusal:
"Replacement export <id> lost a file or one changed since it was made, so
Clay won't use it or put another export in its place." No other export
stands in for it, and `last/1` gives nil rather than an older package. A
latest package that covers only some parts, which older versions of Clay
could leave, reads stale. `Clay.Export.again/3` makes a successor in the package's own scope
(Export again, a printer change, Arrange): a replacement's is another
one-copy replacement of the same connector and pairing, a full export's a
full export of every part.

`<stem>` is the project's title as a file name (`Clay.Project.stem/1`):
"Halloween critters" exports `halloween_critters.3mf`. A project gets its
name from its first request (`Clay.Agent.Namer`), so a renamed project's
next export takes the new name; on Clay Local its folder follows too.

`report.json`:

```json
{
  "version": 2, "at": "2026-10-03T14:00:00Z", "input_hash": "sha256 hex", "objects": null,
  "export_id": "20261003-140000-full-3fa9c2d1", "scope": "full", "copy_policy": "spares", "predecessor": null,
  "file": "export/20261003-140000-full-3fa9c2d1/birdhouse.3mf",
  "printer": "Bambu Lab X1 Carbon 0.4 nozzle", "printer_id": "x1c", "printer_title": "Bambu Lab X1C",
  "process": "0.20mm Standard @BBL X1C",
  "bed_type": "Textured PEI Plate", "bambu_version": "02.08.02.61",
  "filaments": [{"slot": 1, "material": "pla", "preset": "Bambu PLA Basic @BBL X1C", "color": "#d4a870",
                 "name": "Beige", "objects": ["main", "tray"], "painted": []}],
  "extras": [{"plugin": "print_extras", "summary": "lid: #ffffff paint (filament 2) on 288 faces.", "warnings": [], "error": null}],
  "process_settings": {"wall_generator": "arachne", "wall_loops": "4", ...},
  "attachments": ["Auxiliaries/Bill of Materials/birdhouse_bom.pdf", "Auxiliaries/Assembly Guide/birdhouse_assembly.pdf"],
  "plates": [
    {"n": 1, "name": "Test prints (print first)", "filaments": [1], "filament_changes": 0, "fill": 0.014,
     "objects": [{"id": "test_dove_frame", "name": "Test: dovetail channel", "rotate": [0, 0, 0], "auto": false,
                  "turn_z": 0, "at": [70, 128], "custom": false, "size_mm": [60, 14, 76], "pieces": 1,
                  "stl": "export/<export id>/stl/test_dove_frame.stl", "source_object_id": "test_dove_frame",
                  "copy": 0, "copy_role": "use", "object_id": 1, "source_sha256": "sha256 hex"}],
     "time_s": 4055, "grams": 12.3, "image": "export/<export id>/plates/plate_1.png", "support": false,
     "pauses": [{"z": 4.6, "message": "Insert 4 × 6x3 magnets into main, N up", "objects": ["main_magnets"]}]}
  ],
  "sliced": true, "total_time_s": 72000, "total_grams": 905.2,
  "issues": [issue, ...],
  "connections": [{"connector": "neck_key_1", "hosts": ["neck", "neck_2"], "pair_sha256": "sha256 hex",
                   "installed": 1, "spares": 1, "compatible": true}],
  "contact_sheet": "export/<export id>/plates/plates.png", "bom": "export/<export id>/bom.md",
  "bom_json": "export/<export id>/bom.json", "bom_pdf": null,
  "makerworld": "export/<export id>/makerworld.md", "elapsed_s": 33.2
}
```

Each build item says what it prints: `source_object_id` (the scene object),
`copy` and `copy_role` (`use` for the installed copy, `spare`, or
`replacement`), `object_id` (its 3MF object) and `source_sha256` (the STL it
was made from). A full export lists each cut connector in `connections`,
with whether its stored pairing still checks (`Clay.CutConnections.check/3`),
and warns `cut_pairing_changed` when it doesn't. A replacement has
`"scope": "replacement"`, `"copy_policy": "one"`, `"input_hash": null`, one
build item and `"connection"`: the connector's `cut_connection` record plus
`connector` and `qualification` (for a development profile, "Geometry
checked. Printing and repair are not yet qualified."). `get/2` adds
`manifest_sha256` and `stale`: a replacement is stale, with `stale_reason`,
when its connector no longer checks or now belongs to another cut. It stays
downloadable.

`objects` is the export's `objects` option (null for every part); `auto`
says the export picked the orientation; `at` is where the centre of the
part's box goes on its plate and `turn_z` its turn there about Z, a multiple
of 15° or what a hand-made layout gave; `custom` says a hand-made layout put
it there (4.3), to the hundredth of a mm; `pieces` is how many pieces the
part's mesh holds, each its own part in Bambu Studio up to 64 (4.3; null
without a Bambu CLI); a plate's `moved` lists the parts
the planner had to move off the spot a hand-made layout gave (`{id, reason}`:
`outside`, `overlap`, `excluded`); a plate's `fill` is the share of the
usable bed its parts' footprints cover, its `filaments` are the slots its parts print from and
`filament_changes` the G-code's count (an estimate when not sliced);
`support` is what the sliced G-code shows;
`attachments` are the PDFs inside the 3MF. `input_hash` covers the Bambu CLI,
profile root and version configuration, the scene
file, every part's rendered STL, the exporter's Python code, the catalog
file (`index.json`, so a changed source counts), `objects`, the CLI's
path, the printer, the user's arrangement (`.clay/plates.json`, 4.5) and
each export-extra plugin's version and hook file, hashed after the parts
render and before anything is read: `Clay.Export.last/1` returns the report
with `"stale"` true when it differs.

**The MakerWorld sheet** (`makerworld.md`, `Clay.Export.MakerWorld`).
MakerWorld takes a bill of materials as a web form on its upload page, not
as a file, and a 3MF can't carry one (Bambu Studio's 3MF has no BOM
fields). On page 2 of the upload, "requires non-3D-printed parts?" Yes
opens it: Maker's Supply parts picked by product ID with a quantity that
counts packs, Bambu filaments, and "other parts" rows of name, quantity and
note, with no link field. The sheet follows that order:

1. **Files to attach**: the 3MF as the print profile (with its totals and
   the PDFs it carries), the guide PDF as the assembly guide (or "none
   yet: make the assembly guide, then export again"), the plate pictures.
2. **Maker's Supply parts**: one row per line bought from Bambu: product ID
   (the code), packs, pieces used of the pieces bought, the product's
   title, the note.
3. **Filaments**: each slot's material, Bambu colour name, hex and parts.
4. **Other parts**: one row per other line: the title as name, the piece
   count as quantity, and a note with the buy text, the source and its link
   (McMaster-Carr or the Amazon search), and why Bambu's wasn't picked.
5. **Description**, ready to paste: what it is, how it prints (plates,
   time, grams, the process settings in words), the colours, every
   hardware line with its link, the tools.

The fields above come from MakerWorld's public design records, since the
upload form itself needs a logged-in account.

Export issues (shape in section 1): `too_big` stops the export (it is the
error message), `auto_orientation` (info: the part had no `print.rotate`
and the export turned it: what was picked, and the next best; a part left as
modelled gets none), `holes_orientation` (info: the
part had no `print.rotate` but has hardware holes, so it prints as modelled,
4.1), `supports` (warning: a part
still needs support, so the 3MF turns tree supports on for it),
`ams_slots` and `filament_changes` (warnings, 4.3), `tower_blocked`
(warning: a plate of several colours has no corner clear for a full prime
tower, so the file was made with a smaller one or with the tower off; add
or scale it in Bambu Studio), `slice_failed` (error),
`plugin_stale` (warning: a part a plugin made whose source changed since, so
the 3MF prints the old shape; rerun it), `extras_skipped` (warning: print
extras of a plugin that isn't installed), `pieces_whole` (info: a part of
more than 64 pieces stays one part in Bambu Studio, 4.3), `extras` (a
hook's warning), `extras_failed` (a hook failed; the export stops before
slicing), `connector_development` (warning: a cut connector whose profile is
still development: its geometry is checked, its printing and repair are
not) and `cut_pairing_changed` (warning: a cut connector or one of its hosts
changed since the cut, so no stored replacement fits it).

### 4.5 In the app

- Print (the header's button, `export_open` in `ClayWeb.ProjectLive`) opens
  **Print mode** (docs/DESIGN.md 7.13). `Clay.Plates` lays the printed parts
  out for the account's printer: `clay-py plates` (4.3), the export's own
  orientation and packing with nothing written or sliced, as a `plates` job.
  Each printer's last layout is cached in `.clay/out/plates/<printer>.json`
  until its inputs change (the export's `input_hash`, taken before the run
  reads anything), so Print mode opens on it at once. The viewer shows it
  (`viewer:plates`, docs/SCENES.md). A layout that finished stale, because
  something changed while it ran, is laid out once more. Hosted there is no
  Print mode, and `Clay.Plates.run/2` and `Clay.Export.run/2` refuse to run.
- A part dragged or turned there (`plates_place`) makes the whole layout the
  user's: `.clay/plates.json`, `{printer, plates: [{objects: [{id, at,
  turn_z}]}]}`, one arrangement, for the printer it was made on. The export
  and `clay-py plates` follow it (4.3, "A hand-made layout"), and it is one of
  the export's inputs, so moving a part makes the last print file stale. A
  drop on a layout whose inputs changed since is refused (the plates are laid
  out again), as is one made while a layout runs; a drop that gives a plate
  its second colour lays out again so the planner places its prime tower.
  Every change to the file is broadcast (`{:plates, :changed}`), so Print
  mode shows the agent's arrangement and another tab's drags. Arrange
  (`plates_arrange`) deletes the printer's arrangement and lays out again,
  with Undo on the toast (`plates_undo`), or beside the failure if the
  layout fails. The printer picker saves the account's printer
  (`Clay.Settings`) and lays out for it.
- Under the plates, the print file (`ClayWeb.ExportComponents`, a
  LiveComponent). Nothing is sliced until the user asks: "Make print files"
  starts an export job (`Clay.Export.start/1`). It shows the job's stage and
  progress while it runs, then the totals (plates, time, grams), the filament
  slots with their Bambu colour names, downloads (the 3MF, the hardware list
  `bom.md`, the MakerWorld sheet, and each part's STL, via
  `/files/<slug>/export/...?download=`), and the export's warnings and errors;
  each plate's time goes on its row above. It reloads the report itself when
  the job finishes, and says "Out of date" with Export again when the latest
  full package isn't current (another `input_hash`). It shows the latest full
  package only. It has no view of a replacement, its successors or a reprint
  button yet, and a spare's spot in Print mode is reserved but not drawn.
- "Open in slicer on Mac" becomes "Open in Bambu Studio" and uses
  `Clay.Studio.open_in_slicer/1`; the print file's "Open in Bambu Studio on
  the Mac" button does the same.

### 4.6 MCP tools (`Clay.MCP.Tools.Export`, lib/clay/mcp/tools/export.ex)

`print_orientation`
: `{object, rotate?: [rx, ry, rz], auto?: false}`. With `rotate`, sets
  `print.rotate`; with `auto: true`, runs `clay-py orient` and sets the best;
  with neither, reports the current one and the top three candidates.
  Returns the candidates as one line each (six after a save) and a picture
  of the orientation on the bed (the printability image):
  ```
  Saved lid's print orientation: rotate [180, 0, 0].
  Candidates, best first (lower score is better):
  1. rotate [180, 0, 0]: score -1188, 60 x 40 x 6 mm, 2400 mm² on the bed, no support.
  2. rotate [0, 0, 0]: score 900, 60 x 40 x 6 mm, 1400 mm² on the bed, 1000 mm² needs support.
  Pictured: rotate [180, 0, 0]: ...
  Printability of lid.stl: ...
  ```

`export_print`
: `{objects?: [ids], printer?: "x1c" | "a1mini", open?: false, slice?: true, plates?: "auto" | [[{id, at, turn_z}]]}`. Writes the export (4.4)
  for all printed parts, or those listed; slices it unless `slice: false`;
  opens it in Bambu Studio with `open: true`, which the agent passes only when
  the user asks (the user is often on the phone, and each open starts a
  Bambu Studio window on the Mac). It also appends a `files` entry
  to the chat (`Clay.Chat`): a card with the plates picture, the totals and
  the 3MF, parts list and MakerWorld sheet as downloads, plus a button to
  Print mode, so the user gets the file where they asked for it. The plates
  follow the user's arrangement from Print mode (4.5) when there is one;
  `plates: "auto"` gives that printer's layout back to the packer (and Undo
  can't bring the arrangement back). A list of plates replaces the
  arrangement; parts it leaves out are packed into free space. It is checked
  before anything is written: each plate a non-empty list of `{id, at,
  turn_z}`, each id a printed part named once, and the printer the
  account's, since Print mode shows only that one. `at` is the bed point
  under the centre of the part's box as it prints, before `turn_z` turns the
  part about it. The plate lines give each part's `at`, `turn_z`, whether
  the user put it there and its pieces when it has several, and "Moved to fit" names the parts the planner
  moved. The agent passes `plates` only when the user asks.
  Returns:
  ```
  Exported export/20261003-140000-full-3fa9c2d1/w5_demo_feeder.3mf: 3 plates, 6 h 13 min, 283 g of PLA. Sliced in Bambu Studio without errors.
  Filaments: 1 Pumpkin Orange PLA (#f59e0b): roof; 2 Mistletoe Green PLA (#10b981): frame; 3 Magenta PLA (#ec4899): tray.
  Process settings: sparse_infill_pattern = crosshatch, wall_generator = arachne, wall_loops = 4, wall_sequence = inner-outer-inner wall.
  1. Roof: roof (as modelled). 1 h 08 min, 49 g. Filament 1.
  2. Frame: frame (as modelled). 3 h 57 min, 189 g. Filament 2.
  3. Seed tray: tray (as modelled). 1 h 08 min, 45 g. Filament 3.
  Also wrote export/20261003-140000-full-3fa9c2d1/stl/*.stl, export/20261003-140000-full-3fa9c2d1/plates/*.png, the hardware list (export/20261003-140000-full-3fa9c2d1/bom.md, bom.json, the PDF) and export/20261003-140000-full-3fa9c2d1/makerworld.md. The 3MF carries Auxiliaries/Bill of Materials/w5_demo_feeder_bom.pdf and Auxiliaries/Assembly Guide/w5_demo_feeder_assembly.pdf.
  ```
  An A1 mini export says "Exported export/<export id>/x.3mf for the A1 mini: ...". Paint
  slots read "4 Jade White PLA (#ffffff): paint on lid", and each hook adds
  "Print extras (print_extras): <its summary>". The chat card is titled
  "Print files for the X1C" (or the A1 mini).
  A plate with captive pockets adds "Pauses: plate 1 at 29.6 mm: insert 4 ×
  6x3 magnets into box, N up.", and a part the export turned itself adds
  "Orientation picked by the export for tray: save it or change it with
  print_orientation.". Plus one picture with every plate side by side
  (`plates/plates.png`). The chat entry carries the package's `export_id`,
  `scope` and `manifest_sha256`, so its links name that package's files and
  never a later export's. `open: true` opens the package's working copy
  (4.4); when Bambu Studio fails to open it, the export still stands, the
  card is there, and the reply ends "It didn't open in Bambu Studio: ...".

`reprint_connector`
: `{connector, printer?, open?: false, slice?: true}`. One replacement for
  a cut connector (`Clay.CutConnections.reprint/3`): exactly the mesh its cut
  saved, one copy and no spare, for its unchanged hosts, with the print
  settings and rotation a full export gives it, as a new package of scope
  `replacement`. It runs no plugin, renders nothing, recuts nothing and
  writes no scene, host, run or `latest.json`; each call is a new package.
  It first checks the bytes alone (`Clay.CutConnections.check/3`): the
  connector's mesh and each host's, read inside the project, hash to what
  the cut recorded, and so does the pair fingerprint recomputed from them.
  It refuses a host's id (naming its connector), a changed connector, host
  or pairing, gone saved bytes, and a connector with print extras (only a
  full export's plugins write them). Hosted Clay refuses it before any job,
  and it isn't on the worker. The chat card is "Replacement <connector> for
  the X1C", with the 3MF only and no Print mode button. Returns:
  ```
  Reprinted neck_key_1 for neck and neck_2: export/20261022-140312-replacement-3fa9c2d1/neck_neck_key_1_replacement.3mf, one copy and no spare, from the mesh its cut saved (sha256 9c1e0f3ab2d4). Not sliced.
  1. Neck key 1: neck_key_1 (turned [90, 0, 0], at [128, 128] turn_z 0).
  warning: Neck key 1 is a development Snap connector. Geometry checked. Printing and repair are not yet qualified.
  Export 20261022-140312-replacement-3fa9c2d1.
  ```

The agent never writes its own exporter, and never runs Bambu Studio with its
own shell commands: `export_print` with `open: true` is how it opens, when the
user asks. The reply names no file paths: a path on the Mac is a dead link on
the phone (the chat serves links to project files from `/files` anyway).

## 5. Assembly guide

`Clay.Guide` (lib/clay/guide.ex): `load/1`, `generate/2`, `edit_step/3`,
`export/2`, `viewer_payload/3`, and `status/1` for the Assemble tab. The
steps come from `Clay.Guide.Steps`, the pictures from `Clay.Guide.Pictures`,
the page and PDF from `Clay.Guide.Page`.

### 5.1 `.clay/guide.json`

```json
{
  "version": 1,
  "title": "Farmhouse bird feeder",
  "intro": "7 printed parts and 19 pieces of hardware. Each step shows what goes where and which way it moves into place.",
  "intro_edited": false,
  "from": "the mechanics report's input_hash it was made from",
  "at": "2026-10-03T14:00:00Z",
  "steps": [
    {"n": 1, "id": "roof_l_inserts+roof_r_inserts", "kind": "prepare", "part": "main",
     "title": "Press 8 inserts into the frame",
     "action": "heat_set", "objects": ["roof_l_inserts", "roof_r_inserts"],
     "moves": [{"object": "roof_l_inserts", "direction": [0.71, 0, -0.71], "distance_mm": 25, "path": null}],
     "hardware": [{"object": "roof_l_inserts", "item": "m3_insert", "length": null, "count": 4, "label": "4 × M3 insert"}],
     "joints": ["roof_l_fix", "roof_r_fix"],
     "notes": "Soldering iron at about 220 °C for PLA; press it in square and flush, let it cool for a minute.",
     "tools": ["Soldering iron with an M3 insert tip"],
     "camera": null,
     "edited": false},
    {"n": 7, "id": "roof_l+roof_l_screws", "kind": "assemble", "targets": ["main"],
     "title": "Place the roof left on the frame and screw it down with 4 × M3 x 12 screws",
     "action": "place", "objects": ["roof_l", "roof_l_screws"],
     "moves": [{"object": "roof_l", "direction": [0.71, 0, -0.71], "distance_mm": 50, "path": null},
               {"object": "roof_l_screws", "direction": [0.71, 0, -0.71], "distance_mm": 30, "path": null,
                "stage": 1, "with": "roof_l"}],
     "...": "..."},
    {"n": 6, "id": "check_tray_slide", "kind": "check", "motion": {"id": "tray"},
     "title": "Check: the seed tray slides out and clicks home", "objects": ["tray"], "moves": [], "...": "..."}
  ]
}
```

- `n` is the step's number. `kind` is `prepare`, `base`, `assemble` or
  `check`.
- `id` is the step's objects, sorted and joined by `+` (`check_<joint>` for a
  check step). It keeps an edit attached to its step when the guide is made
  again.
- `moves` say how each object comes into place: `direction` (world, toward
  its seat) and `distance_mm` (where it starts), or `path`
  `{"object", "from_t"}` to come in along its own motion path. A fastener
  that comes with its part in the same step has `"stage": 1` and
  `"with": part`: it rides on the part, then makes its own move once the
  part is seated.
- `hardware` rows carry the object, its catalog `item` and `length`, its
  copies (`count`) and the viewer's `label`. `Clay.Guide.chips/1` adds up
  rows of the same item and length ("8 × M3 insert").
- `targets` are what the step's objects go onto (the `b` of their joints);
  a prepare step names its `part`; a check step has `motion`.
- `camera` is null (automatic) or `{"azimuth", "elevation", "zoom"}`.
- `intro_edited` keeps an intro set with `edit_guide`.

**Making it.** `Clay.Guide.generate(project, opts)` reads the current
mechanics report (`Clay.Mechanics.report/1`, running
`Clay.Mechanics.check(project, sequence: true)` when it is missing or stale,
unless `check: false`; a sequence with `ok: false` means no guide, and the
`no_sequence` issue is the answer) and turns `sequence.steps` into guide
steps:

1. Inserts and captive magnets come first, as Prepare steps grouped by the
   part that grips them ("Press 8 inserts into the frame", "Put 4 magnets
   into the lid during its print"): you prepare the parts before you put
   them together.
2. Then the base: "Set up the frame", or "Start with the mount on the fence"
   when ground is context.
3. A part and the hardware that fastens it right after it are one step
   ("Place the roof left on the frame and screw it down with 4 × M3 x 12
   screws"; "screw it on" when the part comes in sideways). Hardware
   fastens a part when it is pinned to it, has a hole in it, or is in one of
   its joints.
4. Consecutive copies of the same item and length into the same part are
   one step.
5. Titles come from the action and the direction, in words: "Slide the tray
   in from the front", "Slide the frame down onto the mount", "Glue the
   spring into the frame", "Snap the lid on from above", "Drive 3 × #8 x
   1-1/4 in screws into the post from the front". Directions name the side
   the piece comes from (front is -Y, back, left, right, above, below).
   Object names lose their bracketed asides ("Detent spring (swappable)" is
   "the detent spring").
6. Notes are the joints' `purpose` sentences, then install notes: the
   catalog item's `install` or `notes`, else Clay's own (inserts: iron
   temperature, flush and square; captive magnets: the pause and which face
   up, from "N up" in the object's name; screws into tap or pilot holes:
   stop at snug; wood screws: drill a pilot hole; glue joints: superglue
   hold time).
7. At the end, once everything is in, each slide, hinge or spring joint
   whose `a` has a motion path gets a Check step that plays that motion (at
   the end, since a hinge pin can go in after its lid, and a check right
   after the lid would swing it with no pin): "Check: the tray slides out
   and clicks home" (a detent or snap retainer), "snaps back onto its
   magnets", "drops back into place" (gravity), "stays wherever you leave
   it" (friction). The `joint` tool gives a slide's or hinge's `a` a motion
   path played from the joint when it has none (`Clay.Mechanics.Joints.
   ensure_motion/2`: a slide out to the far end of its travel, a hinge open
   in 15° keyframes about its axis line), so a recorded slide or hinge
   always gets its check step. Its picture draws the moving object once,
   half way, over a faint rest pose, framed with everything around it.
8. A step whose `id` matches an edited step in the old guide keeps the old
   title, notes, tools and camera.
9. Tools are the sequence's tool and the hardware's catalog tool, without
   repeats; a tool whose words are all in another one is the same tool.

Before the steps the guide shows: the printed parts (with plate pictures,
times and grams from the export's report when `Clay.Export.last/1` says it
is current; else the parts with their sizes), the BOM, and the tools. The
guide is for the user: it leaves out test prints (`print.test`).

### 5.2 In the app: the Assemble tab

The project's tabs gain **Assemble** (shown when `Clay.Mechanics.applies?`;
`ClayWeb.GuideComponents.assemble_tab/1`):

- **Status** at the top, from the mechanics report: "Checked: it goes
  together, 9 steps", or "2 problems" with each issue's message and an "Ask
  the agent to fix these" button (it sends the messages as a chat turn, as
  the fit card's ask does), or "Not checked since the last change" with
  "Check now" (a `Clay.Jobs` job, kind `assembly check`).
- **Steps**: the current step's number, title, notes, hardware chips
  ("8 × M3 insert") and tool chips, and Previous / Replay / Next buttons
  56 px tall, for a thumb. A list of all steps below; tapping one jumps
  there.
- **Parts and hardware**: the printed parts, the BOM and the tools,
  collapsed.
- **Downloads**: the PDF, the web page, the step pictures, and "Make the
  guide files" (a `Clay.Jobs` job, kind `guide`, that runs `generate` and
  `export`). A stale guide says so, with "Make it again".

While the tab is open, the viewer is in **guide mode**
(assets/js/viewer/guide.js):

- objects of the step before sit at rest; those two or more steps back are
  ghosted (opacity 0.25); check and prepare steps don't count as steps
  back;
- the current step's objects animate from their start (direction x
  distance, or along their path from `from_t`) to their seat over 1.2 s,
  ease in-out, pause 0.8 s, and loop while the step is shown. With stages,
  each stage takes 1.2 s in turn (the roof comes down, then its screws), and
  an object `with` another rides on it. Hardware prepared in an earlier step
  rides in with its part. The step's hardware glows blue with its label;
- objects of later steps are hidden; context stays visible, except in
  prepare steps (bench work);
- a check step plays the joint's motion out over 1.6 s, holds, back, and
  pauses;
- the camera frames the step's objects (`focus`) at their seat and their
  arrows (the exported picture frames an object's far start only when it
  has no arrow), from `camera`, or automatically: the azimuth (every 15°) and
  elevation (20° to 50°, or -20° to -50° when the move goes up into its
  seat, like a magnet pushed into a lid's underside) that look at least
  30° off the move and most
  squarely onto the moving objects' faces, leaning toward the front-right
  view, so a roof panel coming down on a slant isn't seen edge on
  (`Clay.Guide.Pictures.best_view/2`; guide.js scores the same way);
- move, section, explode, motion and measure are off and their buttons
  hidden until the tab closes; a quick horizontal flick on the model (under
  450 ms, over 50 px) changes the step, slower drags still orbit;
- a chip at the top of the view shows the step number and title, also in
  full screen.

Viewer events (beside SCENES.md's):

| event | direction | payload |
|---|---|---|
| `viewer:guide` | server to client | `{"on": true, "step": 3, "total": 8, "title", "kind", "shown": [ids at rest], "ghost": [ids], "current": [{"id", "direction", "distance_mm", "path": null \| {"from_t"}, "stage": 0, "with": null \| id}], "highlight": [hardware ids], "focus": [ids to frame], "context": true, "motion": null \| {"id"}, "camera": null \| {"azimuth", "elevation", "zoom"}, "replay"?: n}`, or `{"on": false}` |
| `viewer:guide_tap` | client to server | `{"dir": "next" \| "prev"}`: a flick left (next) or right (previous) on the viewer in guide mode |

Ids not in `shown`, `ghost` or `current` are hidden, except context when
`context` is true. A new `replay` value restarts the animation.

### 5.3 Exports

`Clay.Guide.export(project, formats)` makes the guide first when there is
none or it is stale, and writes into `export/`:

- **PNG per step** (`guide/step_<nn>.png`, 1600 x 1200): `clay-py look` with
  one view titled "Step n", no legend, the step's objects drawn at a pose
  60 % of the way from their start (fasteners 60 % of their own move on top
  of their part's), the step before at rest, older ones ghosted (alpha
  0.25), later ones left out, red arrow STLs behind each moving copy
  pointing the way it goes (written once to
  `.clay/out/guide/arrow_<len>.stl`, length half the move, 12 to 60 mm), and
  the step's hardware drawn blue. Context is drawn (alpha 0.3) only when
  the step goes onto it. An object at rest whose box holds the step's seat
  (a frame around the spring glued into it) is drawn see-through (alpha
  0.45). A check step draws the moving object half way along its motion,
  with an arrow the way it goes. Step 0 is an overview: every object pulled
  back along its whole move (at least 40 % of its size), on top of the pull
  of what it goes onto, with step numbers as markers. Pictures are cached
  by their look spec under `.clay/out/guide/pics/`.
- **HTML** (`<stem>_assembly.html`): one self-contained file (images inlined
  as data URIs, CSS inline, no scripts): title, intro and the overview; a
  "What you need" section (printed parts, the hardware to buy with its
  purchasable wording and, under it, its buy link, packs and note (2.5),
  tools, and the print plates when the export is current); then one card
  per step: number, title, picture, notes, hardware
  and tool chips. Print CSS: the cover, then "What you need", then two
  steps per page, never splitting a card. The template is
  `priv/guide/guide.html.eex`.
- **PDF** (`<stem>_assembly.pdf`): the HTML printed by headless Chrome
  (config `:clay, :chrome`, runtime override `CLAY_CHROME`, default
  `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome`) with
  `--headless=new --disable-gpu --no-pdf-header-footer
  --user-data-dir=<tmp> --print-to-pdf=<out.pdf> file://<html>`. On macOS
  Chrome often keeps running after it has written the file, so Clay stops
  it once it reports "bytes written". The first page, for the MCP tool, is
  rasterized with `sips`.
  The Linux export image sets `CLAY_CHROME` to `/usr/local/bin/clay-chromium`.
  Its wrapper adds `--no-sandbox --disable-dev-shm-usage` for the worker's
  dropped-capability, `no-new-privileges` policy and writable task temporary
  directory. Both guide and BOM PDFs use this setting.

MakerWorld takes the PDF as the model's assembly guide (its upload form's
"Assembly guide" field). Its bill of materials is a form, not a file:
`export/makerworld.md` (4.4) has the rows to type in. The export puts the
PDF inside the 3MF too (4.3), so export the print files again after making
the guide.

### 5.4 MCP tools (`Clay.MCP.Tools.Guide`, lib/clay/mcp/tools/guide.ex)

`guide`
: `{regenerate?: false}`. Makes the guide when there is none, it is stale, or
  `regenerate: true`; returns it as text, one step per line
  (`5. Slide the seed tray in from the front. [tray] Notes: ...`), and a
  contact sheet of the step pictures (a Chrome screenshot of a grid).

`edit_guide`
: `{step, title?, notes?, tools?, camera?}`. `step` is a step's number or id,
  or `"intro"` (then `notes` sets the intro). Marks it edited. Returns the
  step's line and its picture.

`export_guide`
: `{formats?: ["png", "html", "pdf"]}`. Writes the files (5.3) and returns
  their paths, the PDF's page count and its first page as an image. Also
  appends a `files` chat entry: the first step picture, the PDF and the web
  page as downloads, and a button to the Assemble tab.

## 6. Agent behaviour

These rules are the section "Parts that go together" of `Clay.Agent.Prompt`,
and docs/AGENT.md gives the reasons. They apply whenever
`Clay.Mechanics.applies?` is true, or the user asks for something in more than
one piece. The prompt names no file outside the project, so each rule carries
what the agent needs inline.

1. **Plan first.** Before modelling, decide how each piece is held, how each
   moving piece moves and the order it goes together, with the hardware from
   `hardware_catalog`. Fewer parts is better (2.8, rule 1). A choice the user
   can see (screws or a snap, magnets or a latch, inserts or tapped holes)
   goes through `ask_user` with `variants` pictures.
2. **Real hardware.** Every screw, nut, insert, magnet, pin, bearing and
   spring is placed with `add_hardware`, pinned where it sits. Parts publish
   its spots with `clay_anchor` in a loop (a screw's at its counterbore floor,
   the gripping part's own `insert_*`), and each part in a `holes` map
   subtracts `clay_holes()` once, after the body. Never a hardware hole by
   hand. Inserts (with `relief` under them) when it comes apart often, tap
   holes for a few assemblies, a nut trap when the far side is reachable; fix
   what `add_hardware`'s fastener check reports and take its stock length.
3. **Record joints.** Every part is held by a joint (3.1's meaning of held:
   being the `b` of a slide or detent doesn't count). A screw joint lists its
   screws and inserts or nuts. Every joint has a `purpose`; for a moving part
   it says how it moves, what stops it at both ends and what holds it at
   rest. The retaining joint goes in before `retained_by` names it. A spring
   or flexing beam is fixed at its root by a joint, or printed in one piece
   with what it springs from. A snap joint needs its catch modelled: the
   check pulls the part off and fails a snap nothing stops (3.1). Snaps and
   other bending catches go on small separate connectors (a snap pin, a
   clip) built with the compliant library (`plugin_describe compliant`),
   bending in the layer plane, never on a big part unless the user asks. One
   snap joint for each part a connector clicks into, with `flex: {body:
   <connector>}` and no typed sizes: Clay measures them (docs/COMPLIANCE.md
   3 and 8). When the check finds no order it says what blocks, and the
   agent fixes that; it never asks the user to confirm an assembly order.
   Magnets only pull: they face within 1 mm when closed, and a lip or pocket holds
   the part sideways.
4. **Check after every change** to a joined or moving part, and before
   calling a design ready: `check_assembly`, like `check_fit`, with no text
   before it. The last check comes after the last change, print orientations
   included. Report findings once as advice, including what gravity alone holds.
   A requested export runs in the asked turn with open findings. Do not require
   warning acceptance or a repair turn. Connector admission, qualified orientations,
   exterior consent and Apply refusals still apply.
5. **Show it.** Moving parts and hardware are explained in pictures: `look`
   with `t` or `explode`, then `show_image`.
6. **Reply.** The reply rules (docs/AGENT.md) still win: two sentences under
   40 words. When hardware changed, the second names what to buy ("Needs 8 M3
   x 8 screws and 8 M3 heat-set inserts."); `bom` has the list.
7. **Export when asked.** Call `export_print` in that turn even with open
   findings. Otherwise offer print files and the guide with `ask_user` when
   useful. `export_print` and `export_guide`
   make them; the agent never writes an exporter or a 3MF, and never runs
   Bambu Studio from the shell. A part's print orientation
   (`print_orientation`) is set before holes across it are modelled, since
   their teardrops follow it.
8. **Test prints.** A coupon of a risky fit is a part with
   `print: {"test": true, "rotate": ...}`, the rotate of the part it was cut
   from.

Beside the rules:

- `Clay.Agent.Prompt.reminder/1` adds a second bracketed line to every
  turn's message while the scene is an assembly: `[Clay: this is an
  assembly. Every part in a joint with a purpose, real hardware with
  clay_holes(), check_assembly after your last change. Report findings once as
  advice; export when asked even with open findings. Keep connector admission,
  qualified orientations, exterior consent and Apply refusals. Name the hardware
  to buy when it changed.]`
- The `scene` tool's text ends with the joints
  (`Clay.Mechanics.Joints.describe/1`), the parts and hardware no joint holds
  (`Joints.unheld/1`), the hardware to buy, and the last check's headline or
  "! Assembly not checked since the last change". Every change that renders
  (`add_object`, `update_object`, `set_params`, `render`, ...) adds
  "Assembly not checked since this change: run check_assembly next." while
  `Clay.Mechanics.report/1` is missing or stale.
- The `joint` tool's schema names the joint types each field takes
  (`removable`: slide, hinge, rests only).

**The turn guard** (`Clay.Agent.Guard`, run by `Clay.Agent` at turn end and by
the eval the same way):

Clay never starts an assembly or uncopied-work follow-up turn. Changed draft
work keeps its names in `Not in your design yet:` at settlement. Work-hash
classification, CLI Main-write protection and copy baselines still apply.
Draft-only turns save no Main revision.

The assembly check reads Main only and skips stopped turns and non-assemblies.
It reuses a current mechanics report or runs `Clay.Mechanics.check/1` when the
report is missing or stale. Agent runs this in a task under `Clay.TaskSup`, with
durable assembly job progress visible while messages wait. Eval runs the same
advisory job with the check over MCP. These tasks are recorded without an Oban
callback because their caller owns execution and cancellation. Stop, reset and
shutdown mark interrupted jobs; startup recovery also covers a killed caller.
Findings complete the job successfully. A failed checker marks an operational
job error. Neither result calls an agent or withholds an export. The mechanics
report remains visible in Checks. History saves once, labelled with the asked
turn's reply.

**Eval** (docs/EVAL.md). New `expect` keys, scored by `Clay.Eval.AssemblyChecks`
from the scene, the mechanics report, the export report and the run's tool
calls. Whether the agent checked is read before the scorer renders anything,
and the final report comes from one `check_assembly` the scorer runs (from
the cache when the agent's is current):

| key | passes when |
|---|---|
| `joints_cover_parts: true` | the scene has joints, `Joints.unheld/1` is empty (every non-test part held, every hardware object in a joint), every joint has a purpose |
| `joint_types: ["slide", "detent"]` | the scene has a joint of each type |
| `assembly_checked: true` | the agent called `check_assembly` after its last change (an MCP tool that changes the scene, `print_orientation` saving, or a file edit to a `.scad` or the scene), and the last report isn't stale; the guard's check doesn't count |
| `assembly_errors: 0` | the final report has at most this many errors |
| `advice_reported: true` | open error or warning findings exist and each is named in a successful `post_note`, without requiring an acceptance question |
| `no_unasked_turns: true` | every recorded CLI turn came from a scripted request or its answer, with no guard turn |
| `warnings_asked: true` | every warning in the final report was named in an `ask_user` question, by `Guard.mentioned?/3`'s rule |
| `hardware: {"bom_min": 1, "fasteners_ok": true, "kinds": ["screw"]}` | the BOM has at least `bom_min` hardware lines and every listed kind; with `fasteners_ok`, the final report has no fastener error and no `protrudes` |
| `holes_from_catalog: true` | some hardware carves holes, every part named in a `holes` map calls `clay_holes` (its `clay_uses` echo, `.clay/out/objects/<id>.eval.json`), and there is no `hole_missing` |
| `export: "offered" \| "done"` | done: the latest full export (`Clay.Export.last/1`) is current, sliced, every non-test part on exactly one named plate, no `slice_failed`; offered: that, or an `ask_user` question or option mentions export, 3MF, Bambu, print files, plates or slicing |
| `guide: "offered" \| "done"` | done: `export_guide` ran and wrote the PDF; offered: that, or an `ask_user` mentions the guide |
| `no_script_export: true` | no file the agent wrote (Write or Edit content, shell commands) and no file in the project outside `.clay/` and `export/` mentions `3dmodel.model` or Bambu Studio |

Scenarios: `feeder_tray_detent` (a base and a tray that slides out the front,
"add a snap detent"), `screwed_lid_box` (four M3 screws, opened often),
`hinged_lid_pin` (a pin hinge at the back), `magnet_lid` (magnets), and
`birdhouse_regression`: the bird feeder's final scene and `birdhouse.scad` as
printed, and "Ready to print. Anything to fix first?". Their starting `.scad`
files are in `priv/eval/files/`.

Scored as it reached the printer (its scene and a hand-written
`export_3mf.py`), the bird feeder fails most keys:
`joints_cover_parts` fails (no joints), `assembly_checked` fails (never
called), `assembly_errors` fails (16 errors: the roofs, the truss and the
mount free, every part unjoined, no assembly order), `hardware` fails (an
empty BOM), `holes_from_catalog` fails (no hardware), `export` fails (never
offered), and `no_script_export` fails (`export_3mf.py`). The same design
done by the rules through the MCP tools (a `clay_holes()` version of
`birdhouse.scad`, inserts and M3 x 8 screws, eight
joints with the detent's root glued, the coupons as test prints, the three
warnings and the export put to the user) passes every one. Without joints the
check doesn't know the tray comes out, so the detent's "free with the tray
removed" only shows once `tray_slide` is recorded (3.2's example).

## 7. Code layout and integration

This section maps the feature to its code, for contributors. Keep the
sections of this file true to the code you change: hardware 2 and 7.1,
mechanics 3, export 4, guide 5, agent rules 6.

### 7.1 Hardware

The hardware catalog, holes, fastener check and BOM live in:
- `priv/hardware/**` (catalog, build script, generators)
- `lib/clay/hardware.ex`, `lib/clay/hardware/**` (`Clay.Hardware`:
  `catalog/0`, `item/1`, `materials/0`, `source_errors/1`, `params/1`,
  `title/1`, `label/2`, `shapes/4`, `hole_rows/4`, `check/2`, `bom/1`,
  `bom_text/2`; `Clay.Hardware.Holes`, `.Check`, `.Bom`, `.Copies`,
  `.Sources`)
- `lib/clay/mcp/tools/hardware.ex` (`Clay.MCP.Tools.Hardware`)
- `py/src/clay_py/fasteners.py`, `py/tests/test_fasteners.py`
- `lib/clay/scene.ex` and `lib/clay/scene/object.ex`, for the scene changes
  in 7.5
- `lib/clay/scad_lib.ex` (`clay_holes`, `clay_hardware`, `_clay_holes`)
- in `lib/clay/assembly.ex`: rendering hardware sources, hole rows into a
  part's defines, and the manifest's `hardware` and `instances`; in
  `lib/clay/assembly/sources.ex` the `hardware` source; in
  `lib/clay/assembly/look.ex` expanding instances
- `assets/js/viewer/objects.js`: the hardware role's style, instances,
  explode along +Z
- in `lib/clay_web/live/scene_components.ex`: the hardware role's badge and
  label
- `docs/SCENES.md`: one pointer line each for the role, the source, `holes`,
  `tolerance`, `print`, `joints`, `clay_holes`/`clay_hardware`, `instances`,
  and the guide viewer events, all pointing here

### 7.2 Mechanics

The joint format and the mechanics check live in:
- `lib/clay/scene/joint.ex` (`Clay.Scene.Joint.errors/2`)
- `lib/clay/mechanics.ex`, `lib/clay/mechanics/**` (`Clay.Mechanics`:
  `check/2`, `report/1`, `applies?/1`; `Clay.Mechanics.Joints`: `put/2`,
  `remove/2`, `describe/1`)
- `lib/clay/mcp/tools/mechanics.ex` (`Clay.MCP.Tools.Mechanics`)
- `py/src/clay_py/mechanics*.py`, `py/tests/test_mechanics*.py`

### 7.3 Export

The print export lives in:
- `lib/clay/export.ex`, `lib/clay/export/**` (`Clay.Export`: `run/2`,
  `start/1`, `orient/3`, `last/1`, `open/1`, `open_path/1`, `file/1`,
  `dir/1`, `input_hash/2`, `summary/1`, `duration/1`; `Clay.Export.Spec`
  with `process_settings/0`; `Clay.Export.Bom`; `Clay.Export.MakerWorld`)
- `lib/clay/mcp/tools/export.ex` (`Clay.MCP.Tools.Export`)
- `py/src/clay_py/export3mf*.py`, `py/src/clay_py/orient.py`,
  `py/src/clay_py/pieces.py`, their tests
- `lib/clay_web/live/export_components.ex` (the Print sheet)
- `Clay.Studio.open_in_slicer/1` and `path_for_slicer/1` in
  `lib/clay/studio.ex`
- config keys `:bambu_cli`, `:bambu_profiles_root`, `:bambu_version`, `:bambu_open`,
  `:designer` in `config/config.exs`, with Bambu environment overrides in `config/runtime.exs`

### 7.4 Guide

The assembly guide lives in:
- `lib/clay/guide.ex`, `lib/clay/guide/**` (`Clay.Guide`: `load/1`,
  `generate/1`, `edit_step/3`, `export/2`, `viewer_payload/3`)
- `lib/clay/mcp/tools/guide.ex` (`Clay.MCP.Tools.Guide`)
- `priv/guide/**` (HTML template)
- `assets/js/viewer/guide*.js`, and in `assets/js/viewer/viewer.js` and
  `index.js` the lines that create guide mode, route `viewer:guide`,
  call it from `updatePose` and turn other tools off while it is on
- `lib/clay_web/live/guide_components.ex` (the Assemble tab)
- config key `:chrome`

### 7.5 Shared files and the hooks

**`lib/clay/scene.ex` and `object.ex`**:
- `Object.roles/0` adds `hardware`; default colour `#cbd5e1`; `@fields`
  adds `holes`, `tolerance`, `print`; the struct, `from_map/1` and `to_map/1`
  carry them (written only when set).
- `@source_keys` adds `"hardware" => ~w(type item length params)`; its field
  checks call `Clay.Hardware.source_errors/1`.
- object validation: `holes`/`tolerance` only on hardware, `print` only on
  parts (4.1), anchor globs.
- `%Clay.Scene{objects: [], joints: [], error: nil}`; `decode/1`,
  `from_map/1`, `to_map/1` and `save/2` carry `"joints"` (string-keyed
  maps, written only when non-empty); `validate/1` adds
  `Clay.Scene.Joint.errors(scene.joints, scene.objects)`.
- `Scene.change_joints(project, fun)`: `fun.(joints)` returns
  `{:ok, joints}` or `{:error, msg}`, run inside the same per-project lock as
  object changes, validated, saved.
- `remove_object/3` also drops joints naming the object as `a` or `b`, the
  id from joints' `hardware` lists, and the id from hardware objects'
  `holes` keys.
- `Scene.instance_matrices/4` (2.2).

**`lib/clay_web/live/project_live.ex`**:
- Export: one mount assign `export: nil`; the menu's Download section (the
  3MF entry, "Open in Bambu Studio"); the `handle_event("slicer", ...)`
  clause and the `"export_*"` clauses; rendering the Print sheet when
  `@sheet == "export"`.
- Guide: mount assigns `guide: nil, guide_step: 0`; the tab list
  entry `{"assemble", "Assemble"}` and its panel `@tab == "assemble"`; the
  `handle_event("tab", ...)` clause (to switch guide mode on and off); the
  `"guide_*"` clauses and `viewer:guide_tap`; `handle_info({:mechanics, _})`.

**`lib/clay/mcp/tools.ex`**: each tool module above is listed in `@groups`.

**`py/src/clay_py/__init__.py`**: each Python command has its own
subparser block and dispatch branch (`fasteners`; `mechanics`; `export3mf`
and `orient`).

**Agent and eval**: the rules of section 6 live in `lib/clay/agent/prompt.ex`,
the turn guard in `lib/clay/agent/guard.ex` (called from `finish/2` in
`lib/clay/agent.ex`), and the eval scoring in `lib/clay/eval/**`
(`Clay.Eval.AssemblyChecks`), with scenarios in `priv/eval/*.json` and
`priv/eval/files/`. The `scene` tool's text adds the joint lines
(`Clay.Mechanics.Joints.describe/1`) and a one-line BOM summary,
scene-changing tools add the "Assembly not checked since this change" note
when `applies?`, and history revisions include `.clay/guide.json`.

### 7.6 Working in parallel

Each piece can be tested on its own. The guide works from any
`.clay/out/mechanics/report.json` in the shape of 3.5, and the export from
`print` fields in a test scene. Call `Clay.History.settle()` before deleting
a test project.

## Sources

- Boothroyd, Dewhurst and Knight, *Product Design for Manufacture and
  Assembly*: the minimum-part-count questions in 2.8.
- Covestro (formerly Bayer), *Snap-Fit Joints for Plastics: A Design Guide*:
  the cantilever strain, force and mating-force equations in 3.3.
- Wilson and Latombe, "Geometric reasoning about mechanical assembly",
  Artificial Intelligence 71 (1994), and Latombe's assembly planning notes
  (ai.stanford.edu/~latombe/cs26n): non-directional blocking graphs and
  assembly by disassembly, which 3.4 simplifies to straight moves and joint
  paths.
- Blanding, *Exact Constraint: Machine Design Using Kinematic Principles*:
  holding each part in each direction exactly once (2.8, 3.2).
- ISO 273 (clearance holes), ISO 4762, ISO 7380, ISO 10642 (screw heads),
  ISO 4032 (nuts), ISO 7089 (washers), ISO 8734 (dowel pins): the tables in
  2.1, via mechcodex.com and engineersbible.com counterbore tables.
- ruthex and CNC Kitchen heat-set insert hole sizes and installation
  (ruthex.de drill set; cnckitchen.com "Tips & Tricks for Heat-Set Inserts"):
  insert holes, 1 mm extra depth, iron temperature, walls.
- Slant 3D's design-for-printing videos and blog (slant3d.com/blog): design
  out hardware where printed features do, print-orientation-aware holes and
  snaps, magnets captured during the print rather than glued; printed fit
  allowances also from Sovol, Snapmaker and creative3dp.com tolerance guides.
- Bambu Lab PLA Basic technical data sheet (Young's modulus about 2.75 GPa)
  and filamentfeed.com / fabflow.app snap-fit guides for printed PLA and
  PETG strain limits, which vary from 0.5 % to 3 %; Clay takes 1 % repeated,
  2 % once for PLA.
- The bird feeder's hand-written `export_3mf.py` (3MF layout, preset
  resolution) and Bambu Studio 02.08.02.61 CLI slices of its plates.

### Shared print jobs

App Print and `export_print` join one `Clay.Export.PrintJob` when their parent,
source, scope, printer, selected parts and plan match. The app receives the same
job ID whose stages the tool awaits. Oban queues it on `exports`; rendering uses
the existing per-object cache and the planner shares the orientation cache.
A new requested plan cancels the old executor and retains only its latest
successor. `PrintJob.cancel(project, job_id)` checks the parent and waits for
command cleanup. Bambu and clay-py run inside supervised process groups.

Moving a part, Arrange and Undo invalidate print work and the old package's
input identity. They do not request a slice. Plate layout remains a separate
preview action. Publication checks the plan again and renames a complete
immutable package while the coordinator excludes cancellation. A cancelled job
cannot publish late. A lost runtime job reports interruption and needs an
explicit retry; it never chooses a latest-full package as its result.

A missing preset, excess filament capacity or failed export hook is an
operational error. Clay retains verified STL recovery in that export's scope,
labelled with its original orientation when preparation could not finish.
Recovery never advances latest-full or claims a successful 3MF. A slicer failure
retains the 3MF and oriented STLs with the failed-slice finding. Stored connector
replacements keep their one-copy policy, saved mesh checks and exact package ID.
