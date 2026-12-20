---
id: clay.decision.restore_writer_ordering
status: accepted
date: "2026-11-08"
affects:
  - clay.history.restore_and_undo
  - agents.proposals.pick
  - clay.cut_plans.atomic_commit
  - clay.drafting_areas.copy_into_main_is_a_normal_edit
  - clay.drafting_rule.exceptions_by_ruling
  - clay.studio_feedback.pending
---

# Order parameter writes and restore admission

## Context

Restore validates Main, checkpoints its current inputs and replaces them while
holding History and Scene. Tune and MCP SCAD defaults previously wrote outside
both locks. An edit could succeed after validation and then disappear during
replacement. Checking restore admission after waiting for History also allowed
an overlapping request to outwait the active claim and replace its useful Undo
target with an already restored design.

## Decision

Studio.set_params takes History before resolving the source and writing its
holds, defaults or Scene overrides. MCP passes the complete values map to Studio,
including holds-only calls. Studio prepares holds and defaults before writing
the SCAD file. The existing Scene update takes Scene after History.
Other supported source writers serialize file creation, replacement and cleanup
with scene publication under History or Scene. MCP code edits, template creation
and new-part creation take History before resolving their inputs and release it
before rendering. Plugin placement retains History through failed-placement cleanup.
Plugin rollback and obsolete-source cleanup take Scene. Mirror publication and
eviction take History then Scene because they replace both revisions and current
inputs.
Guide edits read and publish under History. Generation captures Main before
running mechanics outside writer locks, then rechecks Main and publishes under
History then Scene. Reference normalization resolves its source and captures Main
and reference metadata under History then Scene. It prepares meshes and analysis
in temporary output outside both locks, then rechecks its baseline before
publishing the reference files and metadata. Changed inputs produce a plain
refusal. UI mesh imports also prepare outside both locks, then choose an available
name and publish mesh files and their scene object under History then Scene.
The Local upload job uses the returned saved object and renders after release.
Restore claims the project before reading its expected inputs or waiting for
History. It refuses another request while the claim is held, through rendering.

The caller still waits for History before detaching the restore task. Caller
loss during that wait abandons the request. After handoff, the supervised task
retains the same claim and finishes even if the caller exits. Restore rechecks
the captured fingerprint and latest revision under History and Scene, and
releases both writer locks before rendering.

## Consequences

A parameter edit arriving during replacement waits, resolves the restored source
and writes afterward. A successful edit survives. Busy and stale restore errors
remain plain strings, and an overlap leaves the first Before revision intact.
Two deterministic regressions hold the real Before checkpoint at thumbnail
admission and hold History while a committed restore waits to render. Existing
caller loss, stale refusal, page reload and Undo checks remain required.

A cut committed while restore waits is also a later Main edit. Its retained
revisions make a fresh restore recoverable, but do not admit the stale request.
The queued request leaves the cut intact without creating a restore Before
revision or record. A fresh request keeps the cut in its own Before revision.
