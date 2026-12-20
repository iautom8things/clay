# Studio shell loading

B1 registers conversation and History loading. B3 registers the Signal palette.
B4 registers layout, destinations, hosted and phone behavior here. H2 and J1 own their remaining compatibility and operator checks.
The subject stays draft pending the required browser and Local checks.

```yaml spec-meta
id: clay.studio_shell
kind: workflow
status: draft
summary: Turn-aligned conversation pages, lazy History and the Signal theme palette.
surface:
  - lib/clay_web/live/project
  - assets/js/studio
  - assets/css/shell.css
  - lib/clay/chat.ex
  - lib/clay/mcp/parity.ex
  - lib/clay/multi_part.ex
  - lib/clay_web/live/project/live/conversation.ex
  - lib/clay_web/live/project/stage.ex
  - assets/js/studio_loader.js
  - assets/js/app.js
  - assets/js/viewer/helpers.js
  - assets/js/viewer/multi_part.js
  - assets/js/viewer/objects.js
  - assets/js/viewer/viewer.js
  - assets/js/viewer/ui.js
  - assets/js/viewer/bed_volume.js
  - assets/js/viewer/view_cube.js
  - assets/js/viewer/dimensions.js
  - assets/js/viewer/texture.js
  - assets/js/viewer/coloring.js
  - assets/css/tokens.css
  - assets/css/theme.css
  - assets/css/ui.css
  - lib/clay/scene/object.ex
  - lib/clay_web/components/layouts.ex
  - lib/clay_web/components/ui/glyph.ex
  - lib/clay_web/components/ui/toast.ex
  - lib/clay_web/components/layouts/root.html.heex
  - lib/clay_web/components/ui/chip.ex
  - priv/static/manifest.webmanifest
decisions:
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.print_delivery
  - clay.decision.print_any_feed
  - clay.decision.floating_chat_shell
  - clay.decision.hosted_checkpoint_stage
  - clay.decision.signal_palette
```

