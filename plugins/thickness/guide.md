Use it for
- "where is this too thin?", "will this wall print?", "show me a thickness map", "is the scan thick enough to print": any part, fixture or scan.
- printability already flags thin walls in its list of issues; use this when the user wants to see where, or wants a threshold of their own (a load-bearing part at 2 mm, a decorative shell at 0.8).

Best practice
- The default min_wall, 1.2 mm, is three lines of a 0.4 mm nozzle: what a functional part needs. Use 0.8 only to find what won't print at all, and 1.6 to 2 for parts that carry load or take screws (docs/ASSEMBLY.md 2.8: 1.6 mm around inserts).
- Look at both images: the map (four sides, thin spots numbered 1 to 5, thinnest first) and the close-up of spot 1. Then look at the part yourself: data.look holds look's arguments for the worst three spots (centre, size, and the azimuth and elevation that face the spot), so you see what the wall belongs to.
- Fix the cause in the .scad (a wall parameter, a pocket too close to the edge, a fillet eating a wall) rather than thickening the mesh.

Params that matter
- min_wall: from the user's words ("under 2 mm" is 2). Red on the map is always under 0.8 mm; amber is between 0.8 and min_wall.

Caveats
- Thickness is measured straight in from each face to the far side of the wall, as printability does. The top of a thin wall reads as tall, not thin, which is right: the wall's side faces carry the colour.
- Meshes over 100,000 triangles are measured on a simplified copy, so walls under about 0.1 mm can hide (a warning says so).
- An open scan reads thick where rays leave through holes; repair it first for a true map.
- Nothing changes in the project: it is an analyze plugin, no revision.

After it runs
- Tell the user the thinnest number, how much is under min_wall, and where in plain words ("the left wall, 0.8 mm"). Offer the fix (a thicker wall parameter) with ask_user, and after changing the .scad run it again to show the red gone.
