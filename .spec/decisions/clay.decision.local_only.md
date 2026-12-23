---
id: clay.decision.local_only
status: accepted
date: "2026-12-23"
affects:
  - clay.project_access
  - clay.uploads
  - clay.studio_shell
  - clay.studio_composition
  - clay.local_service
  - clay.agent_runtime
retires:
  - clay.checkpoint_reader.entry_cap
  - clay.drafting_comments.idle_and_screening
  - clay.drafting_comments.local_only
  - clay.drafting_rule.local_only
  - clay.drafting_sheets.local_only
  - clay.drafting_views.local_only
  - clay.local_service.transport
  - clay.screening_http.deadline
  - clay.studio_shell.hosted
  - clay.uploads.hosted_limits
---

# Clay runs only on its owner's machine

## Context

Clay carried an unfinished multi-user mode. It had a remote sandbox for each
turn, a model gateway, a usage ledger with billing, chat screening, a kill
switch, object storage and tenant retention. That mode is cancelled. Its
branches made every shared module harder to change and to test.

## Decision

Remove the mode. Clay runs as the Mac development service or as the packaged
Clay Local release, both for one owner. The release refuses to start without
`CLAY_LOCAL=true`. A migration drops the mode's empty tables and stops if one
holds a row.

Project ownership checks stay. They cost little, and agents, the browser and
MCP clients all pass through them.

## Consequences

Earlier decisions here still mention hosted Clay, workers and allowances. Those
parts describe code that is gone. `Clay.Hosted.enabled?/0` stays and answers
false, because an old migration calls it.
