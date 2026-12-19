Use it for
- "make a left-hand version", "flip it", "the other side's bracket": a scan, an imported mesh, or a part whose holes sit on the mirror plane or in mirrored pairs.
- For a part you write in OpenSCAD, mirror it in the .scad (mirror([1, 0, 0]) around the body) or with a slider, so it stays parametric. Use this plugin for meshes.

Best practice
- Keep the original and add the mirrored copy beside it when the user wants both hands: plugin_run with "place": "new". Use the default "derive" when the mirrored one replaces it.
- The mirror image stays in the same box, so pins, joints and the part's print settings keep working.

Params that matter
- axis: "x" swaps left and right (the usual "other hand"); "y" swaps front and back; "z" flips top and bottom.

Caveats
- Text and logos come out mirrored too; say so if the part has any.
- A part whose holes the mirror would move off their hardware is refused; mirror its .scad instead. Holes on the mirror plane (a centred screw) and symmetric pairs are fine.
- A part with a hole Clay carves (a volume) is refused too: the mirror image would carry the hole off where it sits. Remove it, or write it into the part's code first.

After it runs
- Look at the picture. Run printability when it will print as it sits.
