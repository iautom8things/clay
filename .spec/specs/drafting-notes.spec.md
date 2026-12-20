# Drafting area: working notes

The agent posts what it measured, decided, assumed or found wrong, one line at a time,
while it works. The final reply stays at two sentences.

## Intent

Claude's CLI reports thinking token counts only, so Clay can't show the reasoning. The
agent has to publish what matters. A note is a tool call, so it doesn't conflict with
"no text between tool calls", and it isn't the reply.

```yaml spec-meta
id: clay.drafting_notes
kind: workflow
status: draft
summary: A local turn's agent posts one-line measurements, decisions, assumptions and problems to the drafting area.
surface:
  - lib/clay/mcp/tools/workpad.ex
  - lib/clay/mcp/tools.ex
  - lib/clay/agent.ex
  - lib/clay/agent/prompt.ex
  - lib/clay/workpad.ex
  - lib/clay/chat.ex
  - lib/clay_web/live/chat/turn.ex
  - lib/clay_web/live/chat/pad.ex
  - lib/clay/eval/run.ex
  - lib/clay/eval/scenario.ex
  - lib/clay/eval/score.ex
  - lib/clay/eval/talk.ex
  - lib/clay/eval/turn.ex
  - priv/eval/vial_case_drafted.json
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.drafting_area_stays_out_of_the_design
  - clay.decision.draft_cues_reach_the_page
```

```yaml spec-requirements
- id: clay.drafting_notes.post_note_contract
  priority: must
  statement: >-
    post_note must take kind (measurement, decision, assumption or problem), text of at
    most 200 characters and an optional project-relative image. Success must append one
    pad_item and return exactly "Posted.". Text over 200 characters, empty text, an unknown
    kind or an image that isn't a regular file of an allowed extension under the project
    must be a tool error that says what to fix and posts nothing. The image must be copied
    into .clay/workpad/, since looks are pruned. Neither the source nor the destination
    may traverse a symlink outside the project. An optional anchor must name an
    object in the selected owned Main or draft feed, with an optional local mm
    point of three numbers. Invalid or foreign-feed anchors must post nothing.
    The saved pad_item and note cue must preserve that validated anchor.
- id: clay.drafting_notes.local_turn_only
  priority: must
  statement: >-
    post_note must work only for a %LocalActor{}. Any other local actor must get a refusal
    that says so. With hosted enabled the tool must refuse, must not be listed, and must be
    in @not_on_worker, so a hosted worker's tool list and prompt stay as they were.
- id: clay.drafting_notes.bounded
  priority: must
  statement: >-
    The tool must post at most 30 notes between two user entries. A later call must return
    the text "Not posted: this turn already has 30 notes. Keep working." with no tool error,
    so a looping model can't fill the log. The count covers every published row since the
    latest user entry, even when more than 400 other rows follow the notes. A draw_sheet
    picture and its structured sheet cue must not consume this note count.
- id: clay.drafting_notes.not_a_step
  priority: must
  statement: >-
    A post_note call must add no tool chat entry, no Show log row and no live phase, and must
    give the narrator nothing. Turn.phrase/2 must return nil for it. It must not mark the scene
    as seen, and a note must not repeat as a narration line from this path.
- id: clay.drafting_notes.reply_rule_kept
  priority: must
  statement: >-
    The local system prompt and reminder must encourage brief natural progress notes as the agent works,
    tell the agent when to post_note (including anchored notes on 3D parts), and keep the concise final
    reply rule: two sentences, under 40 words. Reply checks (reply_words_max, reply_sentences_max) that
    passed before this feature must still pass. The worker's system prompt and reminder must not name post_note.
- id: clay.drafting_notes.useful_volume
  priority: must
  statement: >-
    On the vial_case_drafted eval, the first scripted message must post 2 to 12 notes and any
    later tweak at most 1, on both backends, scored by notes_posted and notes_on_tweaks_max.
    The four-turn Eval scripts must preserve note totals across question continuations
    when sheet and file-write calls occur in the same turns. Eval.Turn must retain
    the note calls without counting them as tool errors or progress narration. Successful notes
    count equally on Main and inside an exact, consistent draft-context frame. Framed errors,
    cap responses and malformed frames must not count as posted notes.
- id: clay.drafting_notes.visible_in_strip
  priority: must
  statement: >-
    A note must appear in a working chapter chip with its kind and text, in nonmodal chapter detail with its full text and optional picture, and in the completed row count. A problem note must count toward the problems. A missing picture must preserve the note text and a clear missing-picture state.
```

