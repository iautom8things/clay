"""Bambu Studio specifics of a print export: system presets, the project config, the 3MF package,
and slicing with the CLI to validate it (docs/ASSEMBLY.md 4.3).

What Bambu Studio 02.08 accepts was found by slicing: a plain 3MF core model with one inline mesh
per object loads as a Bambu project when its Application metadata says BambuStudio and
Metadata/model_settings.config names the plates. The CLI's own --export-3mf writes a
project_settings.config for the loaded presets, but leaves values the presets inherit unresolved
(one filament_colour for two filaments, say), so resolved presets are laid over it.
"""

import json
import math
import plistlib
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path
from xml.sax.saxutils import escape, quoteattr

from clay_py.events import UserError, log

META_KEYS = {"name", "inherits", "include", "from", "type", "instantiation", "setting_id", "filament_id", "description", "renamed_from"}
CORE_NS = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02"
BAMBU_NS = "http://schemas.bambulab.com/package/2021"
STRIDE = 1.2  # Bambu Studio lays plates out on a grid, one bed and a fifth apart
MAC_CONTENTS = Path("/Applications/BambuStudio.app/Contents")


class Bambu:
    """An installed Bambu Studio: its CLI binary, system profiles and version."""

    def __init__(self, cli, profiles_root=None, version=None):
        self.cli = Path(cli).absolute()
        if not self.cli.is_file():
            raise UserError(f"Bambu Studio's CLI isn't at {cli}; install Bambu Studio or set config :clay, :bambu_cli")
        self.profiles = (Path(profiles_root) if profiles_root else MAC_CONTENTS / "Resources/profiles/BBL").absolute()
        if not self.profiles.is_dir():
            raise UserError(f"Bambu Studio's profiles aren't at {self.profiles}; set config :clay, :bambu_profiles_root to the BBL directory")
        if version:
            self.version = version
        else:
            try:
                self.version = plistlib.loads((MAC_CONTENTS / "Info.plist").read_bytes())["CFBundleShortVersionString"]
            except (OSError, KeyError, plistlib.InvalidFileException):
                self.version = "02.08.02.61"

    def preset_path(self, kind, name) -> Path:
        path = self.profiles / kind / f"{name}.json"
        if not path.is_file():
            raise UserError(f"Bambu Studio has no {kind} preset {name!r}")
        return path

    def resolve(self, kind, name) -> dict:
        """A system preset with its inherits and includes flattened, as Bambu Studio sees it."""
        d = json.loads(self.preset_path(kind, name).read_text())
        out = self.resolve(kind, d["inherits"]) if d.get("inherits") else {}
        for inc in d.get("include", []):
            out.update(self.resolve(kind, inc))
        out.update({k: v for k, v in d.items() if k not in META_KEYS})
        if "filament_id" in d:
            out["filament_id"] = d["filament_id"]
        return out

    def colours(self, filament_type) -> list[tuple[str, str]]:
        """Bambu's own solid colours of a filament line ("PLA Basic"): [(English name, "#RRGGBB")], from the
        colour table Bambu Studio ships (profiles/BBL/filament/filaments_color_codes.json)."""
        try:
            data = json.loads((self.profiles / "filament/filaments_color_codes.json").read_text())["data"]
        except (OSError, KeyError, ValueError):
            return []
        out = []
        for c in data:
            hexes = c.get("fila_color") or []
            # One colour per entry; gradients and multicolour spools list several.
            if c.get("fila_type") == filament_type and len(hexes) == 1 and (c.get("fila_color_name") or {}).get("en"):
                out.append((c["fila_color_name"]["en"], hexes[0][:7].upper()))
        return out

    def project_settings(self, machine, process, filaments, colors, bed_type, sample_stl, process_settings=None, timeout=120, warnings=None) -> dict:
        """Bambu's own project config for these presets, one filament per slot, resolved values laid over it,
        then `process_settings` ({key: value}) on top of the process preset."""
        with tempfile.TemporaryDirectory(prefix="clay-bambu-") as tmp:
            cmd = [
                str(self.cli), "--outputdir", tmp, "--export-3mf", "ref.3mf",
                "--load-settings", f"{self.preset_path('machine', machine)};{self.preset_path('process', process)}",
                "--load-filaments", ";".join(str(self.preset_path("filament", f)) for f in filaments),
                str(sample_stl),
            ]  # fmt: skip
            # The CLI writes result.json into its working directory, and a macOS dialog can hold it open.
            try:
                res = subprocess.run(cmd, capture_output=True, text=True, cwd=tmp, timeout=timeout)
            except subprocess.TimeoutExpired:
                raise UserError(
                    f"Bambu Studio took longer than {timeout} s to write a project for these presets and was stopped. "
                    "If macOS is asking it to reopen windows after a crash, run "
                    "`defaults write com.bambulab.bambu-studio ApplePersistenceIgnoreState -bool YES` and export again."
                ) from None
            ref = Path(tmp) / "ref.3mf"
            if res.returncode != 0 or not ref.is_file():
                raise UserError(f"Bambu Studio couldn't write a project for these presets: {_tail(res.stdout + res.stderr)}")
            with zipfile.ZipFile(ref) as z:
                cfg = json.loads(z.read("Metadata/project_settings.config"))
        for kind, name in (("machine", machine), ("process", process)):
            for k, v in self.resolve(kind, name).items():
                if k not in cfg or k.endswith("_settings_id"):
                    continue
                # presets list one value per extruder variant; the project keeps the X1C's (the first)
                if isinstance(v, list) and isinstance(cfg[k], list) and len(v) != len(cfg[k]):
                    v = v[: len(cfg[k])] if len(v) > len(cfg[k]) else cfg[k]
                cfg[k] = v
        resolved = [self.resolve("filament", f) for f in filaments]
        for k in set().union(*resolved):
            if not isinstance(cfg.get(k), list) or not cfg[k] or k.endswith("_settings_id"):
                continue
            old = cfg[k]
            cfg[k] = [_first(r[k]) if k in r else old[min(i, len(old) - 1)] for i, r in enumerate(resolved)]
        n = len(filaments)
        cfg["filament_ids"] = [r.get("filament_id", "") for r in resolved]
        cfg["filament_settings_id"] = list(filaments)
        cfg["filament_colour"] = list(colors)
        if "filament_map" in cfg:
            cfg["filament_map"] = ["1"] * n
        # The CLI always writes a 4 x 4 flush matrix; slicing fails unless it is n x n (and the
        # vector 2n long, as Bambu Studio itself saves it for a single-nozzle printer).
        flush = (cfg.get("flush_volumes_matrix") or ["0", "280"])[1]
        cfg["flush_volumes_matrix"] = ["0" if i == j else flush for i in range(n) for j in range(n)]
        cfg["flush_volumes_vector"] = (cfg.get("flush_volumes_vector") or ["140"])[:1] * (2 * n)
        if bed_type:
            cfg["curr_bed_type"] = bed_type
        _override(cfg, process_settings or {}, warnings=warnings)
        return cfg


