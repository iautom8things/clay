"""clay-py export3mf: print files for a multi-part design (docs/ASSEMBLY.md 4.3, 4.4).

Each part is turned to its print orientation (given, or picked by orient), set on the bed, given the
filament slot of its colour (one per colour, for the AMS), and placed on plates by its footprint
(export3mf_plates). Then it writes export/stl/<id>.stl, plate pictures, the 3MF (the user's process
settings on top of the presets, the BOM and guide PDFs attached), and slices it with Bambu Studio's CLI
to prove it works. With no CLI configured, writes a plain core 3MF and the same oriented STLs and pictures.

clay-py plates does the first half, orienting and laying out, and writes the plates as JSON for the
app to show and rearrange; a hand-made layout comes back in the spec, and both keep it.
"""

import functools
import hashlib
import io
import json
import math
import os
import shutil
import subprocess
import tempfile
import zipfile
from datetime import UTC, datetime
from pathlib import Path

import numpy as np
import trimesh
from PIL import Image, ImageColor, ImageDraw

from clay_py import export3mf_volumes, look, orient
from clay_py import printability as pr
from clay_py.events import UserError, log, progress
from clay_py.export3mf_bambu import (
    AUX_FOLDERS,
    Bambu,
    item_xml,
    mesh_xml,
    model_xml,
    pauses_xml,
    plate_origin,
    settings_xml,
    slice_all,
    write_package,
    write_plain_package,
    zip_package,
)
from clay_py.export3mf_plates import (
    BRIM,
    SPACING,
    TOWER,
    TOWER_GAP,
    TOWER_WIDTH,
    Bed,
    bed_from,
    first_tower,
    fit_tower,
    footprint,
    plan,
    prime_tower,
    rings,
)

MACHINE = "Bambu Lab X1 Carbon 0.4 nozzle"
PROCESS = "0.20mm Standard @BBL X1C"
FILAMENTS = {"pla": "Bambu PLA Basic @BBL X1C", "pla_matte": "Bambu PLA Matte @BBL X1C", "petg": "Bambu PETG HF @BBL X1C", "abs": "Bambu ABS @BBL X1C"}
MATERIAL_TITLES = {"pla": "PLA", "pla_matte": "PLA Matte", "petg": "PETG", "abs": "ABS"}
FILAMENT_LINES = {"pla": "PLA Basic", "pla_matte": "PLA Matte", "petg": "PETG HF", "abs": "ABS"}  # Bambu's colour table names them so
AMS_SLOTS = 4  # one AMS
MAX_SLOTS = {"x1c": 16, "a1mini": 4}  # four AMS units on an X1C; the A1 mini's AMS lite holds 4
HOOK_TIMEOUT = 600
SUPPORT_PAD = 8.0  # mm more room each side of a part printed with support
MANY_CHANGES = 20  # filament changes on one plate worth a warning
THUMB, THUMB_SMALL = 512, 128
MIN_VIEW = 90.0


ZONE_SUBTYPES = {
    "settings": "modifier_part",
    "supports": "support_enforcer",
    "no_supports": "support_blocker",
}


def _print_extras_support(p, hooks) -> str | None:
    """Explicit enable_support setting from print_extras ('0' or '1'), or None."""
    for h in hooks:
        v = (((h["objects"].get(p["id"]) or {}).get("settings")) or {}).get("enable_support")
        if h.get("plugin") == "print_extras" and str(v) in ("0", "1"):
            return str(v)
    return None


def _support(p, hooks) -> bool:
    """Whether a part prints with tree supports: an explicit support enforcer zone always turns
    support on (padding the part for plate packing); otherwise as print_extras says, else whenever
    its orientation leaves overhang. A support blocker never turns support on."""
    if any(z.get("kind") == "supports" for z in p.get("zones") or []):
        return True
    pe = _print_extras_support(p, hooks)
    if pe is not None:
        return pe == "1"
    return p["candidate"]["overhang_area_mm2"] > 0


def _enforcer_support_mode(p, hooks) -> tuple[str | None, str | None]:
    """For a part with support enforcer zones, returns (support_type, forced_enforcer_name).
    When print_extras set enable_support=0, forces tree(manual) and names the enforcer for the
    supports_forced info issue. When Clay already turned support on from overhang or print_extras,
    uses tree(auto) so auto support and enforcers union; else tree(manual)."""
    enforcers = [z for z in p.get("zones") or [] if z.get("kind") == "supports"]
    if not enforcers:
        return None, None
    pe = _print_extras_support(p, hooks)
    overhang = p["candidate"]["overhang_area_mm2"] > 0
    if pe == "0":
        return "tree(manual)", enforcers[0].get("name") or "Supports here"
    if pe == "1" or overhang:
        return "tree(auto)", None
    return "tree(manual)", None


def _part_zones_for_volumes(p) -> list[dict]:
    """Load and transform each zone mesh of `p` into the oriented bed frame of `p['mesh']`."""
    out = []
    part_m = np.asarray(p["matrix"], dtype=float).reshape(4, 4)
    for z in p.get("zones") or []:
        subtype = ZONE_SUBTYPES.get(z.get("kind"))
        if not subtype:
            continue
        mesh = pr.load(z["stl"]).copy()
        zm = np.asarray(z["matrix"], dtype=float).reshape(4, 4)
        mesh.apply_transform(part_m @ zm)
        out.append({
            "id": z["id"],
            "subtype": subtype,
            "name": z.get("name") or z["id"],
            "vertices": mesh.vertices,
            "faces": mesh.faces,
            "metadata": dict(z.get("settings") or {}) if z.get("kind") == "settings" else {},
            "volume_mm3": float(z.get("volume_mm3") or abs(mesh.volume)),
        })
    return out


def _zone_report_entries(p) -> list[dict]:
    return [
        {
            "id": z["id"],
            "name": z.get("name") or z["id"],
            "kind": z["kind"],
            **({"settings": z["settings"]} if z.get("settings") else {}),
        }
        for z in p.get("zones") or []
    ]


def _issue(code, severity, objects, message, fix=None):
    return {"code": code, "severity": severity, "objects": objects, "joint": None, "state": None, "message": message, "fix": fix, "where": None, "direction": None, "moved": None, "image": None}


def _rgb(color) -> tuple:
    try:
        return ImageColor.getrgb(color or "#f59e0b")[:3]
    except ValueError:
        return (245, 158, 11)


