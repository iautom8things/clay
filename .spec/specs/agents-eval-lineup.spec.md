# Eval lineup

One scripted design task runs on every selected backend, model and effort.
Reports put Clay's measured checks beside the person's recorded pick.
I3 presents saved partial/mixed source provenance in Compare review without
a winner or agent switch. The existing Save as eval form keeps the immutable
I2 verdict format and original-input snapshot.

```yaml spec-meta
id: agents.eval_lineup
kind: workflow
status: draft
summary: Replay scenarios across a model lineup and save Compare requests as local evals.
surface:
  - lib/clay/eval.ex
  - lib/clay/eval/run.ex
  - lib/clay/eval/scenario.ex
  - lib/clay/eval/round_scenario.ex
  - lib/clay/eval/report.ex
  - lib/clay/eval/geometry.ex
  - lib/clay/history.ex
  - lib/clay_web/live/project/compare.ex
  - lib/clay_web/live/project/comparison.ex
  - lib/clay_web/live/project_live.ex
decisions:
  - clay.decision.shared_print_jobs
```

```yaml spec-requirements
- id: agents.eval_lineup.parser
  priority: must
  statement: >-
    --lineup must accept comma-separated backend[:model[:effort]] entries.
    Malformed entries, unknown backends, unsupported choices, duplicates and
    combinations with --backend, --model, --reasoning-effort or --provider must
    fail before any agent starts. Existing single-backend flags must retain
    their meaning. Antigravity must use its existing API-key admission check
    before scenarios load and recheck at every turn.
- id: agents.eval_lineup.runs
  priority: must
  statement: >-
    Each scenario must run once per lineup entry per --runs in a separate
    project. Concurrent entries and resumed turns must use their own persisted
    agent_settings. Legacy process-wide model and effort overrides must not
    replace a lineup entry. Reports must include a scenario-by-entry table
    with pass/fail, minutes, cost or observed tokens and tool calls, plus
    per-entry totals, in Markdown and JSON. Unknown cost must not mean free.
    Agent startup, turn failures and timeouts must fail the run. A scoring
    failure must retain observed usage, cost and conversation facts. Existing
    per-run details must remain. Every per-run table row must name its lineup
    entry without relying on row order or cost matching. Single-backend rows
    must keep their existing labels. Saved picks must appear beside machine scores.
    Geometry measurement command failures must return an error with the exit
    status and last three nonempty output lines. A missing traced STL must fail
    measurement rather than return successful truth rows.
- id: agents.eval_lineup.export
  priority: must
  statement: >-
    Scenario.from_round/2 must save the request, first-option answer rule,
    generic geometry checks, original lineup and person's pick under
    ~/.clay/evals/<name>.json with independent input copies. The setup must
    come from the parent's saved fork revision and include source dependencies,
    the scene and attachments. Each plugin run named by derived.run or a mesh
    path in the saved scene must retain its complete immutable run folder,
    including provenance and inputs, so a replay can plan a rerun. Unrelated
    runs must not be copied and unsafe paths must be refused. Later edits to
    the parent must have no effect. Passing the generic expectations must
    require a changed Main fingerprint and a successful copy from a draft.
    An entry that leaves the saved design unchanged must fail, even when its
    starting geometry passes every check.
    Partial/mixed verdicts must retain the complete part/source mapping and no
    whole winner. Old whole-pick metadata must still load. Loading the saved
    scenario through --scenarios must validate it. Export
    must not edit the parent or overwrite an existing scenario. Invalid names,
    unavailable snapshots and unsafe file paths must return plain errors.
- id: agents.eval_lineup.save_ui
  priority: must
  statement: >-
    Compare review must display partial/mixed source provenance without a winner
    or agent switch and preserve that verdict in the saved eval.
    An open round on Clay Local must offer Save as eval with an editable
    suggested name. Save eval must export the authenticated parent's round
    through Scenario.from_round/2 and reread its current pick before saving.
    Only a validated export may show a saved-name confirmation. Invalid or
    existing names and unavailable inputs must keep the form open with a plain
    error and preserve the submitted name. Cancel must close without exporting.
    A closed or foreign round and forged hosted events must not export files.
    Hosted pages must omit the button and form. Saving must leave Main and
    History unchanged.
```

```yaml spec-scenarios
- id: agents.eval_lineup.scenario.standalone_export_identity
  given: ["The CLI evaluator starts through mix run --no-start, with retained print exports."]
  when: ["The scorer reads the package's current input identity."]
  then: ["The evaluator's own print coordinator computes the hash without requiring the full Clay application or crashing on a missing process."]
  covers:
    - agents.eval_lineup.runs
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - agents.eval_lineup.parser
    - agents.eval_lineup.runs
    - agents.eval_lineup.export
    - agents.eval_lineup.save_ui
```
