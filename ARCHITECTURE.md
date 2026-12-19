# Clay

Photos, video, or a phone scan in. A parametric, printable model out. You get
there by talking to an agent that can see what it builds.

## Pieces

```
phone / desktop browser ── Phoenix LiveView (lib/clay, lib/clay_web)
                               │
                               ├── Clay.Repo          Ecto/Postgres, migrations in priv/repo/migrations
                               ├── Oban               open-source job queue, default concurrency 10
                               ├── Clay.Projects      filesystem-backed projects
                               ├── Clay.Pipeline      ingest jobs (frames, reconstruct, normalize, analyze)
                               ├── Clay.Scene         .clay/scene.json: objects, pins, mates, anchors, motion, world matrices
                               ├── Clay.Assembly      scene -> STL per object, negatives, carves (Compose), manifest, fit,
                               │                      look, printability
                               ├── Clay.ScadLib       writes .clay/clay.scad (clay_negative, clay_anchor, clay_box, ...)
                               ├── Clay.Tracing       Clay mat photo -> outlines -> outline fixtures; the mat PDFs
                               ├── Clay.Templates     part templates (priv/templates) copied into a project
                               ├── Clay.History       revisions in .clay/history: checkpoint, restore, diff
                               ├── Clay.Hardware      catalog (priv/hardware), hole rows for clay_holes(), fastener check, BOM
                               ├── Clay.Mechanics     joints, the mechanics check (what holds each piece, moving joints,
                               │                      flex, assembly order) -> .clay/out/mechanics/report.json
                               ├── Clay.Export        print export: oriented parts on plates -> Bambu Studio 3MF, sliced
                               ├── Clay.Laser         laser parts for the xTool P3: material catalog (priv/laser), measured
                               │                      sheets, 2D layers -> flat part, the cuttability check
                               ├── Clay.Laser.Export  laser export: parts nested on sheets -> kerf-compensated SVG for xTool Studio
                               ├── Clay.Guide         assembly guide: steps from the assembly order, pictures, page, PDF
                               ├── Clay.Plugins       plugin catalog (plugins/), runs as subprocesses, the output gate,
                               │                      placement as revisions, provenance in .clay/plugins/runs, rerun/revert
                               ├── Clay.Settings      workspace settings: printers (X1C, A1 mini), the measured fit and laser sheets
                               ├── Clay.Selections    surfaces the user picked in the viewer (.clay/selections)
                               ├── Clay.CurveSplit    the Curve split panel's state; its Preview runs Generating
                               │                      (clay-py curve-split) as a job -> .clay/out/curve_split/
                               ├── Clay.Scad          openscad runner + customizer param parser
                               ├── Clay.Studio        actions shared by the UI and the MCP tools
                               ├── Clay.Agent         Claude (Agent SDK sidecar) / codex exec session per project, with the turn guard
                               │                      (Clay.Agent.Guard: checks an assembly at turn end)
                               └── ClayWeb.MCP        MCP server at /mcp (streamable HTTP, JSON-RPC)
                                        ▲
             claude -p / Claude Code / Codex call these tools

native/capture   Swift CLI: Apple Object Capture photogrammetry, USDZ -> OBJ
py/              uv project, CLI `clay-py`: frames, normalize, analyze, views, compare, image3d,
                 negative, compose, fit, look, printability, mat, trace, mat-check, fit-coupon, mechanics,
                 laser-part, laser-check, laser-export, curve-split, plugin-check, pictures (`python -m clay_py.synth`, `clay_py.synth3d` and
                 `clay_py.synth_coupon`: test photos of flat tools, thick tools and the fit coupon).
                 Mechanics (docs/ASSEMBLY.md 3, docs/COMPLIANCE.md): mechanics.py runs it;
                 mechanics_catch.py measures each snap's catches (engage, passable);
                 mechanics_measure.py measures beams, rings, webs and springs from the mesh;
                 mechanics_flex.py checks their strain and forces; mechanics_sequence.py
                 finds the assembly order
plugins/         one folder per plugin (docs/PLUGINS.md): manifest.json, guide.md, its code and tests.
                 sdk/ holds clay_plugin.py (the protocol and a dev runner) and clay_region.py.
                 Textures, split, repair, simplify, thickness, tolerance, thread, gridfinity
                 baseplates and labels, lithophane, relief, emboss, print extras, STEP import,
                 mirror, fit to bed; library plugins (BOSL2, threadlib, threads-scad,
                 gridfinity, compliant snaps, pins, clips, hinges and springs) go on
                 OPENSCADPATH. An `own` plugin keeps its .venv here (ignored)
priv/library/    parametric fixtures and context (tape measure, drill, squares, cleat rail, ...)
priv/hardware/   the hardware catalog (index.json, written by build_index.py) and its generators
                 (screw, nut, washer, insert, magnet, bearing, pin, spring .scad)
priv/guide/      the assembly guide's HTML template
priv/laser/      the laser catalog, materials.json: the P3, materials with kerf, fits, stock and settings, and
                 the materials never to cut
priv/templates/  part templates (cleat holder, gridfinity bin, shadow board, drawer insert, hook, laser box,
                 kerf coupon)
priv/eval/       eval scenarios (files/: the .scad files, meshes and photos some start from). `bin/clay eval` runs Clay.Eval in a BEAM of its own beside the
                 service: it spawns the agent as Clay.Agent does, answers its questions by rule,
                 scores the result with the service's MCP tools and the project's files, and
                 writes eval/results/<time>/
local3d/         uv project, CLI `clay-local3d`: single photo -> mesh on the Apple GPU (Hunyuan3D-2mini);
                 `--serve` reads {"image","out"} JSON lines and keeps the model loaded
lib/clay_web/components/ui/  Kiln's component library, ClayWeb.UI (docs/DESIGN.md section 5); the
                 /design page (ClayWeb.DesignLive) is its living catalog
assets/css/      tokens.css (the --k-* tokens), theme.css (Tailwind theme), ui.css (library CSS),
                 then shell.css, chat.css, panels.css, viewer.css; app.css only imports
assets/js/viewer three.js scene viewer hook: role styles, select, move/rotate gizmo, section
                 on X/Y/Z, explode, motion scrubber (snaps to path corners), labels, measure,
                 send a view to the agent, and the agent's show_user pointing it; its Kiln
                 chrome (rail, toolbar, mode bars, selection bar, gizmo) is ui.js, styled
                 by assets/css/viewer.css, framed inside the shell's clay:insets
assets/viewer-test  standalone harness for the viewer; touch-check.js runs its touch checks in
                 WebKit with iPhone emulation (usage in its header)
```

