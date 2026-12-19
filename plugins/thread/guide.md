Use it for
- "add an M8 thread to this knob", "tap a 1/4-20 into the bottom of the mount", "put a G1/2 thread on the scan", "a garden hose thread on this scanned nozzle" (GHT in the US): a scan, an imported mesh, or any part that has no .scad of its own.
- Not for parts you write in OpenSCAD: there, add_hardware with the `thread` hole (a catalog screw, M3 to M12) or bosl2's threaded_rod keeps the thread parametric and the fastener check sees it. This plugin is for meshes.

Best practice
- Default to a blind hole straight down from the top, in the middle: `{"size": "M8"}` is a complete request for a knob. The plugin finds the surface, cuts 2 d of thread (or as deep as the part allows, leaving a 1.5 mm floor), and adds a 45° lead-in so the screw starts straight.
- Internal metric threads get 4 x the user's measured $slop of clearance on the diameter (BOSL2's rule); named threads (G, GHT, UNC) use threadlib's tap(), which carries the standard's allowances.
- Prefer M5 and up in PLA; under that, an insert or a nut lasts longer.
- Keep the thread's axis vertical as printed. A hole lying down gets a teardrop automatically (from the part's print.rotate); a stud lying down prints weak.
- Give `at` and `axis` in the object's own frame (the frame `scene` and `measure` use for it). `at` only has to lie on the axis: the plugin finds where that line enters the part.

Params that matter
- size: "M8", "M10", "M8x1" (fine pitch), "G1/2" and "G3/4" (BSPP: European garden taps and hose fittings), "GHT" (US garden hose, 3/4-11.5 NH; it doesn't mate with G3/4), "UNC-1/4" or "1/4-20" (camera tripod screw), "UNC-3/8" or "3/8-16" (tripod head mount).
- kind: internal (a hole) or external (a stud standing out of the surface).
- length, or through: true for a hole all the way through.

Caveats
- The part must be a closed solid: run repair on a raw scan first; the error says so.
- A thread that breaks out of the side is refused; one with less than 1.2 mm of wall around it is cut with a warning.
- Under 1.5 d of thread length gets a warning: it may strip.
- The run keeps the object's id; its old mesh stays as <id>_src. revert takes the thread out again.

After it runs
- Look at the picture: it is a section through the thread. Check the floor under a blind hole and the wall around it.
- printability. The reply names the thread and its size ("Cut a 16 mm M8 thread up into the knob"); the card shows the rest. Mention the tolerance plugin only when the user asks about fit.
- printability counts a thread's flanks as overhang (about 240 mm² for an internal M8 x 16 mm) and may call the lip at its mouth thin. Both print fine without support on a part that stands on its axis: don't change the thread for them or offer a thread test unless the user asks about fit.