```yaml spec-requirements
- id: clay.studio_shell.palette
  priority: must
  statement: "Signal must use studio ink, tide blue for the person, violet for the agent and cyan only for live state, with one light and one resolved dark token block and System/Light/Dark choice (with full untruncated mobile segmented width on /design). The shell must paint the resolved colors from the first frame without fading from the other theme. Default-role changes must preserve explicit saved paint and real filament colors. Body text must reach 4.5:1 contrast on worst-case glass and meaningful outlines 3:1. Narrow mobile headers keep the project title readable by moving Undo/Redo into the More menu."
- id: clay.studio_shell.conversation_window
  priority: must
  statement: >-
    A connected project must initially load about forty conversation entries,
    expanding back to the initiating user message rather than cutting a turn.
    Older-page loading must preserve entry order, stable turn identity and every
    retained older entry without resetting the newest stream or its live state.
    Paging must remain a user-only display action in the MCP parity registry.
- id: clay.studio_shell.lazy_history
  priority: must
  statement: >-
    The initial conversation must read only the current revision and its Undo
    predecessor. The complete History index must load on request. Existing
    History URLs must still open real retained revisions and explicit Restore.
- id: clay.studio_shell.busy_agent
  priority: must
  statement: >-
    The project page must open, in its dead render and its connected mount,
    from the status and activity its agent last published, without asking the
    agent process. An agent too busy to answer a call must not delay or crash
    the page.
- id: clay.studio_shell.floating
  priority: must
  statement: "The stage must fill the window with floating place/back/title and Print/menu capsules, one Point/Fit/Section cluster, with Motion beside them while the design moves, and an inset collapsible conversation column. There must be no fixed top/bottom bars, permanent feed strip or permanent reel. Desktop column is about 400 px wide and inset 12 px. The initial layout must reserve its inset before connection so the header and conversation start in place. Below 640 px Print and Cut must show only their icon, keeping the word as their accessible name, so the title keeps the room. A header menu taller than the screen must fade its bottom edge while more of it sits below. A version card must hold its thumbnail's place before the render draws it."
- id: clay.studio_shell.destinations
  priority: must
  statement: "Talk, Parts and Checks must retain every existing tool through explicit destinations and a Cmd-K command registry. Parts includes read-only draft Tune, media, references and selected-part tools. Checks names feeds and parts without showing raw hashes, geometry versions, object IDs or internal paths in labels or finding text. Checked identities remain only in data attributes needed by the framing adapter. Checks identifies stale findings and refreshes open findings when geometry or a terminal job result arrives. Print, Guide, Paint and plugin tools remain reachable."
- id: clay.studio_shell.url_compatibility
  priority: must
  statement: "Legacy tab, selection, sheet, History and round links must resolve through adapters without leaking draft paths or losing deliberate round dismissal. Reload must retain authorized selection and sheet semantics."
- id: clay.studio_shell.phone
  priority: must
  statement: "At 390 x 844 the column must provide peek/medium/large detents, safe areas and keyboard-aware viewport behavior. Controls need 44 px hit targets, inputs at least 16 px and grab zones at least 24 px. Landscape, focus restoration and a three-picture question must keep the composer reachable. At peek, the complete composer and its controls must fit inside their clipping ancestors above the safe area, beside only the grabber and latest-message or question line. History and Recorded turns must return at medium and large. Rotating directly from peek to a wide panel must restore its tabs, transcript and History without another detent action. Pending photos and snapshot notes must remain usable at peek; grow the compact sheet only enough to fit its content and keep the canvas inset equal to the settled sheet height. Compact composer sizing must preserve the draft text and restore its expanded height outside compact layouts. In short landscape windows, keep a bounded transcript and independently scrollable picture choices with reachable 44 px choice and zoom targets, alongside History, model choice and the composer. When pending attachments exceed the short landscape panel height, its dock must scroll so all picture choices and zoom targets, model choice and the full composer remain reachable without discarding the draft or changing detent. When an empty Talk transcript opens or its visible size changes, its complete welcome heading must be positioned within the scroll viewport. The person must still be able to scroll through all welcome text. Hidden usage rows must preserve that empty behavior. Live content must follow while at the end, and preserve a scrolled-up reading position with Jump to latest. Opening a round from Talk must keep that position and focus, and Jump to latest must sit over faded lines, never on words. The feed must fade a full line at both scroll edges over padding of the same height, and the sheet's suggestion row must show only chips that fit whole. At medium the model line must hide, as at peek, so the feed keeps a useful height. With Round details open, the dock must keep its height and the details must shrink and scroll. The failed-operation pill and Point/Fit/Section tools must remain separate and reachable in light and dark themes with the conversation collapsed or open above the stage. Print must frame the selected plate across the visible width above the sheet, clear of its plate chip and bottom tool row. Reduced transparency must keep text legible."
- id: clay.studio_shell.toasts
  priority: must
  statement: >-
    An info flash must leave after 4 s, like a toast, and an error flash must
    stay until dismissed. Floating toasts must never cover each other: the
    shell's toast sits nearest the bottom edge, an error flash above it and an
    info flash above both. A new toast must replace an info flash and never an
    error. Over a modal sheet that ends above a toast's place beside the dock
    the toast must keep that place; over one that reaches it the toast must sit
    at the bottom of the screen.
- id: clay.studio_shell.hosted
  priority: must
  statement: "Hosted must use the shared shell with existing runner progress captions, one chapter per turn and checkpoint-only geometry. It must retain chat-only edits, allowance decisions/ring, page limits, authentication, downloads and STL export. It must offer no Local drafts, Compare, pins, replay-mesh recorder, layout/slicing or agent selector, and must not enable export_open or plates_* or change Runner transport."
- id: clay.studio_shell.checked_targets
  priority: must
  statement: >-
    Checks actions must bind the selected project and feed, checked input hash,
    raw mesh hash, URL and pose. Hover and focus may temporarily highlight the
    checked part and explicit click or keyboard activation may frame it. Stale,
    unknown or ghost findings must offer no target action. Activation must reject
    a different feed or changed mesh and pose even when the object ID is unchanged.
    Existing fit-pair requests must reject stale bases and unmeasured pairs.
- id: clay.studio_shell.motion_tool
  priority: must
  statement: >-
    While the design has motion, the stage tools must show a Motion button
    beside Point, Fit and Section that opens the Play button and the motion
    slider. A refresh of the same design must keep the person's zoom, motion
    position and camera clipping planes, including on the first refresh after
    opening Motion. A scene update that adds a motion path or changes one relative to
    its rest pose must mark Motion with a dot until it is opened, without
    turning Motion on; the page's first scene and a fixture that only moved
    with a slider mark nothing. The agent's prompt and its motion tool results
    must send the person to Motion under the model, never to dragging in the
    3D view.
- id: clay.studio_shell.direct_cad
  priority: must
  statement: >-
    On Clay Local, direct 3D edits (move, rotate, scale/morph, one-click Add
    Box/Cylinder/Sphere, Carve/Add/Print-stronger/Supports/No-supports volume
    creation, editable volume inspector changes including modifier presets and
    wall/infill/layer overrides, and part quick actions Drop to Bed, Center on
    Bed, Duplicate via Cmd-D, Mirror X/Y/Z and Flatten Bottom for mesh parts)
    must record one undo checkpoint per gesture and expose global
    Cmd-Z/Shift-Cmd-Z plus header Undo/Redo buttons without colliding with bare
    z zoom. Volumes must load and render live in the 3D stage with solid front
    and dashed occluded edges when their part is selected, add a tinted fill
    (patterned per zone kind for settings, supports and no_supports) and
    depth-free selection outline when selected themselves, support tap-cycling
    through parent parts and Move/Rotate/Scale gizmos with a live mm HUD, and
    remain read-only on hosted Clay. The 3D viewport must provide an interactive
    View Cube with Top, Front, Back, Left, Right, Bottom and Iso camera presets
    plus global 0–6 keys outside Compare mode and text inputs, a toggleable 3D
    bounding-box W × D × H mm dimension overlay on selection, crisp square
    circular filament swatches in both the floating selection bar and Part
    inspector, a printer bed outline that never warns about the bed while
    designing (no badge and no edge glow, with Auto-arrange on bed and Part ·
    Fit to bed kept in the command list), live page_title updates whenever the project
    is assigned or reloaded across ProjectLive helpers, Escape dismissal for open History and Print side sheets, clean
    hiding of Main selection/toolbar/docked-inspector chrome during Multicam
    Compare and On-Air turns, humanized guidance for flat zero-thickness or
    NotManifold Curve Split selections, and a ? keyboard shortcuts modal
    grouping CAD, transform, camera, selection, undo/redo and multicam
    shortcuts with bottom scroll clearance.
- id: clay.studio_shell.multi_part_tools
  priority: must
  statement: >-
    On Clay Local, Shift+click in the 3D stage or Parts list must select
    multiple parts simultaneously without jumping into the single-part
    inspector, highlighting every selected part in Three.js and the Parts list
    with a compact "N parts selected" bar. Selecting 2+
    parts must offer one-click Align along X (Left/Center/Right), Y
    (Front/Center/Back), and Z (Bottom/Center/Top) and, for 3+ parts, Distribute
    evenly along X or Y, syncing transforms immediately to scene.json and the
    manifest without unnecessary OpenSCAD rebuilds while recording one Cmd-Z
    undo checkpoint per gesture. Snap to face must align two tapped face normals
    opposing and seat the moving part flush against the destination face with an
    undo checkpoint. Selecting 2 solid parts must offer direct Merge (Union) and
    Cut with second part (Subtract) booleans via clay-py compose, producing a
    clean resulting part with preview and Cmd-Z undo, and remaining read-only on
    hosted Clay.
```

