"""print_extras at plugin_run (docs/PLUGINS.md 4.10): works out one part's print
extras (per-object Bambu settings, painted seams, fuzzy skin, AMS colour paint), resolves
regions to face sets saved in out/, and returns the entry the host stores in
the part's print.extras.print_extras. hook.py writes them into the 3MF at export.
"""

import json
import os
from pathlib import Path

import numpy as np
import trimesh

import clay_plugin as cp
import region as rg
from clay_py import color_simplify
from face_sets import open_face_set

PLUGIN = "print_extras"
MATERIALS = ("pla", "pla_matte", "petg", "abs")
PATTERNS = ("crosshatch", "grid", "gyroid", "cubic", "adaptivecubic", "honeycomb", "3dhoneycomb", "triangles", "zig-zag", "lightning")
# Per-object Bambu Studio 02.08 keys: (kind, low, high) or ("enum", values).
SETTINGS = {
    "seam_position": ("enum", ("nearest", "aligned", "back", "random")),
    "seam_slope_type": ("enum", ("none", "external", "all")),
    "wall_loops": ("int", 1, 20),
    "sparse_infill_density": ("percent", 0, 100),
    "sparse_infill_pattern": ("enum", PATTERNS),
    "top_shell_layers": ("int", 0, 30),
    "bottom_shell_layers": ("int", 0, 30),
    "brim_type": ("enum", ("auto_brim", "outer_only", "no_brim")),
    "brim_width": ("mm", 0, 20),
    "ironing_type": ("enum", ("no ironing", "top", "topmost", "solid")),
    "enable_support": ("enum", ("0", "1")),
}
STRENGTH = {
    "keep": {},
    "strong": {"wall_loops": "6", "top_shell_layers": "6", "bottom_shell_layers": "5", "sparse_infill_density": "30%", "sparse_infill_pattern": "gyroid"},
    "max": {"wall_loops": "10", "top_shell_layers": "8", "bottom_shell_layers": "8", "sparse_infill_density": "60%", "sparse_infill_pattern": "gyroid"},
}
SIDES = {"include": [{"side": "sides"}]}
MAX_STROKES = 200  # face-paint entries per part; paint.bin holds an entry number per face in a byte


def load(path) -> trimesh.Trimesh:
    """The STL with its faces in file order (selections and face sets index them), vertices welded."""
    mesh = trimesh.load(path, force="mesh", process=False)
    triangles = mesh.triangles
    mesh.merge_vertices()
    # After the weld: a mesh hashes by its data, and keep_stl remembers it by that hash.
    rg.keep_stl(mesh, triangles)
    return mesh


# --- settings ----------------------------------------------------------------


def setting_value(key, value) -> str:
    """A value as Bambu writes it in model_settings.config, or a UserError naming what it takes."""
    if key not in SETTINGS:
        raise cp.UserError(f"settings.{key} isn't a per-part setting print_extras sets. It takes {', '.join(SETTINGS)}.")
    kind = SETTINGS[key]
    if kind[0] == "enum":
        if str(value) not in kind[1]:
            raise cp.UserError(f"settings.{key}: {value!r} isn't one of {', '.join(kind[1])}.")
        return str(value)
    text = str(value).strip().rstrip("%").replace("mm", "").strip()
    try:
        n = float(text)
    except ValueError:
        raise cp.UserError(f"settings.{key}: {value!r} isn't a number.") from None
    lo, hi = kind[1], kind[2]
    if not lo <= n <= hi:
        raise cp.UserError(f"settings.{key}: {value} is outside {lo} to {hi}.")
    if kind[0] == "int":
        if n != int(n):
            raise cp.UserError(f"settings.{key}: {value} isn't a whole number.")
        return str(int(n))
    if kind[0] == "percent":
        return f"{n:g}%"
    return f"{n:g}"


def merged_settings(current, strength, given) -> dict:
    """The part's settings after this run: what it had, the strength preset over it, then the
    settings given (a null value drops that key)."""
    out = dict(current or {})
    out.update(STRENGTH[strength])
    for k, v in (given or {}).items():
        if v is None:
            out.pop(k, None)
        else:
            out[k] = setting_value(k, v)
    return out


# --- face sets -----------------------------------------------------------------


