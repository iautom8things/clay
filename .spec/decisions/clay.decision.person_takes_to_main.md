---
id: clay.decision.person_takes_to_main
status: accepted
date: "2026-11-08"
affects:
  - clay.studio_sheets
  - agents.proposals
  - clay.cut_connector_workflow
  - clay.drafting_comments
  - clay.drafting_notes
  - clay.drafting_pictures
  - clay.drafting_sheets
  - clay.print_export
  - clay.project_access
  - clay.studio_composition
  - clay.studio_cues
  - clay.studio_director
  - clay.studio_landing.take
  - clay.studio_landing.baseline
  - clay.studio_landing.undo
  - clay.studio_landing.discard
  - clay.drafting_areas.copy_into_main_is_a_normal_edit
---

# Person takes draft work into Main

## Context

Existing agent copies share one turn-end revision; user landing needs immediate Undo and the same clean baseline.

## Decision

Use Copy.copy/5 for authorized user Take with immutable family closure, identical pulled/clean/Main watch updates and one immediate user checkpoint/revision. Notify the next tool result, do not mark a manual camera hold and support safe discard with Main fallback.

## Consequences

H4 preserves agent copy grouping, adoption/first-landing Undo and unrelated-edit refusal. Discard cancels stale work while keeping chat/replay.

## Shared-path preservation

The MCP hook adds a Local-only notice after the existing authorized tool call.
It keeps content blocks and metadata, then lets comment delivery keep its own
receipt protocol. It neither changes connector admission nor starts a turn.
The two new UI events retain central ownership, hosted and allowance guards.
The copy engine still owns file closure, conflict checks and render adoption.
Render admission now checks that a draft still exists while holding its render
lock, so stale callers cannot recreate discarded output. Main renders retain
their existing behavior. The linked subjects add H4 preservation scenarios
without changing their requirements.
