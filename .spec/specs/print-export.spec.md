# Print checks and export packages

This subject records Local printability checks, export reports, package identity and checked
downloads. It does not establish print quality or physical connector qualification.

```yaml spec-meta
id: clay.print_export
kind: workflow
status: active
summary: Local print checks follow render versions and exports retain verifiable package identity.
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.print_usage_polish
  - clay.decision.print_delivery
  - clay.decision.print_any_feed
  - clay.decision.shared_print_jobs
  - clay.decision.printability_belongs_to_render
surface:
  - lib/clay/export/print_job.ex
  - lib/clay/assembly.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/workpad/drafts/copy.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay_web/live/scene_components.ex
  - lib/clay/workpad.ex
  - lib/clay/export.ex
  - lib/clay/export/spec.ex
  - lib/clay/mcp/tools/export.ex
  - lib/clay_web/controllers/file_controller.ex
  - lib/clay_web/live/export_components.ex
  - lib/clay_web/live/print_components.ex
  - lib/clay_web/live/project_live.ex
```

```yaml spec-requirements
- id: clay.print_export.printability_results
  priority: must
  statement: >-
    A successful printability check through the UI or the agent's tool must save its report with the part's render key.
    ProjectLive must read matching reports on mount, after a render and when a check finishes. Reloading must retain
    the result, an unchanged render must keep it, and a different render key or unreadable metadata must show no saved
    result. Saved image paths must survive a project folder move. Copying and adopting the checked draft's exact render
    must retain its report and a separate image in the destination, also after the source draft is discarded. A part with
    carved or added volumes must retain its final report only after the complete destination STL matches the checked
    source STL, for both new and cached destinations. Matching only the body is insufficient. A rotated check must save
    its Euler rotation with the render identity and notify the page through the ordinary check path. The inspector and
    chat badge must identify the checked pose rather than claim the original pose prints as it is. Reloading and exact
    adoption must retain that pose; an ordinary check must replace it with the original pose.
- id: clay.print_export.plain_without_slicer
  priority: must
  statement: >-
    With the Bambu CLI unset, Export.run must produce a plain 3MF and each
    exported part's STL. The report must mark sliced false, leave Bambu version,
    process and print-time estimates unavailable, and include a plain_3mf issue.
    For a part that needs support, tool and Print text must tell the person to
    enable supports in their slicer instead of claiming supports were enabled.
    The 3MF must identify Clay and omit BambuStudio metadata.
- id: clay.print_export.package_identity
  priority: must
  statement: >-
    Two successful full exports must have different export IDs and retain
    separate package bytes. Each manifest must name its package and list every
    other package file with its actual SHA256 and byte size. latest.json must
    name the last full export of every part and pin its manifest hash. A
    completed full export whose inputs changed before publish must still publish
    marked stale rather than being discarded. A full
    export of some parts (objects) must never become latest, and a latest
    pointer left on one must read stale. Export.again on an intact full package
    must create a successor naming that predecessor and exporting every part.
    A changed package file must fail package_file verification, and a changed
    report must make get and again refuse without substituting an older export. An explicit package without saved extras must name the omitted features in its immutable report, retain its predecessor and original source hash, and leave the source unchanged.
- id: clay.print_export.verified_download
  priority: must
  statement: >-
    An authenticated Local download of a listed export-package file must return
    the checked bytes with private immutable caching. An unknown package or
    unlisted file must return 404. In owner mode (non-hosted), a listed export
    file modified on disk must still serve its current bytes with private
    no-store caching instead of returning HTTP 409, and /files/:slug/stls.zip
    must serve a ZIP of all rendered STLs for the owner (returning 404 to
    strangers or in hosted mode). Hosted mode preserves integrity refusal.
    Encoded separators and parent segments must not bypass containment, and
    temporary export directories must not be served as completed packages.
    ExportComponents must keep Download and Open in Bambu Studio visible and
    enabled whenever any 3MF exists, with advisory banners for stale, slicing,
    or skipped-extras warnings plus a Quick download section.
- id: clay.print_export.layout_before_export
  priority: must
  statement: >-
    While plates are being laid out, the Print panel must show the layout's
    actual stage as its row subtitle and Print files come next below the plates.
    While layout is pending it must hide No print files yet and Make print files.
    The export component must refuse export_again while a layout job is running,
    including a request sent without a visible button, so it starts no duplicate
    export job. A cold operational layout failure must continue through the shared
    export job into scoped recovery. After that job finishes, controls must show
    its recovery or package plates without claiming layout is still running.
- id: clay.print_export.volume_zones
  priority: must
  statement: >-
    Print-stronger (`settings`), support enforcer (`supports`) and support
    blocker (`no_supports`) volumes must export in the part's Bambu 3MF as
    `modifier_part`, `support_enforcer` and `support_blocker` sub-parts
    attached to their parent part, ordered after normal parts and colour
    modifiers with modifiers largest first and ties broken by ID. A support
    enforcer must enable support on the object (`tree(manual)` unless auto
    supports already apply, overriding print_extras' `enable_support=0` with a
    `supports_forced` info issue) and pad the part for plate packing. Opening a
    single part with a zone in Bambu Studio must export a 3MF rather than a
    bare STL, and a plain 3MF export without Bambu CLI must omit zones with a
    `zones_skipped` warning. Zone volumes must never modify their part's STL or
    render key.
```

