# Plugins

Plugins validate manifests and files. Their sheet loads outside render, and
chat examples explain their handoff. These contracts do not qualify generated
geometry.

```yaml spec-meta
id: clay.plugins
kind: module
status: active
summary: Manifest diagnostics, file boundaries, async sheets and focused chat examples.
surface:
  - lib/clay/plugins/manifest.ex
  - lib/clay/plugins/schema.ex
  - lib/clay/plugins/inputs.ex
  - lib/clay/plugins/check.ex
  - lib/clay/plugins/run.ex
  - lib/clay/plugins/place.ex
  - lib/clay/curve_split.ex
  - lib/clay/coloring.ex
  - lib/clay/filaments.ex
  - lib/clay_web/live/plugin_components.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay_web/live/chat/composer.ex
decisions:
  - clay.decision.floating_chat_shell
```

```yaml spec-requirements
- id: clay.plugins.manifest_diagnostics
  priority: must
  statement: >-
    Manifest.load/1 must reject a malformed plugin manifest with a list that
    retains its independent field errors, including unknown fields, invalid
    version and API version, missing runtime entry and missing parameter
    descriptions or defaults. A structurally valid manifest with an invalid
    example must also be rejected. Example errors must identify the example
    index and the unknown parameter, exceeded bound or missing required input.
- id: clay.plugins.safe_file_inputs
  priority: must
  statement: >-
    File and image input validation and copying must reject symlinks at the
    input file or a parent directory. Inputs.build must recheck the path when
    a previously valid file becomes a symlink after validation. For an ordinary
    file input, the returned file must contain the supplied bytes and the run
    record's SHA256 must match that returned file.
- id: clay.plugins.rejected_outputs_preserve_scene
  priority: must
  statement: >-
    A plugin run that returns a linked output file or linked output directory
    must return an output-rejected error, retain the scene's original bytes,
    leave the outside file unchanged and record rejected run status. A generated
    SCAD destination that is a dangling symlink must likewise refuse, preserve
    that link and the scene, and create no file at the outside target.
- id: clay.plugins.async_sheet
  priority: must
  statement: >-
    Opening Plugins must show its sheet and skeleton in the browser before
    acknowledgement. Runs, the catalog, broken plugins, stale runs and revision
    references must load outside render with assign_async. A running plugin's
    progress ticks must keep the cached list. A completed or failed plugin job
    must refresh it when the sheet is open. A read failure must report failure
    rather than claim no plugins are installed.
- id: clay.plugins.chat_handoff
  priority: must
  statement: >-
    A plugin row that supplies a chat example must say Opens in the chat.
    Choosing it must put the example in Chat, close covering tool panels and
    the Plugins sheet, and show Edit and send to run followed by the plugin
    title. The LiveView must request composer focus with the medium detent.
    The composer must place the caret at the end and settle a phone sheet at
    medium after focusing. The handoff must wait for the person to send it.
- id: clay.plugins.split_and_color_parity
  priority: must
  statement: >-
    Split output extras carrying replace_paint must replace piece 1's paint and
    copy transferred paint onto pieces 2..n without keeping the internal
    replace_paint marker in scene.json, and Place.revert must restore piece 1's
    original print_extras. CurveSplit must accept magnet pocket and keyed
    pentagonal peg connector options and cast them against the curve_split
    manifest schema. Coloring.clean_specks and Coloring.simplify must clean
    sub-threshold painted strokes, forward simplify.min_island_mm2 on Apply,
    and merge excess colours to at most the target filament count using
    CIE L*a*b* distance in Clay.Filaments.
```

```yaml spec-scenarios
- id: clay.plugins.scenario.invalid_examples
  given:
    - "An otherwise valid transform manifest has an example with an unknown colour parameter and factor 9 above its maximum of 2, and another example lacks its required object input."
  when:
    - "Manifest.load/1 reads the plugin folder."
  then:
    - "Loading returns an error list naming examples[0].params.colour, examples[0].params.factor and examples[1].inputs.object."
  covers:
    - clay.plugins.manifest_diagnostics
- id: clay.plugins.scenario.input_link_substitution
  given:
    - "A project contains a regular input.json and Inputs.errors accepts it for a file slot."
  when:
    - "The file is replaced by a symlink to an outside file before Inputs.build runs."
  then:
    - "Building the run's inputs returns an error instead of accepting the substituted path."
  covers:
    - clay.plugins.safe_file_inputs
- id: clay.plugins.scenario.linked_plugin_output
  given:
    - "A disposable project has a saved scene and a fixture plugin returns either a linked output file or a linked output directory."
  when:
    - "The production plugin runner executes the request through its job."
  then:
    - "The result reports output rejection and Nothing changed."
    - "The saved scene and outside file keep their bytes, no outside file is copied into the project, and the runs have rejected status."
  covers:
    - clay.plugins.rejected_outputs_preserve_scene
- id: clay.plugins.scenario.slow_sheet_and_ticks
  covers:
    - clay.plugins.async_sheet
  given:
    - A project's plugin run metadata read is blocked.
  when:
    - Plugins opens, the read completes, progress ticks arrive, and the job ends.
  then:
    - The sheet shows its skeleton before data arrives.
    - Progress ticks retain the loaded rows without another read.
    - Job completion refreshes the rows from disk.
    - Opening a retained run after Undo removed its derived object still renders its details and revision actions.
- id: clay.plugins.scenario.chat_example
  covers:
    - clay.plugins.chat_handoff
  given:
    - The Plugins sheet offers Grow as a chat example.
  when:
    - The person chooses Grow.
  then:
    - The row promised Opens in the chat.
    - Chat contains the example, Plugins closes, and the toast names Grow.
    - The focus event requests medium and the composer leaves its caret at the end.
    - No plugin runs before the person sends the example.
- id: clay.plugins.scenario.split_and_color_parity
  covers:
    - clay.plugins.split_and_color_parity
  given:
    - A painted part is split, CurveSplit switches to magnet pocket or keyed pentagonal peg fill, or Colors cleans stray specks and simplifies to N filaments.
  when:
    - Place.place and Place.revert run, CurveSplit.to_args casts against the manifest, and Coloring.clean_specks / Coloring.simplify run.
  then:
    - Transferred paint lands on all split pieces and reverts cleanly, magnet and pentagon parameters validate against the manifest, and Colors merges specks and excess filaments in CIE L*a*b*.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.plugins.manifest_diagnostics
    - clay.plugins.safe_file_inputs
    - clay.plugins.rejected_outputs_preserve_scene
    - clay.plugins.async_sheet
    - clay.plugins.chat_handoff
    - clay.plugins.split_and_color_parity
```
