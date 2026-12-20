# Drafting area: drafts in the 3D view

The person flips the 3D view between Main and each open draft, read-only, and during a turn the view
follows the agent.

## Intent

With every change in a draft, main doesn't change for the whole turn, so a still view would bring back the
complaint behind the drafting area: "it just cooks for a long time and then poof something lands". Decided on 2026-11-03:
during a turn the 3D view follows the draft the agent is working in and returns to Main after a copy, and once
the person flips by hand, it stays where they put it for that turn.

Every assign the page has stays Main's, so nothing can leak between Main and a draft, and a draft on screen
is bounded state plus what's on the canvas. In page code `area` names a live draft, while `print_view` keeps a non-Main Print package read-only even after its source expires. The person reads "draft". This
subject is S6, built on `clay.drafting_areas`.

```yaml spec-meta
id: clay.drafting_views
kind: workflow
status: draft
summary: The person looks at any open draft in the 3D view, read-only, and the view follows the agent during a turn.
surface:
  - assets/js/area_switcher.js
  - lib/clay/workpad/drafts.ex
  - lib/clay/workpad/drafts/copy.ex
  - lib/clay/mcp/draft_calls.ex
  - lib/clay/project.ex
  - lib/clay/mcp/tools/view.ex
  - lib/clay/mcp/parity.ex
  - lib/clay/agent/prompt.ex
  - lib/clay_web/live/project/areas.ex
  - lib/clay_web/live/project/header.ex
  - lib/clay_web/live/project/tune_panel.ex
  - lib/clay_web/live/chat_only.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay_web/live/design_live.ex
  - assets/js/viewer/index.js
  - assets/js/viewer/viewer.js
  - assets/js/viewer/texture.js
  - assets/css/shell.css
  - assets/css/chat.css
  - assets/css/panels.css
  - assets/viewer-test/areas-check.js
decisions:
  - clay.decision.pins_are_comments
  - clay.decision.follow_defaults_each_turn
  - clay.decision.print_any_feed
  - clay.decision.draft_cues_reach_the_page
  - clay.decision.floating_chat_shell
  - clay.decision.drafts_are_folders_with_no_symlinks
  - clay.decision.agent_builds_only_in_drafts
```

