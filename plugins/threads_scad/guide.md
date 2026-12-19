Use it for
- Quick metric bolts, nuts and threaded holes with one tolerance number: MetricBolt, MetricNut, ScrewHole, ClearanceHole, RodStart and RodEnd (a rod that screws into the next), AugerThread.
- Prefer bosl2 (threaded_rod, screw_hole, with the user's measured $slop) for new parts, and threadlib for named pipe and inch threads. Use this when you port a design that already uses it (gridfinity-rebuilt vendors it).

Best practice
- include <threads_scad/threads.scad> (Clay's copy has its demo call commented out, so including it adds no geometry).
- ScrewHole(outer_diam, height, position, rotation, pitch, tolerance) children(): it subtracts the thread from its children. Put the hole where it belongs with `position`, not by moving the body.
- tolerance = 0.4 is its default for every module; lower it if a test print fits loosely.
- `screw_resolution = 0.2;` (its default, mm per facet) is fine for printing; don't lower it.

Params that matter
- outer_diam (the nominal size), height, tolerance. pitch 0 means ISO coarse.

Caveats
- Its tolerance doesn't follow the user's measured fit; bosl2's $slop = clay_fit("slop") does.
- MetricBolt makes hex heads only.

Measured on Clay's OpenSCAD 2026.09.29, manifold, median of 3: an M8 x 25 bolt and an 18 mm block with an M8 hole, 0.50 s, 26,522 triangles, both closed and manifold.

After it runs
- render, then look with a section through the hole.
