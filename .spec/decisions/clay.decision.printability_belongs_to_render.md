---
id: clay.decision.printability_belongs_to_render
status: accepted
date: "2026-11-06"
affects:
  - clay.print_export
  - clay.drafting_areas
  - clay.drafting_pictures
---

# Keep printability with the checked render

## Context

The agent and the person use the same printability check. Keeping its report only
in a LiveView loses it on reload. Keeping it independently of geometry can claim
that an unchecked replacement part prints correctly.

## Decision

Save the report in the part's render metadata. Replacing that metadata for a new
render key removes the report. Record the render key and the checked Euler
rotation in the report. Ordinary and rotated checks share the render lock,
persistence and notification path. A rotated result names its checked pose in
the inspector and chat badge. An ordinary check replaces it with the original
pose. Store its image path relative to the project.
Notify open project pages when a check finishes and read saved reports on mount
and after a render.

When a copy adopts an exact draft render, carry its report and copy its image
into the destination. Stage that image until adoption succeeds. Main must retain
its own report after the draft is discarded. For parts with volumes, compare the
complete final STLs after composition, also on a cache hit. A matching body alone
cannot justify adopting a check. Rebind an adopted report to the destination's
render key while retaining the checked rotation.

Body cache promotion and demotion do not carry printability reports. A later
final check can replace the image at that part's path, so a body's older report
cannot be revived as a check of the current final part.

## Consequences

The UI and agent produce the same durable result. Cached renders retain their
checks, and changed renders need another check. A PNG from a run made before
reports were saved cannot reconstruct the original issues or summary.
