# Clay Local service

```yaml spec-meta
id: clay.local_service
kind: feature
status: draft
summary: The Mac service keeps dev's local features with quiet logs, compiled assets and recoverable startup.
surface:
  - mix.exs
  - config/dev.exs
  - bin/clay
  - lib/clay/application.ex
  - lib/clay/service_log.ex
  - lib/clay/runtime_recovery.ex
  - lib/clay/jobs.ex
  - lib/clay/chat.ex
  - lib/clay/chat/log.ex
  - lib/clay/proposals/recovery.ex
  - lib/clay/proposals/queue.ex
  - lib/clay/proposals.ex
  - lib/clay_web/components/layouts.ex
  - lib/clay_web/plugs/runtime_ready.ex
  - lib/clay_web/plugs/health.ex
  - lib/clay_web/plugs/activity.ex
  - lib/clay_web/browser_activity.ex
  - lib/clay_web/endpoint_isolation.ex
  - lib/clay_web/plugs/download_origin.ex
  - assets/js/app.js
decisions:
  - clay.decision.turns_are_broadcasts
  - clay.decision.shared_print_jobs
  - clay.decision.local_service_build_cache
  - clay.decision.recovery_readiness
```

```yaml spec-requirements
- id: clay.local_service.mode
  priority: must
  statement: >-
    The installed launchd service must select service mode in the primary
    checkout. Install writes CLAY_SERVICE=true into the plist, writes
    XML-escaped literal string values, forwards CLAUDE_CONFIG_DIR and optional
    service overrides including CODEX_HOME with shell values taking precedence
    over the existing plist, omits unset overrides on a fresh install, retains
    existing plist values when a shell variable is unset or empty until
    uninstall removes the plist, and update and restart add CLAY_SERVICE to an
    older plist without a reinstall, because launchd can report
    XPC_SERVICE_NAME=0. The launchd label remains a fallback. Worktrees must retain interactive dev mode unless
    CLAY_SERVICE=true explicitly selects service mode. CLAY_SERVICE=false must
    disable detection. Service mode must stay in MIX_ENV=dev with a separate
    build cache, code reloading, Mix reloader listeners, asset watchers, live
    reload, debug errors, HEEx annotations, debug attributes and expensive
    LiveView checks disabled. Interactive dev must keep them. Local owner login
    and the Mac's existing agent transports must remain available.
- id: clay.local_service.update
  priority: must
  statement: >-
    Update must verify the original running service, fetch and stage Mix and npm
    dependencies in an isolated checkout, and preserve the previous commit's
    build, dependencies and assets before downtime. It must wait for idle,
    unload the service and wait for its process to exit before pulling or changing
    the primary's dependencies. It must compile in service mode, build minified
    assets and gzip digests, migrate, then bootstrap the existing plist and verify
    its running process and HTTP readiness. A failure after bootout must start
    restoration of the previous commit on clean main with its matching runtime
    files. Successful recovery must verify compilation, bootstrap it and verify
    readiness before exiting nonzero with the failed step. It must never bootstrap
    a candidate whose compilation or migration failed. Restoration must try at
    most three times and honour INT,
    TERM and HUP after the current step. On exhaustion or interruption, it must
    exit nonzero, retain the backup, release the update lock and print the backup
    path, previous commit and exact manual restoration commands without claiming
    the service is verified. A restored job must stay loaded during readiness retries.
- id: clay.local_service.update_waits
  priority: must
  statement: >-
    Before it unloads the service, update must wait while a browser page
    connected, navigated or sent an event in the last five minutes, or an open
    proposal round has a contender queued or running, as well as for running
    agent turns. GET /health/activity must answer one plain sentence per reason
    and an empty body when there is none. Disconnected renders, agents' MCP
    calls and the update's own probes must not count as browser activity.
    Update must print the reasons when they change and name --now. An
    unanswered activity check must count as a reason to wait, and a 404 from a
    Clay without the check must not. update --now must skip the wait for people
    but still wait for agent turns. After 30 minutes update must exit 75
    without restarting.
- id: clay.local_service.transport
  priority: must
  statement: >-
    Only hosted pages must configure the 2500 ms LongPoll fallback. Local pages
    must use WebSocket even when the browser saved a previous LongPoll fallback.
    The endpoint must retain the LongPoll transport for hosted use.
- id: clay.local_service.logging
  priority: must
  statement: >-
    Service mode must log at info with both date and time and start log rotation.
    Interactive dev must retain its debug logging. Explicit service previews in
    worktrees must use the worktree's log path rather than the installed log.
- id: clay.local_service.rotation
  priority: must
  statement: >-
    Rotation must preserve launchd's open append descriptor, check the log at
    startup and every minute, rotate at 10 MiB and retain five archives. It must
    leave a smaller log untouched and continue writing to the active file after
    rotation. An inaccessible log must not prevent endpoint startup.
- id: clay.local_service.recovery
  priority: must
  statement: >-
    Runtime, interrupted-pick and proposal queue recovery must start without waiting for the
    database. Connection failures must retry every five seconds until recovery
    succeeds. A later step's retry must not repeat completed steps. Photo
    recovery must retain the original boot timestamp so it reschedules orphaned
    runs without rescheduling this boot's work. The endpoint must serve a page
    while the database is unavailable and recover normal database-backed pages
    when it returns without restarting the application. Job, chat and proposal cleanup
    must also leave work started since boot running. Proposal checks must resume
    after job cleanup, and queued/running contenders must recover only if their
    state predates this boot. All phases must finish before readiness opens. Existing chat rows without
    a start timestamp count as interrupted work from before boot. While recovery
    is pending, application requests and downloads must return 503 with a retry
    hint. Browser navigation must show an automatically retrying startup page.
    Static assets remain available. WebSocket upgrades must wait until all
    startup recovery phases finish. Unexpected recovery failure must not mark
    the app ready.
```

