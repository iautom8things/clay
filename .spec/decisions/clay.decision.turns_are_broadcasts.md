---
id: clay.decision.turns_are_broadcasts
status: accepted
date: "2026-11-07"
affects:
  - clay.drafting_pictures
  - clay.drafting_pictures.recorded_on_take
  - clay.studio_cues.envelope
  - clay.studio_cues.per_object
  - clay.studio_cues.owner_bridge
  - clay.studio_cues.bounded
  - clay.studio_cues.recovery
  - clay.studio_composition.event_contract
  - clay.studio_composition.guard_order
  - clay.studio_composition.feature_ownership
  - clay.local_service.recovery
  - agents.proposals.metrics
  - agents.proposals.retention
  - clay.project_access.tenant_boundary
  - clay.project_access.persisted_ownership
---

# Ordered, bounded studio delivery

## Context

Per-tick page updates and final render messages do not identify ordered object
work or recoverable turn state. A disconnected or slow page must not grow its
mailbox or replace current geometry with an old generation.

## Decision

Use owner-scoped studio topics carrying turn, authenticated parent/feed identity,
render generation, sequence, monotonic time, kind, targets and result. Snapshot
then continue in order. Omit stale generations and detect duplicate/gapped pages.
Coalesce phase at two per second per feed. Forward at most fifteen envelopes per
second per subscription, batching lossless admitted rows behind browser acknowledgements.
Bound journal storage and return backpressure before accepting more lossless work.
Reserve one terminal row and 10 KiB per active turn inside the 4096-row and 16 MiB
hard limits. Ordinary work cannot consume that reservation. Retire whole completed
turns under byte, turn or project pressure and remove empty journal projects. Keep
active turns and retained snapshots intact. Walk retained turns in admission order;
during turn-to-turn continuation, only retirement causes a reset. Resume returns its
validated cursor so the page cannot reject the authoritative reset as a duplicate.
Keep journals outside socket assigns. Persisted ownership gates delivery and resume.

## Consequences

D1 accepts the delivery protocol. D2 adds real local render and tool producers,
F1 adds usage and contender lifecycle, and H1 adds durable recording (before broadcast
until the 2026-11-17 amendment below).
Those later requirement clauses join their subjects when implemented.
D4 still owns Talk updates and H2 owns chapters. No hosted Runner/worker cue transport
is authorized. This in-memory journal survives tab reconnects, not a BEAM restart.
Producers log its explicit backpressure errors. A refused or slow cue never fails the work it describes.

Amended 2026-11-17: producers used to retain unaccepted work. They now log
the refusal, a publish waits at most 5 s and the Agent process publishes without
waiting. `Clay.Studio.ReelWriter` records each admitted cue in admission order after
admission, which replaces H1's recording before broadcast. The control supervisor
starts ReelWriter just before Cues. The reason: one retention sweep per cue inside
the Cues process stalled a Compare round on 2026-11-16.

The control supervisor starts Cues before RuntimeRecovery. It adds no worker
child and preserves proposal cleanup, recovery and retention ordering. ProjectLive
adds explicit cue dispatch under the existing central authorization and feed guards.

D2 preserves D1 part_completed/render_completed names for render_part/render_done.
It resolves local turn IDs from the Agent registry without a synchronous call back
into the agent. Each render captures one generation. Cache and portable adoption
keys stay unchanged; raw SHA-256 and gzip are added lazily to old cache entries.
The unordered consumer publishes real independent objects and holds the dependency
closure of box-derived anchors until settlement. Nonconvergent rows stay ghosts.
The existing selected-feed bridge publishes partial manifests without following.

Sheet and check producers publish after the saved working picture and pad_item.
Partial manifests retain rendering state until completion in both Main and draft
handlers. Content-addressed STL/gzip links keep previous displayed poses bound to
their original bytes during settlement; retain the current and one preceding mesh.

Before replacing a legacy mutable STL, pin its prior bytes and upgrade the cached
manifest URL. A failed settlement keeps the previous labelled mesh and matrix.
Pruning retains that displayed hash alongside the current raw output.