class Faces:
    """The face sets this run saves in out/<id>.faces.npz: indices into the STL and their centroids
    (the hook matches centroids, since the export may reorder faces)."""

    def __init__(self, req, mesh, obj):
        self.req, self.mesh, self.obj = req, mesh, obj
        self.sets = {}
        self.file = f"{obj['id']}.faces.npz"

    def add(self, name, mask) -> dict:
        idx = np.flatnonzero(mask).astype(np.int32)
        self.sets[name] = idx
        self.sets[name + "_c"] = self.mesh.triangles_center[idx].astype(np.float32)
        return {"faces": self.rel(), "key": name, "count": int(len(idx)), "area_mm2": round(float(self.mesh.area_faces[idx].sum()), 1)}

    def rel(self) -> str:
        path = Path(self.req["out_dir"]) / self.file
        return os.path.relpath(path, self.req["project"]["dir"])

    def save(self):
        if self.sets:
            np.savez_compressed(cp.out_path(self.req, self.file), **self.sets)


def resolve(req, mesh, obj, region, what) -> np.ndarray:
    mask = rg.select(mesh, region, req["project"]["dir"], obj.get("sha256"))
    if not mask.any():
        raise cp.UserError(f"The region for {what} picks no faces of {obj['id']}: widen it (within_deg, a bigger box or z band) or select the surface in the viewer.")
    return mask


def part_color(req, obj) -> str:
    """The part's scene colour: the request's, else scene.json's (older hosts don't send it)."""
    if obj.get("color"):
        return obj["color"].lower()
    try:
        scene = json.loads((Path(req["project"]["dir"]) / ".clay" / "scene.json").read_text())
        found = next((o for o in scene.get("objects", []) if o.get("id") == obj["id"]), {})
        return (found.get("color") or "#f59e0b").lower()
    except (OSError, ValueError):
        return "#f59e0b"


def whole_sides(region) -> bool:
    return region in (None, {}, SIDES)


# --- the run ---------------------------------------------------------------------


def with_defaults(req) -> dict:
    """The params with nested defaults filled, as the host does (the dev runner fills only the top)."""
    manifest = json.loads((Path(req["plugin"]["dir"]) / "manifest.json").read_text())
    props = manifest["params"]["properties"]

    def fill(schema, value):
        return {**{k: v["default"] for k, v in schema["properties"].items() if "default" in v}, **value}

    p = dict(req["params"])
    if p.get("fuzzy_skin"):
        p["fuzzy_skin"] = fill(props["fuzzy_skin"], p["fuzzy_skin"])
    if p.get("seam"):
        p["seam"] = fill(props["seam"], p["seam"])
    if p.get("simplify"):
        p["simplify"] = fill(props["simplify"], p["simplify"])
    p["paint"] = [fill(props["paint"]["items"], x) for x in p.get("paint") or []]
    return p


def main(req):
    obj = req["inputs"]["object"]
    p = with_defaults(req)
    if obj.get("role") != "part":
        raise cp.UserError(f"{obj['id']} is a {obj.get('role')}: only parts print, so only parts take print extras.")
    current = {} if p["clear"] else dict(((obj.get("print") or {}).get("extras") or {}).get(PLUGIN) or {})
    cp.progress("Loading", 0.1)
    mesh = load(obj["stl"])
    faces = Faces(req, mesh, obj)
    warnings, done = [], []
    material = obj.get("material") or "pla"
    color = part_color(req, obj)
    remade = current and current.get("mesh_sha256") not in (None, obj.get("sha256"))

    settings = merged_settings(current.get("settings"), p["strength"], p["settings"])
    if settings != (current.get("settings") or {}):
        done.append(", ".join(f"{k} {v}" for k, v in sorted(settings.items())) or "default settings")

    cp.progress("Fuzzy skin", 0.3)
    fuzzy = fuzzy_entry(req, mesh, obj, p["fuzzy_skin"], current.get("fuzzy_skin"), faces, remade, warnings, done)

    cp.progress("Paint", 0.5)
    paint = paint_entries(req, mesh, obj, p, current.get("paint") or [], faces, remade, material, color, warnings, done)
    seam = seam_entry(req, mesh, obj, p.get("seam"), current.get("seam"), faces, remade, done)
    if p.get("seam") and not p["seam"]["on"]:
        settings.pop("seam_position", None)
    faces.save()

    entry = {}
    if seam:
        entry["seam"] = seam
    if settings:
        entry["settings"] = settings
    if fuzzy:
        entry["fuzzy_skin"] = fuzzy
    if paint:
        entry["paint"] = paint
        entry["filaments"] = sorted({(x["color"], x["material"]) for x in paint if not x.get("erase") and x.get("count") != 0})
        entry["filaments"] = [{"color": c, "material": m} for c, m in entry["filaments"]]
        if view := paint_view(req, mesh, obj, paint, faces, current):
            entry["view"] = view
    if entry:
        entry.update({"mesh_sha256": obj.get("sha256") or "", "triangles": int(len(mesh.faces))})

    cp.progress("Drawing", 0.8)
    outputs = []
    if seam or paint or (fuzzy and fuzzy.get("mode") == "painted"):
        picture(req, obj, mesh, faces, paint, fuzzy, color, seam)
        outputs.append({"name": "preview", "type": "image", "file": "extras.png"})

    if not entry:
        summary = f"Cleared {obj['id']}'s print extras: it prints with the export's settings." if p["clear"] else f"{obj['id']} has no print extras: nothing to set."
    else:
        summary = f"Print extras for {obj['id']}: " + "; ".join(done or describe(entry)).rstrip(".") + ". They go into the 3MF at export_print."
    return {
        "summary": summary,
        "outputs": outputs,
        "warnings": warnings,
        "extras": {obj["id"]: entry},
        "data": {"triangles": int(len(mesh.faces)), "entry": entry},
    }


