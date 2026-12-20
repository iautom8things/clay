---
id: clay.decision.reel_keeps_meshes_by_content
status: accepted
date: "2026-11-08"
affects:
  - clay.project_access.tenant_boundary
  - clay.project_access.browser_sessions
  - clay.studio_reel.record
  - clay.studio_reel.budget
  - clay.studio_reel.chapters
  - clay.studio_reel.seek
  - clay.studio_reel.history
  - clay.studio_reel.legacy
  - clay.studio_reel.hover
---

# Retain immutable Local replay separately from design and History

## Context

Replaced STL paths cannot reproduce past geometry. Replay must not fill the disk
or create design revisions.

## Decision

Record ordered per-turn JSONL and hard-link published mesh inodes synchronously
in Cues before delivery, while the producer still holds its render lock. Final
render cues settle matching frame matrices. Keep turn journals and render frames under `.clay/reel`. Keep content-addressed
check JSON, collision copies and facet masks under `.clay/out/checks`, outside
sources and History, with the same admission and retention budget. Use a global 5 GB LRU budget and at most twenty
turns per project. Count exclusively retained inodes once and preserve active
recordings and read references. Lazy owner-authenticated data uses the existing
safe file routes for bytes. Recording errors preserve the original cue result.

## Consequences

H1 accepts filesystem, authorization and retention behavior. It preserves
`clay.decision.drafting_area_stays_out_of_the_design`. H2 owns seeking, chapters
and legacy detail. Pruning removes replay directories and unreferenced check sidecars. Current
reports and retained turn journals keep their referenced sidecars, including
collision dependencies of check JSON. Publication pins protect in-flight writes
for up to one minute. Existing printability mask sidecars are also counted and
reclaimed when unreferenced. Pruning never deletes source, export, History or
connector artifacts. If protected data prevents
reclamation, admission stops further replay growth for that turn and persists a
truncation flag visible in index and turn reads. Every cue checks projected
journal, metadata and retained mesh growth before append, including existing
turns. Admission reserves shared meshes against later source replacement.
Existing references and the original cue result survive. A missing frame reports
unavailable.

H2 accepts replay presentation. Read-only replay uses retained frame routes and
never restores a revision on chapter activation. Hover checks project/feed,
generation and mesh hash before temporary highlighting and leaves seeking alone.
Keyboard arrows belong to the scrubber. Missing replay explains the fallback
to retained pictures, notes and saved versions.
