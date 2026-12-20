# Projects

Projects have stable database identities and local workspace folders. These contracts
cover existing lookup, import and metadata publication behavior.

```yaml spec-meta
id: clay.projects
kind: module
status: active
summary: Stable project identities, repeatable local import, complete metadata replacement and stored project cards.
surface:
  - lib/clay/projects.ex
  - lib/clay/projects/record.ex
  - lib/clay/projects/card.ex
  - lib/clay/project.ex
  - lib/clay_web/live/projects_live.ex
decisions:
  - clay.decision.bounded_live_work
```

```yaml spec-requirements
- id: clay.projects.stable_identity
  priority: must
  statement: >-
    A local owner's newly created project must resolve to the same project by its
    UUID and slug in that owner's scope. Projects created with the same title in
    different tenants must have distinct UUIDs and directories even when their
    slugs match. Scoped listing must return the tenant's own project, and scoped
    lookup must return not_found for another tenant's project.
- id: clay.projects.repeatable_import
  priority: must
  statement: >-
    Importing existing local workspace directories for the local owner must
    assign project UUIDs in that owner's tenant without changing workspace file
    bytes. Existing title and agent-session metadata must remain available after
    import. Repeating the import must preserve the directory-to-UUID mapping.
- id: clay.projects.reject_invalid_import
  priority: must
  statement: >-
    Workspace import must reject malformed project metadata and metadata paths
    that resolve through a symlink. A rejected import must leave no newly imported
    project rows and must preserve the existing metadata and source file bytes.
- id: clay.projects.complete_metadata_replacement
  priority: must
  statement: >-
    Updating a project's title must publish a complete replacement project.json.
    A reader opened before replacement must still read the previous complete
    bytes, while a new read and project lookup must see the new title. A successful
    replacement must leave no project.json temporary file behind.
- id: clay.projects.bounded_card_reads
  priority: must
  statement: >-
    The projects page must draw every card from facts stored on the project's
    row, so a load's dead render and connected mount make the same file calls
    with 3 projects as with 30, and at most 10. Clay must refresh a project's
    stored card when it saves the project's metadata, writes a finished render
    or fit check manifest, finishes a card picture, ends an agent turn,
    publishes a reference, applies a hosted mirror and opens the project page.
    A refresh from a draft or scratch folder must leave the parent's card
    unchanged, and an older read must not replace a newer one. A workspace
    folder added outside Clay must appear on the next load and drop out once
    removed, and a malformed project.json must leave a placeholder card rather
    than fail the page.
```

```yaml spec-scenarios
- id: clay.projects.scenario.b2_metadata_and_streams
  given: ["An agent and viewing tabs cache project metadata."]
  when: ["Projects.update saves a complete replacement."]
  then: ["The metadata topic invalidates caches after saving; project identity remains unchanged."]
  covers: [clay.projects.stable_identity]
- id: clay.projects.scenario.local_slug_and_uuid
  covers:
    - clay.projects.stable_identity
  given:
    - The local owner creates Pill bottle case, whose slug contains sixteen bytes.
    - A different tenant also has a scope.
  when:
    - The owner looks up the project by slug and UUID, and the other tenant looks up its slug.
  then:
    - Both owner lookups return the created project.
    - The other tenant receives not_found.
- id: clay.projects.scenario.same_title_in_two_tenants
  covers:
    - clay.projects.stable_identity
  given:
    - Two tenants each create a project titled Same name.
  when:
    - Their identities, directories and scoped listings are read.
  then:
    - The slugs match, while UUIDs and directories differ.
    - The first tenant's listing contains its own project, and the second cannot look up the first tenant's UUID.
- id: clay.projects.scenario.repeated_workspace_import
  covers:
    - clay.projects.repeatable_import
  given:
    - The workspace contains handmade and existing_clay directories with part.scad files.
    - existing_clay records the title My design and a Codex session named thread.
  when:
    - The local owner imports the workspace twice.
  then:
    - Both projects belong to the owner's tenant and have valid UUIDs.
    - The existing title and session remain readable.
    - The second import preserves both project UUIDs and all workspace file bytes.
- id: clay.projects.scenario.unsafe_or_malformed_import
  covers:
    - clay.projects.reject_invalid_import
  given:
    - One workspace has a safe source file and a project.json symlink to it.
    - Another workspace has a project.json containing malformed JSON.
  when:
    - Each workspace is imported for the local owner.
  then:
    - Both imports raise before adding project records.
    - The safe source file and malformed metadata keep their original bytes.
- id: clay.projects.scenario.open_metadata_reader
  covers:
    - clay.projects.complete_metadata_replacement
  given:
    - A project titled Before the update and a reader opened on its project.json.
  when:
    - Projects.update changes the title to After the update.
  then:
    - The open reader returns the original metadata bytes.
    - Newly opened metadata and project lookup contain After the update.
    - No temporary project.json file remains.
- id: clay.projects.scenario.page_load_file_calls
  covers:
    - clay.projects.bounded_card_reads
  given:
    - The local owner has 3 projects whose card pictures are newer than their files.
  when:
    - The projects page loads, then loads again after 27 more such projects are created.
  then:
    - Both loads make the same number of file calls from the dead render and the connected mount, at most 10.
- id: clay.projects.scenario.card_follows_clay_writes
  covers:
    - clay.projects.bounded_card_reads
  given:
    - A project created through Clay, so its row holds a card.
  when:
    - Its title changes, Assembly renders it, a fit check manifest records a collision, or the thumbnail server draws its picture.
  then:
    - Its card shows the new title, the manifest's part and object counts, the collision badge, and the drawn picture.
    - The newest card by touched time leads the page as the Continue card.
- id: clay.projects.scenario.card_refresh_guards
  covers:
    - clay.projects.bounded_card_reads
  given:
    - A project whose row holds a card.
  when:
    - A draft folder or a scratch copy refreshes, or an older read commits after a newer one.
  then:
    - The parent's card keeps what the newer read stored.
- id: clay.projects.scenario.workspace_folder_comes_and_goes
  covers:
    - clay.projects.bounded_card_reads
  given:
    - A folder with a part.scad is added to the workspace outside Clay.
  when:
    - The projects page loads, its card is read off the mount, and later the folder is removed.
  then:
    - The project appears with its folder's name, then its read card, and drops out once the folder is gone.
    - A malformed project.json leaves the placeholder card and the page still loads.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.projects.stable_identity
    - clay.projects.repeatable_import
    - clay.projects.reject_invalid_import
    - clay.projects.complete_metadata_replacement
    - clay.projects.bounded_card_reads
```

## B2 implementation note

After a successful metadata save, `Projects.update/2` sends an invalidation
on the project metadata topic. B2 registers cache behavior under
`clay.agent_runtime.cached_project` and
`clay.studio_feedback.hot_path_reads`. The notification follows the complete
file replacement; it neither carries private metadata nor changes lookup
and ownership rules.
