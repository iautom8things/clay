# Templates

Complete part sources for the parts printed most, with the fiddly base done
right once. `Clay.Templates.create/4` (the `new_part` tool, "New printed part"
on the phone) copies one to `<id>.scad` in the project, and from then on it's
the user's file. The contract is `docs/TEMPLATES.md`.

| template | what it makes | anchors |
|---|---|---|
| `cleat_holder` | a block on a back plate that hangs on the French cleat wall | `seat`, `pocket` |
| `gridfinity_bin` | a gridfinity bin: solid with pockets when it holds something, open otherwise | `pocket`, `top` |
| `shadow_board` | a flat board sized around its tools, optionally with a cleat hook on the back | `pocket`, `seat` with `cleat = 1` |
| `drawer_insert` | a tray with pockets, low walls and the tools' names on the floor | `pocket` |
| `hook` | a J hook on a cleat back plate | `seat`, `pocket` |
| `laser_box` | a finger-jointed laser-cut box, a part per panel, optional lid | `front`, `back`, `left`, `right`, `lid` |
| `laser_kerf_coupon` | a laser test strip: measures the kerf and the slot fits | none |

## The cleat wall

The cleat templates share one profile, based on a common printed French cleat
bracket: a 45° wedge that drops into the V
between the rail's bevel and the wall, a pocket 19.05 + 0.45 mm deep for the
3/4 in wood, a 12 mm band above the wedge, and a lock tongue as deep as the
wood reaching up to 0.5 mm under the rail above. The hook has a 12 mm wall in
front of the wood; the holder's is 6 mm (`plate_t`), which its 100 mm width makes
up for. `gap_above` (21 mm) is measured
from a hook top 12.45 mm above the rail's top edge, the same numbers as the
library's `french_cleat_rail`, so the rail above sits 52.5 mm above the `seat`.
Each template's `seat` anchor is the bottom of that V at the wall, in the
rail's seat convention (wall y = 0, room -Y, up +Z): `pin` the part with
`at: "seat"` onto the rail's `seat`, and it hangs. The mate is kept, so it
stays hung when `plate_drop` (or a shadow board growing) moves the seat.

## Pockets

Every template carves `for (id = holds) clay_negative(id);`. The flat ones
(bin, board, insert) also carry each tool's outline straight up through the top
face from its lowest point (`projection()` of the negative), so a tool thinner
than the pocket still lifts out without a motion, and they read `clay_box(id)`
for finger notches, labels and the board's auto size. Their `pocket` anchor is
the pocket floor, so a tool pinned there sits at `pocket_depth`.

A wall thinner than `min_wall` (1.6 mm) between two outlines wouldn't print,
so those outlines merge into one pocket: a closing of all of them, cut down to
the shallower tool's floor. Nothing shrinks, so every pocket keeps its tool's
clearance. A finger scoop or notch points away from the other tools (along its
tool when there's no room across) and stays `min_wall` clear of their pockets
and of the scoops before it. The insert's labels take a side with room first,
and their strokes thicken to `min_wall`.

A gridfinity bin's pockets are as deep as its tallest tool when that's deeper
than `pocket_depth`, and the bin grows past `height_units` to fit, so no tool
stands above its top unless `proud` allows it. The render's echo says when it
grew. With `units_x` and `units_y` at 0 (the default) it also picks its width
and depth: the fewest whole units around its tools, their clearance, scoops and
`min_wall`, centred on them; the echo says the size.

## Adding one

1. Write `<name>.scad`: `// title:` and `// description:` lines (plus
   `// notes:` for the agent: frame, anchors, print orientation, and
   `// hold_motion: lift` when held tools come out straight up, as from the
   cleat holder's block),
   `include <.clay/clay.scad>`, a `holds = [];` line, and every dimension as a
   commented customizer parameter under a `/* [Group] */`, before
   `/* [Hidden] */`. Toggles are 1 or 0. Repeated features go in one polygon or
   polyhedron.
   A laser template draws 2D on `clay_cut()`, `clay_engrave()` and
   `clay_score()` and adds `// laser: <material>`, and `// panels:` when it
   makes several parts (docs/TEMPLATES.md, docs/LASER.md 8).
2. Check its defaults: under 2 s with `openscad --backend=manifold`,
   watertight, flat on z = 0. To render outside a project, put a copy beside a
   `.clay/clay.scad` (any project's, or the stub in `build_index.py`).
3. Run `python3 priv/templates/build_index.py --images` to rebuild `index.json`
   and the card pictures (`<name>.png`, the defaults on a ghost rail when the
   template has a `seat`). Without `--images` it only rewrites `index.json`.
