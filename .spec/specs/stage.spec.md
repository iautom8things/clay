# Stage

E1 installs one primary feed behind the compatible Viewer API. E2 adds worker
preparation, versioned content identities and cancellable resource leases. E3 adds resident feeds, phone admission, GPU-only tiles and the primary-Main
handoff. The renderer API is ready for F2 to connect Multicam controls. This subject stays draft until installed Local verification.

```yaml spec-meta
id: clay.stage
kind: workflow
status: draft
summary: One renderer, demand scheduling and feed-owned scene state.
surface:
  - assets/js/viewer
  - assets/viewer-test/stage.test.mjs
  - assets/viewer-test/stage-check.js
  - test/clay/mesh_store_contract_test.exs
  - assets/viewer-test/mesh-store.test.mjs
  - assets/viewer-test/parts-parity.mjs
  - assets/viewer-test/feed-cache.test.mjs
  - assets/viewer-test/feeds-check.js
  - test/clay/feed_cache_contract_test.exs
  - py/tests/test_parts_parity.py
decisions:
  - clay.decision.one_stage_many_views
```

```yaml spec-requirements
- id: clay.stage.one_renderer
  priority: must
  statement: "Stage must own the sole WebGLRenderer/context, demand scheduler and per-view scissor rectangles. Feed owns scene objects/state; View owns rect/camera/navigation/chrome. Viewer methods and callbacks for Colors, Curve split, Texture, Guide, Plates, volumes, GLB and snapshots must remain compatible. Shadow/stencil state resets per draw."
- id: clay.stage.feed_isolation
  priority: must
  statement: "Materials, paint, marks, sweep, section, selection and transforms must stay feed-local even for identical object IDs and shared geometry. Shared camera pose uses each rect projection; changing a feed must not recolor or clip another."
- id: clay.stage.context_restore
  priority: must
  statement: "Context restoration must rebuild all GPU resources from valid retained identities and restore section, paint and selected feed without corrupting refcounts. Context loss cannot publish a stale generation."
- id: clay.stage.no_idle_frames
  priority: must
  statement: "A resting stage must schedule zero renderer frames and zero scheduler requestAnimationFrame callbacks over ten seconds. Static pending states must not keep a render loop alive."
- id: clay.stage.worker_facet_order
  priority: must
  statement: "A worker must fetch, parse, build edges, outline normals and the BVH, and prepare parts using transferables while preserving original facet order. Selection and render outlines must reuse the loaded STL buffers. Masks, paint and splits must match Python facet indices. Stale generations and destroyed views cancel preparation. Uploads over 4 MB must use frame-sized chunks and known materials precompile."
- id: clay.stage.hash_resources
  priority: must
  statement: >-
    Immutable mesh resources must key by STL content hash plus algorithm version
    and parse once across feeds. A worker must release the source with its hash.
    When hashes match, it must continue with the next uncancelled queued mesh
    without restarting. Stop the worker when the queue drains, its last lease
    is cancelled or preparation fails. Per-object data stays separate.
    Legacy hosted manifests without h must use authenticated URL/version
    identity until a parsed hash exists.
- id: clay.stage.resident_views
  priority: must
  statement: "Resident feeds must use refcounts and LRU with separate CPU/GPU ledgers including temporary uploads, targets and mode caches. Phone keeps CPU mesh data only for the primary feed, uses GPU-only other feeds and ID-buffer picking, caps GPU at 128 MB and CPU at 96 MB, and refuses Multicam over 40 MB with explicit single-feed/step fallback. Four contenders may keep Main hidden resident but never create a fifth visible tile."
- id: clay.stage.primary_modes
  priority: must
  statement: "Editing modes must act only on primary Main. Entering Colors, Curve split, Texture, Guide, Plates or volumes exits Multicam and binds Main; drafts remain read-only with orbit, measure and section inspection."
```

