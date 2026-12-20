---
id: agents.decision.proposal_undo_uses_history_restore
status: accepted
date: "2026-11-05"
affects:
  - agents.proposals
---

# Detect an undone pick from History

## Context

A round keeps its recorded choice and chosen agent after Undo. Its screen must
still distinguish that choice from a pick whose design remains in Main.

## Decision

Comparing object hashes cannot identify Undo after someone edits a part the
earlier winner changed. History therefore records the last successful restore's
revision and time in `.clay/history/restored.json`. A newer restore to the
round's before_revision identifies Undo even after edits and checkpoints.
A subsequent pick has a newer picked_at; Redo records a different restore target.

## Consequences

For older projects without this record, an exact match to the saved revision's
fingerprint also identifies an undone pick. The implementation does not parse
History's display labels or change the round's saved verdict.
Comparisons reads the same Undo check for its recent-round wording and league
wins. An undone verdict remains recorded, but contributes no win. Entries and
measured usage remain in the record.
