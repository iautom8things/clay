# Connector printing and compatible replacement

Print both hosts with one installed connector copy and one identical spare.
Replacement prints exactly one saved connector for the unchanged host pair.

## Intent

The scene contains one installed connector. Print copies are distinct build items.
Completed packages and reports remain immutable and bound to their own scope.

```yaml spec-meta
id: clay.connector_printing
kind: integration
status: draft
summary: Immutable scoped packages preserve the installed-plus-spare and stored replacement contracts.
surface:
  - lib/clay/export/print_job.ex
  - lib/clay/export.ex
  - lib/clay/export/spec.ex
  - lib/clay/export/bom.ex
  - lib/clay/export/maker_world.ex
  - lib/clay/cut_connections.ex
  - lib/clay/plates.ex
  - lib/clay/mcp/tools/export.ex
  - lib/clay_web/controllers/file_controller.ex
  - lib/clay_web/live/print_components.ex
  - lib/clay_web/live/export_components.ex
  - py/src/clay_py/export3mf.py
decisions:
  - clay.decision.print_usage_polish
  - clay.decision.print_delivery
  - clay.decision.print_any_feed
  - clay.decision.shared_print_jobs
  - clay.decision.finite_connector_qualification
  - clay.decision.local_connector_transactions_and_exports
```

```yaml spec-requirements
- id: clay.connector_printing.four_build_items
  priority: must
  statement: >-
    Default full export of one connection must contain four independently
    arrangeable printable build items: both model hosts, one connector for use
    and one identical spare, while the scene has one installed connector and
    two latch relations. Expansion must preserve source_object_id, copy index,
    use/spare identity, material and qualified rotation. Mesh resources may be
    shared; build items must remain distinct. Bed arrangement may translate
    copies but must not silently change tested rotation. Setup/rotation changes
    must invalidate qualification and explain that state before claiming a
    tested result. No arbitrary quantity editor is required.
- id: clay.connector_printing.immutable_export
  priority: must
  statement: >-
    Every completed export must own immutable export/<export_id>/ files for its
    3MF, oriented STLs, report, BOM, pictures and hashes, atomically published
    from a unique temporary directory. Identity must include selected object
    hashes, full/replacement scope, copy policy, setup/process/orientations and
    arrangement. Reports, open and authenticated download must verify owned paths
    and hashes. Latest-full must name only the last full export of every part:
    replacement packages and full exports of some parts never become it.
    Referenced packages must survive latest-full changes and preview
    pruning through history/connection retention. Missing/corrupt artifacts must
    produce scoped retry/refusal without substituting full export.
- id: clay.connector_printing.stored_replacement
  priority: must
  statement: >-
    CutConnections.reprint(project, connector_id) must verify project ownership,
    both current host hashes, pair fingerprint and stored connector hash, then
    export exactly one stored compatible connector with spare expansion suppressed.
    Local LiveView and the named reprint_connector MCP tool must call that common
    entry. Reprint must not run a plugin, regenerate library geometry, recut,
    alter hosts/scene or accept an arbitrary quantity map. Full-export omission of extras must not bypass stored replacement admission or its refusal of connector extras. Repeated requests must
    create independent immutable jobs/reports. Missing bytes or changed pairing
    must refuse compatibility; an owned historical download may remain available
    with an explicit stale label.
- id: clay.connector_printing.explicit_scope
  priority: must
  statement: >-
    Project mode, export request/result, Print state, MCP announcement and every
    report/open/download action must retain exact export_id and full/replacement
    scope. A scoped view must reload its ID, never latest-full. Export again,
    setup change and Arrange must create successors in the same one-copy
    replacement scope; full Print must be an explicit transition. Concurrent
    or later full export must not change a replacement's visible report, files,
    quantity or download/open target. Missing/stale scoped state must retain
    scoped recovery and must not fall back to full-project generation.
- id: clay.connector_printing.stored_guide
  priority: must
  statement: >-
    The assembly/repair guide must read stored resolved IDs, exact geometry,
    first-seat/closing witness, complete tool/release/fragment sequence, tested
    recipe and evidence. It must distinguish one installed connector from its
    one printed spare, explain unchanged-socket inspection and removal of every
    remnant before stored-spare insertion, and preserve the pair/profile/export
    identity used by replacement. It must not claim compatible repair when
    pairing changed or bytes/evidence are missing. Its manufacturing instructions
    and print orientations must agree with the exact package and released row.
```

