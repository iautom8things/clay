"""Thickness: where a part's walls are too thin to print (docs/PLUGINS.md, kind analyze).

Each face of the mesh, split finely enough to show where, gets the distance from its
middle straight inward (along -normal) to the far side of the wall, as printability
measures it. The plugin draws that as a colour map from four sides and reports the
thinnest spots, in the object's frame and in the world, so the agent can look there."""

import fast_simplification
import numpy as np
import trimesh
from clay_py.printability import thickness as ray_thickness
from scipy import sparse
from scipy.spatial import cKDTree

import clay_plugin as cp
import heatmap

MAX_FACES = 100_000  # decimate anything bigger first
MAX_SPLIT = 250_000  # faces after splitting long edges
NOZZLE_MM = 0.8  # two lines of a 0.4 mm nozzle: the thinnest wall that prints
SPOT_RADIUS_MM = 2.0
SPOTS = 5
MIN_SPOT_MM2 = 0.5


def prepare(mesh: trimesh.Trimesh) -> trimesh.Trimesh:
    """At most MAX_FACES faces, then long edges split so a map has room to show where."""
    if len(mesh.faces) > MAX_FACES:
        v, f = fast_simplification.simplify(np.asarray(mesh.vertices, float), np.asarray(mesh.faces), target_count=MAX_FACES)
        mesh = trimesh.Trimesh(v, f, process=True)
    edge = float(np.clip(max(mesh.extents) / 120, 0.4, 3.0))
    while True:
        v, f = trimesh.remesh.subdivide_to_size(mesh.vertices, mesh.faces, max_edge=edge, max_iter=8)
        if len(f) <= MAX_SPLIT or edge > max(mesh.extents):
            return trimesh.Trimesh(v, f, process=False)
        edge *= 1.5


def measure(mesh: trimesh.Trimesh, cap: float) -> np.ndarray:
    """Per face, the wall thickness behind its middle; inf when thicker than cap."""
    return ray_thickness(mesh, mesh.triangles_center, mesh.face_normals, cap)


def spots(mesh: trimesh.Trimesh, t: np.ndarray, min_wall: float) -> list[dict]:
    """Thin faces grouped by nearness, thinnest first: where, how thin and how much."""
    thin = np.nonzero(t < min_wall)[0]
    if len(thin) == 0:
        return []
    centers = mesh.triangles_center[thin]
    pairs = cKDTree(centers).query_pairs(SPOT_RADIUS_MM, output_type="ndarray")
    g = sparse.coo_matrix((np.ones(len(pairs)), (pairs[:, 0], pairs[:, 1])), shape=(len(thin),) * 2)
    _, labels = sparse.csgraph.connected_components(g, directed=False)
    out = []
    for k in range(labels.max() + 1):
        faces = thin[labels == k]
        # The thinnest faces' middle one, so a look centred there sees the whole spot.
        low = faces[t[faces] <= t[faces].min() + 0.05]
        mid = mesh.triangles_center[low].mean(axis=0)
        worst = low[np.argmin(np.linalg.norm(mesh.triangles_center[low] - mid, axis=1))]
        out.append({
            "min_mm": round(float(t[worst]), 2),
            "area_mm2": round(float(mesh.area_faces[faces].sum()), 1),
            "at": [round(float(c), 2) for c in mesh.triangles_center[worst]],
            "normal": [round(float(c), 3) for c in mesh.face_normals[worst]],
            "size_mm": [round(float(s), 1) for s in np.ptp(mesh.triangles_center[faces], axis=0)],
        })
    # Under half a mm² is a ray grazing an edge or a crease in a scan, not a wall.
    out = [s for s in out if s["area_mm2"] >= MIN_SPOT_MM2]
    out.sort(key=lambda s: (s["min_mm"], -s["area_mm2"]))
    return out


def to_world(matrix, point):
    m = np.asarray(matrix, float).reshape(4, 4)
    return [round(float(c), 2) for c in (m @ np.append(point, 1.0))[:3]]


