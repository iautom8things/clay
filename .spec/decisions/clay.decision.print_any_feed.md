---
id: clay.decision.print_any_feed
status: accepted
date: "2026-11-07"
affects:
  - clay.agent_runtime
  - clay.connector_printing
  - clay.cut_connector_workflow
  - clay.model_choice
  - clay.print_export
  - clay.studio_composition
  - clay.ui_feedback
  - clay.studio_shell
  - clay.project_access
  - clay.print_flow
  - clay.print_flow.source
  - clay.print_flow.scope
  - clay.drafting_areas
  - clay.drafting_views
  - clay.drafting_rule
  - clay.drafting_rule.new_project_stays_empty_until_a_copy
  - clay.drafting_views.controls_hidden
  - clay.drafting_views.read_only_on_the_server
  - clay.drafting_areas.tool_lists
  - clay.drafting_areas.material_reaches_the_chat
---

# Print an explicit owned feed

## Context

The old rules hide Print before the first copy and refuse exports from drafts.
The person needs to test a draft without landing it in Main.

## Decision

Allow an explicit owned feed snapshot for a parent-scoped immutable print job. Default Main after automatic follow and the selected draft after hand selection. Choose contenders explicitly. Store draft snapshots and packages under parent .clay/out/drafts/ outside draft sweep. Remove only the new-project hidden-Print clause. Parent-scoped print events join the draft read-only allowlist without enabling design edits.

## Consequences

Snapshot copied inputs before rendering so the source's hashes do not move.
Never run a job or write chat under a draft key. Never use latest-full as a
substitute for draft output. Keep verified packages readable after source sweep,
discard and parent folder moves. Refuse new requests after the source expires.
Tenant authorization and package integrity checks also protect draft downloads.
Operational export failures preserve available STLs in the requested scope.
Keep explicit non-Main package-view state independently of the live draft or
contender. That state controls both the server edit guard and the viewer's
read-only marker after source expiry. Refused moves restore the retained
package. Leaving the package view restores Main's actual scene before edits
become available.
