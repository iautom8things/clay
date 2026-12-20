---
id: clay.decision.print_usage_polish
status: accepted
date: "2026-11-08"
affects:
  - clay.print_flow
  - clay.print_export
  - clay.connector_printing
  - clay.cut_connector_workflow
  - clay.print_flow.errors
  - clay.agent_runtime
  - clay.agent_runtime.usage_line
---

# Recover print extras and shorten turn usage

## Context

Stale seam plans prevented printing and exposed plugin instructions in the sheet.
Usage repeated the model and every token count above its existing disclosure.

## Decision

The Print sheet offers one press to print without failed extras. The new package
omits the saved extras without changing the source. The sheet names the omitted
features in plain words and retains STL recovery and Try again. Talk job
progress and its Why disclosure use the same plain recovery language. The agent's
export_print error keeps its precise cause and recovery instructions. The bypass
uses export_again with an explicit option and the same hosted and ownership guards.
A normal print still takes two presses. Cancellation and source scope still apply.
On cold Main, a layout failure other than a physical refusal continues into the
shared export chain. That chain retains the structured preparation error and
publishes its scoped recovery report. The sheet replaces the layout failure with
that job's progress and recovery actions, including when no layout exists.
When omission completes without a Main layout, the viewer leaves the failed
plate mode and shows the immutable package's geometry. Reopening reuses that
preview without replanning saved extras. Leaving Print restores Main's scene.
The option belongs to full and draft exports. Stored replacement admission and
its prohibition on extras remain in force. No cut or connector is changed.

Turn cards show one short usage summary with payer, reported plan utilization
and reset, and a cents-rounded estimate. Missing data stays unknown. Token counts,
the precise estimate and its pricing source live in the existing closed disclosure.
Billed payers retain their payer label and estimate, with tokens under Usage details.
Textual usage reports keep their full detail.

## Consequences

Omission is explicit and recorded in the immutable package. An extras-free request
has its own job identity. Retry keeps the original source and restores normal extras.
Browser evidence uses disposable projects and labelled fixture usage, not a real bill.
