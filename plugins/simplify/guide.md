Use it for
- "this scan is too heavy", "the viewer is slow", "decimate it", "fewer polygons": scans, photogrammetry and imported meshes with hundreds of thousands or millions of triangles.
- Not for parts written in OpenSCAD: lower their $fn or $fa/$fs instead. Not for a broken mesh: run repair first (repair before simplify, so the decimation works on a closed surface).

Best practice
- The default, 200,000 triangles, is plenty for printing anything up to a mug or a hand at 0.2 mm layers; Bambu Studio and the phone viewer handle it easily. Go lower (50,000 to 100,000) only for context and reference objects that never print.
- It keeps the object's id (the old mesh stays as <id>_src), so pins, joints and print settings keep working.
- Read the deviation in the summary: a mean under 0.05 mm and a max under 0.2 mm is invisible in a print.

Params that matter
- target_triangles: from the user's words ("about 100k"). ratio when they say a share ("halve it" is 0.5).

Caveats
- Fine engraved text and sharp small features soften first; the max deviation shows it. Keep more triangles then.
- A mesh that wasn't closed stays open (a warning says so); repair closes it.
- An object already under the target is refused with its count; nothing changes.

After it runs
- Look at the picture's close-up. For a part, run printability. Tell the user the new count and the deviation in plain words ("it moved 0.02 mm on average, nothing you'd see").
