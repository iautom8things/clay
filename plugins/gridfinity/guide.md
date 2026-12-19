Use it for
- A gridfinity bin the gridfinity_bin template doesn't cover: compartments and dividers, label tabs, round sockets, half-grid feet, kennetek's magnet and screw hole styles. Write a .scad that includes kennetek's modules (below).
- Don't use it for these, which have something better:
  - Bins holding traced or modelled tools: new_part with template gridfinity_bin. It is Clay's own (anchors, holds, pockets, finger scoops, auto size) and sits in the same baseplates.
  - A baseplate for a drawer: plugin_run gridfinity_baseplate. It does the drawer arithmetic and tiles for the printer, and it writes GridFlock .scad files for you.
  - Labels: plugin_run gridfinity_label.

Best practice
- Include standard.scad first, then `use` the module files, exactly as in the snippets. The library is on OpenSCAD's path, so no relative paths.
- Heights in gridfinity units: fromGridfinityUnits(u) is 7u mm from the bottom of the feet to the top of the wall; the stacking lip adds about 3.5 mm above that. Stock heights are 2, 3 and 6 units.
- Magnet holes only when the user wants them: bundle_hole_options(magnet_hole = true) makes 6.5 x 2.4 mm pockets for 6 x 2 mm magnets; crush_ribs = true holds them without glue.
- Renders take well under a second with the manifold backend. Bins print as modelled, feet down, no supports.

Params that matter (kennetek 2.0.0, src/core)
- new_bin(grid_size = [x, y], height_mm, fill_height = 0, include_lip = true, hole_options = bundle_hole_options(), only_corners = false, thumbscrew = false, grid_dimensions = [42, 42]).
- bin_render(bin) { cutters }: cuts its children from the bin's infill. Inside it:
  - bin_subdivide(bin, [nx, ny]) { ... } repeats its child once per compartment; cut_compartment_auto(cgs(), style_tab, tab_top_left_only, scoop_percent) cuts a compartment with a label tab (style_tab 0 full, 1 auto, 2 left, 3 centre, 4 right, 5 none) and a scoop (0 to 1).
  - bin_translate(bin, [u, v]) moves to grid position [u, v] (in units, [0, 0] the front left corner, fractions allowed); compartment_cutter([w, d, depth], scoop_percent, tab_width, tab_angle, center_top) and cut_chamfered_cylinder(radius, depth, chamfer) cut there. cgs(size = [1, 1], height = 0) is the size of that many grid cells of the current compartment less the dividers; cgs().z is the usable depth.
- Dividers: cgs() takes d_div / 2 off each compartment, so kennetek's dividers come out 0.6 mm thick, which printability flags. Shrink each cutter by `divider - 0.6` for a 1.2 mm or thicker wall, as in this bin (3 x 2 units, 3 units tall, six compartments with full-width label tabs; renders in 0.2 s, closed, prints as modelled):
  ```
  include <.clay/clay.scad>
  include <gridfinity-rebuilt-openscad/src/core/standard.scad>
  use <gridfinity-rebuilt-openscad/src/core/gridfinity-rebuilt-utility.scad>
  use <gridfinity-rebuilt-openscad/src/core/gridfinity-rebuilt-holes.scad>
  use <gridfinity-rebuilt-openscad/src/core/bin.scad>
  use <gridfinity-rebuilt-openscad/src/core/cutouts.scad>
  units_x = 3; units_y = 2; height_units = 3;
  div_x = 3; div_y = 2;
  // Divider thickness between compartments
  divider = 1.6; // [1.2:0.2:3]
  scoop = 1; // [0:0.25:1]
  tab_style = 0; // [0:Full width, 1:Auto, 5:None]
  bin = new_bin(grid_size = [units_x, units_y], height_mm = fromGridfinityUnits(height_units));
  extra = divider - 0.6;
  bin_render(bin)
    bin_subdivide(bin, [div_x, div_y])
      cut_compartment_auto(cgs() - [extra, extra, 0], style_tab = tab_style, scoop_percent = scoop);
  ```
- Label tabs are a flat shelf 15.85 mm deep across the back of each compartment, at the top. A gridfinity_label `plain` label (12 mm tall) glues onto one; keep it narrower than the tab (width 0.9 fits a 3 x 2 bin's three compartments across; width 1 is 0.4 mm too wide). Labels print flat and separately: pin each to the bin on its tab so the picture shows them in place, and join each with a glue joint.
- bundle_hole_options(refined_hole, magnet_hole, screw_hole, crush_ribs, chamfer, supportless).
- Baseplates: gridfinityBaseplate([x, y], 42, [min_w, min_d], style, hole_options, screw_hole_style, [fitx, fity]) from `use <gridfinity-rebuilt-openscad/gridfinity-rebuilt-baseplate.scad>`. style 0 thin, 1 weighted, 2 skeletonized, 3 and 4 screw together. The padding up to [min_w, min_d] goes where fit (-1 to 1 per axis) points.
- GridFlock (gridflock/gridflock.scad) is a whole program, not a module library: include it, then set its variables after the include (plate_size, bed_size, magnets, connector_intersection_puzzle, ...; the README beside it lists them all). Clay's patch adds clay_segment = [column, row] to draw one tile centred on the origin. Prefer the gridfinity_baseplate plugin, which drives it.

Caveats
- An agent-written bin is a plain part: give it `holds` and anchors yourself if tools go in it. The gridfinity_bin template already does.
- kennetek warns its fillets are slightly off spec; bins and plates still mate with every other gridfinity part.
- Don't reuse GridFlock's variable names (magnets, plate_size, numbering, ...) for your own in a file that includes it: the last assignment wins for the whole file.
- The openGrid adapter options of GridFlock are not available: their CC-BY models were left out.

After it runs
- render, then check_fit a bin against a baseplate tile if the user cares about the fit (the foot sits in the cell's 45 degree profile with about 0.25 mm all round).
- printability on the bin; it prints feet down as modelled.