```yaml spec-scenarios
- id: clay.stage.scenario.one_renderer
  given: ["One primary feed behind the existing Viewer API."]
  when: ["The operator uses inspection and editing tools, resizes and takes snapshots."]
  then: ["One Stage renderer draws the view with its own projection and clean shadow/stencil state."]
  covers: [clay.stage.one_renderer]
- id: clay.stage.scenario.feed_isolation
  given: ["Two independent feeds have the same object ID and geometry."]
  when: ["One changes its theme, paint, sweep, selection, section and transform."]
  then: ["The other retains its own mutable state and materials."]
  covers: [clay.stage.feed_isolation]
- id: clay.stage.scenario.context_restore
  given: ["The primary feed has visible paint, section caps and a selection."]
  when: ["WEBGL_lose_context loses and restores the context."]
  then: ["Drawing pauses during loss and current geometry, paint, section and selection return without a new renderer or stale load."]
  covers: [clay.stage.context_restore]
- id: clay.stage.scenario.no_idle_frames
  given: ["A settled stage, including a held static pending job."]
  when: ["An observer watches ten seconds without a measuring animation loop."]
  then: ["Both renderer and scheduler callback counters stay unchanged after arrivals and measured replays settle, including a sixty-second held job."]
  covers: [clay.stage.no_idle_frames]
- id: clay.stage.scenario.worker_facet_order
  given: ["An asymmetric painted STL is preparing while another feed is destroyed."]
  when: ["The survivor selects and splits facets, including through a chunked upload."]
  then: ["Python and worker indices agree, stale work cannot publish, and release frees the buffers."]
  covers: [clay.stage.worker_facet_order]
- id: clay.stage.scenario.hash_resources
  given: ["Two authenticated URL versions contain identical STL bytes."]
  when: ["Both feeds load with a changed version queued, then one feed releases its lease.", "The last queued source arrives, fails or is cancelled."]
  then: ["Identical content parses once, the worker continues with the next source, the survivor remains valid, and changed content cannot alias it.", "The worker stops and holds no source bytes in all three cases."]
  covers: [clay.stage.hash_resources]
- id: clay.stage.scenario.resident_views
  given: ["Four contenders plus hidden Main face memory pressure on a phone."]
  when: ["An in-flight feed is evicted and the greater-than-40 MB fixture is requested."]
  then: ["References in surviving feeds remain valid, totals include hidden Main and the oversized round falls back visibly."]
  covers:
    - clay.stage.resident_views
- id: clay.stage.scenario.primary_modes
  given: ["A contender draft is visible in Multicam."]
  when: ["The person enters a Main editing mode or presses W/E/C/K on the draft."]
  then: ["Main becomes the primary editing view, while draft keypresses produce no edits."]
  covers:
    - clay.stage.primary_modes
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.stage.one_renderer
    - clay.stage.feed_isolation
    - clay.stage.context_restore
    - clay.stage.no_idle_frames
    - clay.stage.worker_facet_order
    - clay.stage.hash_resources
    - clay.stage.resident_views
    - clay.stage.primary_modes
```

`test/clay/stage_contract_test.exs` runs the production Stage node tests using a
world matrix from Clay.Scene. Literal tags bind that executed cross-language
contract. `make viewer-check CHECK=stage DEVICE=desktop|phone` checks real WebGL
loss/restoration and ten-second idle windows. Run areas, coloring, curve-split,
curve-split-drag, selection, plates, volumes and touch on both profiles. These
checks do not establish multi-feed budgets or actual iPhone/Local evidence.

E2 runs `node --test assets/viewer-test/mesh-store.test.mjs` and
`uv run --project py pytest py/tests/test_parts_parity.py`. These tests call the
production worker parser/kernels with real buffers and message transfers. Run
coloring, curve-split, curve-split-drag, selection and the Texture walkthrough in
one named headless browser. Measure settled-orbit long tasks and p90/large fixture
loads with the retained A1 harness. The ExUnit mesh-store wrapper binds the three E2 requirements and executes the
production-calling Node tests. Python parity still runs separately. The four-feed, phone admission and installed Local gates remain E3/J2.

E3 executes `node --test assets/viewer-test/feed-cache.test.mjs` through the tagged
ExUnit wrapper. Run `make viewer-check CHECK=feeds DEVICE=desktop|phone` headless
for four views, GPU picking, sections, ghosts, loss/restoration, ten-second idle,
hidden Main and twenty eviction flips. The desktop/phone memory matrix with A1's
hashed p50/p90/large fixtures, actual iPhone process memory and installed Local
verification remain required external evidence. Headless cadence does not prove
hardware frame-rate budgets. F2 owns the routed Grid/Lead controls.
