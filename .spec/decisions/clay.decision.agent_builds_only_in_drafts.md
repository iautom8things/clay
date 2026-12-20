---
id: clay.decision.agent_builds_only_in_drafts
status: accepted
date: "2026-11-03"
affects:
  - clay.drafting_areas
  - clay.drafting_views
  - clay.drafting_rule
---

# The agent builds only in drafts, and reaches the main design by copying

## Context

The goal: every creation and change happens in the draft area, and parameterized designs show there.
A prompt alone wouldn't hold that. Most of an agent's `Write` and `Edit` calls hit a root `.scad`, and `Bash`
rewrites them with Python too.
`Clay.Agent` sees a CLI's file calls only after they ran, and can't see a shell's writes at all. With every change
in a draft, a still 3D view would bring back the "poof" that prompted the request, so the rule needs the view first.

## Decision

Three stages land it: drafts and copying as tools the agent may use, then the 3D view that follows the agent, then
the rule. From the third, Clay's design tools refuse a local turn with no `draft`, and both CLIs refuse a write to
main's files: Claude through `Edit` deny rules and a `Bash` sandbox, and Codex through a permission profile. A check
at each CLI exit reports any difference. Work left in a draft stays pending with its names; Clay never starts
another turn to copy it. B5 replaces the interim status line with a pending badge and Take.
`copy_objects` is how an object reaches main. The person's own edits in the app still apply directly.

From 2026-11-06 Claude turns run on the Agent SDK, and Claude's writes get a decision before they run: Clay answers
each `canUseTool` request with `Clay.Agent.Policy`, the rule Antigravity's permission requests already use. Deny rules
would answer before `canUseTool`, so the SDK transport drops them. The sandbox, which now also denies the root `*.scad`,
a check that the settings loaded, a guard for an unasked Main write, and the check at CLI exit are the floor. The
`claude -p` transport keeps the deny rules for one release.

Since a 2026-11-05 decision, object and joint removals also go through `copy_objects`, using `remove: [ids]`
in the same scene change. This retires the S7 direct-removal exception. Visibility-only `update_object` stays a view toggle.
When work is right the agent copies it. Otherwise it asks whether to put it in as it is or keep working. A new change request
ends a wait, and one option must put held work into the design as it is. Every changed agent turn saves the state it found
as a hidden Before this turn revision when the latest revision lacks it, so even the first landing offers Undo.

By the 2026-11-03 decision, `plugin_run`, `restore`, `guide`, `edit_guide`, `build_reference`, `rescale_reference` and
`laser_materials` still change main directly. Only `plugin_run` makes geometry, so the agent copies first, then runs it.
Plugin runs in a draft is the first follow-up.

## Consequences

Every local turn costs more, a cost accepted on 2026-11-03. A tweak takes more tool calls, each re-reading
about 102k cached tokens. Cost tripwires report it and don't narrow the rule. A copy adopts what the draft rendered,
so a tweak needn't render twice. Claude's `Bash` gets its first sandbox, so a write outside the project and `/tmp` fails,
and a tripwire watches for lost work. On Claude a shell can still create a new root `.scad`, which nothing reads, and the
fingerprint and the check catch it. Hosted turns, workers and desktop clients are unaffected. Reverting the third stage
alone puts the agent back on main with the first two still in place.

Since a 2026-11-06 decision, assembly findings also remain advice and never
start a follow-up or withhold a requested export. See
`clay.decision.drafts_wait_without_follow_ups` and
`clay.decision.clay_never_starts_unasked_turns`. CLI protection, first-landing
baselines, exceptions and the Local-only scope remain in force.
