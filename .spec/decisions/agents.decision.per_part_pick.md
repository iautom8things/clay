---
id: agents.decision.per_part_pick
status: accepted
date: "2026-11-08"
affects:
  - agents.proposals_mixed_pick
  - agents.proposals
  - clay.drafting_areas
---

# Plan each part's source before mixed Take

## Context

An ordinary winner owns one contender result. A base from A and latch from B
needs explicit source closure and cannot truthfully count a winner.

## Decision

Plan immutable part-to-snapshot closures, show dependency additions and refuse
shared-file/version conflicts before writes. Keep connected cut families
indivisible where required. Never split arbitrary SCAD syntax or rename inputs
automatically to conceal a conflict. A refusal names the conflicting file and
objects and offers Rename in one contender.

I2 journals one composed landing with full before/after provenance and one
revision. Mixed/partial verdicts must keep the parent agent and record no league
win. I3 exposes the tray, composed preview and equivalent phone choices.
Clay never starts an unasked turn.

## Consequences

I1 implements source closure and read-only conflict detection. Its planner takes
a freshly loaded round. The committing caller must reload that round and
revalidate the plan under the destination and round locks. A successful plan is
not authorization to copy its required additions without showing them.

I2 implements persistence, recovery, Undo and saved eval provenance.
I3 implements UI confirmation and verdict presentation through the existing routed comparison events. The composed preview renders in a disposable directory outside Main inputs, checks its hashes against the commit composition, and uses authenticated parent asset routes. Confirmation revalidates the immutable plan. Required additions need explicit consent. Existing whole-pick rules and both proposal ADRs remain intact.