def _override(cfg, settings, warnings=None):
    """Lays the user's process settings over the preset's. Unknown keys are skipped with a warning
    rather than aborting the export. Bambu Studio marks the keys a project changed from its system
    process preset in different_settings_to_system[0], and shows the preset as edited because of it."""
    unknown = sorted(k for k in settings if k not in cfg)
    if unknown:
        msg = f"Bambu Studio's project config has no setting {', '.join(unknown)}; skipped."
        log(f"warning: {msg}")
        if warnings is not None:
            warnings.append(msg)
    changed = []
    for k, v in settings.items():
        if k not in cfg:
            continue
        v = [str(x) for x in v] if isinstance(v, list) else str(v)
        if cfg[k] != v:
            changed.append(k)
        cfg[k] = v
    diff = cfg.get("different_settings_to_system")
    if changed and isinstance(diff, list) and diff:
        keys = {k for k in diff[0].split(";") if k} | set(changed)
        diff[0] = ";".join(sorted(keys))


def _first(v):
    return v[0] if isinstance(v, list) and v else v


LOG_PREFIX = re.compile(r"^\[[^\]]*\]\s*\[0x[0-9a-f]+\]\s*")


def _tail(text, n=8) -> str:
    """The CLI's error lines without their timestamps, else its last lines."""
    lines = [LOG_PREFIX.sub("", ln).strip() for ln in text.splitlines() if ln.strip()]
    errors = [ln for ln in lines if ln.startswith("[error]")]
    return "\n".join((errors or lines)[-n:])


def _f(v) -> str:
    return f"{v:.4f}".rstrip("0").rstrip(".") if v else "0"


def mesh_xml(oid, mesh, name=None) -> str:
    """One 3MF object. The core spec's `name` lets slicers other than Bambu Studio (which reads
    model_settings.config) show the part's name too."""
    v = "".join(f'<vertex x="{_f(x)}" y="{_f(y)}" z="{_f(z)}"/>' for x, y, z in mesh.vertices)
    t = "".join(f'<triangle v1="{a}" v2="{b}" v3="{c}"/>' for a, b, c in mesh.faces)
    named = f" name={quoteattr(name)}" if name else ""
    return f'<object id="{oid}"{named} type="model"><mesh><vertices>{v}</vertices><triangles>{t}</triangles></mesh></object>'