Scenes (parts, fixtures, context, references, pins, anchors, motion, negative
space, fit checks, the manifest and the viewer events) are specified in
`docs/SCENES.md`. Tracing on the Clay mat is `docs/TRACING.md`, templates
`docs/TEMPLATES.md`, revisions `docs/HISTORY.md`, how the agent talks with
the user (questions as pictures, reply length, parts that go together)
`docs/AGENT.md`, hardware, joints, the mechanics check, the print export and
the assembly guide `docs/ASSEMBLY.md`, laser-cut parts and their SVG export
`docs/LASER.md`, and the agent eval suite
`docs/EVAL.md`, and plugins (the manifest, the runtime protocol, placement,
the three MCP tools, settings and the measured fit) `docs/PLUGINS.md`, and
the design language (Kiln: tokens, the `ClayWeb.UI` components, screen
blueprints) `docs/DESIGN.md`. Those files are the contracts; this one is the
map.

## Project layout on disk

A project is a directory under `CLAY_WORKSPACE` (default `~/Clay`),
so existing designs open as projects. Workspace-wide settings (the default
printer, measured fits) live in `<workspace>/.clay-settings.json`.

```
<slug>/
  <slug>.scad            main model (created from a template when missing)
  .clay/
    project.json         {"title", "main", "created_at", "agent_session_id"}
    chat.jsonl           one event per line (user, assistant, tool, question, render)
    media/               uploaded photos and videos (and Clay mat photos), untouched
    frames/<upload>/     frames extracted from videos
    recon/<job>/         reconstruction outputs (raw)
    reference.stl        normalized reference mesh, mm, sitting on z=0, centered in XY
    reference.glb        same, for the browser
    analysis.json        output of `clay-py analyze`
    analysis/*.png       section plots
    scene.json           the scene; absent means one part from the main .scad (docs/SCENES.md)
    clay.scad            generated library that part sources include
    objects/             scans imported as scene objects (normalized STL + GLB)
    traces/<ms>/         the newest 20 traces: outlines.json, preview.png, rectified.jpg
    history/<nnnn>/      revisions: root .scad files, scene.json, guide.json, thumb.png, meta.json (newest 100)
    guide.json           the assembly guide's steps, with the user's and agent's edits
    media/view_*.png     viewer snapshots sent to the agent
    out/scene.json       manifest of the last render, what the viewer loads
    out/objects/<id>.*   each object's STL in its own frame, with its cache sidecars (a laser part
                         also has <id>.laser.json, its layers, and <id>.marks.stl, its burn; a part
                         with volumes has <id>.body.stl and .body.json, its render before the carves)
    out/gen/             generated sources: the .scad of each library, primitive, outline and hardware
                         object, and a carved part's <id>.compose.json, the clay-py compose spec
    out/negative/        swept negatives, named by a hash of their inputs
    out/model.stl        the first part, for downloads and the slicer
    out/views.png        latest look at the scene (project thumbnail)
    out/looks/           the agent's looks (the latest 40)
    out/variants/        pictures of design choices from `variants`, never pruned
    out/fit/             last fit check: spec and collision STLs
    out/printability/    printability images per part
    out/laser/           laser check pictures per part
    out/fasteners/       last fastener check: spec and result
    out/mechanics/       last mechanics check: report.json, spec.json, issue_<n>.png, overview.png,
                         arrow_<n>.stl, copies_<id>.stl; guard.json (the report the turn guard settled)
    out/orient/<id>/     print orientation candidates and pictures
    out/guide/           the guide's step pictures while they're drawn
    out/curve_split/     the Curve split panel's previews (`clay-py curve-split`, docs/PLUGINS.md 8.1):
                         <id>/<key>/ with piece.bin, caps.bin, field.bin and result.json; the key
                         hashes the STL and the params, and the newest 3 per part stay
    plugins/runs/<run>/  one plugin run (docs/PLUGINS.md 4.7): request.json, run.json, in/, out/ (mesh
                         sources point here, never changed), stderr.log, events.jsonl, preview.png
    selections/<id>.json faces the user selected in the viewer, by triangle index of one STL
  export/                what the user takes away (docs/ASSEMBLY.md 4.4): <slug>.3mf, stl/<id>.stl,
                         plates/, bom.md, report.json, guide/step_<nn>.png, <slug>_assembly.html and .pdf;
                         laser/ (docs/LASER.md 5): sheets/*.svg and .png, parts/<id>.svg, settings.md, report.json
```

