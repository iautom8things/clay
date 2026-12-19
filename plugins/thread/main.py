"""Thread: a printed thread cut into, or a threaded stud added onto, a mesh part
(docs/PLUGINS.md, kind transform). The thread itself comes from BOSL2 (metric)
or threadlib (named threads), rendered by OpenSCAD to an STL, then joined to
the mesh with one manifold3d boolean."""

import os
import re
import subprocess

import numpy as np
import trimesh
from manifold3d import Manifold, Mesh

import clay_plugin as cp

ISO_COARSE = {3: 0.5, 4: 0.7, 5: 0.8, 6: 1.0, 8: 1.25, 10: 1.5, 12: 1.75, 14: 2.0, 16: 2.0, 20: 2.5, 24: 3.0}
METRIC = re.compile(r"^M(\d+(?:\.\d+)?)(?:\s*[xX]\s*(\d+(?:\.\d+)?))?$")
# The names people use for a threadlib designator. US garden hose is GHT (3/4-11.5 NH),
# which doesn't mate with the G3/4 (BSPP) of a European tap.
GHT = ("GHT", "GHT 3/4-11.5 NH")
NAMES = {"ght": GHT, "3/4 ght": GHT, "3/4-11.5": GHT, "3/4-11.5 nh": GHT, "garden hose": GHT,
         "1/4-20": ("UNC-1/4", "UNC-1/4 (1/4-20)"), "3/8-16": ("UNC-3/8", "UNC-3/8 (3/8-16)")}
FLOOR = 1.5  # material left under a blind hole
MIN_WALL = 1.2  # around a thread, as the fastener check wants around any hole
OVERSHOOT = 2.0  # the cutter starts this far outside the surface


def parse_size(size: str) -> dict:
    """A thread spec: metric ("M8", "M8x1") through BOSL2, anything else a threadlib designator
    or a name in NAMES ("GHT", "1/4-20")."""
    size = size.strip()
    m = METRIC.match(size)
    if m:
        d = float(m.group(1))
        pitch = float(m.group(2)) if m.group(2) else ISO_COARSE.get(int(d)) if d.is_integer() else None
        if pitch is None:
            sizes = ", ".join(f"M{k}" for k in ISO_COARSE)
            raise cp.UserError(f"{size} has no ISO coarse pitch here ({sizes}): give it, as in M{d:g}x1.")
        return {"lib": "bosl2", "d": d, "pitch": pitch, "label": f"M{d:g} x {pitch:g}"}
    if not size:
        raise cp.UserError("size is empty: say M8, M8x1, G1/2, GHT or UNC-1/4.")
    designator, label = NAMES.get(" ".join(size.lower().split()), (size, size))
    return {"lib": "threadlib", "designator": designator, "label": label}


def unit(v) -> np.ndarray:
    v = np.asarray(v, dtype=float)
    n = np.linalg.norm(v)
    if n < 1e-9:
        raise cp.UserError("axis must not be [0, 0, 0].")
    return v / n


def frame(origin, axis, up) -> np.ndarray:
    """The thread's frame in the part's: +Z along `axis`, +Y as close to `up` as it can be."""
    z = unit(axis)
    y = np.asarray(up, dtype=float) - np.dot(up, z) * z
    if np.linalg.norm(y) < 1e-6:
        y = np.cross(z, [1.0, 0, 0]) if abs(z[0]) < 0.9 else np.cross(z, [0, 1.0, 0])
    y = y / np.linalg.norm(y)
    m = np.eye(4)
    m[:3, 0], m[:3, 1], m[:3, 2], m[:3, 3] = np.cross(y, z), y, z, origin
    return m


def surface_hits(mesh: trimesh.Trimesh, at, axis) -> list[float]:
    """Distances along `axis` from `at` where the line through it crosses the surface, sorted."""
    axis = unit(axis)
    reach = float(np.linalg.norm(mesh.extents)) + 10.0
    start = np.asarray(at, dtype=float) - axis * reach
    locs, _, _ = mesh.ray.intersects_location([start], [axis], multiple_hits=True)
    return sorted(float(np.dot(p - at, axis)) for p in locs)