```yaml spec-requirements
- id: clay.drafting_views.switcher
  priority: must
  statement: >-
    A switcher must show Main and then each open draft in opening order, with the one on screen selected and a
    violet agent dot plus cyan live dot on the one the agent is working in. It must draw itself when a draft opens, with no action by the person,
    and remain available in the place capsule with no open draft and during a canvas mode. A manual place pick must leave an active takeover before switching feeds. A call's updated notification must clear its working dot
    without clearing another draft's dot or losing the delayed follow target.
- id: clay.drafting_views.flip_shows_the_draft
  priority: must
  statement: >-
    area_pick remains an adapter to validated feed selection. A legitimate pick must push the selected manifest and clear the highlight without changing Chat. A same-box switch must preserve camera pose. A cold feed must show its own loading state. Returning must push Main’s newest manifest and restore its selection or show its legacy model or empty state if the manifest is absent. Bad or foreign IDs must change nothing. Tune stays open when its selected object exists on Main.
- id: clay.drafting_views.nothing_leaks
  priority: must
  statement: >-
    Main selected, params, tune_id, fit and scene assigns must retain Main’s values while a non-Main feed is selected, including shared object IDs. Parts, Tune and Checks must read bounded selected-feed state. Cues and file URLs must retain their authorized parent project and feed identity.
- id: clay.drafting_views.manifest_urls_resolve
  priority: must
  statement: >-
    Every url in a draft's manifest, including marks, paint, negatives and collisions, must return 200 through the
    real file route for the project's owner, also after Projects.move_to_title/1 with the same manifest on disk, and
    must return 404 for a signed-in stranger.
- id: clay.drafting_views.read_only_on_the_server
  priority: must
  statement: >-
    The existing pad_comment allowlist entry also accepts authorized mesh pins without a pad item;
    it grants no design editing authority. Every event outside the explicit non-Main allowlist must be refused before version saves or allowance checks and leave History and file hashes unchanged. New events remain refused by default. feed_pick, hold and release may change only validated page state. Main editing works after returning to Main. Refused viewer:moved must push the selected draft manifest back.
- id: clay.drafting_views.read_only_in_the_viewer
  priority: must
  statement: >-
    A non-Main feed must have no move, rotate, hide, surface, Colors, Split, Texture or send control. W/E/C/K remain inert and drags orbit without moving objects. Section, explode, measure and motion stay inspectable across flips. Shift-L resumes the director without changing ordinary camera keys.
- id: clay.drafting_views.controls_hidden
  priority: must
  statement: >-
    With a draft on screen, Talk, read-only Parts/Tune and Checks must remain reachable. Main editing controls and Cut must not show. Print must remain reachable with its owned source named explicitly. Automatic draft following defaults Print to Main; a hand-selected draft defaults to itself and contenders require explicit selection. History and Guide commands must identify and enter Main context before inspection. Plugins and Render must not edit the visible draft. The place capsule must read Draft and the draft's name.
- id: clay.drafting_views.chat_keeps_working
  priority: must
  statement: >-
    With a draft on screen, send, answer, pad_comment and stop must go through, since they're how the person reaches
    the agent. At a 390 by 844 phone's medium sheet detent, a three-picture question must scroll within the dock while the composer stays visible and usable. All option pictures, labels and details must be reachable without changing detent.
- id: clay.drafting_views.follows_the_agent
  priority: must
  statement: >-
    Every asked turn must follow by default, including after a previous hold. Open drafts must be followed immediately at their first sheet, part, edit, or tool cue without waiting for a full render. Pull and render lifecycle notifications alone must not force a switch. Automatic moves preserve the conversation tab and use the director framing and rate contract.
- id: clay.drafting_views.returns_after_a_copy
  priority: must
  statement: >-
    A following page must return to Main after a copy into Main has rendered. The person’s hold and temporary editing holds must prevent that move. Taking a copy does not itself count as a hand flip. Main returns preserve selected-feed isolation and start the next automatic feed dwell.
- id: clay.drafting_views.flip_by_hand_stays
  priority: must
  statement: >-
    A hand feed pick, a Main design edit or the first camera touch must hold for the current turn. Touch cancels the tween locally before acknowledgement. Sheet events, pad items, tool results and timers cannot release a personal hold. Resume, Shift-L or a turn boundary may release it. Same-turn recovery validates project, turn and feed before restoring it.
- id: clay.drafting_views.holds
  priority: must
  statement: >-
    Active typing (keydown or input within the last three seconds, never a passively focused idle composer), Main sheets, trace, fit claims and canvas or edit modes must prevent unwanted motion, including show_user. Hovering the conversation column must pause camera motion locally without blocking server-side draft following. Temporary attention holds must not become personal holds or release one. Watching Tune without editing may follow. An open pad-sheet must not itself hold or be closed by a move.
- id: clay.drafting_views.typing_is_left_alone
  priority: must
  statement: >-
    A move the page makes by itself must not change the tab, the composer's text or its focus.
- id: clay.drafting_views.dwell
  priority: must
  statement: >-
    Automatic camera shots must last 900 milliseconds. Automatic moves must be at least 1.2 seconds apart and at most 16 per minute. Latest targets coalesce while waiting. A waiting timer must never release a personal hold. Explicit Resume and the return to Main after a copy may move immediately.
- id: clay.drafting_views.turn_end_clears
  priority: must
  statement: >-
    Turn end must clear the personal hold, work mark and waiting timer and leave the selected feed in place. The next asked turn must follow again. A tap between turns must not carry into that next turn. Clay never starts an unasked follow-up turn.
- id: clay.drafting_views.reload
  priority: must
  statement: >-
    Same-tab recovery must restore only server-validated current project, turn, feed and hold with a finite tab-local pose. Foreign or stale turn data must be ignored. Without accepted recovery, the running turn’s newest open rendered draft may be selected; idle starts on Main. Draft selection must never enter the URL.
- id: clay.drafting_views.live_updates
  priority: must
  statement: >-
    A call on the draft on screen must push its new manifest when the version differs, including check_fit's collisions. A
    render on main while a draft is on screen must update the page's assigns and not the canvas, and flipping to Main must
    show it. With the agent idle or after a flip by hand, a page on another draft must get nothing, and a page on Main must
    get only the mark. A draft render must notify the parent topic as soon as its manifest is written,
    before look pictures finish or the tool returns. Only the draft on screen must refresh on that notification,
    and a duplicate version must push no scene. Render completion must not start auto-follow; the call's updated
    notification must still own that move. Agent render start must enable data-rendering for the draft on screen,
    and completion or its scoped error must clear it. An offscreen draft's render or error must change neither
    the current canvas nor its rendering sweep. A page that opens Main or a draft
    on a partial manifest shows it rendering only while a process holds that
    project's render lock. Once the lock is free the partial is dead: the page
    clears the sweep, and a page that may render draws the scene again.
    Independent objects must publish partial manifests before slow siblings or PNG
    output finishes. Owner-authorized cue subscribers receive scoped object rows
    for hidden feeds without selecting them. The selected-feed bridge retains its
    refresh and following rules. Registered resident client feeds must apply
    authorized per-object rows even while hidden, without selecting that feed or
    changing Main's objects. Foreign project/turn pages and stale generations or
    repeated sequences must not replace resident rows.
    Geometry refreshes made by look, fit checks, hardware checks and a source render before copying into Main
    must send these lifecycle notifications for a draft. Private scratch renders must remain silent.
- id: clay.drafting_views.parameterized_designs_show
  priority: must
  statement: >-
    Parts on a draft must list the draft's objects with name, role, size and any error, and its newest set from variants with
    each picture's label and values. A tap must open that item in the sheet.
- id: clay.drafting_views.read_only_tune
  priority: must
  statement: >-
    Tune within Parts on a draft with parameters must show the draft's groups and values in a disabled fieldset with no
    phx-change, reading "This draft is read-only". param must be refused, tune_pick must change only the draft's part, and
    a set_params with draft must move the shown value when the call ends.
- id: clay.drafting_views.show_user
  priority: must
  statement: >-
    show_user must report stayed when the server page hold or protected mode prevents the requested view, including the current feed. A panel-only request on Main may update the same open Texture, Colors or Curve split object or close that panel without moving the camera, changing feeds or releasing a hold. A following page must select the requested draft or Main and apply the view only after the latest scene generation settles. Camera touch wins over an in-flight show. step, tab, texture, color and curve_split presets on drafts remain errors.
- id: clay.drafting_views.discard_falls_back
  priority: must
  statement: >-
    A draft discarded while on screen must fall back to Main with the toast "That draft is gone", and its chip must go.
- id: clay.drafting_views.swept_draft_renders_again
  priority: must
  statement: >-
    Flipping to a draft whose renders were swept must render it again in a slot with data-rendering on, writing only that
    draft's .clay/out. A draft with nothing rendered must show the viewer's empty state and "Nothing here yet".
- id: clay.drafting_views.person_reads_draft
  priority: must
  statement: >-
    Every string on screen for this feature must say draft and never layer, and Main must stay Main.
- id: clay.drafting_views.local_only
  priority: must
  statement: >-
    A hosted page must have no switcher, and area_pick must be refused there. Drafts.list/1 must not be called.
- id: clay.drafting_views.real_turns
  priority: must
  statement: >-
    Real Claude and Codex turns and available Antigravity must demonstrate captions within one second, default follow, immediate camera interruption and explicit Resume on desktop and phone. Draft STLs must load under the authorized parent /files route with status 200. Installed Local proof remains with J2.
```

