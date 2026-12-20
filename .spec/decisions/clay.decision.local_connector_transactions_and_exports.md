---
id: clay.decision.local_connector_transactions_and_exports
status: accepted
date: "2026-10-20"
affects:
  - clay.cut_plans
  - clay.connector_printing
  - clay.cut_connector_workflow
---

# Commit immutable Local candidates and retain scoped print bytes

## Context

Preview geometry and repair openings must match the committed scene. The existing
place-then-render rollback can overwrite a later edit. A mutable latest-export
path can replace the operator's connector-only report with a full export.
The connector scope is Clay Local only.

## Decision

Publish cut-specific immutable candidate/run bundles before a guarded scene
compare-and-swap. Recheck full-world, source, settings and trusted owner-choice
generations inside the final commit boundary. Publish both hosts, the installed
connector, relations and run/history references in one scene revision. Recover
idempotently from its commit record. Never restore an old global scene after a
failed staged cut.

Keep a single typed installed connection and reserved result references. Pin the
exact connector and evidence bytes for history and replacement. Full printing
produces both hosts, one installed connector copy and one identical spare.
Replacement verifies the stored pair and exports exactly one stored connector.
Each export owns immutable files and an explicit export ID and scope. Open,
download, successor export, setup and arrangement retain that scope.

Use trusted authenticated Local plan state rather than a general signed-receipt
protocol. Local UI and MCP call common candidate/apply and replacement functions.
Exclude `reprint_connector` from worker discovery and direct dispatch. New hosted
control actions refuse before starting a job. H1/H2 remain outside this release.

## Consequences

Candidate/files may exist before a scene commit; reference-aware cleanup removes
only unreferenced transaction-owned artifacts. A crash after commit finishes
history indexing and notifications once. Duplicate Apply returns the committed run.
An unrelated full export cannot change a replacement report or its bytes. Missing
or stale compatible artifacts produce a scoped refusal, not a full-export fallback.

This is a narrow cut transaction and export identity change. It adds no artifact
registry, inventory system, quantity editor, new route or hosted feature. The
basis is the connector plan's scope and its concurrency and export findings.
