---
id: clay.decision.explicit_project_dispatch
status: accepted
date: "2026-11-07"
affects:
  - clay.studio_composition
---

# Keep project events behind explicit feature owners

## Context

ProjectLive owns the existing browser event protocol, authorization hooks and
feature state. The redesign needs separate handler files before presentation
and behavior changes begin. A3 is a pure move.

## Decision

Keep mount, ownership checks and the ordered Hosted, selected draft, allowance
and paused-edit hooks in ProjectLive. Dispatch each existing event to Conversation,
Feeds, Printing, Checks, Editing, Media, Plugins, ToolPanels or existing Comparison.
Keep literal handle_project_event forwarding clauses in ProjectLive and handler
clauses in the extracted owners. The existing authorization inventory and MCP
Parity scanner must continue to discover every event. Keep callback patterns,
parameter shapes, socket return shapes and pushed events unchanged.

Expose named functions for state loading, refreshes and cross-feature actions.
Shared owns tab and URL state, toasts, file URLs and display formatting. Use no
handler macros or generic event framework. Comparison uses Feeds for its viewer
state and retains its existing event API.

## Consequences

The extraction implements clay.studio_composition.event_contract and
clay.studio_composition.guard_order. The dispatch inventory and existing routed
LiveView jobs must continue to pass. A4 still owns narrow presentation components
and the unregistered feature_ownership requirement. This decision changes no
product behavior and provides no Clay Local verification claim.
