# Cut connector fixtures

These are synthetic test figures for the cut connector code, not real models or
printed specimens. `figures.py` and `manifest.json` define the figures, their
scale, cut and pull direction. Keep them fixed when a placement fails, and fix
the placement instead.

`canonical/` holds the exact key, compressed key and cavity STL bytes of one
reference connector. The manifest pins their hashes. The runtime and OpenSCAD
parity tests cover the roots, ramps, lips, release channels and seats.

To record a fresh development pack from the real plugin entry points, run this
with an empty output folder:

```sh
uv run --project py python test/fixtures/cut_connectors/record.py --out tmp/connector-pack
```

It writes Snap and Press packs for a 22 mm shoulder and a 24 mm neck, and records
the cases the plugins refuse. It touches no app, database, service or real
workspace. Each pack records source, code, profile and output hashes, the
request, the cap registration, the stock and recess checks and the CAD witness.

The shoulder's seam is deliberately nonplanar, and the tests measure the cap's
best-fit-plane residual. Failure controls, such as a buried cylinder mouth or an
unreleased plug, stay executable.

These packs are geometry checks only. Their profiles are development-only, and
both plugins still refuse to run Snap and Press for real. Gripping, holding force,
fracture recovery and wear are not measured, and no printed assemblies back these
profiles yet.
