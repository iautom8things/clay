# Infrastructure

Clay runs on your own Mac by default, and nothing in this folder is needed for
that. It holds the other way to run it, **Clay Local in Docker**: the same
single-person app, packaged as Linux containers with Postgres and an egress
proxy.

| Folder | What it holds |
| --- | --- |
| `local/` | Docker Compose setup for Clay Local. `docker compose -f infra/local/compose.yaml up --build -d`, then open http://127.0.0.1:4800. |
| `release/` | The Dockerfile for Clay's release image and its boot check. |
| `worker-images/` | The Linux image with OpenSCAD, Bambu Studio, Chromium and Clay's Python tools that Clay Local builds on. CI also uses the OpenSCAD and Codex install scripts here. |
| `cloudflare-tunnel/` | Terraform for a Cloudflare Tunnel, left from the cancelled hosted Clay. Clay doesn't use it. It stays so a tunnel made from it can still be destroyed. |
