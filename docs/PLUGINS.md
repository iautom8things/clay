# Plugins: one-call jobs the agent runs, with Clay's checks built in

This document is the contract for Clay plugins. It covers what a plugin is on
disk, how the host runs it, how its outputs become scene objects and
revisions, the three MCP tools the agent uses and the app's plugin UI. It is
for plugin authors and for contributors who work on the plugin host.

If code and this file disagree, fix one of them in the same change.

## Why

People ask for "texture this", "split this so it fits the A1 mini", "fix this
scan", "add an M8 thread", "make a gridfinity baseplate for this 412 x 297
drawer", "make a lithophane of this photo". Each is a known recipe (a
displacement pass, plane cuts with dowels, a repair ladder, a vendored
OpenSCAD library) that an agent writing code from scratch gets wrong in a
different way every time. A plugin is that recipe written once, with its best
practice as defaults, run by the agent in one call.

The design rests on a few decisions, and this contract keeps them:

- A plugin is a subprocess: JSON on stdin, JSON lines on stdout. A crash
  stays in its process, Elixir enforces the timeout, and GPL or AGPL code
  runs as its own program, never imported into clay-py.
- A manifest per plugin is the single source of what it is, what it takes and
  how the agent should use it. Search text, describe text and parameter
  checks all come from it, so they can't drift apart.
- Inputs are immutable. Every run writes new files, and the scene change it
  makes is a new revision with a provenance record, so undo is a restore.
- The host, not the plugin, validates outputs (closed, sane size, triangle
  cap) and draws the preview the agent looks at.
- The agent finds plugins through three fixed MCP tools (`plugins_search`,
  `plugin_describe`, `plugin_run`). Clay already has about 41 tools, and
  Codex handles deferred or changing tool lists badly, so the catalog is data,
  not tool definitions.

## 1. Kinds

| kind | takes | makes | in the scene | revision |
|---|---|---|---|---|
| `transform` | one object | one mesh | the object keeps its id and gets the new mesh; its old geometry becomes a hidden `source` object (4.5) | yes |
| `split` | one object | several meshes, plus hardware and joints | piece 1 keeps the id, the others are new parts pinned to it (4.5) | yes |
| `generate` | params, images, files | meshes or `.scad` files | new objects | yes |
| `analyze` | objects | images and a report | nothing | no |
| `export-extra` | objects | per-object print extras | the objects' `print.extras` (4.10) | yes |
| `library` | nothing | OpenSCAD files on the include path | nothing; the agent's `.scad` files `include` them (4.9) | no |

A plugin may also return a measured fit (`fit`, 3.4), which the host stores in
Clay's settings (4.11). The tolerance plugin's `record` mode does that.

## 2. On disk

### 2.1 Layout

Plugins live in the Clay repository, in `plugins/` (config `:clay,
:plugins_dir`). Each is a folder named by its id:

Hosted Clay loads only bundled first-party folders and rejects reloads and
runtime installation. Python commands, including export hooks, use `--no-sync`.

```
plugins/
  sdk/
    clay_plugin.py            the SDK and the dev runner (3.5), standard library only
    clay_region.py            regions (2.7), numpy
    tests/
  texture/
    manifest.json             the manifest (2.3)
    guide.md                  what plugin_describe prints after the params (2.8)
    main.py                   the entry point (runtime.entry)
    *.py                      the rest of its code
    textures/                 data it ships (here: procedural heightmaps)
    pyproject.toml, uv.lock   only with runtime.env "own" (2.2)
    tests/                    pytest, run as in 2.2
  bosl2/
    manifest.json             kind "library"
    guide.md
    lib/BOSL2/...             vendored, with its LICENSE
```

Rules:

- The folder name is the id: `[a-z0-9_]+`, unique.
- A plugin reads and writes only inside its own folder (read), the request's
  `in/` files and object STLs (read), `work_dir` and `out_dir` (write). It
  never writes in the project, the workspace or another plugin's folder.
- Vendored third-party code sits under the plugin's folder with its license
  file next to it, at a pinned release, listed in the manifest's `vendored`.
- `plugins/*/.venv/` is never committed.

### 2.2 Environments

`runtime.env` picks how the host starts the entry point. In every case the
host sets `PYTHONPATH` to `plugins/sdk` (so `import clay_plugin` works without
installing anything), `OPENSCADPATH` (4.9), `CLAY_PLUGIN_API=1`, and the
working directory to the run's `work_dir`.

| env | command | use it when |
|---|---|---|
| `clay-py` | `uv run --quiet --frozen --project <repo>/py python <plugin>/<entry>` | everything it imports is already in `py/pyproject.toml` (numpy, scipy, trimesh, manifold3d, fast-simplification, shapely, pillow, opencv, networkx, rtree, matplotlib). May import `clay_py` modules. |
| `own` | `uv run --quiet --frozen --project <plugin> python <plugin>/<entry>` | it needs anything else (build123d, pymeshlab, gflabel). Its own `pyproject.toml` (requires-python `>=3.12`, `[dependency-groups] dev = ["pytest"]`) and `uv.lock`, both committed. |
| `system` | `<plugin>/<entry>` (executable) | not Python. |

- A plugin never edits `py/pyproject.toml`. A new dependency means an `own`
  environment, so plugins never compete over one lock file.
- Code under GPL or AGPL (PyMeshLab, Tweaker-3) only runs in an `own`
  environment, in a plugin whose manifest `license` says so. clay-py never
  imports it, and no `clay-py` plugin imports it.
- The first run of an `own` plugin finds no `.venv`: the host runs `uv sync
  --frozen --project <plugin>` first (timeout 20 minutes), shown as the stage
  "Installing <title> (first run only)".
- Tests: `cd py && uv run pytest ../plugins/<id>/tests` for `clay-py`
  plugins, `uv run --project plugins/<id> pytest plugins/<id>/tests` for
  `own` ones. A plugin's `tests/conftest.py` puts `plugins/sdk` on
  `sys.path`, as the host's `PYTHONPATH` does at run time (copy
  `plugins/mirror/tests/conftest.py`).

### 2.3 The manifest

`plugins/<id>/manifest.json`. A transform (texture's, trimmed: the real one
also takes scale, rotation, projection, axis, direction, invert,
outside_only, keep_clear, edge_fade, resolution, max_triangles and an
optional `image` input):

```json
{
  "id": "texture",
  "version": "1.0.0",
  "api_version": 1,
  "title": "Surface texture",
  "summary": "Displaces a part's surface with a grip or decorative texture (knurl, diamond, hex, carbon, leather, wood, brick, voronoi or a photo) and keeps it watertight.",
  "kind": "transform",
  "category": "surface",
  "keywords": ["texture", "knurl", "knurled", "grip", "bumpy", "pattern", "leather", "wood grain", "hex", "carbon", "diamond", "voronoi", "brick", "displacement", "bumpmesh", "fuzzy"],
  "license": "LicenseRef-Clay",
  "vendored": [],
  "runtime": {"env": "clay-py", "entry": "main.py", "timeout_s": 300},
  "limits": {"max_triangles": 1500000, "max_growth_mm": 4},
  "capabilities": [],
  "inputs": [
    {"name": "object", "type": "object", "required": true,
     "description": "The part, fixture or scan to texture."}
  ],
  "params": {
    "type": "object",
    "properties": {
      "pattern": {"type": "string", "enum": ["knurl", "diamond", "hex", "carbon", "leather", "wood", "brick", "voronoi", "image"],
                  "default": "knurl", "description": "Which texture. image takes the image input."},
      "depth": {"type": "number", "x-unit": "mm", "minimum": 0.2, "maximum": 3, "default": 0.6,
                "description": "How far the texture stands out of the surface."},
      "region": {"type": "object", "x-clay": "region",
                 "default": {"exclude": [{"side": "top"}, {"side": "bottom"}]},
                 "description": "Which faces get the texture (docs/PLUGINS.md 2.7). By default every face but the top and the bottom."}
    },
    "required": []
  },
  "outputs": [{"name": "mesh", "type": "mesh", "description": "The textured object."}],
  "examples": [
    {"say": "texture the grip with 0.6 mm knurl, skip the bottom",
     "inputs": {"object": "grip"}, "params": {"pattern": "knurl", "depth": 0.6}},
    {"say": "give the lid a leather texture on the sides only",
     "inputs": {"object": "lid"}, "params": {"pattern": "leather", "region": {"include": [{"side": "sides"}]}}}
  ],
  "guide": "guide.md"
}
```

| field | required | meaning |
|---|---|---|
| `id` | yes | the folder name |
| `version` | yes | semver; recorded in every run |
| `api_version` | yes | `1`. The host refuses any other. |
| `title` | yes | 1 to 4 words, shown on the phone |
| `summary` | yes | one sentence, at most 160 characters, what it does in the user's terms; what search shows |
| `kind` | yes | section 1 |
| `category` | yes | `surface` (textures and reliefs), `fit` (split, tolerance, threads), `mesh` (repair and analyze), `organize` (gridfinity and labels), `print` (print extras), `import`, `library`. The Plugins sheet groups by it. |
| `keywords` | yes | 3 to 30 words or short phrases the user would say, synonyms included |
| `license` | yes | SPDX id of the plugin's own code. Clay's own code is `LicenseRef-Clay`; a plugin that imports GPL code is `GPL-3.0-or-later`. |
| `vendored` | no | `[{"name", "version", "license" (SPDX), "url", "path"}]`, every third-party file it ships; `path` exists |
| `runtime` | unless library | `{"env": "clay-py" \| "own" \| "system", "entry": file, "timeout_s": 1 to 600, default 120}` |
| `limits` | no | `max_triangles` (per mesh output, default 1,000,000; the host's cap is 3,000,000), `max_growth_mm` (transform and split: how far an output may reach past the input's box on any side, default 5) |
| `capabilities` | no | `["plan"]`: it answers `mode: "plan"` with a preview and no change (3.1) |
| `inputs` | unless library | slots, 2.5 |
| `params` | unless library | JSON Schema subset, 2.4 |
| `outputs` | unless library | 2.6 |
| `examples` | yes | at least 2 (1 for a library). `{"say", "inputs", "params"}`; a library's are `{"say", "scad"}`. The host validates every example's params and inputs against the manifest at load, so an example can't rot. |
| `guide` | yes | file name of the describe text, 2.8 |
| `library` | library only | `{"paths": ["lib"], "includes": ["BOSL2/std.scad"]}`: folders added to `OPENSCADPATH`, and the files an agent includes |
| `extras` | export-extra only | `{"schema": JSON Schema of this plugin's print.extras entry, "hook": entry file run at export}` (4.10) |

### 2.4 Params: the JSON Schema subset

`params` is `{"type": "object", "properties": {...}, "required": [...]}`. The
host knows exactly this subset, and refuses a manifest that uses anything
else:

- `type`: `number`, `integer`, `string`, `boolean`, `array`, `object`
- `description`: required on every property, one plain sentence
- `default`: required on every params property not in `required`. Stored
  `extras.schema` properties may omit defaults to keep optional plans absent.
- `minimum`, `maximum` (numbers); `enum` (strings or numbers); `pattern`
  (strings)
- `items` (one schema), `minItems`, `maxItems` (arrays)
- `properties` and `required` (objects, any depth); unknown keys in an object
  are errors, so a typo never passes silently
- `x-unit`: `mm`, `deg`, `%`, `mm/s`, `px`; describe prints it
- `x-clay`: what the host checks or resolves:
  - `region`: an object in the form of 2.7; the host resolves its object and
    selection references
  - `color`: `#rrggbb`
  - `catalog`: a hardware catalog item id (`priv/hardware/index.json`)
  - `printer`: a key of `Clay.Settings.printers/0` (4.11)

The host fills defaults, coerces numeric strings to numbers (Codex sends
"0.6"), and reports every problem at once: `params.depth: 12 is above the
maximum 3 (mm)`. The plugin gets the resolved params and never needs to
default anything itself.

### 2.5 Input types

`inputs` declares slots. `plugin_run`'s `inputs` maps slot names to values.

| type | the agent passes | the plugin gets in `request.inputs.<slot>` |
|---|---|---|
| `object` | an object id | `{"id", "name", "role", "stl", "sha256", "triangles", "bbox": {"min","max","size"}, "matrix" (16, world at t = 0), "source", "print", "color", "material", "hardware", "volumes", "joints"}`, plus `"neighbours"` and `"neighbours_left_out"` when the slot sets `"neighbours": true` |
| `objects` | a list of ids | a list of the above |
| `image` | a project-relative image (`.clay/media/...`) | `{"path", "sha256", "width", "height"}` |
| `file` | a project-relative file; the slot's `accept` lists extensions (`[".svg"]`, `[".step", ".stp"]`) | `{"path", "sha256"}` |

For `object`:

- The host renders the scene first, then copies the object's STL (its own
  frame, as `.clay/out/objects/<id>.stl`) to the run's `in/<id>.stl`; `stl`
  is that copy. A plugin never sees a file that later changes.
- `material` is the object's `print.material` or `pla`.
- `hardware` lists the hardware that carves holes in it or is pinned to it:
  `[{"id", "item", "length", "feature" (its holes entry for this object, or
  null), "copies": [[16], ...] (each copy's frame in this object's frame)}]`.
  `joints` lists the joints naming it, as stored in the scene. The split
  plugin uses both; others ignore them.