def plate_origin(index, count, bed_size) -> tuple[float, float]:
    """Where plate `index` (0-based) sits in Bambu Studio's plate grid."""
    cols = math.ceil(math.sqrt(count))
    return (index % cols) * bed_size[0] * STRIDE, -(index // cols) * bed_size[1] * STRIDE


def model_xml(objects, items, metadata, bambu=True) -> str:
    meta = "".join(f"<metadata name={quoteattr(k)}>{escape(str(v))}</metadata>" for k, v in metadata)
    vendor = f' xmlns:BambuStudio="{BAMBU_NS}"' if bambu else ""
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<model unit="millimeter" xml:lang="en-US" xmlns="{CORE_NS}"{vendor}>'
        f"{meta}<resources>{''.join(objects)}</resources><build>{''.join(items)}</build></model>"
    )


def item_xml(oid, turn_z, x, y) -> str:
    c, s = math.cos(math.radians(turn_z)), math.sin(math.radians(turn_z))
    c, s = round(c, 9) + 0.0, round(s, 9) + 0.0
    return f'<item objectid="{oid}" transform="{c} {s} 0 {-s} {c} 0 0 0 1 {x:.3f} {y:.3f} 0" printable="1"/>'


def settings_xml(objects, plates) -> str:
    """objects: [{oid, name, extruder, support}]; plates: [{n, name, oids, thumbnail}]."""
    out = ['<?xml version="1.0" encoding="UTF-8"?>\n<config>']
    for o in objects:
        out.append(f'<object id="{o["oid"]}"><metadata key="name" value={quoteattr(o["name"])}/><metadata key="extruder" value="{o["extruder"]}"/>')
        if o.get("support"):
            out.append('<metadata key="enable_support" value="1"/><metadata key="support_type" value="tree(auto)"/>')
        out.append("</object>")
    for p in plates:
        out.append(
            f'<plate><metadata key="plater_id" value="{p["n"]}"/><metadata key="plater_name" value={quoteattr(p["name"])}/>'
            '<metadata key="locked" value="false"/>'
            f'<metadata key="thumbnail_file" value="Metadata/plate_{p["n"]}.png"/>'
        )
        for oid in p["oids"]:
            out.append(f'<model_instance><metadata key="object_id" value="{oid}"/><metadata key="instance_id" value="0"/></model_instance>')
        out.append("</plate>")
    out.append("</config>")
    return "".join(out)


def pauses_xml(plates) -> str | None:
    """Metadata/custom_gcode_per_layer.xml: a pause (type 1, M400 U1) before each listed layer."""
    if not any(p["pauses"] for p in plates):
        return None
    out = ['<?xml version="1.0" encoding="utf-8"?>\n<custom_gcodes_per_layer>']
    for p in plates:
        if not p["pauses"]:
            continue
        out.append(f'<plate><plate_info id="{p["n"]}"/>')
        for pause in p["pauses"]:
            out.append(f'<layer top_z="{pause["z"]:.2f}" type="1" extruder="{p["filaments"][0]}" color="" extra={quoteattr(pause["message"])} gcode="M400 U1"/>')
        out.append('<mode value="SingleExtruder"/></plate>')
    out.append("</custom_gcodes_per_layer>")
    return "".join(out)


CONTENT_TYPES = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
    '<Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>'
    '<Default Extension="png" ContentType="image/png"/>'
    '<Default Extension="gcode" ContentType="text/x.gcode"/>'
    '<Default Extension="pdf" ContentType="application/pdf"/>'
    "</Types>"
)


def rels_xml(has_thumbnails) -> str:
    rels = ['<Relationship Target="/3D/3dmodel.model" Id="rel-1" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>']
    if has_thumbnails:
        rels += [
            '<Relationship Target="/Metadata/plate_1.png" Id="rel-2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail"/>',
            f'<Relationship Target="/Metadata/plate_1.png" Id="rel-4" Type="{BAMBU_NS}/cover-thumbnail-middle"/>',
            f'<Relationship Target="/Metadata/plate_1_small.png" Id="rel-5" Type="{BAMBU_NS}/cover-thumbnail-small"/>',
        ]
    return '<?xml version="1.0" encoding="UTF-8"?>\n<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' + "".join(rels) + "</Relationships>"


AUX_FOLDERS = {"bom": "Bill of Materials", "guide": "Assembly Guide"}


def write_plain_package(root, model):
    """A core 3MF with no slicer-specific settings or relationships."""
    root = Path(root)
    for name, body in {
        "[Content_Types].xml": CONTENT_TYPES,
        "_rels/.rels": rels_xml(False),
        "3D/3dmodel.model": model,
    }.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body)


