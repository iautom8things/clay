---
id: clay.decision.browser_feedback_before_work
status: accepted
date: "2026-11-06"
affects:
  - clay.ui_feedback
  - clay.agent_runtime.stopping_feedback
  - clay.drafting_comments.idle_and_screening
  - clay.history.async_sheet
  - clay.plugins.async_sheet
  - clay.plugins.chat_handoff
  - clay.print_export.layout_before_export
---

# Show that a press was heard before waiting for work

## Context

A silent press makes a slow server look unresponsive. LiveView acknowledges
an event before its async task or job finishes. Hidden menu items cannot
show pending feedback. Browser attributes that persist through patches can
also prevent later server selections from appearing.

## Decision

Keep pending styles in the component library and their delay and durations
in tokens.css. A menu push uses its visible trigger. Open sheets in the
browser, then read their data asynchronously. Retain a server busy flag or
job while work continues. Browser selection is provisional until the server
confirms it, and later server picks remain authoritative.

Stop has distinct browser and server markers. Idle clears the browser marker
without preventing another tab from announcing a later Stop. Agent.status
and broadcasts keep stopping visible until idle. Chat examples explain their
handoff and focus the composer. Print waits for layout before offering export.

## Consequences

Fast replies avoid a pending flash. Slow work stays visible after event
acknowledgement. Progress ticks do not repeatedly read plugin metadata.
Plugin examples still need a person to edit and send them. Layout and export
remain separate actions. These changes preserve the backend interrupt and
usage rules and the existing export package checks.
