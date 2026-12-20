# Agent runtimes

Clay drives Claude Code and Codex one turn at a time. What each CLI reports
about itself decides what the chat says: the model that ran, who pays, the
plan window and whether Clay's tools loaded. Clay never shows a guess where
the CLI gave the answer, and never calls an estimate a bill.

```yaml spec-meta
id: clay.agent_runtime
kind: workflow
status: draft
summary: Turns record what the CLI reports about the model, the payer and the plan, stop when Clay's tools didn't load, and run Claude without the person's own settings.
surface:
  - lib/clay/agent/backend.ex
  - lib/clay/agent/claude.ex
  - lib/clay/agent/codex.ex
  - lib/clay/agent/codex/app_server.ex
  - lib/clay/agent/codex/turn.ex
  - lib/clay/agent/codex/chatgpt_plan.ex
  - lib/clay_web/live/projects_live.ex
  - lib/clay/agent/usage.ex
  - lib/clay/agent/catalog.ex
  - lib/clay/agent.ex
  - lib/clay/agent/prompt.ex
  - lib/clay/cli.ex
  - lib/clay/mcp/progress.ex
  - lib/clay/mcp/tools/export.ex
  - lib/clay/mcp/tools/plugins.ex
  - lib/clay_web/controllers/mcp_controller.ex
  - lib/clay/projects.ex
  - lib/clay/process.ex
  - priv/process/supervise.py
  - lib/clay/eval/turn.ex
  - lib/clay/agent/launch.ex
  - priv/agent/claude_sdk/turn.mjs
  - bin/clay
  - lib/clay_web/live/chat_components.ex
  - lib/clay_web/live/chat/turn.ex
  - lib/clay_web/live/project_live.ex
  - assets/css/chat.css
  - lib/clay_web/live/chat/composer.ex
  - lib/clay_web/abuse_protection.ex
  - lib/clay_web/live/project/comparison.ex
  - lib/clay_web/live/project/header.ex
  - lib/clay_web/live/project/chat_panel.ex
decisions:
  - clay.decision.print_usage_polish
  - clay.decision.cue_chapters_and_checked_targets
  - clay.decision.print_any_feed
  - clay.decision.shared_print_jobs
  - clay.decision.floating_chat_shell
  - clay.decision.checks_advise_never_block
  - clay.decision.clay_never_starts_unasked_turns
  - clay.decision.drafts_wait_without_follow_ups
  - clay.decision.bounded_live_work
```

