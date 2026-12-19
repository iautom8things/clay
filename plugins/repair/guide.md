Use it for
- "fix this scan", "it isn't watertight", "the slicer says it has errors", "close the holes", "flipped normals": scans, photogrammetry and downloaded STLs that are open, inside out, non-manifold or self-intersecting. Run it before texture, simplify, split or thickness on such a mesh: they need a closed surface.
- Not for parts written in OpenSCAD (they render closed); not for a mesh that is closed but too heavy (simplify).

Best practice
- Run it with the defaults first. auto stops at the cheapest step that works: a cleanup (weld, duplicate and degenerate faces, winding), a merge of closed pieces that overlap (shells exported together), then hole filling up to max_hole (50 mm across), then a patch over bigger openings, and only then an alpha wrap. Most scans and broken STLs finish in the first two with the surface untouched (the summary's "moved 0 mm").
- The summary says how many holes it closed, where the largest is, and how far the rest of the surface moved; the run's run.json lists every patch under `data.patches` (area, centre, size, facing). A wrap changes the whole surface by about its detail; say so. Trust these numbers: no script of your own needs to check them.
- keep "largest" for scans with loose floating bits (dust, the turntable, a stray hand); the default keeps them and names them in a warning.
- The object keeps its id; the broken mesh stays as <id>_src. Undo is a restore.

Params that matter
- mode: "fill" when the user says don't change the surface (never wraps); "wrap" for a mesh beyond saving (thousands of crossing faces, a mess of shells).
- max_hole: raise it (100 to 200) for a scan with a big missing bottom that should be patched by the filling step, not a wrap.
- detail: the wrap's resolution, 0.5 mm by default; 1 to 2 mm for large statues (faster, softer). The plugin coarsens it to stay under 600,000 triangles and says so.

Caveats
- A scan that saw only one side (a relief, a face, a tree stump from the front) is a sheet: it gets a patch over its back, which can be most of the surface (a warning gives the share). Look at the back in the picture before printing. A wrap of such a sheet would make a paper-thin skin, so the plugin keeps the patch instead.
- Big patches are not flat; for a flat back, intersect the repaired scan with a box in a .scad (clay_object of it).
- A hole that crosses an edge or a corner (a floor and the wall beside it) gets one curved patch, which can stand proud of the flat face as a bump. The close-up shows it; a section through the largest patch measures it. Cut it back in a .scad that imports the repaired mesh and subtracts a box, then rerun what came after.
- A wrap rounds sharp edges and fills slots narrower than its detail.
- GPL-3.0 (it uses PyMeshLab) and runs in its own environment. The first run installs it (about 280 MB; seconds on a fast connection, measured 3 s with an empty uv cache) and says "Installing Repair mesh (first run only)".

After it runs
- Look at the picture: the close-up faces the largest patch. For another patch, `look` at its centre from run.json's `data.patches`. Then printability (for a part), or the next plugin the user asked for (texture, simplify, split). If it warns of faces that still cross, printability shows where.
