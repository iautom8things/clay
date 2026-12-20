# Test suite contract

Fast feedback must fail when it starts to drift. Test selection, timing and
source guards run locally before a change needs the full suite.

```yaml spec-meta
id: clay.test_suite
kind: workflow
status: active
summary: Bound suite and individual test time, select affected areas and guard test isolation.
surface:
  - bin/test-parallel
  - bin/test-plan.exs
  - bin/test-budget.exs
  - bin/test-affected
  - test/support/timings_formatter.ex
  - test/support/test_hygiene.ex
  - test/support/test_areas.ex
decisions:
  - clay.decision.test_suite_budgets
```

```yaml spec-requirements
- id: clay.test_suite.suite_budget
  priority: must
  statement: >-
    A full bin/test-parallel run must fail when elapsed wall time exceeds
    TEST_BUDGET_SECONDS, default 900 seconds, independently of the
    TEST_LIMIT_SECONDS hang watchdog. A budget failure must print the 15
    slowest files from full-run timings. Filtered runs must skip this budget.
    Distributed CI must run every ExUnit file exactly once from a common
    plan independent of each runner's timing cache. A separate job must run
    both viewer and plugin suites. Every group keeps the same time limit.
- id: clay.test_suite.test_budget
  priority: must
  statement: >-
    At suite end the timing formatter must fail a run when a non-integration
    test exceeds 40 seconds, naming its file, test and duration. Tests at or
    above 32 seconds must print warnings even on passing runs. A slow tag must
    contain a nonblank reason string to exempt a test. Bare and blank slow tags
    must fail. These checks must also run for filtered selections.
- id: clay.test_suite.hygiene
  priority: must
  statement: >-
    A pure source guard must reject synchronous test modules without an adjacent
    shared-resource reason, application config mutations in async modules,
    Process.sleep without an adjacent sleep-ok reason, all timer sleeps and
    ReelWriter syncs that wait without a bound.
    Test modules calling OpenSCAD, Python/clay-py, Node, Docker or Bambu CLI
    through System must declare integration coverage unless the call has an
    adjacent tool-stub reason. It must inspect modules independently. The hygiene
    and area guards must share one source read and parse in a combined scan,
    while preserving independent failure assertions for each guard.
- id: clay.test_suite.areas
  priority: must
  statement: >-
    Every test module must declare exactly one known area matching the ownership
    map. Shared support and unknown executable paths must select the full suite.
    UI-only styles and templates must select UI. `Clay.TestAreas.parallel_args/1`
    and `Clay.TestAreas.parallel_args/2` build affected-area runner flags and
    exclude `:integration` by default unless requested. Legacy external-tool
    tags must imply integration after ExUnit resolves inherited tags.
```

```yaml spec-scenarios
- id: clay.test_suite.scenario.filtered_budget
  given: [A filtered area or file run with a non-integration test taking 40.01 seconds.]
  when: [The formatter receives suite_finished.]
  then: [The run exits nonzero and prints the offending test and duration.]
  covers: [clay.test_suite.test_budget]
- id: clay.test_suite.scenario.suite_drift
  given: [A full run taking 901 seconds with the default budget.]
  when: [The runner collects partition results.]
  then: [The run fails and lists the 15 most expensive files for repair.]
  covers: [clay.test_suite.suite_budget]
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.test_suite.suite_budget
    - clay.test_suite.test_budget
    - clay.test_suite.hygiene
    - clay.test_suite.areas
```
