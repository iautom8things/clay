# Structured drawings in the stage

G1 registers drawing placement and mismatch fallback. G2 registers measured
replay inputs and exact facet masks. G3 adds real-mesh arrival, measured replay animation, contours and reduced-motion
presentation. Real-agent and
installed Local evidence remain required before this subject leaves draft status.

```yaml spec-meta
id: clay.studio_sheets
kind: workflow
status: draft
summary: Measured plan and side drawings register only to matching real geometry.
surface:
  - lib/clay/mcp/tools/workpad.ex
  - py/src/clay_py/drawing.py
  - assets/js/studio/sheets.js
  - assets/js/studio/arrivals.js
  - assets/js/studio/check_replay.js
  - assets/js/studio/presence.js
  - lib/clay_web/live/project/checks.ex
  - test/clay/signatures_contract_test.exs
  - assets/js/viewer/index.js
  - lib/clay/assembly.ex
  - lib/clay/workpad/drafts.ex
  - lib/clay/mechanics.ex
  - lib/clay/mcp/tools/mechanics.ex
  - py/src/clay_py/fit.py
  - py/src/clay_py/printability.py
  - py/src/clay_py/__init__.py
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.drawing_becomes_the_part
```

```yaml spec-requirements
- id: clay.studio_sheets.registration
  priority: must
  statement: >-
    draw_sheet must preserve its original agent PNG/result and emit validated finite
    bounded optional plane/origin data. Plan/floor and side/glass must share
    millimeters with geometry. Registration to the drawn part's real bbox takes 400 ms;
    a fixture or a part of another size never registers a sheet. A turn's sheet stays
    on stage while the stage follows that turn's draft. Dimension labels and leader
    lines remain readable on phone.
- id: clay.studio_sheets.fallback
  priority: must
  statement: >-
    Registration error greater than 3 mm or greater than 5 percent against the drawn
    part must show the sheet as a transparent alpha-keyed side pane at 30 percent,
    offset clear of top-left controls and the centered model, until a later part of
    the turn registers. The model must never scale to fake agreement
    or require an approval prompt.
- id: clay.studio_sheets.arrival
  priority: must
  statement: >-
    Only a real published STL may trigger part arrival. New parts and first-session
    parts print in behind a violet edge for 500 to 1100 ms. Reloading an
    already visible matching snapshot must show the whole assembly without
    replaying its arrival. Changed parts crossfade for 200 ms. A pending
    ghost must keep the last loaded hash. Settling that
    hash again must leave the mesh intact. Effects must never mutate saved transforms.
- id: clay.studio_sheets.check_replay
  priority: must
  statement: >-
    Replay inputs must use actual checked hashes, joint frames/range, collision
    artifact and exact worst_t with validated finite data. Assembly must retain
    measured order, seated copy poses and motion frames. Missing or unmeasured
    inputs stay unknown. Draft viewer manifests must preserve already routed
    artifact URLs without adding a second draft prefix.
    Artifact URLs must resolve only to owned files and
    checked hashes or poses that changed must refuse. Checked motion definitions
    must include stationary objects and their ancestors. Validation must require
    the complete moving-object and keyframe sample coverage used by the producer.
    Fit swings for 1.2 s and holds the worst pose 300 ms; corrected data replays
    clean. Assembly separation/settle takes 700 ms per measured step.
    Contours and luminance must survive grayscale. Reduced motion uses still
    diagnostic poses. Temporary draw poses must never change saved transforms.
- id: clay.studio_sheets.facet_mask
  priority: must
  statement: >-
    Printability overlay inputs must bind the exact original mesh hash, original
    facet indices and print orientation. They must include the measured overhang
    mask, print-space normals and angles. Validation must refuse stale hashes or
    mismatched transforms. The stage must show the measured amber mask and angle
    in its exact print orientation. Mechanics verdicts and connector admission
    remain unchanged.
- id: clay.studio_sheets.motion_limits
  priority: must
  statement: >-
    Presence must run at most 30 fps, make the rim static after ten seconds and
    the band static after thirty seconds, then request no resting frames even
    for a long job. Reduced motion must retain still diagnostic poses.
```

