# Director and handoff

Client camera pose with server feed and hold authority.

D3 implements the director protocol. Real backend and installed Local evidence remain
required before this draft subject becomes active.

```yaml spec-meta
id: clay.studio_director
kind: workflow
status: draft
summary: "Client camera pose with server feed and hold authority."
surface:
  - lib/clay/agent.ex
  - lib/clay_web/live/project/live/conversation.ex
  - assets/js/studio/director.js
  - assets/js/viewer
  - lib/clay_web/live/project/live/feeds.ex
decisions:
  - clay.decision.person_takes_to_main
  - clay.decision.follow_defaults_each_turn
```

## Ownership

| Requirement | Behavior owner |
| --- | --- |
| `clay.studio_director.default_each_turn` | D3 |
| `clay.studio_director.touch_holds` | D3 |
| `clay.studio_director.authority` | D3 |
| `clay.studio_director.framing` | D3 |
| `clay.studio_director.rate` | D3 |
| `clay.studio_director.captions` | D3 |
| `clay.studio_director.handoff` | D3 |
| `clay.studio_director.reduced_motion` | D3 |

```yaml spec-requirements
- id: clay.studio_director.default_each_turn
  priority: must
  statement: "Following must start by default on every asked turn, including after a previous turn was held. An open draft must be followed immediately on its first sheet, part, edit, or tool cue without waiting for a full render. Person Take must not count as a manual feed flip."
- id: clay.studio_director.touch_holds
  priority: must
  statement: "The first camera gesture must cancel director-owned motion locally before any server acknowledgement and hold through that turn until Resume, Shift-L or turn end. Repeated personal camera keys must preserve and accumulate their pending movement. There must be no timed resume. Active typing (keydown or input within the last three seconds, never a passively focused idle composer after Send) and edit/tool modes must prevent unwanted motion and server feed switches. Hovering the chat column must pause camera movement locally without blocking server-side draft following."
- id: clay.studio_director.authority
  priority: must
  statement: "The server must authorize per-page project/turn/feed and hold; the client owns pose and shots. The saved turn_start entry UUID must identify the turn on mount, live updates, recovery and cue pages; activity timestamps remain separate. Draft feeds must use draft:<id> throughout the director wire protocol, with owner-validated conversion to legacy area IDs. feed_pick, hold and release must validate identity, area_pick remains an adapter and unauthorized editing stays refused. Same-box flips preserve pose; cold feeds show loading."
- id: clay.studio_director.framing
  priority: must
  statement: "Director framing must use caption-safe targets and existing look parity, enforcing a safe minimum camera distance outside target geometry on close-up look, part and sheet shots so the camera never clips inside a part wall, and fading 3D drawing planes cleanly when the camera approaches their near field. Arriving parts, measurements, look views, anchored notes, and targeted tool cues must frame their targeted part(s) when present, falling back to the full design only when no targets are named. Viewing a draft must show a thin violet stage frame and Main's replaced parts as translucent ghosts beneath the draft's changed parts. Arriving draft parts must frame like Main parts and remain readable on a 390 by 844 phone with the panel open. show_user must report stayed/shown from server feed/hold, obey the latest scene generation and preserve errors for preset edits on drafts. Parts/Tune/Checks read models must stay feed-specific while Main assigns remain Main."
- id: clay.studio_director.rate
  priority: must
  statement: "Shots must last 900 milliseconds, moves must be at least 1.2 seconds apart and at most 16 per minute. A repeat of the shot already on stage spends no move. Count-based thinking captions must keep the scheduled 90-second hint without a new CLI frame."
- id: clay.studio_director.captions
  priority: must
  statement: "Every supported backend must produce a specific, plain caption within one second using tool, target part, and phase details without depending on the narrator, with line two naming part, step, and elapsed time. Captions and small Stop must remain legible at the bottom center without covering the target. Captions, pin controls, check status and replay controls must stack without overlapping each other or toasts. Replay must hide the live pin controls while edits are disabled."
- id: clay.studio_director.handoff
  priority: must
  statement: "Resume and Shift-L must return to the latest live target. Turn end clears hold and smoothly re-frames back to a full-model overview whenever the turn finishes while following (not manually held, even if the director did not hold ownsShot). Same-turn reconnect must restore server-validated feed/hold and tab-scoped camera, rejecting stale or foreign turn data. An empty stage must preserve the saved camera. A fresh page joining a running turn must frame its first model even without a camera cue. Draft selection must not enter the URL."
- id: clay.studio_director.reduced_motion
  priority: must
  statement: "Reduced motion must use still framing and poses without losing captions, targets, hold or Resume. Camera cues must not force animated travel. Measured check cues must retain an exact still diagnostic pose without an animation loop."
```