def entry(mesh: trimesh.Trimesh, at, axis, kind: str):
    """Where the thread starts, and how deep the part is from there along `axis` (internal) or
    against it (external): the first surface the line meets going along the axis for a hole,
    and the last one for a stud, so it stands on the outside."""
    hits = surface_hits(mesh, at, axis)
    if not hits:
        raise cp.UserError("The thread's axis misses the part: give `at` on its surface.")
    axis = unit(axis)
    if kind == "internal":
        first = hits[0]
        depth = (hits[1] - first) if len(hits) > 1 else 0.0
        return np.asarray(at, float) + axis * first, depth
    last = hits[-1]
    depth = (last - hits[-2]) if len(hits) > 1 else 0.0
    return np.asarray(at, float) + axis * last, depth


def point(value, what: str, default):
    """A param given as [x, y, z], or the default for []."""
    if not value:
        return np.asarray(default, float)
    if len(value) != 3:
        raise cp.UserError(f"{what} must be [x, y, z], or [] for the default.")
    return np.asarray(value, float)


def scad(spec: dict, kind: str, length: float, slop: float, teardrop: bool, overlap: float) -> str:
    """OpenSCAD source of the cutter (internal) or the stud (external), in the thread's frame:
    +Z into the part for a hole, out of it for a stud, z = 0 on the surface."""
    if spec["lib"] == "bosl2":
        d, p = spec["d"], spec["pitch"]
        head = f"include <BOSL2/std.scad>\ninclude <BOSL2/threading.scad>\n$fa = 4; $fs = 0.4;\n"
        if kind == "internal":
            mask = d + 4 * slop
            lead = max(0.5, p / 2)
            return head + (
                f"// {spec['label']} internal thread, {length:g} mm, with a 45° lead-in at the surface.\n"
                f"translate([0, 0, -{OVERSHOOT}]) threaded_rod(d = {d}, l = {length + OVERSHOOT:.4f}, pitch = {p}, internal = true,\n"
                f"    bevel = false, teardrop = {str(teardrop).lower()}, anchor = BOTTOM, $slop = {slop});\n"
                f"translate([0, 0, -{OVERSHOOT}]) cylinder(h = {OVERSHOOT + lead:.4f}, d1 = {mask + 2 * (OVERSHOOT + lead):.4f}, d2 = {mask:.4f});\n"
            )
        return head + (
            f"// {spec['label']} stud, {length:g} mm out of the surface, rooted {overlap:g} mm into it.\n"
            f"translate([0, 0, -{overlap:.4f}]) threaded_rod(d = {d}, l = {length + overlap:.4f}, pitch = {p},\n"
            f"    bevel1 = false, bevel2 = true, anchor = BOTTOM);\n"
        )
    des = spec["designator"]
    head = "include <threadlib/threadlib.scad>\n"
    if kind == "internal":
        return head + (
            f'P = thread_specs("{des}-int")[0];\n'
            f"turns = ceil(({length:.4f} + {OVERSHOOT}) / P) + 1;\n"
            f"// {des} internal thread from threadlib's tap(), which carries the standard's allowances.\n"
            f"intersection() {{\n"
            f"  translate([0, 0, -{OVERSHOOT}]) tap(\"{des}\", turns = turns, fn = 72);\n"
            f"  translate([0, 0, -{OVERSHOOT + 1}]) cylinder(h = {length + OVERSHOOT + 1:.4f}, r = 1000);\n"
            f"}}\n"
        )
    return head + (
        f'P = thread_specs("{des}-ext")[0];\n'
        f"turns = ceil(({length:.4f} + {overlap:.4f}) / P);\n"
        f"// {des} stud from threadlib's bolt().\n"
        f"intersection() {{\n"
        f"  translate([0, 0, -{overlap:.4f}]) bolt(\"{des}\", turns = turns, fn = 72);\n"
        f"  translate([0, 0, -{overlap:.4f}]) cylinder(h = {length + overlap:.4f}, r = 1000);\n"
        f"}}\n"
    )