## CLI contracts

Every CLI prints progress as JSON lines on stdout and ends with exactly one
final line `{"event":"done", ...}` or `{"event":"error","message":...}`.
Exit code 0 on done, non-zero on error. Human logs go to stderr.

### native/capture (`clay-capture`)

```
clay-capture reconstruct --input <image dir> --output <file.usdz|file.obj> [--detail preview|reduced|medium|full|raw] [--ordering unordered|sequential] [--masking on|off]
  {"event":"progress","fraction":0.42,"stage":"..."}
  {"event":"done","output":"/abs/path","bbox_m":[x,y,z]}
clay-capture convert --input <mesh.usdz|.usd|.obj|.ply|.abc> --output <mesh.obj|.ply|.stl|.usda>
  {"event":"done","output":"/abs/path"}
```

### py (`uv run --project py clay-py ...`)

```
clay-py frames   --video V --out DIR [--max 60]                   -> {"event":"done","frames":[...],"count":N}
clay-py normalize --input MESH --out-stl R.stl --out-glb R.glb [--scale S | --known-length MM --axis x|y|z|longest] [--up y|z]
                                                                  -> {"event":"done","bbox_mm":[x,y,z],"triangles":N,"scale_applied":S}
clay-py analyze  --mesh R.stl --out-json A.json --out-dir DIR     -> {"event":"done","summary":"text for an LLM", ...}
clay-py views    --model M.stl [--ref R.stl] --out G.png [--size 1200]
                                                                  -> {"event":"done","path":G.png}
clay-py compare  --model M.stl --ref R.stl                        -> {"event":"done","bbox_delta_mm":[..],"mean_dev_mm":..,"p95_dev_mm":..,"max_dev_mm":..}
clay-py image3d  --image IMG --out MESH.glb [--provider auto|trellis|hunyuan]
                                                                  -> {"event":"done","output":..,"provider":..}
clay-py negative --mesh F.stl --poses P.json --clearance C --out N.stl
                                                                  -> {"event":"done","output":..,"volume_mm3":..,"triangles":..,"method":..}
clay-py compose  --spec S.json                                    -> {"event":"done","triangles":N,"volume_mm3":..,"pieces":{..},"hollows":N,
                                                                      "repaired":{..}|null,"effects":{id:{"removed_mm3","sealed","already"}}}
                                                                     or {"event":"error","code":"not_closed"|..,"message":..}: one part's body
                                                                     with its carves cut out (manifold3d); a failure writes nothing
clay-py fit      --spec S.json --out-dir DIR                      -> {"event":"done","pairs":[..],"verdict":"text"}
clay-py look     --spec S.json --out G.png                        -> {"event":"done","path":G.png,"cameras":[..]}
clay-py printability --mesh P.stl --out-dir DIR [--min-wall 1.2] [--max-overhang 45] [--on-bed]
                                                                  -> {"event":"done","summary":..,"issues":[..],"image":..,"stats":{..}}
clay-py mat      --out MAT.pdf [--paper letter|a4]                -> {"event":"done","output":..,"paper":..,"size_mm":[w,h],"preview":..}
clay-py trace    --image IMG --out-dir DIR [--paper auto|letter|a4] [--min-area 150]
                                                                  -> {"event":"done","outlines":..,"preview":..,"rectified":..,"paper":..,
                                                                      "count":N,"marker_rms_mm":..,"camera":{..},"warnings":[..]}
clay-py mat-check --image IMG [--paper auto|letter|a4]          -> {"event":"done","paper":..,"marker_rms_mm":..,"markers":N,"missing":..}
clay-py fit-coupon --image IMG [--paper auto|letter|a4]         -> {"event":"done","slip":0.1,"press":null,"holes":[..],"paper":..,"marker_rms_mm":..}
                                                                     or {"event":"done","refused":"how to retake the photo"}
clay-py fasteners --spec S.json --out-dir DIR                     -> {"event":"done","fasteners":[..],"issues":[..]}
clay-py mechanics --spec S.json --out-dir DIR                     -> {"event":"done","summary":..,"issues":[..],"groups":[..],"states":[..],
                                                                      "bodies":[..],"joints":[..],"sequence":{..},"copies_stl":{..},"timings":{..}}
clay-py orient   --mesh P.stl --out-dir DIR [--spec S.json] [--rotate RX RY RZ] [--image]
                                                                  -> {"event":"done","candidates":[..],"best":[rx,ry,rz],"shown":{..},"stl":..}
clay-py export3mf --spec S.json --out-dir DIR                     -> {"event":"done","file":..,"plates":[..],"sliced":..,"issues":[..],"contact_sheet":..}
clay-py plates   --spec S.json --out OUT.json                     -> {"event":"done","path":..,"plates":N}; OUT.json: the bed, the plates and each
                                                                      part's matrix and footprint (docs/ASSEMBLY.md 4.3)
clay-py plugin-check --stl A.stl [--stl B.stl ...]                -> {"event":"done","meshes":[{"path","triangles","bbox","closed","open_edges",
                                                                      "manifold","volume_mm3","components"}]}
clay-py laser-part --spec S.json                                  -> {"event":"done","stats":{..},"bbox":[..],"warnings":[..]}
clay-py laser-check --spec S.json --out-dir DIR                   -> {"event":"done","summary":..,"issues":[..],"image":..,"stats":{..}}
clay-py laser-export --spec S.json --out-dir DIR                  -> {"event":"done","sheets":[..],"parts":[..],"issues":[..],"contact_sheet":..,
                                                                      "total_time_s":..,"colors":{..}}
clay-py pictures --out-dir DIR P.png [P.png ...]                  -> {"event":"done","pictures":[{"path":DIR/0.jpg,"width","height"}]}
                                                                     (JPEG, long side <= 768, for the hosted model)
```

