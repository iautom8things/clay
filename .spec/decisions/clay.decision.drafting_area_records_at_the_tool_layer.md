---
id: clay.decision.drafting_area_records_at_the_tool_layer
status: accepted
date: "2026-11-03"
affects:
  - clay.drafting_pictures
---

# Record pictures from image blocks in Clay.MCP.Tools

## Context

The chat keeps only a tool's name and summary, so the agent's pictures never reach the
person. Reading them from CLI output would mean parsing two backends' streams. Clay's own
tools run in Clay, and every picture reaches the agent as an image block.
`Clay.MCP.Server` knows neither the actor nor the project. `Clay.MCP.Tools.call_bound/4` has
both.

## Decision

`call_bound/4` hands each result to `Clay.Workpad.took/5`, which reads the image blocks and
saves their bytes to `.clay/workpad/`. It records only for a `%LocalActor{}`, the project token
Clay gives its own CLI. Tiles show the PNG, sized by CSS with lazy loading, with no separate
thumbnail file. Checks add a `:check` key built from structured results, and it's dropped before
encoding.

## Consequences

A later tool is covered with no per-tool change, and a desktop client or hosted worker records
nothing. Copying from the block keeps the picture the agent saw when a file is later overwritten.
A CLI's own `Read`, `Write` and `Bash` calls produce no tile. Each project keeps up to 1000 PNGs,
40 to 164 MB at the cap. A saved thumbnail file would have saved about 28 KB per picture and added a
Python spawn per tool call, so that was left out.
