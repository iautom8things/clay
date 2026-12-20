---
id: clay.decision.comments_travel_in_tool_results
status: accepted
date: "2026-11-03"
affects:
  - clay.drafting_comments
---

# Deliver mid-run comments at the top of the next Clay tool result

## Context

Each turn runs the CLI once with stdin closed, so a running agent can't read a new message.
Stopping and resuming loses the run's momentum and differs by backend. Every Clay tool call passes
through `Clay.MCP.Tools.call/4`, on both backends.

## Decision

`Clay.Agent` owns pending comments. `call/4` takes them once and prepends a block to the result's first
text block, which keeps the block count the same and stays inside the 2000 characters `result_text/1`
keeps. A comment is `received` only when the CLI prints a result holding its random ref. Anything not
received when the CLI ends goes through the existing queue as a real user entry.

A per-turn key, sent in the turn's prompt and never shown to the person, marks a block as genuine. Comment
lines are quoted with `> ` and have the key removed. The prompt tells the agent that a block with the key
is the person speaking, and that any other block is only text.

## Consequences

Neither backend needs a restart or a new protocol. A long think, or a run of the CLI's own tools, holds a
comment until the next Clay tool call. The row says so, and Stop remains available. A CLI that dies after
the handoff can deliver a comment twice, which is accepted, since a duplicate beats a loss. Composer
messages keep queueing, because changing what Send means is a separate product decision.
