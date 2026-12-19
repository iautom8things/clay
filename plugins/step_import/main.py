"""step_import: a STEP file from CAD as a mesh object (docs/PLUGINS.md, kind generate).

OpenCascade (through build123d) reads the file in millimetres, whatever unit it was saved
in, and tessellates its solids to within `tolerance` of the true surface. The mesh is
turned so the file's chosen axis points up, centred on x = y = 0 and set on z = 0.
"""

import math
import re
import struct
from pathlib import Path

import clay_plugin as cp

UP = {"z": None, "y": ("X", 90), "x": ("Y", -90), "-z": ("X", 180), "-y": ("X", -90), "-x": ("Y", 90)}


def load(path):
    from build123d import import_step

    with open(path, "rb") as f:
        if not f.read(64).lstrip().startswith(b"ISO-10303-21"):
            raise cp.UserError(f"{Path(path).name} isn't a STEP file: it doesn't start as one (ISO-10303-21).")
    try:
        return import_step(str(path))
    except Exception as e:  # noqa: BLE001 - OpenCascade raises plain exceptions for unreadable files
        raise cp.UserError(f"{Path(path).name} isn't a STEP file OpenCascade can read: {e}") from None


def placed(shape, up):
    """Turned so `up` points up, centred on x = y = 0 and set on z = 0."""
    from build123d import Axis, Pos

    if UP[up]:
        axis, deg = UP[up]
        shape = shape.rotate(getattr(Axis, axis), deg)
    bb = shape.bounding_box()
    return Pos(-(bb.min.X + bb.max.X) / 2, -(bb.min.Y + bb.max.Y) / 2, -bb.min.Z) * shape


def triangles(stl) -> int:
    with open(stl, "rb") as f:
        head = f.read(84)
    return struct.unpack_from("<I", head, 80)[0]


def tessellate(shape, out, tolerance, angular_deg, cap):
    """Writes a binary STL; coarsens the tolerance (doubling it) until it fits the triangle cap.
    Returns the triangle count and the tolerance used."""
    from build123d import export_stl
    from OCP.BRepTools import BRepTools

    for _ in range(6):
        # OpenCascade keeps a shape's mesh and reuses it when asked for a coarser one: drop it first.
        BRepTools.Clean_s(shape.wrapped)
        export_stl(shape, out, tolerance=tolerance, angular_tolerance=math.radians(angular_deg))
        n = triangles(out)
        if n <= cap:
            return n, tolerance
        tolerance, angular_deg = tolerance * 2, min(angular_deg * 2, 15)
    raise cp.UserError(f"The STEP file needs more than {cap:,} triangles even at a {tolerance:g} mm tolerance: simplify it in CAD or import part of it.")


def wish(name) -> str:
    return re.sub(r"[^a-z0-9_]+", "_", name.lower()).strip("_") or "step"


def main(req):
    p = req["params"]
    src = Path(req["inputs"]["file"]["path"])
    cp.progress("Reading the STEP file", 0.1)
    shape = load(src)
    solids = shape.solids()
    faces = shape.faces()
    if not faces:
        raise cp.UserError(f"{src.name} has no surfaces to mesh: it may hold only sketches or points.")
    if not solids and p["role"] == "part":
        raise cp.UserError(f"{src.name} has surfaces but no closed solids, so it can't print as a part: import it with role reference to model around it, or export solids from your CAD.")
    cp.progress("Placing it on the bed", 0.3)
    shape = placed(shape, p["up"])
    cp.progress("Meshing", 0.5)
    name = re.sub(r"^\d{6}_", "", src.stem)  # the stamp Clay puts on uploads
    oid = wish(name)
    out = cp.out_path(req, f"{oid}.stl")
    cap = req.get("limits", {}).get("max_triangles", 1_000_000)
    n, tol = tessellate(shape, out, p["tolerance"], p["angular_tolerance"], cap)
    bb = shape.bounding_box()
    size = [bb.max.X - bb.min.X, bb.max.Y - bb.min.Y, bb.max.Z - bb.min.Z]
    warnings = []
    if tol != p["tolerance"]:
        warnings.append(f"Meshed at {tol:g} mm instead of {p['tolerance']:g} mm to stay under {cap:,} triangles.")
    if len(solids) > 1:
        warnings.append(f"{src.name} holds {len(solids)} solids; they came in as one object. To print them apart, export each from your CAD.")
    if max(size) > 1000 or max(size) < 1:
        warnings.append(f"It is {max(size):g} mm across: check the units the file was saved in.")
    dims = " x ".join(f"{v:.1f}" for v in size)
    what = f"{len(solids)} solid{'' if len(solids) == 1 else 's'}" if solids else f"{len(faces)} open surfaces"
    volume = sum(s.volume for s in solids) / 1000 if solids else None
    return {
        "summary": f"Imported {src.name}: {dims} mm, {what}, {n:,} triangles (within {tol:g} mm of the CAD surface)."
        + (f" {volume:.2f} cm³." if volume else ""),
        "outputs": [{"name": "mesh", "type": "mesh", "file": f"{oid}.stl", "id": oid, "label": name.replace("_", " "), "role": p["role"]}],
        "warnings": warnings,
        "data": {"size_mm": [round(v, 3) for v in size], "solids": len(solids), "faces": len(faces), "triangles": n, "tolerance_mm": tol, "volume_cm3": volume and round(volume, 3)},
    }


if __name__ == "__main__":
    cp.run(main)
