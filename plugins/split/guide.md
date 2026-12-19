Use it for
- "split this so it fits the A1 mini", "it's too big for the printer", "cut it in half with dowels", "make it into tiles with jigsaw joints": a functional part, plate or scan bigger than the printer.
- Try print_orientation first: a part that fits diagonally or standing up needs no cut. This plugin refuses a part that already fits and says so.
- Decor, figures and scans whose exact size doesn't matter can shrink instead: fit_bed.
- A part you are still writing in OpenSCAD can also be modelled as pieces from the start; use split for finished parts, meshes and scans.

Best practice (the defaults do this; keep them unless the user asks)
- Fewest pieces. Auto cuts are axis-aligned, in whole millimetres, and land where the section is small, simple and solid: away from hardware, holes, pockets and steps, and never through hardware.
- Dowels for strength and alignment, glued: the largest of 3 to 6 mm under a third of the section's thickness, about 5 diameters long, two per cut plus one per 60 mm, as far in from the edges as they can go. A section too thin for a 3 mm dowel gets 1.75 mm filament pins instead, with a warning.
- Flat plates (a sheet, a panel, a baseplate): connector "puzzle" (jigsaw tabs) or "dovetail". Both stay inside the plate's thickness and print flat. Tabs shrink, or move to the other piece, until each piece still fits.
- Pieces print with a cut face on the bed when they are stocky; a long piece lies flat so its layers run along it, and its dowel holes are cut as teardrops so they print round. A piece with hardware holes keeps the part's own print orientation, since its teardrops were cut for it.
- When the user didn't say where to cut, run it first with plan: true and show the picture with ask_user ("Cut here, into 3 pieces with 4 dowels?"), then run it for real.

Params that matter
- printer: a1mini when the user says A1 mini, the small printer or the family printer; x1c otherwise.
- cuts: only when the user names a place: [{"axis": "x", "at": 120}]; a slanted cut is {"point": [x, y, z], "normal": [x, y, z]}. Positions are in the object's own frame (scene shows its box). Explicit cuts cut every piece they cross.
- connector: dowel (default), pin (no dowels at hand, or thin parts), dovetail or puzzle (plates), magnet (mirrored cylindrical blind magnet pockets on both halves, e.g. 6x2 or 8x3 mm), pentagon (self-aligning anti-rotation keyed 5-sided peg and socket), none (glue only).
- magnet: preset (auto, magnet_6x2, magnet_6x3, magnet_8x3, magnet_10x2, magnet_10x3, magnet_12x3) or custom magnet_diameter / magnet_depth / clearance.
- peg_size / peg_height / clearance: optional sizing for connector pentagon.
- dowel: a fixed size when the user owns one ("I have 5 mm dowels": dowel_5).
- fit: slip when the user wants to take it apart, else press.

Caveats
- The input must be closed: a scan that isn't fails with "run repair first". Repair, then split.
- Auto cuts are straight and axis-aligned; a diagonal part may need more pieces than a slanted cut would. Pass cuts for that.
- A hardware copy that ends up in piece 2 keeps its holes key on piece 1, so the fastener check may name the wrong piece; joints whose hardware moved are repointed to the new piece.
- Every cut is a "glue" joint whose purpose names its dowels; the dowels grip both pieces through their press holes, so they move with them.

After it runs
- Look at the picture. In the reply, say how many pieces and their largest size, then name the dowels to buy in the second sentence ("You need 4 x 6 x 30 mm dowel pins and wood glue or CA").
- The pieces are an assembly now: run check_assembly.
- export_print puts the pieces on plates; pass printer "a1mini" when they were cut for the A1 mini.
- When the source changes (an edited .scad or new sliders), the pieces go stale: plugin_run {"rerun": "<id>"} cuts again; revert takes the split back out.
