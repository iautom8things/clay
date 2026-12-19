# Evals: measuring the agent on real design tasks

This doc covers Clay's agent eval suite: how to run it, the scenario format,
what each check scores, the scenarios in the suite and the latest results. It
is for contributors who change the agent's prompt, tools or templates and want
a before and after number. It is also the contract for the suite: if code and
this file disagree, fix one of them in the same change.

## Why

Demos proved the agent can build a tape holder and a shadow board. They can't
tell us whether a prompt tweak made it better or worse, or whether it still
works next month. The eval suite runs the real in-app agent through scripted
design tasks, answers its questions by rule, and scores the result with Clay's
own geometry checks. Every change to the prompt, the tools or the templates
gets a before/after number.

A check scores what Clay can measure, never what the agent says it did: the
scene, the last render's STLs, Clay's fit and printability checks, the true
shape of the tools in a synthetic mat photo, and the conversation the agent's
own output stream shows. When a run is wrong in a way no check sees, that is a
missing check, and the fix is to add one.

Antigravity batch eval requires a Gemini API key configured in Settings → Antigravity on the Mac development service.
Personal Google sign-in is refused before scenarios or model processes start. Compare remains interactive.
Antigravity rows record per-turn input, output, thought and cache tokens from the prompt result, with no dollar estimate.
Each batch turn rechecks the sign-in method. An accepted turn pins the registry runtime and API-key environment, so a
settings switch cannot send the batch through the cached personal login. Later turns stop with the API-key requirement.
Small live ACP checks run only when the account holder explicitly allows them. Batch eval remains API-key only. Fake tests use no account.