```yaml spec-scenarios
- id: clay.connector_printing.scenario.c4_delivery
  given: ["Print contains advice and an immutable scoped package."]
  when: ["The person arms delivery, inspects Parts or retries after failure."]
  then: ["One primary action retains the package identity and the other print destinations remain reachable."]
  covers: [clay.connector_printing.explicit_scope]

- id: clay.connector_printing.scenario.c3_source
  given: ["Full, replacement and explicit draft packages coexist."]
  when: ["A package is opened or repeated through the shared export functions."]
  then: ["Each action keeps its original source and scope. A draft successor never replaces or becomes a connector replacement."]
  covers: [clay.connector_printing.explicit_scope]

- id: clay.connector_printing.scenario.shared_print_jobs
  given: ["A replacement and a full export use the common package writer while job cancellation is active."]
  when: ["The jobs finish, a scoped report reloads and a referenced file is removed or changed."]
  then: ["Each scope keeps its own immutable ID and copy policy. Recovery and refusal never substitute latest-full."]
  covers: [clay.connector_printing.immutable_export]
- id: clay.connector_printing.scenario.actual_archive_copies
  given:
    - One accepted connection with two hosts, one installed connector and print.spares=1.
  when:
    - The real exporter writes a full 3MF and its ZIP resources, build references, transforms and materials are inspected.
  then:
    - The archive contains four independent printable build items and two connector copies with identical geometry and use/spare identities.
    - Scene reload still contains one installed connector and two latch relations; no spare adds mechanical mass.
    - Bed translation preserves admitted rotations and a deliberate rotation change invalidates tested status.
  covers:
    - clay.connector_printing.four_build_items
- id: clay.connector_printing.scenario.immutable_packages_and_corruption
  given:
    - Replacement export A and full export B built into distinct immutable directories with referenced hashes.
  when:
    - B finishes, previews prune, history restores A, and an A file is then removed or altered.
  then:
    - A's original path/bytes remain independent of B until the deliberate removal/tamper.
    - Open/download verifies project ownership and A's exact hash, then refuses or retries A's scope after corruption.
    - No latest-full package substitutes for missing A.
  covers:
    - clay.connector_printing.immutable_export
- id: clay.connector_printing.scenario.one_stored_replacement
  given:
    - An unchanged host pair with saved connector bytes and a live library whose generator has since changed.
  when:
    - Local UI and real reprint_connector calls request replacement, then repeat after a host hash or pair fingerprint changes.
  then:
    - Each valid request creates a distinct immutable one-build-item package from the stored connector hash, with zero spare expansion and unchanged scene/host hashes.
    - No plugin or generator runs; changed pairing or missing stored bytes refuses a compatibility claim.
  covers:
    - clay.connector_printing.stored_replacement
- id: clay.connector_printing.scenario.scoped_successors_and_concurrency
  given:
    - Replacement report A is open while unrelated full export B runs.
  when:
    - The operator uses Export again, changes setup, arranges, downloads and opens the replacement as B completes, then deliberately reopens A.
  then:
    - Every successor remains a one-copy replacement and actions select the exact scoped ID and stored package.
    - A and B remain independent under concurrent completion; B cannot replace the visible report or action target.
    - The actual open_report path/hash logic runs while only the external Studio launcher is intercepted.
  covers:
    - clay.connector_printing.explicit_scope
- id: clay.connector_printing.scenario.guide_and_repair_identity
  given:
    - A stored H-key connection with a qualified recipe, exact assembly witness and one printed spare.
  when:
    - The operator opens its guide from either host, repairs the connector and requests the saved replacement.
  then:
    - The guide names actual hosts/key, the hosts-first then key-insertion witness and complete key-first/fragment repair method.
    - It identifies the spare count separately, requires all remnants removed and sockets inspected, and uses the same recipe/orientation/package evidence as export.
    - A changed pair or missing record yields a scoped incompatible/missing state.
  covers:
    - clay.connector_printing.stored_guide
```

The verification entry declares future production-caller anchors. Archive
inspection and scoped open/download tests must exercise actual saved paths and
bytes. Passing report JSON alone cannot establish these requirements.

Acknowledgment, 22 October 2026: every export is now its own package,
`export/<export id>/`, written in a temporary folder and renamed into place once
`manifest.json` (every file's SHA256 and size, the report's included) is written
last. `export/latest.json` names the latest full export of every part (docs/ASSEMBLY.md 4.4);
a full export of some parts never moves it. A full
export prints each part's `print.spares` copies as build items of their own, so one
Snap connection prints four. `Clay.CutConnections.check/3` and `reprint/3`, which the
`reprint_connector` tool calls, print one stored connector from the bytes its cut
saved. Report reads, open (through a working copy) and download check a package
against its manifest and refuse in its own scope, and `Clay.Export.again/3` keeps a
successor in its scope. The guide still reads plate pictures from disk. Tests tagged `four_build_items`, `immutable_export`, `stored_replacement`
and `explicit_scope` drive the real exporter, the tool, the download route and Bambu
Studio's launcher, the one stand-in. Still open: the UI's scoped Print view, its
successors and reprint button, drawing a spare in Print mode, the guide's repair
identity (`stored_guide`, which will read `check/3` and the report's `connection`),
the packer's turn lock once an orientation is admitted, pruning packages against
history and chat references, holding the expected manifest hash outside the project,
and every physical print and repair.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.connector_printing.four_build_items
    - clay.connector_printing.immutable_export
    - clay.connector_printing.stored_replacement
    - clay.connector_printing.explicit_scope
    - clay.connector_printing.stored_guide
```

C3 adds an explicit draft source alongside full and replacement exports. Replacement admission, stored connector bytes, spare counts and physical qualification stay unchanged. Draft source successors and checked opens use their own retained package and never the latest full package.

Full and draft print packages may explicitly omit failed extras for one export. Stored replacements still refuse extras at admission and print only their saved connector bytes. Omission neither changes spare counts nor qualifies physical retention.
