# clay-capture

Swift CLI around Apple's Object Capture (`PhotogrammetrySession`) and ModelIO.
Follows the JSON-lines contract in `ARCHITECTURE.md`: progress on stdout, one
final `done` or `error` line, human logs on stderr.

## Build

```sh
native/capture/build.sh    # swift build -c release, copies to native/capture/bin/clay-capture
```

Needs macOS 14+ on Apple silicon. The first build takes about a minute.

## Usage

```sh
clay-capture reconstruct --input photos/ --output recon/model.usdz --detail preview
clay-capture reconstruct --input frames/ --output recon/model.obj --ordering sequential
clay-capture convert --input scan.usdz --output scan.obj
```

`reconstruct` reads jpg/jpeg/png/heic from the directory. Defaults are
`--detail medium --ordering unordered --masking on`, with feature sensitivity
normal. Use `--ordering sequential` for video frames.

- `.usdz` output is written by the session directly.
- `.obj` output uses the session's directory mode. The OBJ lands at the path
  you asked for, and the MTL, textures (diffuse, normal, AO) and a `.usda` copy
  land next to it under `baked_mesh_*` names. Give each job its own directory.
- Progress lines look like `{"event":"progress","fraction":0.42,"stage":"meshGeneration"}`,
  at most two per second plus one on every stage change. Invalid, skipped or
  unstitched samples and automatic downsampling come out as `warning` events.
- `done` carries `bbox_m`, the axis-aligned extent in meters.

`convert` loads anything ModelIO imports (usdz, usd, obj, ply, abc, stl) and
exports obj, ply, stl, usd, usda, usdc or abc. ModelIO on this system cannot
write `.usdz`, so that fails with a clear error. For USD inputs it reads
`metersPerUnit` with `/usr/bin/usdcat --layerMetadata` and reports
`"unit":"m"` (or cm/mm) plus `meters_per_unit` and `bbox_m`. Coordinates are
copied unchanged, never rescaled. OBJ/PLY/STL inputs, and USD files without an
authored `metersPerUnit`, report `"unit":"unknown"` with the raw `extent`.

## Test run (M1 Max, 64 GB, macOS 27.2)

Dataset: `alicevision/dataset_monstree`, 41 iPhone JPEGs at 4032x3024
(161 MB): a carved face on a tree trunk, shot handheld. Not a turntable.

| run | wall time | output |
|---|---|---|
| reconstruct `--detail preview` -> usdz | 99 s | 2.2 MB usdz, 25k triangles, bbox 1.79 x 2.16 x 1.34 m |
| reconstruct `--detail reduced` -> obj | 500 s | 5.6 MB obj, 50k triangles, 4 texture/material files |
| convert usdz -> obj | 0.6 s | obj + mtl + diffuse png, unit m |

All 41 images were used with no warnings. The preview mesh is clean and
recognizable: the face, nostril and mouth cavities and bark texture all come
through, with a sheet of ground around the base. The output USDZ declares
`metersPerUnit = 1` and Y up.

## Limitations

- Scale is only trustworthy when the photos carry depth (iPhone HEIC from the
  camera app or an Object Capture app). Plain JPEGs get an estimated scale. The
  test bbox is plausible for a tree trunk but was not checked against a tape
  measure. Use `clay-py normalize --known-length` when it matters.
- Masking isolates the object only when the session can separate it. On a
  scene like the test set, some ground stays attached. Crop downstream.
- Detail levels above preview are slow. Reduced took 5x preview on 41 images,
  so expect medium/full to take many minutes.
- Apple recommends 20 or more overlapping images. I did not test the lower
  bound. Images the session can't use show up as `warning` events, and a
  failed alignment ends in an `error`.
- Frameworks print USD asset warnings to stderr during reconstruct. They are
  noise and do not affect the output.
