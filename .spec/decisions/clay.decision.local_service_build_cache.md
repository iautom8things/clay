---
id: clay.decision.local_service_build_cache
status: accepted
date: "2026-11-06"
affects:
  - clay.local_service
---

# Keep the Mac service's dev build separate

## Context

HEEx debug annotations enter templates during compilation. An environment flag
alone does not make Mix invalidate every template. A compile-env probe in Elixir
1.19.5 instead reported a runtime/compile-time mismatch after the flag changed.
The Mac service must retain dev's local login, agent transports and integrations.

## Decision

Detect the existing launchd label before Mix selects its build path. Service mode
uses `_build/service` with `MIX_ENV=dev`; interactive dev retains `_build/dev`.
Use the same detection in dev.exs. `CLAY_SERVICE=true` selects the service cache
for update's compile and asset tasks, and supports isolated worktree previews.
Automatic detection requires a main checkout's `.git` directory, not a linked worktree's.
The installed plist carries `CLAY_SERVICE=true`, since launchd can
report `XPC_SERVICE_NAME=0` and label detection alone left the service in
interactive dev. Update and restart add the variable to an older plist.

## Consequences

The first service build compiles its dependencies. Later builds reuse its cache.
A shell or worktree compiling interactive dev cannot restore annotations in the
service's templates. Switching modes selects the corresponding compiled files.
The plist, hosted production build and packaged Clay Local remain unchanged.
