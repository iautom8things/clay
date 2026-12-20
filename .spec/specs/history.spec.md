# History

History stores project revisions and restores earlier designs. These contracts
cover checkpoint change detection, revision retention and reversible restoration
of root SCAD files and scene data.

```yaml spec-meta
id: clay.history
kind: workflow
status: active
summary: Changed project revisions, bounded retention and reversible root-file restoration.
surface:
  - lib/clay/history.ex
  - lib/clay/studio.ex
  - lib/clay/guide.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/templates.ex
  - lib/clay/plugins/place.ex
  - lib/clay/plugins/run.ex
  - lib/clay/storage/mirror.ex
  - lib/clay_web/live/scene_actions.ex
  - lib/clay_web/live/project/live/media.ex
  - lib/clay_web/live/project/live/editing.ex
  - lib/clay_web/live/history_components.ex
  - lib/clay_web/live/project_live.ex
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.restore_writer_ordering
```

```yaml spec-requirements
- id: clay.history.changed_checkpoints
  priority: must
  statement: >-
    A checkpoint must save the project's root SCAD files and scene.json when
    present, together with a revision number, label, source, timestamp and content
    hash. A person Take must save its Before state and one immediate user revision under
    the History writer lock, while ordinary agent copies remain grouped at turn end.
    Checkpointing the unchanged saved inputs must return unchanged and
    emit no history-changed broadcast. Renaming a saved root SCAD file must count
    as a change even when its contents stay identical.
- id: clay.history.retained_revision_numbers
  priority: must
  statement: >-
    History must default to retaining the newest 100 revisions, remove older revision folders
    and list the retained revisions newest first. Removing older revisions must
    not reset the next revision number. History.hold may inject a smaller keep
    window for a caller without changing retention_limit/0, which must remain 100.
- id: clay.history.restore_and_undo
  priority: must
  statement: >-
    Restoring a revision must replace root SCAD files and scene.json with their
    saved state, removing those root files or scene data absent from the target
    revision, and render the restored design. For nonempty current saved inputs,
    it must return their revision as before so that restoring before reverses the
    change. An empty current set returns before = nil and supplies no Undo target.
    If the current saved-input fingerprint matches the latest revision, restore
    must reuse that revision as before rather than create a duplicate. An unknown
    revision must return an error. An accepted restore must finish rendering under
    supervision if its caller exits, including a page reload after the restore
    record is broadcast. Existing callers must still receive the completed result.
    Admission must claim one project-wide restore before waiting for the History
    lock, detach it only after acquiring History, and retain that claim through
    rendering. Another restore must refuse while it runs, even when History
    contention would delay that request until the first restore finishes.
    The request must capture Main's input fingerprint and
    latest revision before waiting. Under the History and Scene writer locks,
    restore must recheck both before checkpointing and replacing any inputs.
    A stale request must refuse with a plain message and preserve the later edit,
    History and restore record. Both writer locks must release before rendering.
    Tune and MCP parameter edits through Studio.set_params must resolve their
    source and write holds, defaults and overrides in one History critical section.
    Holds-only calls must use the same discipline. A mixed call must keep every
    requested value across restore replacement. Supported source writers must
    serialize SCAD creation, replacement and cleanup with scene publication under
    History or Scene. Parameter edits, MCP code edits, template creation and
    new-part creation must release History before rendering.
    Guide edits must read and publish under History. Guide generation must run
    mechanics outside the writer locks, then publish under History and Scene
    only if Main's saved inputs still match its baseline. Reference normalization
    and rescaling must resolve their source under History and Scene, prepare
    meshes and analysis outside those locks, and publish files and metadata
    together only if Main and reference metadata still match. A changed baseline
    must produce a plain refusal. UI mesh import must normalize into a temporary
    location, then choose an available name and publish its mesh and scene object
    together under History then Scene. The Local upload job must use that atomic
    publication. Restores must remain able to finish during slow preparation.
    An edit arriving after restore validation must wait for input replacement,
    then apply to the restored source so its successful write survives.
- id: clay.history.async_sheet
  priority: must
  statement: >-
    Opening History must show its lazy Talk index and loading state in the browser before
    the server answers. Legacy History sheet URLs and events must open this same index. The LiveView must read revisions with assign_async,
    leaving the index open without an empty-list message until the read
    completes. A read failure must report failure rather than an empty history.
- id: clay.history.settle
  priority: must
  statement: >-
    History.settle must wait, up to its timeout, for the pictures still
    drawing into project folders in the background, then for queued replay
    cues to reach disk. The pictures include revision thumbnails and the
    views.png the project page draws after its own render. It must stop none
    of them. A caller deleting a project folder settles first, so no late
    picture or replay cue recreates part of the folder. Settle does not wait
    for renders, restores or agent turns under Clay.TaskSup or Clay.AgentSup.
- id: clay.history.never_follows_links
  priority: must
  statement: >-
    History must delete half-written and pruned revision folders without following a
    subfolder swapped for a symlink while the delete runs, so nothing outside the project is
    deleted. A revision thumbnail must be written beside thumb.png and renamed into place,
    after checking that no folder on the way to the revision is a symlink, so a symlink
    planted at thumb.png is replaced and nothing is written through it.
```

