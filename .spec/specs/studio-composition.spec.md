# Studio composition

ProjectLive keeps authorization and explicit dispatch callbacks. Conversation,
Feeds, Printing, Checks, Editing, Media, Plugins and ToolPanels own their handlers
and state helpers. Comparison keeps its existing owner. I3 extends compare_pick and compare_confirm
with an explicit parts mode and uses tagged preview results on comparison_start for
composed preview. Accepted commits run under Clay.TaskSup and report through saved round state and broadcasts. Existing whole-pick parameters and effects remain;
ProjectLive continues to apply its authorization and hosted guards first. Shared exposes tab, URL,
toast and JSON shaping helpers through named functions.

A3 registers the event and guard contracts from
the redesign plan. A4 registers the narrow
presentation boundaries and feature lifecycle ownership. This
subject stays draft until the redesign's browser, real-agent and Clay Local
verification is complete. The extraction decision records its module boundaries and compatibility rules.

```yaml spec-meta
id: clay.studio_composition
kind: workflow
status: draft
summary: Explicit feature dispatch with unchanged events and central guards.
surface:
  - lib/clay_web/live/project_live.ex
  - lib/clay_web/live/project
  - lib/clay_web/live/project/comparison.ex
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.follow_defaults_each_turn
  - clay.decision.turns_are_broadcasts
  - clay.decision.print_delivery
  - clay.decision.print_any_feed
  - clay.decision.explicit_project_dispatch
```

```yaml spec-requirements
- id: clay.studio_composition.event_contract
  priority: must
  statement: "ProjectLive must retain every existing event name, parameter shape, socket return shape and pushed side effect while dispatching to explicit feature owners. Conversation additionally owns the pending-queue events (queue_edit, queue_cancel_edit, queue_save, queue_cancel, queue_steer, queue_send_now) and forwards {:agent_queue, _} updates, and the held first message's events (held_retry, held_send, held_missing), whose stall timer (:held_stalled) goes to HeldRequest. Printing also handles export_unsliced for 1-click unsliced 3MF downloads and plates_dismiss for Print's too-big notice behind the same central guards. Editing also handles quick_color, stage_printer, auto_arrange and fit_to_bed behind the same central guards. Comparison executes whole-proposal Take (compare_pick with id and compare_origin_pick) in one click while keeping the Take tray for explicit parts mode (compare_pick and compare_confirm with mode parts), with preview results tagged on comparison_start and accepted commit results observed through persisted round broadcasts. Multi-file upload queue, uploaded media file actions and file removal events (trace_pick_photo, trace_remove_photo, media_file_use, media_file_remove, fit_claim_pick_photo, fit_claim_remove_photo, texture_pick_image, texture_remove_image, compare_file_remove) route to Media, Checks, ToolPanels and Comparison behind the same central guards. Color Simplify events (color_simplify_form, color_clean_specks, color_simplify) route to ToolPanels behind the same central guards. area_pick remains a compatibility adapter. Feeds owns feed_pick, hold and release with explicit project, turn and feed validation."
- id: clay.studio_composition.guard_order
  priority: must
  statement: "Ownership, Hosted/ChatOnly, selected feed, allowance and edit guards must run before feature dispatch in that order. Forged draft, hosted and foreign writes must leave files and jobs unchanged."
- id: clay.studio_composition.feature_ownership
  priority: must
  statement: "ProjectLive must compose narrow Stage, Talk, Parts, Checks, PrintSheet and Overlays components with explicit attrs and small dispatch callbacks. Feature handlers own init/load/refresh. Clay.Studio keeps its existing model/reference actions. Large cue histories must not enter socket assigns."
```

