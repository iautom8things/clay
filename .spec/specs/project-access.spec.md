# Project lookup and request access

This subject records the existing tenant lookup and browser/MCP request checks.
Its tests establish these software behaviors without a hosted readiness claim.

```yaml spec-meta
id: clay.project_access
kind: workflow
status: active
summary: Project identity, ownership and browser sessions gate project requests.
decisions:
  - clay.decision.pins_are_comments
  - clay.decision.person_takes_to_main
  - clay.decision.reel_keeps_meshes_by_content
  - clay.decision.turns_are_broadcasts
  - clay.decision.print_any_feed
  - clay.decision.recovery_readiness
surface:
  - lib/clay/projects.ex
  - lib/clay/authz.ex
  - lib/clay_web/user_auth.ex
  - lib/clay_web/authorization.ex
  - lib/clay_web/router.ex
  - lib/clay_web/live/project_live.ex
  - lib/clay/mcp/tools.ex
```

```yaml spec-requirements
- id: clay.project_access.tenant_boundary
  priority: must
  statement: >-
    Projects created by different tenants with the same title must have
    different IDs and directories even when their slugs match. A scoped list
    must contain that tenant's project, and lookup of another tenant's project
    UUID must return not_found. A signed-in foreign tenant must receive 404
    for the project's file route, a redirect to / when opening its LiveView,
    and an error from the scene MCP tool. The owning scope's scene call must
    still succeed. An admin from another tenant must not gain project access.
- id: clay.project_access.persisted_ownership
  priority: must
  statement: >-
    Authz.authorize must check persisted project ownership rather than trust
    an earlier Project value. After the database record changes tenant, the
    former owner's write authorization must fail. A connected project page
    receiving scene_reset after that ownership change must redirect to / and
    leave the project's Main source bytes unchanged.
- id: clay.project_access.browser_sessions
  priority: must
  statement: >-
    After startup recovery completes, with hosted mode and Local owner
    auto-sign-in disabled, unauthenticated
    requests to project pages, project files, downloads, project assets and plugin
    files must redirect to /users/log-in and retain the requested path as
    user_return_to. In that mode, an expired browser session must not open a
    project page. Independently of those mode settings, the require_authenticated
    connected mount must halt and redirect to /users/log-in when its session token
    has been revoked.
    Before recovery completes, HTTP project requests must return 503 with a retry hint and WebSocket
    upgrades must not connect. The startup barrier must not load project data
    or read browser sessions, and must never grant access around these checks.
```