def describe(entry) -> list[str]:
    out = []
    if entry.get("settings"):
        out.append(", ".join(f"{k} {v}" for k, v in sorted(entry["settings"].items())))
    if entry.get("fuzzy_skin"):
        out.append("fuzzy skin")
    if entry.get("seam"):
        out.append(f"{entry['seam']['position']} seams: {entry['seam']['note']}")
    for x in entry.get("paint") or []:
        if x.get("erase"):
            continue
        where = "on a colour volume" if x.get("volume") else f"on {x['count']} faces" if x["count"] else "under later paint"
        out.append(f"{x['color']} {x['material'].upper()} paint {where}")
    return out


def seam_entry(req, mesh, obj, given, current, faces, remade, done):
    if not given:
        if not current or not remade:
            return current or None
        entry = dict(current)
        masks = {}
        for kind in ("enforce", "avoid"):
            if current.get(kind):
                mask = resolve(req, mesh, obj, current[kind]["region"], f"seam {kind}")
                masks[kind] = mask
                entry[kind] = {"region": rg.references(current[kind]["region"]), **faces.add(f"seam_{kind}", mask)}
        separate_seam_regions(masks)
        return entry
    if not given["on"]:
        done.append("seam plan cleared")
        return None
    position = setting_value("seam_position", given["position"])
    note = given["note"].strip()
    if not note:
        raise cp.UserError("seam.note must say where the seam belongs and why that line is least visible.")
    entry = {"position": position, "note": note}
    masks = {}
    for kind in ("enforce", "avoid"):
        if given.get(kind):
            mask = resolve(req, mesh, obj, given[kind], f"seam {kind}")
            masks[kind] = mask
            entry[kind] = {"region": rg.references(given[kind]), **faces.add(f"seam_{kind}", mask)}
    separate_seam_regions(masks)
    done.append(f"{position} seams: {note}")
    return entry


def separate_seam_regions(masks):
    if len(masks) == 2 and (masks["enforce"] & masks["avoid"]).any():
        raise cp.UserError("seam.enforce and seam.avoid overlap: choose separate regions.")


