---
id: clay.decision.follow_defaults_each_turn
status: accepted
date: "2026-11-08"
affects:
  - clay.studio_feedback.startup
  - clay.studio_composition.event_contract
  - clay.studio_director.default_each_turn
  - clay.studio_director.touch_holds
  - clay.studio_director.authority
  - clay.studio_director.framing
  - clay.studio_director.rate
  - clay.studio_director.captions
  - clay.studio_director.handoff
  - clay.studio_director.reduced_motion
  - clay.drafting_views.flip_shows_the_draft
  - clay.drafting_views.nothing_leaks
  - clay.drafting_views.read_only_on_the_server
  - clay.drafting_views.read_only_in_the_viewer
  - clay.drafting_views.follows_the_agent
  - clay.drafting_views.returns_after_a_copy
  - clay.drafting_views.flip_by_hand_stays
  - clay.drafting_views.holds
  - clay.drafting_views.dwell
  - clay.drafting_views.turn_end_clears
  - clay.drafting_views.reload
  - clay.drafting_views.show_user
  - clay.drafting_views.real_turns
  - clay.drafting_rule.thinking_progress
  - clay.studio_cues.owner_bridge
---

# Follow each asked turn and hand off on touch

## Context

The previous five-second follow and unconditional fit rules could move a camera
after the person had taken it. Tab recovery also forgot ordinary camera input.

## Decision

Follow each asked turn. The server authorizes page project, turn, feed and hold.
The client owns camera pose and shots. First camera touch cancels pending motion
before transport and holds without a timeout. Resume or Shift-L returns to the
latest target. Turn end clears hold and keeps the selected feed in place.
Protect typing, the conversation column and edit modes. Preserve same-box poses.
Use two-second shots, at least 2.5 seconds between moves and at most eight per
minute. Reduced motion uses still poses. Captions use cue grammar when narration
is absent and retain thinking counts and the scheduled 90-second hint.
Validate same-turn tab recovery. Never put draft identity in the URL. Keep
area_pick as an adapter and keep every non-Main view read-only.

Use the saved turn_start entry UUID for director turns, live activity turn_id,
recovery and cue admission. Keep the activity timestamp in its separate turn field.
Use draft:<id> on the Studio wire and convert to owner-validated legacy area IDs
inside Feeds. Repeated personal camera keys accumulate from their pending target.
Only director-owned motion is cancelled during handoff.

## Consequences

ProjectLive needs explicit event routing and allowlist entries. Conversation
publishes turn boundaries through the shared feed state. The viewer stylesheet
owns the caption and Resume positions because both affect framing. Historical
cue pages still acknowledge delivery but cannot steer a current turn.
Real backend walkthroughs and installed Local evidence remain required; protocol
tests alone do not establish those operator results. D3 does not deploy Local.

The lazy shell queues director authority and cue pages beside legacy viewer
events. It must replay them before later page state so startup cannot lose a
hold, a turn boundary or an acknowledgement.