def _rel(path, root) -> str:
    try:
        return str(Path(path).resolve().relative_to(Path(root).resolve()))
    except ValueError:
        return str(path)


# --- parts ---------------------------------------------------------------


def prepare(p, layer, first_layer, bed=None, printer=None, cache_dir=None) -> dict:
    """One part turned and set on the bed, with its pause heights and orientation numbers. Bed fit
    is scored on `bed` (the printer's, [x, y, z] mm). With `cache_dir`, orient's scores are kept
    there (_choose)."""
    # Hashed as it loads: a render during a long export rewrites the file, not this mesh.
    sha = _sha256(p["stl"])
    mesh = pr.without_slivers(pr.load(p["stl"]))[0]
    if _sha256(p["stl"]) != sha:
        raise UserError(f"{p['id']}: its STL changed while the export read it, so nothing was exported. Export again.")
    hints = {"flex": p.get("flex") or [], "holes": p.get("holes") or [], "bed": bed, "printer": printer}
    given = p.get("rotate")
    chosen = _choose(mesh, hints, given, p["stl"], cache_dir)
    pick = chosen["candidates"][0]
    placed, m = orient.placed(mesh, pick["rotate"])
    pauses = []
    for c in p.get("captive") or []:
        mouth = np.asarray(c["point"], dtype=float)
        floor = mouth - np.asarray(c["axis"], dtype=float) / max(np.linalg.norm(c["axis"]), 1e-9) * float(c["depth"])
        top = float(max(trimesh.transform_points(np.array([mouth, floor]), m)[:, 2]))
        pauses.append({"z": cover_layer(top, layer, first_layer), "object": c.get("object"), "label": c.get("label") or "magnets", "note": c.get("note")})
    return {
        **p,
        "mesh": placed,
        "matrix": m,
        "rotate": pick["rotate"],
        "auto": given is None,
        "candidate": pick,
        "alternatives": chosen["candidates"][1:3],
        "size": [float(v) for v in placed.extents],
        "footprint": footprint(placed),
        "pauses": pauses,
        "source_sha256": sha,
    }


def _choose(mesh, hints, given, stl, cache_dir=None) -> dict:
    """orient.choose, kept as JSON under <cache_dir>/orient/ by the STL's bytes, the given rotate,
    the hints and the scoring code, since scoring every candidate is most of an export's wait."""
    if not cache_dir:
        return orient.choose(mesh, hints, given)
    key = {"stl": _sha256(stl), "rotate": given, "hints": hints, "code": _scoring_code()}
    path = Path(cache_dir) / "orient" / f"{hashlib.sha256(json.dumps(key, sort_keys=True).encode()).hexdigest()}.json"
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        pass
    chosen = orient.choose(mesh, hints, given)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(f".{os.getpid()}.tmp")
    tmp.write_text(json.dumps(chosen))
    tmp.replace(path)
    return chosen


@functools.cache
def _scoring_code() -> str:
    """A hash of the code that scores orientations, so a changed scorer misses the cache."""
    return hashlib.sha256(b"".join(Path(m.__file__).read_bytes() for m in (orient, pr))).hexdigest()


def cover_layer(top, layer, first_layer) -> float:
    """The print_z of the first layer printed over a pocket whose open top is at `top`: pausing
    before it lets the user drop the hardware in."""
    k = max(0, math.ceil((top - first_layer) / layer - 1e-6))
    return round(first_layer + (k + 1) * layer, 3)


# --- filament slots --------------------------------------------------------------


class ExtrasError(UserError):
    """Saved extras failed preparation; keep the precise message for agent callers."""

    def __init__(self, message, objects):
        super().__init__(message)
        self.fields = {"code": "extras_failed", "objects": sorted(set(objects))}


def assign_slots(parts, palette=None, extra=(), limit=16, printer="X1C with four AMS units", issues=None) -> list[dict]:
    """One filament slot per (material, colour), so every part keeps its scene colour; the slot that
    covers the most bed comes first. extra: [(material, colour, part id)], the colours export extras
    paint on parts (docs/PLUGINS.md 4.10), each a slot of its own unless a part already prints in it;
    they come last. palette: {material: [(name, hex)]}, Bambu's colours, to name each slot after the
    nearest. When more filaments are used than `limit`, extra colours merge into the perceptually
    nearest kept slot with a warning instead of failing. Sets each part's `slot` key; returns the
    slots, each listing the parts `painted` with it."""
    groups, painted = {}, {}
    for p in parts:
        key = (p["material"], _slot_colour(p))
        groups.setdefault(key, []).append(p)
    for material, color, part in extra:
        key = (material, color.lower())
        groups.setdefault(key, [])
        painted.setdefault(key, set()).add(part)
    slots = [{"material": k[0], "color": k[1], "parts": v, "painted": set(painted.get(k, ()))} for k, v in groups.items()]
    slots.sort(key=lambda s: (not s["parts"], -sum(p["size"][0] * p["size"][1] for p in s["parts"]), s["color"]))
    if len(slots) > limit:
        orig_count = len(slots)
        kept, overflow = slots[:limit], slots[limit:]
        affected = set()
        for extra_slot in overflow:
            for p in extra_slot["parts"]:
                affected.add(p["id"])
            affected.update(extra_slot["painted"])
            same_mat = [k for k in kept if k["material"] == extra_slot["material"]]
            candidates = same_mat or kept
            target_lab = _lab(extra_slot["color"])
            target = min(candidates, key=lambda k: float(np.linalg.norm(_lab(k["color"]) - target_lab)))
            target["parts"].extend(extra_slot["parts"])
            target["painted"].update(extra_slot["painted"])
        slots = kept
        if issues is not None:
            issues.append(
                _issue(
                    "ams_slots_clamped",
                    "warning",
                    sorted(affected),
                    f"This design uses {orig_count} filaments, and {printer} holds {limit}; merged extra colours into the nearest filament slots.",
                    "Assign filament slots by hand in Bambu Studio if needed.",
                )
            )
    for n, s in enumerate(slots, 1):
        s["painted"] = sorted(s["painted"])
        s["slot"] = n
        s["name"] = nearest_colour(s["color"], (palette or {}).get(s["material"]) or [])
        for p in s["parts"]:
            p["slot"] = n
    return slots