```yaml spec-scenarios
- id: clay.local_service.scenario.d1_cue_supervision
  given: [The control supervisor starts Clay.Studio.ReelWriter, then Clay.Studio.Cues, before RuntimeRecovery.]
  when: [Startup repairs jobs and proposals.]
  then: [Cues and its reel writer add no worker child and cleanup still precedes pick recovery and proposal resumption.]
  covers: [clay.local_service.recovery]
- id: clay.local_service.scenario.shared_print_jobs
  given: ["The control supervisor starts Jobs and the print coordinator before Oban; unfinished jobs have runtime callbacks."]
  when: ["The print coordinator stops or runtime recovery finds callbacks lost at boot."]
  then: ["A print executor cannot survive its coordinator to publish. Lost work requires an explicit scoped retry and does not replay external effects."]
  covers: [clay.local_service.recovery]
- id: clay.local_service.scenario.b2_metadata_and_streams
  given: ["A Local agent receives streamed text before its persistence timer."]
  when: ["The CLI exits or the agent terminates."]
  then: ["Latest text flushes into interrupted history; direct Chat.delta callers persist before broadcast."]
  covers: [clay.local_service.mode]
- id: clay.local_service.scenario.install_plist_env
  covers:
    - clay.local_service.mode
  given:
    - A primary checkout installs the launchd plist with clean or populated shell overrides.
  when:
    - Install runs fresh, seeds CODEX_HOME alongside CLAUDE_CONFIG_DIR and CLAY_MCP_TOKEN, reinstalls with unset or empty shell variables, overrides CODEX_HOME with XML and backslash characters, reinstalls again, and uninstalls before reinstalling fresh.
  then:
    - Fresh install writes CLAY_SERVICE=true and omits unset optional overrides.
    - Reinstall preserves CODEX_HOME and sibling overrides from the existing plist when unset or empty in the shell.
    - Shell overrides take precedence, round-trip literal backslashes and XML characters without double-escaping, produce valid plist XML, and clear after uninstall.
- id: clay.local_service.scenario.detect_and_compile
  covers:
    - clay.local_service.mode
    - clay.local_service.logging
  given:
    - The existing launchd label starts the primary checkout in dev.
    - A worktree also runs a dev server.
  when:
    - Each server compiles and starts, and an explicit service preview switches back to dev.
  then:
    - The service uses _build/service and its HTML contains no HEEx debug annotations or attributes.
    - Dev uses _build/dev and retains code reloading and annotations without cleaning either cache.
    - Service logs carry date and time at info, and its rotation child runs.
    - The worktree preview cannot rotate the installed service log.
- id: clay.local_service.scenario.update
  covers:
    - clay.local_service.update
  given:
    - The installed service is running and ready on clean main with a working build.
  when:
    - Update succeeds or pull, dependencies, compilation, assets, migration, bootstrap or readiness fails.
  then:
    - Fetch and isolated dependency installs finish while the original service runs.
    - A failure during staging leaves the original checkout and running service intact and verified.
    - Stop and process exit precede pull, primary dependency changes and compilation.
    - Compile, minification, gzip digests and migration precede candidate bootstrap.
    - A failed candidate build or migration never bootstraps that candidate.
    - A post-stop failure restores the previous commit, build, dependencies and assets on clean main.
    - Successful recovery verifies the restored service's compilation before bootstrap and its process and HTTP page before update exits nonzero naming the failed step.
    - Restoration retries old-build or bootstrap failures and waits for readiness while keeping the restored job loaded.
    - A persistent restore-compile failure terminates after three attempts without bootstrapping the failed build.
    - Exhaustion or a termination signal after the current step preserves the backup, releases the lock and prints the commit and copyable manual restore commands before exiting nonzero.
- id: clay.local_service.scenario.update_waits_for_people
  covers:
    - clay.local_service.update_waits
  given:
    - Someone loaded a Clay page a minute ago and a proposal round is running.
  when:
    - bin/clay update reaches its idle wait, with and without --now.
  then:
    - Update prints both reasons once, names --now and restarts only when the activity check answers empty.
    - With --now it ignores the activity check and waits only for a running agent turn.
    - An unanswered check keeps it waiting, a 404 lets it go ahead and 30 busy minutes end it with exit 75.
- id: clay.local_service.scenario.old_fallback
  covers:
    - clay.local_service.transport
  given:
    - A local browser saved phx:fallback:LongPoll.
  when:
    - It reloads a local page, then loads a page with the hosted fallback marker.
  then:
    - Local uses WebSocket without a fallback timeout.
    - Hosted retains the 2500 ms fallback and can use LongPoll.
- id: clay.local_service.scenario.rotate
  covers:
    - clay.local_service.rotation
  given:
    - launchd holds the active log's append descriptor open.
  when:
    - The log crosses the threshold repeatedly.
  then:
    - The active inode survives, new writes reach the active file and only five archives remain.
    - A log below the threshold remains unchanged.
- id: clay.local_service.scenario.database_returns
  covers:
    - clay.local_service.recovery
  given:
    - The worktree's database URL points at a port with no listener.
    - A photo job began before boot and another began after boot.
  when:
    - The endpoint starts, then a proxy makes the worktree database reachable.
  then:
    - A database-independent page answers during the outage and health reports unavailable.
    - The homepage shows the startup page and retries automatically without exposing unfinished project state.
    - Recovery retries unfinished work and normal pages answer without a new server process.
    - Only the pre-boot photo job is rescheduled, using the original boot timestamp.
    - Only pre-boot jobs and chats are interrupted; new jobs and chat drafts stay active.
- id: clay.local_service.scenario.queued_proposal_handoff
  covers:
    - clay.local_service.recovery
  given:
    - Pre-boot never-started queued contenders, an interrupted check job, an interrupted pick and a post-boot queued contender exist at boot.
  when:
    - RuntimeRecovery executes its production phases and hits a database failure inside queued proposal dispatch handoff.
  then:
    - Job cleanup executes before pick recovery and proposal resumption.
    - Readiness remains pending while dispatch handoff retries after database failure, then opens once handoff completes without waiting for turns to finish.
    - Already-accepted contenders are not replayed and post-boot queued contenders remain preserved.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.local_service.mode
    - clay.local_service.update
    - clay.local_service.update_waits
    - clay.local_service.transport
    - clay.local_service.logging
    - clay.local_service.rotation
    - clay.local_service.recovery
```

## Operator verification

Run `test/browser/local_service_harness.js` before and after on the same worktree
fixture. Record cold index bytes, app.js transfer bytes, WebSocket share and ping
median. Switch dev to service to dev without clean or force and check HTML and
actual code reloading. Boot against an unused database port, then forward it to
Postgres and verify the same endpoint process recovers.

## B2 implementation note

Local agents buffer streamed reply text and persist it on a 500 ms timer.
Final, Stop, CLI exit and process termination flush or replace the draft
under `clay.studio_feedback.draft_persistence`. The direct `Chat.delta/2`
API still persists before broadcasting, so existing durable callers retain
their read-after-broadcast behavior.

D1 starts Clay.Studio.Cues in the control supervisor before RuntimeRecovery.
Clay.Studio.ReelWriter starts just before it and owns the replay disk writes.
The volatile delivery service does not run in workers or change the existing
cleanup, pick-recovery and proposal-resumption ordering. Run recovery_service_test,
recovery_order_test and the studio cue protocol tests. This change needs no
Local service restart.