def render(source: str, req: dict, name: str) -> trimesh.Trimesh:
    work = req["work_dir"]
    src, stl = os.path.join(work, f"{name}.scad"), os.path.join(work, f"{name}.stl")
    with open(src, "w") as f:
        f.write(source)
    env = dict(os.environ, OPENSCADPATH=req["context"].get("openscadpath") or os.environ.get("OPENSCADPATH", ""))
    run = subprocess.run([req["context"]["openscad"], "--backend=manifold", "-o", stl, src],
                         env=env, capture_output=True, text=True)
    errors = [line for line in run.stderr.splitlines() if "ERROR" in line or "not found" in line]
    if run.returncode != 0 or not os.path.isfile(stl):
        found = re.search(r"Designator: '([^']*)' not found", run.stderr)
        if found:
            raise cp.UserError(f"threadlib has no thread called {found.group(1)}: try G1/2, GHT, M8x1 or UNC-1/4.")
        raise cp.UserError(f"OpenSCAD couldn't make the thread: {errors[-1] if errors else run.stderr.strip()[-300:]}")
    return trimesh.load(stl, force="mesh")


def solid(mesh: trimesh.Trimesh, what: str) -> Manifold:
    m = Mesh(vert_properties=np.asarray(mesh.vertices, np.float32), tri_verts=np.asarray(mesh.faces, np.uint32))
    m.merge()
    out = Manifold(m)
    if out.status().name != "NoError" or out.is_empty():
        raise cp.UserError(f"{what} isn't a closed solid, so a thread can't be cut into it: run the repair plugin first.")
    return out


def to_trimesh(s: Manifold) -> trimesh.Trimesh:
    m = s.to_mesh()
    return trimesh.Trimesh(np.array(m.vert_properties[:, :3]), np.array(m.tri_verts, dtype=np.int64), process=False)


def placed(mesh: trimesh.Trimesh, matrix: np.ndarray) -> trimesh.Trimesh:
    out = mesh.copy()
    out.apply_transform(matrix)
    return out


def ring(r: float, z0: float, z1: float, matrix: np.ndarray) -> Manifold:
    """A cylinder of radius r from z0 to z1 in the thread's frame, placed in the part's."""
    c = Manifold.cylinder(z1 - z0, r, r, 96).translate((0, 0, z0))
    return c.transform(matrix[:3, :].tolist())


def print_up(obj: dict) -> np.ndarray:
    """Up when the part prints, in its own frame: the inverse of print.rotate applied to +Z."""
    rot = (obj.get("print") or {}).get("rotate")
    if not rot:
        return np.array([0.0, 0, 1])
    r = trimesh.transformations.euler_matrix(*np.radians(rot), axes="sxyz")[:3, :3]
    return r.T @ np.array([0.0, 0, 1])


