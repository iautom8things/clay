# Person takes draft work

User landing with the same copy integrity and correct Undo.

H4 implements this contract. Draft status remains until the release is observed
on Clay Local. Evidence from a development server does not establish that release.

```yaml spec-meta
id: clay.studio_landing
kind: workflow
status: draft
summary: "User landing with the same copy integrity and correct Undo."
surface:
  - lib/clay/workpad/drafts/copy.ex
  - lib/clay/studio/landing.ex
  - lib/clay_web/live/project/parts.ex
  - lib/clay/mcp/tools.ex
  - lib/clay_web/live/project/live/feeds.ex
decisions:
  - clay.decision.agent_builds_only_in_drafts
  - clay.decision.person_takes_to_main
```

## Ownership

| Requirement | Behavior owner |
| --- | --- |
| `clay.studio_landing.take` | H4 |
| `clay.studio_landing.baseline` | H4 |
| `clay.studio_landing.undo` | H4 |
| `clay.studio_landing.discard` | H4 |

```yaml spec-requirements
- id: clay.studio_landing.take
  priority: must
  statement: "take_parts must authorize the owned source and use Copy.copy/5 with an immutable preview and transitive family closure. Right-click and Parts button must expose the same action. A person Take must not count as manual camera hold and the next agent tool result must report the landing."
- id: clay.studio_landing.baseline
  priority: must
  statement: "A user Take must advance pulled/clean/Main watch baselines exactly as agent copy does. The next agent replacement must succeed on that baseline; an unrelated Main edit must still refuse overwriting. First landing and adopt-after-Undo semantics remain correct."
- id: clay.studio_landing.undo
  priority: must
  statement: "One user Take must create exactly one immediate user checkpoint/revision with Undo, unlike agent copies grouped at turn end. Consecutive landings, Undo and recopy must retain correct before states and rendered adoption."
- id: clay.studio_landing.discard
  priority: must
  statement: "draft_discard must authorize and safely remove draft work, cancel stale work and fall back to Main if selected. In-flight results must not resurrect it. Chat and replay must remain retained and foreign requests must refuse."
```

```yaml spec-scenarios
- id: clay.studio_landing.scenario.take
  given: ["A finished draft part belongs to a connected family."]
  when: ["The person previews and takes it through Parts."]
  then: ["The visible closure matches the copy and the agent learns the landing without a manual camera hold."]
  covers:
    - clay.studio_landing.take
- id: clay.studio_landing.scenario.baseline
  given: ["The person takes a draft part and later edits a different watched Main input."]
  when: ["The agent replaces once on the clean baseline, then attempts the conflicting replacement."]
  then: ["The clean replacement succeeds and the moved Main refusal preserves the unrelated edit."]
  covers:
    - clay.studio_landing.baseline
- id: clay.studio_landing.scenario.undo
  given: ["Two user landings occur before an agent turn ends."]
  when: ["The person undoes the second then recopies."]
  then: ["Each landing has one revision and Undo restores its actual prior Main rather than an unrelated later revision."]
  covers:
    - clay.studio_landing.undo
- id: clay.studio_landing.scenario.discard
  given: ["The selected draft is rendering and holds retained chat/replay."]
  when: ["The person discards it while a result is in flight."]
  then: ["The page falls back Main, stale work cannot publish and chat/replay survive."]
  covers:
    - clay.studio_landing.discard
```

## Verification plan

The block below declares coverage owed by the owners. It creates no test binding.
Add literal requirement tags only to tests that assert these outcomes and call
production code. Ancora executes none of the browser, Python or operator checks.
The listed child checks and their real artifacts remain required.

- H4: named ExUnit and existing adopt tests; person Take then agent replacement, Undo consecutive landing then recopy, unrelated Main edit refusal, joint omission, draft removed while render in flight. Walkthrough: take one finished part and Undo, then discard selected draft. Cadence: copy/race tests iteration, browser final.
  Named check paths: `test/clay/studio/landing_test.exs`, `test/clay/workpad/drafts_test.exs`.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_landing.take
    - clay.studio_landing.baseline
    - clay.studio_landing.undo
    - clay.studio_landing.discard
```
