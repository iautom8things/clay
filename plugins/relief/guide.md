Use it for
- "make a plaque of this drawing", "print this height map as terrain", "a relief of our dog", "a coin with this picture".
- The image is an image input under .clay/media: {"image": ".clay/media/<file>"}.
- For a picture that light shines through, use lithophane. For text or a logo on an existing part, use emboss.

Best practice
- Bright parts rise by default, which is right for height maps (white is high). For a drawing or a logo in dark ink on white paper, set invert: true so the lines stand up.
- It prints flat on its back as it sits (print.rotate is set): the relief is on top, where it prints cleanest.
- Keep depth at or under the plaque's base x 2 and smoothing at 0.3 or more for photos, so camera grain doesn't print as fuzz.
- A photo makes a relief by brightness, not by real depth: faces look odd (dark eyes sink). Say so, and suggest a lithophane for photos of people.

Params that matter
- size: the longest side in mm; the other follows the image.
- depth: how tall the relief is above the base (2 mm reads well at arm's length; terrain wants 5 to 15).
- base: the plate under it, 2 mm by default; 3 or more for anything over 150 mm so it doesn't warp.
- smoothing: 0 for crisp line art, 0.3 to 1 for photos, more for terrain from noisy data.
- invert: dark parts high.

Caveats
- It warns when much of the top is steeper than 45 degrees: those slopes print stepped. More smoothing or less depth fixes it.
- The resolution is set by size (about 700 points along the longest side), so very fine line art under 0.2 mm wide is lost.
- It is a mesh: a new size means running it again with new params.

After it runs
- Look at the preview. Run printability if it is large, then export_print.
