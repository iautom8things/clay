# Clay

Clay is a design studio for 3D printing that you run on your own Mac. You
describe what you want in a chat, and an AI coding agent (Claude Code, Codex or
Antigravity) designs it as a parametric OpenSCAD model. Clay renders every
change, checks that the parts fit and go together, and exports a ready-to-print
Bambu Studio 3MF file.

<p>
  <img src="priv/static/gallery/cleat-holder/step-3.png" alt="A French cleat tool holder designed in Clay" width="32%">
  <img src="priv/static/gallery/latch-test/step-2.png" alt="A box with a snap latch lid" width="32%">
  <img src="priv/static/gallery/gridfinity-drawer/step-3.png" alt="A gridfinity drawer insert" width="32%">
</p>

Clay works well from a phone. You can take photos, answer the agent's
questions with a tap, drag sliders and watch the 3D view update.

## What Clay does

- **Design by chat.** The agent writes OpenSCAD, renders it, looks at the
  pictures and fixes what it sees. It asks you for real dimensions when it
  needs them.
- **Build around real things.** A project is a scene: the parts you print, the
  tools they hold, and what they mount to. Clay checks every part against
  everything around it, including along a removal path.
- **Check that parts go together.** Clay plans screws, inserts, magnets and
  snaps, checks what holds each piece, and finds an order to assemble it.
- **Print it.** Print mode lays the parts out on your printer's plates, slices
  them with Bambu Studio to prove the file works, and gives you a 3MF.
- **Compare agents.** Send one request to two to four agents at once and keep
  the result you like best.
- **Laser cut it.** Flat parts can go to a laser cutter as kerf-corrected SVG.

## What you need

