# Drafting area: separate drafts and copying

The agent designs one thing in a separate draft, and copies just that object into the main design
or another draft. Nothing in a draft reaches the design, another draft or History until it's copied.

## Intent

The goal: the agent can draft N different versions of something without them confusing or interfering
with each other. Labels wouldn't satisfy that, since work sharing one scene
and one set of files would collide. So a draft is a folder laid out like a project, it starts empty or
from objects pulled in, and a tool on it runs with a project whose `dir` is that folder.

This subject is S5: the drafts and the tools, which the agent may use but isn't yet made to.
`clay.drafting_views` shows drafts in the 3D view in S6. `clay.drafting_rule` makes them the only way the
agent works in S7, and holds the refusals of main.

The person reads "draft", by the 2026-11-03 decision. Tools, arguments and folders say draft too. Chat rows
and page code say area, since `draft` already means the streaming reply there.

```yaml spec-meta
id: clay.drafting_areas
kind: workflow
status: draft
summary: The agent can design one object in a separate folder and copy just that object into the main design or another draft.
surface:
  - lib/clay/history.ex
  - lib/clay/export.ex
  - lib/clay/laser/export.ex
  - lib/clay/mechanics/spec.ex
  - lib/clay/workpad/drafts.ex
  - lib/clay/workpad/drafts/copy.ex
  - lib/clay/mcp/draft_calls.ex
  - lib/clay/mcp/tools/drafts.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/mcp/tools/workpad.ex
  - lib/clay/mcp/parity.ex
  - lib/clay/workpad.ex
  - lib/clay/workpad/comments.ex
  - lib/clay/projects.ex
  - lib/clay/assembly.ex
  - lib/clay/assembly/sources.ex
  - lib/clay/scene.ex
  - lib/clay/plugins/place.ex
  - lib/clay/chat.ex
  - lib/clay/agent.ex
  - lib/clay/agent/prompt.ex
  - lib/clay_web/live/chat/turn.ex
  - lib/clay_web/live/chat/pad.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay_web/live/project/chat_panel.ex
  - assets/css/chat.css
  - lib/clay/eval/run.ex
  - lib/clay/eval/score.ex
  - lib/clay/eval/talk.ex
  - priv/eval/two_lid_drafts.json
  - priv/eval/tweak_one_number.json
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.restore_writer_ordering
  - agents.decision.compare_is_multicam
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.floating_chat_shell
  - clay.decision.print_any_feed
  - clay.decision.draft_cues_reach_the_page
  - clay.decision.shared_print_jobs
  - clay.decision.drafts_are_folders_with_no_symlinks
  - clay.decision.agent_builds_only_in_drafts
  - clay.decision.drafting_area_stays_out_of_the_design
  - clay.decision.printability_belongs_to_render
```