def fuzzy_entry(req, mesh, obj, given, current, faces, remade, warnings, done):
    """Whole outer walls when the region is every side (Bambu's per-object fuzzy skin), else painted
    faces. `given` is {} when the run doesn't touch fuzzy skin."""
    if not given:
        if current and current.get("mode") == "painted" and remade:
            return refresh(req, mesh, obj, current, "fuzzy", faces, warnings, "fuzzy skin")
        return current or None
    if not given["on"]:
        done.append("fuzzy skin off")
        return None
    entry = {"thickness": round(float(given["thickness"]), 3), "point_distance": round(float(given["point_distance"]), 3), "region": given["region"]}
    if whole_sides(given["region"]):
        entry["mode"] = "object"
        done.append(f"fuzzy skin on its outer walls ({entry['thickness']:g} mm)")
    else:
        mask = resolve(req, mesh, obj, given["region"], "fuzzy skin")
        entry.update({"mode": "painted", **faces.add("fuzzy", mask)})
        done.append(f"fuzzy skin on {entry['count']} faces ({entry['area_mm2']:g} mm², {entry['thickness']:g} mm)")
        flat = _flat_share(mesh, mask)
        if flat > 0.5:
            warnings.append(f"Most of the fuzzy region ({flat:.0%}) faces up or down: Bambu only fuzzes walls, so those faces print plain.")
    if obj.get("joints") or obj.get("hardware"):
        warnings.append(f"{obj['id']} fits other parts: fuzzy skin moves its outer walls by up to {entry['thickness'] / 2:g} mm, so keep it off faces that mate or slide (a region that leaves them out).")
    return entry


def _flat_share(mesh, mask) -> float:
    normals, _ = rg._normals(mesh)
    area = mesh.area_faces[mask]
    flat = np.abs(normals[mask, 2]) > 0.9
    return float(area[flat].sum() / max(area.sum(), 1e-9))


def paint_entries(req, mesh, obj, p, current, faces, remade, material, color, warnings, done):
    """The part's paint after this run: earlier paint (refreshed when the part changed), with any
    entry for the same region replaced by the new one, then the new paint in order (later wins).
    With `repaint`, earlier part-rule paint (what Colors mode makes) goes and the new paint takes
    its place over the rest, which is rebuilt from its regions: what the old strokes covered
    shows again. Paint in the part's own colour and material is an eraser: it takes
    earlier paint off its faces, and is kept so it erases again when the part changes."""
    given = p["paint"]
    sha = obj.get("sha256")
    repaint = p.get("repaint")
    layers, moved = [], False
    keys = {_key({**x, "region": rg.references(x.get("region") or {})}) for x in given}
    for x in current:
        if (repaint and part_paint(x)) or _key(x) in keys:
            continue
        if x.get("volume"):
            if remade:
                warnings.append(f"{obj['id']} changed since its {x['color']} colour volume was made: run the plugin that made it (emboss) again.")
            layers.append(x)
            continue
        # Paint a repaint keeps under Colors strokes stays when no face shows it, to show again when they go.
        under = bool(repaint or x.get("count") == 0)
        if not remade and not repaint:
            # Its stored faces already leave out what later paint covers; an eraser's work is in them.
            layers.append({**x, "under": under})
            continue
        if not x.get("region") and x.get("faces") and x.get("key") and not remade:
            # Transferred paint (e.g. from curve_split) owns an explicit stored face set with no region rule.
            mask = np.zeros(len(mesh.faces), dtype=bool)
            idx = _stored(req, x)
            mask[idx[(idx >= 0) & (idx < len(mask))]] = True
            layers.append({**x, "mask": mask, "under": under})
            continue
        what = "eraser" if x.get("erase") else f"{x['color']} paint"
        try:
            mask, region, followed = follow(req, mesh, obj, x.get("region"), what, sha)
        except cp.UserError as e:
            if remade:
                warnings.append(f"{obj['id']} changed since its {what} was set, and it couldn't follow: {e} It was dropped.")
                continue
            # The same render: its stored faces stand in for the region.
            layers.append({**x, "stuck": str(e)} if x.get("erase") else as_stored(req, mesh, x, str(e)))
            continue
        moved |= followed
        layers.append({**x, "region": region, "mask": mask, "under": under})
    if stuck := [i for i, x in enumerate(layers) if x.get("erase") and "stuck" in x]:
        # An eraser that can't be rebuilt keeps its work only in the stored faces of the paint under it.
        why = layers[stuck[-1]]["stuck"]
        for i, x in enumerate(layers[: stuck[-1]]):
            if x.get("erase"):
                layers[i] = {k: v for k, v in x.items() if k != "mask"}
            elif not x.get("volume") and "stuck" not in x:
                layers[i] = as_stored(req, mesh, x, why)
    # Strokes of one colour paint as one: a part's border with another part of its colour
    # stays put (clay_py.parts.refine `same`), as the viewer draws them.
    kinds = [(x["color"].lower(), material if x["material"] == "same" else x["material"]) for x in given]
    placed = [rg.place(mesh, x["region"]["include"][0]["part"], sha) if part_paint(x) else None for x in given]
    for i, x in enumerate(given):
        c, m = kinds[i]
        same = [q[0] for j, q in enumerate(placed) if placed[i] and j != i and q and kinds[j] == kinds[i]]
        mask, region, followed = follow(req, mesh, obj, x.get("region"), f"{c} paint", sha, same, placed[i])
        moved |= followed
        if c == color and m == material:
            layers.append({"erase": True, "color": c, "material": m, "region": region, "mask": mask, "new": True})
            continue
        if not same_plastic(m, material):
            warnings.append(f"Paint in {m.upper()} on a {material.upper()} part bonds poorly where they meet; the same material in another colour is safer.")
        layers.append({"color": c, "material": m, "region": region, "mask": mask, "new": True})
        tall = paint_height(mesh, mask)
        if tall > TALL_PAINT_MM:
            warnings.append(
                f"The {c} paint runs {tall:.0f} mm up the part as modelled: every layer there prints both colours, "
                f"about {2 * tall / LAYER_MM:.0f} filament changes with a purge each. Paint tops, text or a band a few mm tall, "
                f"or make that area its own part."
            )
    if moved:
        warnings.append(f"{obj['id']} changed since it was painted: its colours followed by part size. Check them in Colors.")
    paint = settle(req, mesh, obj, layers, faces, warnings, done)
    if p.get("simplify"):
        paint = simplify_paint(mesh, paint, faces, color, p["simplify"], done)
    if sum(1 for x in paint if not x.get("volume")) > MAX_STROKES or len(paint) > 255:
        raise cp.UserError(f"Too many strokes on {obj['id']}: merge some colours.")
    return paint


