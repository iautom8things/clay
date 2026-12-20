---
id: clay.decision.floating_chat_shell
status: accepted
date: "2026-11-07"
affects:
  - clay.drafting_areas
  - agents.antigravity
  - clay.drafting_comments
  - clay.studio_feedback.queued_turn
  - clay.studio_reel.turn_summary
  - clay.agent_runtime.usage_line
  - clay.agent_runtime.stop
  - clay.drafting_areas.parameterized_options
  - clay.drafting_areas.tells_drafts_apart
  - clay.drafting_notes.visible_in_strip
  - clay.drafting_pictures.bounded_page
  - clay.drafting_pictures.appears_unprompted
  - clay.drafting_pictures.outlives_looks
  - clay.drafting_pictures.one_turn_line
  - clay.drafting_rule.unfinished_turn_not_done
  - clay.studio_shell.floating
  - clay.studio_shell.destinations
  - clay.history.async_sheet
  - clay.studio_shell.url_compatibility
  - clay.studio_shell.phone
  - clay.drafting_views.switcher
  - clay.drafting_views.controls_hidden
  - clay.drafting_views.parameterized_designs_show
  - clay.drafting_views.read_only_tune
  - clay.model_choice.project
  - clay.plugins
  - clay.agent_runtime
  - clay.ui_feedback
  - clay.studio_feedback.ack
  - clay.studio_feedback.pending
  - clay.studio_feedback.reconnect
---

# Float the conversation beside the stage

## Context

The approved hybrid uses On Air's stage and Atoll's inset conversation. Removing
old bars must preserve their destinations, event arguments and read-only guards.

## Decision

Use floating place/back/title and Print/menu capsules, one Point/Fit/Section
cluster and a collapsible column. Talk, Parts and Checks retain the legacy tab
adapters. Parts contains Tune, media and selected-part tools. The command registry
reuses existing events and viewer availability. The place menu stays available
in viewing modes; an explicit pick leaves the mode before changing feeds.
Plugin run details retain their metadata and revision actions after Undo removes
the run's derived object. Native attachment links keep the mounted page connected.
Draft Parts and Tune stay read only. History and Guide commands identify Main
and switch there before opening their existing inspection context.

Agent/model/effort choices sit beside the composer on all viewport sizes.
Retain stopping and usage behavior. Keep pending feedback for every shell
clickable and disable server actions during reconnecting. After eight seconds,
Retry reconnects to read the existing operation; it never replays a mutation.
Only ordinary composer messages retain the existing offline queue behavior.

Record a turn start before its first tool and a terminal boundary after final
text and usage. A retry within that requested turn keeps the same identity.
Queued requests stay below the active card. Their next recorded start updates
receipt state. Summaries and nested tools share one card with the original
payer/window/pricing disclosures. Retained working pictures keep their current
lazy detail until H2 replaces it.

B5 replaces the leftover paragraph with named pending badges. Take submits a
person-requested copy through the existing agent message path. It never copies
implicitly or starts an unasked turn. H4 owns direct user landing and its conflict
and undo contract. Usage with no payer, window or price retains unknown values.

## Consequences

Legacy URLs and event names remain adapters. Collapse keeps the mounted chat,
text, detent, selection and round intact. The keyboard hook continues to report
the visible viewport. Phone question scrolling reserves room for the composer.
Checks names the selected feed and parts, with unknown and stale reports
distinguished. Visible findings omit internal hashes, geometry versions, object
IDs and file paths. Framing data attributes retain the identities the adapter
needs to reject a changed mesh. H2 owns the later replay scrubber and picture replacement.
Browser emulation does not establish a real iPhone or Clay Local result.

H2 replaces working PNG tiles with bounded named chapter chips and the Drafting
area modal with a nonmodal chapter-detail region beside the stage. The region
keeps all old pictures, notes, badges, named option values, failures, zoom and
comment routing. Completed turns still load their material only on request.
Talk exposes the lazy History index through the existing URL and event adapter.
Selecting a chapter changes only the browser drawing; Restore requires its
existing explicit confirmation and retains Undo. Only replay shows a scrubber
and Back to live, which uses the newest live generation received while seeking.
