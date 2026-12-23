# Linux worker image

This `linux/amd64` image carries the CAD toolchain Clay needs on Linux. Clay
Local in Docker (`infra/local`) builds on it.

The `export` target has OpenSCAD 2026.09.29, Mesa and Xvfb, DejaVu Sans, clay-py,
the vendored OpenSCAD library plugins, the repair, STEP and label Python
environments, Chromium, ffmpeg, Bambu Studio 02.08.02.61, a checksum-pinned Codex
CLI and a Clay release. `infra/local/compose.yaml` builds it, with the release
from `infra/release/Dockerfile`.

Base images, the Debian snapshot, the AppImage checksums and the uv locks are
all pinned.

## Settings

The image sets `CLAY_CHROME=/usr/local/bin/clay-chromium`. The wrapper adds
`--no-sandbox`, since the dropped capabilities stop Chromium's own sandbox, and
`--disable-dev-shm-usage`. `CLAY_BAMBU_CLI`, `CLAY_BAMBU_PROFILES_ROOT` and
`CLAY_BAMBU_VERSION` point Clay at the bundled Bambu Studio. The OpenSCAD wrapper
defaults to `--backend=manifold`.

## Tests

```sh
uv run --frozen --no-sync --project py python -m unittest discover -s infra/worker-images/tests -v
```

Set `CLAY_WORKER_IMAGE` to a built image to also check what it contains.
