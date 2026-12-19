Use it for
- "texture this", "knurl the knob", "make the grip grippy", "give the lid a leather look", "hex pattern on the sides", "put this photo on the mug": any closed mesh, CSG results and scans included.
- Patterns by category, with the tile size in mm that scale 0 uses (the Texture panel's gallery groups them the same way):
  - grip: knurl 3, straight_knurl 2, crosshatch 4, grip_dots 3, tread 12, ribs 2.5, rubber 10
  - geometric: diamond 4, hex 6, hex_outline 6, grid 5, dots 3, chevron 8, triangles 5, cubes 8, circles 8, flutes 5, plus 5
  - patterns: brick 20, herringbone 20, scales 12, fans 15, waves 12, zigzag 8, tiles 24, lattice 8
  - organic: voronoi 8, crystal 10, bubbles 12, labyrinth 15, bumps 15, ripples 20
  - fabric: carbon 4, plain_weave 4, twill 4, basket 10, knit 8, chainmail 8
  - natural: wood 30, leather 10, bark 30, cobblestone 25, cracked 30, stone 20
  - molded (fine mould grains, 0.2 to 0.4 mm deep): sand_matte 8, spark_erosion 10, stipple 10, haircell 10, hammered 15, brushed 10, concrete 20
  - image: a photo (light parts stand out), scale is the photo's width.
- The user can do all of this in the app's Texture panel (Texture on a part): a gallery, live preview, painting where it goes. When they want to try textures or pick one themselves ("let me try some", "try hex on the sides"), `show_user` with `texture: {"object": "<id>", "params": {...}}` opens the panel on that part with your settings, and they apply it.
- For a cylinder or sweep you write in OpenSCAD, BOSL2's `texture=` on `cyl()`, `linear_sweep()` or `rotate_sweep()` is lighter and stays parametric. Use this plugin for everything else.
- An open scan is refused: run repair first.

Best practice (apply without being asked)
- Leave the top and the bottom plain (the default region). The bed face must stay flat, and textures on top surfaces print poorly.
- Grips: 0.4 to 0.8 mm deep, outward (the defaults: knurl 0.6 mm out). Decor: 0.3 to 0.6 mm. Under 0.3 mm doesn't show in an FDM print.
- Keep textures off mating faces, holes, threads, a cleat hook and pocket walls. `outside_only` (on by default) already leaves plain every face that looks into the part: bores, holes, slots, pockets, the inside of a cup. `keep_clear` (on by default) leaves plain every face within the depth plus 0.5 mm of another visible part, at rest or along its motion: hinge knuckles, snap nubs, pin mouths, the band under a lid. For a mating face with no part beside it yet, exclude it: `{"exclude": [{"side": "top"}, {"side": "bottom"}, {"inside": "<helper box id>"}]}` with a helper box (role reference) around what must stay smooth, or `side` rules ("sides only" is `{"include": [{"side": "sides"}]}`).
- When a part must keep its size (it fits into or around something), use `"direction": "in"`: the texture is cut into the surface and the outside dimension stays. `out` grows the part by the depth on every textured side.
- Round parts (knobs, handles, cups) get a cylinder projection around their axis automatically; the pattern meets itself all the way round. Walls all round an axis (a box, rounded or not) get wrap: the pattern runs on around the corners and meets itself. Everything else gets triplanar.
- Texture last, after holes and CSG are final. The object keeps its id and its old geometry stays as `<id>_src`; after editing the source, `plugin_run {"rerun": "<id>"}` textures it again with the same settings.
- Fuzzy skin (the print_extras plugin) is the cheap matte alternative when the user only wants it less shiny or less slippery, not a pattern.

Params that matter
- pattern, depth, and scale (the tile: knurl pitch, hex cell, brick length; for image, the photo's width in mm; 0 is the pattern's own size).
- region for where it goes; direction for whether the size may grow.
- rotation turns the pattern (around a cylinder or a wrap it snaps to the nearest angle that meets itself, and says so in data); offset [u, v] mm slides it.
- smoothing (mm) rounds a sharp pattern off; invert swaps raised and sunk.
- projection and axis only when auto picks wrong: cylinder about an axis for something round lying on its side, wrap about an axis for a box whose walls auto missed, planar for one flat face, sphere for a ball.
- edge_fade (1 mm): the texture eases to nothing at region edges and creases sharper than 30 degrees, so edges stay crisp. Raise it for a softer border.
- resolution and max_triangles: leave them. Auto picks an edge length fine enough for the pattern; a big part gets coarser to stay under the budget and a warning says so.

Caveats
- `out` adds the depth to every textured side: a 40 mm knob with 0.6 mm knurl is 41.2 mm across. Say so when it matters, or use `in`.
- `in` and `both` never cut more than 40% of a wall, measured straight in and at a slant, so dents ease off beside corners and inner walls; a warning names how many points were held back.
- The texture eases off within twice its depth of an inside corner (out) or an outside corner (in), so a corner's two faces never run into each other.
- outside_only also leaves plain a wall that faces another part of the object closely on all sides (a narrow gap between two fingers of a part). Set it false and exclude what must stay plain instead; with it false, an out texture deeper than half a narrow slot closes the slot.
- keep_clear reads the scene when the texture runs, and nothing marks a texture out of date when a part beside it changes. After moving, editing or adding a part beside a textured one, rerun the texture. Hide a part to stop it counting; set keep_clear false to texture right up to it. A warning names any part it couldn't see in full: hidden, not rendered or failed. Patches beside a kept-clear face that can't hold two tiles stay plain too, since they would only show lumps. It follows the stored motion path at sampled poses rather than both ends of a joint's travel, and measures against the object's first copy.
- Triplanar blends patterns where faces turn between X, Y and Z (a 45 degree chamfer gets a soft mix). Knurl and brick look best on cylinder, wrap or planar projection.
- Textured meshes are big (100k to 1M triangles). Exports and slicing take a little longer; that is expected.

After it runs
- Look at the picture: the close-up shows the texture at print scale.
- Run printability in the part's print orientation, and check_fit when it fits into or around something.
- The reply names the texture and the part's new size; the card shows the depth, pitch and plain faces. When the user later changes the model, rerun updates the texture.