def _lab(color) -> np.ndarray:
    """sRGB to CIE L*a*b* (D65), where distance follows what the eye sees better than RGB does."""
    c = np.asarray(_rgb(color), dtype=float) / 255
    c = np.where(c > 0.04045, ((c + 0.055) / 1.055) ** 2.4, c / 12.92)
    xyz = np.array([[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]]) @ c / [0.95047, 1.0, 1.08883]
    f = np.where(xyz > 0.008856, np.cbrt(xyz), 7.787 * xyz + 16 / 116)
    return np.array([116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2])])


def nearest_colour(color, palette) -> str | None:
    """The name of the palette colour ([(name, hex)]) nearest `color`, or None for an empty palette."""
    if not palette:
        return None
    target = _lab(color)
    return min(palette, key=lambda nh: float(np.linalg.norm(_lab(nh[1]) - target)))[0]


def filament_changes(plate, parts, layer, first_layer) -> int:
    """About how many filament changes a plate's G-code has: at each layer, one fewer than the slots
    printing at that height (the slicer starts a layer in the colour it ended the last one with)."""
    tops = {}
    for e in plate["objects"]:
        p = parts[e["id"]]
        tops[p["slot"]] = max(tops.get(p["slot"], 0.0), p["size"][2])
    if len(tops) < 2:
        return 0
    n, z = 0, first_layer
    while z <= max(tops.values()) + 1e-6:
        n += max(0, sum(1 for t in tops.values() if t >= z - 1e-6) - 1)
        z += layer
    return n


# --- pictures ---------------------------------------------------------------


def _bed_stl(tmp, size) -> Path:
    path = Path(tmp) / "bed.stl"
    box = trimesh.creation.box(extents=[size[0], size[1], 0.6])
    box.apply_translation([size[0] / 2, size[1] / 2, -0.3])
    box.export(path)
    return path


def plate_picture(plate, parts, bed, colors, bed_stl, out) -> bytes:
    """A 512 x 512 picture of one plate from the front and above, transparent around the bed, each part in
    its slot's colour (colors: {slot: hex})."""
    objs = [look.Obj("bed", "Bed", bed_stl, np.eye(4), (214, 211, 209), 1.0, False, np.array([[0, 0, 0], [bed.size[0], bed.size[1], 0]]))]
    for e in plate["objects"]:
        p = parts[e["id"]]
        m = _plate_matrix(e)
        objs.append(look.Obj(e["id"], p["name"], Path(p["stl_out"]).resolve(), m, _rgb(colors[p["slot"]]), 1.0, False, trimesh.transform_points(p["mesh"].vertices, m)))
    pts = np.vstack([o.points for o in objs])
    # Frame the parts, with at least MIN_VIEW mm around them, so a plate of small parts isn't
    # a speck on an empty bed; the bed runs off the edges then.
    parts_pts = np.vstack([o.points for o in objs[1:]])
    lo, hi = parts_pts.min(axis=0), parts_pts.max(axis=0)
    mid, half = (lo + hi) / 2, max(float(np.max(hi[:2] - lo[:2])), MIN_VIEW) / 2
    frame = np.array([[mid[0] + dx * half, mid[1] + dy * half, 0.0] for dx in (-1, 1) for dy in (-1, 1)])
    cam = look.fit(np.vstack([parts_pts, frame]), -90, 52, 1.0)
    scad = Path(out).with_suffix(".scad")
    scad.write_text(look.scad_source(objs, cam, None, (pts.min(axis=0), pts.max(axis=0))))
    raw = Path(out).with_suffix(".raw.png")
    look._openscad(scad, raw, cam, THUMB, THUMB)
    img = Image.open(raw).convert("RGBA")
    px = np.asarray(img).copy()
    bg = np.all(px[:, :, :3] == look.BG, axis=2)
    px[bg, 3] = 0
    img = Image.fromarray(px)
    img.save(out)
    scad.unlink(missing_ok=True)
    raw.unlink(missing_ok=True)
    buf = io.BytesIO()
    img.save(buf, "PNG")
    return buf.getvalue()


def _small(png) -> bytes:
    img = Image.open(io.BytesIO(png)).resize((THUMB_SMALL, THUMB_SMALL), Image.LANCZOS)
    buf = io.BytesIO()
    img.save(buf, "PNG")
    return buf.getvalue()


