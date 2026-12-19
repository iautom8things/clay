Use it for
- "make a gridfinity baseplate for this 412 x 297 drawer", "fill the drawer with a gridfinity grid", "baseplate with magnets for the A1 mini". It plans whole 42 mm cells, pads them out to the drawer walls and cuts the plate into tiles that fit the printer, joined by GridFlock's puzzle tabs.
- Bins: Clay's own `gridfinity_bin` template (new_part template gridfinity_bin) for bins that hold traced or modelled tools; it sizes itself with units_x = 0 and units_y = 0. For other bin shapes, include kennetek's modules (plugin_describe gridfinity).
- Labels for the bins: plugins_search "gridfinity label".

Best practice
- Ask for the drawer's inside at its narrowest (drawers taper, and runners stick in), width then depth, in mm. Pass it as measured: the plugin takes the 1 mm clearance off itself. Don't subtract anything.
- The printer the user prints on: x1c (default, 244 mm usable) or a1mini (168 mm usable, "the small printer", "the family printer"). Tiles per printer for a 412 x 297 drawer: 4 on the X1C (largest 227 x 212 mm), 9 on the A1 mini.
- Leave padding center and spacers fill: the leftover space goes into the edge tiles, half each side, so the plate sits snug with nothing loose.
- Magnets only when the user wants bins to stay put (a toolbox that moves, a drawer that slams). They cost 4 magnets per cell, 6 x 2 mm discs; the summary says how many to buy.
- Puzzle tabs are tight on purpose: tap them home with a mallet. If the user says they're too tight, rerun with puzzle_fit 0.5.

Params that matter
- drawer: [width, depth] inside, mm. drawer_height when the user gives it: the summary then says how tall a bin fits.
- printer, magnets (0/1).
- style: plain (default), magnets (same as magnets 1), screws (countersunk holes for M3 or #6 flat head screws into the drawer floor, at the plate's and each tile's corner intersections), weighted (kennetek's 11 mm weighted plate for a desk; it has no puzzle tabs, so the tiles only butt together).
- padding: corner puts the grid in the front left corner and all the padding at the back and right, which leaves one strip wide enough for half-width bins when the leftover is over 21 mm (the warnings say so).
- spacers separate: padding printed as its own strips with tabs; strips under 5 mm become clearance instead.
- connectors none: tiles that just butt together (a drawer whose walls hold them).

Caveats
- Units are whole cells: floor((width - clearance) / 42). A 412 x 297 drawer gets 9 x 7 cells with 33 x 2 mm of padding.
- Tile shapes come from GridFlock's planner: it keeps tiles about equal and staggers the rows of neighbouring columns so four corners never meet, which is why some tiles differ in depth.
- Each tile is its own .scad in the project (baseplate_r1c1.scad ...). Its sliders (puzzle fit, magnet pocket size) change that tile only; for the whole plate, plugin_run again.
- The drawer is added as a context box (id drawer) so check_fit can see the plate fits; it is never printed.

After it runs
- Look at the picture: the tiles should fill the drawer with an even margin.
- check_fit on the tiles and the drawer: no interference (the tiles touch the drawer's floor, nothing else).
- check_assembly: each tile rests in the drawer, so each is a gravity-only warning (a tile rocking on a seam falls back flat, which counts as gravity too), and one may be called loose at a seam: GridFlock's tabs are modelled with 0.15 to 0.25 mm of play and print tight. That is how a baseplate sits. Put it to the user in one ask_user right after the check, naming the tiles ("The tiles rest loose in the drawer and lock at their puzzle seams", options "Keep them loose", "Glue them down"). Don't add joints, glue or screws and don't change the tiles for it.
- export_print puts each big tile on a plate of its own. Tell the user the tile count, which tile goes where (the 3MF names each plate after its tile, r1c1 at the front left), and what to buy.