```yaml spec-scenarios
- id: clay.drafting_views.scenario.switcher
  given:
    - A project page with no open draft, signed in and connected.
  when:
    - open_draft runs through Tools.call/4 with the name Sliding lid, then {:area, :working, sliding-lid} arrives, then Print mode opens.
  then:
    - The place menu shows Main at first and adds Sliding lid after the open with no action.
    - The dot is on #area-sliding-lid, its updated notification clears it without disturbing another draft's dot, and the place menu remains available in Print mode.
  covers:
    - clay.drafting_views.switcher
- id: clay.drafting_views.scenario.flip
  given:
    - A rendered draft sliding-lid, the page on the chat tab with object box selected.
  when:
    - area_pick runs with sliding-lid, then main, then an id of .. and an id from another project.
  then:
    - viewer:scene and viewer:select with nil are pushed; same-box switches preserve pose, #viewer has data-area, and the tab stays chat.
    - On main, data-area goes, viewer:select holds box, and the tab is chat.
    - The bad ids push nothing and change nothing.
  covers:
    - clay.drafting_views.flip_shows_the_draft
- id: clay.drafting_views.scenario.no_leak
  given:
    - A part selected and tuned on Main, a fit report, and a draft whose objects include one with the same id as Main's part.
  when:
    - The page flips to the draft, viewer:selected arrives, and the page flips back.
  then:
    - selected, params, tune_id and fit are as they were, and #area-panel never shows Main's values.
  covers:
    - clay.drafting_views.nothing_leaks
- id: clay.drafting_views.scenario.urls
  given:
    - A rendered draft with a carve and check_fit collisions, in a project whose folder then moves.
  when:
    - Each url in Drafts.viewer_manifest/2 is fetched through the router as the owner, as a signed-in stranger, and again after Projects.move_to_title/1.
  then:
    - Every fetch as the owner returns 200, before and after the move.
    - Every fetch as the stranger returns 404.
  covers:
    - clay.drafting_views.manifest_urls_resolve
- id: clay.drafting_views.scenario.refused_on_the_server
  given:
    - A draft on screen, and the list of events test/clay/mcp_parity_test.exs scans.
  when:
    - render_hook runs each event not on the allowlist, then viewer:moved, param, delete, toggle_visible and color_apply again on Main.
  then:
    - Each is refused on the draft with the toast "Edit in Main", and the fingerprint and file hashes stay the same.
    - viewer:moved pushes the draft's manifest back.
    - The same events change Main after flipping back.
  covers:
    - clay.drafting_views.read_only_on_the_server
- id: clay.drafting_views.scenario.viewer_check
  given:
    - The areas-check viewer test at desktop and in WebKit iPhone emulation.
  when:
    - setReadOnly(true) runs, the keys w, e, c and k are pressed, an object is dragged, and a section and measurement are set across setScene.
  then:
    - The chrome has no move, rotate, hide, surface, Colors, Split, Texture or send button.
    - The keys do nothing, the drag orbits, and the section and measurement stay set.
  covers:
    - clay.drafting_views.read_only_in_the_viewer
- id: clay.drafting_views.scenario.hidden
  given:
    - A draft on screen.
  when:
    - The page renders.
  then:
    - "#tab-area and #tab-chat show, and #tab-objects, #tab-media, #print-button, #laser-button, #menu-history and #menu-plugins don't."
    - The header reads Draft and Sliding lid.
  covers:
    - clay.drafting_views.controls_hidden
- id: clay.drafting_views.scenario.chat_on_a_draft
  given:
    - A draft on screen and an agent turn on fake_claude.
  when:
    - The person sends a message, answers a question, comments on an item and presses Stop.
  then:
    - Each goes through as it does on Main.
  covers:
    - clay.drafting_views.chat_keeps_working
- id: clay.drafting_views.scenario.follows
  given:
    - A page on the chat tab during a turn, with the dwell over.
  when:
    - open_draft runs, then a pull, then a look with draft on it, then another look with draft on it.
  then:
    - The open and the pull push no viewer:scene.
    - The first look moves the page with one viewer:scene and director framing, on the chat tab, and the second pushes the new manifest with no fit.
  covers:
    - clay.drafting_views.follows_the_agent
- id: clay.drafting_views.scenario.copy_returns
  given:
    - A page that moved by itself to draft a, during a turn, less than 5 s after that move.
  when:
    - draft a is copied into main, then a look runs on draft b.
  then:
    - The page moves to Main at once, with no data-area.
    - The look on b moves nothing until the dwell ends.
  covers:
    - clay.drafting_views.returns_after_a_copy
- id: clay.drafting_views.scenario.by_hand
  given:
    - A turn running, and rendered drafts a and b.
  when:
    - The person taps Main, then a look on a, a copy from a into main, and show_user with draft a all run. Then the same after tapping chip b, and after tapping the chip already selected.
  then:
    - The view stays where the person put it each time, and the dot still moves to a.
    - show_user's result says the person picked what they're looking at, so their view stayed.
    - The first camera touch cancels motion locally and holds until Resume, Shift-L or turn end; section and tab changes do not silently release it.
  covers:
    - clay.drafting_views.flip_by_hand_stays
- id: clay.drafting_views.scenario.holds
  given:
    - A turn running, and a rendered draft a.
  when:
    - A look on a runs while the page is on objects, then with the history sheet open, then in each canvas mode, then with pad-sheet open. Each hold then ends, and a second look runs.
  then:
    - The first look moves nothing in each held case, and the second moves the view.
    - With pad-sheet open the first look moves the view, and the sheet stays open.
  covers:
    - clay.drafting_views.holds
- id: clay.drafting_views.scenario.typing
  given:
    - A turn running, the page on chat with the words a thicker lid typed in the composer.
  when:
    - A look on a draft moves the view.
  then:
    - The form still holds a thicker lid, the tab is chat, and on a real turn the input keeps focus.
  covers:
    - clay.drafting_views.typing_is_left_alone
- id: clay.drafting_views.scenario.two_drafts
  given:
    - A turn running, drafts a and b rendered, and a dwell of 60 s set through config.
  when:
    - A look on a moves the page, then looks on b and on a and on b arrive, then :area_follow_due is sent. On a real turn, two drafts run in parallel with a MutationObserver on data-area.
  then:
    - The looks move nothing, and one timer is set.
    - The timer moves the page to b, the newest.
    - The real turn's moves are at least 2.5 s apart, with at most eight per minute, apart from a return to Main.
  covers:
    - clay.drafting_views.dwell
- id: clay.drafting_views.scenario.turn_end
  given:
    - A page flipped by hand to Main during an asked turn on fake_claude, and another page sitting on a draft it moved to with no copy.
  when:
    - The turn ends, {:agent, :idle} arrives, the person taps Main while idle, and a new turn runs a look on a draft.
  then:
    - The hand flip holds until the turn ends; Clay starts no unasked turn.
    - The second page stays on its draft at idle.
    - On the new turn, the look moves the first page to the draft.
  covers:
    - clay.drafting_views.turn_end_clears
- id: clay.drafting_views.scenario.reload
  given:
    - A turn running whose newest pad_item has area_id sliding-lid, then one whose newest item has none, then one whose area was discarded, then no turn running.
  when:
    - A new live/2 mounts each time, once after a hand flip to Main in the first case.
  then:
    - The first has data-area and the dot on sliding-lid, unless validated same-turn tab recovery restores the hand pick and hold.
    - The other three have no data-area.
    - The URL holds no draft in any.
  covers:
    - clay.drafting_views.reload
- id: clay.drafting_views.scenario.live_updates
  given:
    - A page on draft a with the agent idle, another page flipped by hand to draft b during a turn, and a third flipped by hand to Main.
  when:
    - look and check_fit run on a through Tools.call/4, the render-complete notification is repeated, then a render runs on main.
  then:
    - The page on a gets viewer:scene with the new version and the collisions.
    - Registered hidden feeds accept only current authorized per-object rows without changing Main or the selected views.
    - Render start enables the page on a's rendering sweep and completion clears it before look finishes. The duplicate version pushes no scene.
    - A scoped failure clears only the matching draft's sweep and shows its error there.
    - The page on b gets none, and the page on Main gets only the mark.
    - After the main render, no viewer:scene goes to the page on a, data-scene-url has the new URL, and flipping to Main shows it.
  covers:
    - clay.drafting_views.live_updates
- id: clay.drafting_views.scenario.parameterized
  given:
    - A draft with a parameterized part and a real variants call of wall 2, 3 and 4.
  when:
    - The Draft tab opens, and a tile under Options is tapped.
  then:
    - "#area-object-* show name, role and size, and #area-option-* show each picture with wall and its value."
    - The tap opens pad-sheet on that item.
  covers:
    - clay.drafting_views.parameterized_designs_show
- id: clay.drafting_views.scenario.tune
  given:
    - A draft with a part whose wall parameter is 2.
  when:
    - The Tune tab opens, param is sent, tune_pick is sent, and a real set_params with draft sets wall to 3.
  then:
    - "#tune-tab has a disabled fieldset and no phx-change, with This draft is read-only."
    - param is refused, and tune_pick changes the draft's part and not Main's tune_id.
    - The shown value reads 3 when the call ends.
  covers:
    - clay.drafting_views.read_only_tune
- id: clay.drafting_views.scenario.show_user
  given:
    - A following page on Main, and a rendered draft a.
  when:
    - show_user runs with draft a and a camera, then with a camera and no draft, then with draft a and step, then with an unknown draft, then with draft a in a canvas mode.
  then:
    - The first flips to a and viewer:show follows, and the second flips to Main.
    - The step and the unknown draft are errors, and the canvas mode flips nothing.
  covers:
    - clay.drafting_views.show_user
- id: clay.drafting_views.scenario.discard
  given:
    - Draft a on screen.
  when:
    - discard_draft removes it.
  then:
    - The page has no data-area, #area-a is gone, and the toast reads That draft is gone.
  covers:
    - clay.drafting_views.discard_falls_back
- id: clay.drafting_views.scenario.swept_and_empty
  given:
    - A draft whose .clay/out was swept, and a draft with nothing rendered.
  when:
    - The page flips to each.
  then:
    - The first has data-rendering, then a viewer:scene when its render ends, and only that draft's .clay/out was written.
    - The second has the viewer's empty state, and #area-empty reads Nothing here yet.
  covers:
    - clay.drafting_views.swept_draft_renders_again
- id: clay.drafting_views.scenario.words
  given:
    - The switcher, Draft tab, Tune hint, header, toasts and states of a page with two drafts.
  when:
    - Their text is read.
  then:
    - It says draft and never layer, and the first chip reads Main.
  covers:
    - clay.drafting_views.person_reads_draft
- id: clay.drafting_views.scenario.hosted
  given:
    - Hosted enabled, and a project with a .clay/drafts folder on disk.
  when:
    - The page mounts, and area_pick is sent.
  then:
    - There's no #area-switcher, area_pick is refused, and Drafts.list/1 isn't called.
  covers:
    - clay.drafting_views.local_only
- id: clay.drafting_views.scenario.real_turn
  given:
    - A development server, one run on Claude and one on Codex, with one named playwright-cli session at 390 by 844 and at the desktop default.
  when:
    - The person asks for a two-part design in a draft and doesn't touch the page.
  then:
    - The view follows and returns to Main after the copy, with screenshots at both sizes.
    - performance.getEntriesByType shows the draft's STLs under /files/<id>/.clay/drafts/<id>/ with status 200.
  covers:
    - clay.drafting_views.real_turns
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.drafting_views.switcher
    - clay.drafting_views.flip_shows_the_draft
    - clay.drafting_views.nothing_leaks
    - clay.drafting_views.manifest_urls_resolve
    - clay.drafting_views.read_only_on_the_server
    - clay.drafting_views.read_only_in_the_viewer
    - clay.drafting_views.controls_hidden
    - clay.drafting_views.chat_keeps_working
    - clay.drafting_views.follows_the_agent
    - clay.drafting_views.returns_after_a_copy
    - clay.drafting_views.flip_by_hand_stays
    - clay.drafting_views.holds
    - clay.drafting_views.typing_is_left_alone
    - clay.drafting_views.dwell
    - clay.drafting_views.turn_end_clears
    - clay.drafting_views.reload
    - clay.drafting_views.live_updates
    - clay.drafting_views.parameterized_designs_show
    - clay.drafting_views.read_only_tune
    - clay.drafting_views.show_user
    - clay.drafting_views.discard_falls_back
    - clay.drafting_views.swept_draft_renders_again
    - clay.drafting_views.person_reads_draft
    - clay.drafting_views.local_only
    - clay.drafting_views.real_turns
```

## B4 shell registration

B4 moves draft inspection to Parts and read-only Tune. The place capsule replaces the strip and stays available during takeovers.
