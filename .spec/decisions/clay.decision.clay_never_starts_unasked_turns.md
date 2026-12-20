---
id: clay.decision.clay_never_starts_unasked_turns
status: accepted
affects:
  - clay.print_flow
  - clay.drafting_rule
  - clay.agent_runtime
  - clay.print_flow.asked_export
  - clay.drafting_rule.follow_up_once
  - clay.drafting_rule.assembly_guard_after_copy
retires:
  - clay.drafting_rule.follow_up_once
  - clay.drafting_rule.assembly_guard_after_copy
---

# Clay never starts unasked turns

## Context

The existing uncopied-work and assembly guards each authorize a new turn after the asked turn ended.

## Decision

Never start either guard follow-up. Pending draft work shows its names, badge and Take action and must not be called done. Keep correct work-hash classification, Main protection and technical retries within the already asked turn.

## Consequences

C1 retires exactly clay.drafting_rule.follow_up_once and clay.drafting_rule.assembly_guard_after_copy with scenarios/tags migrated to print_flow.asked_export and advice. Real Claude/Codex and eval prove zero unasked starts.
