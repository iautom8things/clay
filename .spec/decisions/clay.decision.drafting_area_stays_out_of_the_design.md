---
id: clay.decision.drafting_area_stays_out_of_the_design
status: accepted
date: "2026-11-03"
affects:
  - clay.drafting_pictures
  - clay.drafting_notes
  - clay.drafting_sheets
  - clay.drafting_areas
  - clay.drafting_rule
---

# Keep the drafting area out of the design, and local

## Context

The goal was a drafting area, with nothing landing in the workspace early.
Today's turn already edits the real scene as it goes. Hosted turns run on a worker with no narrator, and
the hosted plan has its own review.

## Decision

Drafting items are chat entries and files under `.clay/workpad/`. They make no revision and don't touch the
scene, Objects, undo or History. There is no approval step on a sheet. The feature is local only: hosted
tools refuse and aren't listed, and worker prompts stay the same.

## Consequences

Until `clay.drafting_rule` lands, a turn that works directly in the project still shows its scene edits as
they do today, so a viewer can see half-built parts. After that, the agent's half-built work shows in a draft,
and the main design changes only by a copy and the tools named in the 2026-11-03 decision. The person's own edits still
apply directly. Each new tool and prompt section stays behind local-only checks. A separate plan could bring
this to hosted.
