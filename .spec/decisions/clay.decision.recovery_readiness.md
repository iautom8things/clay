---
id: clay.decision.recovery_readiness
status: accepted
date: "2026-11-06"
affects:
  - clay.local_service
  - agents.proposals
  - clay.project_access
---

# Start the endpoint while recovery waits

## Context

Recovery used to query Postgres during supervisor startup. A database outage
prevented the endpoint from starting. Moving cleanup into a retrying worker
must not expose an interrupted pick or cancel new work after the database returns.

## Decision

Run runtime, pick and proposal queue recovery as ordered phases in one
asynchronous worker, after the queue and render dependencies start. Track its
readiness in the VM, reset it at application startup and mark it ready only
after every step succeeds. Job cleanup precedes proposal checks and resumption.
An unexpected failure leaves the application unready.

Use the existing endpoint wrapper to check readiness before socket dispatch.
Until every phase finishes, application requests return a startup page with
503 and an automatic retry; download requests return 503 with a retry hint.
Public static assets remain available. Existing authentication and tenant
checks run after readiness and retain their rules.

Pass the original boot time through recovery. Job records identify new queue
entries, and chat logs store their active turn's start time. Cleanup leaves
post-boot work alone. Proposal cleanup also preserves contenders whose state
changed since boot. A legacy chat row with no start time remains recoverable.

## Consequences

The homepage answers during a database outage and returns to the app without a
process restart. Project requests cannot observe a half-restored pick. The chat
timestamp needs one nullable column, migrated before update bootstraps the
service. Tests await initial recovery before switching Ecto Sandbox to manual
ownership so startup queries cannot race the test harness.
