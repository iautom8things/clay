---
id: clay.decision.studio_chunk
status: accepted
date: "2026-11-07"
affects:
  - clay.perf_budgets.bundle
  - clay.studio_feedback.startup
---

# Load Studio only on viewer routes

## Context

The single app.js/app.css convention conflicts with viewer-only three.js loading
and the shell wire budget. LiveView can push a scene before Studio imports resolve.

## Decision

Keep the existing deferred app.js script as a tiny dynamic-import bootstrap.
Its ESM shell owns LiveView and imports Studio on viewer routes only. Register early events
before import, queue them in order and discard work after destruction. Amend the
single-bundle wording in the contributor guides and docs/DESIGN.md. The projects index
loads no three.js or viewer bytes. The dev Sketch entry keeps its own lazy hook.

On project pages, let the deferred bootstrap resolve the theme and start a
matching Main preview before the first paint. Other routes can paint while
the script downloads. The shell, socket and
3D imports can take longer. Show the preview until the renderer draws the
fitted model. A live turn may restore a different camera, so it starts on
the backdrop instead.

## Consequences

B1 measures the complete shell and extra chunk totals, including shared 3D/worker
imports, and proves push-before-import and navigation-away safety. This permits
neither CDN scripts nor arbitrary inline template scripts. Browser and device
performance checks remain required. This decision establishes no Local evidence.
The planned tap-acknowledgement requirement remains with B4; B1 registers only
its implemented startup clause, without accepting tap timing through a code test.

Phoenix compiles the root HEEx template into a layout function. Ancora follows
Elixir calls but cannot associate the function with that file. Keep the
exception specific to the root template. Check the rendered metadata in
SignalThemeTest, the script in StudioMountTest and the handoff in a browser.
