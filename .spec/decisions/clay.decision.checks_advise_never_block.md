---
id: clay.decision.checks_advise_never_block
status: accepted
affects:
  - clay.print_flow
  - clay.drafting_rule
  - clay.agent_runtime
  - clay.print_flow.advice
  - clay.print_flow.asked_export
  - clay.drafting_rule.assembly_guard_after_copy
retires:
  - clay.drafting_rule.assembly_guard_after_copy
---

# Checks advise never block

## Context

The existing assembly guard starts a follow-up and can obstruct a requested export over advisory findings.

## Decision

Treat fit/mechanics/assembly/printability findings as advice, report once and export on request. Run turn-end Main checks as visible advisory jobs in Agent and eval. Remove the exact assembly follow-up requirement with the no-unasked-turn ADR. Physical impossibilities and operational errors keep separate states.

## Consequences

C1 changes prompt, guard, eval and documentation together. It preserves CLI Main-write guards, copy baselines and connector admission/qualification/consent refusals.