A plugin is a CLI of the same shape: one JSON request on stdin, JSON lines
out (`start`, `progress`, `log`, then one `result` or `error`), run in a
process group of its own so a timeout or a cancel ends everything it started
(docs/PLUGINS.md 3).

`clay-py mechanics` runs its probes and assembly sequence in a forkserver pool
of up to 6 workers; `CLAY_MECHANICS_WORKERS` overrides it (1 runs in one
process). `export3mf` slices with Bambu Studio's CLI (config `:bambu_cli`).

The spec formats for negative, compose, fit and look are in `docs/SCENES.md`; the mat,
trace, outlines.json and fit-coupon in `docs/TRACING.md`; fasteners (2.4), mechanics
(3.5), orient (4.2) and export3mf (4.3) in `docs/ASSEMBLY.md`; the laser commands
in `docs/LASER.md` (3 and 4).

## MCP tools (served by Clay at /mcp)

- Scene: `scene` (the tree with poses, sizes, anchors, parameters),
  `add_object` (`copy` duplicates one), `update_object`, `remove_object`, `pin` (keeps the world pose;
  `anchor` snaps to a parent's anchor; `at` mates the object's own anchor onto
  it and keeps it there as its sliders change), `set_motion` (presets `lift`,
  `slide_x`, ... or a keyframe path), `set_params` (scad sliders, a template
  part's `holds`, library params, primitive sizes), `library`.
- Parts from what's real: `templates`, `new_part` (a part from a template),
  `mat` (the printable mat's links), `trace` (a mat photo to outlines),
  `add_traced` (outlines as fixtures).
- Seeing: `look` (named views or azimuth/elevation, ortho, fit, zoom,
  center and size, section, highlight, hide, t, explode; saved under
  `.clay/out/looks/`), `show_user` (points the user's live viewer: camera in
  look's terms, selection, section, explode, t, guide step, tab; or opens a
  tool panel preset: Texture, Colors, Curve split; `Clay.MCP.Tools.View`), `variants` (a picture of each design option, rendered
  on a scratch copy), `render`,
  `check_fit` (pairs plus an image of the overlaps), `printability` (with an
  optional print orientation), `measure` (surface gap, a world box and its
  anchors, or two points).
- Assemblies (docs/ASSEMBLY.md): `hardware_catalog`, `add_hardware` (places
  catalog hardware, carves its holes, runs the fastener check), `bom`
  (`Clay.MCP.Tools.Hardware`); `joint`, `check_assembly`
  (`Clay.MCP.Tools.Mechanics`); `print_orientation`, `export_print` (the
  Bambu 3MF, sliced; `open: true` opens Bambu Studio) (`Clay.MCP.Tools.Export`);
  `guide`, `edit_guide`, `export_guide` (`Clay.MCP.Tools.Guide`).
- Laser (docs/LASER.md 6): `laser_materials` (the P3's materials and the
  ones never to cut; records the user's measured sheet), `laser_check` (a
  laser part's cuttability and etchability), `export_laser` (SVG sheets for
  xTool Studio) (`Clay.MCP.Tools.Laser`).
- Plugins (docs/PLUGINS.md 5): `plugins_search` (the user's words to a
  plugin), `plugin_describe` (params, examples, its guide), `plugin_run`
  (runs it, checks the output, places it as a revision; `rerun` and `revert`
  on an object a plugin made) (`Clay.MCP.Tools.Plugins`). Three tools whatever
  plugins exist: the catalog is data.
- Project: `list_projects`, `project_status`, `get_reference`,
  `compare_to_reference`, `rescale_reference`, `build_reference`, `ask_user`
  (tap-able options on the phone, as text or pictures), `show_image` (pushes an
  image into the chat), `history` (`save` names a version), `restore`, `diff`
  (revisions).
- Parity: `Clay.MCP.Parity` maps every UI event to the tools that do the same,
  or says why it is the user's alone; `test/clay/mcp_parity_test.exs` fails on
  a UI event without a row (docs/AGENT.md).

Every tool that changes the scene renders and returns a look; `render: false`
batches edits. Tools that read geometry re-render first, so edits the agent
made with its own file tools are always seen. A tool that crashes comes back as
an error result, not an HTTP 500.

The in-app agent is Claude Code (or `codex exec`) started with `cwd` = project
dir and Clay's MCP server in its config. Claude runs through a Node sidecar on
the Claude Agent SDK (`priv/agent/claude_sdk/turn.mjs`, `Clay.Agent.Claude`),
or as `claude -p` where config `:claude_transport` is `:cli`. It edits `.scad` files with its own
file tools; the system prompt is `Clay.Agent.Prompt`, and every turn's message
ends with `Clay.Agent.Prompt.reminder/1` (the reply length, plus the assembly
rules when the scene is an assembly). When a turn ends on an assembly whose
check is missing or stale, the turn guard runs `Clay.Mechanics.check/2`; errors
or `gravity_only` warnings the agent didn't put to the user send it one
follow-up turn, shown in the chat as a Clay note. A turn that changed anything
(with its follow-up) is saved as one revision labelled with the reply's first
sentence.
