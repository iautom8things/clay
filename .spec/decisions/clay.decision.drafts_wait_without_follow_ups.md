---
id: clay.decision.drafts_wait_without_follow_ups
status: accepted
affects:
  - clay.print_flow
  - clay.drafting_rule
  - clay.agent_runtime
  - clay.drafting_rule.follow_up_once
  - clay.drafting_rule.unfinished_turn_not_done
  - clay.print_flow.asked_export
retires:
  - clay.drafting_rule.follow_up_once
---

# Drafts wait without follow ups

## Context

The accepted agent_builds_only_in_drafts decision still promises one follow-up and a forced status paragraph.

## Decision

Amend clay.decision.agent_builds_only_in_drafts to remove its follow-up promise while retaining design-in-drafts, copy-only Main mutation, first-landing baselines, exceptions and local-only clauses. Pending badges and Take replace the status paragraph; C1 changes policy and B5 presents the durable turn badge.

## Consequences

C1 accepts this together with the no-unasked-turn decision. B5 later proves live/log badge agreement. This does not relax the rule against claiming unlanded work done.