```yaml spec-scenarios
- id: clay.studio_composition.scenario.h4_preservation
  given: ["An owned draft is selected."]
  when: ["The person sends take_parts or draft_discard."]
  then: ["ProjectLive keeps its central guards and routes the two explicit actions to Feeds; existing event owners and argument shapes remain intact."]
  covers: [clay.studio_composition.event_contract]
- id: clay.studio_composition.scenario.d1_cue_dispatch
  given: [A mounted project with Main or a read-only draft selected.]
  when: [The browser acknowledges or resumes its authenticated studio subscription.]
  then: [Cues owns delivery state and the central guards preserve Main without retaining cue history in the socket.]
  covers: [clay.studio_composition.event_contract, clay.studio_composition.guard_order, clay.studio_composition.feature_ownership]
- id: clay.studio_composition.scenario.c4_package
  given: ["The Print handler retains an immutable package ID, including a missing package."]
  when: ["ProjectLive renders PrintSheet and its delivery component."]
  then: ["The handler passes that ID through the feature boundary so retry preserves scope without falling back to a full export."]
  covers: [clay.studio_composition.feature_ownership]

- id: clay.studio_composition.scenario.c3_source
  given: ["An owned draft is selected while Main editing is unavailable."]
  when: ["The person submits print_source or a Main edit."]
  then: ["Printing receives the validated source through the central guards. A Main edit still refuses before changing files."]
  covers: [clay.studio_composition.guard_order]

- id: clay.studio_composition.scenario.event_contract
  given: ["A routed project with the pre-extraction event inventory."]
  when: ["Each event is submitted with its existing arguments."]
  then: ["The same owner action and socket pushes occur through the extracted handler."]
  covers:
    - clay.studio_composition.event_contract
- id: clay.studio_composition.scenario.guard_order
  given: ["Owned Main, a selected draft, a hosted page and a foreign project request."]
  when: ["An edit event is forged across each boundary."]
  then: ["The central guard refuses before invoking a mutating handler or starting a job."]
  covers:
    - clay.studio_composition.guard_order
- id: clay.studio_composition.scenario.feature_ownership
  given: ["The extracted Conversation, Feeds, Printing, Checks, Editing, Media, Plugins and ToolPanels plus existing Comparison."]
  when: ["The project mounts, refreshes a feature and receives a burst of cues."]
  then: ["Each component receives its own inputs, handlers refresh their state and no large cue list accumulates in ProjectLive."]
  covers:
    - clay.studio_composition.feature_ownership
- id: clay.studio_composition.scenario.d4_cue_chapters
  given: ["A requested turn emits coalesced phase pages while Talk mounts or remounts."]
  when: ["Cues accepts an authorized page and Conversation draws its current activity."]
  then: ["Cues retains only its subscription and cursor, Conversation derives the bounded activity payload, and the browser reconstructs chapters through the same resume path without retaining cue history in socket assigns."]
  covers: [clay.studio_composition.feature_ownership]
- id: clay.studio_composition.scenario.f1_contender_progress
  given: ["An authorized parent board mounts during a contender turn, or a proposal page awaits a pick."]
  when: ["Narration, tools and follow-up boundaries arrive, or the parent pick succeeds or fails."]
  then: ["Comparison projects events into the card's rendered turn without reading chat history. Pending proposal pages receive only their authorized parent round lifecycle, navigate on success and expose failure for retry. Their lifecycle subscription ends on completion or revoked ownership; parent chat never joins the proposal conversation."]
  covers: [clay.studio_composition.event_contract, clay.studio_composition.guard_order, clay.studio_composition.feature_ownership]

- id: clay.studio_composition.scenario.f3_take
  given: ["An authorized parent or proposal page opens the whole Take tray."]
  when: ["The person confirms and the durable pick commits or refuses."]
  then: ["Comparison rereads the preview, requires fresh review after changes, and retains conflicts for retry. Only a committed parent pick pushes viewer:scene followed by multicam:taken and offers before_revision Undo. Proposal pages navigate to the parent only after success."]
  covers: [clay.studio_composition.event_contract, clay.studio_composition.feature_ownership]
- id: clay.studio_composition.scenario.fast_event_and_mount_guards
  given: ["A connected project page receives high-rate info updates, read-only clicks and malformed event params."]
  when: ["ProjectLive routes events and info messages through its feature modules."]
  then: ["Central authorization deduplicates the event check, skips per-token DB queries while preserving sensitive boundary checks, skips allowance DB queries on ordinary read events, and feature catch-alls ignore malformed params without crashing the LiveView."]
  covers: [clay.studio_composition.event_contract, clay.studio_composition.guard_order, clay.studio_composition.feature_ownership]

```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_composition.event_contract
    - clay.studio_composition.guard_order
    - clay.studio_composition.feature_ownership
```

Run project_dispatch_test and the existing project_live, area_live, project_hosted,
project_revocation, project_colors, project_curve_split, print_mode and
comparison_live ExUnit files, plus test/clay/mcp_parity_test.exs. The complete
redesign remains unverified on Clay Local until J2.

A4 also runs project_composition_test with project_live, area_live, print_mode and
mcp_parity tests. Open every existing mode in a browser on an isolated development
server. Component rendering alone does not establish the operator walkthrough.

The shell's future layout, palette, phone and hosted requirements remain in the
redesign plan for B3, B4, H2 and J1. A4 preserves the existing shell.

C3 routes print_source through Printing after central authorization. The draft allowlist permits only parent-owned explicit print requests and retries. PrintSheet receives source options and the scoped job ID; Main editing remains refused while a draft is selected.

D1 dispatches studio_ack, studio_resume and studio delivery messages to the Cues
feature. Cues initializes its own subscription and scalar cursor. Existing central
guards remain before dispatch; read-only draft and allowance views may acknowledge
or resume delivery without editing Main. Run project_dispatch_test,
project_composition_test and studio_cues_test.

D3 routes feed_pick, hold and release through Feeds under the same central guards. Conversation publishes asked-turn boundaries through Feeds so mount and live changes share authority state.

## Speed overhaul

`ProjectLive` reuses the project already authorized at mount, deduplicates the
per-event `Authz.authorize` check when the `:handle_event` hook has already
verified the event, skips `check_allowance` DB reads on ordinary read-only
events (refreshing once if `pad_comment` flagged `allowance_stale`), defers
heavy Checks, Media, Feeds and Jobs loads to `connected?/1`, and routes
`:flush_chat_draft` to `Conversation.info/2`. Feature submodules include
defensive catch-all `handle_project_event/3` clauses for malformed params while
`ProjectLive.handle_project_event/3` retains strict top-level event ownership.
