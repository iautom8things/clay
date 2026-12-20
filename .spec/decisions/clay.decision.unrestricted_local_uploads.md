---
id: clay.decision.unrestricted_local_uploads
status: accepted
date: "2026-12-18"
affects:
  - clay.uploads
  - agents.proposals
  - agents.proposals_multicam
  - clay.agent_runtime
  - clay.drafting_rule
  - clay.studio_composition
  - clay.studio_cues
---

# Unrestricted multi-file uploads in owner-local mode

## Context

Owner-local Clay (the local dev service and packaged Clay Local) inherited
multi-tenant upload limits from hosted Clay: an 8-file cap in the Make bar and
Chat composer, a 1-file cap on Add mesh, Trace, Fit claim, Texture and Fit
calibration, a 20/min upload rate limit through `RateLimitedUploadWriter`, an
8 MB `Plug.Parsers` ceiling, missing `.scad` MIME registration, missing `.3mf`
mesh normalization, and single-file assumptions in `Clay.Pipeline` and Compare.

## Decision

Owner-local mode (`not Clay.Hosted.enabled?/0`) removes local file-count,
byte-size and upload-rate limits across every upload surface by setting
practical unbounded LiveView caps (`Clay.Uploads.local_max_entries/0`,
`Clay.Uploads.local_max_file_size/0`), bypassing `RateLimitedUploadWriter`, and
raising `ClayWeb.Plugs.Parsers` for non-LiveView routes. Multi-file batches use
collision-proof destination filenames, preserve every uploaded file through
`Clay.Pipeline` and Compare, register `.scad` as `text/x-openscad` while keeping
uploaded `.scad` files inert under `.clay/media`, import multi-mesh/3MF/STEP
batches with a single render at batch end, expose `phx-drop-target` on the Chat
composer, provide multi-photo queues with active working image selection for
Trace, Fit claim, Texture and Calibration coupon, and cancel rejected entries so
remaining valid files never stall auto-submission.

Hosted Clay (`Clay.Hosted.enabled?/0`) preserves its existing multi-tenant caps,
S3 staging, admission rate limiting, worker-only archive/image validation, and
8 MB HTTP parser ceiling. Pin crops (`:pin_crop`) keep their bounded 1 MB cap.

## Consequences

Local users can drag and drop arbitrary batches of photos, videos, meshes,
3MFs, STEPs, SCADs and reference files across every surface without hitting
arbitrary caps or rate limits. Hosted multi-tenant safety and archive validation
stay enforced.