def simplify_paint(mesh, paint, faces, base_color, opts, done) -> list[dict]:
    """Apply triangle-island speck cleanup and/or N-filament reduction to settled paint."""
    min_mm2 = float(opts.get("min_island_mm2") or 0.0)
    max_fil = int(opts.get("max_filaments") or 0)
    if min_mm2 <= 0.0 and max_fil <= 0:
        return paint

    labels = np.zeros(len(mesh.faces), dtype=np.int32)
    palette = {}
    for k, x in enumerate(paint, 1):
        if x.get("volume") or x.get("erase"):
            continue
        idx = faces.sets.get(x.get("key"))
        if idx is not None and len(idx):
            labels[idx] = k
            palette[k] = {"color": x["color"], "material": x["material"]}

    if not palette:
        return paint

    cleaned, stats = color_simplify.simplify(
        mesh, labels, palette, base_color, min_island_mm2=min_mm2, max_filaments=max_fil
    )

    # Clear old paint_* keys before writing simplified face sets.
    for x in paint:
        key = x.get("key")
        if key and key.startswith("paint_"):
            faces.sets.pop(key, None)
            faces.sets.pop(key + "_c", None)

    out = []
    for k, x in enumerate(paint, 1):
        if x.get("volume") or x.get("erase"):
            out.append(x)
            continue
        mask = cleaned == k
        if not mask.any():
            continue
        out.append({**x, **faces.add(f"paint_{len(out)}", mask)})

    while out and out[0].get("erase"):
        out.pop(0)

    if stats.get("filaments_before", 0) > stats.get("filaments_after", 0):
        done.append(f"simplified to {stats['filaments_after']} filaments")
    if stats.get("islands_removed", 0) > 0:
        n_isl = stats["islands_removed"]
        n_faces = stats["faces_merged"]
        done.append(f"cleaned {n_isl} stray speck{'s' * (n_isl != 1)} ({n_faces} faces)")
    return out


def follow(req, mesh, obj, region, what, sha, same=(), placed=None):
    """A region's faces, the region as stored (ids for references, part rules for this mesh), and
    whether a part rule followed the part from another render."""
    mask, region, moved = rg.follow(mesh, region, req["project"]["dir"], sha, same, placed)
    if not mask.any():
        raise cp.UserError(f"The region for {what} picks no faces of {obj['id']}: widen it (within_deg, a bigger box or z band) or select the surface in the viewer.")
    return mask, rg.references(region), moved


def part_paint(entry) -> bool:
    """Whether a paint entry is Colors mode's: its region is exactly one part rule."""
    region = entry.get("region") or {}
    include = region.get("include") or []
    return set(region) <= {"include", "exclude"} and not region.get("exclude") and len(include) == 1 and isinstance(include[0], dict) and set(include[0]) == {"part"}


