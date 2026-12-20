---
id: agents.decision.proposals_are_hidden_projects
status: accepted
date: "2026-11-05"
affects:
  - agents.proposals
---

# Each contender gets a hidden project

## Context

Clay's chat, MCP capability, agent process, usage, History and drafts already
belong to a project.

## Decision

A comparison therefore forks projects instead of adding
threads that share one folder. Each child has a Postgres parent id and lives
under its parent's `.clay/proposals/` folder. Listings omit children, while the
normal authenticated project route can open one.

Copies contain authored inputs and shared references, with no links, drafts,
History or other rounds. A pick uses the existing object-copy code and a
three-way comparison against the starting snapshot. Main keeps unrelated edits.
The verdict remains after seven inactive days of temporary files expire.

## Consequences

Automatic parent folder moves wait while children exist. A resumed winning
conversation belongs to the parent afterward. A follow-up in that fork starts a
new conversation, so two projects cannot write one Codex session.