- `neighbours` (`object` slots only, asked for with `"neighbours": true`;
  texture does) lists the visible parts, fixtures, context and hardware
  around it that don't share its geometry: `{"id", "stl", "poses"}`, each
  pose a 16-number matrix in the object's frame, up to 97 sampled along the
  motion. It follows the stored motion path rather than both ends of a
  joint's travel, and measures against the object's first copy.
  `neighbours_left_out` says what it couldn't see in full: `{"id", "why"}`,
  with `why` one of `hidden`, `not rendered` or `failed`. A part that failed
  over an older render stays in `neighbours` with that last good STL and is
  listed here too. The copies are dropped when the run succeeds.
- `volumes` lists the volumes already baked into `stl` (holes Clay carves
  into a part and blocks it adds, docs/SCENES.md "Volumes"):
  `[{"id", "name", "kind"}]`, those on the object, or on the source a rerun
  reads, and on that object's sources. A plugin whose result would no longer
  match where a volume sits refuses, in its own words: `mirror` ("Mirroring
  the Stand would move its Hole off where it sits. Remove it, or ask in the
  chat to write it into the code first.") and `fit_bed` ("Shrinking the
  Stand to fit would shrink its Hole too."). The others keep the volumes in
  their result.
- Allowed roles: `part`, `fixture`, `context`, `reference`. Hardware,
  volumes and `source` objects are refused ("lid_src is the source of lid:
  run it on lid").

A slot is `{"name", "type", "required", "description", "accept"?, "neighbours"?}`.

The host checks file and image paths during planning and again before copying.
Rendered object STLs, region STLs, selections and copy destinations use the
same project path check. It rejects symlinks in any component, including links
whose targets are inside the project and dangling links.
Region inputs check cached merged meshes before renaming and check the final
input path before passing it to the plugin.

### 2.6 Output types

The manifest declares `outputs` (`{"name", "type", "description"}`; a
`split` declares one `mesh` output, `piece`, that repeats). The result lists
what was made (3.4).

| type | file | becomes |
|---|---|---|
| `mesh` | an STL in `out_dir` (binary or ASCII), millimetres, in the input object's own frame for transform and split, Z up, on z = 0 for generate | an object with `source: {"type": "mesh", "file": ".clay/plugins/runs/<run>/out/<file>"}` |
| `scad` | a `.scad` file in `out_dir`, self-contained apart from `include <.clay/clay.scad>` and library includes | the host copies it to the project root as `<object id>.scad` (never over an existing file: `<id>_2.scad`), so the user's sliders and history cover it, and adds an object with a `scad` source |
| `image` | a PNG in `out_dir` | shown in `plugin_run`'s result and the chat card, nothing else |

`data` in the result (3.4) carries a report; it needs no output entry.

### 2.7 Regions

Texture, emboss and print extras act on part of a surface. A region picks
faces of the input mesh, in the input object's own frame:

```json
{"include": [rule, ...], "exclude": [rule, ...]}
```

A face is in the region when it matches any `include` rule (or `include` is
missing or empty) and no `exclude` rule. A rule is one of:

| rule | matches faces |
|---|---|
| `{"side": "top" \| "bottom" \| "front" \| "back" \| "left" \| "right", "within_deg": 30}` | whose normal is within `within_deg` (default 30) of +Z, -Z, -Y, +Y, -X, +X |
| `{"side": "sides", "within_deg": 30}` | whose normal is within `within_deg` of horizontal |
| `{"normal": [x, y, z], "within_deg": 30}` | whose normal is within `within_deg` of that direction |
| `{"box": [[x0, y0, z0], [x1, y1, z1]]}` | whose centroid lies in that box (mm) |
| `{"z": [z0, z1]}` | whose centroid height lies in that band |
| `{"inside": "<object id>"}` | whose centroid lies inside that scene object's solid: the agent adds a primitive (a box around the grip, role `reference`) and names it |
| `{"near": "<object id>", "mm": 2}` | whose centroid lies within `mm` of that object's surface |
| `{"selection": "<selection id>"}` | the user picked in the viewer (4.13) |
| `{"component": "largest" \| n}` | of one connected body (0-based, largest first) |
| `{"part": {"at": [x, y, z], "face": i, "area_mm2": a, "part_mm2": t, "stl_sha256": "<hex>"}}` | of one part of the mesh's part tree: the part at that point, of that area (below) |

**Part rules.** The part engine (`assets/js/viewer/parts.js`, and its twin
`py/src/clay_py/parts.py`, bit for bit) builds a merge tree over the mesh's
faces: faces join across weak creases first, so every node is a part that
stops at a crease, a neck or a sharp CAD edge, and each node is one range of
faces. Colors mode paints parts, and Curve split marks its piece with them.
A part rule names one node by where it was clicked and how big it was:

| field | required | meaning |
|---|---|---|
| `at` | yes | a point on the surface in the object's own STL frame, mm |
| `area_mm2` | no, > 0 | the part's area when it was picked; without it, the natural part at `at` (the highest node below the natural level, 0.75), which is what the agent sends |
| `face` | no, integer ≥ 0 | the STL facet clicked, valid on `stl_sha256`'s render |
| `part_mm2` | no, > 0 | the whole object's surface area then, to follow a uniform rescale |
| `stl_sha256` | no, 64 hex | the render `face` indexes |

On the render it was made on (`stl_sha256` equals the input's `sha256`) the
rule resolves exactly: the node on `face`'s chain with exactly that area. On
another render the face is the one nearest `at` (a rule more than
max(1 mm, 1 % of the diagonal) off the surface fails), and the node is the
one on its chain nearest `area_mm2` by ratio. When `part_mm2` differs and
`at`, scaled by the square root of the area ratio about the origin or the
bounding-box centre, lands closer to the surface, the object was rescaled and
the area scales with it. Following a changed render is approximate on noisy
scans, so print_extras rewrites the rule for the new render and warns
(4.10). The host checks a part rule's fields and doesn't resolve it.

A part rule's faces are its node's with the border snapped to the crease
(`refine`). Below the natural level a node's border follows its leaves
(pieces of up to 0.06 % of the area), which can sit as much as a leaf across
off the crease it stands near. The faces within three quarters of a leaf of
the border go again to the inside or the outside by the minimax rule over
each edge's unsmoothed crease, so the border lands on the strongest crease
between them. A small part keeps its middle, and a hole in it keeps its
faces. The rule's own `face` always stays in. Where a part meets another
part painted the same colour, its border stays put, so the two stay joined.
The viewer and print_extras paint the refined faces; the viewer's hover
shows them once it rests.

The host resolves references at every schema depth, including array items,
before the plugin runs. Callers pass IDs only; supplied `file` or `stl`
reference objects are rejected. Selections need the input object ID and its
current STL hash, and every resolved path must stay in the project without
symlinks. For example, `{"inside": "grip_zone"}`
becomes `{"inside": {"id": "grip_zone", "stl": "<abs path of that object's
STL placed in the input's frame>"}}`, and `{"selection": "sel_..."}` becomes
`{"selection": {"id", "file"}}` after checking the selection was made on the
same STL (same `sha256`), else the run fails with "The selection was made on
an older lid: select it again." `plugins/sdk/clay_region.py` evaluates a
resolved region:

```python
import clay_region
mask = clay_region.select(vertices, faces, region, sha256=obj["sha256"])   # numpy bool array, one per face
```

`faces` must keep the STL's order (`trimesh.load(path, process=False)`) for
part rules, and `sha256` is the input's, so a rule made on that render
resolves exactly. Python code that works with parts directly uses
`clay_py.parts` (`prepare_stl`, `resolve`, `faces`, `refine`, `follow`, and
`replay(tree, items, refine=True)` for a stroke list, smaller parts on top
and parts of one key joined).

A selection may also carry painted `strokes` (4.13): ordered ops, each
`{"add": bool}` with `"all": true`, `"faces": [indices]` or `"dabs": [[x, y,
z, r, nx, ny, nz], ...]` (a brush of radius `r` mm at a point, on faces
facing within 84° of the dab's normal). Dabs cover part of a face, so a
plugin that subdivides asks for a superset first and refines after:

```python
coarse = clay_region.select(v, f, region, superset=True)
# ... subdivide; parent[i] is sub-face i's original face ...
if clay_region.has_strokes(region):
    fine = clay_region.fine(v, f, region, sub_v, sub_f, parent)
```

### 2.8 The guide

`guide.md` is what `plugin_describe` prints after the params: plain text for
the agent, at most 6,000 characters (the host cuts the rest and says so). It
carries the per-plugin guidance the system prompt doesn't, in these headings:

- **Use it for**: the requests it answers, and what to use instead nearby
  ("for a part you write in OpenSCAD, BOSL2's `texture=` is lighter").
- **Best practice**: the defaults to apply without being asked, and why in a
  few words ("skip top and bottom: the bottom must stay flat on the bed").
- **Params that matter**: which to set from the user's words.
- **Caveats**: what goes wrong and how it shows.
- **After it runs**: the checks to run next (`printability`,
  `check_assembly`), and what to ask the user.

A library's guide is mostly idioms: the include lines and short, tested
snippets.

## 3. Runtime protocol

### 3.1 The request (stdin)

One JSON object on one line, ending in a newline. The host keeps stdin open
(an Erlang port can't close it without closing the whole port), so a plugin
reads exactly one line and never reads stdin to its end. Shown here
pretty-printed:

```json
{
  "api_version": 1,
  "plugin": {"id": "texture", "version": "1.0.0", "dir": "/path/to/clay/plugins/texture"},
  "run_id": "20261003-141502-texture-a1b2",
  "mode": "run",
  "project": {"dir": "/path/to/workspace/knob", "slug": "knob", "title": "Knob"},
  "inputs": {"object": {"id": "knob", "stl": ".../.clay/plugins/runs/20261003-141502-texture-a1b2/in/knob.stl", "...": "2.5"}},
  "params": {"pattern": "knurl", "depth": 0.6, "region": {"exclude": [{"side": "top"}, {"side": "bottom"}]}},
  "out_dir": ".../runs/20261003-141502-texture-a1b2/out",
  "work_dir": ".../runs/20261003-141502-texture-a1b2/work",
  "context": {
    "printer": {"id": "x1c", "title": "Bambu Lab X1C", "bed": [256, 256, 250], "usable": [244, 244, 250]},
    "printers": {"x1c": {}, "a1mini": {}},
    "fit": {"press": 0.05, "slip": 0.2, "free": 0.4, "hole": 0.0, "slop": 0.15, "source": "default"},
    "catalog": "/path/to/clay/priv/hardware/index.json",
    "openscad": "/opt/homebrew/bin/openscad",
    "openscadpath": "/path/to/clay/plugins/bosl2/lib:...",
    "clay_py": "/path/to/clay/py"
  },
  "limits": {"timeout_s": 300, "max_triangles": 1500000}
}
```

- `mode` is `run`, or `plan` for plugins with the `plan` capability: work out
  and return what it would do (meshes for the preview, a summary), and the
  host places nothing.
- `context.printer` is the printer the run is for: a `printer` param when the
  plugin has one, else the default printer (4.11). `context.fit` is the fit
  for that printer and the first object input's material.
- Paths are absolute. `out_dir` and `work_dir` exist and are empty.

### 3.2 Events (stdout)

One JSON object per line. Anything else on stdout breaks the protocol: the
host keeps it in `events.jsonl` and otherwise ignores it, so logs go through
`log` or stderr.

```
{"event": "start", "pid": 4242}
{"event": "progress", "stage": "Subdividing", "fraction": 0.25}
{"event": "log", "message": "subdivided 18,204 faces to 812,440"}
{"event": "result", "summary": "...", "outputs": [...], "warnings": [...], "data": {...}}
{"event": "error", "message": "knob isn't closed: run repair first.", "detail": "traceback or numbers"}
```

- `start` comes first: the plugin's pid for diagnostics (uv sits
  between the host and Python).
- `progress`: `stage` is a few words the phone shows; `fraction` (0 to 1) is
  how far along the whole run is, optional.
- Exactly one `result` or `error`, last. `error.message` is one or two plain
  sentences the agent can act on or pass on; `detail` goes to the run's log,
  not to the agent.
- stderr is free text. The host keeps its last 200 lines in the run folder.

### 3.3 Exit codes, timeouts, cancellation

| exit | meaning | the host |
|---|---|---|
| 0 | a `result` was sent | validates and places it |
| 1 | user error, an `error` was sent | returns its message as an error result |
| 2 | bad request (unreadable, wrong `api_version`) | "texture couldn't read Clay's request: <message>" |
| other, or 0 without a result | crash | "texture crashed: <message or last stderr line>" |

If a plugin exits before the host writes its request, the host still drains its
events and reports its exit code and last stderr line through the same error
result. A closed stdin port does not raise in the caller.

- The host starts the plugin in a process group of its own (uv, Python and
  whatever the plugin starts, an OpenSCAD included). After
  `runtime.timeout_s` it sends SIGTERM to the group, then SIGKILL after a
  one-second grace period, and reports "texture took longer than 300 s and
  was stopped." Cleanup continues if the parent exits first and also runs
  on normal exit or loss of the calling Elixir process. `start.pid` is
  diagnostic data; it does not select a process to kill. Stdout is capped at
  16 MiB per run and 1 MiB per JSON line.
- Cancel (the phone's Cancel on the progress banner) does the same and
  reports "Cancelled from the phone." The first-run `uv sync` of an `own`
  plugin can be cancelled the same way.
- A failed, timed out or cancelled run changes nothing in the project; its
  folder stays for inspection (4.7).

### 3.4 The result

```json
{"event": "result",
 "summary": "Knurled the knob 0.6 mm deep at a 3 mm pitch; the top and bottom are plain.",
 "outputs": [{"name": "mesh", "type": "mesh", "file": "knob.stl"}],
 "warnings": ["The knurl fades out within 1 mm of the top edge."],
 "data": {"triangles_before": 18204, "triangles_after": 812440},
 "preview": {"views": [{"title": "Close-up", "center": [0, -20, 10], "size": 30}]}}
```

- `summary`: one or two plain sentences, what was made first, with sizes.
  It labels the revision (first sentence, 80 characters) and the chat card.
- `outputs[]`: `{"name", "type", "file"}` (a transform returns one mesh, or
  none when there is nothing to do, and nothing changes) plus, for objects the host adds or
  changes, any of: `id` (a wish; the host keeps it unique), `label` (the
  object's name), `role` (generate only; default `part`), `color`, `print`
  (`{"rotate", "plate", "material", "test"}`, docs/ASSEMBLY.md 4.1),
  `extras` (`{plugin_id: entry}`, merged into `print.extras`, 4.5.4),
  `defines` (scad), `transform`, `parent`, `anchor` (generate). A `split`
  lists its pieces in order, piece 1 first.
- `warnings`: plain sentences the agent sees and the chat card lists.
- `data`: anything else; kept in `run.json`, summarised nowhere.
- `preview`: optional look hints (the `views`, `section`, `explode` and `t`
  that `Clay.Assembly.look/2` takes), when the default (4.4) would miss what
  matters.
- `place` (split, and generate when it pins things): scene additions,
  4.5.3.
- `extras` (export-extra): `{object_id: entry}`, 4.10.
- `fit`: `{"printer", "material", "press", "slip", "free", "hole", "slop", "note"}`, 4.11.

### 3.5 The Python SDK and the dev runner

`plugins/sdk/clay_plugin.py`, standard library only (Python 3.10 and up). The
host puts its folder on `PYTHONPATH`.

```python
import clay_plugin as cp

def main(req):
    cp.progress("Loading", 0.05)
    ...
    if bad:
        raise cp.UserError("knob isn't closed: run repair first.")
    return {"summary": "...", "outputs": [{"name": "mesh", "type": "mesh", "file": "knob.stl"}]}

if __name__ == "__main__":
    cp.run(main)
```

| function | does |
|---|---|
| `request()` | reads one line of stdin once, checks `api_version`, emits `start` |
| `progress(stage, fraction=None)` | a progress event |
| `log(message)` | a log event |
| `out_path(req, name)` | absolute path in `out_dir` for a plain file name |
| `result(summary, outputs=(), warnings=(), **fields)` | the result event (once) |
| `error(message, detail=None)` | the error event (once) |
| `run(main)` | calls `main(request())`; a returned dict becomes the result; `UserError` exits 1 with its message; any other exception exits 3 with "<id> failed: <Type>: <message>" and the traceback as `detail` |
| `UserError` | a failure the user can act on |

The dev runner runs a plugin exactly as the host starts it, without Clay:

```
python3 plugins/sdk/clay_plugin.py run plugins/texture \
    --object object=/path/knob.stl --input image=/path/photo.jpg \
    --params '{"pattern": "hex"}' [--mode plan] [--printer a1mini] [--out DIR]
```

It fills param defaults from the manifest, builds the request (default fit,
the printers, `OPENSCADPATH` from every library plugin), streams events to
stderr, prints the final event and the run folder, and fails when an output
file is missing. It doesn't validate meshes: that is the host's job (4.3).

## 4. The host

### 4.1 Discovery and manifest validation

`Clay.Plugins.Registry` reads every `plugins/*/manifest.json` at boot and on
`Clay.Plugins.reload/0`, and keeps the valid ones. A manifest is valid when
every rule of 2.3 and 2.4 holds, its entry file exists, its guide exists, its
`vendored` and `library` paths exist, and every example validates. Invalid
ones are kept with their errors (all at once, each prefixed with the field):
`plugins_search` leaves them out, `plugin_describe` and the Plugins sheet
show "broken: <errors>", and the log says so once (at notice level). A
manifest's examples are checked against its inputs and params once the rest
of it holds.

### 4.2 A run, step by step (`Clay.Plugins.run/3`)

1. Resolve: the plugin exists, isn't a library, isn't broken. Only one run
   per project at a time: a second gets "split is still running on lid,
   started 40 s ago."
2. Validate `inputs` against the slots and `params` against the schema (2.4),
   all problems at once.
3. Render the scene (`Clay.Assembly.render/2`, `views: false`; another
   object failing doesn't stop the run, an input failing does), then make the
   run folder (4.7), copy object STLs to `in/`, resolve regions (2.7), write
   `request.json`.
4. Start the process (2.2) under a Port; stream `progress` into the job
   (`Clay.Jobs`, kind `plugin`, stage "<title>: <stage>") and `on_progress`.
5. On `result`: validate the outputs (4.3). A rejected output fails the run
   with status `rejected`, nothing placed.
6. `analyze` and `plan`: no scene change, no revision. Draw the preview and
   return.
7. Otherwise: `History.checkpoint(project, "Before <title> on <id>", source)`
   (skipped when nothing changed since the last revision), place the outputs
   (4.5) in one scene change, render, and check every placed object rendered
   (a `scad` output that fails to render is taken back out, and the run is
   `rejected` with OpenSCAD's error). Record the baseline hashes (4.6).
8. Draw the preview (4.4), checkpoint again labelled with the summary's first
   sentence, write `run.json` (4.7), append the chat card (6.1), return.

`source` is `"agent"` when the MCP tool called it and `"user"` from the app.

### 4.3 The validation gate

Every declared output must be a regular file with a plain name in `out_dir`.
The host rejects linked files and linked directories between the project root
and the output before measuring, hashing or placing it. Project downloads and
plugin assets use the same path check. The trusted root's ancestors resolve to
their real paths, so OS aliases such as macOS's `/var` still work. The root
itself and components below it cannot be links. These checks do not lock the
filesystem against concurrent renames. Isolating workers is a separate
concern.
Generated SCAD files also check their project destination before copying.
URLs and chat pictures derive relative paths against the canonical project
root, so trusted ancestor aliases do not expose absolute paths in cards or URLs.

The Gridfinity label preview encodes imported paths and colors as quoted SCAD
values with literal Unicode, so quotes or backslashes in a project path cannot
become SCAD code and supplementary Unicode characters still name the right file.

`clay-py plugin-check --stl A.stl [--stl B.stl ...]` checks meshes (host
owned, `py/src/clay_py/plugin_check.py`):

```
-> {"event": "done", "meshes": [{"path", "triangles", "bbox": {"min", "max", "size"}, "closed": bool,
     "open_edges": n, "manifold": bool, "volume_mm3", "components": n}]}
```

`closed`: after welding vertices within 1e-5 mm, every edge is shared by an
even number of faces, so a pinch edge where two sheets meet (common in parts
cut with a swept negative) still counts, as in `printability`; `open_edges`
counts the others. `manifold`: manifold3d accepts the mesh after its own
`merge()` (`status` NoError). A mesh that can't be read has `error` and
`triangles: 0`; one with coordinates that aren't numbers has `finite: false`.
The gate, per mesh output:

- it reads and has at least one triangle; triangles at most the manifest's
  `max_triangles` and never more than 3,000,000
- every bbox side is between 0.1 and 2,000 mm and finite
- transform and split outputs lie within the input's box grown by
  `max_growth_mm` on every side. In a run, one exception: a cut connector
  may reach into the addition its owner accepted (docs/COMPLIANCE.md "Cut
  inspection"), with exactly the retained bytes. A plan never takes it.
- an output placed as a `part` is `closed` and `manifold`. Other roles (a
  repaired scan kept as a reference) may be open, with a warning.
- more than one component in a part is a warning ("lid has 2 separate
  bodies"), not a rejection

Failing any rule rejects the run with the reason: "texture's output was
rejected: knob.stl isn't closed (212 open edges). Nothing changed." A cut
plan that is rejected keeps its retained candidate in `run.json`, marked
`inspection_only`, with its `data` and `admission`: the gate's measured
growth refusal (`code`, `file`, the output's retained `role`, `reach_mm`,
`allowed_mm`, `status: "refused"`) when that was the reason.

### 4.4 The preview

After placing, the host draws one look (`Clay.Assembly.look/2`, saved as
`.clay/plugins/runs/<run>/preview.png`, 1000 x 1000):

- transform: the object highlighted, two views: iso, and a close-up of its
  middle (`zoom` 2.5)
- split: the pieces and new hardware, iso with `explode: 0.6`
- generate (and a transform with `place: "new"`): the new objects
  highlighted, iso and top
- export-extra: the parts it set extras on, highlighted, iso
- analyze and plan: the plugin's own `image` outputs; plan with mesh outputs
  gets a look of them drawn from the run folder

`preview` hints from the result replace the default views. A plugin can't
know the final ids of what it adds, so a hinted view without `fit` or
`center` frames the objects the run placed. A plan that returns its own
`image` (split's pieces pulled apart with the cuts numbered) uses that as its
preview. `plugin_run` returns the preview and up to two of the plugin's own
images.

### 4.5 Into the scene (`Clay.Plugins.Place`)

#### 4.5.1 New objects (generate)

Each output becomes an object: id from the output's `id` (made unique; else
from its file name), name from `label`, role (default `part`), source per
2.6, colour from `color` or the next part colour, `print` and `extras` as
given. Outputs without a `parent` move together, 20 mm to the +X side of
every printed part's world box (on z = 0 for those without a `transform`), so
a baseplate's tiles stay laid out as in the drawer and land beside what the
project already has; in an empty project nothing moves. When the only part
is a new project's untouched starter box (`Clay.Projects.placeholder?/2`: the
project's main .scad, as created, with nothing pinned or joined to it), the
generated parts replace it rather than print beside it. A generate's
`place` names its outputs `@<output name>` (the first of that name) and
`@<output name>_<k>` (the k-th, from 1).

A transform with `plugin_run`'s `place: "new"` keeps the input and adds
`<id>_<plugin>`: a plain object (no `derived`) in the input's role, pinned to
the input and moved along +X by the output's width plus 10 mm.

#### 4.5.2 Derive (transform, and piece 1 of a split)

The object keeps its id, joints, children, pose, `print` and name, and gets
the new mesh. Its previous geometry moves to a new hidden object:

```json
{"id": "knob_src", "name": "Knob (before Surface texture)", "role": "source",
 "source": {"type": "scad", "file": "knob.scad", "defines": {}},
 "parent": "knob", "transform": {"translate": [0, 0, 0], "rotate": [0, 0, 0]}, "visible": false}

{"id": "knob", "role": "part", "...": "everything as before, except",
 "source": {"type": "mesh", "file": ".clay/plugins/runs/20261003-141502-texture-a1b2/out/knob.stl"},
 "derived": {"from": "knob_src", "plugin": "texture", "run": "20261003-141502-texture-a1b2", "output": "mesh"}}
```

In one scene change:

1. Add `<id>_src` (or `_src2`, `_src3`, the first free) with the object's
   current `source` and `derived` (a chain: texturing a repaired scan), role
   `source`, `visible: false`, pinned to the object with the identity
   transform.
2. Set the object's `source` to the output mesh and `derived` to the run.
3. Every hardware object whose `holes` names the object also names
   `<id>_src` with the same feature: the source carves the holes before the
   plugin sees the mesh, and the object's own key stays for the fastener
   check and the BOM.
4. The object's volumes move to `<id>_src`, keeping their anchor and
   transform (the source sits on the object with the identity transform).
   The plugin was given the object's final STL, so its result already has
   them, and the source bakes them the same way, carves and adds alike, so
   the source's render and a rerun's input agree. A volume added after the
   run pins to the object and is baked into the plugin's result, never into
   its input. The result is a mesh with no code, so an add made then keeps
   none of the source's pockets or holes open (docs/SCENES.md, "Protected
   cuts (R)").

Why this shape: joints, the guide, `print`, the fixtures in its pockets, the
hardware in its holes and other parts' `clay_box(id)` all keep naming the
same id, so nothing downstream changes.

The scene support this needs:

- Role `source`: geometry a plugin made another object from. It renders,
  publishes its anchors and carves hardware holes, and is never printed,
  checked, exported, drawn or put in the guide. Every consumer that filters
  `role == "part"` already skips it; mechanics' bodies are `part`, `hardware`
  and `context`; `look` skips invisible objects.
- Object field `derived`: `{"from", "plugin", "run", "output"}`, written only
  when set. `from` names an object of role `source`. A staged cut (4.5.5)
  adds `cut_role`, `model-piece` or `connector`, on parts only. A later
  derive keeps it on the part and leaves it off the new source.
- An object with `derived` publishes the anchors of `derived.from`
  (recursively), since its mesh is in that object's frame. So `pin ... at`,
  glob anchors (`screw_*`) and mates keep working.
- Hardware `holes` keys may name `part` or `source` objects, and
  `Clay.Hardware.hole_rows/4` builds rows for both. A source's teardrops
  follow the print orientation of the object made from it
  (`Clay.Scene.owner/2`).
- `print.extras` (4.10).
- Removing a derived object also removes its sources, unless another object
  still uses one (a split's pieces share theirs), and the volumes on them.
  Giving a derived object a new `source` (`update_object`) drops its
  `derived` and its sources the same way, and what was pinned to them, such
  as their volumes, moves to the object. A source that something is made
  from can't be removed on its own: the error says to `revert` the object or
  remove it.
- `Clay.Scene.sources_of/2` (the chain, nearest first), `derived_from/2` and
  `owner/2` (what a source ends up as) answer the questions above.
- `Clay.Scene.change/2` public: `fun.(scene)` returns `{:ok, scene, value}`
  or `{:error, msg}`, under the per-project lock, validated, saved.

Sliders: a derived object has no sliders of its own. The Tune tab shows its
root source's (`set_params` on the source), and the object goes stale (4.6).

#### 4.5.3 Split

The input is derived from piece 1 (4.5.2). Pieces 2 to n become new parts
`<id>_2`, `<id>_3`, ... pinned to the input with the identity transform,
named "<name>, piece k", in the input's colour and material, with the
output's `print.rotate`, and `derived` pointing at the same source with
their output name.

`place` adds hardware and joints and moves existing joints. Strings starting
with `@` name outputs (`@piece_2`) or the input (`@input`), and the host
substitutes the final ids:

```json
"place": {
  "hardware": [{"id": "lid_cut1_dowel_1", "item": "dowel_6", "length": 30, "parent": "@piece_1",
                "transform": {"translate": [40, 12, 80], "rotate": [0, 0, 0]},
                "holes": {"@piece_1": "press", "@piece_2": "press"}, "name": "Dowel, cut 1"}],
  "joints": [{"id": "lid_cut1_dowel_1_in", "type": "press", "a": "@lid_cut1_dowel_1", "b": "@piece_1",
              "hardware": ["lid_cut1_dowel_1"], "axis": [0, 0, 1],
              "purpose": "Dowel 1 of cut 1 is pressed into lid with a drop of glue; lid_2 goes on over it."},
             {"id": "lid_cut1", "type": "glue", "a": "@piece_2", "b": "@piece_1",
              "purpose": "Two 6 x 30 mm dowels, glued, join lid_2 to lid across the cut at z = 80."}],
  "repoint": {"roof_fix": {"b": "@piece_2"}}
}
```

A cut is a `glue` joint: the dowels align it, and each dowel has its own
`press` joint into piece 1 so the mechanics check sees what holds it. A
`press` joint across the cut would be probed without its dowels and fail.
`curve_split` writes one `glue` joint and no hardware (8.1).

- Hardware has no `anchor` (meshes publish none of their own); `transform` is
  in the parent's frame, which for pieces is the input's frame. One object per
  dowel or pin. Its `id` is a wish made unique; joints may name hardware by
  the wished id (or `@<wished id>`), and the host substitutes the final one.
- Joints validate as any joint (docs/ASSEMBLY.md 3.1); ids are made unique.
  `@` names in a joint's `purpose` are substituted too, so the sentence names
  the final ids.
- `repoint` moves an existing joint's `a` or `b` from the input to a piece
  (the split plugin decides from where the joint's hardware copies sit).
- Everything a run added is listed in its `run.json`, so `rerun` and `revert`
  can take it out again.

#### 4.5.4 Export extras and fits

`extras` from an export-extra result merge into each named object's
`print.extras.<plugin id>` (replacing that plugin's entry; an empty entry
`{}` removes it). An output's own `extras` (3.4) go on the object the output
becomes: a `print_extras` entry adds its `paint` and `filaments` to the
part's own and sets its `settings` over them, so emboss's colour keeps the
part's fuzzy skin; any other plugin's entry replaces that plugin's. `placed`
records them as `merged_extras`, so a rerun and a revert take exactly those
back out. A `fit` goes to `Clay.Settings.put_fit/3` (4.11) with the run's id;
no scene change and no revision, and the run text says what was saved.

#### 4.5.5 Staging a cut

`Clay.CutConnections.stage/3` turns a retained cut candidate (a bundle from
`Clay.CutPlan.lookup/4`, docs/COMPLIANCE.md "Cut inspection") into a staged
scene, without saving it. It reads the producer's own record, never Run's
`outputs`, which drop print and id fields. Apply (4.5.6) calls it on the
live scene. Staging alone is not admission, owner consent or qualification.

- **References.** Each model piece and connector output defines one
  `@cut/<cut>/<model-piece|connector>/<index>` reference, with its retained
  bytes' hash. Uses are each connection's hosts and connector, its relations'
  `a`, `b` and `flex.body`, and the selected half. Every reference is checked
  across the whole result first: a duplicate or malformed definition, or a use
  of an unknown one or of the wrong role, refuses the whole stage.
- **Ids.** The input keeps its id as model piece 0, and its old geometry
  becomes `<id>_src` as in 4.5.2. The other pieces take `<id>_<k>` and the
  connectors `<id>_key_<n>`, uniqued against the scene and everything staged
  before anything resolves. A latch is `<key>_to_<host>`, uniqued against the
  scene's joints and the staged ones.
- **Resolution.** Only those declared fields take final ids. A purpose, a
  label or a path that looks like a reference stays as written.
- **Objects.** Every piece and connector is a part pinned to the input with the
  identity transform, since the meshes are in its frame, and with
  `derived.cut_role`. A connector's print keeps the output's valid fields
  (`rotate`, `plate`, `material`, `test`, `spares`) and takes the input's
  material and `spares: 1` only where they are absent. Its `print.rotate` is
  how it prints, never how it sits. It carries the one `cut_connection`
  (docs/SCENES.md), checked against the bundle's hashes and profile.
- **Relations.** A Snap connection has one latch per host: `a` and
  `flex.body` the key, `b` that host, `repeat: false`, with the axes as
  retained. A Press connection keeps the relations its producer retains, none
  today. Neither turns the Glue placement evidence a plane plan retains into a
  joint. A Glue, None or legacy candidate's placement evidence goes in as
  ordinary `place` additions (4.5.3), aliases and purpose text included.
- The staged scene must pass `Clay.Scene.validate/1`, and staging returns the
  `placed` record, the reference-to-id map and the selected half's id.

#### 4.5.6 Applying a cut

The owner's Apply commits a retained candidate:
`Clay.Plugins.run(project, %{"plugin" => "split" | "curve_split", "candidate" =>
%{"id" => key, "manifest_sha256" => sha}, "actor" => scope})`. `actor` is the
owner's `%Clay.Accounts.Scope{}`, an in-process struct that no JSON argument can
be, so an agent's `plugin_run` can't apply a cut. It is Clay Local only, and
every joint family needs the owner's accepted inspection (docs/COMPLIANCE.md,
"Cut inspection").

An Apply is a run of its own, one per project like any run. It never runs the
plugin:

1. Recovery first finishes any Apply a crash left in flight (below). An Apply of
   a candidate the live scene already holds returns that run and changes nothing.
2. `Clay.CutPlan.copy/4` copies the whole bundle, which the run keeps as
   `candidate/`. Its outputs, connector evidence and preview overlays are copied
   into `out/`, each checked against its retained hash.
3. The run-mode gate (4.3) measures those exact bytes. A Snap or Press connector
   may reach past its part only into the addition its owner accepted
   (`Clay.CutConnections.allowance/4`).
4. Staging (4.5.5) runs on the live scene, which must be byte for byte the
   canonical scene the candidate was planned on (`Clay.Scene.canonical/1`).
5. `Clay.CutConnections.publish/5` commits. It holds the History lock
   (`Clay.History.hold/3`) and reads the owner's accepted inspection through
   `checked_read/4`. Then it checks for a cancel and for write permission, and
   rehashes every retained file and every live file the capture observed: the
   input's render, each object's render, source, dependencies and literal
   imports, the hardware catalog and the generated library. One
   `Clay.Scene.change/2` then compares the live scene with the captured one
   again, stages again on it, saves the "Before <plugin> on <input>" revision and
   saves the staged scene. That rename publishes the cut. The After revision,
   labelled with the plan's summary, is saved before History lets go.
6. Outside every lock it renders, posts the card and writes `run.json`. A render
   that fails after the commit is reported as the run's `render_error`, and the
   cut stays.

Each lock is taken once, History before Scene, since a `:global.trans` nested on
the same id releases the outer lock when it returns. A covered write (the scene,
a History restore, settings) that begins before the inspection read settles
revokes the acceptance, so the Apply refuses. A scene write after that read and
before the scene lock makes the scene compare refuse. A settings write after the
read lands after the cut. A restore that starts then waits for the History lock,
and its "Before restoring" revision keeps the cut.

A refused Apply changes nothing: no scene write and no revision, and its `out/`
and `candidate/` go. Its `run.json` says `rejected`, `stale`, `cancelled` or
`timeout`. The one exception is a failure inside the scene change after the
Before revision is saved (a crash, or a disk error writing `scene.json`): that
revision stays, a copy of the unchanged files.

**In flight.** Until it finishes, an Apply's run folder holds `commit.json` with
the run's data, and `run.json` comes last, so `Runs.list/1` never shows half an
Apply. The next run on the project, of any plugin, first calls
`Clay.Plugins.Run.recover/1`. A run the live scene names was published: it gets
its After revision unless one already names it, then its render, card and
`run.json`, once each. A run only a revision names was published and then taken
out, and is recorded as done. A run nothing names never changed the scene: its
bytes and the hidden bundle copy go, and `run.json` says it was interrupted.

**Undo is Remove.** An Apply's `run.json` has no top-level `before`, so no card
offers to restore one; `history` holds its `before` and `after` revisions.
`plugin_run {"revert": id}` with any piece or connector of the cut takes the
whole cut out (4.6). Piece 0 gets back its name, colour and print where they
still have what staging gave them, and its cut role from before the cut, so a
cut of an earlier cut's piece leaves that piece hosting its connector. A later
run on piece 0 or on any piece, and a joint the cut didn't add that names
something it added, refuse the Remove until they are taken out. The Remove of a
cut doesn't offer its "Before removing" revision either. A rerun of a cut
refuses: plan it again and apply the new candidate. Deleting a connector or one
of its hosts on its own refuses and points to this Remove.

**What it doesn't close.** A source write between the rehash and the rename
lands as a later edit, and Stale flags the pieces once that source renders. A
native agent writing `.clay/scene.json` between `Scene.change`'s read and its
rename loses that write, as with any scene change. What the capture couldn't hash
(an include it couldn't resolve, a computed import, an import with no file, a source
too big to scan, a file outside the project's roots) is never checked: the inspection lists it as a notice for the owner
(docs/COMPLIANCE.md, "Cut inspection"). Neither are the host code and runtime
dependencies the capture lists, since what commits is the plan's own bytes. A Snap
or Press connector whose profile isn't released refuses at the gate (step 3).

### 4.6 Stale, rerun, revert

After each render, the host knows each derived object's source STL hash.
`run.json` keeps `baseline`, the hash of `derived.from`'s rendered STL right
after placing (not of the `in/` copy, which another `clay_self` could make
differ by a byte). An object is **stale** when its `from` object's current
STL hash differs, or its `from` is itself stale.

- A neighbour (2.5) doesn't count: `run.json` keeps no hash of one, so moving
  or editing a part beside a textured one stales nothing. Rerun the texture.
- Editing a volume its source carries (4.5.2 step 4) changes the source's
  STL, so it stales the object too. The object's "Out of date" notice then
  names the volumes a re-run bakes in, by kind: "Re-run Surface texture to
  carve Hole and add Block."
- `Clay.Plugins.stale(project, scene) :: %{id => "knob_src changed since texture ran"}`
- `Clay.Plugins.scene_lines(project, scene)`: lines for the `scene` tool:
  `knob: made by texture 1.0.0 from knob_src (run 20261003-141502-texture-a1b2)`
  and, when stale, `knob is stale: knob_src changed since texture ran. plugin_run {"rerun": "knob"} updates it.`
  (or `knob_src2 is stale itself` for the top of a chain)
- `plugin_run {"rerun": "knob"}` runs the same plugin with the same params
  (any `params` given override) on `from`'s current render, and swaps the
  outputs in one scene change: the object keeps its id; for a split, the old
  pieces 2 to n, hardware and joints the old run added are replaced by the
  new run's. A rerun of a chain reruns from the bottom up. Volumes stay: a
  piece the rerun puts back under its id keeps its volumes, and the change
  ends by dropping the volumes whose part didn't come back.
- `plugin_run {"rerun": "label_1"}` on an object a generate run added (no
  `derived`; the newest `ok` generate run whose `placed.added` names it) runs
  that plugin again with the same inputs and params (any `params` given
  override) and swaps every output of the old run: outputs that get an old id
  back keep that object's name, colour, parent, anchor and transform (labels
  pinned onto a bin stay on its tabs; a lithophane made wider stays where it
  stood), and the old run's `.scad` copies are deleted once the new ones
  render. `run.json` is agent-writable, so only names in it that resolve to a
  root-level `.scad` file inside the project, through no symlink, are
  deleted. `revert` on such an object says to `remove_object` it, or to restore
  the run's `before` revision.
- `plugin_run {"revert": "knob"}` takes a plugin's change back out, later than
  a restore can: the object gets `knob_src`'s `source` and `derived` back,
  `knob_src` goes, the pieces, hardware and joints the run added go, and the
  `<id>_src` keys come out of hardware `holes`. The volumes `knob_src`
  carved move back to `knob`, and those on the pieces go. One revision, "Removed
  Surface texture from knob", after a "Before removing Surface texture from
  knob" checkpoint, and a line in the chat. Naming anything the run added
  takes the whole run out. A later run on the object or on anything the run
  added refuses the revert ("knob was changed by grow after this run"), and
  so does a joint the run didn't add that names one of those objects. A cut
  piece keeps its `cut_role` through the revert of a later transform.
- A rerun may name non-object inputs in `inputs` (`{"rerun": "knob",
  "inputs": {"image": ".clay/media/photo.jpg"}}`): they replace the old run's;
  object inputs always come from the old run.
- Export warns about stale objects (issue `plugin_stale`).

### 4.7 Runs and provenance

```
<project>/.clay/plugins/runs/<run id>/
  request.json     what the plugin got
  run.json         below
  commit.json      an Apply in flight (4.5.6); gone once run.json is written
  candidate/       an Apply's pinned cut bundle
  in/              input copies, and region objects placed in the input's frame
  out/             what the plugin wrote; mesh sources point here, so it never changes
  work/            scratch, deleted after a successful run
  stderr.log       the last 200 lines
  events.jsonl     every event
  preview.png
```

Run ids are `YYYYMMDD-HHMMSS-<plugin>-<4 hex>`. `run.json`:

```json
{"id": "20261003-141502-texture-a1b2", "plugin": "texture", "version": "1.0.0", "api_version": 1,
 "manifest_sha256": "...", "title": "Surface texture", "kind": "transform",
 "status": "ok", "source": "agent", "at": "2026-10-03T14:15:02Z", "duration_s": 38.2,
 "args": {"plugin": "texture", "inputs": {"object": "knob"}, "params": {"depth": 0.6}},
 "inputs": {"object": {"id": "knob", "sha256": "...", "file": "in/knob.stl", "source": {"type": "scad", "file": "knob.scad"}}},
 "params": {"pattern": "knurl", "depth": 0.6, "region": {"exclude": [{"side": "top"}, {"side": "bottom"}]}},
 "outputs": [{"name": "mesh", "type": "mesh", "file": "out/knob.stl", "sha256": "...", "triangles": 812440,
              "bbox": {"min": [], "max": [], "size": []}, "closed": true, "manifold": true, "object": "knob"}],
 "placed": {"mode": "derive", "object": "knob", "source": "knob_src", "added": [], "hardware": [], "joints": [], "repointed": {}},
 "baseline": {"knob_src": "sha256 of its STL after placing"},
 "summary": "...", "warnings": [], "error": null,
 "before": 13, "revision": 14, "rerun_of": null,
 "host": {"openscad": "2026.09.29", "py_lock_sha256": "...", "plugin_lock_sha256": null}}
```

`status` is `ok`, `error`, `rejected`, `cancelled` or `timeout`. A run also
records `mode` (`derive`, `new` or `plan`), `object` (its first object
input), `preview` (relative to the run folder), `hardware_items` (`{id:
"dowel_6 x 30"}` for what it added) and, after a fit, `fit_saved` (the
sentence `plugin_run` returned). `placed` also lists `files` (`.scad` files a
generate copied into the project) and `extras` (objects given print
extras).

Pruning, when a run starts: keep every run that the current `scene.json` or
any revision's `scene.json` in `.clay/history/` names, plus the newest 20;
delete the rest. A restore therefore always finds its meshes.

### 4.8 History

A run that places anything is one revision (step 8 of 4.2), labelled with
its summary's first sentence, after a "Before <title> on <id>" checkpoint
when there were unsaved changes. Revisions already hold `scene.json` and the
root `.scad` files, which is everything a run changes, and the meshes they
point to never change, so `restore` undoes a run with no new history code.
The chat card's Undo restores `before`.

### 4.9 Libraries on the OpenSCAD path

A `library` plugin ships OpenSCAD files. At boot (and on reload) the host
sets `OPENSCADPATH` in Clay's own environment to the plugins' `library.paths`
(absolute, joined with `:`, after any `OPENSCADPATH` already set), so every
OpenSCAD Clay starts sees them: renders, `clay-py look`, plugins, and the
agent's own shell (it inherits the environment). A `.scad` file then writes
`include <BOSL2/std.scad>`.

- The render cache can't see into library files (`Clay.Assembly.Sources.deps/2`
  skips includes found on OpenSCAD's own path), so a scad job's inputs add
  `Clay.Plugins.library_fingerprint/0`: the sha256 of every library plugin's
  id and version. Bumping a vendored version re-renders what uses it.
- Templates in `priv/templates` may include libraries the same way.
- `plugin_run` on a library answers "bosl2 is a library: include it in your
  .scad. plugin_describe shows how."

### 4.10 Export extras

An export-extra plugin adds things to the Bambu 3MF that geometry can't
carry: AMS colour painting, fuzzy skin, per-object settings. Two halves:

1. **At `plugin_run`** the plugin works out each object's entry (resolving a
   region to triangle indices, checking setting names) and returns
   `extras: {"hook": {"settings": {"wall_loops": "6"}}}`. The host validates
   each entry against the manifest's `extras.schema` and stores it in the
   object's `print.extras.<plugin id>`. It is scene data, so revisions,
   restore and the run record cover it. Files an entry needs (a triangle
   list) stay in the run's `out/` and are named by project-relative path.
2. **At export**, `Clay.Plugins.export_hooks(scene)` returns, per
   export-extra plugin that some printed part has an entry for, the hook's
   command (as 2.2, entry `extras.hook`) and those parts:
   `[%{plugin: id, command: [argv], env: [{name, value}], objects: %{part_id => entry}}]`.
   `Clay.Plugins.ExportHooks.skipped(scene)` lists `{part_id, plugin_id}` for
   entries of plugins that aren't installed. The exporter runs
   each hook after it has written the 3MF's files and before it zips and
   slices, with this request on stdin:

```json
{"api_version": 1, "stage": "export3mf", "plugin": {"id", "version", "dir"},
 "package_dir": "/abs/tmp/3mf", "project": {"dir": "/abs/project"},
 "objects": [{"id": "hook", "object_id": 2, "name": "Hook", "stl": "/abs/export/stl/hook.stl",
              "rotate": [0, 0, 0], "extruder": 1, "extras": {"settings": {"wall_loops": "6"}},
              "matrix": [16, row-major: the part's own frame to the 3MF object's mesh],
              "source_sha256": "of the part's rendered STL now"}],
 "filaments": [{"slot": 1, "material": "pla", "color": "#f59e0b"}],
 "printer": {"id": "x1c"}, "work_dir": "/abs/tmp/work"}
```

   The hook edits files under `package_dir` in place (the one place a plugin
   edits its input) and returns a result with a summary and warnings. Paths in
   entries are relative to `project.dir`. The export may drop or reorder a
   mesh's faces, so a hook finds faces it picked in the part's own frame by
   their position through `matrix`, not by index. A hook error is an export
   error issue `extras_failed` with its message: nothing is zipped or sliced,
   and `export_print` returns the error.

print_extras' entry (its manifest's `extras.schema`) holds `settings`
(Bambu's per-object keys), `fuzzy_skin` (`mode` "object", or "painted" with a
face set) and `paint`: each item a colour and material with either a face set
(`faces`, a project-relative `.npz` in the run's `out/` with the faces'
indices and centroids, under `key`) or a `volume` (a project-relative closed
STL in the part's own frame, as emboss makes for a coloured letter), plus
`mesh_sha256` of the STL the faces were picked on. Another plugin may write a
print_extras entry for a part it makes (emboss does) in the same shape.

**Paint (print_extras 1.3.0).** Paint settles to one colour per face: the
`paint` param's entries go after the kept ones, later over earlier, and each
stored entry holds exactly the faces no later entry covers. New paint left
with no faces goes with a warning ("… is under later paint, so no face shows
it: list bigger parts first"), and stored paint left with no faces goes, and
with it its filament slot, except paint kept under Colors strokes (below).
The run's summary counts the faces each new paint shows after settling.

- **Erasers.** Paint in the part's own colour and material takes earlier
  paint off its region. It is stored as
  `{"erase": true, "color", "material", "region"}`, with no face set and no
  filament, so when the part changes and the run re-resolves its paint, the
  eraser takes it off again. The hook skips erasers. A new eraser that takes
  nothing off is dropped with a warning; a stored one that no longer does is
  dropped without one.
- **`repaint: true`** drops every stored entry whose region is exactly one
  part rule (`{"include": [{"part": …}]}`, what Colors mode makes), keeps the
  rest under, and appends `paint` in order. With `paint: []` it takes all
  Colors paint off. The kept entries are rebuilt from their regions, so what
  the old strokes covered shows again. A kept entry that no face shows stays
  with `count` 0 and no filament slot, and later runs keep it, until the
  strokes over it go. One whose region can't be rebuilt (a `near` or
  `inside` rule names a part only the host can place) keeps its stored faces,
  and the run warns when new paint takes some of them for good; paint under
  such an eraser keeps its stored faces too, since they hold its work.
- **Part rules follow the render.** Every part rule is stored for the render
  it resolved on: its `face`, `area_mm2`, `part_mm2` and `stl_sha256` are
  rewritten (2.7), so the viewer replays it exactly. Its faces are refined
  (2.7), as the viewer draws them: its border with this run's other part-rule
  paint in the same colour and material stays put. Colors sends its strokes biggest part
  first, so with later over earlier a smaller part sits on top. An agent's
  rule (`at` alone) becomes a full rule. When a rule was made on another
  render of the part, the run warns: "{part} changed since it was painted: its colours
  followed by part size. Check them in Colors."
- **The view.** `view` is `{"file", "colors"}`: `file` is
  `out/<id>.paint.bin`, one byte per STL face, 0 for no paint and k for the
  k-th entry of `paint` (from 1); `colors[k - 1]` is that entry's colour,
  `null` for an eraser. Erasers, colour volumes and paint with `count` 0 have
  their place in the list but own no faces. The hook skips erasers and paint
  with `count` 0. The manifest passes `{url, colors}` on as the row's
  `paint` while `mesh_sha256` matches the render, and the viewer draws it as
  a film.
- **Cap.** A part takes at most 200 face-paint entries (paint and erasers);
  over that the run fails with "Too many strokes on {part}: merge some
  colours."

The optional `seam` plan requires a supported `position` and a nonblank
viewing-angle `note`. Each `enforce` or `avoid` face set requires its original
`region`, project-relative `.npz` `faces`, `key`, positive `count` and
nonnegative `area_mm2`. Malformed plans fail scene admission. Save object and
selection IDs in these regions, never host-resolved paths. After geometry
changes, the host resolves these IDs into the current run before the plugin
recomputes face sets. New or refreshed seam masks must not overlap; a conflict
stops the run without replacing the saved plan. Before invoking an export hook,
the host checks each exported part's saved seam archives with the project path
policy, including every parent directory. Linked or missing archives stop
export. Python archive readers also reject symlinks in the file, its parents
and the project root, opening components relative to directory descriptors so
link substitutions cannot redirect a read. Preview reads use the same guard.

An entry may carry `"filaments": [{"color": "#ffffff", "material": "pla"}]`:
the exporter adds those slots (deduplicated) before it builds the project
config, and the hook's `filaments` lists every slot, so the hook maps
colours to slots itself. `print.extras` is validated by
`Clay.Plugins.extras_errors/1`: entries of installed plugins against their
schema; an entry for a plugin that isn't installed is kept and the export
warns that it was skipped.

### 4.11 Settings: printers and the measured fit (`Clay.Settings`)

Printer choices, custom printers, measured fits and preferences live in each
tenant's `settings` JSON column. Runtime readers pass the project to
`Clay.Settings`; account readers pass `Clay.Accounts.Scope`. The local owner
imports `<workspace>/.clay-settings.json` once without changing the file.
Config `:clay, :settings_file` can select the import source. Its format is:

```json
{"version": 1, "printer": "x1c",
 "fits": {"x1c/pla": {"press": 0.05, "slip": 0.15, "free": 0.3, "hole": 0.05, "slop": 0.12,
                      "measured_at": "2026-10-04T10:00:00Z", "run": "20261004-100000-tolerance-c3d4",
                      "note": "0.15 slides, 0.10 binds; M8 thread at slop 0.12 turns by hand"}}}
```

Fit values are mm per side:

| key | default | meaning, and who reads it |
|---|---|---|
| `press` | 0.05 | gap for a press fit (a dowel tapped in). Split's dowel holes, the mechanics check's press play. |
| `slip` | 0.2 | gap for a sliding fit (a lid slides on, a dowel slides in). Split's slip holes and dovetails, `clay_fit("slip")`. |
| `free` | 0.4 | gap for a running fit (a hinge pin turns, print in place). Hinges, `clay_fit("free")`. |
| `hole` | 0.0 | extra diameter added to every hole `clay_holes()` carves, on top of the catalog's allowances. |
| `slop` | 0.15 | BOSL2's `$slop`: `$slop = clay_fit("slop");` after the BOSL2 include. |

Unmeasured readers use the defaults above. Tenant-aware API:

- `printers(scope_or_project) :: %{id => printer}` merges saved custom printers
  with the built-in catalogue:
  - `x1c`: "Bambu Lab X1C", bed [256, 256, 250], usable [244, 244, 250],
    machine "Bambu Lab X1 Carbon 0.4 nozzle", process "0.20mm Standard @BBL
    X1C", filaments pla "Bambu PLA Basic @BBL X1C", petg "Bambu PETG HF @BBL
    X1C", abs "Bambu ABS @BBL X1C"
  - `a1mini`: "Bambu Lab A1 mini", bed [180, 180, 180], usable [168, 168,
    180], machine "Bambu Lab A1 mini 0.4 nozzle", process "0.20mm Standard
    @BBL A1M", filaments pla "Bambu PLA Basic @BBL A1M", petg "Bambu PETG HF
    @BBL A1M" (no ABS profile for it)
- `printer(scope_or_project, id) :: printer`: nil selects the tenant's default
  printer, or `x1c` when none is saved.
- `fit(scope_or_project, printer_id, material)` returns the five fit values and
  `"source" => "default" | "measured"`.
- `put_fit(scope_or_project, printer_id, material, map) :: {:ok, fit} | {:error, msg}`: every
  value between 0 and 1 mm (`hole` between -0.3 and 0.5)
- `preferences(scope)` reads the saved map; `put_preferences(scope, map)` merges
  preferences under a tenant row lock. Fits use `put_fit`.
- `export(session) :: {:ok, json} | {:error, :forbidden}`: an active hosted
  session's own tenant's `printer`, `printers` and `fits`, nothing else.

The legacy arities without a scope retain local file behavior for standalone
geometry callers. Browser, MCP and project jobs use the tenant-aware arities.

A hosted worker has no tenant row. Its session's `restore` carries the export,
which the driver writes to `/work/runner/settings.json` and names as
`:settings_file`; the worker's project has no tenant, so it reads that file.
It is a copy per session: a fit saved on /fit reaches the next session, and
`put_fit` refuses on the worker.

Parts carry no printer: a part's fit is its `print.material` on the default
printer.

### 4.12 Elixir API (`Clay.Plugins`)

- `list/0` (valid manifests), `broken/0` (`[{dir, errors}]`), `get/1`, `reload/0`
- `search(query, opts \\ []) :: [{manifest, score}]` (4.14)
- `describe(id) :: {:ok, text} | {:error, msg}`
- `run(project, args, opts) :: {:ok, run} | {:error, msg}`: synchronous;
  `opts`: `source` (`:agent` | `:user`), `on_progress`. `args` is
  `plugin_run`'s arguments.
- `start(project, args, opts) :: {:ok, job_id} | {:error, msg}`: the same,
  returning once the job starts, for the app (`source` defaults to `:user`)
- `cancel(project) :: :ok | :none`; `running(project) :: %{title, object, at} | nil`
- `runs(project) :: [run]` newest first, from `run.json`; `get_run(project, id)`
- `stale/2`, `scene_lines/2` (4.6)
- `openscad_path/0`, `library_fingerprint/0` (4.9)
- `export_hooks/1`, `extras_errors/1` (4.10)

### 4.13 Viewer selections

The viewer's Select surface mode: tap a face to
select it and the faces around it whose normals are within 20° (a "bucket
fill" of that face), tap again to add, long-press to remove; Send pushes
`viewer:selection` `{object, triangles: [indices]}` with the view's snapshot
fields (`png`, `camera`, ...). The mode starts from the **Select surface**
button beside the selected object's chip (parts, fixtures and context
objects rendered from STL), and its bar shows the face count with Cancel,
Clear and Send. `Clay.Selections.save/3` writes
`.clay/selections/<id>.json`:

```json
{"id": "sel_1696341234", "object": "knob", "stl_sha256": "...", "triangles": [0, 1, 5], "at": "..."}
```

and the view goes to the composer as a snapshot whose line adds `[selected
surface: sel_1696341234 (1,204 faces on knob)]`. Triangle indices are in the
order of the object's STL as rendered, which the run's `in/` copy keeps. A
selection nested in a param (print_extras' `paint[].region`) isn't resolved
by the host, so print_extras reads `.clay/selections/<id>.json` itself and
checks the hash the same way.

`save/4` takes `base: true` to hash the STL the object was made from (a
derived object's `from`, so a texture rerun can still use it) and `strokes:`
for painted strokes (2.7), stored as `"strokes"`; `triangles` is then the
faces any stroke may touch. The Texture panel saves its paint this way.

### 4.14 Search

BM25 (k1 = 1.2, b = 0.75) over one document per plugin: id, title and
keywords three times, summary twice, the examples' `say` and the category
once. Tokens are lowercase `[a-z0-9]+` runs; stop words (a, an, the, this,
that, it, for, of, to, with, and, my, on, in, make, please, can, you, add,
put, give, want, need, i, me, is, are, so) are dropped, since a request's verb
says nothing about which plugin; a trailing `ing`, `ed`, `es` or `s` comes off words longer than 4
letters. Up to 5 hits with a score above 0.

## 5. MCP tools (`Clay.MCP.Tools.Plugins`, lib/clay/mcp/tools/plugins.ex)

`plugins_search`
: `{query: string, kind?: enum of the kinds}`. Description: "Find a plugin
  for a job: texturing, splitting to fit a printer bed, repairing or
  simplifying scans, tolerance tests, threads, gridfinity, labels,
  lithophanes and embossing, AMS colours and fuzzy skin, STEP import. Pass
  the user's own words." Text:
  ```
  Plugins for "knurl the grip":
  1. texture (transform): Displaces a part's surface with a grip or decorative texture (knurl, diamond, hex, ...) and keeps it watertight. Say: "texture the grip with 0.6 mm knurl, skip the bottom".
  2. bosl2 (library): BOSL2 for your .scad: threads, hinges, snap joiners and knurled cylinders. Say: "knurl the cap".
  plugin_describe the one you pick before its first plugin_run.
  ```
  No hit: `No plugin matches "x".` then every plugin, one line each, grouped
  by category.

`plugin_describe`
: `{plugin: string}`. Text:
  ```
  texture 1.0.0: Surface texture (transform, LicenseRef-Clay).
  Displaces a part's surface with a grip or decorative texture ... and keeps it watertight.
  Input object (required): The part, fixture or scan to texture. It keeps its id; its old geometry stays as <id>_src.
  Params:
  - pattern (string, default "knurl"; knurl, diamond, hex, carbon, leather, wood, brick, voronoi, image): Which texture. image takes the image input.
  - depth (number, mm, default 0.6, 0.2 to 3): How far the texture stands out of the surface.
  - region (region, default {"exclude": [{"side": "top"}, {"side": "bottom"}]}): Which faces get the texture.
  Output: the object, textured, in place.
  Examples:
  - "texture the grip with 0.6 mm knurl, skip the bottom": {"plugin": "texture", "inputs": {"object": "grip"}, "params": {"pattern": "knurl", "depth": 0.6}}
  Limits: 1,500,000 triangles, 300 s.
  <guide.md>
  ```
  A library prints its include lines, examples as `.scad` snippets, and its
  guide. A broken plugin prints its errors.

`plugin_run`
: ```
  {plugin?: string,
   inputs?: {slot: object id | [object ids] | project-relative path},
   params?: object,
   place?: "derive" | "new"     transform only: "new" keeps the original and adds <id>_<suffix>
   plan?: boolean               plugins with the plan capability: show, change nothing
   rerun?: object id            4.6
   revert?: object id           4.6
  }
  ```
  `plugin` is required unless `rerun` or `revert` is given. Description:
  "Run a plugin (find one with plugins_search, read plugin_describe first).
  Clay renders the inputs, runs it, checks the output (closed, size,
  triangles), puts it in the scene and saves a revision. Returns a picture:
  look at it. rerun remakes an object a plugin made, with new params or after
  its source changed; revert takes a plugin's change out." Text:
  ```
  texture 1.0.0 made knob from knob_src: 42 x 42 x 18 mm, 812,440 triangles, closed. 38 s.
  Knurled the knob 0.6 mm deep at a 3 mm pitch; the top and bottom are plain.
  Warning: The knurl fades out within 1 mm of the top edge.
  Saved as revision #14; restore #13 to undo.
  Saved: .clay/plugins/runs/20261003-141502-texture-a1b2/preview.png
  ```
  plus the preview image (the last line names each picture, so `show_image`
  can put one in the chat). A rerun's first line says "remade". A split's
  first line names every piece with its size ("split 1.0.0 cut lid into 2
  pieces: lid (120 x 80 x 40 mm), lid_2 (...)"), then "Added 4 dowel_6 x 30
  (lid_cut1_dowel_1, ...), joints lid_cut1, lid_cut2." and "check_assembly
  next: the pieces are an assembly now." An analyze run returns "thickness
  1.0.0 looked at knob; nothing changed.", its summary, its `data` as one
  line per key when short, and its images. A plan says "planned this;
  nothing changed." A revert: "Removed Surface texture from knob: it has
  knob_src's geometry again, and knob_src is gone." with the revision line
  and a look. A fit: "Saved the PLA fit for the X1C: slip 0.15, press
  0.05, free 0.3, hole +0.05, $slop 0.12. Parts use it from their next
  render." Errors and rejections are `isError: true` with the message.

All three are in the agent's tool list from the start and never change shape,
whatever plugins exist.

## 6. In the app

### 6.1 The chat card

A finished run appends a chat entry of kind `plugin`:

```json
{"kind": "plugin", "run": "20261003-141502-texture-a1b2", "plugin": "texture", "title": "Surface texture",
 "status": "ok", "objects": ["knob"], "summary": "...", "warnings": [],
 "params": [["Pattern", "knurl"], ["Depth", "0.6 mm"]],
 "image": ".clay/plugins/runs/20261003-141502-texture-a1b2/preview.png", "before": 13, "revision": 14}
```

`ClayWeb.PluginComponents.chat_card/1` draws it in the log like the `files`
card, compact so it fits the chat pane on a phone: the preview as a 96 px
square beside "Surface texture · knob" and the summary (tap the preview to
enlarge), then the params as small chips (in the manifest's order, each
one that differs from its default, and any of the first three the agent gave
even at its default when it is a number or a word, with its unit, a region in words such as "top" or "sides except a box"; at most
6), warnings on amber, and two
buttons: **Undo** (only when the run saved a revision: restores `before`,
with the History toast "Undone, back to #13." and its own Undo) and
**Details** (the run in the Plugins sheet). A plan says "A plan: nothing
changed yet." When the run's outputs include a picture the plugin drew (a
lithophane lit from behind, labels in their colours), the card shows that
instead of the preview. Failed and rejected runs get a compact card with the
message and no buttons, except an agent's plan that fails, which only the
agent sees; a cancelled run gets one line. The entry also carries
`mode` and, for failures, `message`.

### 6.2 Progress

A run is a `Clay.Jobs` job of kind `plugin` from start to finish, whoever
started it, with stage "Surface texture: Subdividing", so the existing job
banner shows "Surface texture" over "Subdividing" and the bar. The banner gets
a **Cancel** button for kind `plugin` (`Clay.Plugins.cancel/1`). A failed or
cancelled plugin job gets no banner: its chat card says so (and a rerun or
revert started in the app also shows a flash). The agent's `plugin_run` waits
for the job, so the phone shows progress while the agent's tool call is open.
A rerun or revert from the app ends in the History toast ("Re-ran Mirror on
bracket.", "Removed Mirror from bracket.") with Undo.

### 6.3 The Plugins sheet

The project menu (⋮) gets **Plugins** next to History; it opens a sheet,
phone first, one column:

- **In this project**: runs newest first. A row: the preview thumbnail
  (56 px), "Surface texture · knob", relative time, and a badge (`stale`
  amber, `failed` red, `cancelled`, `plan`, or `replaced` for a derive whose
  object a later run or a revert has moved on from). Tapping opens the run: the big preview, the params,
  summary and warnings, and buttons **Re-run** (stale only), **Undo** (when
  its revision is still in history) and **Remove** (`revert`, with a
  confirmation).
- **Available**: plugins grouped by category, each with its title, summary
  and its first example as a chip. Tapping the chip puts the example in the
  chat composer and switches to Chat, so the user edits it ("the grip" ->
  "the handle") and sends. There are no parameter forms: the chat is the
  interface.
- Broken plugins at the bottom, folded, with their errors.

### 6.4 The Objects panel

A derived object's row adds "made by Surface texture" and, when stale, an
amber `stale` badge with a Re-run button. Source objects are left out of the
tree and of the Objects tab's count. A volume a source carries lists under the
object made from it, its subtitle ending " · under Surface texture". Selecting a derived object in the Tune
tab shows its root source's sliders, with the note "Changing these makes
knob stale: re-run Surface texture after." (when stale: "Knob is stale:
re-run Surface texture to bring it up to date." and a Re-run button). Tune's
picker shows the source under the derived object's name and colour, and
picking it selects the derived object.

### 6.5 The Texture panel

The texture plugin gets its own UI (`ClayWeb.TextureComponents`,
`Clay.Texture`, `assets/js/viewer/texture.js`): pick a texture and see it on
the part live, then Apply. It opens from a part's **Texture** button (the
viewer's chip and the Objects panel), the header menu, the empty chat's
"Texture a part" chip, or the agent's `show_user {"texture": {"object",
"params"}}`. It is a bottom sheet on a phone and a side panel on a desktop.

- Gallery by category (`textures/index.json`: title, category, tile size,
  depth), swatches from `textures/thumbs/`, or a photo (upload or paste).
- Up front: Size, Depth, Raised / Cut in / Both, Skip top and bottom, Leave
  holes plain, Keep off other parts, Paint where it goes. Behind More: rotation, offset, invert,
  soft edges, smoothing, the two angles, wrap and axis (auto shows what it
  picked), detail and triangle budget.
- Paint: Brush (radius), Fill (bucket within an angle), Face, Erase, Undo,
  All, Clear; one finger paints, two turn the view (right-drag on a mouse).
  The paint is a selection with strokes (4.13) used as an include or an
  exclude rule. Painting "only the painted area" replaces the agent's
  include rules; its other rules are kept and listed.
- The preview displaces a subdivided copy on the GPU
  (`/plugin-files/texture/textures/preview/<name>.png`) with the plugin's
  projection choice, masks and edge fade; Textured / Plain compares it with
  the part. It doesn't draw what keep_clear leaves plain, and a wrap around
  a box's walls draws as triplanar: on a wrap about X or Y the pattern can
  turn 90 degrees from the print, and the seamless snap's tile count is
  missing. The auto line can name a different projection on a big mesh,
  where the preview doesn't check for faces that look into the part.
- Apply is `plugin_run` with `source: :user` (a rerun on a part the texture
  plugin made, with its photo when that changed): progress in the panel, a
  chat card, a toast with Undo. Reopening a textured part restores its run's
  params and paint.

Every panel event is in `Clay.MCP.Parity`: the agent reaches the same
params through `plugin_run` and presets the panel through `show_user`.

## 7. Agent guidance

The system prompt (`Clay.Agent.Prompt.system/1`) gains one section after
"Parts that go together"; per-plugin guidance lives in each `guide.md` and
reaches the agent through `plugin_describe`. The section as it is today:

```
## Plugins

Some jobs are one call to a plugin that does them well and checks it:
textures (knurl, hex, leather, wood, a photo), splitting to fit the X1C or the A1
mini with dowels, repairing and simplifying scans, thickness maps, tolerance
tests, threads in meshes, gridfinity baseplates and labels,
lithophanes, reliefs, embossed text, AMS colours, fuzzy skin, print settings,
STEP import. OpenSCAD libraries your .scad files include are plugins: BOSL2,
threadlib, gridfinity-rebuilt, compliant (snaps, hinges).

- When a request matches, `plugins_search` with the user's words, and
  `plugin_describe` the plugin before you first run it: its guide holds the
  defaults and best practice to apply without being asked. Then `plugin_run`.
  Never write your own texturing, splitting, lithophane, repair or 3MF code.
- A scan or mesh that isn't closed gets `repair` first.
- `plugin_run` checks the output and returns a picture: look at it, then reply
  as usual, with the size; the reply rules win over a guide's "tell the user".
  The chat card shows the picture and an Undo button: don't ask whether to
  keep it.
- An object a plugin changed keeps its id; its old geometry becomes a hidden
  `<id>_src`. To reshape it, edit or `set_params` the source, then `plugin_run`
  with `rerun` on the object (`scene` says when it is stale). `rerun` with
  `params` remakes any plugin's object in place; `revert` takes a change out.
- A split's pieces are an assembly: `check_assembly` after it.
- Clearances come from the measured fit: `clay_fit("slip")`, `clay_fit("press")`,
  `clay_fit("free")` in your .scad, `$slop = clay_fit("slop");` after including
  BOSL2.
```

The section stays under 250 words; anything longer belongs in a guide.

## 8. The built-in plugins

Clay ships these plugins in `plugins/`:

| id | kind | env | license (own code) | vendored |
|---|---|---|---|---|
| `texture` | transform | clay-py | LicenseRef-Clay | none (textures are generated) |
| `split` | split (plan) | clay-py | LicenseRef-Clay | none |
| `tolerance` | generate (also `record` mode, a fit) | clay-py | LicenseRef-Clay | none |
| `repair` | transform | own (pymeshlab) | GPL-3.0-or-later | none |
| `simplify` | transform | clay-py | LicenseRef-Clay | none |
| `thickness` | analyze | clay-py | LicenseRef-Clay | none |
| `bosl2` | library | | BSD-2-Clause | BOSL2 (pinned release) |
| `threadlib` | library | | BSD-3-Clause | threadlib 0.5, plus Clay's own `lib/thread_profile.scad` in place of its unlicensed dependencies and US garden hose (GHT, ASME B1.20.7) rows in its `THREAD_TABLE.scad` |
| `threads_scad` | library | | CC0-1.0 | threads-scad |
| `thread` | transform | clay-py | LicenseRef-Clay | none |
| `gridfinity` | library | | MIT | gridfinity-rebuilt-openscad, GridFlock (MIT parts) |
| `compliant` | library | | LicenseRef-Clay | none |
| `gridfinity_baseplate` | generate | clay-py | LicenseRef-Clay | none |
| `gridfinity_label` | generate | own (gflabel) | LicenseRef-Clay | none |
| `lithophane` | generate | clay-py | LicenseRef-Clay | none |
| `relief` | generate | clay-py | LicenseRef-Clay | none |
| `emboss` | transform | clay-py | LicenseRef-Clay | Atkinson Hyperlegible 1.006 (OFL-1.1) |
| `print_extras` | export-extra | clay-py | LicenseRef-Clay | none |
| `step_import` | generate | own (build123d) | LicenseRef-Clay | none |
| `mirror` | transform | clay-py | LicenseRef-Clay | none |
| `fit_bed` | transform | clay-py | LicenseRef-Clay | none |
| `curve_split` | split (plan) | clay-py | LicenseRef-Clay | none |

`mirror` (the mirror image in the same box; it refuses a part with
volumes, and one whose holes would move off their hardware) and `fit_bed`
(shrinks decor and scans evenly to a printer's usable volume; functional
parts and parts with volumes are pointed at `split`) are the
host's own small plugins, and the worked examples for new plugins (10.1).

### 8.1 Curve split

`curve_split` cuts a piece off a part along a seam on its surface (an arm at
the shoulder, a head at the neck) and joins the two with a tapered plug and
socket. The geometry lives in `clay_py`: `seams.py` (the seam), `caps.py`
(the pull direction and cut surfaces), `plug.py` (the fit field, the six
area stops and the plug), and `curve_split.py`, which runs them in order for
both the plugin and the panel's preview, so Start cut cuts what Generating
showed.

**Marking.** Exactly one of `seeds` and `curve` marks the piece.

- `seeds` are part rules (2.7) plus `keep`: `{"at", "keep", "face",
  "area_mm2", "part_mm2", "stl_sha256"}`, only `at` required. The manifest's
  defaults `face: -1`, `area_mm2: 0`, `part_mm2: 0` and `stl_sha256: ""` mean
  absent: a part rule leaves those fields out instead (2.7 refuses the
  sentinels), and `seeds` in the result carry real values only. The piece is
  every face a `keep: false` seed owns after `parts.replay`, the call the
  viewer previews taps with. A seed up to 5 mm off the surface is moved onto
  it; one from another render follows by its point and the part's size.
- `curve` is closed loops of points in the part frame. Each pair of points
  is joined along the surface, cheaper along creases. When the loops leave
  the piece attached (fused contacts on AI meshes), a min cut adds the
  missing seams; they come back with `added: true`. With a curve, seeds only
  choose the side.

**Result.** Piece 1 is the rest and keeps the id; piece 2 is the piece cut
off. `place` holds one `glue` joint, `a` = `@piece_2`, `b` = `@piece_1`,
whose purpose names the plug and the gap. A 0.2 mm plug is a locator, so the
joint is never `press`; `fit: press` uses the printer's measured press fit,
at least 0.10 mm (the least a tapered plug seats at), and says "push it in,
glue optional". An explicit `tolerance` under 0.10 mm is refused for a bulge,
and `height` is 0 (auto) or 2 to 20 mm. Neither piece prints with a cut face
toward the bed. `data` has `fill`, `seams`
(`length_mm`, `cap_mm2`, `added`, `primary`), `pull`, `plug` (`on`, `stop`,
`area_pct`, `height`, `taper`, `gap`, `wall_min`, `fit`), `checks`,
`volumes`, `pieces` and the `seeds` as this render resolves them. A plan
draws `plan.png`: the pieces pulled apart along `pull`, seams numbered, the
added ones dashed, the plug ringed. A painted part warns that its paint
doesn't follow the cut yet.

**Refusals** are UserErrors whose text is the panel's, for example "This
piece can't slide off in a straight line. Cut it lower, or add a cut at the
marked spot." and "No room for a plug: the cut is 4.3 mm across and a plug
needs 5.5. Planar fill glues flat." Each has a code and may mark points in
the part's own frame (`where`). The preview returns both in `refusal`, and
the panel branches on the code (`not_closed` offers Repair). The plugin's
error is the text followed by the code and up to three marked points, to
0.1 mm: "… add a cut at the marked spot. (hooked, marked at [12.3, -4.5,
60.1], [12.0, -4.1, 61.0] in the part's own frame)".

| code | when | from | `where` |
|---|---|---|---|
| `not_closed` | the part has open edges or faces turned inside out | both | the bad faces |
| `too_few_points` | a curve has fewer than 3 points | both | the points given |
| `far_point` | a seed or curve point is more than 5 mm off the surface, or a seed no part takes | both | the point, for one off the surface |
| `unreachable` | two points of a curve are on separate bodies | both | the two points |
| `backtrack` | a curve doubles back on itself | both | the curve's points |
| `self_crossing` | a curve crosses itself | both | where it crosses |
| `not_two_sided` | the curves don't divide the part in two | both | the cut edges |
| `no_piece` | nothing is marked to take off | both | none |
| `whole_part` | the piece is all of the part | both | none |
| `no_seam` | the piece is already a separate body | both | none |
| `pinch` | the seam touches itself | both | where it touches |
| `hooked` | no straight pull frees the piece, or it catches on the way off | both | the seams, or where it catches |
| `no_pull_direction` | every pull that frees it folds a cut | both | the seams |
| `cap_outside` | a cut surface would poke out of the part | both | where it pokes out |
| `thin_piece` | a piece would be under 1 mm thick behind the cut in 3 spots or more | both | the thin spots |
| `loose_seat` | a bulge with a gap under 0.10 mm | plugin | none |
| `wall_breach` | with `plug_on` set, the socket's walls would break through the other piece | plugin | none |
| `no_plug_room` | no plug fits a bulge (Generating answers `auto.fill: planar` with `why` instead) | plugin | none |
| `refused` | any other refusal of the request | Generating | none |

"Both" is Generating (`clay-py curve-split`, whose result is `ok: false`)
and the plugin.

**Preview: `clay-py curve-split`.** The panel's Generating step runs it in a
job. The request is a JSON file, `--spec`:

```json
{"stl": "<abs>/.clay/out/objects/boy.stl", "out_dir": "<abs>/.clay/out/curve_split/boy", "name": "Boy",
 "params": {"seeds": [{"at": [-15.6, -3.6, 34.5]}], "fill": "bulge", "fit": "slip", "plug_on": "auto"},
 "fit": {"press": 0.05, "slip": 0.2, "free": 0.4, "source": "default"},
 "printer": {"id": "x1c", "title": "Bambu Lab X1C", "bed": [256, 256, 250], "usable": [244, 244, 250]}}
```

The `fits` check measures the pieces against the printer's `usable` (or
`room`) and names it by `title`.

`params` are the plugin's. Progress events name the stages `seam`,
`surface` and `room`. The `done` event carries:

- `ok`, `key` (16 hex: the STL's hash, the params, the printer and the
  clay_py code that made it), `dir` (the absolute folder of the files),
  `reused`, `sha256`, `warnings`, `seconds`;
- `piece`: `{"file": "piece.bin", "count", "size", "share"}`;
- `seams`: `[{"points": [[x, y, z], ...], "length_mm", "added", "drawn",
  "primary", "cap"}]`, longest first; each is a closed polyline on the
  surface, and `cap` indexes `caps.ranges`;
- `attached`: a curve needed added seams;
- `pull`: the unit direction piece 2 slides off along;
- `caps`: `{"file": "caps.bin", "triangles", "ranges": [[start, count], ...]}`,
  the primary cap first;
- `field`: `{"file": "field.bin", "origin", "u", "v", "d", "cell", "size":
  [nx, ny], "layers": ["inset", "height", "depth_piece", "depth_rest"]}`;
- `stops`: `[{"stop", "area_pct", "t", "max_height": {"piece", "rest"}, "ok",
  "why"}]`, stops 1 to 6;
- `auto`: `{"fill", "stop", "area_pct", "height", "taper", "tolerance",
  "plug_on", "why"}`; `fill` is `planar` with `why` when no plug fits.
  Heights here and in `stops` are rounded down to 0.01 mm, so sent back as
  params (Start cut does) they still fit their stop;
- `checks`: `[{"code", "ok", "text", "mm"?}]` for `slides_off`, `inside`,
  `thickness`, `walls`, `seat` and `fits`. When no points can be sampled away
  from the cut edge, `thickness` has `ok: false`, explains that it could not
  be measured, and omits `mm`;
- `seeds`: the seeds as full rules for this render.

A refusal is `ok: false` with `refusal: {"code", "text", "where"}`, plus
`piece`, `seams` and `attached` when the seam was found. A request the CLI
can't read is an `error` event.

Files go in `out_dir/<key>/`: `piece.bin` (one byte per STL face, 1 on the
piece, the shape of print_extras' `paint.bin`), `caps.bin` (float32
non-indexed triangles in the part frame, each facing `pull`), `field.bin`
(float32, layer-major, each layer `ny` rows of `nx` cells; cell (i, j) is
centred at `origin + (i + 0.5) cell u + (j + 0.5) cell v`, and a height h
there is that point `+ h d`) and `result.json`. The same request returns the
folder that is there (`reused: true`); two at once take turns on a lock file
beside it, so the second reuses the first's. The newest 3 folders stay, and
a stopped run's temp folder goes after ten minutes. This cache behavior remains
available for standalone overlay-only CLI requests.

The Local panel passes a registered planning request captured by `Run` inside
its Job. The CLI invokes the actual curve producer once. Its final meshes, picture
and overlays come from the same `Plan`. Curve and plane planning publish immutable
bundles under `.clay/cut_candidates/bundles/` before returning. Their unique capture
attempts use sibling `in/`, `out/` and `work/` directories outside run and overlay
pruning. Run copies presentation bytes from the retained declared assets and checks
their hashes before its ordinary output gate. Attempt cleanup removes only that
attempt. Overlay eviction or removal of the old run cannot remove a retained bundle.

The `candidate` descriptor carries the lookup ID, retained directory, manifest hash,
expiry, file inventory, `bundle_valid` and `capture_status`. Lookup and exact copy
validate the whole directory, expiry and declared identities. Version 2 uses an
opaque `content_sha256.manifest_body_sha256` key. The body hash excludes only `id`
and binds both lifetime fields. The directory name is the content component, not
the complete key. Concurrent identical publications validate and reuse the first
winner's bytes and lifetime. Expired or damaged slots refuse reuse. Lookup and
copy check the complete original key and canonical manifest bytes; consumers can
also pin the descriptor's `manifest_sha256`. The registered curve CLI passes that
hash. Exact copy refuses a different manifest already in the destination's content
slot. Version 1 bundles and keys are unsupported; they are not migrated or
reinterpreted. Standalone overlay caches stay separate.
These checks bind an original candidate identity, not authenticated store history
against replacement of all stored keys and manifests. Neither grants consent
or freshness. Current capture lacks source/render correspondence, a simultaneous
snapshot and trusted settings/request generations, so a new panel request generates
a new candidate instead of treating an old cached success as current. Immutable
lookup/copy still works until expiry. Existing render/native helper calls retain
their interruption limits.

`Clay.CutPlan.lookup/4` and `copy/4` expose historical bundles through the existing
Local `clay-py cut-candidate` command. Both require current project read permission,
the original complete key and manifest SHA256, and a supplied server Project whose
canonical directory matches its current stored directory. They check authorization
and that root again before returning. Descriptor directory suggestions are ignored.
Elixir exclusively creates an owned empty regular metadata file and retains its
read/write descriptor. Python opens that expected device/inode/owner without
creation or truncation, using no-follow/nonblocking flags, and checks its regular
type, single link and empty size before exporting the exact validated raw manifest.
Elixir reads its held descriptor without reopening the pathname, bounds it at
16 MiB, checks the original and completed SHA256, then decodes the declarations.
Stdout contains only a compact completion, so metadata
larger than the 1 MiB line cap still crosses without changing process limits.
One original remaining deadline covers validation, copy and handoff.

Lookup cleans its hidden metadata stage. Copy returns the exact verified `dir`
and transfers its hidden `copy_root` to the caller; metadata stays outside that
bundle's inventory. It checks the allocated directory's original device/inode/owner
before use and again with the final safe bundle path before ownership transfers.
Normal errors and cooperative cancellation remove only newly
owned stages and copies. Forcible caller or VM death may leave an unreferenced
hidden stage under the existing CLI lifetime contract. Such a directory grants
no loaded state, acceptance or Apply authority. An externally displaced allocation
can also lose its cleanup name; cleanup preserves replacement paths and does not
search for the renamed directory. Held regular-file reads still depend on the
filesystem returning. Budget checks cannot interrupt a stalled dirty NIF, and
killing a BEAM task does not cancel its OS call. Historical transport preserves
unavailable capture, requested joints and development refusal flags. It creates
no trusted owner or browser state and explicitly refuses hosted control and workers.

The Local panel registers each current Generating's candidate with its inspection
(docs/COMPLIANCE.md "Cut inspection"). The preview shows exactly as before whatever
the inspection says. Only the Generating still current registers. A change to what
it is for (`Clay.CurveSplit.preview_params/1`: the marks, taper, fit and tolerance),
Back, Close or another Generating cancels the old one first; any other change only
revokes the inspection.
Registration looks the candidate up again and rehashes what its plan observed
(`Clay.CutConnections.freshness/2`), refusing as stale if anything changed. The
viewer doesn't send the loaded and accept steps yet, so in the app no real candidate
gets past registration.

Budgets at 184k faces (`boy.stl`, `CLAY_TESTMESH` opt-in tests): Generating
at most 3.0 s and the plugin run at most 5.0 s, Python's start included.
These targets and opt-in tests cover the standalone overlay and legacy plugin
paths. The retained full-producer Preview path has no measured budget at 184k
faces.

## 9. Code layout and integration

This section maps each area of the plugin system to the files that implement
it. Use it to find the code behind a section of this contract. A new plugin
touches only its own folder under `plugins/`.

### 9.1 Host

The host covers discovery, the runner, the gate, placement, settings, the MCP
tools and the app's plugin UI. Its files:

- `lib/clay/plugins.ex`, `lib/clay/plugins/**` (Registry, Manifest, Schema,
  Search, Runner, Check, Place, Runs, Text, Libraries, ExportHooks)
- `lib/clay/settings.ex` (4.11)
- `lib/clay/mcp/tools/plugins.ex`, and its line in `@groups` in
  `lib/clay/mcp/tools.ex`
- `plugins/sdk/clay_plugin.py` (it follows this contract; keep it
  compatible), `plugins/sdk/tests/test_clay_plugin.py`
- `plugins/mirror/**`, `plugins/fit_bed/**`
- `py/src/clay_py/plugin_check.py`, its subparser block and dispatch branch
  in `py/src/clay_py/__init__.py`, `py/tests/test_plugin_check.py`
- `lib/clay_web/live/plugin_components.ex`; in `project_live.ex` its own
  section (mount assigns, the menu item, `"plugin_*"` events, the sheet when
  `@sheet == "plugins"`, Cancel on plugin jobs); in `chat_components.ex` the
  `plugin` entry clause; in `scene_components.ex` the derived and stale
  lines, hiding source rows, and the Tune tab's root-source redirect
- the scene support (4.5.2): `lib/clay/scene.ex`, `lib/clay/scene/object.ex`
  (role `source`, field `derived`, holes keys, `print.extras`, public
  `change/2`), the role check in `Clay.Hardware.hole_rows/4`
  (`lib/clay/hardware/holes.ex`), anchors inheritance in `lib/clay/assembly.ex`,
  the library fingerprint in `lib/clay/assembly/sources.ex`
- `lib/clay/application.ex` (the Registry child and `OPENSCADPATH`),
  `config/config.exs` (`:plugins_dir`, `:settings_file`), the test config's
  overrides
- the Plugins section of `lib/clay/agent/prompt.ex` (section 7), its
  paragraph in `docs/AGENT.md`, the `plugin` line in `Clay.Chat`'s moduledoc
- `test/clay/plugins/**`, `test/clay/settings_test.exs`,
  `test/support/plugins/**` (fixture plugins), and a test that every manifest
  in `plugins/` validates

### 9.2 Texture

The texture plugin lives in `plugins/texture/**`. Regions live in
`plugins/sdk/clay_region.py`, tested by `plugins/sdk/tests/test_region.py`.

### 9.3 Split

The plane split plugin lives in `plugins/split/**`. Curve split lives in
`plugins/curve_split/**` and its `clay_py` modules (8.1).

### 9.4 Tolerance

The tolerance, repair, simplify and thickness plugins live in
`plugins/tolerance/**`, `plugins/repair/**`, `plugins/simplify/**` and
`plugins/thickness/**`. The measured fit reaches the rest of Clay through
the fit allowance in `lib/clay/hardware/holes.ex` (diameters plus
`fit.hole`); `clay_fit` in `lib/clay/scad_lib.ex` (a function and its `-D`
rows, built beside the hole rows in `lib/clay/assembly.ex` for parts that
echo `clay_uses ["fit", ...]`); and the fit in `lib/clay/mechanics/spec.ex`
and where `py/src/clay_py/mechanics*.py` reads it. `docs/ASSEMBLY.md` and
`docs/SCENES.md` describe them. The tolerance plugin also takes `pieces`
(print only some samples) and its `record` mode `steel` (the hole a real
6 mm steel dowel slides into, which sets `hole`).

### 9.5 BOSL2

The OpenSCAD libraries and the `thread` plugin live in `plugins/bosl2/**`,
`plugins/threadlib/**`, `plugins/threads_scad/**` and `plugins/thread/**`.
The `thread` hole feature spans `priv/hardware/build_index.py` and the
generated `index.json`, the `thread` shape in `lib/clay/hardware/holes.ex`
and `lib/clay/scad_lib.ex`, the `thread` feature's grip in
`py/src/clay_py/fasteners.py` (it grips like `tap`), and its row in
`docs/ASSEMBLY.md` 2.3.

### 9.6 Gridfinity

The Gridfinity plugins live in `plugins/gridfinity/**`,
`plugins/gridfinity_baseplate/**` and `plugins/gridfinity_label/**`. The bin
template is `priv/templates/gridfinity_bin.scad` (with its `.png`, and
`index.json` via `build_index.py`), described in the `gridfinity_bin`
section of `docs/TEMPLATES.md`.

### 9.7 Relief

The lithophane, relief and emboss plugins live in `plugins/lithophane/**`,
`plugins/relief/**` and `plugins/emboss/**`.

### 9.8 Print extras

The print_extras and step_import plugins live in `plugins/print_extras/**`
and `plugins/step_import/**`. Their export side is `lib/clay/export.ex`,
`lib/clay/export/**`, `py/src/clay_py/export3mf*.py` and their tests, and
`lib/clay/mcp/tools/export.ex` (the hooks, extra filament slots, the
`plugin_stale` warning, the `printer` option). The viewer selection (4.13)
is `assets/js/viewer/selection.js`, its lines in `assets/js/viewer/viewer.js`
and `index.js`, `lib/clay/selections.ex`, and the `viewer:selection` clause
and the snapshot line in `project_live.ex`. The STEP MIME type sits in
`config/config.exs` and the upload accept list. Section 4 of
`docs/ASSEMBLY.md` describes what they change in the export.

### 9.9 Shared files

These files hold code for more than one area. Change only the lines for the
area you work on.

| file | area, and which lines |
|---|---|
| `lib/clay/mcp/tools.ex` | host: one `@groups` line. |
| `py/src/clay_py/__init__.py` | host: the `plugin-check` block. |
| `py/pyproject.toml`, `py/uv.lock` | no plugin changes these. A new dependency means an `own` env. |
| `lib/clay/hardware/holes.ex` | host: the role check; tolerance: the fit allowance; bosl2: the `thread` shape |
| `lib/clay/scad_lib.ex` | tolerance: `clay_fit`; bosl2: the thread module |
| `lib/clay_web/live/project_live.ex` | host: its plugin section; print_extras: `viewer:selection` and the snapshot line |
| `config/config.exs` | host: `:plugins_dir`, `:settings_file`; print_extras: the STEP MIME type |
| `docs/ASSEMBLY.md` | tolerance, bosl2, print_extras: their own lines |
| `plugins/` | each plugin its own folder; `plugins/sdk/` belongs to the host except `clay_region.py` (texture) |

There is no plugin registry file: the host finds plugins by their folders.

### 9.10 Integration

Behavior that spans several areas:

- the `scene` tool's text ends with `Clay.Plugins.scene_lines/2`
- `set_params` on a derived object sets its root source's sliders and says
  "knob is stale now: plugin_run {"rerun": "knob"} updates it."
- the `render` tool lists a source as "(source of knob, hidden)"; the
  viewer's size overlay doesn't count sources; the Composer hook refits the
  textarea when an example chip fills it
- `Clay.Plugins.Place`: output `extras` merged (4.5.4), `place: "new"` gives
  the new object its mesh source, `@` names in a joint's purpose, generate
  outputs moved together beside the parts (4.5.1); inputs carry `color`;
  `run.json` records each output's sha256 and a saved fit records its run
- the `thread` hole grips in the mechanics check and the guide; the hardware
  catalog shows it as "thread M8 x 1.25"; `look` takes views given as objects
- `print_extras` settings take `enable_support` ("0" or "1"), which the
  export follows over its own overhang rule, for printed threads and
  lithophanes; the export scores bed fit on the printer it exports for
- the prompt names the printers (the X1C and the A1 mini) and the `thread`
  hole, runs repair first on an open scan, and runs `check_assembly` after a
  split
- `.gitignore` covers `plugins/*/.venv/`, `.pytest_cache/` and `__pycache__/`
- ARCHITECTURE.md, README.md, docs/AGENT.md and docs/EVAL.md describe plugins,
  and the eval has plugin scenarios and checks (docs/EVAL.md)

## 10. Working on plugins

How to write a new plugin and check that it works.

### 10.1 Start here: a plugin in five files

`plugins/mirror/` is the template. Copy it and change:

1. `manifest.json`: id (the folder name), title, summary, kind, category,
   keywords (the words the user says), params, outputs, two examples. The
   host refuses a manifest whose examples don't validate, so `mix test
   test/clay/plugins/manifest_test.exs` tells you at once.
2. `main.py`: `def main(req)` returning `{"summary", "outputs", ...}`; raise
   `cp.UserError("...")` for what the user can fix. Write outputs with
   `cp.out_path(req, name)`; read inputs from `req["inputs"]`, the printer and
   fit from `req["context"]`. Never write outside `out_dir` and `work_dir`.
3. `guide.md`: the five headings of 2.8. This is how the agent learns your
   best practice, so put the defaults and the "use X instead" there.
4. `tests/conftest.py` (copy it) and `tests/test_<id>.py`: the geometry
   functions, pure, as `mirror.mirror` and `fit_bed.scale` are.
5. Run it without Clay: `python3 plugins/sdk/clay_plugin.py run plugins/<id>
   --object object=/path/part.stl --params '{...}'`. Then through Clay: `bin/clay
   restart` (the catalog loads at boot), then
   `POST http://127.0.0.1:4747/mcp/<slug>` with JSON-RPC `tools/call` `plugin_run`.

- The dev runner (`plugins/sdk/clay_plugin.py`) lets you write and test a
  plugin before Clay ever loads it.
- Prove a plugin by running it on real meshes in a throwaway test project:
  check its preview, the gate's numbers, the scene it leaves, and a Bambu CLI
  slice through `export_print` where it prints. Delete test projects when
  done (no openscad or clay-py process on them; `Clay.History.settle()`
  first).
- Check the plugin's UI at phone size, 390 x 844.
- Keep each plugin's `guide.md` true to what it does, and its sections here
  true to what it builds.
