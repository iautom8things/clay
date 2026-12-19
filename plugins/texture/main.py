"""Surface texture (docs/PLUGINS.md, kind transform): displaces a part's surface
with a procedural or photo heightmap and keeps it watertight."""

from __future__ import annotations

import math

import numpy as np
import trimesh

import clay_plugin as cp
import texture_tiles
from texture_mesh import TextureError, texture, weld

PHOTO_WIDTH_MM = 30.0
SIDE_NAMES = {"top": "top", "bottom": "bottom", "front": "front", "back": "back",
              "left": "left side", "right": "right side", "sides": "sides"}


def tile_for(req) -> tuple[texture_tiles.Tile, float]:
    """The tile and its width in mm."""
    p = req["params"]
    if p["pattern"] == "image":
        image = req["inputs"].get("image")
        if not image:
            raise cp.UserError("pattern image needs a photo: pass inputs.image, a project image such as .clay/media/photo.jpg.")
        try:
            tile = texture_tiles.from_photo(image["path"])
        except OSError as e:
            raise cp.UserError(f"Clay can't read {image['path']} as an image: {e}.") from e
        # the mirrored tile holds the photo twice each way
        return tile, 2 * (p["scale"] or PHOTO_WIDTH_MM)
    tile = texture_tiles.load(p["pattern"])
    return tile, p["scale"] or tile.tile_mm


def mm(x: float) -> str:
    return f"{round(x, 1):g} mm"


def size_phrase(tile: texture_tiles.Tile, tile_w: float) -> str:
    mm_ = mm(tile_w)
    return {
        "pitch": f"at a {mm_} pitch",
        "cell": f"with {mm_} cells",
        "weave repeat": f"with a {mm_} weave repeat",
        "brick length": f"with {mm_} bricks",
        "photo width": f"with the photo {mm(tile_w / 2)} wide",
    }.get(tile.unit, f"in {mm_} tiles")


def plain_phrase(region: dict, hidden: int, fraction: float, kept_clear: float) -> str:
    """What the texture leaves alone, from the region rules people use most."""
    plain = [SIDE_NAMES[r["side"]] for r in region.get("exclude") or []
             if isinstance(r, dict) and r.get("side") in SIDE_NAMES and len(r) <= 2]
    include = region.get("include") or []
    if hidden:
        plain += ["holes", "inner walls"]
    if kept_clear:
        plain += ["faces that meet other parts"]
    are = f"the {join(plain)} {'are' if len(plain) > 1 or plain[0].endswith('s') else 'is'} plain" if plain else ""
    named = [SIDE_NAMES[r["side"]] for r in include
             if isinstance(r, dict) and r.get("side") in SIDE_NAMES and len(r) <= 2]
    if include and len(named) == len(include):
        return f"on the {join(named)} only" + (f"; {are}" if are else "")
    return are or f"on {round(fraction * 100)}% of its surface"


def join(items):
    return items[0] if len(items) == 1 else ", ".join(items[:-1]) + " and " + items[-1]


def summary(name, tile, p, stats):
    depth = f"{p['depth']:g} mm"
    how = {"out": f"{depth} deep", "in": f"{depth} into its surface",
           "both": f"{depth} deep, centred on its surface"}[p["direction"]]
    size = size_phrase(tile, stats["tile_mm"][0])
    if tile.name == "knurl":
        first = f"Knurled {name} {how} {size}"
    else:
        first = f"Gave {name} a {tile.noun} {how} {size}"
    where = plain_phrase(p["region"], stats["hidden_faces"], stats["region_fraction"], stats["kept_clear_mm2"])
    # The card is read on a phone: how it was projected only when it shows (a seam closes
    # around a wrap). Triangle counts are in plugin_run's first line and the data.
    proj = stats["projection"]
    if proj in ("cylinder", "wrap"):
        return f"{first}, {where}, wrapped {stats['tiles_around']} tiles around the {stats['axis'].upper()} axis."
    if proj == "sphere":
        return f"{first}, {where}, wrapped as a sphere about {stats['axis'].upper()}."
    return f"{first}, {where}."