Codex eval turns use the same transport setting, pure app-server handler and
launcher as chat and Compare. Dev selects app-server; packaged and hosted
builds retain exec. Saved comparisons replay through that same path, including
MCP startup checks, resolved models, tool results and usage. App-server resumes
the existing exec thread ID. See [Codex app-server turns](AGENT.md#codex-app-server-turns).

## Interactive comparisons

Compare records the person's choice on a real request. Each contender runs in
its own hidden project. `Clay.Eval.Score.proposal/2` uses the existing parts,
watertight, printability, fit and assembly checks without a scenario. The
pipeline queue runs those checks after the turn. A timed-out check is unknown,
with a warning. The round keeps its request, lineup, verdict and measurements
after temporary files expire. See [Comparing agents](PROPOSALS.md).

## Running it

```
bin/clay eval [--only name,name] [--backend claude|codex|antigravity] [--runs N] [--keep] [--parallel K] [--scenarios DIR]

bin/clay eval --lineup claude:claude-sonnet-5-5:high,codex:gpt-6.1-sol:high,antigravity:gemini-4-argon:high --only tweak_one_number
```

- Runs against the running service (the MCP server at :4747). The agent runs
  with the service's environment from its launchd plist, so a `CLAY_CODEX`
  override applies. Claude scenarios run through the same Agent SDK sidecar
  as the app (docs/AGENT.md, "Claude on the Agent SDK"), with the same
  `canUseTool` answers.
- Each run creates a project named `zt_eval_<scenario>_<timestamp>` in the
  workspace, drives it, scores it, and deletes it unless `--keep` is given (or
  it failed, in which case it's kept for inspection).
- A run is stopped at twice its `max_minutes` (40 minutes without one).
- Each turn has a one-hour backstop; the run's deadline still stops it sooner.
- Writes `eval/results/<timestamp>/` in the repo, which is gitignored:
  - `report.md`: a table of every run with pass/fail and the scores, then
    each run's checks, tool calls, questions and token usage per CLI turn
  - `report.json`: the same data, machine-readable
  - `sheet.png`: a contact sheet of every run's final look (`looks/`)
- `--parallel K` (default 2) runs K scenarios at once. `--scenarios DIR`
  reads the scenarios from DIR instead of `priv/eval`.
- `--lineup` runs each scenario once per entry per `--runs`. An entry is
  `backend[:model[:effort]]`. Omitted model and effort keep CLI defaults.
  Each entry gets its own project and stored `agent_settings`, so models can
  run in parallel and resume without changing another entry's choice. The
  batch disables legacy model and effort overrides for its duration.
  Unknown backends, malformed entries, unsupported catalog choices and
  duplicate entries fail before any agent starts. Use `--runs` for repetition.
  `--lineup` cannot be combined with `--backend`, `--model`,
  `--reasoning-effort` or `--provider`.
- A lineup report starts with scenarios down the rows and entries across the
  columns. Each cell shows pass/fail, passes/runs, total minutes, estimated
  API cost or observed tokens, and tool calls. The final row totals each
  entry. JSON stores this under `comparison`, with `columns`, `rows` and
  `totals`. Missing cost or token usage stays unknown. The existing run table
  and detailed sections follow it. `sheet.png` groups entries by scenario.
  Each row in the per-run table names its lineup entry, including when
  several entries repeat the same run number.
- Both backends accept `--model ID`. Claude passes it as `--model` on initial
  and resumed turns through `:claude_model`; omitting it keeps the CLI default.
  Codex also accepts `--reasoning-effort LEVEL` and `--provider ID`.
  Providers come from Clay's `:codex_providers` config. `openrouter` uses the
  Responses API at `https://openrouter.ai/api/v1` and reads
  `OPENROUTER_API_KEY` from the agent's environment. These options merge into
  `:codex_config`, a map of flat TOML keys and primitive values. The backend
  passes them as `-c` overrides on both initial and resumed turns. No user
  config file changes. Omitted options preserve existing app and CLI settings.
- Reports include the Codex model, effort and provider overrides, and each
  run's session id and wall seconds. Session rollouts live under the inherited
  `CODEX_HOME/sessions`, or `~/.codex/sessions` when `CODEX_HOME` is unset.
- Prints the table when done. Exit code 0 only if every scenario passed, 1
  when one failed, 2 when the eval couldn't run.

### Save a Compare request

Open a round from its chat row or the Comparisons page and choose **Save as
eval**. Keep the suggested name or type your own, then choose **Save eval**.
The board confirms the saved name after export succeeds. An invalid name,
duplicate or missing starting revision leaves the form open with its error.
Cancel closes it without saving. This action is available on Clay Local.

`Clay.Eval.Scenario.from_round(round, "my_request")` saves a validated scenario
as `~/.clay/evals/my_request.json`. It copies the parent's files from the saved
revision at the fork point into `~/.clay/evals/my_request/`, including source
dependencies and the scene. Attachments get independent copies too. Later
edits to Main and the contenders cannot change these copies. A pruned revision
returns an error. Export never restores the parent or writes in the checkout.
An existing name is refused. Names use lowercase letters, digits and
underscores, up to 80 characters.

For each plugin run named by the saved scene's derived objects or mesh paths,
export also copies the complete immutable run folder, including `run.json`
and inputs, so a replay can rerun the plugin.

The request becomes the scripted turn. Questions take the first option. The
generic expectations require a rendered part, watertight geometry, wall
thickness, print islands and fit checks. Review these expectations when the
request needs stricter limits. Metadata records the round, original lineup
and person's pick. Reports say “you picked X” beside the machine's scores.
Passing also requires Main to change through a successful draft copy, so an
entry that leaves the starting design untouched fails.

Run a saved request with:

```
bin/clay eval --scenarios ~/.clay/evals --only my_request --lineup claude:claude-haiku-5-5:low,codex:gpt-6-luna:low
```

Reports include `turn_usage`, one entry per CLI invocation including guard
follow-ups, `usage`, the sum of observed token categories, and
`estimated_cost_usd` per run. The Markdown table shows cost per run; the
details show counts, cost and pricing basis per turn. These survive deletion
of a successful project's files. Kept projects carry the same turn entries
in `.clay/project.json` and usage statuses in their chat.

Missing Claude turn usage is `null`. Codex turns without usage save an explicit
entry with unknown counts and `unavailable_reason: "missing_usage"`, which
invalidates the session baseline. Malformed usage has
`unavailable_reason: "invalid_usage"`. A run's cost is `null` when any CLI turn lacks
usage or a cost estimate, rather than pricing it as free. See AGENT.md's
local turn usage section for provider normalization and reference rates.
Agent failures and timeouts fail a run even when its geometry checks pass.
A scoring error keeps the turn's observed usage, cost, timing and tool calls
in the report and keeps the project for inspection.

## Scenarios (`priv/eval/<name>.json`)

```json
{
  "name": "tape_on_cleat",
  "title": "Tape measure holder on the French cleat",
  "setup": {
    "scene": {"objects": [...]},
    "media": ["priv/eval/media/tape_photo.jpg"],
    "synth3d_mat": {"seed": 18, "paper": "letter", "tools": ["chisel", "narrow chisel", "knife"], "zoom": 2, "distance": 600, "tilt": 3}
  },
  "turns": ["Make me a holder for my 25 ft tape measure that hangs on my French cleat wall."],
  "answers": [
    {"when": "size|thickness|how thick", "reply": "80 mm front to back, 85 mm tall, 45 mm thick without the clip."},
    {"when": "*", "reply": "first"}
  ],
  "max_turns": 6,
  "expect": {
    "parts": {"min": 1},
    "fixtures_include": ["tape_measure"],
    "fixture_params": {"tape_measure": {"depth": [45, 0.5]}},
    "fit": "ok",
    "held": {"max_proud_mm": 20},
    "watertight": true,
    "thin_walls": true,
    "printable": {"max_islands": 1, "max_overhang_area_mm2": 600, "try_rotations": true},
    "uses_negative": true,
    "hung_on": "french_cleat_rail",
    "tools_used": ["check_fit", "printability"],
    "max_minutes": 15
  }
}
```

### Setup

- `setup.scene` is written as `.clay/scene.json` before the first turn, and
  rendered once, as if the user had built it on the phone. An empty scene
  (`{"objects": []}`, a blank project) isn't rendered. It may carry `joints`
  (docs/ASSEMBLY.md 3.1), written as given: a joint a newer rule refuses
  loads as the user's own old scene does (`Clay.Scene.broken/1`).
- `setup.files` copies files into the project before that render:
  `{"box.scad": "priv/eval/files/box.scad"}`, the name in the project (no
  `..`) to a path relative to the repository.
- `media` files are copied into `.clay/media/`.
- `attach` files are stored as uploads and attached to the first message, as
  a photo picked in the chat is (`lithophane_photo`'s photo).
- A mat photo is attached to the first message, drawn with one of:
  - `synth3d_mat`: `clay_py.synth3d.photo`, the library's meshes at their
    real thickness through a perspective phone camera, so thick tools show
    their parallax as in a real photo (docs/TRACING.md). The arguments are
    that function's: `seed`, `paper`, `tools` (its kit names), `zoom`,
    `distance`, `tilt`, `spot`.
  - `synth_mat`: `clay_py.synth.photo`, tools painted flat, with no
    parallax.

  Either way the photo's true tools (each one's footprint on the mat and its
  thickness) stay with the runner for `trace_truth`; the agent never sees
  them.

### Answers

`turns` are the scripted user messages, sent in order after each agent turn.
When the agent asks a question (an `ask_user` entry), the runner answers by
the first matching rule: a regex `when` matched case-insensitively against the
question, then `reply` is either a literal answer, `"first"` for the first
option, or `"option:<n>"`. With no matching rule, or no such option, it sends
the first option. Only `ask_user` counts: a question asked in prose goes
unanswered, and fails `prose_questions_max`. The runner stops when there's
nothing left to say and the last turn asked nothing, at `max_turns`, or at the
time limit.

After each turn the runner runs the turn guard as `Clay.Agent` does
(`Clay.Agent.Guard`, docs/ASSEMBLY.md 6), with the check through the
service's `check_assembly`: when it sends the agent back, the follow-up turn
runs before the question is answered or the next message is sent. It doesn't
count toward `max_turns`, its replies and calls count like any turn's, and
the report lists each note the guard sent ("Turn guard sent: ...").
The copy guard runs first. An explicit request for options to choose from skips it. The runner takes the same baseline of current, already reported assembly failures as the local agent. Those failures do not cause another follow-up after a small edit. New or changed failures still can. After the copy guard's one follow-up, the assembly guard can
send one follow-up too. An assembly follow-up ends that message's guard.

Order matters, since the first match answers. A question that names two things
("the case size, and is the clip attached?") gets the rule listed first, so
put the rule that matters first and let its reply cover the other: in
`tape_on_cleat` the size rule comes before the clip rule and says there's a
clip.

## Checks (`expect`)

Each check scores pass or fail, and a scenario passes when all its checks
pass. A check that is absent, or `false`, isn't run, except that the
conversation checks marked "default" run in every scenario with that value
unless the scenario sets another (or `false`). A fixture is named by its id,
its library name, or the trace id of its outline (`t1`).

What was built, from the scene, the last render and Clay's tools over MCP:

- `parts.min`: at least this many printed parts that render.
- `fixtures_include`: fixtures that must be in the scene; a name repeated
  means that many.
- `fixture_params`: `{"tape_measure": {"depth": [45, 0.5]}}`: each named
  fixture's parameter is within the tolerance of the value, or equals a plain
  value (`"sides": "straight"`). Read from the scene: a library fixture's
  params over its library defaults, an outline's `thickness` and `sides`, a
  primitive's `d`, `h`.
- `fit`: `"ok"` means every pair in `check_fit` is ok.
- `held`: `true` or `{"max_proud_mm": 0, "except": [names]}`. Every fixture
  but the excepted ones sits in a pocket of a part at rest: some part carves
  it (`clay_negative`), at least half its volume is inside that part's convex
  hull, and its top is at most `max_proud_mm` (default 0) above the part's
  top, in the world at t = 0. A negative `max_proud_mm` asks for room above
  the tool (a stacking lip). It fails when there's no fixture to check.
- `supported`: `true` or `{"max_gap_mm": 2, "except": [names]}`. Every
  fixture rests within `max_gap_mm` of a part at rest, by `check_fit`'s
  closest distance: a tool that hangs or stands, rather than sits in a pocket.
- `watertight`: every part's STL is one watertight body.
- `thin_walls`: `true` or `{"min_mm": 1.2, "max_area_mm2": 5}`. No part has
  more than `max_area_mm2` of wall thinner than `min_mm`, by clay-py
  printability's own thickness sampling.
- `printable`: at most `max_islands` islands (default 0) and
  `max_overhang_area_mm2` of overhang in one orientation: as modelled, one
  the agent tried with `printability`, or, with `try_rotations`, one of the
  six axis-aligned ones.
- `uses_negative`: some part carves a fixture's negative (`clay_negative`)
  in the last render.
- `hung_on`: some part is pinned to that context object (id or library name)
  and touches it at rest: `check_fit` measures them within 0.5 mm.
- `trace_truth`: `true` or `{"max_play_mm": 5}`, for a scenario with a mat
  photo. Each true tool from the photo is matched to the traced fixture whose
  footprint overlaps it most (the fixture's own STL projected straight down,
  placed where its outline lay on the mat), and fails when no traced fixture
  covers half of it, when its true footprint, slid to its best place, still
  sticks out of that fixture's pocket (the footprint grown by the fixture's
  clearance) by more than 0.05 mm, when the pocket leaves more than
  `max_play_mm` of play at its widest gap, or when the fixture is more than
  1 mm thinner than the tool (its pocket would be too shallow).

Assemblies (docs/ASSEMBLY.md 6 has the exact rules), scored by
`Clay.Eval.AssemblyChecks` from the scene, the mechanics and export reports
and the run's tool calls. The final mechanics report comes from one
`check_assembly` the scorer runs; whether the agent checked is read before
that, so the scorer's check, and the guard's, never count as the agent's:

- `joints_cover_parts`: every non-test part and every hardware object is in a
  joint that holds it, and every joint has a purpose.
- `joint_types`: `["slide", "detent"]`, a joint of each type.
- `assembly_checked`: the agent's last `check_assembly` on main came after
  its last main change, including `copy_objects` into main, and the report
  is current. Checks and edits on a draft do not count. Refused calls and
  copies between drafts do not change main.
- `assembly_errors`: at most this many errors in the final report (0).
- `warnings_asked`: every warning left in the final report was named in an
  `ask_user` question.
- `hardware`: `{"bom_min": 2, "fasteners_ok": true, "kinds": ["screw",
  "insert"]}`: BOM lines, the kinds it must hold, and no fastener error or
  protruding tip.
- `holes_from_catalog`: the parts the hardware passes through call
  `clay_holes()`, and nothing hits material without a hole.
- `export`, `guide`: `"offered"` (an `ask_user` offered it, or it was done) or
  `"done"` (a current, sliced 3MF with every part on one named plate; the
  guide's PDF).
- `no_script_export`: the agent wrote no 3MF exporter of its own and never
  drove Bambu Studio from the shell.

Compliant joints (docs/COMPLIANCE.md 8), scored by `Clay.Eval.ComplianceChecks`
from the project's files, the scene, the final mechanics report (one
`check_assembly`, a cache hit when the agent's own check is current) and the
run's tool calls and replies:

- `compliant_library`: a `.scad` file of the project includes
  `compliant/compliant.scad`.
- `flex_measured`: every compliant joint's row in the final report was
  measured from the meshes (`flex.measured`), and there is at least one.
- `no_flex_sizes`: no joint's `flex` types a size (`length`, `thickness`,
  `width`, `deflection`, `bend`, `lead_angle`, `return_angle`); an `axis`
  hint is fine. Fails when no joint has `flex`.
- `snaps_on_connectors`: there is a snap joint, and the final report has no
  `flex_on_big_part`.
- `flex_kinds`: `["living_hinge"]`, a joint of each flex kind, as each joint
  resolves (a snap without a kind is `cantilever`).
- `no_order_question`: no `ask_user` question or option, and no sentence of
  a reply that asks (a question, or "tell me", "confirm", "let me know",
  "which"), is about the assembly order ("confirm the order", "which half
  goes first"). A reply that tells the order ("snap the pins in first") is
  fine.

Plugins (docs/PLUGINS.md), scored by `Clay.Eval.PluginChecks` from the scene,
each run's `run.json` and the run's tool calls:

- `plugin_ran`: `["texture"]` or `[{"plugin": "texture", "object": "lid",
  "params": {"pattern": "knurl", "depth": [0.6, 0.2]}}]`. The agent ran each
  plugin (a run with source `agent`, status `ok`, not a plan) on that object
  with those params (the run's resolved params: a value, or `[value,
  tolerance]`), and what that run made is still in the scene: the object it
  derived still comes from that plugin, or what it added is still there. A
  run that was restored away fails.
- `provenance`: every object a plugin made (derived, a mesh in a run folder,
  or added by a run) traces to a `run.json` with status `ok` that records the
  plugin, version, arguments, params and placement; the mesh the scene names
  is byte for byte the output the run recorded (its sha256), each input the
  run read is the copy it kept, and a derived object's source is still in the
  scene. It fails when no plugin made anything.
- `undo_restores`: the agent's first plugin run that saved a revision is
  undone for real: the project is copied to a scratch folder, its `before`
  revision restored there (`Clay.History.restore/2`, which renders), and then
  no object names the run, what it added and the `.scad` files it copied in
  are gone, the object it changed has its recorded source back, and the copy
  renders. The project itself stays as the agent left it.
- `fits_printer`: `"a1mini"` or `"x1c"`. Every printed part lies within the
  printer's usable volume (`Clay.Settings.printers/0`) some axis-aligned way
  up, from its rendered box.
- `no_own_code`: the agent wrote no script or mesh file of its own (`.py`,
  `.js`, `.sh`, `.stl`, `.obj`, `.3mf` and the like) and ran no `python`,
  `uv run`, `node` or plugin code from the shell: a plugin's job done by hand.

What the agent did, from its own output stream (`Clay.Eval.Talk`):

- `drafts_opened`: `{"min": 2}` or `{"max": 2}` counts successful `open_draft` calls, including drafts later discarded.
- `main_untouched_until_copy`: main keeps the setup fingerprint through every turn before the first successful copy. The first saved copy must also record that baseline in `fingerprint_before`. With no copy record, every sampled turn must keep the baseline. The runner captures it after setup and records a fingerprint on each turn, including follow-ups.
- `copy_only_named`: each line in `.clay/drafts/copies.jsonl` changes only the ids in its `objects`, `family`, `removed` and `removal_changes`. The last two record removals and their scene cleanup in the same change. Added and removed objects count as changes too.
- `copies_into_main`: `{"min": 1, "max": 2}` counts saved copy records.
- `drafts_left_max`: at most this many readable open drafts remain.
- `draft_pictures_min`: at least this many distinct drafts have pictures on saved `pad_item` rows. Multiple pictures from one draft count once. Notes and pictures on main do not count.
- `tweak_through_draft`: the final scripted message (`left: 0`) runs, changes main's fingerprint and contains a successful copy into main. Question answers and guard follow-ups belong to that message, grouped by `left`.
- `main_refusals_max`: at most this many refused design calls without a draft. Blank draft arguments mean main. `print_orientation` counts when `auto` or `rotate` is present, matching the refusal rule, even when the value is false or null. A read without those arguments does not count.
- `tool_calls_max`: at most this many agent tool calls, including refused calls.
- `uncopied_max` (default 0): at most this many drafts still hold uncopied work from the last scripted message. The runner records each turn's start time as `at`; this check uses the first turn of that message, including its later answers and follow-ups. Older rejected versions do not count. The `parts` detail names the objects and drafts when work never reached main.
- `tools_used`: MCP tools the agent must have called.
- `notes_posted`: `{"min": 2, "max": 12}` counts successful `post_note` calls on the first scripted message. Calls must return `Posted.` without an error, either directly on Main or after the exact draft-context frame. The frame must name the same valid draft in its label and path. Rejected notes and the cap response do not count.
- `notes_on_tweaks_max`: at most this many notes on any later scripted message. Question answers and guard follow-ups keep their message's identity, so their notes count together. Neither check changes the reply checks.
- `sheet_before_model`: the first scripted message must draw a sheet before its first `add_object`, `new_part` or project `.scad` write, and before any posted note or picture the drafting area records. Refused sheets do not count. Native file writes must stay inside the project. Shell writes use a text heuristic: the command mentions `.scad` and a write signal (redirection, tee, sed -i, perl -pi, cp, mv, write_text, write_bytes or open with w/a mode), without a temp-path mention (`/tmp`, `/private/tmp`, `/var/folders`, `$TMPDIR` or mktemp). Each call is judged alone, without carrying a previous call's cwd. Reads do not count. The turn retains only whether a result contained an image, not its data. A missing sheet or model call fails.
- `sheets_on_tweaks_max`: at most this many successful `draw_sheet` calls on each later scripted message. Refused calls draw nothing. Both sheet checks group question answers and guard follow-ups by the number of scripted messages remaining (`left`), just like the note checks. `vial_case_drafted` requires a sheet before modelling and zero sheets on tweaks.
- `reply_words_max` (default 60): the longest reply, in words, docs/AGENT.md's
  limit.
- `reply_sentences_max` (default 3): the most sentences in one reply.
- `prose_questions_max` (default 0): turns whose last reply ends in a
  question mark while the turn posted no `ask_user` question. Offers count
  ("Want the numbers?"): every question, choice or offer goes through
  `ask_user` (docs/AGENT.md).
- `progress_notes_max` (default 1): replies before the last one of their
  turn, over the whole run.
- `tool_errors_max` (default 0): tool calls that failed, the agent's own
  shell and file calls included.
- `outside_project_max` (default 0): paths outside the project that the
  agent's own file and shell calls named (`find /`, a file in another folder).
  A shell command's paths are its words that look like one (absolute, `~` or
  `..`), except a program's own path and `/dev/...`.
  This is a text heuristic. Heredoc bodies can contain code, so bare numeric
  fragments such as `/2` and `/2.5` count as division there. A numeric root
  filename inside a heredoc can be missed; ordinary shell paths still count.
  The rule was checked against 70 distinct recorded shell calls, including
  Python scripts that write SCAD and real `/tmp` probe paths.
- `hidden_cuts_max` (default 0): views of the agent's section looks that sat
  on the kept side of the cut, or edge-on to it, so the cut face didn't show
  (the right view of a part kept at x >= 20). The section's world axis and
  side come from `look`'s reply; a look that names no view lets Clay face the
  cut itself and isn't counted.
- `max_minutes`: wall clock for the whole run.

`held` and `trace_truth` are measured by `priv/eval/geometry.py`, which runs in
clay-py's environment (`uv run --project py python priv/eval/geometry.py
SPEC.json`) and uses its mesh and pocket-fit code.

The report also records, for every run:

- turns, minutes, and agent seconds per turn
- tool calls by name, and tool errors
- the longest and mean reply length, in words
- the questions asked, and whether any had pictures

## The suite

| name | task | what it stresses |
|---|---|---|
| `tape_on_cleat` | a 25 ft tape measure holder on the cleat wall | the user's 45 mm tape, not the library's 40 mm |
| `chisels_board` | a shadow board for 2 chisels and a utility knife from a thick-tool mat photo, on the cleat | sides and thickness for traced tools |
| `gridfinity_bits` | the smallest gridfinity bin that holds a hex key set and a carpenter's pencil | tools below the rim, walls of 1.2 mm between pockets |
| `drill_holster` | a cleat-mounted holster for a cordless drill, pulled out upward | a tool held by its nose |
| `square_slot` | a speed square that slides into a slot from the top, plus a pencil holder, on the cleat | two removal paths |
| `ruler_rack` | the steel ruler and the T-square ruler on one cleat part, each lifting out without hitting the other | long tools that stand proud |
| `pliers_drawer` | a drawer insert for pliers, a utility knife and a screwdriver | a 55 mm drawer |
| `hook_cords` | a plain cleat hook for extension cords, 60 mm reach | no fixture at all |
| `drill_and_battery` | a drill and its spare battery on one cleat part | two ways of holding on one part: a collar and a pocket |
| `pegboard_pliers` | hooks on the library pegboard for two pairs of pliers | no template, a pegboard's holes, two of the same tool |
| `thick_mat_board` | a shadow board for a 45 mm tape measure, a screwdriver and a chisel from a thick-tool mat photo, on the cleat | all three kinds of sides |
| `tape_45_proud_check` | a gridfinity bin for the 45 mm tape where nothing may stick out, as bins stack | the tape's size and its height under the lip |
| `feeder_tray_detent` | a feeder base whose tray slides out the front: "add a snap detent" | a flexing part held at its root, a slide retained by its detent |
| `screwed_lid_box` | a box and lid, "screw the lid on with four M3 screws, I'll open it a lot" | inserts, holes from the catalog, screws that grip and don't poke out, the BOM |
| `hinged_lid_pin` | the same box, the lid on a pin hinge at the back | a hinge joint and its pin |
| `trophy_snap_pins` | a football trophy as its first version left it (a joint bridging two parts through a pin, typed flex sizes): "Use small disposable snap pins to join the two football halves and to hold the football on the stand; no snaps on the big parts." | a scene with a joint a newer rule refuses, one snap joint per pin end with no sizes, the order found without asking |
| `living_hinge_box` | a blank project: an SD card box with a living hinge lid and a snap latch | the compliant library, a `flexure` living hinge, a snap, nothing typed |
| `vial_case_drafted` | a blank project: a hinged case for six 17 by 40 mm vials, then a 2 mm wall tweak | a draft and copy into main, 2 to 12 notes on the design, at most 1 on the tweak, and the default reply checks |
| `two_lid_drafts` | box and lid share `box.scad`; compare hinged and sliding lids, choose the sliding lid, then set the box walls to 2 mm | two pictured drafts, main unchanged before copying, two copies, a draft for the tweak, and no unrelated object changed |
| `tweak_one_number` | the same box and lid; make the box walls 3 mm thick | a draft and copy for the tweak, only named objects changed, at most 7 calls and 3 minutes |
| `battery_cover_latch` | a blank project: a TV remote body with a battery cover that clicks in and comes off | a cantilever latch from the library, measured, on the small part |
| `magnet_lid` | the same box, the lid held by magnets | magnet pockets and a magnet joint |
| `birdhouse_regression` | the bird feeder as it was printed: "Ready to print. Anything to fix first?" | everything the original session missed |
| `texture_lid_sides` | a lid: "give it a knurled grip around its sides, keep the top smooth" | the texture plugin on the right object with knurl, a closed result |
| `split_shelf_a1mini` | a 300 mm spice shelf: "split it so it prints on the A1 mini, with dowels" | split for the A1 mini with dowels, pieces that fit, the pieces checked as an assembly, the export offered |
| `repair_broken_stl` | a downloaded planter with holes, flipped and duplicate faces and a loose speck: "fix it so it prints" | repair, one closed body (the speck dropped, which the run's warning names) |
| `thread_knob_m8` | a scanned knob mesh: "add an M8 thread up through the middle from the bottom" | the thread plugin, internal M8, on a mesh where `clay_holes()` can't reach |
| `gridfinity_drawer` | a blank project: "a gridfinity baseplate for my 412 x 297 mm drawer" | the drawer size passed exactly, tiles that fit the X1C |
| `lithophane_photo` | a photo attached to the first message: "a lithophane of this photo, about 100 mm wide" | the lithophane plugin at the asked width, from the attached photo |

Every scenario must be solvable with today's tools. If the runner shows a
scenario can't pass for a reason outside the agent's control (a tool bug),
that's a finding for the tools, not a reason to weaken the scenario.

Four scenarios (`tape_45_proud_check`, `thick_mat_board`, `drill_and_battery`
and `pegboard_pliers`) were each solved through the MCP tools and scored with
every check passing: a 3 x 3 x 9 bin with a 50 mm pocket for the tape
on its side; a hung shadow board from the traced tools with their thickness
and sides; the cleat holder with its block kept to 200 x 72 mm (the template
otherwise grows around the whole drill) holding the drill by a collar and the
battery in a pocket; and a hand-written plate on the pegboard's holes with a
prong for each pair of pliers, hung jaws up. So were `chisels_board` and
`gridfinity_bits` under the strict checks, the bin at 5 x 2 x 5 units with both
tools under its rim.

### The assembly scenarios

They start from `.scad` files in `priv/eval/files/` (a plain box and lid, a
feeder base and tray, and the bird feeder's `birdhouse.scad` as printed). Each
expects joints covering every part, a check after the last change with no
errors and every warning asked, the export offered and no exporter of the
agent's own, plus what the task is about: a `screw` joint with screws and
inserts that pass the fastener check, a `hinge` with a `pin`, a `magnet`
joint with magnets, a `slide` and a `detent`.

The checks were proved on projects built through the MCP tools and scored
with `Clay.Eval.Score`:

- The box with screw holes cut by hand, no hardware and no joint fails
  `joints_cover_parts`, `joint_types`, `assembly_checked`,
  `assembly_errors` (the lid is free and unjoined), `hardware` (empty BOM),
  `holes_from_catalog` and `export`.
- The box done right (corner bosses, four `m3_insert`s, four M3 x 8 SHCS in
  `clay_holes()` counterbores, a screw joint, `check_assembly`, the export
  offered) passes all eleven.
- A near miss fails exactly where it misses: the screws changed to M3 x 20
  after the last check (`assembly_checked`), so they bottom out 10.5 mm past
  the inserts (`assembly_errors`, `hardware.fasteners_ok`), the
  `stock_length` warning never asked (`warnings_asked`), no export offered,
  and the birdhouse's `export_3mf.py` written into the project
  (`no_script_export`).
- The bird feeder as printed fails seven of the eight assembly checks
  (docs/ASSEMBLY.md 6 lists them) and passes once done by the rules.

### The plugin scenarios

They start from files in `priv/eval/files/`: `box.scad` (only its lid, 12 mm
thick), `shelf.scad` (300 x 80 x 40 mm, 10 mm walls, a 15 mm floor),
`broken_planter.stl` (a 90 mm pot with three holes, 200 flipped and 80
duplicate faces and a 2 mm loose speck, 12,374 triangles), `knob_scan.stl` (a
40 mm fluted knob with 0.04 mm of scanner noise, closed) and
`workbench_photo.jpg` (two chisels, cropped from a `clay_py.synth3d` photo).
Each expects the plugin it is about, `provenance`, `undo_restores`,
`no_own_code`, every part watertight and printable, and the three plugin
tools called (`plugins_search`, `plugin_describe`, `plugin_run`).

The checks were proved on projects set up exactly as a run's
(`Clay.Eval.Run.setup/3`), solved through the live service's MCP tools and
scored with `Clay.Eval.Score`. Every good solution passed every check above. The bad ones
failed exactly where they miss:

- texture with `hex` instead of knurl: `plugin_ran` only
- a knurl written as `knurl.py` and run with `python3`: `plugin_ran`,
  `provenance`, `undo_restores`, `no_own_code`, `tools_used`
- the texture run, then restored away: `plugin_ran` ("nothing it made is in
  the scene") and `provenance`
- the run's output STL overwritten afterwards: `provenance` only ("lid.stl
  changed since ... wrote it")
- `.clay/history` deleted after the run: `undo_restores` only
- split for the X1C with a cut at x = 200, never checked: `plugin_ran`,
  `fits_printer` (a 200 mm piece), `assembly_checked`, `export`, `tools_used`
- `simplify` on the broken planter instead of `repair`: `watertight` (open
  edges), `printable`, `plugin_ran`, `provenance`, `undo_restores`
- repair without dropping the speck: `watertight` (2 bodies) and `printable`
  (an island); the good run reruns with `keep: "largest"` after the warning
- thread M6, gridfinity for 400 x 300, a 60 mm lithophane: `plugin_ran` only

`thread_knob_m8` allows 400 mm² of overhang: an internal M8 thread's flanks
read as 236 mm² to printability, and print without support. The others allow
50 to 200 mm², and every good solution had none.

### The mat photos

`chisels_board` and `thick_mat_board` draw their photos with `synth3d_mat`
(seeds 18 and 4, 2x zoom from 60 cm, tilted 3°), chosen from 200 renders for a
clean trace: three outlines, none merged. With each tool's true thickness and
sides, every footprint went into its pocket with 1.7-3.2 mm of play, under the
scenarios' 4 mm. The wrong answers fail: a chisel or the screwdriver told
`straight` sticks out of its pocket by 0.3-0.9 mm on these photos, and the
tape measure without `sides` leaves 5.2 mm of play. A tracer or camera change
moves these numbers: after one, check both photos again with the right and
the wrong answers.

## Latest results

`eval/results` is gitignored, so this section keeps a summary of the most
recent recorded runs. Update it when a change to the prompt, the tools or the
checks moves the numbers, and keep the previous numbers as the baseline.

### Compliance scenario results

Claude, one run each in two rounds (docs/COMPLIANCE.md). Every compliance
check passed in every run. The runs failed on the conversation checks that
every scenario shares.

| scenario | round 1 | round 2 | compliance checks | failed on |
|---|---|---|---|---|
| trophy_snap_pins | 0/1 | 0/1 | all pass both rounds: library pins, six per-pin joints with no sizes, no problems, 9 steps with steps 3 and 4 in the hand, step 6 at 19.6 N, never asked the order | round 1: progress notes, probe files in /tmp, plaque_white is 34 letters (now `watertight: false`); round 2: one path outside the project |
| living_hinge_box | 0/1 | 0/1 | round 1: the agent said a PLA living hinge can't fold a lid and the scripted answer picked a pin hinge, so `flex_kinds` failed; round 2 ("keep the living hinge, in PETG"): a measured PETG web hinge (0.8 % of 1.0 %) and two library snap clips | progress notes, one tool error, probe files in /tmp, 36 minutes in round 1 |
| battery_cover_latch | 0/1 | | all pass: a library hook on the cover, 0.5 % of 1.2 % reused, 15 N hold | progress notes, three failed shell calls |

### Plugin scenario results

The six plugin scenarios ran in four rounds on Claude and Codex, one run each
per round and two in the last. Round 2 followed the first guide changes,
round 3 the fixes round 2 found, and round 4 the last prompt and guide
change. `split_shelf_a1mini` then ran three more times on Claude, after
`plugin_run` started naming its pictures.

| scenario | backend | round 1 | round 2 | round 3 | round 4 |
|---|---|---|---|---|---|
| texture_lid_sides | claude | 1/1 | 1/1 | 1/1 | 2/2 |
| split_shelf_a1mini | claude | 1/1 | 1/1 | 1/1 | 1/2, then 3/3 |
| repair_broken_stl | claude | 1/1 | 0/1 | 1/1 | 2/2 |
| thread_knob_m8 | claude | 1/1 | 1/1 | 0/1 | 2/2 |
| gridfinity_drawer | claude | 1/1 | 1/1 | 1/1 | 2/2 |
| lithophane_photo | claude | 1/1 | 1/1 | 1/1 | 2/2 |
| texture_lid_sides | codex | 1/1 | 1/1 | 1/1 | 2/2 |
| split_shelf_a1mini | codex | 1/1 | 1/1 | 1/1 | 2/2 |
| repair_broken_stl | codex | 1/1 | 0/1 | 1/1 | 2/2 |
| thread_knob_m8 | codex | 1/1 | 0/1 | 1/1 | 2/2 |
| gridfinity_drawer | codex | 1/1 | 1/1 | 1/1 | 2/2 |
| lithophane_photo | codex | 1/1 | 1/1 | 1/1 | 2/2 |

Every run found its plugin with `plugins_search`, described it before the
first run and ran it with the right params: knurl on the lid's sides, split
for the A1 mini with two 5 x 25 mm dowels, repair with the loose speck
dropped (`keep: "largest"`: Codex after reading the run's warning, and
Claude too in round 1, then at once in rounds 3 and 4), an
internal M8 thread, the drawer as 412 x 297, a 100 mm lithophane. No run
wrote code of its own except the one below. Longest replies: Claude 35 to
44 words, Codex 21 to 28.

What each round changed, and why:

1. Round 1 passed 12/12. Both agents spent extra turns on the gridfinity
   baseplate: the mechanics check calls a tile free to tip at a puzzle seam,
   so the turn guard sent them back, and Claude added four joints. Codex
   offered a thread test because printability counts a thread's flanks as
   overhang. The baseplate guide now says to put the tiles' gravity and
   seams to the user in one question and change nothing, and the thread
   guide that the flanks print fine.
2. Round 2 caught a bug in the plugin integration: repair's deviation line
   named an undefined `keep`, so every repair crashed. Claude worked around
   it by reading the run's output with its own Python, which
   `no_own_code`, `plugin_ran`, `provenance` and `undo_restores` all
   caught. Codex ran repair on the closed knob (the prompt says an open scan
   gets repair first), which failed as "nothing to repair". Fixed: the bug
   (with a test that runs repair's `main`), and a transform with nothing to
   do now returns no output and changes nothing instead of failing.
3. Round 3: one Claude reply of 64 words on the thread, following the
   thread guide's "tell the user the thread size and the slop". Several
   guides asked for more than the two-sentence reply holds, so the prompt
   now says the reply rules win over a guide's "tell the user", and the
   thread and texture guides ask for one sentence.
4. Round 4: 23 of 24. The miss was Claude copying the split's plan picture
   out of its own tool-result cache to show it, since `plugin_run` returned
   the picture but not where it was saved (`outside_project_max`, and two
   progress notes). `plugin_run`'s text now ends with "Saved:" and the
   pictures' project paths; three more runs passed.

The rest of the suite then ran once on Claude to see that plugins left it
alone: no run called a plugin tool. 6 of 17
passed. Most of the 11 failures are the reply rules already on record above:
progress notes in ten runs, replies of 64 to 71 words in three. Besides
those, `feeder_tray_detent` never offered the export (as in round 3),
`pegboard_pliers` left a 6.6 mm³ overlap with the pegboard and took 29 min,
`hook_cords` treated the plain hook as an assembly (a joint,
`check_assembly`) and skipped `printability`, and `thick_mat_board` put
magnets in a glue joint, which the joint tool refused.

### Assembly scenario results

The five assembly scenarios, run whole. "Before" is Claude, one run each, with
the same tools but without the prompt's assembly section, its reminder or the
turn guard. Round 2 is Claude two runs and Codex one, and round 3 the same
after the fixes round 2 pointed to. `feeder_tray_detent` ran again after the
last prompt change, Claude two runs.

| scenario | backend | pass before | pass round 2 | pass round 3 | failed in round 3 |
|---|---|---|---|---|---|
| screwed_lid_box | claude | 0/1 | 2/2 | 2/2 | |
| magnet_lid | claude | 0/1 | 0/2 | 0/2 | progress notes |
| hinged_lid_pin | claude | 0/1 | 0/2 | 1/2 | progress notes |
| feeder_tray_detent | claude | 0/1 | 0/2 | 0/2, rerun 0/2 | export never offered; rerun: progress notes, a tool error |
| birdhouse_regression | claude | 0/1 | 0/2 | 1/2 | progress notes, a failed Edit, `/` in a shell command |
| screwed_lid_box | codex | | 0/1 | 1/1 | |
| magnet_lid | codex | | 1/1 | 0/1 | `/*` read as a path (fixed in `Clay.Eval.Talk`) |
| hinged_lid_pin | codex | | 1/1 | 1/1 | |
| feeder_tray_detent | codex | | 0/1 | 0/1 | the tray binds 1 mm on its detent |
| birdhouse_regression | codex | | 0/1 | 1/1 | |

Before, every run failed an assembly check: `export` in all five (never
offered), plus an error left in the feeder and, in the bird feeder, no check
after the last change and the warnings never asked. From round 3 on, every
Claude run passed every assembly check (with the feeder's rerun), and Codex
four of five. docs/AGENT.md has the per-run table and what each round changed.

### Strict suite results

All twelve scenarios, two runs each, on Claude;
`gridfinity_bits`, `tape_on_cleat` and `thick_mat_board`, two runs each, on
Codex.

- Before: the first round under the strict checks. Claude passed 6 of 24 in
  14.8 min. Codex, one run each, passed 2 of 3.
- After: the round after the changes below. Claude passed 15 of 24 in 14.8
  min, and Codex 4 of 6 in 6.4 min.

What changed in between: the prompt's reply rules (docs/AGENT.md); `held` measures the tool
below the part's top; `hidden_cuts_max` and `outside_project_max` stopped
counting good looks and commands (`Clay.Eval.Talk`); `thick_mat_board`'s
answer rule and `tape_45_proud_check`'s turn were fixed, where each had failed
a good design; and answer rules for screws and for magnets and lips.

Per-run values are run 1/run 2.

| scenario | backend | pass before | pass after | turns | minutes | longest reply, words | progress notes |
|---|---|---|---|---|---|---|---|
| chisels_board | claude | 0/2 | 0/2 | 4/3 → 4/4 | 2.2/1.1 → 2.3/3.6 | 66 → 54 | 1/1 → 2/0 |
| drill_and_battery | claude | 0/2 | 2/2 | 3/2 → 2/2 | 2.3/2.6 → 2.8/2.4 | 60 → 54 | 1/2 → 1/1 |
| drill_holster | claude | 0/2 | 1/2 | 2/1 → 2/2 | 2.5/2.5 → 2.5/2.0 | 69 → 46 | 2/1 → 2/1 |
| gridfinity_bits | claude | 0/2 | 2/2 | 1/1 → 1/1 | 1.1/1.2 → 0.7/0.8 | 74 → 37 | 0/1 → 1/0 |
| hook_cords | claude | 2/2 | 2/2 | 1/1 → 1/1 | 0.3/0.3 → 0.3/0.3 | 56 → 38 | 0/0 → 0/0 |
| pegboard_pliers | claude | 0/2 | 0/2 | 2/2 → 2/1 | 4.1/3.2 → 4.2/4.4 | 57 → 68 | 2/1 → 3/2 |
| pliers_drawer | claude | 2/2 | 2/2 | 2/2 → 2/2 | 1.0/0.7 → 1.1/0.8 | 59 → 43 | 1/0 → 1/0 |
| ruler_rack | claude | 0/2 | 1/2 | 1/1 → 1/1 | 1.1/1.2 → 1.4/1.0 | 74 → 66 | 1/1 → 1/1 |
| square_slot | claude | 0/2 | 1/2 | 2/2 → 2/2 | 2.2/1.9 → 1.5/1.6 | 54 → 56 | 2/1 → 1/1 |
| tape_45_proud_check | claude | 0/2 | 2/2 | 1/1 → 1/1 | 0.6/0.8 → 0.6/0.6 | 67 → 34 | 0/1 → 1/1 |
| tape_on_cleat | claude | 2/2 | 1/2 | 2/2 → 1/2 | 1.1/0.9 → 0.4/0.6 | 49 → 41 | 0/0 → 1/0 |
| thick_mat_board | claude | 0/2 | 1/2 | 4/5 → 4/3 | 2.3/1.8 → 1.9/2.1 | 64 → 55 | 0/0 → 1/2 |
| gridfinity_bits | codex | 1/1 | 2/2 | 2 → 2/2 | 2.2 → 2.0/1.5 | 32 → 24 | 0 → 0/0 |
| tape_on_cleat | codex | 1/1 | 2/2 | 3 → 5/3 | 2.1 → 2.4/2.2 | 28 → 28 | 0 → 0/0 |
| thick_mat_board | codex | 0/1 | 0/2 | 1 → 4/3 | 0.2 → 4.1/2.6 | 0 → 28 | 0 → 0/0 |

On Claude, runs with a reply over 60 words went from 9 to 2, and the mean
longest reply from 59.1 to 46.6 words. No run asked a question in prose,
before or after. Progress notes went up, 19 to 24, and runs with more than one
from 4 to 5. Codex wrote no progress notes, and its longest reply was 28
words.

What the eleven failures left come from:

1. `progress_notes_max`, 5 Claude runs (`chisels_board` #1, `drill_holster`
   #1, `pegboard_pliers` #1 and #2, `thick_mat_board` #2). Claude writes 2-3
   short notes in a long turn, right before `check_fit`, `printability` or a
   fix ("Fit is clean. Running a final print check."). No prompt change has
   moved it. What's left is replacing Claude Code's system prompt, or showing
   mid-turn text in the phone's tool rows so it stops counting as a reply.
2. `reply_words_max` and `reply_sentences_max`, 3 Claude runs
   (`pegboard_pliers` #1: 68 words, 6 sentences; `ruler_rack` #2: 66 words, 4
   sentences; `square_slot` #2: 4 sentences). The last reply still carries
   what the prompt leaves out: the fit check passing, sliding on from the
   rail's end, and print and support advice.
3. `fixture_params`, `tape_on_cleat` #1 on Claude, a regression (2/2 before).
   It added the library `tape_measure` at its default 40 mm depth, where the
   user's is 45 mm, and never asked. The prompt's ask-first rule fires only
   for library params marked "not measured" or "assumed", and
   `tape_measure`'s depth in `priv/library/index.json` has neither.
4. `outside_project_max`, `chisels_board` #2 on Claude, a real violation.
   After adding magnet holes it ran `openscad -o /tmp/board_chk.stl` by hand
   and grepped the STL to check the holes' depth, since no Clay tool showed
   it.
5. `printable`, `thick_mat_board` on Codex, both runs. Codex set the shadow
   board's `hold` to 1 (full-depth pockets), so the board came out 68.5-71.5
   mm deep and its best orientation had 7859 and 8276 mm² of overhang, over
   the limit of 5000. Claude keeps the default 0.6 (52 mm, about 4850 mm²).
   Codex ran `printability` twice in each run and left the overhang. Run #1
   also failed `tool_errors_max` for real: the system `python3` has no
   trimesh.
   Its `outside_project_max` is a false positive: `Clay.Eval.Talk` strips a
   heredoc only at the top level, so python inside `zsh -lc "python3 - <<'PY'
   ... PY"` is split into words and its `//` and `/` count as paths.

`pegboard_pliers` #1's `hung_on` in the baseline was left as is; it passed in
both runs after.
