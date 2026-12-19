Use it for
- Parts you write in OpenSCAD that need threads, screws, nuts, a print-in-place hinge, snap pins or joiners, a knurled grip, rounded edges, a PCO-1881 bottle cap or neck, or gears.
- Not for a catalog screw going into a part: add_hardware with the `thread` hole (M3 to M12, e.g. {"knob": "thread"}) models that thread for you and the fastener check counts it. Named threads (BSPP G1/2, US garden hose GHT, UNC by name): threadlib. Tapered NPT pipe threads stay here: npt_threaded_rod. A mesh or scan: the texture plugin (knurl) or the thread plugin.

Best practice
- Start the file with the includes it needs, then Clay's library and the user's measured slop, once:
  include <BOSL2/std.scad>
  include <BOSL2/threading.scad>   // or screws.scad, hinges.scad, joiners.scad, gears.scad, bottlecaps.scad
  include <.clay/clay.scad>
  $slop = clay_fit("slop");
- Facets from size, never a global $fn: `$fa = 4; $fs = 0.4;` (0.4 is the nozzle).
- Internal threads already get 4 * $slop of clearance (0.6 mm on the diameter at the default 0.15). Don't add your own on top; if a thread binds, the tolerance plugin measures the user's slop.
- Threads print best from M5 up with the axis vertical. A thread lying down: `teardrop = true` (points +Y; rotate it to print up). Bevel both ends of external threads (`bevel = true`) so they start clean.
- Knurl: `cyl(..., texture = "diamonds", tex_size = [3, 3], tex_depth = 0.6, tex_inset = true)`, then chamfer the rims with `chamfer_cylinder_mask`. "ribs" is a straight knurl. Never `chamfer=` or `rounding=` on a textured cyl: its end caps bulge 0.4 mm, so the bottom isn't flat.
- Print-in-place hinge: `in_place = true`, 0.4 mm between leaves, 0.3 mm between knuckles, knuckle_diam 2 x leaf thickness, offset = knuckle radius + 1.2, and pin_diam (the interlocking cones) 2.5 mm under knuckle_diam: BOSL2's default (1 under) leaves 0.5 mm walls. A bigger knuckle on 3 mm leaves fuses the leaves into one body. Print it flat, leaves down; printability must count 2 bodies.
- Subtract with `diff()` and `tag("remove")` (or plain difference()) once, after the body.

Params that matter
- Thread: d and pitch (ISO coarse: M3 0.5, M4 0.7, M5 0.8, M6 1.0, M8 1.25, M10 1.5, M12 1.75), length, internal.
- screw()/screw_hole()/nut() take a spec string: "M8", "M8x1" (fine), "#8-32", "1/4-20".
- Gears: `mod` (tooth size, mm), teeth; meshing gears share mod; `gear_dist()` spaces them.

Caveats
- Every include costs time on every render: std.scad 0.14 s, all six feature files 0.22 s. Include only what the part uses.
- `use <BOSL2/...>` doesn't work: BOSL2 needs its top-level variables. Always `include`.
- minkowski() over a textured or threaded body is the one real trap: the knob above took 246 s that way and came out with open edges. Round with cuboid(rounding=), cyl(rounding=), offset_sweep or masks instead.
- A global `$fn = 128` doubles the triangles of a thread (24,692 against 12,152) for no printable gain.
- PLA threads under M5 strip easily; prefer an insert or a nut there.
- The export reads an external thread's flanks as overhang and turns tree supports on, which ruins the thread. Print a threaded part with its axis vertical, then `plugin_run` print_extras with `settings: {"enable_support": "0"}` on it.

Measured on Clay's OpenSCAD 2026.09.29, manifold, median of 3 renders (s, triangles; all closed and manifold):

| idiom | s | triangles |
|---|---|---|
| no library (baseline) | 0.07 | 12 |
| include std.scad only | 0.21 | 12 |
| include std + 5 feature files | 0.29 | 12 |
| M8 x 30 threaded_rod | 0.39 | 12,152 |
| M8 threaded_nut | 0.35 | 3,360 |
| screw("M8", socket head, 25) | 0.65 | 10,808 |
| block with screw_hole("M8", thread=true) | 0.41 | 6,728 |
| knurled 35 mm knob, M8 thread | 0.57 | 10,214 |
| print-in-place hinge, 7 knuckles | 0.42 | 7,546 |
| snap pin and socket block | 0.38 | 4,900 |
| joiner | 0.25 | 196 |
| rounded box and offset_sweep plate | 0.76 | 3,282 |
| PCO-1881 cap and neck | 1.00 | 110,992 |
| two spur gears | 0.47 | 4,008 |
| M12 x 60 thread in a block | 0.58 | 24,606 |
| knurled grip 60 x 100 mm, 1.5 mm knurl | 1.84 | 68,040 |
| L bracket rounded by minkowski | 0.60 | 6,332 |
| same rounded by offset3d | 0.75 | 6,520 |
| same with cuboid(rounding=) | 0.47 | 2,052 |
| knurled threaded knob, minkowski r 0.5 | 246 (over 5 s: use masks) | 70,318 |

After it runs
- render, then look at a section (look with a section through the thread or knuckle) before you call it done.
- printability for overhangs: a horizontal thread without teardrop, a hinge printed on its side.
- Tell the user the slop in use (`clay_fit("slop")`) and that the tolerance plugin can measure theirs if a thread binds or wobbles.
