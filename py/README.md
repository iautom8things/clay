# clay-py

Mesh tools for Clay. One CLI, twenty commands. Every command prints JSON lines on
stdout and ends with one `{"event":"done",...}` or `{"event":"error","message":...}`
line (exit code 1 on error). Human logs go to stderr. The full contract is in
`../ARCHITECTURE.md`; the scene commands (negative, fit, look,
printability) follow `../docs/SCENES.md`, and mat, trace and fit-coupon follow
`../docs/TRACING.md`.

Hosted Clay sets `CLAY_HOSTED=true` and runs these commands with `--no-sync`.
That variable blocks `image3d` generation and direct HF Spaces provider calls
with `not available in hosted Clay`. See [the hosted feature policy](../docs/production/HOSTED.md).

```sh
uv run --project py clay-py frames    --video clip.mov --out frames/ [--max 60]
uv run --project py clay-py normalize --input scan.obj --out-stl reference.stl --out-glb reference.glb \
                                      [--scale S | --known-length 95 --axis z] [--up y|z] [--no-clean]
uv run --project py clay-py analyze   --mesh reference.stl --out-json analysis.json --out-dir analysis/
uv run --project py clay-py views     --model out/model.stl [--ref reference.stl] --out views.png [--size 1200]
uv run --project py clay-py compare   --model out/model.stl --ref reference.stl
uv run --project py clay-py image3d   --image photo.jpg --out mesh.glb [--provider auto|hunyuan|trellis2|trellis]
uv run --project py clay-py negative  --mesh tape.stl --poses poses.json --clearance 0.4 --out negative.stl
uv run --project py clay-py fit       --spec fit.json --out-dir fit/
uv run --project py clay-py look      --spec look.json --out look.png
uv run --project py clay-py printability --mesh part.stl --out-dir out/ [--min-wall 1.2] [--max-overhang 45] [--on-bed]
uv run --project py clay-py mat       --out clay-mat.pdf [--paper letter|a4]
uv run --project py clay-py trace     --image photo.jpg --out-dir trace/ [--paper auto|letter|a4] [--min-area 150]
uv run --project py clay-py fit-coupon --image photo.jpg [--paper auto|letter|a4]
```

Things worth knowing:

- `normalize` writes the STL and GLB in the same frame: mm, Z-up (OpenSCAD's
  frame), not the usual glTF Y-up. The GLB keeps colors and textures. Without `--up` it
  assumes Y-up for glb/gltf/obj and Z-up for everything else. Meshes smaller than
  5 units get multiplied by 1000 (meters to mm). USDZ is rejected; convert it
  with `clay-capture convert` first.
- `analyze` writes `sections.png` (12 horizontal slices) and `profile.png`
  (silhouettes plus three vertical sections). Its `summary` is written for an
  LLM that will write OpenSCAD. Coordinates are the mesh's own, so run it on
  the normalized STL.
- `views` shells out to `openscad` in preview mode so the `%` ghost shows. It
  runs the four renders in parallel, about 1s for small meshes and 3 to 5s with
  a 600k-triangle reference.
- `image3d` uses free Hugging Face ZeroGPU Spaces. The anonymous quota is tiny
  and shared per IP; set `HF_TOKEN` (a free account) for real use. It cuts out
  the background first because the Spaces' own background removal keeps
  tabletops.

- `negative` grows a fixture by its clearance and sweeps it along its motion.
  Translation-only paths get an exact Minkowski sum; rotations use convex
  pieces. Every approximation errs toward cutting more and is named in
  `method`.
- `fit` intersects each fixture or context object with each part along its
  frames (manifold3d), and writes a collision STL in the world frame for each
  pair that interferes.
- `look` renders a scene of STLs with OpenSCAD preview, one render per view in
  parallel, with the camera fitted to the objects, axis arrows, scale bars,
  markers and a legend. Sections cut every object and shade its cut faces.
- `printability` reports overhangs (telling bridges from cantilevers), thin
  walls, floating pieces, features that start in mid-air, bed contact and tall
  thin columns, numbered in a two-view image.
- `mat` renders the Clay mat, a page with four ArUco markers, as a PDF of
  exact physical size plus a PNG preview.
- `trace` finds the mat in a photo, rectifies it to 10 px/mm, and writes every
  object's outline in mm (outlines.json), a preview with each outline and its
  size, and warnings (a missing marker, a trimmed shadow, parallax).
  `python -m clay_py.synth --out DIR --count N` makes synthetic mat photos
  with known outlines and reports the tracing error (30 photos: mean
  Hausdorff 0.25 mm, worst 0.74 mm).
- `fit-coupon` finds the printed fit coupon on the mat in a photo and reads
  which labeled holes hold a peg: the tightest the peg slides into and, with
  a second peg, the tightest it presses into. `python -m clay_py.synth_coupon
  --out DIR --count N` renders test photos of it from the printed STLs.

Tests: `uv run --project py pytest py/tests`.

Print export: `uv run --project py clay-py export3mf --spec spec.json --out-dir export`.
The spec accepts `bambu_cli`, `bambu_profiles_root` and `bambu_version`.
`bambu_profiles_root` is the BBL directory containing the machine, process and
filament presets. Explicit paths and version work with a standalone Linux CLI;
omitted profiles and version retain the installed Mac bundle defaults.
With `bambu_cli` absent, null or empty, the command writes a plain 3MF and
oriented STLs without slicing or Bambu print settings. See `../docs/ASSEMBLY.md`
section 4.3 for the spec and fallback report fields.
`clay-py plates --spec spec.json --out plates.json` takes the same spec and
writes only the plate layout, for the app to show and rearrange.

Image labels use DejaVu Sans from the locked Matplotlib wheel on every platform.
`CLAY_FONT` overrides it with an absolute font file path. A missing configured
font fails the command. The default font also fixes text wrapping in look, views,
mat and trace labels across Mac and Linux.
See [worker images](../infra/worker-images/README.md) for offline image verification.