def contact_sheet(plates, out) -> str:
    """Every plate's picture side by side with its number and name, for the agent."""
    n = len(plates)
    cols = min(n, 3)
    rows = math.ceil(n / cols)
    cell, cap = 400, 52
    sheet = Image.new("RGB", (cols * cell, rows * (cell + cap)), look.BG)
    draw = ImageDraw.Draw(sheet)
    title, small = look.font(20), look.font(15)
    for i, p in enumerate(plates):
        x, y = (i % cols) * cell, (i // cols) * (cell + cap)
        img = Image.open(p["image_abs"]).convert("RGBA").resize((cell, cell), Image.LANCZOS)
        sheet.paste(img, (x, y + cap), img)
        draw.text((x + 12, y + 6), f"{p['n']}. {p['name']}"[:38], fill=look.INK, font=title)
        sub = ", ".join(o["id"] for o in p["objects"])
        draw.text((x + 12, y + 30), sub[:52], fill=look.MUTED, font=small)
    sheet.save(out)
    return str(Path(out).resolve())


def _plate_matrix(entry, origin=(0.0, 0.0)) -> np.ndarray:
    c, s = math.cos(math.radians(entry["turn_z"])), math.sin(math.radians(entry["turn_z"]))
    m = np.eye(4)
    m[:2, :2] = [[c, -s], [s, c]]
    m[:2, 3] = [origin[0] + entry["at"][0], origin[1] + entry["at"][1]]
    return m


# --- the export ---------------------------------------------------------------


def _description(spec, plates, parts, slots, machine, bambu=True) -> str:
    lines = [spec.get("summary") or f"{spec['title']}, designed in Clay for the {machine.replace(' nozzle', ' mm nozzle')}."]
    if spec.get("bom_text"):
        lines += ["", spec["bom_text"].strip()]
    lines += ["", "Filaments (AMS slots):" if bambu else "Scene colours for reference:"]
    lines += [f"{s['slot']}. {s['name'] or s['color']} ({s['color']}), {MATERIAL_TITLES.get(s['material'], s['material'])}: {_slot_use(s, parts)}" for s in slots]
    lines += ["", "Plates:"]
    for p in plates:
        names = ", ".join(parts[o["id"]]["name"] for o in p["objects"])
        lines.append(f"{p['n']}. {p['name']}" + ("" if names == p["name"] else f": {names}"))
    return "\n".join(lines)


def _slot_use(slot, parts) -> str:
    used = [p["name"] for p in slot["parts"]] + [f"paint on {parts[i]['name']}" for i in slot.get("painted") or [] if i in parts]
    return ", ".join(used)


def _printer(spec) -> tuple:
    """The printer a spec names: (its Bambu Studio or None for a plain 3MF, the printer, its short
    name, machine, process and filament presets, the bed, the resolved process)."""
    bambu = Bambu(spec["bambu_cli"], spec.get("bambu_profiles_root"), spec.get("bambu_version")) if spec.get("bambu_cli") else None
    printer = spec.get("printer") or {"id": "x1c", "title": "Bambu Lab X1C"}
    short = printer["title"].removeprefix("Bambu Lab ")
    machine_name = printer.get("machine") or spec.get("machine") or MACHINE
    process_name = printer.get("process") or spec.get("process") or PROCESS
    filament_names = printer.get("filaments") or {**FILAMENTS, **(spec.get("filaments") or {})}
    if bambu:
        machine, process = bambu.resolve("machine", machine_name), bambu.resolve("process", process_name)
        bed = bed_from(machine, short)
    else:
        size = printer.get("bed") or ([180, 180, 180] if printer["id"] == "a1mini" else [256, 256, 250])
        bed = Bed(size=tuple(size[:2]), height=size[2], name=short)
        process = {}
    return bambu, printer, short, machine_name, process_name, filament_names, bed, process


def _layers(process) -> tuple[float, float]:
    return float(_one(process.get("layer_height")) or 0.2), float(_one(process.get("initial_layer_print_height")) or 0.2)


def _fallback_material(filament_names) -> str:
    return "pla" if "pla" in filament_names else sorted(filament_names)[0]


def _prepared(spec, bambu, short, filament_names, bed, process, span, issues=None) -> dict:
    """Every part of the spec prepared, by id, with progress from span[0] to span[1]."""
    layer, first_layer = _layers(process)
    ids = [p["id"] for p in spec["parts"]]
    if twice := sorted({i for i in ids if ids.count(i) > 1}):
        raise UserError(f"the spec lists {', '.join(twice)} more than once: each build item needs its own id")
    parts = {}
    for i, p in enumerate(spec["parts"]):
        mat = p.get("material") or "pla"
        if bambu and mat not in filament_names:
            fallback = _fallback_material(filament_names)
            if issues is not None:
                issues.append(
                    _issue(
                        "material_fallback",
                        "warning",
                        [p["id"]],
                        f"{p['id']}: the {short} has no Bambu filament preset for {mat!r}; fell back to {MATERIAL_TITLES.get(fallback, fallback.upper())}.",
                        "Change the filament preset in Bambu Studio if needed.",
                    )
                )
            mat = fallback
        parts[p["id"]] = prepare({**p, "material": mat, "name": p.get("name") or p["id"]}, layer, first_layer, [*bed.size, bed.height], short, spec.get("cache_dir"))
        progress(f"oriented {p['id']}", span[0] + (span[1] - span[0]) * (i + 1) / len(spec["parts"]))
    return parts


def _paints(hooks, parts, filament_names, short, issues=None) -> list[tuple]:
    """[(material, colour, part id)]: the colours export extras paint on parts (docs/PLUGINS.md 4.10).
    Each part's `paint` lists its own, so plan keeps a prime tower's corner free on its plate."""
    extra = [(f["material"], f["color"], pid) for h in hooks for pid, entry in sorted(h["objects"].items()) if pid in parts for f in (entry or {}).get("filaments") or []]
    resolved = []
    for material, color, pid in extra:
        if filament_names and material not in filament_names:
            fallback = _fallback_material(filament_names)
            if issues is not None:
                issues.append(
                    _issue(
                        "material_fallback",
                        "warning",
                        [pid],
                        f"{pid}: its print extras paint in {material.upper()}, which has no preset on the {short}; fell back to {MATERIAL_TITLES.get(fallback, fallback.upper())}.",
                        "Change the filament preset in Bambu Studio if needed.",
                    )
                )
            material = fallback
        parts[pid].setdefault("paint", []).append(color)
        resolved.append((material, color, pid))
    return resolved


def _supports(parts, hooks):
    for p in parts.values():
        p["support"] = _support(p, hooks)
        p["support_type"], p["supports_forced"] = _enforcer_support_mode(p, hooks)
        # Tree supports spread past the part; Bambu refuses a plate where they meet another part.
        p["pad"] = SUPPORT_PAD if p["support"] else 0.0


def _tower(plate, parts, bed, issues=None) -> tuple[float, float, float] | None:
    """Where a plate's prime tower goes, as (wipe_x, wipe_y, reserved side).

    A plate of one colour (issues is None) still names a corner, because Bambu prints no tower
    there. A plate of several colours never gets a tower that sits on a part: the largest square
    that clears a corner, or None when even a small one does not. The file is written either way."""
    if issues is None:
        spot = prime_tower(plate, parts, bed) or first_tower(bed)
        return (*spot, TOWER)
    fit = fit_tower(plate, parts, bed)
    ids = [e["id"] for e in plate["objects"]]
    if fit is None:
        issues.append(_issue("tower_blocked", "warning", ids, f"plate {plate['n']} ({plate['name']}) prints in several colours, and no corner of the bed is clear for its prime tower, so the file was made without one. Add or scale it in Bambu Studio."))
        return None
    _x, _y, side = fit
    if side < TOWER - 1e-6:
        issues.append(_issue("tower_blocked", "warning", ids, f"plate {plate['n']} ({plate['name']}) prints in several colours, and no corner fits a full prime tower, so the file was made with a smaller one. Add or scale it in Bambu Studio."))
    return fit


def _write_towers(project, plates, towers, bed) -> None:
    """Wipe positions, one per plate. A multicolor plate with no clear corner turns the tower off.
    When the tightest plate only fits a smaller square, every plate's tower uses that width."""
    xs, ys, sides = [], [], []
    missing = False
    for pl, spot in zip(plates, towers, strict=True):
        if spot is None:
            missing = True
            x, y = first_tower(bed)
        else:
            x, y, side = spot
            if len(pl["filaments"]) > 1:
                sides.append(side)
        xs.append(f"{x:g}")
        ys.append(f"{y:g}")
    project["wipe_tower_x"] = xs
    project["wipe_tower_y"] = ys
    if missing:
        _project_set(project, "enable_prime_tower", 0)
    elif sides and min(sides) < TOWER - 1e-6:
        _project_set(project, "prime_tower_width", min(sides) - (TOWER - TOWER_WIDTH))


def _tower_on(project) -> bool:
    return project.get("enable_prime_tower") not in (0, "0", False)


def _project_set(project, key, value) -> None:
    """Writes one Bambu project setting in the type the file already uses, and marks it changed."""
    old = project.get(key)
    if isinstance(old, str):
        value = str(int(value)) if isinstance(value, float) and value == int(value) else str(value)
    elif isinstance(old, bool):
        value = bool(value)
    elif isinstance(old, int):
        value = int(value)
    elif isinstance(old, float):
        value = float(value)
    project[key] = value
    diff = project.get("different_settings_to_system")
    if isinstance(diff, list) and diff and isinstance(diff[0], str) and key not in diff[0].split(";"):
        keys = sorted({k for k in diff[0].split(";") if k} | {key})
        diff[0] = ";".join(keys)


def _rewrite_project(path, project) -> None:
    """Replaces Metadata/project_settings.config inside a 3MF already written."""
    tmp = path.with_suffix(".3mf.tmp")
    with zipfile.ZipFile(path) as src, zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as dst:
        for info in src.infolist():
            data = json.dumps(project, indent=4).encode() if info.filename == "Metadata/project_settings.config" else src.read(info.filename)
            dst.writestr(info.filename, data)
    tmp.replace(path)


def _part_issues(p, bambu) -> list[dict]:
    """What the export says about a part's orientation and supports."""
    issues = []
    # A part the export left as modelled needs nothing saved; one it turned does.
    if p["auto"] and any(abs(float(a)) > 1e-9 for a in p["rotate"]):
        alt = "; ".join(f"rotate {a['rotate']} scores {a['score']:.0f}" for a in p["alternatives"])
        issues.append(_issue("auto_orientation", "info", [p["id"]], f"{p['id']}: no print.rotate, so it prints turned by rotate {p['rotate']} ({_orientation_words(p)})." + (f" Next best: {alt}." if alt else ""), "Set print.rotate with print_orientation to keep or change it."))
    if p.get("holes_as_modelled"):
        issues.append(_issue("holes_orientation", "info", [p["id"]], f"{p['id']}: no print.rotate, so it prints as modelled: its hardware holes were shaped (teardrops) for that.", "To print it another way, set print.rotate with print_orientation, then render, so the holes follow."))
    if p["support"] and p["candidate"]["overhang_area_mm2"] > 0:
        action = "the 3MF turns on tree supports for it" if bambu else "enable supports in your slicer"
        issues.append(_issue("supports", "warning", [p["id"]], f"{p['id']}: about {p['candidate']['overhang_area_mm2']:.0f} mm² hangs out too far to print without support, so {action}.", "Turn it with print_orientation or change the design so it prints without support."))
    return issues


def export3mf(spec_path, out_dir) -> dict:
    spec = json.loads(Path(spec_path).read_text())
    root = Path(spec["root"])
    out = Path(out_dir)
    # The report names files where they will be once the package is published (`publish_dir`).
    pub = Path(spec["publish_dir"]) if spec.get("publish_dir") else None

    def rel(path):
        return _rel(pub / Path(path).resolve().relative_to(out.resolve()), root) if pub else _rel(path, root)

    stl_dir, plates_dir = out / "stl", out / "plates"
    for d in (stl_dir, plates_dir):
        d.mkdir(parents=True, exist_ok=True)
    # A part removed or a plate merged since the last export leaves no stale file behind.
    for old in [*stl_dir.glob("*.stl"), *plates_dir.glob("*.png")]:
        old.unlink()
    bambu, printer, short, machine_name, process_name, filament_names, bed, process = _printer(spec)
    layer, first_layer = _layers(process)
    if not spec.get("parts"):
        raise UserError("nothing to export: no printed parts")

    issues = []
    progress("orienting parts", 0.05)
    parts = _prepared(spec, bambu, short, filament_names, bed, process, (0.05, 0.35), issues=issues)

    palette = {m: bambu.colours(FILAMENT_LINES[m]) for m in {p["material"] for p in parts.values()} if m in FILAMENT_LINES} if bambu else {}
    hooks = [h for h in spec.get("hooks") or [] if any(i in parts for i in h["objects"])]
    if not bambu:
        issues.append(_issue("plain_3mf", "warning", [], "No Bambu CLI is configured. Exported a plain 3MF and oriented STLs without slicing, filament colours, print settings or hardware pauses. Set these in your slicer before printing."))
        for h in hooks:
            issues.append(_issue("extras_skipped", "warning", sorted(i for i in h["objects"] if i in parts), f"{h['plugin']}: print extras require a Bambu project and are omitted from the plain 3MF."))
        zoned = [p for p in parts.values() if p.get("zones")]
        if zoned:
            names = ", ".join(p["name"] for p in zoned)
            verb = "prints" if len(zoned) == 1 else "print"
            issues.append(_issue("zones_skipped", "warning", sorted(p["id"] for p in zoned), f"Print-stronger and support areas need Bambu Studio, so the plain 3MF leaves them out: {names} {verb} the same all through."))
        hooks = []
    limit = MAX_SLOTS.get(printer["id"], 16) if bambu else max(len(parts), 1)
    slot_printer = "X1C with four AMS units" if printer["id"] == "x1c" else f"{short}'s AMS"
    extra = _paints(hooks, parts, filament_names, short, issues=issues)
    if bambu:
        palette.update({m: bambu.colours(FILAMENT_LINES[m]) for m, _, _ in extra if m in FILAMENT_LINES and m not in palette})
    slots = assign_slots(list(parts.values()), palette, extra, limit, slot_printer, issues=issues)
    _supports(parts, hooks)
    progress("laying out plates", 0.4)
    bed_warnings = []
    plates = plan(list(parts.values()), bed, spec.get("layout"), warnings=bed_warnings)
    for w in bed_warnings:
        issues.append(_issue(w["code"], "warning", w["objects"], w["message"], "Scale or cut the part in Bambu Studio if needed."))
    for pl in plates:
        ids = {e["id"] for e in pl["objects"]}
        pl["filaments"] = sorted({parts[i]["slot"] for i in ids} | {s["slot"] for s in slots if ids & set(s["painted"])})
        pl["changes"] = filament_changes(pl, parts, layer, first_layer)
    color = {s["slot"]: s["color"] for s in slots}
    if bambu and len(slots) > AMS_SLOTS:
        issues.append(_issue("ams_slots", "warning", [], f"This design uses {len(slots)} filaments: one AMS holds {AMS_SLOTS}, so it needs a second AMS unit or a spool swap by hand.", "Give parts that can share a colour the same colour, or plan the swap."))

    for p in parts.values():
        path = stl_dir / f"{p['id']}.stl"
        p["mesh"].export(path)
        p["stl_out"] = str(path)
        issues += _part_issues(p, bambu)

    progress("drawing plates", 0.5)
    thumbs = {}
    with tempfile.TemporaryDirectory(prefix="clay-plates-") as tmp:
        bed_stl = _bed_stl(tmp, bed.size)
        for n, pl in enumerate(plates, 1):
            pl["n"] = n
            img = plates_dir / f"plate_{n}.png"
            big = plate_picture(pl, parts, bed, color, bed_stl, img)
            thumbs[n] = (big, _small(big))
            pl["image_abs"] = str(img.resolve())

    for pl in plates:
        pl["pauses"] = _plate_pauses(pl, parts)
    towers = [_tower(pl, parts, bed, issues if len(pl["filaments"]) > 1 else None) for pl in plates]

    progress("writing the 3MF", 0.65)
    objects, items, settings_objects, settings_plates = [], [], [], []
    oid = 0
    for idx, pl in enumerate(plates):
        ox, oy = plate_origin(idx, len(plates), bed.size)
        oids = []
        for e in pl["objects"]:
            oid += 1
            p = parts[e["id"]]
            objects.append(mesh_xml(oid, p["mesh"], p["name"]))
            items.append(item_xml(oid, e["turn_z"], ox + e["at"][0], oy + e["at"][1]))
            settings_objects.append({"oid": oid, "name": p["name"], "extruder": p["slot"], "support": p["support"]})
            p["oid"] = oid
            oids.append(oid)
        settings_plates.append({"n": pl["n"], "name": pl["name"], "oids": oids})

    now = datetime.now(UTC)
    metadata = [
        ("Application", f"BambuStudio-{bambu.version}" if bambu else "Clay"),
        ("Title", spec["title"]),
        ("Designer", spec.get("designer") or "Clay"),
        ("Description", _description(spec, plates, parts, slots, machine_name, bambu=bool(bambu))),
        ("CreationDate", now.strftime("%Y-%m-%d")),
        ("ModificationDate", now.strftime("%Y-%m-%d")),
    ]
    project = {}
    if bambu:
        metadata += [
            ("BambuStudio:3mfVersion", "1"),
            ("ProfileTitle", f"{machine_name}, {process_name}"),
            ("ProfileDescription", _profile_description(plates, slots, spec.get("process_settings") or {}, short)),
        ]
        presets = [filament_names[s["material"]] for s in slots]
        ps_warnings = []
        project = bambu.project_settings(machine_name, process_name, presets, [s["color"].upper() for s in slots], spec.get("bed_type"), next(iter(parts.values()))["stl_out"], spec.get("process_settings"), warnings=ps_warnings)
        for w in ps_warnings:
            issues.append(_issue("unknown_process_settings", "warning", [], w))
        if any(len(pl["filaments"]) > 1 for pl in plates):
            _write_towers(project, plates, towers, bed)
    file = Path(spec["file"])
    attachments = [a for a in spec.get("attachments") or [] if Path(a["path"]).is_file()] if bambu else []
    extras, found = [], {}
    with tempfile.TemporaryDirectory(prefix="clay-3mf-") as pkg_tmp:
        pkg = Path(pkg_tmp) / "current"
        model = model_xml(objects, items, metadata, bambu=bool(bambu))
        if bambu:
            write_package(pkg, model, settings_xml(settings_objects, settings_plates), project, pauses_xml(plates), thumbs, attachments)
        else:
            write_plain_package(pkg, model)
        for k, hook in enumerate(hooks):
            progress(f"writing {hook['plugin']}'s print extras", 0.66 + 0.03 * k / len(hooks))
            hook_pkg = Path(pkg_tmp) / f"hook_{k}"
            shutil.copytree(pkg, hook_pkg)
            done = run_hook(hook, hook_pkg, parts, slots, printer, root)
            extras.append(done)
            for w in done["warnings"]:
                issues.append(_issue("extras", "warning", [], f"{hook['plugin']}: {w}"))
            if done["error"]:
                issues.append(
                    _issue(
                        "extras_failed",
                        "warning",
                        sorted(i for i in hook["objects"] if i in parts),
                        f"{hook['plugin']} couldn't write its print extras into the 3MF: {done['error']}",
                        "The 3MF was still written without that hook's extras. Fix the plugin or clear extras and export again if you need them.",
                    )
                )
                shutil.rmtree(hook_pkg, ignore_errors=True)
            else:
                shutil.rmtree(pkg)
                hook_pkg.rename(pkg)
        if bambu:
            progress("splitting parts into their pieces", 0.69)
            volume_parts = []
            for pid, p in parts.items():
                obj_meta = {"enable_support": "1", "support_type": p["support_type"]} if p.get("support_type") else {}
                if p.get("supports_forced"):
                    issues.append(_issue("supports_forced", "info", [pid], f"The {p['name']}'s print extras turn supports off; its {p['supports_forced']} area adds them in that one spot."))
                volume_parts.append({
                    "id": pid,
                    "oid": p["oid"],
                    "name": p["name"],
                    "volumes": _part_zones_for_volumes(p),
                    "object_metadata": obj_meta,
                })
            found = export3mf_volumes.write(pkg, volume_parts)
            issues += [_issue("pieces_whole", "info", [pid], f"{parts[pid]['name']} is {n} separate pieces, too many to list one by one, so it stays one part in Bambu Studio.") for pid, n in found.items() if n > export3mf_volumes.MAX_PIECES]
        zip_package(pkg, file)

    sliced = None
    if bambu and spec.get("slice", True):
        progress(f"slicing {len(plates)} plate{'' if len(plates) == 1 else 's'} in Bambu Studio", 0.7)
        sliced = slice_all(bambu, file, len(plates))
        if not sliced["ok"] and "WipeTower" in sliced.get("log", "") and _tower_on(project):
            # A tower Clay thought would clear still met a part. Turn it off and slice again.
            _project_set(project, "enable_prime_tower", 0)
            _rewrite_project(file, project)
            for issue in issues:
                if issue["code"] == "tower_blocked" and "smaller one" in issue["message"]:
                    issue["message"] = issue["message"].replace("with a smaller one", "without one")
            if not any(i["code"] == "tower_blocked" for i in issues):
                issues.append(_issue("tower_blocked", "warning", [], "A prime tower overlapped a part, so the file was made without one. Add or scale it in Bambu Studio."))
            sliced = slice_all(bambu, file, len(plates))
        if not sliced["ok"]:
            missing = [n for n in range(1, len(plates) + 1) if n not in sliced["plates"]]
            what = f"plates {', '.join(map(str, missing))} didn't slice" if missing else f"the CLI exited with {sliced.get('code')}"
            issues.append(_issue("slice_failed", "warning", [], f"Bambu Studio couldn't slice the 3MF: {what}. {sliced['log']}".strip(), "The unsliced 3MF is still downloadable. Open it in Bambu Studio to inspect or slice it."))

    progress("writing the report", 0.95)
    out_plates = []
    for pl in plates:
        stats = (sliced or {}).get("plates", {}).get(pl["n"], {})
        changes = stats["filament_changes"] if stats else pl["changes"]
        entry = {
            "n": pl["n"],
            "name": pl["name"],
            "filaments": pl["filaments"],
            "filament_changes": changes if bambu else None,
            "fill": pl["fill"],
            "moved": pl["moved"],
            "objects": [
                {
                    "id": e["id"], "name": parts[e["id"]]["name"], "rotate": parts[e["id"]]["rotate"],
                    "auto": parts[e["id"]]["auto"], "turn_z": e["turn_z"], "at": [round(v, 2) for v in e["at"]],
                    "custom": e["custom"], "size_mm": [round(v, 1) for v in parts[e["id"]]["size"]],
                    "pieces": found.get(e["id"]), "stl": rel(parts[e["id"]]["stl_out"]),
                    **({"zones": _zone_report_entries(parts[e["id"]])} if parts[e["id"]].get("zones") else {}),
                    **_copy(parts[e["id"]]),
                }
                for e in pl["objects"]
            ],
            "time_s": stats.get("time_s"),
            "grams": stats.get("grams"),
            "image": rel(pl["image_abs"]),
            "pauses": pl["pauses"] if bambu else [],
            "support": (stats["support"] if stats else any(parts[e["id"]]["support"] for e in pl["objects"])) if bambu else False,
            "support_required": not bambu and any(parts[e["id"]]["candidate"]["overhang_area_mm2"] > 0 for e in pl["objects"]),
        }
        if bambu and changes > MANY_CHANGES:
            per = ", ".join(f"{color[n]}" for n in pl["filaments"])
            issues.append(_issue("filament_changes", "warning", [e["id"] for e in pl["objects"]], f"plate {pl['n']} ({pl['name']}) {'has' if stats else 'needs about'} {changes} filament changes: its parts are {len(pl['filaments'])} colours ({per}) printing at the same heights, and every change purges filament and takes time.", "Give each colour its own plate (print.plate on the parts), or give the small parts the colour of the big one."))
        if stats and pl["pauses"] and stats.get("pause_count", 0) < len(pl["pauses"]):
            issues.append(_issue("slice_failed", "warning", [e["id"] for e in pl["objects"]], f"plate {pl['n']}: the sliced G-code has {stats.get('pause_count', 0)} of its {len(pl['pauses'])} pauses.", "Export again; if it persists, add the pause by hand in Bambu Studio."))
        out_plates.append(entry)
    sheet = contact_sheet(plates, plates_dir / "plates.png")
    times = [p["time_s"] for p in out_plates]
    grams = [p["grams"] for p in out_plates]
    ok = bool(sliced and sliced["ok"])
    return {
        "file": rel(file),
        "printer": machine_name,
        "printer_id": printer["id"],
        "printer_title": printer["title"],
        "process": process_name if bambu else None,
        "bed_type": project.get("curr_bed_type"),
        "filaments": [{"slot": s["slot"], "material": s["material"], "preset": filament_names[s["material"]] if bambu else None, "color": s["color"], "name": s["name"], "objects": sorted(p["id"] for p in s["parts"]), "painted": s["painted"]} for s in slots],
        "extras": extras,
        "seams": [seam for done in extras for seam in done.get("seams") or []],
        "process_settings": (spec.get("process_settings") or {}) if bambu else {},
        "attachments": [f"Auxiliaries/{AUX_FOLDERS[a['kind']]}/{Path(a['path']).name}" for a in attachments],
        "plates": out_plates,
        "sliced": ok,
        "total_time_s": sum(times) if ok and all(t is not None for t in times) else None,
        "total_grams": round(sum(grams), 2) if ok and all(g is not None for g in grams) else None,
        "issues": issues,
        "contact_sheet": rel(sheet),
        "bambu_version": bambu.version if bambu else None,
    }


def plates(spec_path, out_path) -> dict:
    """The plates export3mf would print, as JSON at out_path, without writing the 3MF, its pictures
    or STLs, or slicing: the spec is export3mf's, with its optional `layout` and `cache_dir`."""
    spec = json.loads(Path(spec_path).read_text())
    bambu, printer, short, _, _, filament_names, bed, process = _printer(spec)
    if not spec.get("parts"):
        raise UserError("nothing to lay out: no printed parts")
    issues = []
    progress("orienting parts", 0.05)
    parts = _prepared(spec, bambu, short, filament_names, bed, process, (0.05, 0.85), issues=issues)
    hooks = [h for h in spec.get("hooks") or [] if any(i in parts for i in h["objects"])] if bambu else []
    extra = _paints(hooks, parts, filament_names, short, issues=issues)
    _supports(parts, hooks)
    progress("laying out plates", 0.9)
    bed_warnings = []
    laid = plan(list(parts.values()), bed, spec.get("layout"), warnings=bed_warnings)
    for w in bed_warnings:
        issues.append(_issue(w["code"], "warning", w["objects"], w["message"], "Scale or cut the part in Bambu Studio if needed."))
    issues += [i for p in parts.values() for i in _part_issues(p, bambu)]
    out_plates = []
    for n, pl in enumerate(laid, 1):
        pl = {"n": n, **pl, "tower": None}
        ids = {e["id"] for e in pl["objects"]}
        filaments = {(parts[i]["material"], _slot_colour(parts[i])) for i in ids} | {(m, c.lower()) for m, c, i in extra if i in ids}
        if len(filaments) > 1:
            spot = _tower(pl, parts, bed, issues)
            if spot:
                x, y, side = spot
                x, y = x - BRIM, y - BRIM
                pl["tower"] = [round(x, 1), round(y, 1), round(x + side, 1), round(y + side, 1)]
        out_plates.append(pl)
    result = {
        "printer_id": printer["id"],
        "bed": {"size": list(bed.size), "height": bed.height, "margin": bed.margin, "usable": list(bed.usable), "exclude": bed.exclude},
        "spacing": SPACING,
        "tower_gap": TOWER_GAP,
        "plates": out_plates,
        "parts": {p["id"]: laid_part(p) for p in parts.values()},
        "issues": issues,
    }  # fmt: skip
    progress("writing the plates", 0.95)
    out = Path(out_path)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(result))
    return {"path": str(out), "plates": len(laid)}