```yaml spec-scenarios
- id: clay.studio_director.scenario.h4_preservation
  given: ["The director follows an agent draft with no camera hold."]
  when: ["The person Takes a part."]
  then: ["The landing returns to Main without setting area_by_hand; actual camera input still owns the hold."]
  covers: [clay.studio_director.touch_holds]
- id: clay.studio_director.scenario.default_each_turn
  given: ["The person held the camera in the previous turn."]
  when: ["A new explicit turn begins and a sheet arrives."]
  then: ["Follow starts for the new turn and may frame the sheet without requiring a mesh."]
  covers:
    - clay.studio_director.default_each_turn
- id: clay.studio_director.scenario.touch_holds
  given: ["A director tween runs while hold acknowledgement is delayed."]
  when: ["The person touches the model and then types in Talk."]
  then: ["The camera stops immediately and remains still until an explicit release or turn boundary."]
  covers:
    - clay.studio_director.touch_holds
- id: clay.studio_director.scenario.authority
  given: ["A selected draft and a forged foreign feed/turn request."]
  when: ["The client switches same-box feeds and submits the forged hold."]
  then: ["Pose persists on the legitimate switch and the server rejects foreign state without mutating Main."]
  covers:
    - clay.studio_director.authority
- id: clay.studio_director.scenario.framing
  given: ["Main and a held draft share an object ID with different transforms."]
  when: ["show_user targets the draft and an old-generation target arrives."]
  then: ["The held answer says stayed and no old or Main object is substituted for the target."]
  covers:
    - clay.studio_director.framing
- id: clay.studio_director.scenario.phone_arrival
  given: ["A 390 by 844 phone has the panel covering its bottom 56 percent."]
  when: ["A 20 mm base and 10 mm fixture offset 30 mm arrive in a draft, then in Main."]
  then: ["Both frames fill at least 20 percent of viewport width and 7 percent of viewport height, inside the area clear of the Follow chip, caption and toolbar."]
  covers:
    - clay.studio_director.framing
- id: clay.studio_director.scenario.rate
  given: ["A fake clock drives a minute of cues and a long think."]
  when: ["Targets change rapidly and the think reaches 90 seconds."]
  then: ["Move counters meet all limits and the existing progress count/hint appears without camera churn."]
  covers:
    - clay.studio_director.rate
- id: clay.studio_director.scenario.captions
  given: ["Claude, Codex and configured Antigravity have no narration yet."]
  when: ["An asked turn starts."]
  then: ["Each backend shows a measured caption within one second rather than waiting for prose."]
  covers:
    - clay.studio_director.captions
- id: clay.studio_director.scenario.handoff
  given: ["A held draft disconnects while a newer target arrives."]
  when: ["The same tab reconnects and then the person chooses Resume."]
  then: ["Hold and pose survive reconnect, then Resume follows the latest generation; a new turn follows again."]
  covers:
    - clay.studio_director.handoff
- id: clay.studio_director.scenario.reduced_motion
  given: ["Reduced motion is enabled before a turn."]
  when: ["Sheet, part and check cues arrive, then the person interrupts."]
  then: ["Still targets convey progress and the same first-touch hold and release rules work."]
  covers:
    - clay.studio_director.reduced_motion
- id: clay.studio_director.scenario.coalesced_wheel_hold
  given: ["A turn is running and the person scrolls or orbits the canvas repeatedly."]
  when: ["Multiple wheel events trigger Director.hold() while already locally held."]
  then: ["The camera cancels immediately and only a single hold event is pushed to the server; Feeds defers draft directory scans to connected mounts and avoids duplicate metadata reads."]
  covers:
    - clay.studio_director.touch_holds
```

## Verification plan

The block below declares coverage owed by the owners. It creates no test binding.
Add literal requirement tags only to tests that assert these outcomes and call
production code. Ancora executes none of the browser, Python or operator checks.
The listed child checks and their real artifacts remain required.

- D3: named node/ExUnit checks and `make viewer-check CHECK=director` on desktop/phone; fake-clock rate/90 s hints, delayed hold ack cannot move camera, show_user reports stayed, same-turn reload holds, next turn follows. Walkthrough on Claude/Codex and available Antigravity: first caption <=1 s, interrupt and Resume. Cadence: protocol tests iteration, real runs final.
  Named check paths: `assets/viewer-test/director.test.mjs`, `assets/viewer-test/director-check.js`, `test/clay_web/live/area_live_test.exs`.

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.studio_director.default_each_turn
    - clay.studio_director.touch_holds
    - clay.studio_director.authority
    - clay.studio_director.framing
    - clay.studio_director.rate
    - clay.studio_director.captions
    - clay.studio_director.handoff
    - clay.studio_director.reduced_motion
```

## Speed overhaul

`Director.hold()` coalesces repeated wheel ticks while already `localHeld` so
only one `"hold"` message is sent per hold transition. `Feeds.load/1` defers
draft directory scans to connected mounts and reuses `Drafts.list/1` metadata
directly without redundant `Drafts.get/2` walks. `ModelViewer.renderDirector/0`
and `persistDirector/0` skip DOM and `sessionStorage` writes when idle or
unchanged.
