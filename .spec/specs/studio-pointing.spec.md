# Point to comment

Owned mesh anchors through the existing comment receipt protocol.

H3 registers the prepared requirements and tests their production callers. The
subject stays draft until it is verified on an installed Clay Local. Evidence from
an isolated development server does not establish behavior on Clay Local.

```yaml spec-meta
id: clay.studio_pointing
kind: workflow
status: draft
summary: "Owned mesh anchors through the existing comment receipt protocol."
surface:
  - assets/js/studio/pins.js
  - lib/clay/workpad/comments.ex
  - lib/clay/agent.ex
  - lib/clay_web/live/project/live/conversation.ex
decisions:
  - clay.decision.comments_travel_in_tool_results
  - clay.decision.pins_are_comments
```

## Ownership

| Requirement | Behavior owner |
| --- | --- |
| `clay.studio_pointing.anchor` | H3 |
| `clay.studio_pointing.crop` | H3 |
| `clay.studio_pointing.delivery` | H3 |
| `clay.studio_pointing.idle` | H3 |
| `clay.studio_pointing.stale` | H3 |
| `clay.studio_pointing.recovery` | H3 |

```yaml spec-requirements
- id: clay.studio_pointing.anchor
  priority: must
  statement: "Each pin must identify owned project/feed/object/mesh hash with finite object-local point, normal and box. P, Option-click, long press and visible Point must support multi-pin composition. Server authorization must validate the actual feed/mesh, not trust client IDs."
- id: clay.studio_pointing.crop
  priority: must
  statement: "Optional pin crops must use bounded authenticated LiveView upload, at most 1024 by 1024 and 1 MB, and existing text limits. Unowned, oversized and malformed inputs must refuse."
- id: clay.studio_pointing.delivery
  priority: must
  statement: "Running pins must use the existing authenticated next-Clay-tool-result comment protocol with key/ref quoting, take-once delivery and truthful received receipts only after the CLI prints the ref. Native file tools must not claim receipt; ordinary composer messages still queue."
- id: clay.studio_pointing.idle
  priority: must
  statement: "Idle pins must remain attached until the next explicit Send and must start zero agent turns. Screened pins must pass accept_message on explicit submission. Existing idle picture/note comments retain their accept_message behavior."
- id: clay.studio_pointing.stale
  priority: must
  statement: "A pin whose mesh changed must retain its original hash and a stale label. It must never silently reattach to a new same-ID object or frame unrelated geometry. Stage receipts belong to the displayed feed; switching feeds hides unrelated receipts without deleting the durable comment or its Talk receipt."
- id: clay.studio_pointing.recovery
  priority: must
  statement: "Typed pin text and pending receipt refs must survive reconnect, Stop/crash/restart and more than 400 later chat rows. Handoff-before-death must carry forward without claiming unprinted receipt; no comments may be silently lost."
```

```yaml spec-scenarios
- id: clay.studio_pointing.scenario.option_drag
  given: ["A loaded owned part with Point mode off."]
  when: ["The person Option-drags the stage, then Option-clicks a face."]
  then: ["The drag orbits without creating a pin or changing the part. The click creates the owned face anchor and opens its comment composer."]
  covers:
    - clay.studio_pointing.anchor
- id: clay.studio_pointing.scenario.anchor
  given: ["A rotated object and a same-ID foreign feed exist."]
  when: ["The person points at the owned face and submits a forged foreign/hash anchor."]
  then: ["The valid local normal maps correctly and the forged anchor refuses without delivery."]
  covers:
    - clay.studio_pointing.anchor
- id: clay.studio_pointing.scenario.crop
  given: ["A valid crop, an oversized crop and a foreign upload are submitted."]
  when: ["The server validates the pin upload."]
  then: ["Only the bounded owned crop is retained and no private file URL crosses ownership."]
  covers:
    - clay.studio_pointing.crop
- id: clay.studio_pointing.scenario.delivery
  given: ["Concurrent Clay tools race for one pending pin and the CLI later prints its ref."]
  when: ["The pin is handed off and then acknowledged."]
  then: ["It is consumed once, remains pending until actual acknowledgement and only then reads received."]
  covers:
    - clay.studio_pointing.delivery
- id: clay.studio_pointing.scenario.idle
  given: ["The agent is idle or the project is screened."]
  when: ["The person creates a pin, waits, then explicitly submits."]
  then: ["No unasked turn starts; submission uses screening and the existing message path."]
  covers:
    - clay.studio_pointing.idle
- id: clay.studio_pointing.scenario.stale
  given: ["A pin targets a latch before its mesh is replaced."]
  when: ["The person inspects or submits the pin after replacement."]
  then: ["The original anchor stays labelled stale and its old point is not claimed on the new latch."]
  covers:
    - clay.studio_pointing.stale
- id: clay.studio_pointing.scenario.recovery
  given: ["A handed-off pin is pending when the CLI dies and its row falls beyond 400 newer rows."]
  when: ["The page and agent restart."]
  then: ["Text and receipt state recover and the pending comment remains deliverable without false received state."]
  covers:
    - clay.studio_pointing.recovery
```

## Verification plan

The block below declares coverage owed by the owners. It creates no test binding.
Add literal requirement tags only to tests that assert these outcomes and call
production code. Ancora executes none of the browser, Python or operator checks.
The listed child checks and their real artifacts remain required.

- H3: named ExUnit/browser; concurrent tools consume once, handoff-before-death carried, old pending receipt beyond 400 rows survives restart, forged feed/hash/crop refuses, world/local normal under rotation correct, idle causes zero agent starts. Real Claude/Codex next-result receipt and design response. Cadence: trust/recovery tests iteration, real handoff final.
  Named check paths: `test/clay/workpad/comments_test.exs`, `test/clay/studio/pins_test.exs`, `assets/viewer-test/pins-check.js`.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_pointing.anchor
    - clay.studio_pointing.crop
    - clay.studio_pointing.delivery
    - clay.studio_pointing.idle
    - clay.studio_pointing.stale
    - clay.studio_pointing.recovery
```