```yaml spec-scenarios
- id: clay.print_export.scenario.h4_preservation
  given: ["A rendered draft part has a printability report."]
  when: ["The person Takes it through the normal copy engine."]
  then: ["Render adoption preserves the report and exact mesh association; the landing notice does not change export package scope."]
  covers: [clay.print_export.printability_results]
- id: clay.print_export.scenario.c4_delivery
  given: ["Layout is pending or a scoped package has completed."]
  when: ["The operator presses Download when ready or retries an operational failure."]
  then: ["Layout exposes its real stage without a duplicate export; completion and STL recovery stay bound to the exact job ID."]
  covers: [clay.print_export.layout_before_export, clay.print_export.package_identity]

- id: clay.print_export.scenario.c3_source
  given: ["An explicit draft package and a Main full package exist."]
  when: ["The draft expires or its retained package is opened after a parent folder move."]
  then: ["The retained draft package stays readable with its own ID and checked bytes. A new request for its expired source refuses without using latest-full."]
  covers: [clay.print_export.package_identity]

- id: clay.print_export.scenario.shared_print_jobs
  given: ["A full print job and an operationally failed print job have distinct export IDs."]
  when: ["The failed setup retains verified STL recovery and the owner reads both reports."]
  then: ["The original full package and latest-full pointer stay unchanged; recovery has no successful 3MF and tampering refuses."]
  covers: [clay.print_export.package_identity]
- id: clay.print_export.scenario.printability_reload
  given:
    - "A disposable rendered box is selected in Objects and has no saved printability report."
  when:
    - "The agent's printability tool checks the box, the page remounts, an unchanged render runs, then the box's geometry changes and renders again."
  then:
    - "The live page and remounted page show the saved result. The unchanged render keeps it and the changed render clears it."
    - "An unreadable report is ignored. A folder move keeps the report image readable."
  covers:
    - clay.print_export.printability_results
- id: clay.print_export.scenario.adopted_check
  given:
    - "A draft's rendered part, including a part with a carved volume, has a successful printability report."
  when:
    - "The part is copied into a new or cached Main destination, its render is adopted and the draft is discarded."
  then:
    - "Main still has the saved report and a readable report image in its own folder."
    - "A changed carve with the same body refuses the staged report and invalidates the earlier check."
    - "An earlier body check cannot consume the final report image or return when a carve is removed. An adopted rotated check keeps its pose."
  covers:
    - clay.print_export.printability_results
- id: clay.print_export.scenario.rotated_check
  given:
    - "A rendered box is selected in Objects and has no saved check."
  when:
    - "The public agent tool checks it with rotate [90, 0, 0], the page remounts and an unchanged render runs."
  then:
    - "The live and remounted inspector show a result for X 90 degrees, Y 0 degrees, Z 0 degrees. The chat badge says Prints in checked pose."
    - "The report records the current render key and rotation and never claims the original pose prints as it is."
    - "A later ordinary check replaces the rotated check and identifies the original pose."
  covers:
    - clay.print_export.printability_results
- id: clay.print_export.scenario.no_slicer
  given:
    - "The Bambu CLI is unset and a disposable scene contains two rotated printable parts requiring support."
  when:
    - "Export.run exports the scene for the A1 mini."
  then:
    - "The export owns a plain 3MF and readable part STLs, while sliced is false and time and process data remain unavailable."
    - "The tool and Print view tell the person to enable supports in their slicer."
    - "The archive's model metadata names Clay rather than BambuStudio."
  covers:
    - clay.print_export.plain_without_slicer
- id: clay.print_export.scenario.successor_and_corruption
  given:
    - "Full exports A and B exist with different IDs and A's original package bytes have been recorded."
  when:
    - "Export.again creates C from A, then C's report is changed on disk."
  then:
    - "A retains its original bytes and C names A as its predecessor."
    - "Reading or repeating C refuses the changed package instead of choosing A or B."
  covers:
    - clay.print_export.package_identity
- id: clay.print_export.scenario.scoped_full
  given:
    - "Full export A of every part exists, then full export L of the lid only."
  when:
    - "Export.again follows L, then latest.json is pointed back at L, as Clay before 2026-12-18 could leave it."
  then:
    - "L keeps its own checked bytes and latest names A until L's successor, which exports every part and becomes latest."
    - "With latest naming L, Export.last reads it stale."
  covers:
    - clay.print_export.package_identity
- id: clay.print_export.scenario.changed_download
  given:
    - "The authenticated project owner downloaded a listed package file successfully."
  when:
    - "The file changes and the owner requests it again, including through an encoded separator or parent-segment spelling."
  then:
    - "The route returns 409 and no-store caching instead of sending the changed bytes."
    - "Unknown or unlisted files and temporary package files return 404."
  covers:
    - clay.print_export.verified_download
- id: clay.print_export.scenario.layout_pending
  covers:
    - clay.print_export.layout_before_export
  given:
    - Print has a running plates job at the Rendering base stage and no layout.
  when:
    - The panel renders and receives an export_again request.
  then:
    - The layout subtitle names Rendering base and Print files come next appears.
    - No export empty state or Make print files control appears.
    - The plates job remains and no export job starts.
- id: clay.print_export.scenario.exact_overlay_inputs
  given: [A real rotated printability check has saved its report.]
  when: [The report reloads and an overlay requests its measured inputs.]
  then:
    - The saved mask reference resolves in the owning project alongside its report image.
    - Taking a checked draft stages and verifies the mask bytes against their hash and the exact checked STL, then rebases the reference to Main so it survives draft discard.
    - Missing or corrupt mask bytes leave the optional mask unknown while preserving the report and image.
    - Matching hashes and print transforms validate while changed bytes or orientations refuse the overlay.
  covers: [clay.print_export.printability_results]
- id: clay.print_export.scenario.stat_cached_input_hash
  given: ["A project with rendered STL parts checks export staleness repeatedly."]
  when: ["Export.compute_input_hash hashes files whose mtime and size have not changed."]
  then: ["Unchanged files reuse their stat-keyed SHA-256 digest without re-reading multi-megabyte STLs, and any modified file recomputes its hash immediately."]
  covers: [clay.print_export.package_identity]

- id: clay.print_export.scenario.volume_zones
  given: ["A printed part carries anchor-pinned settings, supports, and no_supports zone volumes."]
  when: ["Export.Spec builds the part spec, Studio resolves path_for_slicer, and export3mf writes a Bambu or plain 3MF."]
  then:
    - "Spec.part emits part-frame matrices and Bambu-formatted settings strings for every zone."
    - "Studio.path_for_slicer returns a 3MF export even for a single printed part."
    - "Bambu 3MF attaches modifier_part, support_blocker and support_enforcer sub-parts after the body, and plain 3MF emits zones_skipped without component volumes."
  covers: [clay.print_export.volume_zones]

```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.print_export.printability_results
    - clay.print_export.plain_without_slicer
    - clay.print_export.package_identity
    - clay.print_export.verified_download
    - clay.print_export.layout_before_export
    - clay.print_export.volume_zones
```

C3 adds parent-owned draft packages under .clay/out/drafts/ with the same manifest verification used by full and replacement packages. An explicit source retry and open retain that source identity. Main layout still precedes Main export; a draft prints from a copied snapshot through the shared export job and leaves Main layout unchanged.

An explicit without_extras export writes a distinct immutable package with omitted_extras naming the omitted features. Its job plan includes that choice, its source remains unchanged, and its byte hashes and source scope follow normal verification. A normal retry includes the saved extras again. Operational hook failures retain the precise agent message and verified original-orientation STL recovery.


## Measured overlay inputs

`Assembly.printability/2,3` preserves the report's render identity, rotation,
seam advice and update broadcast while adding an optional mask reference.
The mask binds original STL facet indices, normals and angles to the exact
source hash and print transform. `printability_results/1` resolves its saved
relative path alongside the image path, including after a project folder move.
Overlay validation refuses changed bytes or another orientation. Existing
report/image adoption and export package requirements remain unchanged.
The new measured-input contract is `clay.studio_sheets.facet_mask`.