def as_stored(req, mesh, x, why) -> dict:
    """A kept entry on its stored faces, for when its region can't be rebuilt (`why`)."""
    mask = np.zeros(len(mesh.faces), dtype=bool)
    mask[_stored(req, x)] = True
    return {**x, "mask": mask, "under": True, "stuck": why}


def settle(req, mesh, obj, layers, faces, warnings, done) -> list[dict]:
    """One colour per face: each paint keeps the faces no later paint or eraser covers, and is saved
    as exactly those faces, so the export needs no order. Paint left with no faces goes, and with it
    a filament slot no face would use, except paint kept `under`, which stays with no faces and no
    slot until what covers it goes. An eraser stays, without faces, where it took paint off."""
    owner = np.full(len(mesh.faces), -1, dtype=np.int64)
    entries = []
    for x in layers:
        if x.get("erase"):
            if "mask" not in x:
                entries.append(x)
                continue
            erased = int((owner[x["mask"]] >= 0).sum())
            owner[x["mask"]] = -1
            if erased:
                entries.append(x)
            elif x.get("new"):
                warnings.append(f"{obj['id']} has no paint there, so painting its own colour changes nothing.")
            if x.get("new") and erased:
                done.append(f"{erased} faces back to {obj['id']}'s own colour")
            continue
        entries.append(x)
        if not x.get("volume"):
            owner[x["mask"] if "mask" in x else _stored(req, x)] = len(entries) - 1
    out = []
    for i, x in enumerate(entries):
        if x.get("volume"):
            out.append(x)
            continue
        if x.get("erase"):
            out.append({k: x[k] for k in ("color", "material", "region")} | {"erase": True})
            continue
        mask = owner == i
        if x.get("new") and mask.any():
            done.append(f"{x['color']} {x['material'].upper()} paint on {int(mask.sum())} faces ({float(mesh.area_faces[mask].sum()):g} mm²)")
        elif x.get("new"):
            warnings.append(f"The {x['color']} paint on {obj['id']} is under later paint, so no face shows it: list bigger parts first.")
        elif "stuck" in x and (lost := int((x["mask"] & ~mask).sum())):
            warnings.append(f"The {x['color']} paint on {obj['id']} lost {lost} faces to the new paint for good, since its faces can't be rebuilt: {x['stuck']}")
        if mask.any() or x.get("under"):
            out.append({**{k: v for k, v in x.items() if k not in ("mask", "new", "under", "stuck")}, **faces.add(f"paint_{len(out)}", mask)})
    # An eraser with nothing after it to keep off and nothing before it to take off does nothing.
    while out and out[0].get("erase"):
        out.pop(0)
    return out


def same_plastic(a, b) -> bool:
    """Whether two filaments bond like one material: PLA Basic and PLA Matte are both PLA."""
    return a.split("_")[0] == b.split("_")[0]


def paint_view(req, mesh, obj, paint, faces, current) -> dict | None:
    """What the viewer draws: one byte per STL face in out/<id>.paint.bin, 0 for the part's own
    colour and k for the k-th paint entry, whose colour is colors[k - 1] (null for an eraser;
    erasers and colour volumes own no faces)."""
    labels = np.zeros(len(mesh.faces), dtype=np.uint8)
    for k, x in enumerate(paint, 1):
        if not x.get("volume") and not x.get("erase"):
            labels[faces.sets[x["key"]]] = k
    if not labels.any():
        return None
    file = f"{obj['id']}.paint.bin"
    colors = [None if x.get("erase") else x["color"] for x in paint]
    data = labels.tobytes()
    # The viewer uses the file URL to spot a new film. A seam edit can keep the
    # previous run's file. Scene and history references protect it from pruning.
    old = current.get("view") or {}
    if obj.get("sha256") and current.get("mesh_sha256") == obj["sha256"] and old.get("colors") == colors:
        try:
            with open_face_set(req["project"]["dir"], old.get("file")) as stream:
                if stream.read(len(data) + 1) == data:
                    return old
        except cp.UserError:
            pass
    Path(cp.out_path(req, file)).write_bytes(data)
    return {"file": os.path.relpath(Path(req["out_dir"]) / file, req["project"]["dir"]), "colors": colors}


