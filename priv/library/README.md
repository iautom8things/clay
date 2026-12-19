# Library

Parametric models of the things a part holds (fixtures) and the things it
mounts to (context). A scene uses one through a `library` source:

```json
{"type": "library", "name": "tape_measure", "params": {"width": 80, "height": 85, "depth": 40}}
```

## Conventions

- Millimetres, Z up. Each model sits on z = 0 in the pose it rests in, centred
  in XY on its bounding box. The tape measure is the one exception: it's centred
  on its case, so `width`, `depth` and `height` are exactly the pocket around it.
- Long tools lie along X. Walls and panels face the room toward -Y, with the
  wall behind them at +Y.
- Parameters are all numbers. Toggles use 1 for on and 0 for off.
- Every model renders watertight with `openscad --backend=manifold` in well
  under a second. Negative space is computed from these meshes.
- Context models echo `clay_anchor` frames to pin parts to.

## Fixtures

| model | pose | key parameters |
|---|---|---|
| `tape_measure` | standing, blade exits +X, clip on +Y | `width` 80, `height` 85, `depth` 40, `blade_width` 28.6, `clip` 1 |
| `speed_square` | standing on its fence, plate in XZ | `leg` 177.8 (7 in), `fence_width` 29.5, `fence_thickness` 4.5 (measured on the user's square), `thickness` 4 |
| `combination_square` | on the side of its head | `blade_length` 304.8 (12 in), `head_length` 100, `head_height` 65, `head_position` 110 |
| `steel_ruler` | flat | `length` 610, `width` 30, `thickness` 1.2, `hole_d` 6 |
| `t_square_ruler` | on its flat face, head at -X | `head_width` 98, `head_height` 30.5, `blade_width` 38, `blade_thickness` 3 (the user's T ruler), `blade_length` 254 |
| `cordless_drill` | standing on its battery, chuck +X | `chuck_d` 44, `grip_width`/`grip_depth`/`grip_height` 36/52/90, `battery_length`/`width`/`height` 115/78/60 |
| `screwdriver` | lying, handle on z = 0 | `handle_length` 100, `handle_d` 32, `shaft_length` 100, `shaft_d` 6 |
| `chisel` | lying, flat back down | `blade_width` 19, `blade_length` 110, `handle_length` 115, `handle_d` 30 |
| `pliers` | closed, flat | `length` 200, `width` 48, `thickness` 12 |
| `utility_knife` | on its side, nose +X | `length` 160, `height` 38, `thickness` 19, `blade_out` 0 (retracted) |
| `pencil` | carpenter's pencil, flat | `length` 178, `width` 13, `thickness` 7, `sharpened` 22 |
| `hex_key_set` | folding set on its side plate | `length` 110, `height` 30, `thickness` 28, `key_count` 8 |
| `track_saw_guide_rail_end` | flat, rib up | `width` 185, `thickness` 5, `rib_width`/`rib_height` 15/8, `rib_offset` 60. A typical Festool-style profile, so measure your rail. |
| `track_saw_square` | the user's GOINGMAKE rail square, face down, head at -X | `head_width`/`head_height`/`head_thickness` 110/31.56/8.42, `bar_length`/`bar_height` 150/11.52, `bar_offset` 16.93, `blade_width` 56.55 (all measured), `blade_length` 621, `blade_thickness` 11.09 (the thick core, derived from the measured 19.51 rail depth) |
| `pocket_edge_ruler` | the user's L-shaped edge ruler, on its blade | `length` 70, `width` 40, `foot_height` 40, `thickness` 3.25 (measured) |

## Context

| model | pose | key parameters |
|---|---|---|
| `french_cleat_rail` | the user's wall rail, bevel falling toward the wall | `thickness` 19.05, `rail_height` 88.9, `length` 600, `upper_rail` 1, `gap` 21, `hook_rise` 12.45 |
| `plywood_panel` | upright | `width` 600, `height` 600, `thickness` 19.05 |
| `pegboard` | upright | `hole_d` 6.35 on `pitch` 25.4, `thickness` 6.35, `width`/`height` 600. Holes are never undersized, so a peg at the nominal size doesn't read as a collision. A full 4 x 8 ft sheet renders in about 2 s. |

The cleat gap: the user measured 21 mm from the top of a hook seated on a rail
to the underside of the rail above. That hook top sits 12.45 mm above the
rail's top edge, so the clear space
between the rails is 33.45 mm. The rail's anchors are `seat` (the bottom of the
V, at the wall), `top` (its top edge) and `above` (the underside of the rail
above). Pin a hanging part to `seat`. In that frame the wall is y = 0 and the
room is -Y, the same convention `french_cleat_gridfinity.scad` uses, so its
bracket pins there with `translate [0, 0, 31.5]` and leaves exactly 21 mm to
the rail above. To model the mating cleat on the back of a panel, use the rail with
`upper_rail` = 0, rotated `[180, 0, 0]`.

`plywood_panel` echoes `front` (the middle of its front face). `pegboard`
echoes `hole` (the front of the hole nearest the centre).

## Adding a model

1. Write `<name>.scad`. Start it with `// title:`, `// role:` (`fixture` or
   `context`) and `// description:` lines. The description is one sentence the
   user reads in the phone's library; put the pose, anchors and what was
   measured in a `// notes:` line, which only the agent sees. Define `module <name>(` with one
   numeric parameter per line and a comment line above each one, then call
   `<name>();` at the bottom so the file previews on its own. `use` ignores that
   call.
2. Keep repeated features in one polygon or polyhedron.
3. Run `python3 priv/library/build_index.py` to regenerate `index.json`.
4. Render it with `openscad --backend=manifold` and check that the mesh is
   watertight.