```yaml spec-scenarios
- id: clay.studio_shell.scenario.retained_downloads_and_catalog
  given: ["An owned project has downloadable Print, laser and source files, and the component catalog mounts a sample turn card."]
  when: ["Native file downloads finish and the catalog's turn-card hook requests resume."]
  then: ["Download links preserve the connected page and its Parts controls. The catalog accepts the sample resume without starting work or disconnecting its controls."]
  covers: [clay.studio_shell.destinations]

- id: clay.studio_shell.scenario.c4_delivery
  given: ["Print contains advice and an immutable scoped package."]
  when: ["The person arms delivery, inspects Parts or retries after failure."]
  then: ["One primary action retains the package identity and the other print destinations remain reachable."]
  covers: [clay.studio_shell.destinations]

- id: clay.studio_shell.scenario.c3_source
  given: ["The viewer follows a draft automatically, or the person picks it by hand."]
  when: ["The person presses Cmd-P or Print."]
  then: ["Print names Main after automatic follow and the hand-picked draft after manual selection. Contenders require explicit source selection."]
  covers: [clay.studio_shell.destinations]

- id: clay.studio_shell.scenario.palette
  given: ["A saved explicitly painted part and a panel open in System theme."]
  when: ["The system switches theme and the part is saved and exported."]
  then: ["Chrome and default roles update live, contrast passes and explicit design/filament colors retain their values."]
  covers:
    - clay.studio_shell.palette
- id: clay.studio_shell.scenario.conversation_window
  given: ["More than forty entries and a two-hundred-tool old turn."]
  when: ["The page joins and the operator loads older pages to the beginning."]
  then: ["Every turn is complete, every retained entry appears once, and newer live replies still append."]
  covers: [clay.studio_shell.conversation_window]
- id: clay.studio_shell.scenario.lazy_history
  given: ["A saved project with retained revisions."]
  when: ["A History deep link opens."]
  then: ["The lazy index resolves the real revision while mount avoids reading the full index."]
  covers: [clay.studio_shell.lazy_history]
- id: clay.studio_shell.scenario.busy_agent
  given: ["A project whose agent published running and answers no call."]
  when: ["The operator opens the project page."]
  then: ["The page renders and mounts showing the running turn, and the agent receives no call."]
  covers: [clay.studio_shell.busy_agent]
- id: clay.studio_shell.scenario.floating
  given: ["A desktop project with Talk open and a selected draft."]
  when: ["Talk collapses to its pill and is restored."]
  then: ["The stage stays usable, selection persists and Talk returns without dismissing an active round. The composer remains available beside Multicam, and round details have their own disclosure."]
  covers:
    - clay.studio_shell.floating
- id: clay.studio_shell.scenario.motion_tool
  given: ["A project whose design has a motion path, open in the shell on a phone."]
  when: ["The person taps Motion, scrubs and zooms. A passive refresh or a refresh during the same turn shows the same design. Later edits remove motion, add it back and reshape it."]
  then: ["With Follow paused, the unchanged design keeps the close-up and slider position, including between rotation samples. A new requested turn starts following again. Motion opens Play and the slider. It leaves while there is no motion and returns marked with a dot after each change until the person opens it."]
  covers:
    - clay.studio_shell.motion_tool
- id: clay.studio_shell.scenario.destinations
  given: ["The route, plugin and Parity inventories at the current release candidate."]
  when: ["The operator visits each feature through the shell or command registry."]
  then: ["Every action resolves with its real arguments and availability; collapsing Talk strands no tool."]
  covers:
    - clay.studio_shell.destinations
- id: clay.studio_shell.scenario.url_compatibility
  given: ["Old project links for tabs, History, selection, sheets and a dismissed comparison."]
  when: ["Each is opened and reloaded in an authorized page."]
  then: ["The equivalent destination opens; a dismissed round stays dismissed and foreign or stale selections fall back safely."]
  covers:
    - clay.studio_shell.url_compatibility
- id: clay.studio_shell.scenario.phone
  given: ["A phone at medium detent with three question pictures and the keyboard open."]
  when: ["The operator types, rotates, collapses and restores the column."]
  then: ["The final characters, focus, selected place and composer remain usable without clipping the primary action."]
  covers:
    - clay.studio_shell.phone
- id: clay.studio_shell.scenario.empty_talk
  given: ["An empty Talk panel at 390 x 844, including a conversation with only hidden usage rows, in light or dark."]
  when: ["The person changes detents, rotates and returns, scrolls the welcome text, then receives live activity and messages."]
  then: ["The complete welcome heading stays visible when the transcript opens. All welcome text remains reachable. Live content follows at the end, while scrolling up keeps the reading position and exposes Jump to latest."]
  covers: [clay.studio_shell.phone]
- id: clay.studio_shell.scenario.hosted
  given: ["An authenticated hosted project with allowance and current STL artifacts."]
  when: ["A turn advances through checkpoints, then Print opens in read-only state."]
  then: ["Progress and one chapter remain truthful; existing downloads work and Local-only actions stay refused."]
  covers:
    - clay.studio_shell.hosted
- id: clay.studio_shell.scenario.failed_operation_layout
  given: ["A phone at 390 x 844 with a model and a failed operation, in either theme."]
  when: ["The person opens, collapses and restores the conversation, then activates the failure pill."]
  then: ["The pill clears Point, Fit and Section with 44 px hit targets, and opens the operation in Talk. Desktop keeps its bottom-left failure pill clear of the tools."]
  covers: [clay.studio_shell.phone]
- id: clay.studio_shell.scenario.print_framing
  given: ["Print is open at 390 x 844 with a selected plate and a medium sheet."]
  when: ["The plate is first framed, Fit is pressed or the viewport changes size."]
  then: ["The plate is centered in the free space between the plate chip and bottom tools, using the full width above the sheet."]
  covers: [clay.studio_shell.phone]
- id: clay.studio_shell.checked_targets.scenario
  given: ["Main and a draft use the same object ID and a check refers to an older mesh."]
  when: ["The person hovers, focuses or activates a finding."]
  then: ["Only the matching feed and checked geometry highlight or frame; a stale action cannot move the camera."]
  covers: [clay.studio_shell.checked_targets]
- id: clay.studio_shell.direct_cad.scenario
  given: ["A local project with a printed part open on Main."]
  when: ["The person adds a primitive or carves, adds, or marks a print-stronger/support volume onto a face, edits its settings or morph-scales it, moves it, and presses Undo and Redo."]
  then: ["The volume seats on the face, renders live with edges and selected fill (patterned for zone kinds), commits each gesture with its own undo point, and steps back and forward one gesture at a time."]
  covers: [clay.studio_shell.direct_cad]
- id: clay.studio_shell.multi_part_tools.scenario
  given: ["A local project with multiple solid parts open on Main."]
  when: ["The person Shift+clicks parts, aligns or distributes them, snaps one face flush to another part's face, or merges/cuts two parts and presses Undo."]
  then: ["All selected parts highlight together, transforms sync immediately with one undo point per gesture, face snapping seats normals opposing and flush, booleans produce a clean resulting mesh via clay-py compose, and Undo restores the prior state."]
  covers: [clay.studio_shell.multi_part_tools]
- id: clay.studio_shell.scenario.async_checks_and_paged_history
  given: ["A connected project page with saved revisions and export data."]
  when: ["The person clicks the Checks tab or opens the History sheet."]
  then: ["Checks switches immediately with an inline loading indicator while loading guide and export status asynchronously, and History loads the newest twenty-five versions first with lazy-decoded thumbnails and a Show older versions button."]
  covers: [clay.studio_shell.destinations, clay.studio_shell.lazy_history]
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_shell.conversation_window
    - clay.studio_shell.lazy_history
    - clay.studio_shell.palette
    - clay.studio_shell.floating
    - clay.studio_shell.destinations
    - clay.studio_shell.url_compatibility
    - clay.studio_shell.phone
    - clay.studio_shell.hosted
- kind: tagged_tests
  covers: [clay.studio_shell.checked_targets, clay.studio_shell.direct_cad, clay.studio_shell.multi_part_tools]
```

