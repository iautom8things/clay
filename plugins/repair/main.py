"""Repair: closes and cleans a broken mesh or scan (docs/PLUGINS.md, kind transform).

A ladder, cheapest first, that stops as soon as the mesh is closed and manifold:

1. weld, drop degenerate and duplicate faces, fix the winding, fill small holes (trimesh)
2. check with manifold3d; closed pieces that cut through each other are merged into one
   solid (manifold3d's union)
3. PyMeshLab: duplicates, non-manifold edges and vertices, holes up to max_hole,
   self-intersecting faces out, holes closed again
4. alpha wrap at `detail`: always closed, but a new surface

GPL-3.0-or-later because it imports PyMeshLab; it runs in its own environment."""

import math
import time

import numpy as np
import pymeshlab as pml
import trimesh
from manifold3d import Manifold, Mesh, OpType
from scipy.spatial.distance import pdist

import clay_plugin as cp
import deviation
import mesh_check

MAX_WRAP_FACES = 600_000  # about 40 s of wrapping, and plenty to print from
FLOATER_SHARE = 0.01  # a piece with under 1 % of the largest piece's area is a floater


def check(mesh: trimesh.Trimesh) -> dict:
    """The gate's verdict, plus the faces that cut through others (slicers misread those)."""
    v = mesh_check.verdict(mesh.vertices, mesh.faces)
    ms = pml.MeshSet()
    ms.add_mesh(pml.Mesh(np.asarray(mesh.vertices, float), np.asarray(mesh.faces, np.int32)))
    ms.compute_selection_by_self_intersections_per_face()
    return {**v, "self_intersections": int(ms.current_mesh().selected_face_number())}


def ok(v: dict) -> bool:
    return v["closed"] and v["manifold"] and v["self_intersections"] == 0


def basic(mesh: trimesh.Trimesh) -> trimesh.Trimesh:
    """Step 1: what trimesh fixes cheaply."""
    m = trimesh.Trimesh(mesh.vertices, mesh.faces, process=True)  # welds identical vertices
    m.update_faces(m.nondegenerate_faces())
    m.update_faces(m.unique_faces())
    m.remove_unreferenced_vertices()
    trimesh.repair.fix_winding(m)
    trimesh.repair.fix_inversion(m, multibody=True)
    trimesh.repair.fill_holes(m)
    return m


def pieces(mesh: trimesh.Trimesh, keep: str):
    """The mesh, with floaters dropped when keep is "largest", and the floaters' areas."""
    parts = mesh.split(only_watertight=False)
    if len(parts) < 2:
        return mesh, []
    parts = sorted(parts, key=lambda p: -p.area)
    floaters = [p.area for p in parts[1:] if p.area < FLOATER_SHARE * parts[0].area]
    if keep == "largest":
        return parts[0], [p.area for p in parts[1:]]
    return mesh, floaters


