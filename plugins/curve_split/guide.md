Use it for:
- Cutting a piece off a figure, a scan or any organic part along its natural seam: an arm at
  the shoulder, a head at the neck, a leg, a tail, a hat. The pieces print without supports
  under the arm, and a tapered plug lines them up when they are glued back.
- Not for straight cuts that make a part fit the printer: that is `split` (Split to fit), with
  dowels. Not for colours: that is print_extras.

Best practice:
- Mark the piece with seeds: one point on it is usually enough (`{"at": [x, y, z]}`, from a
  `look` render and the object's box, in the part's own frame). The cut follows the creases
  round the part that point belongs to. Add `"keep": true` points on what must stay when the
  cut reaches too far, and a second point on a neighbouring part (a sleeve, a collar) to take
  it as well.
- Run with `plan: true` first, show `plan.png` with `ask_user` ("Cut the arm off here, with a
  4 mm plug?"), then run it for real.
- Keep `fill: bulge` (the default): the plug makes the glue joint strong and only fits one
  way. Use `planar` when a plug has no room, or when the user wants a flat cut.
- Leave height, area and tolerance at 0: they take the most the material allows, and the
  printer's measured slip fit.

Params that matter:
- `seeds` or `curve`: exactly one marks the piece. A `curve` is closed loops of points on the
  surface (3 to 128 each); far-apart points are joined along creases. With a curve, seeds only
  say which side is the piece (otherwise the smaller side is).
- `fill`: `bulge` (plug and socket) or `planar` (flat, glued).
- `plug_on`: `piece` or `rest` when the user says where the plug goes; `auto` picks the side
  with room for the bigger plug.
- `fit`: `press` for a push fit (glue optional), `free` for a loose one; `tolerance` for an
  exact gap in mm.
- `height`, `taper`, `area`: only when the user asks for a size.

Caveats:
- AI meshes fuse where parts touch: an arm resting on the body is one solid with it. The cut
  frees the piece all the way round, so a hand on a thigh gets its own small glued cut. The
  summary says how many; `data.seams` lists them, `added: true` for ones a curve didn't draw.
- The piece must slide off in one straight line. When it can't (it hooks round the rest), the
  run refuses: "This piece can't slide off in a straight line". Cut it lower, or cut the
  hooking part off first.
- A thin or narrow piece has no room for a plug: "No room for a plug: ... Planar fill glues
  flat." The middle names what stops it: the cut's width or depth, the room for the plug's flat
  seat, or the socket's walls. Rerun with `fill: planar`. A forearm fused to the body along its
  side is such a piece (seen along the pull its cut is a strip); a seed on the sleeve as well
  takes the whole arm off at the shoulder, with a plug.
- "The cut would poke out of ... here": the cut surface can't stay inside the part along that
  seam. Move the curve, or mark a bigger or smaller piece.
- A refusal ends with its code and up to three of the spots the panel marks, "(hooked, marked
  at [x, y, z] in the part's own frame)": "here" and "the marked spot" are those points.
- The cut needs a closed part: repair a scan first. Seeds more than 5 mm off the surface are
  refused.
- Paint doesn't follow the cut yet: a painted part warns, and its pieces need painting again.

After it runs:
- `check_assembly`: the glue joint should pass with a straight exit.
- Piece 2 is `<id>_2`, printed in the orientation the run picked: the cut faces never go on
  the bed, so the plug doesn't stand on its tip.
- When the source changes, `rerun` the object: seeds and curves are points in the part's frame
  and follow the new surface.
