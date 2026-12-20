---
id: agents.decision.compare_is_multicam
status: accepted
date: "2026-11-08"
affects:
  - agents.proposals_multicam.start
  - agents.proposals_multicam.shared_camera
  - agents.proposals_multicam.leader
  - agents.proposals_multicam.diff
  - agents.proposals_multicam.blink
  - agents.proposals_multicam.phone_admission
  - agents.proposals_multicam.review
  - agents.proposals.screens.board
  - agents.proposals.screens.start
  - agents.proposals_multicam.queue
  - agents.proposals_multicam.metrics
  - agents.proposals_multicam.copy_checks
  - agents.proposals_multicam.whole_take
  - agents.proposals.screens.pick
  - agents.proposals.metrics
  - agents.proposals.screens.review
  - clay.drafting_areas.render_slots
  - clay.studio_cues.owner_bridge
  - clay.studio_cues.usage
retires:
  - agents.proposals.screens.board
---

# Compare follows real contender work

## Context

The existing board polls saved chat and hides contender drafts. Its authored
render limit says two total while production reserves two of three for contenders.

## Decision

Subscribe the authorized parent to open contender projects and their draft feeds.
Recheck ownership on delivery and remove subscriptions on round close or pick.
Use event projections for activity, pictures, questions, narration and usage.
Keep a separate acknowledged cursor per contender and preserve original project
and draft identity in cue pages.

Keep eight turn slots, three global draft render slots with at most two held by
contenders, and the existing finish Score queue of two. Report wait positions
from the monitored scheduler. Debounce latest-copy fit/mechanics checks, refuse
superseded results and preserve unknown values and immutable first-run metrics.

## Consequences

F1 amends render_slots explicitly and admits working draft pictures. F2 replaces the board presentation with shared-camera Grid/Lead, hash differences and a named blink partner. Main remains the fourth reference for two or three contenders; four contenders blink against hidden Main. Grid leader changes only mark a tile. Lead leaves five seconds between reframes and stops on personal input. Talk stays usable and its collapse never dismisses a round.

The retired screens.board clauses move to proposals_multicam.review, start and shared_camera with their tests. Round details retain pictures, pickability, failures, unknown measurements and recorded labels. Read-only proposal pages remain available. F3 retains
ordinary whole-pick semantics. Mixed picks remain with I1 through I3. Full Score
runs only after a contender finishes; live checks cannot declare qualification.

The whole Take tray previews baseline object changes and their sources, with named
drafts left outside Main. Confirmation rereads the preview and retains the durable
engine claim, recovery, conflict, win and agent-switch rules. Only a committed pick
closes the tray and animates Main. Mixed picking keeps its separate contract.