```yaml spec-scenarios
- id: clay.history.scenario.changed_and_unchanged
  covers:
    - clay.history.changed_checkpoints
  given:
    - A project has holder.scad containing cube(10), clip.scad containing sphere(3) and an empty scene.json.
  when:
    - The files are checkpointed, checkpointed again unchanged, then holder.scad is changed to cube(12) and checkpointed.
  then:
    - Revision 1 contains the saved root sources and scene, with its label, source, timestamp and hash.
    - The second checkpoint returns unchanged and emits no new history-changed broadcast.
    - The edit produces revision 2.
- id: clay.history.scenario.renamed_source
  covers:
    - clay.history.changed_checkpoints
  given:
    - Revision 1 contains a.scad with cube(1).
  when:
    - a.scad is renamed to b.scad without changing its contents and another checkpoint is taken.
  then:
    - Revision 2 records b.scad.
- id: clay.history.scenario.retained_window
  covers:
    - clay.history.retained_revision_numbers
  given:
    - A root SCAD file changes before each of 102 checkpoints.
  when:
    - The retained revisions and folders are read.
  then:
    - Exactly 100 revisions remain, listed from 102 down to 3.
    - Revision 2's folder is absent and revision 102's folder exists.
- id: clay.history.scenario.restore_then_undo
  covers:
    - clay.history.restore_and_undo
  given:
    - Revision 1 contains holder.scad with cube(10) and has an implicit scene.
    - The current design changes holder.scad to cube(20), adds clip.scad and saves scene.json.
  when:
    - Revision 1 is restored, then the returned before revision is restored.
  then:
    - The first restore saves the replaced design as revision 2 and returns before = 2.
    - The restored design has no clip.scad or scene.json, and its rendered bounding box is [10, 10, 10].
    - Restoring revision 2 brings back clip.scad and scene.json, with a rendered bounding box of [20, 20, 20].
- id: clay.history.scenario.saved_before_and_unknown_revision
  covers:
    - clay.history.restore_and_undo
  given:
    - Revisions 1 and 2 hold two sizes of holder.scad, and the current files still match revision 2.
  when:
    - Revision 1 is restored, then revision 5 is requested.
  then:
    - The restore returns before = 2 and keeps exactly two revisions.
    - The second request returns the no revision error for revision 5.
- id: clay.history.scenario.slow_sheet_read
  covers:
    - clay.history.async_sheet
  given:
    - A project's revision metadata read is blocked.
  when:
    - The person chooses History from the project menu.
  then:
    - The Talk index opens, its loading state remains, and no empty history appears.
    - Releasing the read replaces the skeleton with the saved revision.
- id: clay.history.scenario.reload_during_restore
  covers:
    - clay.history.restore_and_undo
  given:
    - Main has a saved revision and the current manifest shows a later design.
    - A render barrier holds restoration after its saved restore record is broadcast.
  when:
    - F3 Undo or plain History restore starts, its caller exits, and a new page mounts before the barrier releases.
  then:
    - Releasing the barrier finishes restoration without the original caller.
    - Source bytes, Assembly.manifest and the new page's viewer all show the saved Main.
    - A fresh mount uses that restored manifest; Undo retains the chosen agent, saved verdict and before_revision.
- id: clay.history.scenario.queued_restore_and_later_edit
  covers:
    - clay.history.restore_and_undo
  given:
    - A History hold or a Scene writer blocks a restore before input replacement.
  when:
    - A restore starts, its caller exits, and a later supported Main edit commits before the barrier releases.
  then:
    - The later source and rendered design survive, with no restore record or Before revision from the abandoned request.
    - With a surviving caller, changing Main's fingerprint or advancing History while returning to the same bytes gives a plain stale refusal.
- id: clay.history.scenario.concurrent_restore_refused
  covers:
    - clay.history.restore_and_undo
  given:
    - An admitted restore has replaced inputs and waits for rendering.
  when:
    - Another page or agent requests a restore, including after the first caller exits or while another writer holds History until the first restore finishes.
  then:
    - The second request refuses without changing inputs, History or the restore record.
    - The first finishes rendering and its before revision still reverses the change.
- id: clay.history.scenario.parameter_edit_during_checkpoint
  covers:
    - clay.history.restore_and_undo
  given:
    - Revision 1 has a width default of 10 mm, Main has width 29 mm, and no source.defines overrides exist.
    - A thumbnail supervisor barrier holds the real Before checkpoint after restore validation while History and Scene remain locked.
  when:
    - The restore caller exits and Studio.set_params requests width 37 mm before the checkpoint barrier releases.
  then:
    - The parameter edit waits for input replacement and then succeeds.
    - Main source and the rendered manifest show 37 mm, and the Before revision retains the replaced 29 mm design.
- id: clay.history.scenario.mcp_holds_during_checkpoint
  covers:
    - clay.history.restore_and_undo
  given:
    - Revision 1 has an empty holds list, width 10 mm, a depth override and a chisel fixture.
    - Main has width 29 mm and a thumbnail barrier holds the Before checkpoint with both writer locks held.
  when:
    - The restore caller exits and MCP requests holds alone or holds together with a width default and depth override.
  then:
    - Neither call writes or succeeds before the barrier releases.
    - The complete edit applies to the restored inputs, including the holds list and every requested default and override.
    - The Before revision keeps the replaced 29 mm source with its empty holds list.
- id: clay.history.scenario.guide_reference_import_during_checkpoint
  covers:
    - clay.history.restore_and_undo
  given:
    - Revision 1 has original guide text, a 10 mm reference and a bracket mesh.
    - Main has a 29 mm part and no bracket, and the real Before checkpoint holds both writer locks.
  when:
    - The restore caller exits, and a guide edit or regeneration, reference rescale or normalization, or a 37 mm bracket import starts before releasing the checkpoint.
  then:
    - No writer publishes into Main before replacement finishes.
    - Successful guide changes survive, reference STL geometry and metadata describe 37 mm, and imported geometry renders at 37 mm under an available name.
    - The restored bracket remains 10 mm, and the Before revision keeps the replaced design.
- id: clay.history.scenario.restore_during_mesh_preparation
  covers:
    - clay.history.restore_and_undo
  given:
    - Reference normalization or mesh import is preparing temporary output outside Main.
  when:
    - Restore runs before preparation finishes.
  then:
    - History and Scene remain available and restore finishes without waiting for preparation.
    - Reference publication refuses its stale baseline without replacing the restored bytes or metadata.
    - Import publishes the uploaded geometry against the current scene after preparation, and cleans its temporary output.
- id: clay.history.scenario.paginated_history_sheet
  covers:
    - clay.history.async_sheet
  given:
    - A project has more than twenty-five saved revisions.
  when:
    - The person opens the History sheet and then requests older versions.
  then:
    - History.list_page reads only the newest page of meta.json files first and renders a Show older versions control to load further revisions without resetting the visible list.

```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.history.changed_checkpoints
    - clay.history.retained_revision_numbers
    - clay.history.restore_and_undo
    - clay.history.async_sheet
    - clay.history.settle
    - clay.history.never_follows_links
```