Run studio_mount_test and stopped_turn_live_test. Walk through oldest-turn paging,
old History URLs and explicit Restore in the browser. The complete route/feature
sweep belongs to J1; installed Clay Local verification belongs to J2.

B3 runs signal_theme_test and the theme viewer check on desktop Chromium and phone
WebKit. Contrast and explicit paint identity require executed checks. Full shell
and installed Clay Local evidence remain with B4/J2.

The polish gate runs `assets/viewer-test/print-framing-check.js` headlessly against
an owned printable project at 1440 x 900 and 390 x 844 in both themes. It checks
projected plate bounds against the chip, tools and sheet before and after Fit
and resize. StudioShellTest checks Main and draft labels, plain finding text and
retained checked identities in framing data attributes. Its routed panel text
assertions reject 64-hex hashes, geometry IDs, raw object IDs and internal paths.







## B4 shell registration

B4 registers the floating geometry, retained destinations and hosted checkpoint boundary. Browser and Local release evidence remains with J1/J2.

C3 makes Print and Cmd-P reachable for empty Main and draft feeds. The routed Print source picker defaults Main after automatic following, the hand-picked draft after manual selection, and requires an explicit contender choice. Existing model, History, Guide and editing destinations keep their guards.

D4 checks: `test/clay_web/live/studio_turn_test.exs` and
`assets/viewer-test/turn-card.test.mjs`. Installed Local and durable replay remain
with J2 and H1/H2. D4 registers its implemented cue chapter portion separately
from the staged `clay.studio_reel.chapters` seeking contract.
