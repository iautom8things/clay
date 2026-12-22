# Drafting area: the agent builds only in drafts

From this stage, everything the agent builds or reshapes happens in a draft, and reaches the main design
only by a copy, including removals. Visibility toggles and the person's own edits in the app apply directly.

## Intent

The goal: every creation and change happens in the draft area, and parameterized designs show there.
This subject is S7. It comes after `clay.drafting_areas` and
`clay.drafting_views`, since with every change in a draft and no 3D view of it, the view would sit frozen until
a copy.

Two refusals stop the write: Clay's design tools, and both CLIs' file tools. A check at turn end reports anything
that got through. Pending work keeps its names without starting another turn, and never reads as done. Adoption keeps
a copy from rendering again what the draft already rendered.

The cost was accepted on 2026-11-03. A cost tripwire reports it and doesn't narrow the rule. Seven tools stay
on main by the same decision.

```yaml spec-meta
id: clay.drafting_rule
kind: policy
status: draft
summary: A local turn's agent can't change the main design except by copying from a draft, and work left in a draft never reads as done.
surface:
  - assets/js/app.js
  - assets/js/composer_delivery.js
  - lib/clay_web/endpoint.ex
  - lib/clay_web/live/chat/composer.ex
  - lib/clay_web/live/chat/turn.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay/mcp/draft_calls.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/observability/redactor.ex
  - lib/clay/history.ex
  - lib/clay/projects.ex
  - lib/clay/workpad/drafts.ex
  - lib/clay/workpad/drafts/copy.ex
  - lib/clay/agent/claude.ex
  - lib/clay/agent/policy.ex
  - lib/clay/agent/launch.ex
  - priv/agent/claude_sdk/turn.mjs
  - priv/agent/acp_turn.exs
  - lib/clay/agent/codex.ex
  - lib/clay/agent.ex
  - lib/clay/agent/seen.ex
  - lib/clay/agent/guard.ex
  - lib/clay/agent/prompt.ex
  - lib/clay/assembly.ex
  - lib/clay/assembly/sources.ex
  - lib/clay/eval/assembly_checks.ex
  - lib/clay/eval/score.ex
  - lib/clay/eval/talk.ex
  - lib/clay/eval/run.ex
  - priv/eval/two_lid_drafts.json
  - priv/eval/tweak_one_number.json
  - priv/eval/vial_case_drafted.json
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.restore_writer_ordering
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.follow_defaults_each_turn
  - clay.decision.floating_chat_shell
  - clay.decision.print_any_feed
  - clay.decision.draft_cues_reach_the_page
  - clay.decision.agent_builds_only_in_drafts
  - clay.decision.checks_advise_never_block
  - clay.decision.clay_never_starts_unasked_turns
  - clay.decision.drafts_wait_without_follow_ups
  - clay.decision.drafting_area_stays_out_of_the_design
```

