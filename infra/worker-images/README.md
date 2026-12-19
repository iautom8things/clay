# Linux worker images

These `linux/amd64` images carry the CAD toolchain Clay needs on Linux. Clay
Local in Docker (`infra/local`) and the experimental hosted mode use them.

- `design` has OpenSCAD 2026.09.29, Mesa and Xvfb, DejaVu Sans, clay-py, the
  vendored OpenSCAD library plugins, and the repair, STEP and label Python
  environments.
- `export` adds Chromium, ffmpeg and Bambu Studio 02.08.02.61.

Both images include a Clay release and start its worker role by default. Both
include a checksum-pinned Codex CLI.

## Build and verify

Run from the repository root:

```sh
docker build --platform linux/amd64 -f infra/release/Dockerfile -t clay-release:local .
python3 infra/worker-images/build.py --verify-rebuild
python3 infra/worker-images/verify.py
uv run --frozen --no-sync --project py python -m unittest discover -s infra/worker-images/tests -v
```

The rebuild command makes two uncached builds of each target, checks that their
OCI manifest digests match, validates every layer and loads the first archive
into local Docker. It never pushes anything. Output goes to
`tmp/worker-images/`. Allow several GB of disk.

Base images, the Debian snapshot, the AppImage checksums and the uv locks are
all pinned, and layer timestamps are fixed, so a rebuild gives the same digests.

## Limits and isolation

Both images start a root watchdog as PID 1, then run the release and every tool
as uid 10001 with no capabilities and `no-new-privileges`. Only `/work` is
writable. The entrypoint sets hard limits before the uid change: 512 processes,
2 GiB per file and a 2 TiB address space. The design image caps each command
Clay runs at 3.5 GiB of address space, so a runaway OpenSCAD fails its own
allocation instead of waking the OOM killer. The watchdog stops the task when
`/work` grows past 5 GiB or the worker passes 512 threads, and kills every
child on shutdown.

[`worker-runtime.json`](../environment/worker-runtime.json) holds the
container settings that go with this entrypoint: root startup user, no init
shim, the five default capabilities the watchdog needs and nothing else.
Launch with `--memory=4g --memory-swap=4g`, and keep the private PID namespace.

To run the limit tests against one image:

```sh
CLAY_WORKER_LIMITS_IMAGE=clay-worker-design:local uv run --frozen --no-sync --project py python -m unittest discover -s infra/worker-images/tests -v
CLAY_WORKER_LIMITS_IMAGE=clay-worker-export:local uv run --frozen --no-sync --project py python -m unittest discover -s infra/worker-images/tests -v
```

## Export configuration

The export image sets `CLAY_CHROME=/usr/local/bin/clay-chromium`. The wrapper
adds `--no-sandbox`, since the dropped capabilities stop Chromium's own
sandbox, and `--disable-dev-shm-usage`. `CLAY_BAMBU_CLI`,
`CLAY_BAMBU_PROFILES_ROOT` and `CLAY_BAMBU_VERSION` point Clay at the bundled
Bambu Studio. The design image has no Bambu CLI, so Clay writes a plain 3MF
there. The OpenSCAD wrapper defaults to `--backend=manifold`.

The release comes from `CLAY_RELEASE_IMAGE`, which defaults to
`clay-release:local`. `build.py --release-image` picks another tag.