```yaml spec-requirements
- id: clay.drafting_areas.opens_empty_or_with_objects
  priority: must
  statement: >-
    open_draft must make .clay/drafts/<id>/ holding an empty scene and no root file, and return its id
    and folder. With objects it must bring those objects from main as copy_objects does, and with context
    it must bring those objects frozen. A named object that can't come must leave the draft open and empty
    and say why. Opening must run no OpenSCAD and take under 0.1 s on a project of 7,060 root files.
    Active draft turns must display their open live step list alongside bounded turn chapters.
- id: clay.drafting_areas.safe_names
  priority: must
  statement: >-
    A draft's display name must retain the requested wording, including decimal points and punctuation,
    trimmed, at most 40 characters, with at least one letter or digit, and must
    be refused when empty, when it's main in any case, or when an open draft already has it. Every id from a
    call must match the pattern ^[a-z0-9][a-z0-9-]{0,39}$, must not be main or null, and must resolve through
    Projects.safe_path/2 to a readable draft.json with the same id before any file is touched.
- id: clay.drafting_areas.no_symlinks
  priority: must
  statement: >-
    A draft must hold no symlink, and its draft.json no path. Clay.Retention.Files.entries/1 must succeed on
    a project with open drafts, and get, look and a copy must keep working after Projects.move_to_title/1
    moves the folder. Every .scad in a draft must be a copy, so a write in place can't reach a root file.
    open_draft, discard_draft and the sweep must resolve each draft folder they write or delete through
    Projects.safe_path/2 from the project after any wait for a render, so a .clay/drafts folder swapped for
    a symlink during that wait changes nothing outside the project. Their deletes must not follow a subfolder
    swapped for a symlink while they run. An open_draft that empties the draft it made must write the empty
    draft beside it and rename it into place, so a symlink made at the draft's path meanwhile gets nothing.
- id: clay.drafting_areas.isolated_from_main
  priority: must
  statement: >-
    A Clay tool called with draft must not change the main files, the main scene, the guide, media, plugin
    runs or History.fingerprint/1. It must send no Main viewer, Main render error, mechanics, project changed or history
    changed message to the real project's topic. Render start, completion and failure notifications on that topic
    must name the draft, and must never substitute its manifest for Main's. A person's edit on main during a turn must still reach
    Seen.note/1. Authenticated studio cues may identify that owned draft under
    the parent topic. Their mesh URLs must rebase through the parent file route,
    and no cue may use the hashed draft key as a parent chat or job identity.
- id: clay.drafting_areas.isolated_from_other_drafts
  priority: must
  statement: >-
    A tool on one draft must change no file in another. Two drafts rendered in parallel must each get their
    own geometry, with no shared lock, cache or render folder. Copying objects into an already-rendered draft
    may sync that draft's manifest rows from the source without running OpenSCAD, while leaving an unrendered
    draft without a manifest untouched.
- id: clay.drafting_areas.material_reaches_the_chat
  priority: must
  statement: >-
    A picture or note from a draft must be saved under the real project's .clay/workpad/ and recorded as a
    pad_item on the real project with area_id and area_name, and a Clay tool's result must give paths that
    exist from the real project's root, with a Kept: path per picture. An explicit export_print snapshots inputs and stores its immutable package under the parent .clay/out/drafts/ outside draft sweep, and that package never becomes the parent's latest full export. No tool on a draft may write a
    chat_events, chat_logs or jobs row under the draft's key.
- id: clay.drafting_areas.tool_lists
  priority: must
  statement: >-
    Every tool in Tools.definitions/0 must be on exactly one list: design and read tools take draft, ignored tools strip it, and Main-only tools refuse it with a text saying what to do and run nothing. export_print alone resolves a draft to an owned parent job with an explicit source instead of running under the draft key. A tool on no list must
    refuse draft, and a test must fail. A blank draft, meaning an empty string, "null" or nil, must mean main,
    and draft must be stripped before a tool's own arguments reach it. Draft History and plugin runs still refuse.
- id: clay.drafting_areas.inputs_stay_on_the_project
  priority: must
  statement: >-
    trace must write to the real project whatever draft says, and add_traced with draft must find the result.
    Naming a root mesh in a call on a draft must copy it with its .glb without sharing an inode. Naming a root .scad must copy it
    with its includes. A name outside the project must bring nothing.
- id: clay.drafting_areas.copy_changes_only_what_it_names
  priority: must
  statement: >-
    copy_objects must change only the objects it names and their families, the first-copy starter, and ids named in remove
    in the destination. remove must accept object and joint ids, validate them before writing, and apply in the same scene change.
    With objects: [] it must support removal alone. Replacing parts must keep destination joints, including joints absent from a partial pull. A joint deletion must name its id in remove. A replace into Main must report each preserved joint touching a replaced part that the draft lacks when both endpoints are present in the draft, including context, with its endpoint names and the remove instruction; explicitly removed joints must produce no such notice. Successful object removals must retire the source draft's pulled and clean records. Every other
    object's Drafts.object_hash/3 and every other file must stay the same. Each copy into main must add a line
    with before and after hashes to .clay/drafts/copies.jsonl, which keeps at most 200 lines.
    A copy into main while a comparison is open on the project must still land, and its result
    must name the open comparison as agents.proposals.isolation requires.
- id: clay.drafting_areas.copy_brings_the_family
  priority: must
  statement: >-
    A copy must bring the object's volumes, its <id>_src with volumes, hardware that names it by parent or
    holes, fixtures its code reads through clay_negative, its .scad with every use, include, import and surface,
    a mesh with its .glb, and a whole plugin run folder, and no library file. A joint must come along when
    both ends end up in the destination. Retained joints must be checked after their retainers. A joint still left out must
    be named in the first result line. Into Main, its endpoint names must appear in the copy's own activity row, even with narration, without a separate status or a split turn. Partial pulls must not post a chat error. Opening a draft must return the pull's notices. The copy activity must name removed objects by their
    display names, including starter box, rather than describing removal of main.
- id: clay.drafting_areas.clash_rules
  priority: must
  statement: >-
    An id already in the destination must refuse without replace, and write nothing. A file name already used
    with different bytes must be renamed, and what names it rewritten, including a use line in a copied .scad.
    A file only the replaced object reads must be overwritten. A parent absent from the destination must refuse,
    naming it. A path leaving the source must refuse. So must a part whose render failed, on its way to main.
- id: clay.drafting_areas.replace_refuses_a_moved_object
  priority: must
  statement: >-
    A replace must refuse when the object changed where it came from since it was pulled, and name what
    changed: its transform, source, family or files. There must be no force argument. An edit to another object,
    or hiding this one, must not block it. Rendered uses must not change owned snapshots. Joint reordering must not change
    scene hashes. After a copy, copying again must work, including after Undo removes an object that copy added. A pull through a second draft
    must still check against main. New snapshots must record owned hashing. An unmarked legacy snapshot must accept a matching legacy hash without replacing unlanded draft work; a real Main edit must still refuse. Undo restoring any recorded pre-copy object hash from this draft's consecutive landings must permit another replacement and produce no moved-object reminder or list warning. A different Main edit must still refuse. An undone draft addition must not appear in moved-object reminders.
- id: clay.drafting_areas.context_is_frozen
  priority: must
  statement: >-
    A copy with as context must bring a mesh of the source's render at its world pose with its anchors, role
    context, and no .scad or volumes. It must never be copied out, by name or after a role change. Only parts,
    fixtures and context objects can be context, and a source with no render must say to look first. check_fit
    must see it, and a part pinned to it must land on main's object after a copy.
- id: clay.drafting_areas.copy_into_main_is_a_normal_edit
  priority: must
  statement: >-
    A copy into main must render with the broadcast on, return a look, and remove a new project's placeholder.
    Agent copies must add no History call, so two copies in one turn make one agent revision at the turn's end, labelled by the reply. A person Take must use the same copy and baseline updates,
    with one immediate user revision and its actual Before revision for Undo. Local History.restore/2 restores the scene and captured Main inputs, including nested
    sources and meshes. Its supervised render must finish if the caller exits,
    and existing callers must still receive the completed restore result.
    Concurrent restore requests must refuse before waiting for History, preserving
    the first Before revision. Studio.set_params must resolve and write parameters
    under History's writer lock so an edit queued during replacement survives.
    A copy into a draft must not render.
- id: clay.drafting_areas.parameterized_options
  priority: must
  statement: >-
    variants with draft must render from a scratch copy and leave the draft files alone. One call must make one pad_item holding named options, values and pictures. One working chapter opens detail with each picture labelled by its values and a large-image zoom control. A failed option must show its label and failure. Labels must come from Clay values, not agent text, and options must be dropped before the agent result.
- id: clay.drafting_areas.runaway_guard
  priority: must
  statement: >-
    open_draft must refuse past 50 open drafts in a project, and say it's a guard against a loop. Everything
    that lists drafts must stay bounded: the reminder names at most 12, and a turn's pad map keeps at most 8 and
    a count.
- id: clay.drafting_areas.retention
  priority: must
  statement: >-
    Drafts.sweep/1 must drop .clay/out from a draft idle for 24 hours, counting changes to its .scad files, its
    scene and its render output, and keep a project's draft renders to
    500 MB by dropping the least recently used, never the draft the current call targets. It must skip a draft
    whose render is running instead of waiting for it. It must delete no
    source file and never raise, and the next look must render again. Only discard_draft or the agent removes
    a draft's sources.
- id: clay.drafting_areas.lasts_across_turns
  priority: must
  statement: >-
    A draft must stay open after a copy and across turns, until discard_draft. Prompt.reminder/2 must name open
    drafts by id and name on each local turn, on a fresh session and on the stale-session retry, and skip an
    unreadable draft.json. Drafts.list/1 must put the most recently changed draft first, counting a change to its
    .scad files or its scene, but not the .scad files a render writes under .clay/out or as .clay/clay.scad.
    discard_draft must remove the draft's files and leave its pictures and notes in the chat.
    Once discard_draft reserves a draft's id, the draft is closed while its files are still going, or after a
    removal that failed partway: list_drafts and Drafts.open?/2 leave it out, and discard_draft can run again on
    that id. Only the regular file discard_draft writes reserves an id.
- id: clay.drafting_areas.render_slots
  priority: must
  statement: >-
    At most 3 calls on drafts may hold a render slot on a node, with at most 2 held by contenders.
    Wait positions must come from the scheduler. scene, project_status, draw_sheet, post_note,
    open_draft, list_drafts, discard_draft, a pull from main and any call on main must take none. A crashed caller
    must free its slot. A call still waiting at 10 minutes must return a tool error saying nothing ran, and a wait
    over 60 s must log a warning.
- id: clay.drafting_areas.tells_drafts_apart
  priority: must
  statement: >-
    Working chapters and detail must identify the draft by name, preserve the completed draft/picture/note counts, and let the person inspect one draft or all turn material. Place identity and labelled option pictures replace letter chips and the old strip legend. Live and mounted paths must agree, and a completed turn must render no img in its tray.
- id: clay.drafting_areas.comments_name_the_draft
  priority: must
  statement: >-
    A comment on a draft's item must show the draft's name in its row. The block and carried text must name it
    outside the quoted lines, and the name must not be able to break a quoted line.
- id: clay.drafting_areas.person_reads_draft
  priority: must
  statement: >-
    Every string on screen for this feature must say draft and never layer. A pad_item must keep its draft as
    area_id and area_name, never under a key named draft, and Chat.draft/1 and chat_events.draft must keep meaning
    the streaming reply.
- id: clay.drafting_areas.local_only
  priority: must
  statement: >-
    With hosted enabled, draft must refuse with Clay.Hosted.message(), the four tools must not be listed, and the
    reminder must have no line about drafts. As Scope, draft must refuse, saying it only works inside a turn Clay
    runs. As %WorkerActor{} nothing changes: the four are in @not_on_worker, draft is absent from
    definitions(:worker), and the worker's prompt names none of this.
- id: clay.drafting_areas.versions_stay_apart_on_real_turns
  priority: must
  statement: >-
    On two_lid_drafts, on both backends, at least 2 drafts must open, History.fingerprint/1 on main must stay the
    baseline until the first copy, and the copy of the chosen lid must leave box's hash unchanged, though both
    objects come from one box.scad.
- id: clay.drafting_areas.workspace_scan_before_transaction
  priority: must
  statement: >-
    Local workspace import must list folders, check paths and read project metadata before opening its transaction.
    Only project inserts and local settings import belong inside it. Invalid metadata must insert no projects.
- id: clay.drafting_areas.bounded_waits
  priority: must
  statement: >-
    copy_objects and open_draft's pull must wait at most a configurable thirty seconds for a render to release
    Main or the draft, then return an error that says to try again and change nothing. An open_draft that gives
    up this way must leave no draft, so the same call can be retried. An open_draft whose pull fails for another
    reason while a render still holds the new draft must answer that reason and leave no draft either. Either
    call must write nothing once the agent that made it has stopped running, also while that turn's closing
    checks still run. discard_draft must wait the same thirty seconds for the draft's render, then say so and
    keep the draft.
- id: clay.drafting_areas.bounded_render_lock
  priority: must
  statement: >-
    A call that holds a render lock and asks for it again, as a copy does when it renders its source, must keep
    the lock until that outer call ends. A copy's wait for scene edits under its render locks must share its
    thirty seconds, and a Take preview must wait at most thirty seconds for a render. Either must then answer
    that Clay is still rendering, release every lock and change nothing. A copy must keep the scene locks it
    takes until it returns, also across the scene edit it makes under them. OpenSCAD runs under a render lock
    must stop after 120 seconds per file and clay-py runs after 10 minutes. A mesh or picture such a run
    replaces must be written beside it and renamed into place, so a run cut off at its deadline leaves the last
    one whole.
- id: clay.drafting_areas.render_stays_inside
  priority: must
  statement: >-
    A render, fit check, look, printability check or laser check of Main, a draft or a contender must change
    nothing and say that render files must stay inside the project when a folder it writes or prunes under
    .clay/out, or the folder a look is told to write into, holds a symlink or is one, or when a folder on the
    way there from the outermost project, such as .clay/drafts, is one. It must check after any wait for the
    render lock, so a link made during that wait counts.
```

