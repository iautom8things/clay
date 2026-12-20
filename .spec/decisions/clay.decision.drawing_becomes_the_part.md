---
id: clay.decision.drawing_becomes_the_part
status: accepted
date: "2026-11-08"
affects:
  - clay.studio_sheets.arrival
  - clay.studio_sheets.motion_limits
  - clay.studio_sheets.registration
  - clay.studio_sheets.fallback
  - clay.studio_sheets.check_replay
  - clay.studio_sheets.facet_mask
  - clay.drafting_sheets.contract
  - clay.drafting_sheets.agent_sees_it
  - clay.drafting_sheets.readable_on_a_phone
  - clay.drafting_pictures.recorded_on_take
---

# Keep the measured drawing beside real geometry

## Context

The agent PNG remains evidence. The stage needs actual dimensions and a plane
in the model's coordinate system before it can register that drawing.

## Decision

Preserve the original PNG and tool result. Add bounded finite origin and
orthonormal plane axes per view, defaulting to XY for plan and XZ for side.
Publish an authenticated pointer to structured data after its PNG exists.
Keep the PNG's measured label layout in canvas textures at its exact mm scale.
Register to the first published and loaded real bbox in 400 ms. Error over
3 mm or 5 percent gives a side pane at 30 percent without scaling the model.
Keep an original-image zoom link. H2 replaces the legacy modal path with nonmodal chapter detail while retaining the original PNG, measured evidence and pinch zoom.

## Consequences

The body alone determines registration. Sweeps, pockets, held items and dimension
annotations cannot enlarge the expected part bounds. A missing body or real mesh
cannot claim registration.

G2 publishes measured check inputs as authenticated, hash-named files. Fit keeps
exact worst-pose matrices and immutable collision bytes. Assembly keeps checked
joint frames/ranges, copy poses, motion frames and the solver sequence. Printability
rotates original STL triangles in Python, preserves facet indices through sliver
filtering and binds measured normals/angles to the source hash and print transform.
Missing inputs stay unknown. A picture never establishes a collision pose.
G3 draws only loaded, hash-verified STL arrivals. New parts print in over 800 ms;
edits keep the outgoing mesh for a 200 ms crossfade. Check replay uses temporary
draw poses and restores every live transform after rendering. Fit travels for
1200 ms with a 300 ms worst-pose hold. Assembly follows the measured solver order
with 700 ms separation/settle per step. Coral collision contours and amber facet
edges carry luminance cues alongside color. Reduced motion draws still poses.
Presence shares the demand scheduler, freezes its rim after ten seconds and its
band after thirty seconds, then requests no frames. No effect writes scene data.
