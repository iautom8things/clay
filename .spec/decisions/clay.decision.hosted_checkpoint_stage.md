---
id: clay.decision.hosted_checkpoint_stage
status: accepted
date: "2026-11-07"
affects:
  - clay.studio_shell.hosted
  - clay.studio_shell.destinations
  - clay.studio_shell.phone
---

# Keep the hosted checkpoint boundary

## Context

Hosted has its own Runner transport and shows promoted checkpoint geometry.
It cannot provide Local draft, recorder, slicing or model-selection capabilities.

## Decision

Share the floating shell and its existing progress captions and one turn card.
Retain allowance decisions, read-only state, page limits, authentication and
per-part STL downloads. Hide Local-only command destinations. Refuse export_open,
plates actions, drafts, Compare, pins, replay recording and agent selection.
Do not change Runner or worker transport.

## Consequences

Hosted receives the same navigation and keyboard behavior. Geometry remains
checkpoint-only. J1 still owes the complete hosted operator sweep.
