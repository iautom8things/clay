"""Flatten bottom: trim a ragged mesh or scan base cleanly flat onto Z = 0."""

import numpy as np
import trimesh

import clay_plugin as cp


def detect_cut_height(mesh: trimesh.Trimesh) -> float:
    """Pick the smallest height above z_min where a solid flat section appears."""
    lo, hi = mesh.bounds
    height = float(hi[2] - lo[2])
    if height <= 1.0:
        return round(max(0.1, height * 0.1), 2)

    max_scan = min(10.0, height * 0.2)
    levels = np.linspace(lo[2] + 0.05, lo[2] + max_scan, 20)
    areas = []
    for z in levels:
        area = _section_area(mesh, float(z))
        areas.append(area)

    upper = [a for a in areas[len(areas) // 2 :] if a > 0]
    if not upper:
        return round(min(1.0, max(0.3, height * 0.02)), 2)

    ref_area = float(np.median(upper))
    threshold = ref_area * 0.5
    # Stop as soon as a flat section of at least half the lower-body cross-section is exposed.
    for z, area in zip(levels, areas):
        if area >= threshold:
            cut = float(z - lo[2])
            return round(max(0.2, cut), 2)

    return round(min(1.0, max(0.4, height * 0.03)), 2)


def _section_area(mesh: trimesh.Trimesh, z: float) -> float:
    try:
        sec = mesh.section(plane_origin=[0.0, 0.0, z], plane_normal=[0.0, 0.0, 1.0])
        if sec is None:
            return 0.0
        planar, _ = sec.to_2D()
        area = float(getattr(planar, "area", 0.0) or 0.0)
        if area > 0:
            return area
        ext = getattr(planar, "extents", None)
        if ext is not None and len(ext) >= 2:
            return float(ext[0] * ext[1]) * 0.5
        return 0.0
    except Exception:
        return 0.0


def flatten_bottom(mesh: trimesh.Trimesh, cut_mm: float = 0.0) -> tuple[trimesh.Trimesh, float]:
    """Slice away `cut_mm` from the bottom (or auto-detect when 0), cap flat, and seat on Z = 0."""
    lo, hi = mesh.bounds
    height = float(hi[2] - lo[2])
    if height <= 0.2:
        raise cp.UserError("This mesh is too thin to trim its bottom.")

    cut = float(cut_mm) if cut_mm and cut_mm > 0 else detect_cut_height(mesh)
    if cut >= height - 0.2:
        raise cp.UserError(
            f"Can't trim {cut:g} mm from a {height:.1f} mm tall mesh; choose a smaller cut height."
        )

    z_cut = float(lo[2]) + cut
    out = None

    if mesh.is_watertight:
        try:
            pad = max(10.0, float(np.max(hi - lo)) * 0.5)
            bx = float(hi[0] - lo[0]) + pad * 2
            by = float(hi[1] - lo[1]) + pad * 2
            bz = float(hi[2] - z_cut) + pad
            cx = float(lo[0] + hi[0]) / 2.0
            cy = float(lo[1] + hi[1]) / 2.0
            cz = z_cut + bz / 2.0
            keep_box = trimesh.creation.box(
                (bx, by, bz),
                trimesh.transformations.translation_matrix((cx, cy, cz)),
            )
            candidate = trimesh.boolean.intersection([mesh, keep_box], engine="manifold")
            if isinstance(candidate, trimesh.Trimesh) and len(candidate.faces) > 0:
                out = candidate
        except Exception:
            out = None

    if out is None:
        sliced = trimesh.intersections.slice_mesh_plane(
            mesh,
            plane_normal=[0.0, 0.0, 1.0],
            plane_origin=[0.0, 0.0, z_cut],
            cap=True,
        )
        if sliced is None or len(sliced.faces) == 0:
            raise cp.UserError("Trimming at that height left no geometry.")
        out = sliced

    out = out.copy()
    # Seat the newly flattened base flush on Z = 0.
    shift_z = -float(out.bounds[0][2])
    if abs(shift_z) > 1e-9:
        out.apply_translation([0.0, 0.0, shift_z])
    return out, round(cut, 2)


def main(req):
    obj = req["inputs"]["object"]
    cut_mm = float(req["params"].get("cut_mm") or 0.0)

    cp.progress("Loading mesh", 0.1)
    mesh = trimesh.load(obj["stl"], force="mesh", process=False)

    cp.progress("Trimming base flat", 0.55)
    out, applied_cut = flatten_bottom(mesh, cut_mm)

    cp.progress("Writing mesh", 0.85)
    out.export(cp.out_path(req, f"{obj['id']}.stl"))

    size = " x ".join(f"{s:g}" for s in np.round(out.extents, 1))
    return {
        "summary": (
            f"Flattened the bottom of {obj['id']} by {applied_cut:g} mm and seated it on Z = 0; "
            f"it is {size} mm."
        ),
        "outputs": [{"name": "mesh", "type": "mesh", "file": f"{obj['id']}.stl"}],
        "data": {
            "cut_mm": applied_cut,
            "triangles": int(len(out.faces)),
            "watertight": bool(out.is_watertight),
        },
    }


if __name__ == "__main__":
    cp.run(main)
