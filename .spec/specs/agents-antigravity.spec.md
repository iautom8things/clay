# Antigravity through the official ACP agent

```yaml spec-meta
id: agents.antigravity
kind: feature
status: draft
summary: An optional Antigravity backend in the Mac dev service uses Google's official ACP runtime and a private native credential profile.
surface:
  - config/runtime.exs
  - lib/clay_web/plugs/oauth_discovery.ex
  - lib/clay/agent/antigravity.ex
  - lib/clay/agent/antigravity/setup.ex
  - priv/agent/acp_turn.exs
  - test/support/fake_acp_agent
  - priv/agent/auth_browser
  - lib/clay/agent/backend.ex
  - lib/clay/agent/small_model.ex
  - lib/clay/agent/usage.ex
  - lib/clay/eval.ex
  - lib/clay/agent/narrator.ex
  - bin/clay
  - lib/clay/projects.ex
  - lib/clay_web/live/antigravity_live.ex
  - lib/clay_web/live/chat_components.ex
decisions:
  - clay.decision.floating_chat_shell
  - clay.decision.bounded_live_work
```

```yaml spec-requirements
- id: agents.antigravity.transport
  priority: must
  statement: >-
    A dependency-free Elixir adapter must initialize the official ACP process as Clay, open a session with the project cwd,
    Clay HTTP MCP and appended system instructions, set the chosen model and thought level, and prompt with text and images.
    It must prefer resume without history replay, and suppress load replay when resume is unavailable.
    It must forward prompt session updates unchanged as JSON objects, and emit session, finished message and terminal JSONL records
    for the existing Agent and Eval.Turn loops. Authentication failures, malformed frames and process death must end with a clear error.
    Stopping Agent or sending SIGTERM to the adapter must leave no native child or descendant running,
    must mark the turn stopping so it emits turn_stopped rather than turn_completed, and must run SIGTERM
    teardown asynchronously without blocking the UI.
- id: agents.antigravity.discovery
  priority: must
  statement: >-
    OAuth protected-resource, authorization-server and OpenID discovery GET requests, including paths below them,
    must receive a JSON 404 without closing the HTTP connection. Clay does not offer OAuth.
- id: agents.antigravity.permissions
  priority: must
  statement: >-
    The adapter must answer every permission request once through Clay.Agent.Policy, allowing Clay MCP tools, reads, tools
    that name no file, file writes anywhere but Main on a project's own turn (inside the proposal and temporary folders on a
    proposal), and shell commands that don't plainly write Main. It must reject main-file writes, directory operations
    affecting main files, symlink aliases, writes with no readable location and shell commands it can't read.
    Clay must disable only ask_question, ask_permission, notify_user and task_boundary, which wait on a person in
    Antigravity's own app; shell, browser, image, workflow and subagent tools stay on, and so do search_web and
    read_url_content. Its private native CLI settings must force strict review, so every call asks, and deny nothing up
    front. A denial that ends without a reply must receive at most three recovery prompts in the same session. Elicitation must return cancel.
- id: agents.antigravity.isolation
  priority: must
  statement: >-
    The native process must own all Google credentials. The default agy acp route must reuse its native cached login with a private gemini-dir, which holds Clay's strict-review settings, and a separate app-data-dir, with default customizations included as in the person's own runs. The registry route must use private GEMINI_HOME and file storage.
    Clay must never read or forward a Google token file, impersonate another ACP client, link ambient skills, or rotate accounts.
    Ambient Google credential variables must be removed. An explicitly entered API key must be written at mode 0600 in a 0700
    profile, passed only by environment, and never returned in UI, project data, chat or logs.
    Each worktree dev server must default to its own tmp/antigravity root independently of a workspace override. The primary
    checkout must retain its home-directory default. CLAY_ANTIGRAVITY_ROOT must select an explicit root.
- id: agents.antigravity.local_only
  priority: must
  statement: >-
    Only the Mac development service may offer Antigravity, after successful installation and sign-in.
    Hosted and packaged Clay must never offer it. It must never become the default for a new project.
    A saved Antigravity project must retain its selection after sign-out and fail with a setup link when it cannot run.
- id: agents.antigravity.install
  priority: must
  statement: >-
    Installation must download the pinned Google registry 1.4.5 macOS arm64 archive, verify sha256 before extraction,
    make both native binaries executable and prove initialize succeeds without signing in. A checksum failure must install nothing.
    Updates must remain manual. Other platforms must explain that setup requires macOS on Apple silicon.
- id: agents.antigravity.setup
  priority: must
  statement: >-
    Settings must distinguish not installed, signed out and ready from initialize and Clay's saved confirmation. When agy is on PATH, initial setup must confirm its cached login with a native session and prefer that runtime without downloading.
    It must present both the personal sign-in warning with Google's FAQ and the paid API-key route.
    Explicit sign-in must wait for a real session before claiming readiness. Ready must show the confirmed method and models,
    Refresh models, Sign out and Remove. After initial cached-login confirmation, health checks must only initialize and read saved state, never authenticate or list models.
    Clay start must refresh a ready profile's models once in the background, so an agy upgrade's models appear, and keep the saved state when that refresh fails. Discovery must read per-model thought levels cleanly and broadcast catalog updates so open pickers live-refresh without reload.
    Usage rows must record terminal per-turn input, output, thought and cache counts, sum recovery prompt usage, and omit dollars, saying On your Google plan for personal sign-in. Only Gemini models may appear in the catalog. The narrator must stay off for Antigravity, while the project namer may make one helper call. Service updates must wait for running ACP turns.
    Disconnect, Sign out and Remove must confirm that running turns stop and saved native sessions are cleared. A turn whose
    runtime output disappears must report the sign-out rather than blame its configuration. Cached-login checks must explain
    terminal sign-in without a circular setup link. A broken CLI runtime must give terminal advice without offering installation
    as a repair; switching to the separate registry route must remain explicit.
- id: agents.antigravity.eval
  priority: must
  statement: >-
    Single-backend and lineup batch evals must refuse personal sign-in before scenario loading with a plain API-key requirement. An API-key backend must work through Eval.Turn.
    Every turn must recheck admission. An accepted command must retain the registry runtime, Gemini API-key method and key
    environment even if Settings switches the shared profile between admission and command construction.
    Interactive use is separate from this batch restriction.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - agents.antigravity.transport
    - agents.antigravity.discovery
    - agents.antigravity.permissions
    - agents.antigravity.isolation
    - agents.antigravity.local_only
    - agents.antigravity.install
    - agents.antigravity.setup
    - agents.antigravity.eval
```