def preview(mesh: trimesh.Trimesh, region_faces: np.ndarray, matrix, tile_w: float, obj_id: str):
    """Two looks: the whole part, and a close-up of about 4 tiles of the texture
    from a little above its surface, centred on the textured area."""
    m = np.asarray(matrix, float).reshape(4, 4) if matrix else np.eye(4)
    if not region_faces.any():
        return None
    sub = mesh.submesh([np.flatnonzero(region_faces)], append=True)
    pts, fid = trimesh.sample.sample_surface(sub, 4000, seed=0)
    n = sub.face_normals[fid]
    # The textured point that faces the iso camera most, near the region's mid-height.
    cam = np.array([math.cos(math.radians(-60)), math.sin(math.radians(-60)), 0.3])
    cam /= np.linalg.norm(cam)
    z = pts[:, 2]
    off = np.abs(z - (z.min() + z.max()) / 2) / (np.ptp(z) / 2 + 1e-9)
    score = (n @ cam) - 0.5 * off
    i = int(np.argmax(score))
    p_world = (m @ np.append(pts[i], 1))[:3]
    n_world = m[:3, :3] @ n[i]
    n_world /= np.linalg.norm(n_world) or 1
    az = math.degrees(math.atan2(n_world[1], n_world[0])) + 20
    el = max(-60, min(70, math.degrees(math.asin(max(-1, min(1, n_world[2])))) + 25))
    return {"views": [
        {"title": "Iso", "azimuth": -60, "elevation": 30, "fit": [obj_id]},
        {"title": "Close-up", "azimuth": round(az, 1), "elevation": round(el, 1),
         "center": [round(float(x), 3) for x in p_world], "size": round(min(40, max(12, 4 * tile_w)), 1)},
    ]}


def neighbours_of(obj, p) -> list:
    """The parts to keep off, for texture(): each mesh and its poses in this part's frame."""
    if not p.get("keep_clear", True):
        return []
    out = []
    for other in obj.get("neighbours") or []:
        mesh = trimesh.load(other["stl"], force="mesh", process=False)
        out.append((mesh.vertices, mesh.faces, [np.asarray(m, float).reshape(4, 4) for m in other["poses"]]))
    return out


def left_out_warning(obj, p) -> str | None:
    """Names what keep_clear couldn't see in full. A part that failed may still count, by its
    last good shape, which is why this says "may have missed"."""
    left = obj.get("neighbours_left_out") or []
    if not left or not p.get("keep_clear", True):
        return None
    named = ", ".join(f"{x['id']} ({x['why']})" for x in left)
    return f"Keep off other parts may have missed {named}: show or fix them, then rerun the texture."


def held_warning(obj, p, hidden_faces) -> str | None:
    """Hardware that sits in this part and that keep_clear isn't keeping the texture off."""
    kept_off = {n["id"] for n in obj.get("neighbours") or []} if p.get("keep_clear", True) else set()
    held = [h["id"] for h in obj.get("hardware") or [] if h.get("feature") and h["id"] not in kept_off]
    if not held or p["direction"] != "out" or hidden_faces:
        return None
    return f"{obj['id']} holds {', '.join(held)}: check the texture stays off the faces it sits on."


def main(req):
    obj = req["inputs"]["object"]
    p = dict(req["params"])
    obj_id = obj["id"]

    cp.progress("Loading", 0.02)
    tile, tile_w = tile_for(req)
    p["scale"] = tile_w
    mesh = trimesh.load(obj["stl"], force="mesh", process=False)

    try:
        res = texture(mesh.vertices, mesh.faces, tile, p, name=obj_id, progress=cp.progress,
                      neighbours=neighbours_of(obj, p))
    except TextureError as e:
        raise cp.UserError(str(e)) from e

    cp.progress("Writing", 0.95)
    out = trimesh.Trimesh(res.vertices, res.faces, process=False)
    out.export(cp.out_path(req, f"{obj_id}.stl"))

    warnings = list(res.warnings)
    if p["depth"] < 0.3:
        warnings.insert(0, f"{p['depth']:g} mm is under 0.3 mm, the least that shows in an FDM print.")
    warnings += filter(None, [left_out_warning(obj, p), held_warning(obj, p, res.stats["hidden_faces"])])
    res.stats["pattern"] = p["pattern"]
    look = preview(trimesh.Trimesh(*weld(mesh.vertices, mesh.faces), process=False), res.region,
                   obj.get("matrix"), res.stats["tile_mm"][0], obj_id)
    result = {
        "summary": summary(obj.get("name") or obj_id, tile, req["params"], res.stats),
        "outputs": [{"name": "mesh", "type": "mesh", "file": f"{obj_id}.stl"}],
        "warnings": warnings,
        "data": res.stats,
    }
    if look:
        result["preview"] = look
    return result


if __name__ == "__main__":
    cp.run(main)
