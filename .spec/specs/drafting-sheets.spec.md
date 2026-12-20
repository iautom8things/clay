# Drafting area: dimensioned sheets

Before modelling a new design, the agent draws plan and side views at true size, with the
sweep of anything that moves, and reads its own drawing.

## Intent

In one observed run the agent thought for 12 minutes, wrote the model in 2, then found
the vials hitting the lid. A sheet takes seconds and needs no OpenSCAD, so the person and the
agent can both look at the layout before any solid exists. It doesn't wait for approval.

```yaml spec-meta
id: clay.drafting_sheets
kind: workflow
status: draft
summary: A fast 2D dimensioned drawing tool the agent uses on a new design before its first part.
surface:
  - py/src/clay_py/drawing.py
  - py/src/clay_py/__init__.py
  - lib/clay/mcp/tools/workpad.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/agent/prompt.ex
  - lib/clay/agent/backend.ex
  - lib/clay/agent/claude.ex
  - lib/clay/workpad.ex
  - lib/clay/eval/scenario.ex
  - lib/clay/eval/turn.ex
  - lib/clay_web/live/chat/turn.ex
  - lib/clay/eval/score.ex
  - lib/clay/eval/talk.ex
  - priv/eval/vial_case_drafted.json
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.drawing_becomes_the_part
  - clay.decision.drafting_area_stays_out_of_the_design
```

```yaml spec-requirements
- id: clay.drafting_sheets.contract
  priority: must
  statement: >-
    draw_sheet must take a title and 1 to 4 views of up to 400 shapes in total: rect, circle, poly,
    line, grid and sweep, with roles body, pocket, held and axis, and dims of from, to, offset and an
    optional label. A spec with no views, 5 views, a bad type or too many shapes must be a plain error the
    agent can fix, and it must draw nothing. Optional per-view origin must contain three finite mm coordinates within 10000 mm. Optional plane must contain perpendicular unit u/v axes, including rotated views. Invalid placement must draw no image and emit no structured sheet data. Coordinates must be finite and bounded, labels must stay on one line without control characters, and output must stay inside the project.
- id: clay.drafting_sheets.numbers_are_measured
  priority: must
  statement: >-
    A dim with no label must read the distance actually drawn. A sweep's arc radius must come from the
    outline's farthest point from its pivot, and an along sweep's label from its distance, so a number or
    arc on the sheet can't disagree with the geometry.
- id: clay.drafting_sheets.fast
  priority: must
  statement: >-
    A sheet of the plan's example spec must render in under 3 s with no OpenSCAD, no mesh and no Mac-only
    dependency, using only packages already in py/pyproject.toml. All views must share one mm scale, in one
    column, 1200 px wide and at most 2400 px tall.
- id: clay.drafting_sheets.agent_sees_it
  priority: must
  statement: >-
    The tool must return its text, the measured dimensions and the picture to the agent, and the picture
    must reach working-picture detail through the same recording path as any other, captioned "Drew it up". The stage also receives structured sheet data with the sheet title and original PNG after both files exist, and Claude tool errors emit tool_failed without losing sheet tracking. It must not
    change History.fingerprint/1 or mark the scene as seen.
- id: clay.drafting_sheets.new_designs_only
  priority: must
  statement: >-
    The local prompt must tell the agent to draw once before modelling a new design and to skip it for a
    tweak. On vial_case_drafted, on both backends, a successful draw_sheet must be the first drafting item and come before the first add_object,
    new_part or in-project .scad file write, including shell writes, of the first scripted message. A new-project starter box is a placeholder, not an existing design. The first rough sheet must come early from the person's dimensions, before library reads or probes. Later scripted messages must draw no sheets; refused calls draw none.
- id: clay.drafting_sheets.local_only
  priority: must
  statement: >-
    With hosted enabled, the tool must refuse and not be listed, and it must be in @not_on_worker. The
    worker's prompt must not name it.
- id: clay.drafting_sheets.readable_on_a_phone
  priority: must
  statement: >-
    A real sheet at 390 by 844 must show its hinge sweep and legible measured dimensions on the stage,
    with an original-image link for pinch zoom. Nonmodal chapter detail must retain the original PNG and its pinch-zoom action after the old Drafting area modal is removed. Short dimension labels must stay clear of every dimension arrow in their view and lead to their own arrow, bold headings must fit, and a sheet with legends that leave no readable drawing must return a plain error.
```

```yaml spec-scenarios
- id: clay.drafting_sheets.scenario.h4_preservation
  given: ["The next Local tool result contains a drawing and a landing notice."]
  when: ["Clay returns both to the agent."]
  then: ["The drawing content and its measured dimensions remain intact; the landing notice only adds text."]
  covers: [clay.drafting_sheets.agent_sees_it]
- id: clay.drafting_sheets.scenario.bad_specs
  given:
    - Specs with no views, 5 views, a shape of type blob, and 401 shapes.
  when:
    - clay-py sheet runs on each.
  then:
    - Each raises UserError naming the problem, and no file is written.
  covers:
    - clay.drafting_sheets.contract
- id: clay.drafting_sheets.scenario.measured
  given:
    - A dim from [0, 0] to [66, 0] with no label, a sweep with a pivot and an outline whose farthest point is 46 mm away, and an along sweep of [0, 45].
  when:
    - The sheet renders.
  then:
    - The dimensions read 66 mm and 45 mm, and the arc's radius is 46 mm.
  covers:
    - clay.drafting_sheets.numbers_are_measured
- id: clay.drafting_sheets.scenario.fast
  given:
    - The plan's example two-view spec.
  when:
    - It renders on a machine with no OpenSCAD on PATH.
  then:
    - It takes under 3 s and writes a PNG 1200 px wide.
  covers:
    - clay.drafting_sheets.fast
- id: clay.drafting_sheets.scenario.through_the_tool
  given:
    - A %LocalActor{} on a project, then the local Scope, then hosted enabled.
  when:
    - draw_sheet is called through Tools.call/4.
  then:
    - The local actor gets text and an image block and one pad_item, and the fingerprint is unchanged.
    - Scope gets the picture and records nothing.
    - Hosted refuses, and the tool isn't listed.
  covers:
    - clay.drafting_sheets.agent_sees_it
    - clay.drafting_sheets.local_only
- id: clay.drafting_sheets.scenario.real_new_design
  given:
    - The vial_case_drafted scenario on Clay Local, on each backend.
  when:
    - bin/clay eval runs it.
  then:
    - sheet_before_model and sheets_on_tweaks_max pass.
    - estimated_cost_usd rises by at most 15% over S2's run.
  covers:
    - clay.drafting_sheets.new_designs_only
- id: clay.drafting_sheets.scenario.phone
  given:
    - A real new-design turn on a development server, on each backend.
  when:
    - The person opens the first tile at 390 by 844.
  then:
    - The sheet is the first tile, it shows the hinge sweep, and its dimensions are legible.
  covers:
    - clay.drafting_sheets.readable_on_a_phone
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.drafting_sheets.contract
    - clay.drafting_sheets.numbers_are_measured
    - clay.drafting_sheets.fast
    - clay.drafting_sheets.agent_sees_it
    - clay.drafting_sheets.new_designs_only
    - clay.drafting_sheets.local_only
    - clay.drafting_sheets.readable_on_a_phone
```