```yaml spec-requirements
- id: clay.agent_runtime.cached_project
  priority: must
  statement: >-
    The Local agent must retain project metadata for streamed deltas instead of
    reading Projects per delta. Project writes and project change notifications
    must invalidate that cache before subsequent deltas use it. Normal turn
    admission must continue to read the current project settings. Decoded CLI
    tool failures must emit tool_failed alongside tool_closed so concurrent tool
    calls report pass/fail status in the open running step list, composer send
    must clear active typing focus state, and the place header must display the
    violet agent dot and cyan live dot while running.
- id: clay.agent_runtime.codex_turn
  priority: must
  statement: >-
    codex_transport must default to exec and dev must select app_server.
    Hosted and packaged builds must retain exec. Each app-server turn must run
    under the existing supervisor with stdin open, initialize as Clay without
    experimental APIs, start or resume the saved exec thread ID, and send the
    prompt, image paths, chosen model and effort through turn/start. The turn
    protocol must be a pure function of state and decoded frames, shared by chat,
    Compare and eval replays. It must stream text, retain tool facts, name the
    resolved model and reroutes, and record payer and plan data when available.
    The turn's tokens must equal its last thread total minus its start total,
    using a resumed snapshot before active-turn usage or the saved baseline.
    Duplicate snapshots must not add tokens. Missing or invalid totals or
    baselines must stay unknown. Clay must not send the prompt or save a new
    session until its required MCP server reports ready. Failed startup must
    report Clay's tools didn't load. The existing named Clay permission profile
    must remain selected, with approval policy never and no legacy sandbox
    request override that clears that profile. Unsupported server requests must
    get a JSON-RPC error with the same ID. Runtime failures must use structured
    codexErrorInfo. Only rejected thread/resume replies may use the existing
    stale-session check, dropping a missing saved ID and retrying once fresh.
    Cleanup must close the old input before starting that retry. Stop must send
    turn/interrupt and keep subsequent
    usage and interrupted completion. A turn must flush stdin, close the child's
    input and read through its normal exit after completion, with bounded
    startup, shutdown and signal fallbacks. Missing or old CLIs and early exits
    must give repair steps and the explicit exec rollback. Supervisor deadline
    and I/O limit exits must report their cause without a Codex update message.
    Late protocol timers must preserve the agent's idle shutdown timeout.
    Reasoning fragments must not become notes; completed summaries must remain.
    The update idle check
    must still see a running Codex turn. Replay tests must consume redacted real
    0.166.0 streams without a process; integration tests must cover chat, Stop,
    evals and Compare through that handler.
    Proposals must load the person's hooks, plugins, Apps, notify commands and
    MCP servers as any turn does, with Clay's server in one nested mcp_servers
    table, without dotted mcp_servers keys. Their private temp
    folder and named permission profile must still protect parent and sibling
    files. The profile must open the network. User config and execpolicy rules
    still apply; unsupported exec-only flags must never be passed to app-server.
- id: clay.agent_runtime.codex_probe
  priority: must
  statement: >-
    Local development must initialize codex app-server as Clay without experimental
    APIs, read the account, rate limits and model list, and close the connection
    without starting a thread or turn. It must reject server requests and return
    errors for a missing binary or timeout. An error reply for rate limits must not
    discard the account or model list. Cache results per CODEX_HOME for three
    minutes, return a pending result immediately on a cold cache, and serve stale
    data during one supervised refresh per home. Turns and page loads must not wait
    for a probe. Each Codex turn starts a background refresh and saves the latest
    available cached plan window and payer with the usage row. Prefer a turn's
    reported payer and window before an older cached probe. ChatGPT accounts
    mean plan payer and API-key accounts mean API-key payer. Prefer a weekly
    window when one is available. Unknown accounts must not invent a payer.
    Settings must show the account
    type and plan or sign-in steps when the probe finishes.
    Hosted and packaged Clay must keep their existing paths.
- id: clay.agent_runtime.claude_init
  priority: must
  statement: >-
    Claude's init frame must yield the session, the model id with any context
    suffix such as [1m] removed, the payer and the capability list. An
    apiKeySource of "none" says no API key paid: Clay must record it as a
    plan, although Claude Code also reports "none" for bearer tokens, Bedrock
    and Vertex. Any other string must mean an API key, and a missing one an
    unknown payer. A model id that isn't a safe id
    and capabilities that aren't a list of strings must drop. The result frame
    must list every modelUsage key as the models the turn billed. Malformed
    values must never raise.
- id: clay.agent_runtime.resolved_model
  priority: must
  statement: >-
    A Claude usage row and its line must name the model init reported, not the
    settings guess made at turn start. Init has no effort key, so the effort
    must be the one Clay passed with --effort, the guess when the guess named
    the same model, and otherwise null. Only when neither init nor the
    settings named a model must a sole modelUsage key name it. Hosted turns
    must keep Clay as the payer.
- id: clay.agent_runtime.plan_window
  priority: must
  statement: >-
    A rate_limit_event must become a plan window of source, label, the
    vendor's window name, percent used from 0 to 100 and the reset time, read
    from the top level or from unifiedWindows under rateLimitType. An event
    without a numeric utilization between 0 and 10 or without a rateLimitType
    must yield no window, and an unreadable reset time must leave it nil. The
    row must keep the last window of the turn. Other workers may add a window
    through Usage.put_plan/2 in the same shape. An event with isUsingOverage
    true or rateLimitType overage means Claude extra usage pays, which is real
    money: the payer must become extra_usage for the rest of the turn, and the
    overage limit must yield no plan window.
- id: clay.agent_runtime.usage_line
  priority: must
  statement: >-
    A turn card must retain the usage line and disclosure in live and logged views.
    On a plan the usage line must read like "Claude plan · 7-day window 4%
    used, resets Nov 10 · API equivalent $0.11." Token counts stay behind the existing closed disclosure. Unknown payer, window, reset or price must be labelled unknown. The visible
    API equivalent must round to cents. The existing disclosure labelled
    "API-equivalent estimate, not billed" must retain the precise estimate and
    its pricing source. With an API key
    as payer the line must name the API key and estimated cost, with token detail under Usage details,
    and with extra usage it must show the dollars as billed to Claude extra
    usage, with token detail under Usage details. An
    unknown payer, as on rows from before payers or when the Codex account is
    unavailable, may show
    API-equivalent dollars without claiming whether they were billed. Its
    disclosure must say "API-equivalent estimate". Missing or invalid prices
    must show no API-equivalent figure. Unpriced Antigravity rows must retain
    their tokens without a dollar figure. A plan with no window must
    still be named. A reset within a day of the turn must read as a time. The
    window must read the same from an id such as seven_day or five_hour, a
    word such as weekly, or the words "weekly window". A forged row must
    render without raising.
- id: clay.agent_runtime.tools_required
  priority: must
  statement: >-
    A Claude init that lists the clay server as failed, needs-auth or
    disabled, or lists servers without clay, must stop that attempt as soon as
    init reports Clay's server didn't connect, post a Clay status, drop any
    saved session for the backend and retry once fresh. If the retry also
    fails to connect Clay's tools, the turn must stop with "Clay's tools didn't
    load" and a hint to send the message again, and must keep no new session.
    Pending and a missing list must not stop it. Local Codex 0.166.0 turns must
    pass mcp_servers.clay.required=true, and its stderr line saying required
    MCP servers failed to initialize must stop the turn with the same message
    in place of a bare exit status. Hosted and packaged Codex run 0.160.0 and
    must not gain the flag. Eval turns must stop the same way with no calls or
    replies.
- id: clay.agent_runtime.stop
  priority: must
  statement: >-
    Local Stop must settle the UI immediately by unregistering the cancelled turn ID (so late MCP and draft writes from that turn ID are rejected), emitting turn_stopped (never turn_completed across all local backends including Antigravity and unreleased Claude SDK turns), broadcasting idle without waiting on slow process teardown, and running process teardown asynchronously with a bounded deadline.
    For Claude CLI and Codex exec, Stop sends SIGINT to the CLI process group, then TERM and KILL if it does not exit.
    Codex app-server must receive turn/interrupt and keep reading through interrupted completion before closing stdin.
    Antigravity must retain TERM shutdown and clean up its native descendants.
    Plain Stop must never automatically restart work from queued or unconsumed steering messages; unsent messages remain editable and cancellable for the person.
    Clay reads terminal usage during teardown before recording the stopped turn and uses any Codex cumulative snapshot as the next baseline.
    A stopped Claude turn keeps the greater per-category count from its result and summed message snapshots; if snapshots exceed the result, it must not use the reported cumulative cost.
    Pictures and check results arriving after Stop must update the stopped activity instead of creating an extra card.
    Live and reloaded chat must retain its original duration, status, usage and pictures, including pictures that arrive after reload.
    A subsequent started request must have its own persisted activity identity.
    Queued requests must not split the original activity. Legacy logs without
    boundaries keep the tool/narration fallback for a new activity after Stop.
- id: clay.agent_runtime.identity
  priority: must
  statement: >-
    Claude turns deny interactive permission prompts and identify the client as clay followed by its application version.
- id: clay.agent_runtime.isolation
  priority: must
  statement: >-
    Every Claude turn, proposal and eval must load the person's settings sources
    as their own runs do, passing no --setting-sources or --strict-mcp-config on
    CLI and settingSources user, project and local on SDK, so their hooks,
    CLAUDE.md, plugins, skills, permission rules, MCP servers and auto memory
    apply. Init listing MCP servers besides Clay's must not stop the turn.
    Clay's own settings must still be passed through the selected transport, and the
    claude.ai sign-in must keep working. A usage row must record whether the
    CLI chose the model: no model flag, or --model default on a resume, but
    not a new conversation with ANTHROPIC_MODEL set, which runs that model.
    Claude's Default in the picker, proposals
    and usage guesses must name the model init reported on the project's last
    such turn, then the CLI's default alias, and must never read the person's
    settings.json. Its effort must be CLAUDE_CODE_EFFORT_LEVEL or the model's
    built-in effort.
- id: clay.agent_runtime.web_reads
  priority: must
  statement: >-
    Agents on Clay Local must read the web, while hosted turns must not allow
    WebFetch or WebSearch. A Claude turn on Clay Local must allow WebFetch and
    WebSearch without asking, in --allowedTools on :cli and in owner-mode :sdk,
    so a sub-agent it starts may use them too; hosted Claude turns must omit
    WebFetch and WebSearch from allowed tools. Clay Local's system prompt must
    instruct the agent to fetch a pasted URL or named product first, save its
    key image into .clay/media/, and show it with show_image. Codex turns on
    Clay Local must not disable web search, the ChatGPT plan route included.
- id: clay.agent_runtime.mcp_timeout
  priority: must
  statement: >-
    Claude's generated clay MCP server configuration must set a per-server
    timeout of 900000 ms (matching MCP_TOOL_TIMEOUT and CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT)
    on both :cli and :sdk transports so long tools do not abort at Claude Code's
    300 s idle limit. When a tools/call client accepts text/event-stream and
    supplies params._meta.progressToken, ClayWeb.MCPController must stream
    notifications/progress SSE events (stage updates forwarded through
    Clay.MCP.Progress from long tools such as export_print and plugin_run, plus
    periodic heartbeats) before sending the final JSON-RPC response; requests
    without SSE acceptance or a progressToken must retain plain JSON responses.
- id: clay.agent_runtime.stdout_guard
  priority: must
  statement: >-
    Supervised agent streams (agent_stream: true in Clay.Process and
    Clay.Agent.Launch) must exclude bounded inline base64 image payloads from
    the runaway stdout byte count so picture-heavy turns exceeding 64 MiB stay
    alive and exit 0, while runaway non-image output floods and unterminated
    oversized image strings still stop with exit status 125.
- id: clay.agent_runtime.cli_json_events
  priority: must
  statement: >-
    clay-py event emission (py/src/clay_py/events.py) must sanitize non-finite
    floats (NaN, Inf, -Inf, including numpy scalars and arrays) to null and
    serialize with allow_nan=False so helper output is always valid JSON. When
    a helper exits without a valid done or error event after emitting an
    undecodable {"event": ...} line, Clay.Cli must report that the result was
    not valid JSON with up to its first 200 characters instead of a bare
    without-a-result error.
- id: clay.agent_runtime.claude_sdk_launch
  priority: must
  statement: >-
    With claude_transport :sdk, a local Claude turn must run priv/agent/claude_sdk/turn.mjs under node with the SDK
    options and the one user message on its first stdin line: the person's claude as the executable, settingSources user,
    project and local, permissionMode default, Clay's MCP server with the bearer token read from the environment beside
    the person's own servers, AskUserQuestion disallowed because nobody answers it mid-turn, Clay's instructions appended
    to the claude_code preset, the session to resume, and the sandbox. The token must not appear in the options. The
    environment must be the one :cli uses, with CLAUDE_CODE_ENTRYPOINT unset and auto memory left on. Hosted and packaged Clay must stay on claude -p. Commands that bring no input lines
    must keep stdin on /dev/null. The sidecar must forward every SDK message unchanged, and its last line must arrive
    whole however large it is.
- id: clay.agent_runtime.claude_sdk_effort
  priority: must
  statement: >-
    An SDK turn must name the effort the picker shows: the chosen effort, or the default model's. The model must follow
    the :cli rule: the chosen model, "default" on a resume, otherwise none.
- id: clay.agent_runtime.claude_sdk_missing
  priority: must
  statement: >-
    A missing node or a missing installed SDK must fail the turn with a message that says how to fix it, with no
    silent fallback to claude -p.
- id: clay.agent_runtime.claude_sdk_settings_guard
  priority: must
  statement: >-
    The user message must reach Claude only after the settings Claude reports loaded hold the sandbox Clay passed:
    no settings errors, the sandbox on, shell auto-approval off, every Main path and the root *.scad denied, and the
    proposal's write block when passed. Otherwise the turn must stop before any model call and say why.
- id: clay.agent_runtime.claude_sdk_stop
  priority: must
  statement: >-
    Stop on an SDK turn must ask the SDK to interrupt and continue reading asynchronously during bounded teardown, recording the usage of
    the result that follows. If the turn hasn't ended after the grace, Clay must escalate with SIGINT/TERM/KILL. Unreleased SDK turns must also set stopping so they emit turn_stopped and never turn_completed. A line to a process
    that has already exited must give :closed and never crash the agent.
- id: clay.agent_runtime.claude_sdk_resume
  priority: must
  statement: >-
    An SDK turn must resume the stored session. When Claude no longer has it, Clay must drop it and start one fresh
    turn, not report a settings failure.
- id: clay.agent_runtime.claude_sdk_eval
  priority: must
  statement: >-
    An eval turn must run Claude through the same launcher, settings check and canUseTool answers as the app.
- id: clay.agent_runtime.claude_sdk_lines
  priority: must
  statement: >-
    The decoder must read the sidecar's canUseTool requests, settings reports and errors, and the CLI's background
    task list. A subagent's lines, those with a parent_tool_use_id, must give tool activity only, with no text,
    stream delta or usage. An init that lists any MCP server besides clay must stop the turn.
- id: clay.agent_runtime.claude_sdk_background
  priority: must
  statement: >-
    The sidecar must keep the SDK's prompt open until the turn is done: a top-level result with no background task
    listed, no notification waiting for its turn and no mid-turn message the CLI hasn't listed as taken, or Stop, or
    stdin closing. A background task's notification turn
    must still be able to ask canUseTool and get Clay's answer, and Stop during the background wait must reach the
    CLI as an interrupt.
- id: clay.agent_runtime.mid_turn_input
  priority: must
  statement: >-
    A message sent while a local turn runs must reach that turn at the agent's next step when its runtime takes
    input mid-turn: Claude on the SDK transport as a user message with priority next on the sidecar's open prompt,
    and Codex on app-server through turn/steer with the running turn's id, or in turn/start's input when that hasn't
    gone yet. Clay must track real delivery states (queued, sending, accepted, declined, cancelled, started_next_turn)
    and must never claim Sent to the running turn until the runtime actually accepts or consumes the message,
    updating the UI immediately if declined or cancelled. Pending and steering messages must appear in an editable,
    cancellable queue with individual Edit, Cancel, Steer now (when steerable), and atomic Interrupt & send / Send now
    controls; queued messages must run individually without silent concatenation. A message a naturally finishing turn
    refuses or never consumes starts the next turn; after plain Stop, unconsumed steers and queued messages stay paused
    for the person instead of auto-restarting, and after Stop the Claude CLI must not run them. Clay's local prompt
    must tell the agent such a message comes from the person. Interrupt & send must execute as one atomic Agent
    operation that interrupts the active turn and sends the chosen message next.
- id: clay.agent_runtime.claude_results_add_up
  priority: must
  statement: >-
    A Claude process can send several results, one per turn it runs, such as the turn a background task's
    notification starts. The turn's tokens must be the sum of every result's usage, and its cost the last result's
    total_cost_usd. While background tasks run, the quiet check must not stop the turn; the turn deadline still
    applies. Only a task notification that arrives after a result waits for another turn; one that arrives while a
    turn runs, such as a foreground sub-agent's, must not keep the process open after that turn's result.
- id: clay.agent_runtime.stopping_feedback
  priority: must
  statement: >-
    A person-issued Stop must never leave the local UI blocked behind a wedged CLI: local Stop settles to idle
    immediately with Stopped feedback across tabs and reloads while process teardown runs asynchronously. On hosted
    turns, Stop marks the agent stopping and broadcasts that state once until the remote worker ends the turn, and
    repeated Stop requests must not repeat the interrupt or broadcast. The composer must show Stopping in the browser
    before acknowledgement and clear it on idle. The header must also name Stopping while stopping. Moving the effective
    model entry beside the composer, adding Quick download entries or 1-click
    New conversation to the header menu, or adding multi-file drag-and-drop and
    attached project file chips to the composer and chat panel, must preserve
    this Stop control and state.
    Talk must keep Stop reachable while a slicer runs and group older failed
    print attempts behind the latest result.
    Stopping must retain active-turn comment admission
    and comparison refresh until idle. These states must preserve the existing
    backend interruption and usage rules.
    Comparison cards must project narration, tools and turn boundaries into the
    displayed active turn, including when mounted mid-turn and during a follow-up.
    Event delivery must keep this progress current while stopping without polling
    chat history or starting another turn.
    In an empty conversation, the first thinking, narration or tool activity must
    replace welcome-heading positioning with live transcript following. Later
    progress must preserve a scrolled-up reading position and expose Jump to latest.
    An offline Stop press must show the offline notice before its encoded command
    can set data-stopping, and must send or queue no interrupt. Reconnecting while
    the turn still runs must leave Stop usable for a new press.
- id: clay.agent_runtime.turn_ends_after_reply
  priority: must
  statement: >-
    A turn must end within seconds of the agent's last reply. Once the model ends its top-level reply (Claude's
    end_turn on the stream) with no tool call open and no background task, a CLI that prints nothing more for the
    reply grace (10 seconds) must be stopped and the turn finished as done, with no error status, instead of
    waiting out the quiet limit. A request to the model or a tool call after the reply cancels the grace. The
    turn-end assembly check may hold the turn for at most 5 seconds; past that the turn ends and the check
    finishes as its visible job.
```

