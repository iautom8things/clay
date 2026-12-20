---
id: clay.decision.cue_chapters_and_checked_targets
status: accepted
date: "2026-11-08"
affects:
  - clay.studio_composition.feature_ownership
  - clay.studio_cues.per_object
  - clay.studio_cues.recovery
  - clay.agent_runtime
  - clay.drafting_areas
  - clay.drafting_pictures
  - clay.drafting_rule
  - clay.studio_feedback.bounded_updates
  - clay.studio_reel.cue_chapters
  - clay.studio_shell.checked_targets
---

# Bind conversation chapters and checked geometry

## Context

Phase ticks reinserted the whole turn. A finding identified an object by its ID,
which another feed or a later mesh could reuse. D4 requires bounded updates and
truthful targets while H1 and H2 still own durable replay and seeking.

## Decision

Build up to eight cue chapters in the browser from the authorized cue pages.
Preserve failed attempts and subsequent retries as separate chapters. Count real
part completions without storing another event history. Replay snapshots and
continuations through the same reducer. Delivery keeps older-generation chapter
facts separate from current geometry cues. The two lists together stay within
one 64-row page and share its authorization, cursor and acknowledgement. Keep the tool summary fallback for old
logs and hosted checkpoints, and keep the existing lazy working-picture detail.

Local phase activity reaches Talk through the existing coalesced cue page,
with one forced long-thinking milestone when its timer expires. Cues owns
subscription and cursor state; Conversation derives the activity payload.
A mounted Talk card requests the same authorized resume used on reconnect.
Phase activity changes no turn stream item. Coalesce accumulated tool, narration
and picture updates onto one trailing timer with at least a second between
ordinary inserts. Initial and terminal lifecycle boundaries settle immediately.
They do not wait for a tool timer. A terminal boundary cancels the pending insert.

Checks derives targets from the selected feed's structured report and manifest.
Each action carries the checked input hash, feed, raw mesh hash, URL and pose.
The viewer verifies project, feed, hash, URL and pose at activation, before camera
movement or temporary selection. Unknown, stale and ghost targets offer no action.
Hover and focus temporarily highlight a part. A button frames it on explicit click
or keyboard activation. These are local viewer actions, with no server event,
design write or turn admission. Existing fit_pair requests also validate the
current fit basis and pair on the server.

## Consequences

Socket state adds one pending turn reference and one timer, never a cue list.
The existing bounded volatile cue journal can reconstruct chapters on tab reload.
A BEAM restart or retired journal falls back to recorded tool summaries. Durable
replay, chapter seeking and its scrubber remain staged for H1 and H2. Existing
picture access remains until H2 replaces it.

The next render generation exceeds both the runtime counter and the persisted
feed generation. A BEAM restart must not make a reused draft reject its real
render or retry as stale. Render admission remains under the existing project
render lock and stale producers remain refused.

Local tool admission generates a call ID. The dispatcher scopes that identity
around execution and Workpad copies it into the admitted render context. Render
workers inherit that context through their existing options. Completion retains
the original call ID while reading the feed's current generation. The scope
restores on exceptions and applies only to the same project, feed and turn.
This keeps concurrent scene, measure and render calls from borrowing each
other's chapters. Old cues can bind a single pending render tool; ambiguous
legacy renders get a separate Build parts chapter rather than guessed ownership.

The browser retains one latest generation and active render owner per feed.
Settlement clears the owner but keeps the generation watermark until reset.
Late part results from that generation are ignored even after chapter eviction
or while a retry awaits admission. This adds no event history and leaves failure,
retry and contender cue behavior intact.