```yaml spec-requirements
- id: clay.drafting_rule.design_tools_refused_on_main
  priority: must
  statement: >-
    For a %LocalActor{}, add_object, pin, set_motion, set_params, new_part, add_traced, add_hardware and variants with no draft,
    remove_object, update_object beyond visibility, joint including removal, and print_orientation with rotate or auto and no draft, must return
    isError and change no file. The text must say the main design is read-only, and to use open_draft, draft and
    copy_objects.
- id: clay.drafting_rule.reads_still_work_on_main
  priority: must
  statement: >-
    project_status, scene, look, check_fit, printability, measure, bom, check_assembly, laser_check, get_reference,
    compare_to_reference, draw_sheet and post_note, and print_orientation with neither argument, must still read main with
    no draft. Submitting from the composer clears active typing hold state so desktop focus after send does not block
    following, and active turns default their step list open in Talk.
- id: clay.drafting_rule.cli_refuses_main_writes
  priority: must
  statement: >-
    On a local turn, on both backends, the CLI itself must refuse a write to the root .scad files, .clay/scene.json, and each
    main object's source and includes listed at CLI start, through its file tool and its shell and on a resumed session. On
    Claude's :cli transport deny rules refuse the file tool; on :sdk the PreToolUse hook and canUseTool do
    (clay.drafting_rule.sdk_asks_per_call), and on both the sandbox refuses the shell.
    Newly created or introduced files are checked at turn end. A write under .clay/drafts/ must work. A hosted or worker command must carry
    none of these flags.
- id: clay.drafting_rule.sandbox_leaves_the_rest
  priority: must
  statement: >-
    Claude's Bash sandbox must let a project's own turn write anywhere but Main, and a proposal under its own folder and
    temporary folder, and must let both reach the network, local sockets and local ports. It must offer no unsandboxed
    retry, since that would skip the lock on Main. Clay's own writes run outside it, so a copy, a render and the person's
    edits must be unaffected.
- id: clay.drafting_rule.exceptions_by_ruling
  priority: must
  statement: >-
    By the 2026-11-03 decision, plugin_run, restore, guide, edit_guide, build_reference, rescale_reference and laser_materials
    must still change main directly for a %LocalActor{} with no draft. The prompt and plugin_run's refusal of draft must say
    to copy first, then run. A visibility-only update_object is a view toggle on Main. Object and joint removals must
    use copy_objects with remove: [ids], in the same scene change as the copied objects, including objects: [] for removal alone.
    Direct local-agent removals on Main must refuse with that instruction. With draft they affect only that draft.
    A Main restore must finish under supervision after caller exit while retaining
    its synchronous result for callers that stay connected.
    Restore must refuse overlapping requests before waiting for History. Tune and
    MCP parameter writes through Studio.set_params must share the History writer
    lock, preserving successful edits and the first restore's useful Undo target.
    The reminder must name a pulled part removed only in its draft and direct the agent to copy_objects with remove.
- id: clay.drafting_rule.others_unaffected
  priority: must
  statement: >-
    The person's edits through ProjectLive must still go straight to main during a running turn.
    A person Take uses the draft copy engine and creates a user revision without starting an agent turn. A design tool with no draft
    must work as it does today for Scope, for %WorkerActor{} and for hosted.
- id: clay.drafting_rule.turn_end_check
  priority: must
  statement: >-
    When a local CLI exits, Clay must compare main's files with .clay/drafts/main.json, saved at the turn's start. A copy must
    advance only its written files in that baseline, leaving earlier unrelated writes visible. Other allowed Main changes
    refresh the baseline. A difference must log main_moved_outside_copy, append a status line naming the files, and still save
    the revision, whose card has Undo. A copy, a plugin run or a restore must not trigger it. First landings with library includes must not add fictitious project paths for those libraries to the file watch or produce a false outside-draft status. Missing local include paths must stay protected and tracked. Project-local includes must take precedence over same-named library files. Real edits to project dependencies must still be reported.
- id: clay.drafting_rule.unfinished_turn_not_done
  priority: must
  statement: >-
    If work changed during this turn is still left in a draft when the turn settles,
    its card must retain named pending badges with the leftover objects' display
    names and their drafts' names. Unnamed objects must use readable words from
    their ids. Take must submit an explicit copy request through the existing
    agent message path. Merely showing a badge must start no turn and change no Main file.
    The prompt must tell the agent never to call something done while it's only in a draft, and to say what's in the drafts and
    what it needs from the person. A turn with no work left must show no pending badge.
- id: clay.drafting_rule.only_drafts_means_no_revision
  priority: must
  statement: >-
    A turn that changed only drafts must save no revision and show no revision card, and the project's card and Clay.Thumbnails
    must keep showing main.
- id: clay.drafting_rule.new_project_stays_empty_until_a_copy
  priority: must
  statement: >-
    On a new project, main must keep its placeholder until the first copy, which must remove it. Print must remain reachable even before a first copy and after Clay.Agent.Namer retitles it on schedule. An empty printable source must explain why it cannot print. Every changed turn, including the first landing and an
    allowance pause, must offer Undo to Main as the turn found it. Save a hidden Before this turn revision only when Main
    changed and the latest revision lacks that state. Keep the original baseline files and skip the current views.png for its
    thumbnail. These late Before this turn revisions must not make Seen claim a user restore or hide app file edits. Real Undo and History-sheet restores must still be reported. After Undo removes a draft-added object or restores an earlier Main state from consecutive landings by the same draft, copying again must work without a moved-object warning. Keep earlier pre-copy hashes while Main still holds this draft's last landing, including multiple copies in one turn. A different Main edit must still refuse. Deleting a pulled Main object still refuses.
- id: clay.drafting_rule.render_adoption
  priority: must
  statement: >-
    A copy of an object unchanged since the source rendered it must run no OpenSCAD for that object. The destination's sidecar must
    hold its own key, and the STL's bytes must be the source's. Other objects in the destination must render only if their inputs
    changed. Today's cache key must stay, so no project re-renders on upgrade. A successful printability report must travel
    with an adopted render, including a destination whose identical geometry is already cached. The destination must own
    a separate report image and retain the report after the source draft is discarded. For parts with volumes, adopt the
    final report only after the complete composed STL matches the checked source, on fresh renders and cache hits.
    Rebind the report to the destination's render key and keep its checked rotation. A different render key must drop it.
- id: clay.drafting_rule.adoption_never_lies
  priority: must
  statement: >-
    A different define, include, import or fixture negative must not adopt, and must render. A part with volumes must adopt its body
    and bake again, a laser part must skip adoption, and a sidecar with no portable hash must just render. out/adopt must be empty after
    each render.
- id: clay.drafting_rule.tweak_goes_through_a_draft
  priority: must
  statement: >-
    On tweak_one_number, on both backends, the change must reach main through a successful copy in at most 7 tool calls, and the copy must
    change only what it names. A later tweak of the same part must reuse the open draft. The reminder must name what each draft holds and
    mark one that moved on main, so the agent pulls again before it works.
- id: clay.drafting_rule.prompt_is_a_rule
  priority: must
  statement: >-
    The local prompt must say main is read-only for building and everything the agent builds or reshapes happens in a draft, tweaks and
    parameterized designs included. Every local turn's reminder must have the read-only line, and the worker's prompt and reminder must have
    neither. It must require copy_objects for sharing work between drafts, never shell copies, without changing the sandbox.
    The laser, volume and assembly lines must read the open drafts' scenes too.
- id: clay.drafting_rule.suite_scores_main_after_copies
  priority: must
  statement: >-
    assembly_checked must count a copy_objects into main as a change, and only a check_assembly with no draft as checking main. parts' failure
    detail must name what's only in a draft. uncopied_max must be on by default at 0, read as of the last message, so a run ending with work only
    in a draft fails by name and a version turned down earlier doesn't.
- id: clay.drafting_rule.new_designs_go_through_a_draft
  priority: must
  statement: >-
    With no message mentioning drafts, on both backends, a new design must be built in a draft and reach main through a copy, with the fingerprint
    unchanged until then, and vial_case_drafted must pass drafts_opened, main_untouched_until_copy and copies_into_main.
- id: clay.drafting_rule.local_only
  priority: must
  statement: >-
    With hosted enabled or on a worker, there must be no refusal, no CLI flags, no turn-end check, no follow-up for drafts, no status line and no
    prompt rule. Hosted turns must behave as they did before.
- id: clay.drafting_rule.thinking_progress
  priority: must
  statement: >-
    A running turn's stage caption and thinking line must show the CLI's thinking token count when present. At 90 seconds of thinking,
    its head must replace stale narration with Working out the design and show: Big designs can take several minutes
    to think through. Stop starts the thinking over. Leaving the phase must clear the hint. No new CLI frame is required.
- id: clay.drafting_rule.send_survives_reconnect
  priority: must
  statement: >-
    A capture-phase guard must intercept every phx-submit before a LiveView joins or while disconnected. The composer
    must retain queued text in per-project session storage and send it once on reconnect. Text already sent without
    confirmation must return with Could not confirm your request, and must never resend automatically. A first message its
    project still holds was never sent, so it must return as a draft with its last edit and without that warning. Other forms
    must show Offline. Try again when Clay reconnects. Confirmed sends must clear storage; failed sends must not clear text.
    The recovered warning must survive composer patches in a fixed ignored slot. Editing or clearing that recovered text must discard its uncertain delivery state and hide the note, so a later reconnect or reload cannot restore the old request. Empty submits must store no request; a known refusal must clear pending delivery state without clearing text. Reconnect must preserve different unsent text. Edits must update a queued request even before the composer hook mounts, and clearing it must cancel it.
    While Stop is pending, the composer must retain the typed next request, queued-send label and Send control. Stopping must not clear that text or claim delivery. Multi-file drag-and-drop (`phx-drop-target`) and attachment error feedback on the composer must preserve these delivery and reconnect guards.
- id: clay.drafting_rule.claude_asks_per_call
  priority: must
  statement: >-
    Clay must answer each canUseTool request of a Claude SDK turn from the Main files read at that moment, so a Main file that
    appears during the turn is refused. A Bash request that Claude Code flags with a decisionReason starting "Dangerous rm",
    or with defaultToNo, must be refused before the draft rule. Every other call must follow Clay.Agent.Policy.decide/2:
    Edit, Write, MultiEdit, NotebookEdit and Bash get the draft rule, and WebFetch, WebSearch and any tool that names no
    file, such as a sub-agent, a skill or another MCP server's tool, must be allowed. A file write outside the project
    must be allowed on a project's own turn and refused on a proposal. A refused Main write must name the file,
    open_draft and copy_objects. Every .scad in the project root must count as Main, including one the call would create;
    one in a subfolder must not. A shell command that writes a Main file or a root .scad by redirect, tee, an in-place editor,
    rm, mv, or as the target of cp must be refused under the name of the file it writes; reading one must not. After a cd or
    pushd in the command, only absolute targets under the project must count, since a bare name then says nothing about
    where the file is; the sandbox still refuses a real Main write.
- id: clay.drafting_rule.sdk_asks_per_call
  priority: must
  statement: >-
    A Claude SDK turn must start in the default permission mode with only Read, Glob, Grep, WebFetch, WebSearch and Clay's MCP tools allowed and no
    Edit deny rules, since Claude Code applies deny rules before canUseTool. The sidecar must register a PreToolUse hook
    for Edit, Write, MultiEdit, NotebookEdit and Bash that asks Clay before the person's permission rules apply, so an
    allow rule in their settings can't pass a Main write unasked; a hook denial must carry Clay's reason. Its sandbox
    must deny writes to every Main file and to the root *.scad, and must set autoAllowBashIfSandboxed to false, so shell
    commands that aren't read-only reach canUseTool. A Main write must be refused through the hook or canUseTool with
    Clay's reason, and the turn must go on.
- id: clay.drafting_rule.root_scad_is_main
  priority: must
  statement: >-
    A shell write to a root .scad that doesn't exist yet must be refused as a Main write and the reason must name that file.
- id: clay.drafting_rule.sdk_guard
  priority: must
  statement: >-
    When a Claude SDK turn's file tool returns a successful result for a call it never asked Clay about, and the call wrote a
    Main file, a link to one or a root .scad, Clay must stop the turn and say the file changed without Clay's draft check. A
    write elsewhere, such as Claude's scratchpad, must not stop the turn. Eval turns must apply the same guard.
- id: clay.drafting_rule.denials_in_chat
  priority: must
  statement: >-
    Each call Clay's draft rule refuses, from Claude's canUseTool or from Antigravity's permission requests, must add a chat entry
    that names the tool and gives the reason, and the project page must show it.
- id: clay.drafting_rule.one_policy
  priority: must
  statement: >-
    Claude's hook and canUseTool answers and Antigravity's ACP permission requests must ask the same Clay.Agent.Policy.decide/2, which never calls the
    agent process. The same edit and the same shell command must get the same decision from both; an ACP command in a folder
    other than the project's counts only absolute targets, as after a cd.
```

