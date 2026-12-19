Use it for
- "make a lithophane of this photo", "a photo night light", "a lamp shade with our picture on it", "a curved photo panel".
- The photo is an image input: a project-relative path under .clay/media (the user's upload). Pass it as {"image": ".clay/media/<file>"}.
- For a raised picture that is looked at, not lit through (a plaque, a sign, terrain), use relief. For text or a logo on a part, use emboss.

Best practice
- Defaults give a good print: 100 mm wide, 0.8 to 3.0 mm thick, a 4 mm frame, 0.2 mm per pixel, auto contrast. Don't change them unless the user asks.
- It prints standing up (print.rotate is set): the picture's detail then comes from XY moves, which are much finer than layer steps. Don't turn it flat.
- Print it in white PLA (the output is white): coloured filament swallows the light. Light it from behind with a warm LED.
- Its print_extras entry asks for enough walls (5 at the default 3 mm, more when thicker) that the plate and its frame are all walls: no infill pattern shows in the light). Slicing showed 100% infill fails with the default crosshatch pattern and changes nothing visible, and Bambu's automatic brim already holds the tall plate.
- A flat lithophane on a shelf needs stand: true (a foot). Curved and cylinder ones stand on their own.

Params that matter
- width and height in mm, from the user's words ("100 x 80"). Giving both crops the photo to that shape, centred; height 0 keeps the photo's shape.
- shape: curved for "curved" or "standing on its own" (arc 120 deg), cylinder for a lamp shade (width is then the circumference: 220 mm gives a 70 mm diameter shade, which fits over a tea light).
- min_thickness and max_thickness: the defaults suit white PLA. Thicker (max 4) for a strong lamp, thinner (min 0.6) for a dim light.
- gamma above 1 darkens the mid tones, which helps a washed-out photo; below 1 brightens a dark one.
- positive false makes a negative (rarely wanted).

Caveats
- The preview's shading barely shows the picture: look at the backlit image output instead, which simulates the light through it.
- Faces and high-contrast photos come out best; a busy photo with small detail gets muddy below about 80 mm wide.
- Standing up, a spot darker than the one below it hangs out over it, so thickness may grow upward at most 45 degrees from vertical: no supports, which would ruin the relief. It softens edges that darken going up by up to 2 mm; the backlit image shows the result as printed.
- A bigger lithophane lowers the resolution to stay under 1.5 million triangles, with a warning.
- It is a mesh: changing the size means running the plugin again with new params, not editing a .scad.

After it runs
- Look at the backlit image. If it is too dark overall, rerun with gamma 0.8; too flat, with a larger max_thickness.
- export_print slices it; tell the user the time and grams, and that it prints standing.