def laid_part(p) -> dict:
    """A part as the plates command gives it: how it sits on the bed, its outline, its colour and
    the colours its print extras paint on it (`paint`, when there are any), so Print mode counts a
    plate's filaments as the export does."""
    out = {
        "name": p["name"],
        "matrix": [round(float(v), 6) for v in np.asarray(p["matrix"]).ravel()],
        "size": [round(v, 2) for v in p["size"]],
        "rotate": p["rotate"], "auto": p["auto"], "support": p["support"], "pad": p["pad"],
        "material": p["material"], "color": _slot_colour(p), "footprint": rings(p["footprint"]),
    }  # fmt: skip
    if p.get("paint"):
        out["paint"] = sorted({c.lower() for c in p["paint"]})
    return out


def _slot_colour(p) -> str:
    return (p.get("color") or "#f59e0b").lower()


def _profile_description(plates, slots, settings, printer="X1C") -> str:
    n = len(plates)
    text = f"{n} plate{'' if n == 1 else 's'} for the {printer}, every part in its own colour ({len(slots)} filament{'' if len(slots) == 1 else 's'}); parts turned to print without support where they can."
    if settings:
        text += " Process changes: " + ", ".join(f"{k} = {v}" for k, v in settings.items()) + "."
    return text


def _one(v):
    return v[0] if isinstance(v, list) and v else v