def look_at(matrix, spot) -> dict:
    """look's arguments for a spot: centred on it, seen from outside along its face normal,
    wide enough for the whole spot."""
    n = np.asarray(matrix, float).reshape(4, 4)[:3, :3] @ np.asarray(spot["normal"], float)
    n /= np.linalg.norm(n) or 1.0
    return {
        "center": spot["world"],
        "size": round(max(20.0, 1.5 * max(spot["size_mm"]))),
        "azimuth": round(float(np.degrees(np.arctan2(n[1], n[0])))),
        "elevation": round(float(np.degrees(np.arcsin(np.clip(n[2], -1, 1))))),
    }


def main(req):
    obj, p = req["inputs"]["object"], req["params"]
    min_wall = float(p["min_wall"])
    cap = max(4.0, 3 * min_wall)

    cp.progress("Loading", 0.05)
    original = trimesh.load(obj["stl"], force="mesh", process=True)
    cp.progress("Splitting the surface", 0.15)
    mesh = prepare(original)
    cp.progress("Measuring walls", 0.3)
    t = measure(mesh, cap)
    every = spots(mesh, t, min_wall)
    found = every[:SPOTS]
    for s in found:
        s["world"] = to_world(obj["matrix"], s["at"])

    finite = t[np.isfinite(t)]
    thinnest = every[0]["min_mm"] if every else (round(float(finite[finite >= min_wall].min()), 2) if (finite >= min_wall).any() else None)
    under = round(sum(s["area_mm2"] for s in every), 1)
    unprintable = round(float(sum(s["area_mm2"] for s in every if s["min_mm"] < NOZZLE_MM)), 1)

    cp.progress("Drawing the map", 0.6)
    title = f"{obj['id']}: " + (
        f"thinnest {thinnest:g} mm, {under:g} mm² under {min_wall:g} mm" if found else f"every wall is at least {min_wall:g} mm"
    )
    heatmap.draw(mesh, t, min_wall, cap, title, found, cp.out_path(req, "thickness.png"))
    outputs = [{"name": "map", "type": "image", "file": "thickness.png"}]
    if found:
        cp.progress("Drawing the worst spot", 0.85)
        heatmap.closeup(mesh, t, min_wall, cap, found[0], cp.out_path(req, "worst.png"))
        outputs.append({"name": "worst", "type": "image", "file": "worst.png"})

    if not found:
        summary = f"Every wall of {obj['id']} is at least {min_wall:g} mm thick" + (
            f"; the thinnest is {thinnest:g} mm." if thinnest is not None and thinnest < cap else "."
        )
    else:
        w = found[0]
        where = ", ".join(f"{c:g}" for c in w["world"])
        verdict = "which won't print with a 0.4 mm nozzle" if w["min_mm"] < NOZZLE_MM else f"under the {min_wall:g} mm asked for"
        summary = (
            f"{obj['id']} is {w['min_mm']:g} mm at its thinnest, {verdict}: {len(every)} thin spot"
            f"{'s' if len(every) > 1 else ''}, {under:g} mm² under {min_wall:g} mm in all. The worst is at ({where}) in the world."
        )
    warnings = []
    if len(original.faces) > MAX_FACES:
        warnings.append(f"Measured on a {MAX_FACES:,}-triangle copy of {obj['id']}'s {len(original.faces):,}; walls under 0.1 mm can hide.")
    if unprintable > 0:
        warnings.append(f"{unprintable:g} mm² is under {NOZZLE_MM:g} mm: the slicer drops it or prints it as a single line.")
    if len(every) > SPOTS:
        warnings.append(f"{len(every)} thin spots; the map numbers the worst {SPOTS}.")

    return {
        "summary": summary,
        "outputs": outputs,
        "warnings": warnings,
        "data": {
            "min_mm": thinnest,
            "min_wall_mm": min_wall,
            "area_under_min_wall_mm2": under,
            "area_under_nozzle_mm2": unprintable,
            "spots": [{k: s[k] for k in ("min_mm", "area_mm2", "world", "at", "size_mm")} for s in found],
            "look": [look_at(obj["matrix"], s) for s in found[:3]],
            "faces_measured": int(len(mesh.faces)),
        },
    }


if __name__ == "__main__":
    cp.run(main)
