# Drafting area: pictures and check results

Every picture a Clay tool gives the agent during a local turn appears beside the
turn the moment it's taken, with the result of each check.

## Intent

The person waiting on a turn sees what the agent sees. The drafting area holds
working material. It isn't the scene, Objects, undo or History, and nothing in it is
a saved design. Internal names say `workpad` and `pad`, since `chat_events.draft`
and `Clay.Chat.draft/1` already mean a reply still streaming.

```yaml spec-meta
id: clay.drafting_pictures
kind: workflow
status: draft
summary: A local turn's tool pictures and check results appear beside it as they happen and outlive look pruning.
surface:
  - lib/clay/workpad.ex
  - lib/clay/chat.ex
  - lib/clay/agent.ex
  - lib/clay/mcp/parity.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/mcp/tool_group.ex
  - lib/clay/mcp/tools/mechanics.ex
  - lib/clay_web/components/ui/activity.ex
  - lib/clay_web/live/chat/turn.ex
  - lib/clay_web/live/chat/pad.ex
  - lib/clay_web/live/chat_components.ex
  - lib/clay_web/live/project/chat_panel.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay_web/live/design_live.ex
  - lib/clay_web/live/design/chat_examples.ex
  - assets/css/chat.css
  - assets/css/ui.css
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.drawing_becomes_the_part
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.turns_are_broadcasts
  - clay.decision.floating_chat_shell
  - clay.decision.drafting_area_records_at_the_tool_layer
  - clay.decision.drafting_area_stays_out_of_the_design
  - clay.decision.printability_belongs_to_render
```

```yaml spec-requirements
- id: clay.drafting_pictures.recorded_on_take
  priority: must
  statement: >-
    Any image block a Clay tool returns to a local turn's agent must be saved under
    .clay/workpad/ from the block's own bytes and appended as one pad_item chat entry
    per tool call, saved and broadcast before the tool's result is returned. A tool
    added later must be covered with no per-tool change. Picture filenames must include
    the OS time in milliseconds, a unique positive integer and the block index, so
    parallel calls cannot overwrite each other. Tools in @unrecorded, which
    already put their picture in the chat, must not record it twice. Local sheet
    and check studio cues must reference the saved working picture only after
    that picture and its pad_item exist. Cue publication must create no duplicate
    pad_item or additional design revision. A structured sheet cue may also reference the original agent PNG, its title, and its structured data after those files exist. This cue does not replace the durable working picture or add another pad_item, and active turns keep their live step list open above the working tray.
- id: clay.drafting_pictures.turn_only
  priority: must
  statement: >-
    Only a %LocalActor{}, the project token Clay gives its own CLI, may record. A
    desktop client on the global token, eval scoring, a hosted worker and a hosted
    session must record nothing, and each must get a result of the same shape as
    before this feature, with no :check key.
- id: clay.drafting_pictures.outlives_looks
  priority: must
  statement: >-
    A recorded picture must stay available after .clay/out/looks prunes to 40 and when
    joint_<id>.png or overview.png is overwritten, because the copy holds the bytes the
    agent saw. .clay/workpad/ keeps the newest 1000 PNG, JPG, JPEG and WebP pictures per project. A missing file
    must draw a muted glyph tile and an empty state in chapter detail, never a broken
    image, and the row's text and badge must still show.
- id: clay.drafting_pictures.check_badges
  priority: must
  statement: >-
    check_fit, check_assembly and printability must carry a result badge built from
    their structured results, never by parsing result text. Labels follow the plan:
    "3 errors, 4 warnings", "2 collisions, 1 tight fit, 1 standing proud", "3 print
    issues", "All clear", "Prints as it is". A successful printability check at a nonzero
    Euler rotation must use "Prints in checked pose", based on the report's structured rotation,
    and must not label the untested original pose as printing as it is. check_fit with no pairs and any tool error
    get no badge. A check with no picture is a row with its badge and no pictures.
- id: clay.drafting_pictures.never_costs_result
  priority: must
  statement: >-
    A failure while recording, such as an unwritable .clay/workpad, must log a warning
    and leave the agent's result intact. Cleanup must ignore unrelated filenames, and a
    prune failure must not prevent the item from being saved or broadcast.
- id: clay.drafting_pictures.not_the_design
  priority: must
  statement: >-
    A pad_item must create no revision and must not change History.fingerprint/1. A
    turn of only looks saves no version. Chat.export/1 must leave pad kinds out of
    .clay/chat.jsonl, and no pad kind may change a revision label or a reply count.
- id: clay.drafting_pictures.one_turn_line
  priority: must
  statement: >-
    A pad_item must join the running activity line and never end it. A page mounted from
    the log and a page following live entries must show the same chat-activity id and the
    same tiles. Persisted turn boundaries must retain that identity across queued
    messages and replies. Late pictures after Stop must join the original closed
    card. An idle pad_item with no prior turn must create a closed card, never
    a stuck running line.
- id: clay.drafting_pictures.bounded_page
  priority: must
  statement: >-
    Live working chapters must draw at most six chips and a +N control from a fixed-size turn map. A completed turn must render one counts row with no img, no File.stat and no picture path sent to the client. Chapter detail must load items lazily from the log into a reset stream, keep no item list in socket assigns and preserve every item of a 200-item old turn. The PNG Drafting area modal must be removed while image zoom remains available.
- id: clay.drafting_pictures.appears_unprompted
  priority: must
  statement: >-
    Working chapter chips must appear without a person action when a turn produces its first item; a turn without items shows nothing new. Every chapter must support tap or click, with nothing reachable only by hover.
```

