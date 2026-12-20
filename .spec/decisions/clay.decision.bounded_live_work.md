---
id: clay.decision.bounded_live_work
status: accepted
date: "2026-11-07"
affects:
  - clay.agent_runtime
  - agents.antigravity
  - clay.model_choice
  - clay.projects
---

# Bound live work per keystroke and per tick

## Context

Each composer keystroke, streamed reply delta and job tick reloaded the project,
re-read the chat draft or listed jobs, and recomputed the model catalog inside
render. A streamed turn made that cost scale with its delta count and with every
open tab.

## Decision

The composer textarea debounces by 400 ms while attachments and submit stay
immediate, and submit reads the submitted text directly. The agent keeps the
latest reply text in memory and persists it on one 500 ms timer per burst, and
it flushes on final text, Stop, CLI exit and termination. The agent caches its
project and reloads it after saves and project notifications; turn admission
still reads current settings. A job tick replaces only its own job entry. The
model catalog and effective choice are computed when metadata changes, not in
render.

## Consequences

A hard kill inside the 500 ms window loses that window's unpersisted reply text.
Clean exits, Stop and termination keep it. Project writes must broadcast so the
cache invalidates. Tests count reloads and reads across 100 deltas and 100 ticks.