def _orientation_words(p) -> str:
    c = p["candidate"]
    w, d, h = p["size"]
    return f"{w:.0f} x {d:.0f} x {h:.0f} mm, {c['bed_contact_mm2']:.0f} mm² on the bed"


def _plate_pauses(plate, parts) -> list[dict]:
    """The plate's pauses, one per height: every captive pocket closed by that layer."""
    by_z = {}
    for e in plate["objects"]:
        for pause in parts[e["id"]]["pauses"]:
            by_z.setdefault(pause["z"], []).append((e["id"], pause))
    out = []
    for z in sorted(by_z):
        counts = {}
        for part, pause in by_z[z]:
            key = (pause["object"], part, pause["label"], pause.get("note"))
            counts[key] = counts.get(key, 0) + 1
        msgs = [f"insert {n} × {label} into {part}" + (f", {note}" if note else "") for (_, part, label, note), n in counts.items()]
        message = "; ".join(msgs)
        out.append({"z": z, "message": message[0].upper() + message[1:], "objects": sorted({o for (o, _, _, _) in counts if o})})
    return out


def run_hook(hook, pkg, parts, slots, printer, root) -> dict:
    """Runs one export-extra plugin's hook on the unpacked 3MF (docs/PLUGINS.md 4.10): the request on
    stdin, JSON-lines events back. {"plugin", "summary", "warnings", "error"}."""
    objects = []
    for pid, entry in sorted(hook["objects"].items()):
        p = parts.get(pid)
        if p is None:
            continue
        objects.append({
            "id": pid, "object_id": p["oid"], "name": p["name"], "stl": str(Path(p["stl_out"]).resolve()),
            "rotate": p["rotate"], "extruder": p["slot"], "extras": entry,
            # the part's own frame (its rendered STL, where print extras pick faces) to the 3MF mesh
            "matrix": [float(v) for v in np.asarray(p["matrix"]).ravel()],
            "source_sha256": p["source_sha256"],
        })  # fmt: skip
    with tempfile.TemporaryDirectory(prefix="clay-hook-") as work:
        req = {
            "api_version": 1, "stage": "export3mf",
            "plugin": {"id": hook["plugin"], "version": hook.get("version"), "dir": hook.get("dir")},
            "package_dir": str(pkg), "project": {"dir": str(root)}, "objects": objects,
            "filaments": [{"slot": s["slot"], "material": s["material"], "color": s["color"]} for s in slots],
            "printer": {"id": printer["id"]}, "work_dir": work,
        }  # fmt: skip
        env = {**os.environ, **(hook.get("env") or {})}
        log("export hook: " + " ".join(hook["command"]))
        try:
            res = subprocess.run(hook["command"], input=json.dumps(req) + "\n", capture_output=True, text=True, cwd=work, env=env, timeout=HOOK_TIMEOUT)
        except subprocess.TimeoutExpired:
            return {"plugin": hook["plugin"], "summary": None, "warnings": [], "error": f"it took longer than {HOOK_TIMEOUT} s and was stopped."}
        except OSError as e:
            return {"plugin": hook["plugin"], "summary": None, "warnings": [], "error": f"it didn't start: {e}"}
    final = None
    for line in res.stdout.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict) and event.get("event") in ("result", "error"):
            final = event
    if res.returncode == 0 and final and final["event"] == "result":
        return {"plugin": hook["plugin"], "summary": final.get("summary"), "warnings": list(final.get("warnings") or []), **({"seams": final["seams"]} if final.get("seams") else {}), "error": None}
    if final and final["event"] == "error":
        message = final.get("message")
    else:
        tail = [ln for ln in res.stderr.splitlines() if ln.strip()]
        message = f"it crashed (exit {res.returncode}): {tail[-1] if tail else 'no output'}"
    return {"plugin": hook["plugin"], "summary": None, "warnings": [], "error": message}


def _copy(p) -> dict:
    """Which object a build item prints and which copy it is (docs/ASSEMBLY.md 4.4): the installed
    one ("use", copy 0), a spare, or a stored replacement, with the 3MF object id and the hash of
    the STL it was made from."""
    return {"source_object_id": p.get("source_object_id") or p["id"], "copy": p.get("copy", 0), "copy_role": p.get("copy_role") or "use", "object_id": p["oid"], "source_sha256": p["source_sha256"]}


def _sha256(path) -> str | None:
    try:
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    except OSError:
        return None