```yaml spec-scenarios
- id: clay.project_access.scenario.h3_pins
  given: ["An owner and a foreign tenant know the same project and mesh identifiers."]
  when: ["They submit pin anchors or cropped uploads, then persisted project ownership changes."]
  then: ["Only current owned feed/mesh anchors and project-bound crop tokens pass. The former owner cannot submit another pin."]
  covers: [clay.project_access.tenant_boundary, clay.project_access.persisted_ownership]
- id: clay.project_access.scenario.h4_preservation
  given: ["An owned draft and a foreign project feed are offered to Take or discard."]
  when: ["The person submits either action or a Local tool requests landing notices."]
  then: ["Ownership is checked before mutation or notice delivery; foreign feeds expose no bytes and change no files."]
  covers: [clay.project_access.tenant_boundary]
- id: clay.project_access.scenario.h1_reel_routes
  given: ["The owner recorded a Local replay frame and a stranger knows the project UUID."]
  when: ["Both request its index, turn, frame and immutable byte URLs, and a guest requests the same routes."]
  then: ["The owner sees the retained bytes. The stranger receives 404 even with a cached project, and the shared file authentication plug redirects the guest before project data loads."]
  covers: [clay.project_access.tenant_boundary, clay.project_access.browser_sessions]
- id: clay.project_access.scenario.d1_cue_subscription
  given: [The owner opens a project page and a stranger knows its UUID.]
  when: [The stranger subscribes or publishes and persisted ownership later changes.]
  then: [Foreign access fails and the old watching page stops receiving private cues before continuation.]
  covers: [clay.project_access.tenant_boundary, clay.project_access.persisted_ownership]
- id: clay.project_access.scenario.c3_source
  given: ["The owner created a project and retained a draft print package under it."]
  when: ["The parent folder moves and the owner and a signed-in stranger request the same package URL."]
  then: ["The owner receives verified bytes from the moved folder. The stranger receives 404 and tampered package bytes return an integrity failure."]
  covers: [clay.project_access.tenant_boundary]

- id: clay.project_access.scenario.foreign_uuid
  given:
    - "Two tenants create projects with the same title and a signed-in user from the second tenant knows the first project's UUID."
  when:
    - "The second tenant lists and looks up projects, requests the first project's file and page, and calls its scene tool."
  then:
    - "Project IDs and directories differ despite equal slugs, and the scoped list contains the requesting tenant's project."
    - "The foreign lookup returns not_found, the file route returns 404, the page redirects to / and the scene tool returns an error."
    - "The owner's scene tool call succeeds and an unrelated admin has no ownership override."
  covers:
    - clay.project_access.tenant_boundary
- id: clay.project_access.scenario.owner_changes_after_mount
  given:
    - "A project page is connected for its owner and the current Main source bytes have been recorded."
  when:
    - "The persisted project record changes to another tenant and the old page submits scene_reset."
  then:
    - "The former owner's cached Project value grants no write authorization."
    - "The page redirects to / and the Main source retains its recorded bytes."
  covers:
    - clay.project_access.persisted_ownership
- id: clay.project_access.scenario.revoked_connected_session
  given:
    - "A browser session's user token has been revoked."
  when:
    - "UserAuth runs the require_authenticated connected mount with that token."
  then:
    - "The mount halts with a redirect to /users/log-in."
  covers:
    - clay.project_access.browser_sessions
- id: clay.project_access.scenario.startup_barrier
  given:
    - Runtime or interrupted-pick recovery is waiting for the database.
  when:
    - A browser requests the app or attempts a WebSocket upgrade.
  then:
    - The request returns 503 with a retry hint before authentication or project loading.
    - Once recovery completes, the existing session and tenant checks apply unchanged.
  covers:
    - clay.project_access.browser_sessions
- id: clay.project_access.scenario.tenant_revocation_broadcast
  given:
    - "A connected project page is open for its owner."
  when:
    - "High-rate streaming messages arrive and then Authz.broadcast_revoked/1 fires for the tenant."
  then:
    - "High-rate token and activity messages run zero database authorization queries, and the revocation broadcast redirects the connected page to / immediately."
  covers:
    - clay.project_access.persisted_ownership
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.project_access.tenant_boundary
    - clay.project_access.persisted_ownership
    - clay.project_access.browser_sessions
```

C3 verifies draft export downloads through the owning parent project after Projects.create/1 and Projects.move_to_title/1. Persisted tenant authorization runs before package bytes are read. A stranger receives 404; a changed package fails integrity instead of returning raw bytes.

D1 extends the existing tenant and persisted-ownership checks to authenticated
studio subscriptions, publications and continuation. Run the named studio cue
protocol and routed LiveView tests. Contender bridges remain with D2/F1.

H1's reel routes share the authenticated `project_files` pipeline. Tests inspect
the real Router route registry and pipeline, execute its file authentication
plug and controller, and request index/frame/byte data through the endpoint.
The controller rechecks persisted owner access and refuses Hosted replay.

## Speed overhaul

`ClayWeb.Authorization` authorizes project LiveViews once at mount and enforces
persisted ownership on action boundaries (`:handle_event`), sensitive message
deliveries (`{:chat, _}`, `{:project, _}`), URL patches (`:handle_params`),
async task completions (`:handle_async`), and explicit tenant revocation
broadcasts (`Clay.Authz.broadcast_revoked/1`), eliminating per-token and per-tick
Postgres ownership queries on high-rate streaming, activity, job, viewer and
timer messages.
