---
id: clay.decision.shared_print_jobs
status: accepted
date: "2026-11-07"
affects:
  - clay.print_flow
  - clay.print_export
  - clay.connector_printing
  - clay.print_flow.chain
  - clay.print_flow.cancel
  - clay.agent_runtime
  - clay.local_service
  - clay.drafting_areas
  - agents.proposals
  - agents.eval_lineup
  - clay.cut_connector_workflow
---

# Share and cancel print work by parent and plan

## Context

The app queued print work while export_print ran a separate synchronous export.
A plate edit could leave an old slice running and allow it to publish later.
The existing immutable full and replacement packages must keep their identities.

## Decision

App Print and export_print join one durable job for the same parent, source,
scope, printer, object selection and input plan. A runtime coordinator admits
one executor and at most one latest successor per selection. Oban owns job
admission. Rendering and Python's orientation cache retain current outputs.
Plate changes invalidate outstanding print work and leave slicing explicit.
Writing the same normalized arrangement keeps its stored bytes and outstanding
print job, so an explicit identical MCP arrangement joins the app's job.

Serialize publication with cancellation and compare the current input identity
before renaming a complete package. Kill a cancelled executor, wait for its
command supervisors to reap their process groups, then admit the successor.
Link executors to the coordinator so a coordinator failure cannot orphan work.
Never replay lost runtime callbacks or resolve a lost job through latest-full.

Compute input hashes and retain small-file digests outside the LiveView process.
Read current bytes before reusing a digest so same-size edits within one clock
tick remain visible. Keep immutable manifests, stored replacement bytes, copy
policy and verification on reads, opens and downloads. Operational setup/hook
errors retain scoped, verified STL recovery labelled with its original pose.

The command-owner notification changes no ordinary agent command limits.
The coordinator starts after Jobs and before Oban. Recovery of proposals and
other durable jobs retains the boot cutoff. Moving hash computation must keep
History/copy staleness behavior without writing Main or creating a revision.
Worker discovery and direct-dispatch refusals remain intact.

The standalone CLI evaluator starts the same coordinator before scoring retained
exports. It computes current input identity through the production export path
without starting the full application. A missing coordinator must not turn a
successful export into a scorer crash.

## Consequences

A restart interrupts unfinished work and requires an explicit retry in its scope.
Temporary output may remain after a process crash, but it cannot be served as a
completed export. An operational failure never advances latest-full. This adds
no offline export replay, printer dispatch or hosted worker action. Draft source
selection and snapshot retention remain C3's work.
