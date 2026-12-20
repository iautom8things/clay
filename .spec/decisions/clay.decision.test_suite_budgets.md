---
id: clay.decision.test_suite_budgets
status: accepted
date: "2026-11-09"
affects:
  - clay.test_suite
  - clay.screening_http
  - clay.checkpoint_reader
  - clay.studio_cues
  - agents.antigravity
---

# Test time and isolation are enforced contracts

## Context

The suite grew to 37–60 minutes without a time gate. Global application config
serialized test modules. Ordinary tests ran real rendering tools. Long sleeps
and receive deadlines hid the growth.

The recorded full-run details contain 1,952 passing non-integration tests that
can be matched to literal test names and resolved module/describe/test tags.
Their p99 is 12.6877 seconds and maximum is 30.4149 seconds under machine load.
A 2–5 second line would reject existing passing tests.

On December 17 the four ExUnit VMs and plugin tests shared a single hosted
runner. All five were still running when the 1,200 second watchdog fired.

## Decision

Require full `bin/test-parallel` runs to finish within 900 seconds by default.
Keep the hang watchdog independent. Filtered runs retain a 40-second per-test
budget, with warnings from 32 seconds. Tests needing longer declare integration
coverage or a nonblank `slow` reason. Keep the measured limit fixed in the
formatter so an environment variable cannot quietly disable it.

Give each ExUnit partition its own CI runner. Run the viewer and plugins on
one more. Each job keeps the 900 second limit. All runners use the same file
list without local timings so a cached result cannot move a file between
jobs. Local runs still balance work from their own measured times.

Require adjacent shared-resource reasons for synchronous modules and
adjacent reasons for the few legitimate sleeps and stubbed tool calls. Reject
application config mutations in async modules. Keep real tool execution in the
integration tier. Keep area ownership mandatory and run both source guards with
area selections.

Include `test/support` in Ancora's library paths, matching `elixirc_paths(:test)`.
The suite guards are executable tooling there. Their tagged tests must bind to
those modules rather than suppressing the unanchored-subject check.

Tests may inject lower product deadlines or smaller fixture limits while the
normal defaults stay unchanged and are asserted once. Screening keeps its
10,000 ms default and proves expiry terminates the request task. Checkpoint
reads keep the packer's 100,000-entry default and test both sides of a smaller
injected boundary. This does not make the formatter's 40-second budget configurable.
Cues keep their 256-subscriber default while the subscriber-cap test admits two
handles and refuses the third. The hygiene and area scans share parsed source
but keep separate assertions.

For files loaded through Code.eval_file, a separate mix-run VM, a checked-in
timing baseline read by `bin/test-plan.exs`, or an external
test executable such as the ACP fixture, record a
narrow per-file Ancora acknowledgment with the executed covering test and the
loading mechanism. A deleted standalone probe may use that acknowledgment only
when its assertions moved to an executed probe and its caller requires the
success marker. These acknowledgments do not exempt source guards or tests.

## Consequences

Timing failures name the offending test or the slowest files. Source failures
name the file and line before an expensive suite run. PRs run affected areas and
must clear elixir-test-critic at the warning level. The suite and test budgets
make separate failures visible without reducing assertion coverage.
