# Studio performance budgets

B1 moves the implemented bundle requirement from the redesign plan. Paint,
interaction, resource and repeatability requirements stay with their owners.
E1 registers the rest requirement and caps pending presence animation.
E2 registers resource accounting. E3 extends it across resident feeds, staged GPU
buffers, reserved shadow targets and allocation high-water marks. Stage owns the
implemented admission caps. The complete memory requirement, including actual
phone process memory, frame-rate requirements, the numeric gates and external
evidence obligations remain in the redesign plan for J2. This subject stays draft
until measured evidence and installed Clay Local verification exist.

```yaml spec-meta
id: clay.perf_budgets
kind: workflow
status: draft
summary: Bounded shell and viewer-only Studio imports.
surface:
  - assets/bin/esbuild.mjs
  - assets/package.json
  - assets/package-lock.json
  - assets/vendor/topbar.js
  - priv/static/images/viewer-glyphs-c73b2759baa9.svg
  - infra/release/Dockerfile
  - assets/js/app.js
  - assets/js/studio_loader.js
  - assets/js/viewer
  - assets/js/studio/coloring.js
  - assets/js/studio/curve_split.js
  - config/config.exs
  - lib/clay_web/components/layouts/root.html.heex
decisions:
  - clay.decision.studio_chunk
  - clay.decision.time_gates_studio
  - clay.decision.one_stage_many_views
```

```yaml spec-requirements
- id: clay.perf_budgets.bundle
  priority: must
  statement: >-
    app.js including shared non-viewer imports must be <=120 KB gzip on wire.
    The index route must load zero three.js/viewer bytes. Extra Studio/3D/worker
    imports have a 300 KB gzip warning line, not a gate: crossing or raising it
    needs a recorded decision, and the first-content-draw time budgets decide
    whether the viewer is fast enough.
- id: clay.perf_budgets.idle
  priority: must
  statement: "At rest there must be zero render frames and zero scheduler rAF callbacks over ten seconds, observed without a measuring rAF loop. Presence must cap at 30 fps with rim still at ten seconds and band still at thirty seconds. A sixty-second held job must return to static pending with no frame loop."
- id: clay.perf_budgets.resource_accounting
  priority: must
  statement: "Mesh allocation counters must count shared CPU buffers once, include source bytes awaiting preparation, edges, BVH, parts and mode caches, and distinguish resident GPU buffers from pending chunk uploads. Releasing the last lease or cancelling an upload must free its resources. GPU snapshots include textures and shadow targets. Resident-feed accounting must include hidden Main, shared GPU owners and completed upload buffers awaiting attachment, without counting never-uploaded CPU attributes as GPU allocations. Allocation high-water marks must include source transfers and pending targets."
```

```yaml spec-scenarios
- id: clay.perf_budgets.scenario.bundle
  given: ["A cold index route and a cold viewer route without source maps."]
  when: ["CDP records every required JavaScript response."]
  then: ["Index contains no viewer bytes, the shell meets its budget, and a Studio total over 300 KB gzip is reported as a warning."]
  covers: [clay.perf_budgets.bundle]
- id: clay.perf_budgets.scenario.idle
  given: ["The primary feed has settled, including a sixty-second held job."]
  when: ["An external timer observes ten seconds."]
  then: ["No render frames or scheduler callbacks run; moving presence had at most thirty frames per second and is now still."]
  covers: [clay.perf_budgets.idle]
- id: clay.perf_budgets.scenario.resource_accounting
  given: ["Two feeds share a real STL buffer and an upload or mode cache holds more arrays."]
  when: ["One lease releases, an upload cancels and the last lease releases."]
  then: ["Shared allocations count once; the survivor stays valid; pending and final release counters return to zero."]
  covers: [clay.perf_budgets.resource_accounting]
```

```yaml spec-verification
- kind: tagged_tests
  covers: [clay.perf_budgets.bundle, clay.perf_budgets.idle, clay.perf_budgets.resource_accounting]
```

StageContractTest executes the production scheduler and pending-state tests.
The Stage browser check measures real ten-second idle windows without a measuring
rAF loop. These checks do not establish multi-feed or actual device budgets.

studio_mount_test builds production assets and checks the import graph and
compression bounds. Production builds run esbuild followed by Terser's conservative
compression passes. The cache identity includes the optimizer and its pinned
dependencies. Studio reuses its emitted entry for mesh workers, which must prepare
and transfer meshes without a browser window. Glyph paths live in a cached SVG
sprite. Shell controls share one shell entry, without importing viewer code.
Colors and Curve Split retain small availability controls in Studio and import
their tool implementations on the first tool request or enabled server payload. Studio passes
the renderer dependencies into those implementations so three.js stays in its
viewer-only entry. Loading uses the existing dock notice while the stage keeps
drawing. Closing, changing selection, disconnecting or destroying the viewer
cancels pending activation. A failed import allows another attempt.
Execute the A1 cold/warm harness for actual wire sizes,
paint and joined-controls timings with identical hashed fixtures. Run twenty
cold and twenty warm samples per fixture/profile and retain raw samples,
median/p90/max, traces and filmstrips. Missing measurements and exceeded budgets
must fail. Actual iPhone evidence over the network remains required. Offline compression
and a test tag do not establish paint, wire size or device results.

E2's `assets/viewer-test/mesh-store.test.mjs` exercises real typed arrays,
worker transfers and a GL boundary with bounded chunk writes and cancellation.
The approved ExUnit wrapper executes that file and supplies the literal binding.
Stage.resources exposes retained CPU/GPU and pending upload counters for browser
measurements. This accounting clause does not register or replace the full
planned clay.perf_budgets.memory caps, four-feed eviction or actual phone process
measurements. Those obligations remain unchanged in the redesign plan.

E3 adds `assets/viewer-test/feed-cache.test.mjs` and the `feeds` browser check.
The latter uses owned copies prepared by `assets/perf/studio/fixtures.mjs`, records
p50/p90/large ledgers, checks both four-feed layouts including hidden Main,
exercises twenty eviction rounds and refuses the real over-40 MB phone fixture.
When A1 installs `__studioPerf` before mount, Viewer exposes `__clayPerf` feed
entry/exit, allocation peaks, scheduler counters and per-frame view batches.
This opt-in adapter leaves missing actual-device process memory unknown.

## Speed overhaul

Viewer orbit eliminates per-frame DOM thrash: `updateGizmo` writes SVG
attributes only on change and reorders axes only when depth order flips;
`ui.render` separates state updates from `place()` layout passes and exposes
`updateMotion` for playback frames; `placeTags` batches DOM reads before writes;
`rebuildGrid` skips unchanged bounding boxes; `SceneObjects` recolors existing
materials in place and supports optimistic `patchStyle`; `IDPicker` reuses one
`ShaderMaterial` per face side across picks. The singleton `meshStore` enables a
32 MiB LRU cache for released meshes and a 30 s warm idle worker pool (cleared on
`Stage.destroy`), while `new MeshStore()` defaults to zero LRU and zero idle
retention so deterministic resource-accounting tests remain unchanged. LiveView
WebSocket transport enables `compress: true`.