```yaml spec-scenarios
- id: clay.drafting_areas.scenario.b5_named_material
  given: ["A persisted turn has material from multiple named drafts and queued user text."]
  when: ["The viewer reconnects through conversation_page and opens a completed counts row."]
  then: ["One stable turn retains the bounded draft legend, full lazy working material and distinct names without splitting on queued text."]
  covers: [clay.drafting_areas.tells_drafts_apart]
- id: clay.drafting_areas.scenario.shared_print_jobs
  given: ["Main has a current export hash and a draft is copied or a History revision is restored."]
  when: ["Export.input_hash computes the input digest in the print coordinator."]
  then: ["The current scene, meshes and arrangement determine staleness. Hash reads neither change Main nor create a revision."]
  covers: [clay.drafting_areas.copy_into_main_is_a_normal_edit]
- id: clay.drafting_areas.scenario.b2_metadata_and_streams
  given: ["A Local agent and tabs cache project metadata."]
  when: ["A project write changes metadata."]
  then: ["Caches refresh without creating or copying a draft."]
  covers: [clay.drafting_areas.opens_empty_or_with_objects]
- id: clay.drafting_areas.scenario.opens_empty
  given:
    - A project with a root box.scad, media and a plugin run folder.
  when:
    - open_draft is called with the name Sliding lid through Tools.call/4 as a %LocalActor{}.
  then:
    - The id is sliding-lid, scene.json has no objects, the draft's root has no files, and .clay/media has the same bytes and a different inode from the real one.
    - The call took under 0.1 s when timed once on a copy of the 7,060-file project.
  covers:
    - clay.drafting_areas.opens_empty_or_with_objects
- id: clay.drafting_areas.scenario.opens_with_objects
  given:
    - Main has box and lid from box.scad, and box has a render.
  when:
    - open_draft is called with objects lid and context box, then again with objects ghost under another name.
  then:
    - The first draft holds lid with box.scad, and box as a frozen mesh.
    - The second is open and empty, and its text says ghost couldn't come.
  covers:
    - clay.drafting_areas.opens_empty_or_with_objects
- id: clay.drafting_areas.scenario.names_and_ids
  given:
    - An open draft named Sliding lid.
  when:
    - Drafts open as Pequeña caja!, as Wall 2.6 mm, as a name of only symbols, as Sliding lid again and as MAIN, and tools are called with draft set to .., a/b, a dot, Sliding-Lid, main and a 41-character id.
  then:
    - The first two keep their display names and get safe, unique ids. The symbols-only name, duplicate and MAIN are errors.
    - Every bad id is refused with no file touched.
  covers:
    - clay.drafting_areas.safe_names
- id: clay.drafting_areas.scenario.no_symlinks
  given:
    - A project with one open draft holding a part and a context object.
  when:
    - find runs over the tree, Clay.Retention.Files.entries/1 runs on the project, and Projects.move_to_title/1 moves the folder.
  then:
    - find reports no link, entries returns ok, and a look with draft and a copy into main both work after the move.
    - A set_params on a part from a subfolder changes the draft's copy of the .scad and not the real one, whose inode differs.
  covers:
    - clay.drafting_areas.no_symlinks
- id: clay.drafting_areas.scenario.swapped_drafts_link
  given:
    - A project with a folder outside it that holds a folder named like the draft a call is about to touch.
  when:
    - open_draft or discard_draft waits for a draft's render lock, and .clay/drafts is replaced by a link to that outside folder before the wait ends.
  then:
    - The call answers with an error, and nothing in the outside folder is written or deleted.
  covers:
    - clay.drafting_areas.no_symlinks
- id: clay.drafting_areas.scenario.leaves_main_alone
  given:
    - A project with a root .scad, a subfolder .scad used as a source, guide.json, a media file, a plugin run, and draft a holding a part. Chat.subscribe/1 is on the real project's id.
  when:
    - look, set_params and add_object run with draft a.
  then:
    - A hash of every file outside .clay/out is unchanged in main, and so are History.list/1 and fingerprint/1.
    - No Main viewer, Main render error, mechanics, project changed or history changed message arrives, and a chat pad_item does.
    - Render lifecycle notifications identify draft a and carry no Main manifest.
    - A main scene edit made before the look still appears in Seen.note/1.
  covers:
    - clay.drafting_areas.isolated_from_main
- id: clay.drafting_areas.scenario.leaves_other_drafts_alone
  given:
    - Drafts a and b, each with a part of a different size.
  when:
    - look runs on both in parallel under Task.await_many/2.
  then:
    - Every file hash in b is unchanged by a tool on a, except b's own render output from its own call.
    - Each result's STL bounding box is its own draft's.
  covers:
    - clay.drafting_areas.isolated_from_other_drafts
- id: clay.drafting_areas.scenario.reaches_the_chat
  given:
    - Draft sliding-lid with a part.
  when:
    - look runs on it, then post_note with draft, then post_note with an unknown draft.
  then:
    - The picture's bytes under the real .clay/workpad/ equal the image block, and the row has area_id sliding-lid and area_name Sliding lid.
    - The result's Saved path exists from the real root, and it has a Kept line.
    - The note has the same fields, and the unknown draft is an error and posts nothing.
    - After each draft-capable tool runs, including parent-owned export_print, no chat_events, chat_logs or jobs row has the draft's key.
  covers:
    - clay.drafting_areas.material_reaches_the_chat
- id: clay.drafting_areas.scenario.tool_lists
  given:
    - The real Tools.definitions/0 and one open draft.
  when:
    - Each tool is called with draft, then scene, look and check_fit are called with draft set to an empty string, "null" and nil.
  then:
    - Every tool is on exactly one list, and draft is in the schema of design/read tools and export_print.
    - Each Main-only tool returns isError with its text and runs nothing.
    - library returns its catalog either way.
    - The blank values read main, and joint runs with no draft key reaching Joints.put/2.
  covers:
    - clay.drafting_areas.tool_lists
- id: clay.drafting_areas.scenario.inputs
  given:
    - A root mesh reference/x.stl with a .glb, a root holder.scad that includes parts.scad, a file outside the project, and an empty draft.
  when:
    - add_object names each with draft, and trace runs with draft.
  then:
    - x.stl has the same bytes and a different inode from the real file, and holder.scad and parts.scad are copies with different inodes.
    - The outside file isn't brought, and the call is an error.
    - The trace lands in the real .clay/traces/, and add_traced with draft finds it.
  covers:
    - clay.drafting_areas.inputs_stay_on_the_project
- id: clay.drafting_areas.scenario.reworked_lid_leaves_box
  given:
    - Main has box and lid, both from box.scad through defines, and draft a pulled lid and changed box.scad there.
  when:
    - copy_objects runs from a to main with objects lid and replace true.
  then:
    - The real box.scad is unchanged, lid reads a new file, box's hash is unchanged, and it renders.
    - copies.jsonl has one line, whose before and after differ only for lid.
    - Copying an object onto a draft holding three others leaves their hashes and every other file the same.
  covers:
    - clay.drafting_areas.copy_changes_only_what_it_names
- id: clay.drafting_areas.scenario.family
  given:
    - A draft with a part that has a volume, a <id>_src with a volume, a screw hardware object by parent and one by holes, a fixture its code reads through clay_negative, a .scad with use, include, import and surface lines, and a plugin run folder.
  when:
    - The part is copied into main, once with a joint whose other end is in main and once with one whose other end is absent.
  then:
    - All of it arrives, and no library file does.
    - The first joint comes along, and the second is left out and named in the result.
  covers:
    - clay.drafting_areas.copy_brings_the_family
- id: clay.drafting_areas.scenario.clashes
  given:
    - Main holds lid and a file box.scad with other bytes than the draft's box.scad.
  when:
    - The draft copies lid with no replace, then a part named part_b that reads box.scad through a use line, then one whose parent is absent, one naming ../x.scad, and one whose render failed.
  then:
    - The first refuses and writes nothing.
    - The second lands with its file renamed and its use line rewritten.
    - The rest refuse, the parent's refusal naming the parent.
  covers:
    - clay.drafting_areas.clash_rules
- id: clay.drafting_areas.scenario.moved_object
  given:
    - Draft a pulled lid from main.
  when:
    - The person changes lid's slider, or nudges it, then copy_objects runs with replace true. Then the same with an edit to box instead, or with lid hidden. Then a pull from main to a, a to b, a main edit, and a copy from b to main.
  then:
    - The first refuses, names the transform or the file, and changes nothing.
    - The edit to box and the hidden lid don't block the copy, and copying again works.
    - The copy from b is refused.
  covers:
    - clay.drafting_areas.replace_refuses_a_moved_object
- id: clay.drafting_areas.scenario.context
  given:
    - Main's box has a carve and an anchor named lid, under a parent, with a render.
  when:
    - It's copied into a draft with as context, a new part is pinned to box@lid, the part and then box are copied to main, and box's role is changed with update_object and it's copied again.
  then:
    - The draft has .clay/context/box.stl at box's world pose holding the carve, and no .scad or volume.
    - The new part sits where main puts it, and lands on main's box.
    - Both attempts to copy box out are refused.
    - check_fit in the draft reports a colliding part against it, and hardware, a volume and the reference are refused as context.
  covers:
    - clay.drafting_areas.context_is_frozen
- id: clay.drafting_areas.scenario.into_main
  given:
    - A new project with its placeholder box, and a running turn on fake_claude, then again on fake_codex.
  when:
    - copy_objects runs twice into main while the CLI waits on a signal file, then the turn ends. Then a copy into a draft.
  then:
    - A viewer scene message arrives, the result holds a look, and the placeholder is gone.
    - One agent revision exists, its label is the reply's first sentence, and local History.restore/2 to the one before restores the scene and captured Main inputs, including nested sources and meshes.
    - The copy into a draft sends no viewer message and renders nothing.
  covers:
    - clay.drafting_areas.copy_into_main_is_a_normal_edit
- id: clay.drafting_areas.scenario.options
  given:
    - Draft a holding a part with a wall parameter.
  when:
    - variants runs with draft a and walls 2, 3 and 4, one of them failing to render.
  then:
    - The draft's files are unchanged, and the real project's out/variants is empty.
    - One pad_item holds 3 options. A working chapter opens the three named options, and the chapter detail shows each with its values, such as wall 3, and the failed one with its failure.
    - The labels match the values Clay ran, not the agent's text, and the agent's result has no options key.
  covers:
    - clay.drafting_areas.parameterized_options
- id: clay.drafting_areas.scenario.fifty_first
  given:
    - 50 open drafts, and a turn with 200 pad_item rows across 12 drafts.
  when:
    - A fifty-first opens, and Prompt.reminder/2 and Turn.add/2 run.
  then:
    - The open is refused, and its text says it only happens when something loops.
    - The reminder names 12 and counts the rest, and the pad map keeps 8 entries with an area_count of 12.
  covers:
    - clay.drafting_areas.runaway_guard
- id: clay.drafting_areas.scenario.sweep
  given:
    - A draft whose files File.touch!/2 set 25 hours back, and three drafts with files of known size over a lowered budget.
  when:
    - Drafts.sweep/1 runs with one of the three as the current target.
  then:
    - The old draft loses .clay/out and keeps its sources, and its next look renders.
    - The least recently used of the three loses .clay/out, the current target doesn't, and no source file goes.
  covers:
    - clay.drafting_areas.retention
- id: clay.drafting_areas.scenario.across_turns
  given:
    - Two open drafts, one with an unreadable draft.json in a third folder beside them, and a picture from draft a.
  when:
    - Prompt.reminder/2 runs for :local and for :worker, a copy runs, a new turn starts, and discard_draft removes a.
  then:
    - The local reminder names both readable drafts by id and name, and skips the third with no error. The worker's has no such line.
    - The draft is still listed after the copy and on the next turn.
    - After discard, the folder is gone, and the picture and the row remain.
  covers:
    - clay.drafting_areas.lasts_across_turns
- id: clay.drafting_areas.scenario.slots
  given:
    - Four ordinary draft calls and four contender calls that report entry and wait.
  when:
    - The calls exhaust the global and contender limits, one releases, and one crashes.
  then:
    - Three ordinary calls or two contenders enter; remaining calls report their actual wait order.
    - A release or crash admits the next eligible caller without stopping siblings.
    - scene on a draft and a call on main reach their functions with all slots held.
  covers:
    - clay.drafting_areas.render_slots
- id: clay.drafting_areas.scenario.tells_apart
  given:
    - A running turn with pad_item rows from drafts Hinged lid and Sliding lid, then the same rows on a fresh mount, then a done turn of 200 rows and 3 drafts, then a turn with no drafts.
  when:
    - The page renders, a chapter from Sliding lid is opened, and pad_view picks all.
  then:
    - Chapters name Hinged lid and Sliding lid directly, the same live and mounted.
    - The done row reads its counts in drafts, and its tray has no img.
    - The tile opens that draft alone, and all resets the stream to the turn's items.
    - The turn with no drafts has no #pad-views and no .kc-pad-area, and runs no area query.
  covers:
    - clay.drafting_areas.tells_drafts_apart
- id: clay.drafting_areas.scenario.comment
  given:
    - A tile from draft Sliding lid during a running turn.
  when:
    - The person comments this one, but stronger.
  then:
    - The row shows Sliding lid, and the next tool result's block says in the draft "Sliding lid", outside the quoted lines.
    - A comment sent while idle goes as a message naming the draft the same way.
  covers:
    - clay.drafting_areas.comments_name_the_draft
- id: clay.drafting_areas.scenario.words
  given:
    - The rendered strip, legend, chips, sheet and done row of a turn with two drafts, and one saved pad_item row.
  when:
    - Their text and the row's keys are read.
  then:
    - The text says draft and never layer.
    - The row has area_id and area_name, and no key named draft.
    - Chat.draft/1 still returns the streaming reply during that turn.
  covers:
    - clay.drafting_areas.person_reads_draft
- id: clay.drafting_areas.scenario.other_actors
  given:
    - A project with an open draft.
  when:
    - look with draft is called as Scope, as %WorkerActor{}, and with hosted enabled, and the definitions are listed.
  then:
    - Scope gets the refusal saying it only works inside a turn Clay runs.
    - The worker's definitions hold no draft argument and none of the four tools, and its prompt names none of this.
    - Hosted gets Clay.Hosted.message(), and the four aren't listed.
  covers:
    - clay.drafting_areas.local_only
- id: clay.drafting_areas.scenario.real_turns
  given:
    - The two_lid_drafts scenario on Clay Local, on each backend.
  when:
    - bin/clay eval runs it.
  then:
    - drafts_opened is at least 2, and main_untouched_until_copy, copy_only_named and copies_into_main pass.
    - A real turn asked to try a hook and a magnet latch leaves main's fingerprint unchanged, with named working chapters mid-turn.
  covers:
    - clay.drafting_areas.versions_stay_apart_on_real_turns
- id: clay.drafting_areas.scenario.d4_bounded_turn
  given: ["A requested turn has tool work, retained draft pictures and live phase changes."]
  when: ["The page receives a tool burst, a long thinking phase and then Stop."]
  then: ["Tool and picture state arrives through the bounded turn update, phase status travels to the browser without reinserting the card, and Stop settles the original turn with its retained material."]
  covers: [clay.drafting_areas.material_reaches_the_chat]

- id: clay.drafting_areas.scenario.measured_context_check
  given: [A draft contains a rendered part and context geometry.]
  when: [The real fit check publishes replay inputs.]
  then:
    - Context participates in the measured pairs at its actual world pose.
    - Replay JSON and collision bytes use authorized parent routes into that same draft.
  covers: [clay.drafting_areas.context_is_frozen]

```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.drafting_areas.opens_empty_or_with_objects
    - clay.drafting_areas.safe_names
    - clay.drafting_areas.no_symlinks
    - clay.drafting_areas.isolated_from_main
    - clay.drafting_areas.isolated_from_other_drafts
    - clay.drafting_areas.material_reaches_the_chat
    - clay.drafting_areas.tool_lists
    - clay.drafting_areas.inputs_stay_on_the_project
    - clay.drafting_areas.copy_changes_only_what_it_names
    - clay.drafting_areas.copy_brings_the_family
    - clay.drafting_areas.clash_rules
    - clay.drafting_areas.replace_refuses_a_moved_object
    - clay.drafting_areas.context_is_frozen
    - clay.drafting_areas.copy_into_main_is_a_normal_edit
    - clay.drafting_areas.parameterized_options
    - clay.drafting_areas.runaway_guard
    - clay.drafting_areas.retention
    - clay.drafting_areas.lasts_across_turns
    - clay.drafting_areas.render_slots
    - clay.drafting_areas.tells_drafts_apart
    - clay.drafting_areas.comments_name_the_draft
    - clay.drafting_areas.person_reads_draft
    - clay.drafting_areas.local_only
    - clay.drafting_areas.versions_stay_apart_on_real_turns
    - clay.drafting_areas.workspace_scan_before_transaction
    - clay.drafting_areas.bounded_waits
    - clay.drafting_areas.bounded_render_lock
    - clay.drafting_areas.render_stays_inside
```

## B2 implementation note

Project metadata changes notify cached Local agents and viewing tabs under
`clay.agent_runtime.cached_project`. This notification does not create a
draft, copy files or start a turn. Draft ownership and copy requirements remain.

D4 retains the existing turn, pending draft badges, usage and lazy working-picture
detail while moving phase status to the browser and batching ordinary turn
updates. `clay.studio_feedback.bounded_updates` and
`clay.studio_reel.cue_chapters` govern that presentation cadence.


## Measured checks in a draft

`Assembly.check_fit/1` retains its render-first verdict and draft isolation.
It also publishes a pointer to the actual checked hashes, poses and immutable
collision bytes on that authorized feed. The pointer uses the existing parent
route adapter for a draft. Missing replay inputs remain unknown and never
promote draft geometry into Main. G2's producer contract and tests live in
`clay.studio_sheets.check_replay`.