def main(req):
    obj, params = req["inputs"]["object"], req["params"]
    kind, spec = params["kind"], parse_size(params["size"])
    slop = float(req["context"]["fit"]["slop"])

    cp.progress("Loading", 0.05)
    mesh = trimesh.load(obj["stl"], force="mesh")
    part = solid(mesh, obj["id"])
    axis = unit(point(params["axis"], "axis", [0, 0, -1] if kind == "internal" else [0, 0, 1]))
    at = point(params["at"], "at", mesh.bounds.mean(axis=0))
    start, depth = entry(mesh, at, axis, kind)

    d_nominal = spec.get("d")
    length = float(params["length"])
    warnings = []
    if kind == "internal":
        room = depth if params["through"] else depth - FLOOR
        if room <= 0.5:
            raise cp.UserError(f"{obj['id']} is only {depth:.1f} mm deep there: no room for a thread.")
        if params["through"]:
            length = depth + 1.0
        elif length <= 0:
            length = min(room, 2 * d_nominal) if d_nominal else room
        elif length > room:
            warnings.append(f"Asked for {length:g} mm of thread, but {obj['id']} is {depth:.1f} mm deep there: cut {room:.1f} mm, leaving a {FLOOR:g} mm floor.")
            length = room
        overlap = 0.0
    else:
        length = length if length > 0 else 2 * (d_nominal or 10)
        overlap = max(0.5, min((d_nominal or 10) / 2, depth - 0.5)) if depth > 1.0 else 0.5

    up = print_up(obj)
    m = frame(start, axis, up)
    lying = abs(float(np.dot(axis, up))) < 0.5
    teardrop = kind == "internal" and lying and spec["lib"] == "bosl2"

    cp.progress(f"Making the {spec['label']} thread", 0.25)
    thread = render(scad(spec, kind, length, slop, teardrop, overlap), req, "thread")
    r_max = float(np.max(np.linalg.norm(thread.vertices[:, :2], axis=1)))
    tool = solid(placed(thread, m), "The thread OpenSCAD made")

    cp.progress("Joining it to the part", 0.6)
    out = part - tool if kind == "internal" else part + tool

    if kind == "internal":
        lead = max(0.5, (spec.get("pitch") or 1.0) / 2)
        end = min(length, depth - lead)  # a through hole's last bit lies outside on purpose
        shell = ring(r_max + MIN_WALL, lead, end, m) - part
        if shell.volume() > 0.5:
            outside = (ring(r_max, lead, end, m) - part).volume()
            if outside > 0.5:
                raise cp.UserError(f"The {spec['label']} thread breaks out of {obj['id']}'s side: move it or pick a smaller size.")
            warnings.append(f"The wall around the thread is under {MIN_WALL:g} mm in places: it may split when tightened.")
        engage = min(length, depth)  # a through thread runs 1 mm past the far side
        if d_nominal and engage < 1.5 * d_nominal - 0.05:
            warnings.append(f"Only {engage:.1f} mm of thread: {1.5 * d_nominal:g} mm (1.5 d) holds a screw well.")
    if lying and spec["lib"] == "threadlib":
        warnings.append("The thread lies down as printed and threadlib has no teardrop: its top may sag. Print it with the axis vertical if you can.")
    if lying and kind == "external":
        warnings.append("The stud lies down as printed: its thread prints rough and weak across the layers. Stand it up if you can.")

    cp.progress("Writing", 0.85)
    result = to_trimesh(out)
    name = f"{obj['id']}.stl"
    result.export(cp.out_path(req, name))

    where = ", ".join(f"{v:g}" for v in np.round(start, 1))
    if kind == "internal":
        what = f"Cut a{' through' if params['through'] else 'n'} {spec['label']} thread {min(length, depth):.1f} mm into {obj['id']} at [{where}]"
        how = f"$slop {slop:g}" if spec["lib"] == "bosl2" else "threadlib's tap() allowances"
        summary = f"{what}, with a lead-in at the surface ({how})."
    else:
        summary = f"Added a {spec['label']} threaded stud {length:.1f} mm long to {obj['id']} at [{where}]."

    world = np.asarray(obj["matrix"], float).reshape(4, 4)
    center = (world @ np.append(start + axis * length / 2, 1.0))[:3]
    return {
        "summary": summary,
        "outputs": [{"name": "mesh", "type": "mesh", "file": name}],
        "warnings": warnings,
        "data": {"thread": spec["label"], "kind": kind, "length_mm": round(length, 2), "entry": [round(float(v), 3) for v in start],
                 "axis": [round(float(v), 4) for v in axis], "slop": slop, "teardrop": teardrop, "thread_radius_mm": round(r_max, 3),
                 "triangles": int(len(result.faces))},
        "preview": section_preview(world[:3, :3] @ axis, center, r_max, length, obj["id"]),
    }


# For a section along each world axis: the side kept, and a camera that faces the cut.
CUTS = {"y": ("above", -90, 20), "x": ("below", 0, 20), "z": ("below", -60, 60)}


def section_preview(axis_world, center, r_max, length, oid) -> dict:
    """A cut through the thread's axis (the world axis least along it, y first) seen face on,
    whole and close up."""
    cut = min("yxz", key=lambda a: abs(axis_world["xyz".index(a)]) + 0.01 * "yxz".index(a))
    keep, azimuth, elevation = CUTS[cut]
    view = {"azimuth": azimuth, "elevation": elevation, "fit": [oid]}
    return {
        "section": {"axis": cut, "offset": round(float(center["xyz".index(cut)]), 3), "keep": keep},
        "views": [view | {"title": "Through the thread"},
                  view | {"title": "Close-up", "center": [round(float(v), 3) for v in center], "size": round(max(20.0, length + 2 * r_max), 1)}],
    }


if __name__ == "__main__":
    cp.run(main)