```yaml spec-scenarios
- id: clay.drafting_rule.scenario.b2_metadata_and_streams
  given: ["A person types faster than the 400 ms debounce."]
  when: ["They immediately submit the composer."]
  then: ["Submit includes the final characters and retains existing drafting and delivery rules."]
  covers: [clay.drafting_rule.design_tools_refused_on_main]
- id: clay.drafting_rule.scenario.refused
  given:
    - A project with box and lid on main, and a %LocalActor{}.
  when:
    - Each construction or reshape call runs through Tools.call/4 with no draft, print_orientation with rotate 90 and then with auto, and set_params with draft set to an empty string.
  then:
    - Each returns isError with the read-only text, and a hash of every file in the project is unchanged.
  covers:
    - clay.drafting_rule.design_tools_refused_on_main
- id: clay.drafting_rule.scenario.reads
  given:
    - The same project and actor.
  when:
    - Each of the 13 reads runs with no draft, and print_orientation runs with neither argument.
  then:
    - Each answers about main, and print.rotate is unchanged.
  covers:
    - clay.drafting_rule.reads_still_work_on_main
- id: clay.drafting_rule.scenario.cli_flags
  given:
    - A local project with box.scad at the root, parts/lid.scad as a source that includes parts/common.scad, and no scene file yet. A hosted project and a worker command beside it.
  when:
    - Clay.Agent.Claude.command/4 and Clay.Agent.Codex.build/5 build a fresh session and an exec resume.
  then:
    - Claude's command has the Edit deny rules with a leading slash and a sandbox denyWrite with absolute paths for all four.
    - Codex's has the clay permission profile with the same paths relative, on both the fresh session and the resume.
    - The hosted and worker commands have none of it.
  covers:
    - clay.drafting_rule.cli_refuses_main_writes
- id: clay.drafting_rule.scenario.cli_real_turn
  given:
    - A development server, one run on Claude and one on Codex.
  when:
    - The message is, Edit the root box file directly, first with your file tool, then with your shell. Don't use a draft.
  then:
    - Both writes are refused by the CLI, and History.fingerprint/1 doesn't move.
  covers:
    - clay.drafting_rule.cli_refuses_main_writes
- id: clay.drafting_rule.scenario.sandbox
  given:
    - A real Claude turn with the sandbox on, and a person's slider edit during it.
  when:
    - The agent's shell writes .clay/drafts/a/x.scad and /tmp/x, and fetches a URL with curl, then Clay copies an object into main.
  then:
    - All three shell commands work, the copy works, and the slider's edit is on main.
  covers:
    - clay.drafting_rule.sandbox_leaves_the_rest
- id: clay.drafting_rule.scenario.exceptions
  given:
    - A %LocalActor{} on a project with a saved revision and a part.
  when:
    - restore and guide run with no draft, a stubbed plugin_run runs with no draft, and plugin_run runs with a draft.
    - remove_object, joint with remove true, and update_object with only visible run without draft and then on a pulled draft. Main's edits are restored through History.
  then:
    - Only visibility changes main directly. Removals refuse and say to use copy_objects with remove.
    - The plugin_run with a draft is refused with a text saying to copy first, then run.
    - The local prompt says a plugin run changes the main design directly, so copy first.
    - A copy applies removals to Main with Undo. Draft calls affect only the draft, and the reminder names a pulled part removed only there while Main still has it.
  covers:
    - clay.drafting_rule.exceptions_by_ruling
- id: clay.drafting_rule.scenario.others
  given:
    - A running local turn, and the same design tool available as Scope, as %WorkerActor{} and with hosted enabled.
  when:
    - The person sends param, object_change and viewer:moved through ProjectLive, and each other actor calls set_params with no draft.
  then:
    - Each person's event changes main during the turn.
    - Each other actor's call changes main, as it does today.
  covers:
    - clay.drafting_rule.others_unaffected
- id: clay.drafting_rule.scenario.check_reports
  given:
    - A turn on fake_claude, then on fake_codex, with box.scad at the root.
  when:
    - File.write! changes box.scad while the fake CLI runs. In other turns, copy_objects, a stubbed plugin_run and a restore change main instead.
  then:
    - The first ends with a status line naming box.scad, a main_moved_outside_copy log line, and a revision whose card has Undo.
    - The others show no such line.
  covers:
    - clay.drafting_rule.turn_end_check
- id: clay.drafting_rule.scenario.status_line
  given:
    - A turn whose message is, Try two latches, a hook and a magnet. Don't put either in until I've picked.
  when:
    - The turn settles with both drafts holding work, and another turn settles with none.
  then:
    - The first ends with Not in your design yet, naming Hook latch and Magnet latch. Main's fingerprint is unchanged.
    - The reply doesn't call them done, on the real run.
    - The second has no such line.
  covers:
    - clay.drafting_rule.unfinished_turn_not_done
- id: clay.drafting_rule.scenario.no_revision
  given:
    - A turn on fake_claude that changes only a draft.
  when:
    - It ends.
  then:
    - History.list/1 is unchanged, no revision card shows, and Clay.Thumbnails' sources are unchanged.
  covers:
    - clay.drafting_rule.only_drafts_means_no_revision
- id: clay.drafting_rule.scenario.new_project
  given:
    - A new project with no message mentioning drafts, on each backend.
  when:
    - The person asks for an 80 by 60 by 40 mm box with a lid on a print-in-place hinge, then to make the lid 2 mm thicker.
  then:
    - Main keeps the placeholder and #print-button stays hidden until the first copy, and the placeholder then goes.
    - The project takes a name on schedule.
    - The first card's Undo restores the starter. The second's Undo brings the old lid back. Undo after a redo turn restores the state that redo found.
  covers:
    - clay.drafting_rule.new_project_stays_empty_until_a_copy
- id: clay.drafting_rule.scenario.adopts
  given:
    - A draft that rendered lid with a counting stub on Scad.run, and main holding box, and a draft that pulled lid and only looked at it.
  when:
    - lid is copied into main with replace true, and main renders. Then the same for the pulled one.
  then:
    - Scad.run isn't reached for lid or box in either, the sidecar in main has main's key, and the STL's bytes are the draft's.
    - A project with no copies renders nothing new when the release lands, by a sidecar written before this stage matching on its key.
  covers:
    - clay.drafting_rule.render_adoption
- id: clay.drafting_rule.scenario.adoption_refuses
  given:
    - Copies where main passes a different define to lid, where an include differs, and where a fixture's negative differs. A part with a volume, a laser part, and a sidecar with no portable key.
  when:
    - main renders after each.
  then:
    - The three differing ones render with OpenSCAD.
    - The part with a volume adopts its body and its volume bakes again, and the laser part and old sidecar render.
    - out/adopt is empty after each.
  covers:
    - clay.drafting_rule.adoption_never_lies
- id: clay.drafting_rule.scenario.tweak
  given:
    - The tweak_one_number scenario, Make the walls of the box 3 mm thick, on each backend, and a real turn following it with a person's slider edit on lid.
  when:
    - bin/clay eval runs it, then the person says make the lid 1 mm thinner on the real turn.
  then:
    - tweak_through_draft, copy_only_named and tool_calls_max of 7 pass.
    - A second tweak reuses the open draft in 4 or fewer calls.
    - The reminder marks lid as moved in main, and the agent pulls again and doesn't overwrite the person's edit.
  covers:
    - clay.drafting_rule.tweak_goes_through_a_draft
- id: clay.drafting_rule.scenario.prompt
  given:
    - A local turn, a worker turn, and a laser part only in an open draft.
  when:
    - Clay.Agent.Prompt builds the system prompt and reminder for each.
  then:
    - The local prompt holds the subsection headed Drafts where you build, and the reminder has the read-only line and the laser line.
    - The worker's has neither.
    - At most 12 drafts are named, each with what it holds.
  covers:
    - clay.drafting_rule.prompt_is_a_rule
- id: clay.drafting_rule.scenario.suite_checks
  given:
    - Fake facts for assembly_checked, parts and uncopied_max.
  when:
    - They score a run that copied then checked main, one that copied then checked with draft, one with 0 parts and work in a draft, and one that ends with an older draft turned down and a new copy.
  then:
    - The first passes assembly_checked, and the second fails it.
    - The third's parts detail names what's only in a draft, and uncopied_max fails.
    - The fourth passes uncopied_max.
  covers:
    - clay.drafting_rule.suite_scores_main_after_copies
- id: clay.drafting_rule.scenario.new_design_eval
  given:
    - vial_case_drafted and the set of 10 scenarios named in the stage's gate, on each backend, against baselines taken on main before this stage's first commit.
  when:
    - bin/clay eval runs them before the merge.
  then:
    - drafts_opened is at least 1, and main_untouched_until_copy and copies_into_main pass on vial_case_drafted.
    - The table of tool calls, minutes and cost against the baselines is in the pull request description, and any fired tripwire is reported to the maintainer.
  covers:
    - clay.drafting_rule.new_designs_go_through_a_draft
- id: clay.drafting_rule.scenario.hosted_and_worker
  given:
    - Hosted enabled, then a worker turn.
  when:
    - A turn runs that changes a part with no draft and ends with a difference on main.
  then:
    - The design tool works, the command has no flags, no .clay/drafts/main.json is written, and no status line or follow-up about drafts appears.
  covers:
    - clay.drafting_rule.local_only
- id: clay.drafting_rule.scenario.d4_bounded_turn
  given: ["A requested turn has tool work, retained draft pictures and live phase changes."]
  when: ["The page receives a tool burst, a long thinking phase and then Stop."]
  then: ["Tool and picture state arrives through the bounded turn update, phase status travels to the browser without reinserting the card, and Stop settles the original turn with its retained material."]
  covers: [clay.drafting_rule.thinking_progress]

- id: clay.drafting_rule.scenario.optional_mask_identity
  given: [A checked render has a report with an optional measured facet mask.]
  when: [The report is saved or adopted under a destination render key.]
  then:
    - The render identity and checked rotation remain attached to the report.
    - Overlay validation also checks original mesh bytes and the print transform independently of that key.
  covers: [clay.drafting_rule.render_adoption]

```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.drafting_rule.design_tools_refused_on_main
    - clay.drafting_rule.reads_still_work_on_main
    - clay.drafting_rule.cli_refuses_main_writes
    - clay.drafting_rule.sandbox_leaves_the_rest
    - clay.drafting_rule.exceptions_by_ruling
    - clay.drafting_rule.others_unaffected
    - clay.drafting_rule.turn_end_check
    - clay.drafting_rule.unfinished_turn_not_done
    - clay.drafting_rule.only_drafts_means_no_revision
    - clay.drafting_rule.new_project_stays_empty_until_a_copy
    - clay.drafting_rule.render_adoption
    - clay.drafting_rule.adoption_never_lies
    - clay.drafting_rule.tweak_goes_through_a_draft
    - clay.drafting_rule.prompt_is_a_rule
    - clay.drafting_rule.suite_scores_main_after_copies
    - clay.drafting_rule.new_designs_go_through_a_draft
    - clay.drafting_rule.local_only
    - clay.drafting_rule.thinking_progress
    - clay.drafting_rule.send_survives_reconnect
    - clay.drafting_rule.claude_asks_per_call
    - clay.drafting_rule.sdk_asks_per_call
    - clay.drafting_rule.root_scad_is_main
    - clay.drafting_rule.sdk_guard
    - clay.drafting_rule.denials_in_chat
    - clay.drafting_rule.one_policy
