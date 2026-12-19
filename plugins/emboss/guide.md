Use it for
- "put OTTER on the lid", "engrave our name on the front", "emboss the logo on the mug", "write MAKO in white on the box".
- Text (text param), an SVG logo (file input, filled paths) or a PNG or JPEG logo (image input, dark on light or on transparency).
- It works on any part, scan or mesh, and on curved sides: a round side (mug, knob, bottle) is wrapped automatically.
- For a part you write in OpenSCAD and will keep editing, text() with linear_extrude in the .scad stays parametric; use this plugin for meshes, curved sides, logos and two-colour text.

Best practice
- Capitals at least 5 mm tall (8 mm default) with strokes of 0.4 mm or more: the bundled Atkinson Hyperlegible Bold is made for legibility and prints cleanly. Avoid thin or script fonts below 10 mm.
- Deboss 0.4 to 0.8 mm deep (0.6 default); emboss 0.6 to 1 mm.
- Text on a vertical face prints cleanest, both raised and sunk. On the top face raised text is fine; sunk text is fine. Never raise text on the face that sits on the bed (it lifts the part); the plugin warns.
- Keep text off bridges and overhangs: the letters sag there.
- For two colours set color (the AMS gives it its own filament): raised text prints in that colour; sunk text is filled flush, an inlay, which looks best on a top face. White or black on a coloured part reads best.
- Functional parts: keep it off mating faces, sliding surfaces and screw bosses; the back or a side is usually safer than the front of a lid that slides.

Params that matter
- side: the face, in the part's own frame (front is -Y, top is +Z). at: [right, up] mm from that face's middle, as seen looking at it.
- mode: emboss (raised) or deboss (sunk, also called engrave). Follow the user's word.
- size: capital height of text, or a logo's height. A logo usually wants 20 to 40 mm.
- text: "\n" makes two lines.
- rotation: degrees, counter-clockwise as seen looking at the face.
- wrap: auto is right almost always; planar forces a straight projection.
- color: "#ffffff" style; empty keeps one colour.

Caveats
- Text that doesn't fit the face is shrunk to fit, with a warning; under 5 mm it says it will blur: suggest shorter text or two lines.
- Text running off the face or over a hole is refused: move it with at or make it smaller.
- A deboss that would leave less than 0.8 mm of wall behind the letters is refused with the wall's thickness: sink it less, or emboss.
- A font name OpenSCAD can't find falls back to its default, with a warning.
- The two-colour entry goes to print_extras (a paint volume the export turns into a filament region); until print_extras is installed the export skips it with a warning and prints one colour.
- On a face that isn't smooth under the text (ribs, steps), the letters follow the steps; it warns.

After it runs
- Look at the picture: check the text reads the right way round and sits where the user meant.
- printability if it went on a face that prints down or over an overhang; export_print for colour.