def hole_edges(mesh: trimesh.Trimesh, max_hole: float) -> tuple[int, int, int]:
    """PyMeshLab sizes holes by edge count; ours is mm across. Returns the edge count that
    closes every hole up to max_hole across, and how many holes are small and big."""
    boundary = trimesh.grouping.group_rows(mesh.edges_sorted, require_count=1)
    if len(boundary) == 0:
        return 0, 0, 0
    edges = mesh.edges_sorted[boundary]
    graph = trimesh.graph.nx.from_edgelist(edges.tolist())
    small, big, limit = 0, 0, 0
    for loop in trimesh.graph.nx.connected_components(graph):
        pts = mesh.vertices[list(loop)][:: max(1, len(loop) // 1000)]
        across = float(pdist(pts).max()) if len(pts) > 1 else 0.0
        if across <= max_hole:
            small += 1
            limit = max(limit, len(loop) + 1)
        else:
            big += 1
    return limit, small, big


def union(mesh: trimesh.Trimesh) -> trimesh.Trimesh | None:
    """Closed pieces that cut through each other (shells exported together, a model glued
    from parts) merged into one solid by manifold3d, or None when a piece isn't closed or
    the merge isn't clean."""
    parts = mesh.split(only_watertight=False)
    if len(parts) < 2 or not all(p.is_watertight for p in parts):
        return None
    solids = []
    for p in parts:
        solid = Manifold(Mesh(vert_properties=np.asarray(p.vertices, np.float32),
                              tri_verts=np.asarray(p.faces, np.uint32)))
        if solid.status().name != "NoError":
            return None
        solids.append(solid)
    out = Manifold.batch_boolean(solids, OpType.Add).to_mesh()
    merged = trimesh.Trimesh(np.asarray(out.vert_properties)[:, :3], np.asarray(out.tri_verts), process=True)
    return merged if ok(check(merged)) else None


def meshlab(mesh: trimesh.Trimesh, max_edges: int) -> trimesh.Trimesh:
    """Step 3: PyMeshLab's cleanup and hole closing."""
    ms = pml.MeshSet()
    ms.add_mesh(pml.Mesh(mesh.vertices, mesh.faces))
    ms.meshing_remove_duplicate_vertices()
    ms.meshing_remove_duplicate_faces()
    ms.meshing_remove_null_faces()
    ms.meshing_repair_non_manifold_edges()
    ms.meshing_repair_non_manifold_vertices()
    if max_edges:
        ms.meshing_close_holes(maxholesize=max_edges)
    ms.compute_selection_by_self_intersections_per_face()
    if ms.current_mesh().selected_face_number():
        ms.meshing_remove_selected_faces()
        ms.meshing_repair_non_manifold_edges()
        ms.meshing_repair_non_manifold_vertices()
    if max_edges:
        # Again, now that self-intersecting faces left holes of their own; a patch may
        # touch the surface this time, which manifold3d checks afterwards.
        ms.meshing_close_holes(maxholesize=max_edges + 64, selfintersection=False)
    ms.meshing_re_orient_faces_coherently()
    out = ms.current_mesh()
    m = trimesh.Trimesh(out.vertex_matrix(), out.face_matrix(), process=True)
    trimesh.repair.fix_inversion(m, multibody=True)
    return m


def fill_all(mesh: trimesh.Trimesh) -> trimesh.Trimesh:
    """Every hole closed, however big: what makes an open scan a solid before a wrap,
    which would otherwise wrap both sides of the sheet into a thin skin."""
    limit = int(len(trimesh.grouping.group_rows(mesh.edges_sorted, require_count=1))) + 1
    ms = pml.MeshSet()
    ms.add_mesh(pml.Mesh(mesh.vertices, mesh.faces))
    ms.meshing_close_holes(maxholesize=limit, selfintersection=False)
    out = ms.current_mesh()
    m = trimesh.Trimesh(out.vertex_matrix(), out.face_matrix(), process=True)
    trimesh.repair.fix_inversion(m, multibody=True)
    return m


def wrap_detail(mesh: trimesh.Trimesh, detail: float) -> float:
    """detail, raised when the wrap would pass MAX_WRAP_FACES. A coarse wrap first tells how
    many faces this surface makes (an open sheet wraps on both sides); faces grow as 1 / detail²."""
    coarse = max(4 * detail, float(np.linalg.norm(mesh.extents)) / 100)
    at_coarse = len(wrap(mesh, coarse).faces)
    if at_coarse * (coarse / detail) ** 2 <= MAX_WRAP_FACES:
        return detail
    return round(float(coarse * np.sqrt(at_coarse / MAX_WRAP_FACES)), 2)


def wrap(mesh: trimesh.Trimesh, detail: float) -> trimesh.Trimesh:
    """Step 4: CGAL's alpha wrap through PyMeshLab, always closed and manifold."""
    ms = pml.MeshSet()
    ms.add_mesh(pml.Mesh(mesh.vertices, mesh.faces))
    ms.generate_alpha_wrap(alpha=pml.PureValue(detail), offset=pml.PureValue(detail / 10))
    out = ms.current_mesh()
    return trimesh.Trimesh(out.vertex_matrix(), out.face_matrix(), process=True)


def repair(mesh: trimesh.Trimesh, mode: str, max_hole: float, detail: float, keep: str, progress=lambda *_: None):
    """The ladder. Returns the mesh, the steps it took, and notes for warnings."""
    notes, steps = [], []
    progress("Cleaning up", 0.1)
    m = basic(mesh)
    m, floaters = pieces(m, keep)
    steps.append("cleanup")
    if floaters and keep == "largest":
        notes.append(f"Dropped {len(floaters)} loose piece{'s' if len(floaters) > 1 else ''} ({sum(floaters):.0f} mm²).")
    elif floaters:
        notes.append(
            f"{len(floaters)} small loose piece{'s' if len(floaters) > 1 else ''} ({sum(floaters):.0f} mm² in all) "
            "stayed; keep \"largest\" drops them."
        )

    if mode != "wrap" and not ok(check(m)):
        merged = union(m)
        if merged is not None:
            m = merged
            steps.append("union")
            notes.append("Its closed pieces overlapped; they are merged into one solid.")

    if mode != "wrap" and not ok(check(m)):
        progress("Closing holes", 0.3)
        limit, small, big = hole_edges(m, max_hole)
        m = meshlab(m, limit)
        steps.append("meshlab")
        if big and mode == "fill":
            notes.append(f"{big} hole{'s' if big > 1 else ''} wider than max_hole ({max_hole:g} mm) stayed open.")

    if mode == "wrap" or (mode == "auto" and not ok(check(m))):
        _, _, big = hole_edges(m, 0)
        if big:
            progress("Closing big openings", 0.4)
            m = fill_all(m)
            notes.append(f"Closed {big} opening{'s' if big > 1 else ''} wider than max_hole ({max_hole:g} mm) with a patch, so it is solid.")
            steps.append("fill_all")

    if mode == "wrap" or (mode == "auto" and not ok(check(m))):
        progress("Wrapping", 0.5)
        used = wrap_detail(m, detail)
        w = wrap(m, used)
        if skin(w, used):
            # The wrap got inside through a gap and went round both sides; a coarser one may not.
            used = round(used * 2, 2)
            progress(f"Wrapping at {used:g} mm", 0.65)
            w = wrap(m, used)
        if skin(w, used) and check(m)["closed"]:
            notes.append(
                "A wrap went inside this open scan and made a thin skin, so it keeps the patched surface instead; "
                "Bambu Studio's own repair copes with the faces that still cross."
            )
            return m, steps, notes
        m = w
        steps.append("wrap")
        if used != detail:
            notes.append(f"Wrapped at {used:g} mm instead of {detail:g} mm: finer would pass {MAX_WRAP_FACES:,} triangles or make a skin.")
        notes.append(f"The surface is new: an alpha wrap {used:g} mm fine, which rounds edges and fills slots narrower than that.")
    return m, steps, notes


def skin(mesh: trimesh.Trimesh, detail: float) -> bool:
    """A closed mesh whose average thickness (2 V / A) is under 3 wrap sizes: the wrap went
    round both sides of a sheet instead of round a solid."""
    return thin(mesh, max(1.0, 3 * detail))


def thin(mesh: trimesh.Trimesh, limit: float) -> bool:
    """Average thickness (2 V / A) under `limit` and small beside the part's size, so a
    small solid (a 3 mm ball is 1 mm thick on average) isn't taken for a skin."""
    if mesh.area <= 0:
        return False
    t = 2 * abs(mesh.volume) / mesh.area
    return t < limit and t < 0.15 * float(max(mesh.extents))


def main(req):
    obj, p = req["inputs"]["object"], req["params"]
    cp.progress("Loading", 0.05)
    mesh = trimesh.load(obj["stl"], force="mesh", process=True)
    before = check(mesh)
    if ok(before) and p["mode"] != "wrap":
        # Nothing to do is a result, not an error: no output leaves the object as it is.
        return {"summary": f"{obj['id']} is already closed and manifold: nothing to repair.", "outputs": []}

    started = time.monotonic()
    out, steps, notes = repair(mesh, p["mode"], p["max_hole"], p["detail"], p["keep"], cp.progress)
    seconds = time.monotonic() - started
    path = cp.out_path(req, f"{obj['id']}.stl")
    out.export(path)
    # Judged as written: the STL's float32 corners are what the host and the slicer get.
    out = trimesh.load(path, force="mesh", process=True)
    after = check(out)

    if not after["closed"] and obj["role"] == "part":
        raise cp.UserError(
            f"{obj['id']} still has {after['open_edges']} open edges after {' and '.join(steps)}: "
            "run it again with mode \"auto\" or \"wrap\", or a bigger max_hole."
        )

    cp.progress("Measuring the change", 0.85)
    # Dropped loose pieces didn't move: measure against what was kept.
    kept = pieces(mesh, p["keep"])[0]
    dev = deviation.kept_and_added(kept, out)
    patched = deviation.patches(kept, out)

    warnings = list(notes)
    if not after["closed"]:
        warnings.append(f"{obj['id']} is still open ({after['open_edges']} edges); fine for a reference, not for printing.")
    state = "closed and manifold" if after["closed"] and after["manifold"] else ("closed" if after["closed"] else "still open")
    if after["self_intersections"]:
        warnings.append(f"{after['self_intersections']} faces still cut through others; slicers usually cope, printability shows where.")
    if dev["new_area_mm2"] > 0.2 * out.area:
        warnings.append(
            f"{dev['new_area_mm2'] / out.area:.0%} of the surface is new: the scan saw one side, and a patch closes the rest. "
            "Look at the back in the picture."
        )
    if after["closed"] and out.volume > 0 and thin(out, 2 * p["detail"]):
        warnings.append(
            f"{obj['id']} came out as a thin skin ({2 * out.volume / out.area:.2f} mm on average): the scan is an open sheet. "
            "Thicken it in a .scad (minkowski or offset of clay_object) or print it as a surface."
        )
    result = {
        "summary": summary(obj, steps, before, after, state, len(out.faces), dev, patched),
        "outputs": [{"name": "mesh", "type": "mesh", "file": f"{obj['id']}.stl"}],
        "warnings": warnings,
        "data": {
            "steps": steps,
            "before": before,
            "after": after,
            "holes_before": holes(mesh),
            "triangles_before": int(len(mesh.faces)),
            "triangles_after": int(len(out.faces)),
            "deviation": dev,
            "patches": patched[:10],
            "seconds": round(seconds, 2),
        },
    }
    look = preview(obj, patched)
    if look:
        result["preview"] = look
    return result


def holes(mesh: trimesh.Trimesh) -> int:
    """How many openings the welded input has: its loops of open edges."""
    boundary = trimesh.grouping.group_rows(mesh.edges_sorted, require_count=1)
    if len(boundary) == 0:
        return 0
    graph = trimesh.graph.nx.from_edgelist(mesh.edges_sorted[boundary].tolist())
    return trimesh.graph.nx.number_connected_components(graph)


def summary(obj, steps, before, after, state, triangles, dev, patched) -> str:
    """What was wrong, what was done and where, in the order the user cares about."""
    name = obj.get("name") or obj["id"]
    if steps[-1] == "wrap":
        done = "wrapped it in a new surface"
    elif steps[-1] == "union":
        done = "merged its overlapping pieces into one solid"
    elif patched:
        biggest = patched[0]
        where = ", ".join(f"{v:g}" for v in world(obj, biggest["center"]))
        n = len(patched)
        done = (f"closed {n} hole{'s' if n > 1 else ''} with patches"
                f" (the largest {biggest['across_mm']:g} mm across, at [{where}])")
    else:
        done = "cleaned up its faces"
    open_edges = f"{before['open_edges']:,} open edges" if before["open_edges"] else "faces that crossed or pointed the wrong way"
    if steps[-1] == "union":
        moved = "The faces inside the overlap are gone; the outside stayed put."
    elif dev["max_mm"] < 0.05:
        moved = f"The rest of its surface stayed put ({dev['max_mm']:g} mm at most)."
    else:
        moved = f"Its surface moved {dev['mean_mm']:g} mm on average, {dev['max_mm']:g} mm at most."
    return f"Repaired {name}: it had {open_edges}; I {done}. It is now {state}, {triangles:,} triangles. {moved}"


def world(obj, point) -> list[float]:
    m = np.asarray(obj.get("matrix") or np.eye(4).ravel(), float).reshape(4, 4)
    return [round(float(v), 1) for v in (m @ np.append(point, 1))[:3]]


def preview(obj, patched):
    """The whole part, and a close-up of the largest patch so the agent can see the fix."""
    if not patched:
        return None
    biggest = patched[0]
    m = np.asarray(obj.get("matrix") or np.eye(4).ravel(), float).reshape(4, 4)
    n = m[:3, :3] @ np.asarray(biggest["normal"], float)
    n /= np.linalg.norm(n) or 1
    # From outside the patch, a little to its side, so a flat patch still shows its edge.
    az = math.degrees(math.atan2(n[1], n[0])) + 20 if abs(n[2]) < 0.95 else -60
    el = max(-75, min(75, math.degrees(math.asin(max(-1.0, min(1.0, float(n[2]))))) + (15 if n[2] < 0.95 else -15)))
    return {"views": [
        {"title": "Iso", "azimuth": -60, "elevation": 30, "fit": [obj["id"]]},
        {"title": "Largest patch", "azimuth": round(az, 1), "elevation": round(el, 1),
         "center": world(obj, biggest["center"]), "size": round(min(80, max(15, 2.5 * biggest["across_mm"])), 1)},
    ]}


if __name__ == "__main__":
    cp.run(main)