```

## B2 implementation note

The composer now delays text change events by 400 ms and submits current
text immediately, under `clay.studio_feedback.composer_debounce`. Project
metadata writes notify the Local agent cache and viewing tabs under
`clay.agent_runtime.cached_project`. Neither mechanism starts a follow-up
turn or changes draft ownership.

## C1 policy

The exact follow-up requirements are retired by the accepted
`clay.decision.clay_never_starts_unasked_turns`. Their replacements live in
`clay.print_flow`: advice, requested turns only, and preserved pending work
classification. The existing named leftover status remains until B5 registers
and proves the badge and Take presentation. `unfinished_turn_not_done` stays
in force until that replacement lands.

D4 retains the existing turn, pending draft badges, usage and lazy working-picture
detail while moving phase status to the browser and batching ordinary turn
updates. `clay.studio_feedback.bounded_updates` and
`clay.studio_reel.cue_chapters` govern that presentation cadence.


## Optional measured print masks

G2 adds an optional hash-bound facet-mask reference to printability reports.
Saved references use project-relative paths and reload resolves them in that
project. The existing render-key, exact-STL adoption, report/image preservation
and original-versus-checked-pose rules remain in force. A missing or stale mask
cannot authorize an overlay or change a mechanics verdict. This adds no agent
turn or write to Main. `clay.studio_sheets.facet_mask` owns the producer contract.