```yaml spec-scenarios
- id: clay.agent_runtime.scenario.c3_source
  given: ["The header has a selected backend, model and effort beside a printable source."]
  when: ["The person opens Print for Main or a draft and downloads an attachment from the header."]
  then: ["The selected runtime controls keep their values and Print creates only the requested parent-scoped job. The attachment link declares download so Phoenix keeps the project connected and its runtime controls available."]
  covers: [clay.agent_runtime.resolved_model]

- id: clay.agent_runtime.scenario.shared_print_jobs
  given: ["A print executor owns supervised commands while an ordinary agent command has no print-job owner."]
  when: ["Print is cancelled and its command ignores TERM."]
  then: ["The print supervisor kills and reaps the command group. Ordinary command supervision keeps its existing limits and stop behavior."]
  covers: [clay.agent_runtime.stop]
- id: clay.agent_runtime.scenario.cached_project
  given: ["A running Local agent with cached metadata."]
  when: ["100 streamed deltas arrive, then a project write changes metadata."]
  then: ["Deltas cause no project reads and the cache reflects the write."]
  covers: [clay.agent_runtime.cached_project]
- id: clay.agent_runtime.scenario.stopping_feedback
  covers:
    - clay.agent_runtime.stopping_feedback
  given:
    - An active CLI turn waits for its result while two project tabs are open.
  when:
    - Stop is pressed, a third tab loads, and the CLI later finishes.
  then:
    - The initiating composer marks Stopping before pushing Stop.
    - All three tabs and Agent.status report stopping until the turn ends.
    - Idle clears the composers and header, and a second Stop sends no extra interrupt.
- id: clay.agent_runtime.scenario.offline_stop_retry
  covers:
    - clay.agent_runtime.stopping_feedback
  given:
    - A running turn's composer has the encoded Stop command and the socket is disconnected.
  when:
    - The person presses Stop, reconnects while the turn still runs, and presses Stop again.
  then:
    - The offline press shows Offline. Stop works when Clay reconnects. without marking Stopping or sending an interrupt.
    - Reconnection clears the notice without retrying Stop automatically.
    - The new connected press marks Stopping and pushes Stop once.
- id: clay.agent_runtime.scenario.reply_then_silence
  given: ["A Claude turn ran a subagent, asked with ask_user and wrote its reply, then printed neither its result nor exited."]
  when: ["The reply grace passes."]
  then: ["Clay stops the CLI and ends the turn as done, with no error status, so the next queued message can start."]
  covers: [clay.agent_runtime.turn_ends_after_reply]
- id: clay.agent_runtime.scenario.slow_turn_end_check
  given: ["A turn ends on an assembly whose Main check takes a minute."]
  when: ["The guard hold passes."]
  then: ["The turn ends and Agent.status reads idle while the assembly check job still runs, and the job later finishes done."]
  covers: [clay.agent_runtime.turn_ends_after_reply]
- id: clay.agent_runtime.scenario.mid_turn_input
  given: ["A Claude SDK or Codex app-server turn is running a tool call."]
  when: ["The person sends a message before the turn ends, and in another turn sends one and presses Stop."]
  then: ["The first starts in sending state, reaches the runtime at its next step, and only becomes Sent to the running turn once confirmed. Plain Stop marks the unconsumed message declined and leaves it paused, editable, and cancellable without auto-restarting, and the stopped CLI never runs it."]
  covers: [clay.agent_runtime.mid_turn_input]
- id: clay.agent_runtime.scenario.d4_bounded_turn
  given: ["A requested turn has tool work, retained draft pictures and live phase changes."]
  when: ["The page receives a tool burst, a long thinking phase and then Stop."]
  then: ["Tool and picture state arrives through the bounded turn update, phase status travels to the browser without reinserting the card, and Stop settles the original turn with its retained material."]
  covers: [clay.agent_runtime.stop]
- id: clay.agent_runtime.scenario.delta_draft_stream
  given: ["A running turn streams a multi-chunk reply to a viewing project page."]
  when: ["The first chunk and subsequent chunks arrive from the agent."]
  then: ["The first chunk establishes #chat-draft-base and subsequent chunks broadcast as deltas that flush over chat:draft_delta without re-sending the cumulative reply text on every token."]
  covers: [clay.agent_runtime.stop]

```