The wire fixtures record authorized agy 1.5.1 turns. The terminal prompt usage is recorded from agy 1.5.1. Thought chunks and context occupancy samples remain schema-only.

## B2 implementation note

Project metadata writes now notify the Local agent cache and viewing tabs
after saving. B2 registers this in `clay.agent_runtime.cached_project`.
Antigravity transport, turn admission and backend selection rules still apply.

```yaml spec-scenarios
- id: agents.antigravity.scenario.b5_turn_card
  given: ["An Antigravity setup failure or unpriced usage entry appears beside a persisted turn."]
  when: ["The shared transcript renders live and after reload."]
  then: ["The setup link remains reachable and measured tokens imply no invented price, payer or plan window."]
  covers: [agents.antigravity.setup, agents.antigravity.local_only]
- id: agents.antigravity.scenario.b2_metadata_and_streams
  given: ["A Local project selects Antigravity."]
  when: ["Project metadata changes during a turn."]
  then: ["Cache invalidation refreshes metadata without changing the runtime or starting a turn."]
  covers: [agents.antigravity.transport]
- id: agents.antigravity.scenario.fast_settings_mount
  given: ["The Antigravity settings page is requested in Clay Local development mode."]
  when: ["The initial HTTP dead render and connected LiveView mount run."]
  then: ["Mount renders Setup.cached_status/0 immediately without spawning an agy acp subprocess, verifies live runtime health asynchronously after connect, stacks runtime/connection actions responsively on narrow viewports, and labels truthful session model families clearly."]
  covers: [agents.antigravity.setup]
```

## B5 transcript compatibility

B5 keeps Antigravity provider usage on its existing status path. Turn cards do not infer a payer, window or price from that status. The shared transcript adapter preserves the provider setup and signed-out actions.