```yaml spec-scenarios
- id: clay.drafting_pictures.scenario.h4_preservation
  given: ["A draft has retained chat pictures and is selected for discard."]
  when: ["The person discards it and receives a later Local tool result."]
  then: ["Chat pictures remain retained; neither discard nor the landing notice rewrites picture paths or turn identity."]
  covers: [clay.drafting_pictures.outlives_looks]
- id: clay.drafting_pictures.scenario.real_tool_path
  given:
    - A project with a colliding scene and a project token from Clay.MCP.Auth.token!/1.
  when:
    - POST /mcp/<slug> calls look, check_fit, check_assembly and printability through ClayWeb.MCPController.
  then:
    - Four pad_item rows exist, and each saved file's bytes equal the result's image block.
    - Every check carries its structured badge, including check_assembly and printability.
    - The check_fit row's badge has tone fail and names the collision count.
    - The rows were broadcast before the HTTP response returned.
  covers:
    - clay.drafting_pictures.recorded_on_take
    - clay.drafting_pictures.check_badges
- id: clay.drafting_pictures.scenario.other_callers
  given:
    - A colliding scene whose check_fit produces a check badge.
  when:
    - check_fit is called as the local Scope, then as a %WorkerActor{}.
  then:
    - No pad_item is appended for either, and neither result has a check key.
    - Hosted project pages refuse pad_open, pad_pick and pad_close through the existing event guard.
  covers:
    - clay.drafting_pictures.turn_only
- id: clay.drafting_pictures.scenario.prune_and_overwrite
  given:
    - A recorded look, and a joint picture recorded before the joint is redrawn.
  when:
    - The looks directory reaches 41 PNGs, one real look invokes pruning, and joint_<id>.png is overwritten.
  then:
    - The early tile still loads, and the joint tile shows the picture the agent first saw.
    - With 1001 workpad pictures, the oldest is pruned, and its tile draws the muted glyph.
  covers:
    - clay.drafting_pictures.outlives_looks
- id: clay.drafting_pictures.scenario.recording_fails
  given:
    - .clay/workpad cannot be written.
  when:
    - The agent calls a tool that returns a picture.
  then:
    - The result is byte-identical to the working case, a warning is logged, and no row is added.
    - An unrelated filename does not stop pruning or recording, and a cleanup failure keeps the row.
  covers:
    - clay.drafting_pictures.never_costs_result
- id: clay.drafting_pictures.scenario.only_looks
  given:
    - A turn that only looks and takes notes.
  when:
    - The turn ends, and Chat.export/1 runs.
  then:
    - No revision is saved, History.fingerprint/1 is unchanged, and the export holds no pad kind.
  covers:
    - clay.drafting_pictures.not_the_design
- id: clay.drafting_pictures.scenario.two_paths_agree
  given:
    - A running turn fed tool, narration and pad_item entries through {:chat, entry}.
  when:
    - The same rows are mounted fresh from the log, and one pad_item later arrives while idle.
  then:
    - Both pages show the same chat-activity id and the same chapters.
    - The late pad_item appears in a closed turn, and no second running line opens.
  covers:
    - clay.drafting_pictures.one_turn_line
- id: clay.drafting_pictures.scenario.long_done_turn
  given:
    - A done turn with 200 pad_item rows.
  when:
    - The page mounts, and the person opens the row.
  then:
    - "pad-row exists, and .k-activity-tray holds no img."
    - The chapter detail shows the items from a reset stream, with no list in assigns.
    - Opening a second completed turn replaces the first turn's items.
    - The selected item's time uses the viewer's offset through ClayWeb.LocalTime.
    - Selecting a tool call with several pictures shows each picture with its own enlarge control.
  covers:
    - clay.drafting_pictures.bounded_page
- id: clay.drafting_pictures.scenario.first_picture
  given:
    - A running turn with no pad_item yet, on a page at 390 by 844.
  when:
    - The first pad_item arrives.
  then:
    - A named working chapter appears with no action by the person, and a tap opens nonmodal chapter detail.
  covers:
    - clay.drafting_pictures.appears_unprompted
- id: clay.drafting_pictures.scenario.d4_bounded_turn
  given: ["A requested turn has tool work, retained draft pictures and live phase changes."]
  when: ["The page receives a tool burst, a long thinking phase and then Stop."]
  then: ["Tool and picture state arrives through the bounded turn update, phase status travels to the browser without reinserting the card, and Stop settles the original turn with its retained material."]
  covers: [clay.drafting_pictures.one_turn_line]

```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.drafting_pictures.recorded_on_take
    - clay.drafting_pictures.turn_only
    - clay.drafting_pictures.outlives_looks
    - clay.drafting_pictures.check_badges
    - clay.drafting_pictures.never_costs_result
    - clay.drafting_pictures.not_the_design
    - clay.drafting_pictures.one_turn_line
    - clay.drafting_pictures.bounded_page
    - clay.drafting_pictures.appears_unprompted
```

Local sheet and check cues publish after Workpad saves their picture and pad_item.
The returned MCP result and existing picture retention rules remain authoritative.
Studio cue transport adds no picture or design revision.

D4 retains the existing turn, pending draft badges, usage and lazy working-picture
detail while moving phase status to the browser and batching ordinary turn
updates. `clay.studio_feedback.bounded_updates` and
`clay.studio_reel.cue_chapters` govern that presentation cadence.