```yaml spec-verification
- kind: tagged_tests
  covers: [clay.agent_runtime.cached_project]
- kind: tagged_tests
  covers:
    - clay.agent_runtime.codex_turn
    - clay.agent_runtime.codex_probe
    - clay.agent_runtime.claude_init
    - clay.agent_runtime.resolved_model
    - clay.agent_runtime.plan_window
    - clay.agent_runtime.usage_line
    - clay.agent_runtime.tools_required
    - clay.agent_runtime.stop
    - clay.agent_runtime.identity
    - clay.agent_runtime.isolation
    - clay.agent_runtime.web_reads
    - clay.agent_runtime.mcp_timeout
    - clay.agent_runtime.stdout_guard
    - clay.agent_runtime.cli_json_events
    - clay.agent_runtime.claude_sdk_launch
    - clay.agent_runtime.claude_sdk_effort
    - clay.agent_runtime.claude_sdk_missing
    - clay.agent_runtime.claude_sdk_settings_guard
    - clay.agent_runtime.claude_sdk_stop
    - clay.agent_runtime.claude_sdk_resume
    - clay.agent_runtime.claude_sdk_eval
    - clay.agent_runtime.claude_sdk_lines
    - clay.agent_runtime.claude_results_add_up
    - clay.agent_runtime.claude_sdk_background
    - clay.agent_runtime.stopping_feedback
    - clay.agent_runtime.turn_ends_after_reply
    - clay.agent_runtime.mid_turn_input
```

