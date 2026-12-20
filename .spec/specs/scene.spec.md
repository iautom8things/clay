# Scene

A scene records the project's objects and their spatial relationships. These
contracts cover validation, the implicit scene and computed world transforms.

```yaml spec-meta
id: clay.scene
kind: module
status: active
summary: Validated object scenes, implicit Main and hierarchical world transforms.
surface:
  - lib/clay/scene.ex
  - lib/clay/scene/object.ex
  - lib/clay/scene/math.ex
```

```yaml spec-requirements
- id: clay.scene.validation_errors
  priority: must
  statement: >-
    Scene validation must return an error containing all detected invalid object
    IDs, duplicate IDs, unsupported roles, missing parents, anchors without a
    parent and source paths outside the project. It must reject self-parenting
    and cycles in the parent chain.
- id: clay.scene.implicit_main
  priority: must
  statement: >-
    Without scene.json, a project with a main SCAD file must load that file as
    the implicit main part. An available reference mesh must appear as an implicit
    reference object. Adding an object must persist Main and the added object,
    while an unmodified reference with no dependent object remains implicit and
    absent from saved scene.json.
- id: clay.scene.world_transform_chain
  priority: must
  statement: >-
    An object's world matrix must apply its own transform in its parent's anchor
    frame and then apply the parent's world matrix, including every ancestor.
    An anchor absent from the supplied parent-anchor map must contribute the
    identity transform and appear in the missing-anchor report.
- id: clay.scene.motion_frames
  priority: must
  statement: >-
    Motion must interpolate from the seated pose through n keyframes at t = i/n
    in the object's own frame, including translation and rotation. Omitting t
    must use the seated pose, and t above one must use the final keyframe.
    A child's world frames must include its parent's motion while preserving
    the child's local offset.
```

```yaml spec-scenarios
- id: clay.scene.scenario.invalid_objects
  covers:
    - clay.scene.validation_errors
  given:
    - A scene contains duplicate a IDs, a Bad-Id ID, a gadget role, a ghost parent, an anchor without a parent and a source outside the project.
  when:
    - Scene.validate checks the scene.
  then:
    - One error result names each of those problems.
- id: clay.scene.scenario.parent_cycles
  covers:
    - clay.scene.validation_errors
  given:
    - One scene has a, b and c in a parent cycle, and another makes a its own parent.
  when:
    - Scene.validate checks each scene.
  then:
    - Both validations return an error for the looping parent chain.
- id: clay.scene.scenario.first_persisted_object
  covers:
    - clay.scene.implicit_main
  given:
    - A project has holder.scad and a reference mesh, with no scene.json.
  when:
    - The scene loads, then a tape fixture parented to main is added.
  then:
    - The initial scene contains implicit main and reference objects with the corresponding source paths.
    - Saved scene.json contains main and tape, without an implicit marker on main or an unmodified reference entry.
    - Reloading still exposes the reference as implicit.
- id: clay.scene.scenario.anchor_and_ancestors
  covers:
    - clay.scene.world_transform_chain
  given:
    - A holder translates to x = 100 and turns 90 degrees about Z.
    - Its pocket anchor translates 2.4 mm along Z, and tape translates by [1, 2, 3] in that anchor.
  when:
    - World matrices are computed with and without the pocket anchor.
  then:
    - With the anchor, tape's world origin is [98, 1, 5.4].
    - Without it, the origin is [98, 1, 3] and the missing-anchor report names tape, holder and pocket.
- id: clay.scene.scenario.multiple_ancestors
  covers:
    - clay.scene.world_transform_chain
  given:
    - A wall translates 500 mm along Y and turns 180 degrees about Z.
    - Its rail translates 1000 mm along Z, and the rail's lip anchor translates 10 mm along Y and turns 90 degrees about Z.
    - A holder translates 50 mm along X in that lip frame.
  when:
    - The holder's world matrix is computed.
  then:
    - Its world origin is [0, 440, 1000].
- id: clay.scene.scenario.interpolated_motion
  covers:
    - clay.scene.motion_frames
  given:
    - A ruler turns 90 degrees about Z and has motion keyframes at [-60, 0, 0] and [-60, 0, 40], with a further 90-degree turn in the second keyframe.
  when:
    - Its world matrix is computed at t = 0, 0.25, 0.5, 0.75, 1 and 1.7.
  then:
    - Origins progress through [0, 0, 0], [0, -30, 0], [0, -60, 0], [0, -60, 20] and [0, -60, 40].
    - At t = 0.75 the world rotation is 135 degrees about Z.
    - Omitting t matches t = 0, and t = 1.7 matches t = 1.
- id: clay.scene.scenario.moving_parent
  covers:
    - clay.scene.motion_frames
  given:
    - A drawer moves 100 mm along negative Y, with a child tray offset 5 mm along Z.
  when:
    - Five world frames are computed for the tray across four motion intervals.
  then:
    - Their Y positions are 0, -25, -50, -75 and -100 mm, and every Z position is 5 mm.
- id: clay.scene.scenario.checked_world_poses
  given: [Fit and mechanics capture an object's sampled world frames and seated copy matrices.]
  when: [The current scene pose changes without changing mesh bytes.]
  then: [Replay input validation refuses the old poses.]
  covers: [clay.scene.world_transform_chain, clay.scene.motion_frames]

```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.scene.validation_errors
    - clay.scene.implicit_main
    - clay.scene.world_transform_chain
    - clay.scene.motion_frames
```


## Checked scene poses

G2's production check tests save scenes, update object transforms and compare
`Scene.world_matrix/4` and `Scene.instance_matrices/4` with the frames/copies
captured by fit and mechanics. The replay validator rejects a changed current
scene pose even when the STL bytes match. These checks extend the observations
of `clay.scene.world_transform_chain` and `clay.scene.motion_frames`; they change
neither scene validation nor motion interpolation.
