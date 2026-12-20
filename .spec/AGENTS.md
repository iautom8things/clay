# Ancora workflow

Start with `mix spec.prime --base HEAD`. Read the subjects named by
`mix spec.next` or by the task, and their linked decisions. For branch review,
run `mix spec.check --base origin/main`; `--base HEAD` only checks uncommitted
changes. Read the final `spec.check result=...` line. A nonzero exit without a
verdict means the check crashed, not that it passed.

Update requirements and scenarios when intended behavior changes. Tag tests
with literal requirement IDs only when their assertions support the claim and
they call production code. Run the actual tests too: Ancora does not run them.
Use `mix spec.status` to inspect derived bindings and remaining gaps.

There is no generated gate state. Keep authored specs, decisions, configuration
and guidance in this directory. Durable cross-cutting choices belong in accepted
ADRs with Context, Decision, Consequences and affected subject or requirement IDs.
A narrow mechanical change may use a reviewed `Spec-Ack:` commit trailer.
Do not weaken requirements or disable guards to make a branch pass.

# Working on these contracts

Follow [CONTRIBUTING.md](../CONTRIBUTING.md). Name the requirements a change
covers in its pull request.

Check behavior through actual plugin, host, Run/Place/History, mechanics worker,
export and routed LiveView callers. Stub only an external boundary when needed.
Do not turn helpers, fixture UI, invented released profiles or stripped checker
errors into evidence of a complete job. Use owned disposable projects and restore
global settings/plugin state. Never use real projects for fixtures.

While iterating, run meaningful targeted Elixir, Python and viewer checks for the
touched behavior. Use `uv run --project py pytest <touched Python test files>`
for Python changes. Run `mix precommit` when all changes are complete. Complete
a stage's physical evidence gate when it applies. Run `mix spec.validate` for
document structure and `mix spec.check` against `origin/main` for the complete
branch. These checks inspect contracts and test anchors; they do not execute
tests or establish physical qualification.

Keep every must falsifiable, scenarios concrete and verification coverage complete.
Update a contract when intended behavior changes. A physical or production check
that did not run remains outstanding.

# Connector work only

This section applies to the five connector subjects listed in README.md's
"Cut connectors" section. Preserve all five when splitting that work up.

The H key's two actual latch relations replace the old axial clip/tongue
directions and play formulas. Its current dimensions, modeled force and clean CAD
fragment paths do not establish physical feasibility. Preserve failed controls
and both Basic and Matte investigations. Keep Press independent.

Keep reversible engineering choices such as finite placement sampling in
code/profile data and the fixture manifest while preserving the numeric budgets
and useful-case gates.

S1c requires actual first separation and spare installation on four nominal
Snap/Press × Basic/Matte assemblies before S2. S4 requires the costed 56-assembly
baseline and actual measurements after S3, before S5/S6. Software cannot satisfy
those gates. Record an unavailable human or equipment dependency honestly.

If a fixed family fails a retained useful cut, needs per-cut CAD/qualification,
lacks holding Press, changes the value through cost, or would remove an operator
step, retain the failed case and raise the scope question with concrete
alternatives. Do not silently scale a model, trim scope or add another family.

Keep new actions Local only. Preserve worker discovery/direct-dispatch and
hosted-control refusals. Do not add hosted connector support.

# Drafting work

The `clay.drafting_*` subjects have no physical gates. Their checks are the
repo's real ones, plus real turns on both backends and the eval each stage names.