```yaml spec-scenarios
- id: clay.studio_sheets.scenario.h4_discard
  given: ["A rendered draft has retained sheet and mesh replay."]
  when: ["The person discards the draft and a stale caller tries to render it."]
  then: ["Render admission refuses before publishing output; retained replay and Main remain intact."]
  covers: [clay.studio_sheets.arrival]
- id: clay.studio_sheets.scenario.arrival
  given: [A first part is pending then a real STL arrives and a small edit follows.]
  when: [The loaded generations commit.]
  then:
    - No ghost or unloaded bytes animate. The first arrival prints in for 800 ms.
    - A matching snapshot hands off to the assembled model. New parts still animate.
    - A pending part that settles with the same hash keeps its mesh and materials.
    - The edit crossfades for 200 ms and saved transforms remain unchanged.
  covers: [clay.studio_sheets.arrival]
- id: clay.studio_sheets.scenario.motion_limits
  given: [A render is held for sixty seconds with presence enabled.]
  when: [The fake clock and real rendering wait cross each cutoff.]
  then:
    - Presence stays within 30 fps. The rim freezes at ten seconds and the band at thirty.
    - The stage rests at zero frames and reduced motion keeps a diagnostic still.
  covers: [clay.studio_sheets.motion_limits]
- id: clay.studio_sheets.scenario.registration
  given: [A measured sheet precedes a matching published mesh with a rotated plane and origin.]
  when: [The real mesh finishes loading.]
  then:
    - The sheet registers at the same mm scale in 400 ms and its original PNG remains available for zoom.
    - Invalid origins and nonorthogonal axes refuse before drawing or publishing.
  covers: [clay.studio_sheets.registration]
- id: clay.studio_sheets.scenario.fallback
  given: [A sheet and first real mesh deliberately disagree.]
  when: [Registration computes either threshold violation.]
  then: [The drawing becomes a side pane at 30 percent and model dimensions remain unchanged.]
  covers: [clay.studio_sheets.fallback]
- id: clay.studio_sheets.scenario.check_replay
  given: [A known oracle collision followed by a corrected check and a missing artifact.]
  when: [The check publishes structured replay inputs.]
  then:
    - The immutable collision matches the exact worst pose and actual checked bytes.
    - Fit travels for 1200 ms with an exact 300 ms worst-pose hold and then rests.
    - A corrected check has no collision and missing or stale inputs refuse replay.
    - Assembly separates and settles each measured step in 700 ms.
    - Reduced motion keeps a still pose and collision contours remain visible in grayscale.
    - Ending a turn or changing project/feed clears a visible still with one repaint, then schedules zero resting frames.
    - Assembly keeps the solver order and copy poses without inventing collision motion.
    - Adding motion to a stationary body or ancestor refuses both fit and assembly replay.
    - Changed motion definitions or required keyframe samples refuse even when old sample matrices still match.
  covers: [clay.studio_sheets.check_replay]
- id: clay.studio_sheets.scenario.facet_mask
  given: [An asymmetric rotated STL with shuffled facets and a removed sliver.]
  when: [Printability produces the mask and the consumer validates its mesh and transform.]
  then:
    - Measured facets retain their original indices and exact print-space normals and angles.
    - A stale hash or different print transform refuses.
    - Only measured original facets draw amber in the checked print orientation with an angle label.
    - Checks replays a saved report's immutable facet-mask artifact after validating its hash, part identity and checked print transform.
    - Switching to the Checks panel shows a loading indicator immediately while saved reports load asynchronously, leaving replay and facet-mask validation unchanged.
  covers: [clay.studio_sheets.facet_mask]
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_sheets.arrival
    - clay.studio_sheets.motion_limits
    - clay.studio_sheets.registration
    - clay.studio_sheets.fallback
    - clay.studio_sheets.check_replay
    - clay.studio_sheets.facet_mask
```

The headless sheets-check.js exercises the mounted production viewer, real PNG
textures, post-sheet mesh admission, matching and mismatch flows, and phone zoom.
The real new-design eval and cost comparison are separate execution gates.

G2 runs `test/clay/studio/check_cues_test.exs` against real fit, printability and
mechanics artifacts and authenticated file routes. Python runs
`py/tests/test_fit.py` and `py/tests/test_printability_flex.py` for the collision
oracle and facet/normal correspondence. G3 executes `test/clay/signatures_contract_test.exs` for production-calling fake-clock
checks and real fit/assembly/rotated print fixtures. Run the headless
`assets/viewer-test/signatures-check.js` on desktop and phone, including both themes,
grayscale, reduced-motion stills and a real sixty-second held job. The fixture
walkthrough does not establish a real agent turn or installed Clay Local evidence.
