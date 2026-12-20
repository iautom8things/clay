---
id: clay.decision.pins_are_comments
status: accepted
date: "2026-11-08"
affects:
  - clay.drafting_views.read_only_on_the_server
  - clay.studio_pointing.anchor
  - clay.studio_pointing.crop
  - clay.studio_pointing.delivery
  - clay.studio_pointing.idle
  - clay.studio_pointing.stale
  - clay.studio_pointing.recovery
  - clay.drafting_comments.composer_unchanged
  - clay.drafting_comments.idle_and_screening
  - clay.drafting_comments.trust_boundary
  - clay.drafting_comments.visible_state
---

# Pins use authenticated comments

## Context

Current comments address pad items; a stage face needs an owned mesh identity and local anchor.

## Decision

Extend comments with project/feed/object/hash, local point/normal/box and bounded uploaded crop. Keep the authenticated key/ref next-result receipt protocol; do not require a pad item for pin kind. Idle pins wait for explicit Send and screened pins pass accept_message. Existing idle picture/note comments keep their behavior.

## Consequences

H3 proves trust, stale anchors, concurrent take-once delivery and restart recovery. Preserve next_result, take_once, received_means_printed, none_lost and the accepted comments_travel_in_tool_results decision.