The decode tests replay frames from a real Claude Code 2.1.318 turn
(test/fixtures/agent/claude_runtime.jsonl). One real Haiku 5.5 turn at low
effort on a development server checked the line end to end. Codex's plan window and
payer come from its app-server probe.

The SDK tests run the real sidecar and the real SDK against a claude that
replays the CLI wire of real Claude Code 2.1.319 turns
(test/fixtures/agent/claude_sdk). Real Haiku 5.5 turns at low effort on a
development server, and one bin/clay eval scenario, checked it end to end.

## B4 shell registration

B4 relocates the cached effective model choice and retains Stop/Stopping and usage data. No turn admission, identity or accounting rule changes.

C3 changes only Print availability in the shared header. Backend and model controls, actor authentication and agent runtime limits retain their existing contracts. Draft export_print resolves its owned source at the parent before admitting a job, so no runtime task belongs to a hashed draft key.

D4 retains the existing turn, pending draft badges, usage and lazy working-picture
detail while moving phase status to the browser and batching ordinary turn
updates. `clay.studio_feedback.bounded_updates` and
`clay.studio_reel.cue_chapters` govern that presentation cadence.

## Speed overhaul

`Clay.Agent` broadcasts `{:chat_draft, first_chunk}` on the first delta of a
reply and `{:chat_delta, chunk}` on subsequent deltas so PubSub traffic stays
O(n) instead of O(n²). `ChatPanel` pairs `#chat-draft-base` with a colocated
`.ChatDraft` hook on `#chat-draft-stream` (`phx-update="ignore"`) to append
throttled `chat:draft_delta` chunks over the socket without re-sending the
accumulated text on every token. `Agent.published/1` and `whereis/1` look up
UUID project IDs directly in `AgentRegistry` without crashing `Projects.get!`.
