**Use it for**
- A STEP (.step, .stp) the user uploaded: their own CAD part to print or modify, or a supplier's model (a motor, a pump, a rail) to model a mount, a case or a bracket around.
- STL, 3MF, OBJ and scans already import from the app's Add menu; this is only for STEP.

**Best practice**
- Something to model around is not printed: pass `role: "reference"` (or `context` for something that shows in looks and the guide, `fixture` for something the design must hold). Then write the new part in OpenSCAD and check fits with `check_assembly`.
- Keep the defaults (0.05 mm, 5 degrees): a 22 mm hole gets 72 sides, 0.02 mm off round, finer than a print shows, and a part stays light enough for the phone's viewer. An angle of 0.5 degrees (Bambu Studio's own STEP default) turned a 60 x 50 mm motor plate into 1.5 million triangles; go below 5 only for a large, smooth curve the user will see. Raise both (0.1 mm, 10 degrees) for a big assembly that is only a reference.
- The import is centred on x = y = 0 and sits on z = 0; move or pin it with the scene tools afterwards.

**Params that matter**
- `role` from what the user wants to do with it.
- `up` when the picture shows it lying on its side: most CAD saves Z up, some (Onshape exports, some suppliers) Y up.

**Caveats**
- STEP holds exact surfaces; the mesh is an approximation within the tolerance. Holes and fillets are faceted at the angular tolerance.
- Several solids come in as one object, with a warning. A file with only surfaces (no solids) can be a reference but not a part.
- The first run installs OpenCascade (build123d, about 600 MB) into the plugin's own environment: about 10 s on a fast connection; later runs start at once.

**After it runs**
- Look at the picture and the size in the summary: if the size is 25.4 times off, the file was saved in inches the wrong way, and if it lies on its side, run again with `up`.
- For a part to print: `printability`, then `print_orientation`. For a reference: model the new part around it and `check_assembly`.
