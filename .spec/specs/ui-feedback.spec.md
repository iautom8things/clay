# Feedback for every press

The component library owns pending feedback. Screens keep server flags for
work that outlasts acknowledgement. The browser answers selection before the
server confirms it.

```yaml spec-meta
id: clay.ui_feedback
kind: workflow
status: active
summary: Pending controls answer presses and selected controls respond before acknowledgement.
decisions:
  - clay.decision.print_delivery
  - clay.decision.print_any_feed
  - clay.decision.browser_feedback_before_work
  - clay.decision.floating_chat_shell
surface:
  - lib/clay_web/components/ui/button.ex
  - lib/clay_web/components/ui/menu.ex
  - lib/clay_web/components/ui/segmented.ex
  - lib/clay_web/components/ui/list.ex
  - lib/clay_web/components/ui/chip.ex
  - lib/clay_web/live/project/areas.ex
  - lib/clay_web/live/print_components.ex
  - assets/css/ui.css
  - assets/css/tokens.css
  - assets/js/press_feedback.js
```

```yaml spec-requirements
- id: clay.ui_feedback.pending_controls
  priority: must
  statement: >-
    Clickable library buttons, icon buttons, rows, chips, menu items, segments
    and toolbar buttons must render a pending style. Icon buttons must keep a
    decorative spinner slot. The shared pending rule for icon buttons, rows,
    chips, menu items, segments and composer controls must wait for the token's
    120 ms delay, dim and sweep the control, and block another pointer press.
    Loading flags on buttons, icon buttons, rows, chips and menu triggers must
    expose aria-busy and remain visible until their caller clears loading.
    Menus must pass progress attributes to their visible triggers. Slicer
    progress renews the Print indicator until updates stop or the job finishes.
    Menu pushes must target their visible trigger for loading unless the caller
    supplied another loading target. The floating shell must apply pressed and
    pending feedback to every phx-click control, including custom part hits. The
    place menu must put pending feedback on its visible place trigger, and active
    draft chips must display a violet agent dot with a cyan live indicator. Cold Print
    recovery must replace layout progress with the export job's actual state,
    keep recovery actions reachable and remove the layout spinner on completion.
- id: clay.ui_feedback.selection_before_push
  priority: must
  statement: >-
    Segmented tabs, drafting area chips and plate rows must request their ARIA
    selection in the browser before pushing their event. Acknowledgement must
    confirm or restore the server's selection. The browser must allow a later
    viewer pick, URL change or automatic draft follow to replace that selection.
```

```yaml spec-scenarios
- id: clay.ui_feedback.scenario.c4_delivery
  given: ["Print lays out plates before slicing its selected source."]
  when: ["The person presses the primary action before completion."]
  then: ["The action shows armed intent, real stages remain visible and plate selection keeps its browser-first acknowledgement."]
  covers: [clay.ui_feedback.pending_controls, clay.ui_feedback.selection_before_push]

- id: clay.ui_feedback.scenario.c3_source
  given: ["Print offers an explicit source picker and an export job."]
  when: ["The source is empty or its operational export fails."]
  then: ["The job reports its real failure and retry stays in that source; available recovery STLs remain downloadable."]
  covers: [clay.ui_feedback.pending_controls]

- id: clay.ui_feedback.scenario.pending_controls
  covers:
    - clay.ui_feedback.pending_controls
  given:
    - The library renders each clickable control with an event, and async controls with loading.
  when:
    - LiveView marks the event pending or the caller retains loading.
  then:
    - Each rendered clickable matches a pending rule and icon buttons contain a decorative spinner.
    - Async controls retain data-loading and aria-busy, and a menu push targets its trigger.
- id: clay.ui_feedback.scenario.selection_dispatch
  covers:
    - clay.ui_feedback.selection_before_push
  given:
    - A segmented control offers Chat and Objects with Objects selected.
  when:
    - Chat is chosen.
  then:
    - The browser selection command precedes the tab push and retains its value.
    - Acknowledgement paints the confirmed server selection instead of keeping an obsolete browser override.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.ui_feedback.pending_controls
    - clay.ui_feedback.selection_before_push
```

## B4 shell registration

B4 retains selection-before-push and extends pressed/pending feedback to every clickable in the shell. The place menu uses its visible title trigger for loading.

C3 keeps existing Print progress and pending feedback while adding the explicit source picker. Empty printable content explains the missing parts, and operational failures retain source-scoped STL links and retry.

C4 keeps plate selection feedback and exposes busy, ready and error delivery
states. An early press shows armed intent until the exact scoped job finishes.
