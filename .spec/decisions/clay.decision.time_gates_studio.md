---
id: clay.decision.time_gates_studio
status: accepted
date: "2026-11-08"
affects:
  - clay.perf_budgets.bundle
---

# Measured time gates the Studio chunk, bytes only warn

## Context

The Studio chunk's 300 KB gzip cap stood in for first-paint speed. Clay Local
serves assets from the person's own machine, so wire size barely matters; parse
and compile time on a phone does, and the first-content-draw budgets measure that
directly. The cap pushed changes into code splitting for a few kilobytes.

## Decision

Keep the shell hard: the index route loads no three.js or viewer code, and the
shell stays within 120 KB gzip. Treat 300 KB gzip of extra Studio imports as a
warning line. Crossing it or moving it needs a one-line recorded decision. The
cold and warm first-content-draw p90 budgets per fixture and profile, measured on
a quiet machine, decide whether the viewer is fast enough.

## Consequences

studio_mount_test fails on viewer code in the shell or an oversized shell, and
prints a warning when Studio passes 300 KB gzip. Release qualification (J2) runs
the timing harness and blocks on missed time budgets.
