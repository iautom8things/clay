# Infrastructure

Clay runs on your own Mac by default, and nothing in this folder is needed for
that. It holds two other ways to run Clay:

- **Clay Local in Docker** (`local/`): the same single-person app, packaged as
  Linux containers with Postgres and an egress proxy.
- **Hosted mode** (everything else): an experimental multi-user setup where each
  project's agent turn runs in a sandboxed Linux worker. It is not finished,
  and it will move out of this repository.

| Folder | What it holds |
| --- | --- |
| `local/` | Docker Compose setup for Clay Local. `docker compose -f infra/local/compose.yaml up --build -d`, then open http://127.0.0.1:4800. |
| `release/` | The Dockerfile for Clay's release image and its boot check. |
| `worker-images/` | Linux images with OpenSCAD, Bambu Studio, Chromium and Clay's Python tools. CI also uses the OpenSCAD and Codex install scripts here. |
| `runner/` | The hosted worker runner image and the database grants a worker gets. |
| `codex/` | The Codex worker image and its acceptance script. |
| `gateway/` | `capture_codex.exs`, which records a Codex request for the gateway tests. |
| `cloudflare-tunnel/` | Terraform, systemd and acceptance files for a Cloudflare Tunnel in front of a hosted control box. |
| `environment/worker-runtime.json` | Worker container settings. `Clay.Sandbox.Docker` reads this file at compile time. |
