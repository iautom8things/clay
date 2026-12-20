# Model and effort per project

The person opens model and effort beside the Talk composer on every viewport. Backend rows remain in the project menu. The next
turn uses that choice. Defaults belong to the CLI.

```yaml spec-meta
id: clay.model_choice
kind: workflow
status: draft
summary: Each local project keeps model and effort choices per backend, and turns use and record them.
surface:
  - lib/clay/agent/catalog.ex
  - lib/clay/agent/claude.ex
  - lib/clay/agent/codex.ex
  - lib/clay/agent/grok.ex
  - lib/clay/agent/grok/catalog.ex
  - lib/clay/agent/handoff.ex
  - lib/clay/agent/usage.ex
  - lib/clay/agent.ex
  - lib/clay/eval/turn.ex
  - config/config.exs
  - lib/clay/project.ex
  - lib/clay/projects.ex
  - lib/clay/projects/record.ex
  - lib/clay_web/live/project/header.ex
  - lib/clay_web/live/project/talk.ex
  - lib/clay_web/live/project/live/conversation.ex
  - lib/clay_web/live/project_live.ex
decisions:
  - clay.decision.print_any_feed
  - clay.decision.floating_chat_shell
  - clay.decision.bounded_live_work
```

```yaml spec-requirements
- id: clay.model_choice.catalog
  priority: must
  statement: >-
    Codex must read visible models, labels, reasoning levels and provider default
    from app-server model/list, cached per CODEX_HOME for three minutes. A failed
    probe or malformed model list must use a fixed fallback. A configured profile
    must leave the provider default unnamed, and a configured effort must take
    precedence over the provider's default effort. Claude must offer Opus 5.5,
    Sonnet 5.5, Fable 5.2, Fable 5.1 and Haiku 5.5 with low through max effort.
    Antigravity and Grok must delegate to their own catalog modules. Grok must
    discover models and per-model reasoning efforts from ACP initialize with a
    fixed fallback. An explicit safely formed model ID must never silently fall
    back to Default even when unlisted in the current catalog; malformed values
    and unsupported efforts must drop safely without raising. Effort must remain
    selectable even when Model is Default.
- id: clay.model_choice.project
  priority: must
  statement: >-
    The Agent menu must keep backend rows alongside Quick download and 1-click
    New conversation items, and the project header status line must
    keep the violet draft dot and cyan live dot clear of model controls. Talk must
    offer one obvious Agent, model and effort chip in the composer footer, including
    on phone and proposal follow-ups, opening a unified sheet that lets the person
    switch harness, model and effort without using the menu. Effort must remain
    visible even when Model is Default. Switching mid-turn must show Running vs Next
    turn and offer Use next turn and Interrupt and switch, while keeping a clean
    switch divider in Talk.
    A backend menu push must put pending feedback on its visible Menu trigger.
    Slicer progress on the Print trigger must preserve the current backend,
    model and effort.
    Model must start with Default and effort must have a default reset. Choices
    must survive reload in Postgres, stay out of project.json and remain separate
    for each project and backend. A forged project.json value must have no effect.
    Invalid events must change no setting and return a plain error. A change
    must write a status naming the choice, and say next turn when running.
    The model form must ignore automatic recovery. Repeating the current model
    must preserve effort, and repeating any current choice must write no setting
    or status. A change must refresh the backend, model and effort in every tab,
    and live catalog discovery updates for Codex, Antigravity and Grok must
    refresh open pickers.
    The sheet must space its content fields apart. The menu detail must use the
    model name without backend or effort. The choice entry must remain reachable while jobs run. Hosted must hide and refuse these controls.
- id: clay.model_choice.commands
  priority: must
  statement: >-
    New and resumed local turns must receive the chosen model and effort.
    Claude CLI uses --model and --effort; its SDK transport uses model and effort
    options. Codex exec uses -m and model_reasoning_effort config; app-server
    uses the thread and turn protocol parameters. Antigravity and Grok ACP use
    session/set_config_option for model and thought_level or reasoning_effort.
    Eval overrides must win.
    Hosted must ignore stored choices.
    Small-model calls must keep their existing model and effort.
    A resumed local Claude turn with no chosen model must select default through
    its transport, so the conversation stops using a previously selected model.
    Switching harnesses or recovering a stale session must carry a budgeted
    structured conversation handoff from chat_events (goal, recent turns,
    design revision, drafts, open items and attachments) into the new or returning
    session without nesting or losing context.
    Hosted must not gain a local model override, and an eval model override
    must still win.
- id: clay.model_choice.usage
  priority: must
  statement: >-
    Usage rows and chat statuses must record requested harness, model and effort,
    passed CLI/protocol arguments, and runtime-reported model and effort separately,
    preserving the turn-start snapshot even if the person changes settings before it ends.
    A Claude turn's model must then follow its init frame (clay.agent_runtime.resolved_model).
    Null must mean an unresolved CLI default. Codex must resolve model and effort from
    the active CODEX_HOME's config.toml beneath project choices and eval
    overrides. Usage must follow the built command even if that config changes
    before collection begins. The rate map must price Sol, Astra, Terra and
    Luna independently. Unknown defaults and models without a rate row must
    report cost unavailable instead of using Sol's rates. Default picker
    options must name readable model and effort defaults. Claude's must ignore
    the person's settings.json and follow clay.agent_runtime.isolation.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.model_choice.catalog
    - clay.model_choice.project
    - clay.model_choice.commands
    - clay.model_choice.usage
```

The menu label width and the header chip beside an activity pill need browser
checks on Clay Local, which run after the merge.

## B2 implementation note

The project page resolves catalog, labels and effective choice before
rendering, then reuses them until a project metadata write or catalog
notification invalidates the cache. B2 registers this behavior in
`clay.studio_feedback.hot_path_reads`. Turn admission still reads the
current project and applies all backend, model and effort rules above.

```yaml spec-scenarios
- id: clay.model_choice.scenario.c3_source
  given: ["The project header displays a saved local model and effort."]
  when: ["Print becomes reachable for an empty Main or an owned draft, then a header attachment downloads."]
  then: ["The existing model controls still show the saved choice and keep their explicit destination. Download links keep the LiveView connected so the model destination remains usable after the native download."]
  covers: [clay.model_choice.project]

- id: clay.model_choice.scenario.b2_metadata_and_streams
  given: ["Two tabs show cached model and effort data."]
  when: ["A project choice write or catalog notification arrives."]
  then: ["Both tabs refresh choices before rendering and reuse them on job and draft updates."]
  covers: [clay.model_choice.catalog]
```

## B4 shell registration

B4 moves the effective choice entry beside the Talk composer on desktop and phone. The existing sheet, persistence and hosted refusals remain.

C3 keeps model and effort destinations unchanged in the shared header while making Print reachable before the first landing and for explicit draft sources.
