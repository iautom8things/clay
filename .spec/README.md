# Clay specifications

Clay keeps its behavior contracts here and checks them with
[Ancora](https://hex.pm/packages/ancora). Each subject in `specs/` lists
requirements and scenarios, and tests carry `@tag spec: "<requirement-id>"`
for the requirements their assertions support. Ancora derives which production
functions belong to each subject from those tags, then reports drift when a
change moves code without updating its contract.

Start with `mix spec.prime --base HEAD`, then read the subjects for the task.
Before review, run `mix spec.validate`, `mix spec.check --base origin/main` and
`mix precommit`. CI runs the same check against the pull request's base commit.
A contract check never executes tests.

Files live in these directories:

- `specs/` holds one subject per `*.spec.md` file.
- `decisions/` records durable decisions that affect subjects.
- `agents/SKILL.md` explains each finding and how to clear it.
- `config.yml` sets the base branch, source paths and the reviewed exceptions.

## Core application subjects

| Subject | Contract |
| --- | --- |
| `clay.projects` | Stable identity, safe import and complete metadata publication |
| `clay.scene` | Validation, implicit Main, transforms and motion |
| `clay.history` | Checkpoints, retention, reversible restoration and async History |
| `clay.plugins` | Validated runs, async Plugins and chat handoff |
| `clay.print_export` | Print artifacts, layout before export and failure behavior |
| `clay.project_access` | Project ownership and safe file access |
| `clay.ui_feedback` | Pending controls and browser selection before acknowledgement |
| `clay.test_suite` | Suite and per-test time budgets, affected-area selection and test hygiene |
| `clay.local_service` | Mac service compilation, updates, transport, logs and startup recovery |

These narrow subjects describe current behavior and use existing tests. They do
not claim every behavior in their modules is specified.

## Agent subjects

| Subject | Contract |
| --- | --- |
| `clay.agent_runtime` | Claude and Codex protocols, isolation, usage and Stop |
| `clay.model_choice` | Model catalog and project selection |
| `agents.antigravity` | Antigravity setup, discovery and runtime |
| `agents.eval_lineup` | Comparable agent evaluations and scoring |
| `agents.proposals` | Isolated contenders, comparison and choosing a result |

The remaining feature subjects are draft contracts. Some requirements describe
running behavior; others still need implementation, end-to-end checks or printed
measurements. A test tag identifies evidence for an assertion, not blanket
completion of a multi-part requirement. Run `mix spec.status` and
`mix spec.check --verbose` to see the remaining gaps. New work in uncovered
areas adds subjects as it goes.

Several subjects name stages with short labels (A1 to J2 for the Studio
redesign, S1 to S7 for each of the two features below) and refer to the
redesign plan or the connector plan. Those plans are not in this repository.
The requirements and scenarios here are the contract.

## Cut connectors

These subjects record the approved Clay Local connector scope. They are draft
contracts for implementation, not evidence that the geometry, printed retention,
repair route or product workflow already passes.

| Subject | Contract |
| --- | --- |
| `clay.cut_connectors` | Fixed families, automatic geometry, exact-world checks, loads and play |
| `clay.cut_plans` | Immutable candidate, owner choice, atomic scene commit and connection identity |
| `clay.connector_printing` | Installed copy plus spare, immutable exports and compatible replacement |
| `clay.connector_qualification` | Finite physical profiles, staged printed evidence and specimen custody |
| `clay.cut_connector_workflow` | Both existing Local cut paths, inspection, recovery and release |

The connector plan selected the R1 `w3p3` two-latch H key as the next Snap
prototype. It does not qualify a physical mechanism. The independent Press
family, all six operator steps and both existing cut paths remain required.
Hosted connector support is out of scope: the feature is local only.

The required sequence is S1a geometry → S1b admission → S1c four nominal printed
assemblies → S2 candidate/transaction → S3 immutable printing → S4 costed physical
qualification → S5 curve workflow → S6 plane workflow → S7 review and Local release.
The 56-assembly baseline is costed after S3, before S4 printing and S5/S6 UI work.

Run the repo's actual checks, using targeted checks while iterating:

- `mix precommit` when all changes are complete
- `uv run --project py pytest <touched Python test files>`, including both real
  plugin entrypoints when shared geometry or admission changes
- The viewer checks affected by changed frontend behavior, on a separate dev server
- The recorded physical gates for S1c and S4, including exact package hashes,
  actual printed assemblies, the complete tool, measured forces/play and repair

Ancora validates these documents and derives bindings from literal test tags.
A declared verification block alone is not evidence that its tests exist or pass.
Keep fixed synthetic fixtures in `test/fixtures/cut_connectors/`.

## Drafting area

These subjects are a separate feature, with its own stages. They are draft
contracts too. S1 to S7 here are this feature's stages, not the connector's.

| Subject | Contract |
| --- | --- |
| `clay.drafting_pictures` | A local turn's tool pictures and check results appear beside it as they happen |
| `clay.drafting_notes` | The agent posts measurements, decisions, assumptions and problems as it works |
| `clay.drafting_comments` | Comments reach the running agent in its next Clay tool result, and none is lost |
| `clay.drafting_sheets` | A fast 2D dimensioned drawing before a new design's first part |
| `clay.drafting_areas` | Separate drafts the agent can design in, and copying one object out of them (S5) |
| `clay.drafting_views` | Any open draft in the 3D view, read-only, with the view following the agent during a turn (S6) |
| `clay.drafting_rule` | The agent builds only in drafts, and work left in a draft never reads as done (S7) |

## Evidence limits

Connector fixture evidence is development geometry only. S1c nominal printed
assemblies and S4 qualification remain outstanding even though later software
stages have been implemented. The exception for `clay.connector_qualification`
in config.yml acknowledges Python and physical evidence outside the Elixir call
graph; it does not qualify a connector.

Real-agent compliance, drafting latency and cost budgets, phone readability and
viewer interaction still need the real runs named by their subjects. Replay
fixtures and fake-agent scorer tests establish protocol and scorer behavior only.
Untagged requirements stay visible in verbose checks.

Other current-app areas, including uploads, ordinary geometry tools and
conversation recovery, gain focused contracts when they change. Hosted billing,
workers and cloud storage need their own review before claiming coverage. These
contracts are not a production readiness assessment.