LAYER_MM = 0.2
TALL_PAINT_MM = 3.0


def paint_height(mesh, mask) -> float:
    """How tall a painted area is, as modelled: the layers where both colours print."""
    z = mesh.triangles[mask][:, :, 2]
    return float(z.max() - z.min()) if len(z) else 0.0


def _key(paint):
    """What a paint covers: its colour volume, else its region."""
    return paint.get("volume") or json.dumps(paint.get("region") or {}, sort_keys=True)


def refresh(req, mesh, obj, entry, name, faces, warnings, what):
    """Re-resolves a stored region on the part's new mesh. A viewer selection can't follow it."""
    try:
        mask = resolve(req, mesh, obj, entry.get("region"), what)
    except cp.UserError as e:
        warnings.append(f"{obj['id']} changed since its {what} was set, and it couldn't follow: {e} It was dropped.")
        return None
    return {**entry, **faces.add(name, mask)}


# --- preview ---------------------------------------------------------------------


def picture(req, obj, mesh, faces, paint, fuzzy, color, seam=None):
    """The part with colour paint, fuzzy skin tint, green seam enforcers and red blockers."""
    from clay_py import look

    work = Path(req["work_dir"])
    base = np.ones(len(mesh.faces), dtype=bool)
    painted, volumes = {}, []
    for x in paint:
        if x.get("erase"):
            continue
        if x.get("volume"):
            volumes.append(x)
            continue
        # Settled paint owns its faces alone, so each colour draws as one layer.
        painted.setdefault(x["color"], []).append(faces.sets[x["key"]])
    layers = [(c, np.concatenate(idx), f"{c} paint") for c, idx in painted.items()]
    if fuzzy and fuzzy.get("mode") == "painted":
        idx = faces.sets.get(fuzzy["key"])
        layers.insert(0, (_tint(color), idx if idx is not None else _stored(req, fuzzy), "fuzzy skin"))
    if seam:
        for kind, tint in (("avoid", "#ef4444"), ("enforce", "#22c55e")):
            if seam.get(kind):
                ref = seam[kind]
                idx = faces.sets.get(ref["key"])
                layers.append((tint, idx if idx is not None else _stored(req, ref), f"Seam {kind}"))
    objs = []
    taken = np.zeros(len(mesh.faces), dtype=bool)
    for i, (c, idx, label) in enumerate(reversed(layers)):
        sel = np.zeros(len(mesh.faces), dtype=bool)
        sel[idx] = True
        sel &= ~taken
        taken |= sel
        if sel.any():
            objs.append(_obj(look, work, f"layer{i}", label, mesh, sel, c))
    rest = base & ~taken
    if rest.any():
        objs.insert(0, _obj(look, work, "part", obj["id"], mesh, rest, color))
    for i, x in enumerate(volumes):
        path = Path(req["project"]["dir"]) / x["volume"]
        if path.is_file():
            vol = trimesh.load(path, force="mesh")
            objs.append(look.Obj(f"volume{i}", f"{x['color']} volume", path, np.eye(4), look._rgb(x["color"], 0), 1.0, False, vol.vertices))
    views = [{"title": "Iso", "azimuth": -60, "elevation": 30}, {"title": "Top", "azimuth": -90, "elevation": 90, "ortho": True}]
    if seam:
        views = [{"title": "Front", "azimuth": -90, "elevation": 0, "ortho": True}, *views[:1], {"title": "Back", "azimuth": 90, "elevation": 0, "ortho": True}, views[1]]
    look.render(objs, look._views(views), cp.out_path(req, "extras.png"), size=(1000, 1000))


def _stored(req, x):
    with open_face_set(req["project"]["dir"], x["faces"]) as stream, np.load(stream) as z:
        return z[x["key"]]


def _obj(look, work, oid, label, mesh, mask, color):
    sub = mesh.submesh([np.flatnonzero(mask)], append=True)
    path = work / f"{oid}.stl"
    sub.export(path)
    return look.Obj(oid, label, path, np.eye(4), look._rgb(color, 0), 1.0, False, sub.vertices)


def _tint(color):
    from clay_py import look

    r, g, b = look._rgb(color, 0)
    return "#%02x%02x%02x" % tuple(int(v + (255 - v) * 0.55) for v in (r, g, b))


if __name__ == "__main__":
    cp.run(main)
