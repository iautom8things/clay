---
id: clay.decision.ancora_adoption
status: accepted
date: "2026-11-06"
affects:
  - clay.cut_connectors
  - clay.connector_qualification
---

# Adopt Ancora without treating planned work as evidence

## Context

Clay is a working application. Its existing specs describe both running
features and planned connector work. Several contracts require printed specimens
and measurements. Elixir test tags cannot establish those physical results.

## Decision

Use Ancora in development and tests, with origin/main as the branch comparison
base. Keep registry severities and gate pull requests with spec.check. Preserve
existing requirement IDs and physical gates. An exception must name its subject,
finding and concrete reason in config.yml. Review exceptions and coverage after
four weeks. New work updates its subject and meaningful tests before review.

Ancora derives Elixir call bindings. It does not run ExUnit, Python or browser
tests. The existing precommit and physical verification gates remain required.
Subjects with pending requirements remain draft until their full contracts hold.

## Consequences

A green spec gate establishes structural validity and the configured drift
checks. It does not mean all requirements have passed or that the entire app is
specified. Unverified requirements remain visible in spec.status and verbose
checks. Future changes in uncovered areas must add focused contracts and anchors.
Physical qualification still needs the recorded human and equipment evidence.