- **macOS.** Clay is built and tested on Apple Silicon Macs.
- **Erlang 28 and Elixir 1.19.** The exact versions are in `.tool-versions`.
  [asdf](https://asdf-vm.com) or [mise](https://mise.jdx.dev) can install them.
- **Node.js 24**, for the 3D viewer's build.
- **Python 3.12 and [uv](https://docs.astral.sh/uv/)**, for Clay's mesh tools.
- **PostgreSQL 17.** The included `compose.yaml` runs it in Docker on port 5433.
- **[OpenSCAD](https://openscad.org)**, a recent development snapshot, on your
  `PATH` or set with `CLAY_OPENSCAD`.
- **[Bambu Studio](https://bambulab.com/en/download/studio)** in
  `/Applications`, to slice print files. Without it Clay still writes a plain
  3MF.
- **At least one agent CLI, signed in:**
  [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`),
  [Codex](https://github.com/openai/codex) (`codex`) or Antigravity (`agy`).
  Clay uses your existing subscription through the CLI.

## Quick start

Clone this repository, then from its folder:

```sh
mkdir -p ~/Clay                        # where your projects live
docker compose up -d --wait postgres   # Postgres 17 on localhost:5433
make setup                             # node modules, Python tools, Elixir deps, database, assets

export CLAY_MCP_TOKEN=$(openssl rand -hex 32)
bin/clay dev                           # or: mix phx.server
```

Open [http://localhost:4747](http://localhost:4747). In development Clay signs
you in as the local owner, so there is no account to create. Create a project,
pick an agent and describe what you want to make.

`CLAY_MCP_TOKEN` can be any string. The in-app agents use it to reach Clay's
tools, and turns fail without it. Keep the same value for every run, for
example in your shell profile.

## A tour

### The design chat

Each project has a chat with the agent and a 3D view beside it. The agent
writes `.scad` files, renders them and checks the result with Clay's tools
before it answers. It posts short notes while it works, and asks questions
with options you can tap. Attach photos from the camera button. The Tune panel
turns the model's parameters into sliders, and each change re-renders in about
a second.

The agent builds in **drafts**. A new design or a change starts in a draft, and
the agent copies it into the main design when it checks out. Your own edits in
the app go straight to the main design. See [docs/AGENT.md](docs/AGENT.md).

### Scenes

Most prints hold something, such as a tape measure on a French cleat or a drill
in a holster. A project is a scene of objects:

- **parts**, the things you print;
- **fixtures**, what a part holds;
- **context**, what it mounts to or must clear;
- **references**, scans and photo meshes to model against.

Objects pin to each other at named anchors and move together. A fixture has a
removal path, and `clay_negative("tape")` cuts a pocket that always lets the
tape out:

```openscad
include <.clay/clay.scad>
clay_anchor("pocket", [0, 0, floor_t]);
difference() { body(); clay_negative("tape"); }
```

The viewer has section cuts, an exploded view, a motion scrubber and a measure
tool. Check fit lists every collision along the whole motion. See
[docs/SCENES.md](docs/SCENES.md).

### Parts that go together

For a design in several pieces, Clay plans the hardware from a catalog of
screws, heat-set inserts, nuts, magnets, bearings and pins, and cuts the right
holes. Every joint says how it holds: glued, screwed, pressed, snapped,
magnetic, sliding or hinged. The mechanics check works out what holds each
piece in every direction, whether snaps bend within the plastic's limits, and
an order to put it together. The Assemble tab plays that order step by step and
exports a guide with a hardware list. See [docs/ASSEMBLY.md](docs/ASSEMBLY.md)
and [docs/COMPLIANCE.md](docs/COMPLIANCE.md).

### Print mode

Print mode lays every printed part on your printer's plates, each in its print
orientation. Drag parts between plates or turn them, then slice and download.
Clay writes a Bambu Studio 3MF with one plate per large part or a packed plate
of small ones, colours from the AMS, pauses for captive magnets, and Clay's
process settings on top of the printer's presets. It slices the file with the
Bambu Studio CLI to prove it opens. On a Mac you can open it in Bambu Studio
directly.

### Compare agents

Compare sends one request to two to four agents, each in its own copy of the
project. You watch them work side by side, ask follow-ups, and pick the result
you like. Clay saves a History version before the round starts, so you can
always go back. See [docs/PROPOSALS.md](docs/PROPOSALS.md).

### Laser cutting

Ask for a laser-cut part and Clay draws it flat at true size on cut, engrave and
score layers. A material catalog knows each sheet's kerf and limits, and refuses
materials that give off toxic fumes. The cut check finds walls too thin to cut,
slots the kerf closes and pieces that fall through the bed. Export writes SVG
for xTool Studio with kerf compensation. See [docs/LASER.md](docs/LASER.md).

### Plugins

Some jobs are a known recipe: knurling a grip, splitting a part to fit the bed,
repairing a broken STL, a gridfinity baseplate, a lithophane, embossed text,
threads, textures. Clay ships these as plugins. Ask in the chat ("knurl the
grip", "split this so it fits the A1 mini") and the agent finds and runs the
right one. Every run is a History version with an Undo button.

Clay also puts these OpenSCAD libraries on every model's include path: BOSL2,
threadlib, threads.scad, gridfinity-rebuilt-openscad with GridFlock, and Clay's
own compliant library of snap pins, clips, hinges and springs. See
[docs/PLUGINS.md](docs/PLUGINS.md) to write your own.

### The parts library and templates

The Add sheet has a library of everyday things to design around, such as tape
measures, drills, pliers, squares, a French cleat rail and pegboard. Templates
give you a starting part with the fiddly base already done: a French cleat
holder or hook, a gridfinity bin, a shadow board, a drawer insert and laser
boxes. See [docs/TEMPLATES.md](docs/TEMPLATES.md).

### Photos, scans and tracing

The Media tab takes photos, a video, a scan file (`.usdz`, `.obj`, `.ply`,
`.stl`, `.glb`) or a single photo, and turns them into a reference mesh to
model against. Print the Clay mat, lay flat tools on it and take one photo from
above, and Clay traces each tool's outline to about half a millimetre. See
[docs/TRACING.md](docs/TRACING.md).

### History

Every agent turn that changes something, and every burst of your own edits, is
saved as a version with a picture. Restore any of them from the History sheet,
and undo a restore. See [docs/HISTORY.md](docs/HISTORY.md).

## Run Clay as a background service

`bin/clay` installs Clay as a launchd agent, so it starts at login and stays up.
The installed service is called Clay Local and listens on port 4747.

```sh
bin/clay install     # install and start the launchd service
bin/clay status      # is it running?
bin/clay logs        # follow ~/Library/Logs/clay.log
bin/clay restart     # restart after a turn finishes
bin/clay update      # pull main, fetch deps, migrate, restart
bin/clay uninstall   # remove the service
bin/clay mcp         # print MCP settings for desktop agents
```

Set `CLAY_MCP_TOKEN` and any other variables before `bin/clay install`. The
service keeps them, and a later install keeps a variable you leave unset. Run
`install` from a normal clone, not a git worktree.

`restart` and `update` wait up to 30 minutes for a running agent turn to
finish. `update` also waits while someone used Clay in a browser in the last 5
minutes, and `bin/clay update --now` skips that wait. `update` only
fast-forwards a clean `main`.

If [Tailscale](https://tailscale.com) is installed, `bin/clay install` also runs
`tailscale serve`, so your phone can reach Clay on your tailnet. Keep Clay on a
private network. The agents can run shell commands inside your projects.

## Configuration

| Variable | Default | What it does |
|---|---|---|
| `CLAY_WORKSPACE` | `~/Clay` | Where projects live. Each project is a folder. |
| `CLAY_MCP_TOKEN` | unset | Required. The bearer token for Clay's MCP tools, used by the in-app agents. |
| `PORT` | `4747` | HTTP port. |
| `DATABASE_URL` | `ecto://postgres:postgres@localhost:5433/clay_dev` | Postgres connection URL. |
| `TEST_DATABASE_URL` | `ecto://postgres:postgres@localhost:5433/clay_test` | Test database. Tests never use `DATABASE_URL`. |
| `CLAY_OPENSCAD` | `openscad` | The OpenSCAD binary. |
| `CLAY_CLAUDE`, `CLAY_CODEX` | `claude`, `codex` | The agent CLIs, by name or full path. |
| `CODEX_HOME` | `~/.codex` | Codex profile folder. |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | Claude Code profile folder. |
| `CLAY_BIND_IP` | `127.0.0.1` | Listener address. |
| `HF_TOKEN` | unset | Raises the quota of the Hugging Face fallback for single-photo 3D. |

Optional extras, each with its own setup script:

- `native/capture/build.sh` builds a small Swift tool that turns 20 or more
  photos into a mesh with Apple's Object Capture.
- `local3d/setup.sh` installs a single-photo-to-3D model (Hunyuan3D-2mini) that
  runs on the Mac's GPU. It is under Tencent's Hunyuan community license.

## Use Clay's tools from a desktop agent

Clay's MCP server works with any agent, not only the ones in the app. From
Claude Code:

```sh
claude mcp add --transport http clay http://127.0.0.1:4747/mcp \
  --header 'Authorization: Bearer ${CLAY_MCP_TOKEN}'
```

Codex, in `~/.codex/config.toml`:

```toml
[mcp_servers.clay]
url = "http://127.0.0.1:4747/mcp"
bearer_token_env_var = "CLAY_MCP_TOKEN"
```

Pass `project` to each tool, or use `/mcp/<slug>` to pin one project. Renders
from a desktop session show up live in the browser.

## Evals

`bin/clay eval` gives the agent real design tasks and scores the result with
Clay's own checks: fit, printability, one watertight body per part, the tools it
called, reply length and time. It answers the agent's questions by rule, so
nobody has to watch.

```sh
bin/clay eval                                  # every scenario on Claude
bin/clay eval --only tape_on_cleat --backend codex
bin/clay eval --runs 3 --keep --parallel 3
```

Scenarios are JSON files in `priv/eval`. See [docs/EVAL.md](docs/EVAL.md).

## How it fits together

Clay is a Phoenix LiveView app. Projects are folders on disk, with Clay's state
in each project's `.clay/` folder. Postgres holds accounts, chat history and
background jobs. Each
agent turn runs the agent's own CLI in the project folder, and the agent calls
back into Clay through MCP. OpenSCAD renders the models, and a Python toolkit
(`py/`, `clay-py`) does the mesh work. The 3D viewer is three.js.

- `lib/clay`: projects, scenes, renders, checks, export, agents and MCP tools.
- `lib/clay_web`: the LiveView UI and the MCP endpoint.
- `assets`: the viewer and the CSS.
- `py`: the mesh toolkit.
- `plugins`: one folder per plugin, plus `plugins/sdk`.
- `priv/library`, `priv/templates`: the parts library and part templates.
- `priv/eval`: eval scenarios.

[ARCHITECTURE.md](ARCHITECTURE.md) covers each piece in more detail.

`infra/` holds a Docker setup for running Clay Local in containers and an
experimental hosted mode. You don't need either to use Clay on your Mac.

## Limits

- Photos alone don't give true scale, so the agent asks for one real
  dimension. LiDAR scans carry real scale.
- Print files target Bambu Lab printers. Other slicers can open the 3MF, but
  Clay only slices with Bambu Studio.

## Contributing

Contributions are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) explains how to
set up, run the tests and send a pull request.

## License

Clay is released under the [MIT License](LICENSE). Vendored libraries, fonts and
models keep their own licenses, listed in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