def write_package(root, model, settings, project, pauses, thumbnails, attachments=()):
    """The 3MF's files under `root`, unzipped, so export hooks can edit them (docs/PLUGINS.md 4.10).
    thumbnails: {n: (png 512 bytes, png 128 bytes)}. attachments: [{"kind": "bom" | "guide", "path"}], files
    Bambu Studio shows in its Project tab, stored as Auxiliaries/<folder>/<file name>."""
    root = Path(root)
    files = {
        "[Content_Types].xml": CONTENT_TYPES,
        "_rels/.rels": rels_xml(1 in thumbnails),
        "3D/3dmodel.model": model,
        "Metadata/model_settings.config": settings,
        "Metadata/project_settings.config": json.dumps(project, indent=4),
    }
    if pauses:
        files["Metadata/custom_gcode_per_layer.xml"] = pauses
    for n, (big, small) in sorted(thumbnails.items()):
        files[f"Metadata/plate_{n}.png"] = big
        files[f"Metadata/plate_{n}_small.png"] = small
    for a in attachments:
        files[f"Auxiliaries/{AUX_FOLDERS[a['kind']]}/{Path(a['path']).name}"] = Path(a["path"]).read_bytes()
    for name, body in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(body, str):
            path.write_text(body)
        else:
            path.write_bytes(body)


# The order Bambu Studio writes them; the content types and relationships first.
FIRST = ["[Content_Types].xml", "_rels/.rels", "3D/3dmodel.model"]


def zip_package(root, dest):
    """Zips the files under `root` into the 3MF at `dest`: a temp file, then moved into place."""
    root, dest = Path(root), Path(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(".3mf.tmp")
    names = sorted(str(p.relative_to(root)) for p in root.rglob("*") if p.is_file())
    names = [n for n in FIRST if n in names] + [n for n in names if n not in FIRST]
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as z:
        for n in names:
            z.write(root / n, n)
    tmp.replace(dest)



TIME_RE = re.compile(r"total estimated time:\s*([^;\n]+)")
GRAMS_RE = re.compile(r"total filament weight \[g\]\s*:\s*([\d.,]+)")


def seconds(text) -> int:
    """'1d 2h 3m 4s' (any of them) as seconds."""
    units = {"d": 86400, "h": 3600, "m": 60, "s": 1}
    return sum(int(n) * units[u] for n, u in re.findall(r"(\d+)\s*([dhms])", text))


AMS_LOAD_RE = re.compile(r"M620 S\d+A")


def gcode_stats(path) -> dict:
    """Time, grams, pauses, filament changes and support from a plate's G-code. The header holds time
    and weight (one weight per filament, summed); the whole file is scanned for the pause command, the
    AMS loads (`M620 S<n>A`: the first loads the starting filament, each other one is a change) and
    support moves."""
    head = ""
    pauses = loads = 0
    support = False
    with open(path, errors="replace") as f:
        for i, line in enumerate(f):
            if i < 40:
                head += line
            if line.startswith("M400 U1"):
                pauses += 1
            elif line.startswith("M620 S") and AMS_LOAD_RE.match(line):
                loads += 1
            elif not support and line.startswith("; FEATURE: Support"):
                support = True
    t, g = TIME_RE.search(head), GRAMS_RE.search(head)
    grams = round(sum(float(v) for v in g.group(1).split(",")), 2) if g else None
    return {"time_s": seconds(t.group(1)) if t else None, "grams": grams, "pause_count": pauses, "filament_changes": max(0, loads - 1), "support": support}


def slice_all(bambu: Bambu, file, plates: int, timeout=1800) -> dict:
    """Slices every plate headless. {"ok", "plates": {n: gcode_stats}, "log"}. With --slice 0 the CLI
    doesn't rewrite result.json, so each plate_<n>.gcode is read instead, from an empty directory."""
    with tempfile.TemporaryDirectory(prefix="clay-slice-") as tmp:
        cmd = [str(bambu.cli), "--slice", "0", "--outputdir", tmp, str(file)]
        log("slicing: " + " ".join(cmd))
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, cwd=tmp, timeout=timeout)
        except subprocess.TimeoutExpired:
            return {"ok": False, "plates": {}, "log": f"Bambu Studio's slicer took over {timeout // 60} min and was stopped"}
        out = {}
        for n in range(1, plates + 1):
            g = Path(tmp) / f"plate_{n}.gcode"
            if g.is_file():
                out[n] = gcode_stats(g)
        ok = res.returncode == 0 and len(out) == plates
        return {"ok": ok, "plates": out, "log": "" if ok else _tail(res.stdout + res.stderr), "code": res.returncode}