```yaml spec-scenarios
- id: clay.drafting_notes.scenario.h4_preservation
  given: ["A person Take has queued a landing notice."]
  when: ["The next Local tool posts a note."]
  then: ["The note remains a retained drafting item with its original metadata, alongside the separate landing notice."]
  covers: [clay.drafting_notes.post_note_contract]
- id: clay.drafting_notes.scenario.contract
  given:
    - A %LocalActor{} on a project with a look saved at .clay/out/looks.
  when:
    - post_note is called with kind measurement, a 40 character text and that look's path.
    - It is called again with 201 characters, then with kind guess, then with image ../secret.png.
  then:
    - The first returns "Posted." and appends one pad_item with a picture copied under .clay/workpad/.
    - Each of the others is a tool error, and no further row is added.
    - PNG, JPG, JPEG and WebP copies keep their bytes and extension after the source changes.
    - Traversal rejects an outside picture that exists. A directory, missing file, unsupported format and unreadable destination also post nothing.
    - A linked or blocked workpad destination returns the plain folder requirement. A failed save from took still logs and preserves the tool result.
    - Empty, whitespace-only, multiline and non-text notes are rejected. Exactly 200 characters posts.
  covers:
    - clay.drafting_notes.post_note_contract
- id: clay.drafting_notes.scenario.other_actors
  given:
    - The local Scope, then hosted enabled.
  when:
    - post_note is called, and definitions/0 and worker_profile/0 are read.
  then:
    - Both calls refuse and post nothing.
    - With hosted enabled the tool isn't listed, and the worker's list never holds it.
  covers:
    - clay.drafting_notes.local_turn_only
- id: clay.drafting_notes.scenario.cap
  given:
    - A turn that has posted 30 notes.
  when:
    - The agent calls post_note a 31st time, and a new user message later starts a turn.
  then:
    - The 31st returns the "Not posted" text with isError false, and no row is added.
    - The first note of the new turn posts.
    - Concurrent calls cannot exceed 30. Other chat kinds and malformed note fields neither reset nor increase the count.
    - Another project's newer user row and notes neither reset nor increase this project's count.
  covers:
    - clay.drafting_notes.bounded
- id: clay.drafting_notes.scenario.fake_clis
  given:
    - The real Clay.Agent, with fake_claude and fake_codex emitting post_note calls with ids and successful, capped or invalid results.
  when:
    - Each turn runs, with a long narrator gap so its notes stay queued.
  then:
    - No tool chat entry exists for post_note, and the narrator's state holds no note from it.
    - No live phase names post_note, including Claude's complete streamed input block. The next block's phase and input still arrive.
    - Every note result stays out of the narrator by its tool id and preserves hush. Other tool results still arrive, even if their text is Posted.
    - Parallel open tool ids remain tracked. A successful real note tool appends its pad_item without changing an existing seen baseline; scene advances that baseline.
    - A note call with no id does not consume the next tool's id or hide that tool's result. Both backends exercise this malformed call.
  covers:
    - clay.drafting_notes.not_a_step
- id: clay.drafting_notes.scenario.prompts
  given:
    - The local and worker variants of the prompt.
  when:
    - system/2 and reminder/2 are rendered for each.
  then:
    - The local text names post_note with anchor support, encourages brief natural progress notes, and still says two sentences for the final reply.
    - The worker text encourages brief progress notes, keeps two sentences for the final reply, and doesn't name post_note.
  covers:
    - clay.drafting_notes.reply_rule_kept
- id: clay.drafting_notes.scenario.real_design_turn
  given:
    - The vial_case_drafted scenario on Clay Local, on each backend.
  when:
    - bin/clay eval runs it, then living_hinge_box and tape_on_cleat.
  then:
    - notes_posted, notes_on_tweaks_max and the reply checks pass on the first scenario.
    - reply_words and tool_errors on the other two are no worse than their last result under eval/results/.
    - The loader rejects invalid note ranges or tweak counts. The scorer counts only successful Posted. results and groups question answers and guard follow-ups with their scripted message.
  covers:
    - clay.drafting_notes.useful_volume
    - clay.drafting_notes.reply_rule_kept
- id: clay.drafting_notes.scenario.note_tile
  given:
    - A pad_item with a note, one note of kind problem, and one whose picture was removed.
  when:
    - The turn renders live, then done.
  then:
    - Each shows a pad-tile with its text, the chapter detail shows it large, and the done row counts 3 notes and 1 problem.
    - A note with a picture still shows its kind's glyph. An unexpected item timestamp leaves its text usable and its time empty.
  covers:
    - clay.drafting_notes.visible_in_strip
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.drafting_notes.post_note_contract
    - clay.drafting_notes.local_turn_only
    - clay.drafting_notes.bounded
    - clay.drafting_notes.not_a_step
    - clay.drafting_notes.reply_rule_kept
    - clay.drafting_notes.useful_volume
    - clay.drafting_notes.visible_in_strip
```

## G1 shared tool dispatch

The shared Workpad.run/3 entry point also publishes structured sheet data.
post_note retains its 30-note cap, one-line validation, owned-object anchors,
optional copied picture and durable pad_item. Sheet publication creates no note.
