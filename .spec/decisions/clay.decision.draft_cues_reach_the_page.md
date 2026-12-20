---
id: clay.decision.draft_cues_reach_the_page
status: accepted
date: "2026-11-07"
affects:
  - clay.studio_cues
  - clay.studio_cues.owner_bridge
  - clay.studio_cues.per_object
  - clay.drafting_areas.isolated_from_main
  - clay.drafting_views.live_updates
  - clay.drafting_notes
  - clay.drafting_notes.post_note_contract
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

# Keep draft print files under the parent

## Context

The old rules hide Print before the first copy and refuse exports from drafts.
The person needs to test a draft without landing it in Main.

## Decision

Amend clay.decision.drafts_are_folders_with_no_symlinks only for parent-owned explicit draft-export storage. Drafts remain real copied folders without symlinks. Only copy changes Main. History and plugin calls still refuse draft. Jobs and chat use the parent key. D2 authorizes parent-scoped studio cues and labelled partial render notifications for open owned drafts. Resolve the parent, tenant, feed and directory before publishing. Rebase cue file URLs through the parent file route. These messages cannot replace Main or start following. post_note accepts an optional object and local point validated against that feed; it remains one note and no tool step.

## Consequences

Snapshot copied inputs before rendering so the source's hashes do not move.
Never run a job or write chat under a draft key. Never use latest-full as a
substitute for draft output. Keep verified packages readable after source sweep,
discard and parent folder moves. Refuse new requests after the source expires.
Tenant authorization and package integrity checks also protect draft downloads.
Operational export failures preserve available STLs in the requested scope.
