---
id: clay.decision.one_stage_many_views
status: accepted
date: "2026-11-08"
affects:
  - clay.stage.one_renderer
  - clay.stage.feed_isolation
  - clay.stage.context_restore
  - clay.stage.no_idle_frames
  - clay.perf_budgets.idle
  - clay.stage.worker_facet_order
  - clay.stage.hash_resources
  - clay.perf_budgets.resource_accounting
  - clay.stage.resident_views
  - clay.stage.primary_modes
  - clay.drafting_views.live_updates
---

# One Stage behind Viewer

## Context

Multiple feeds need resource sharing without sharing mutable paint, section or
selection state. Existing modes depend on the Viewer API and mesh identities.

## Decision

Keep that API above one Stage renderer/context and demand scheduler. Feed owns
scene objects, materials, role colors, sweep, selection and section. View owns
its rectangle, camera, navigation and chrome. Reset shadow/stencil state before
each draw. Restore GPU buffers, materials, textures and shadow targets from
retained CPU data without replacing meshes held by modes. Draw nothing at rest.
Cap presence alone at thirty frames per second, then keep it still after thirty
seconds. Personal navigation retains its normal cadence.

The architecture also assigns versioned mesh preparation to a worker and CPU/GPU
admission separately. E2 fetches and hashes authenticated STL bytes in a module worker. URL/version
leases share only after hashing, keyed by SHA-256 plus the preparation algorithm
version. Workers transfer immutable facet buffers, edges, parts and BVH. Mutable
materials, paint and marks belong to each object. Last-lease release cancels
pending work or disposes prepared buffers. Large GPU buffers upload in chunks
between frames; drawing swaps context-owned GL geometry while tools retain their
original non-indexed CPU attributes. Known materials compile before load settles.
E3 retains authorized manifests independently of their residency. View leases
protect visible feeds; unreferenced feeds evict in least-recently-used order.
Main remains the CPU primary even when four contender views hide it. Each tile
has a camera projection that follows Main's pose. Phone tiles convert mesh,
paint, edges and environment buffers to context-owned GPU geometry, release CPU
leases and pick through a one-pixel ID/depth pass in the same renderer. Context
restoration refetches those identities and preserves section/selection state.
Release old handles during loss and retain Main's pending shadow rebuild until
Main draws, including after a period as the hidden primary.
Measure authenticated URL lengths before admission. Unknown lengths refuse with
an explicit single-feed/step fallback. Reserve preparation space, account for
staged uploads, targets and mode caches, then enforce the CPU/GPU caps. Phone
Multicam refuses totals above 40 MB. Entering a Main mode releases view leases
and restores Main's full rectangle before mode callbacks run. The resident
client consumes only current scoped per-object cue rows for registered feeds,
without changing Main or selecting the updated feed.

## Consequences

E1 begins with one feed and preserves existing mode callbacks and snapshots.
Independent feed tests can verify local state before multiple views are admitted.
Context recovery relies on Three's reconstructed GL caches and retained scene
identities. Lost contexts suspend scheduling; destruction invalidates pending
loads. Numeric multi-view budgets and installed Local evidence remain separate
release gates.
