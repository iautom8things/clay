"""Any mesh in, a clean millimeter Z-up mesh sitting on z=0 out."""

from pathlib import Path

import numpy as np
import trimesh

from clay_py import mesh_input
from clay_py.events import UserError, log, progress

Y_UP_FORMATS = {".glb", ".gltf", ".obj"}  # photogrammetry and image-to-3D output
MAX_FACES = 200_000  # phones render this smoothly; analysis and compare stay fast
LOADABLE = {".obj", ".ply", ".stl", ".glb", ".gltf", ".off", ".3mf"}
AXES = {"x": 0, "y": 1, "z": 2}

# Y-up to Z-up: rotate +90 degrees about X, so the model's front (+Z) faces -Y,
# which is what OpenSCAD's front view looks at.
Y_TO_Z = trimesh.transformations.rotation_matrix(np.pi / 2, [1, 0, 0])


def load_mesh(path: str) -> trimesh.Trimesh:
    from clay_py.upload_validation import validate
    validate(path)
    ext = Path(path).suffix.lower()
    if ext in {".usdz", ".usd", ".usda", ".usdc"}:
        raise UserError(f"{ext} is not supported here; convert it first with `clay-capture convert --input {path} --output mesh.obj`")
    if ext not in LOADABLE:
        raise UserError(f"unsupported mesh format {ext}; expected one of {sorted(LOADABLE)}")
    if not Path(path).is_file():
        raise UserError(f"mesh not found: {path}")
    loaded = mesh_input.load(path)
    mesh = loaded.to_mesh() if isinstance(loaded, trimesh.Scene) else loaded
    if not isinstance(mesh, trimesh.Trimesh) or len(mesh.faces) == 0:
        raise UserError(f"{path} contains no triangles")
    return mesh


def choose_scale(extents, scale=None, known_length=None, axis="longest") -> float:
    """Factor that converts raw units to mm. Extents are after the up-axis fix."""
    if scale is not None:
        return scale
    if known_length is not None:
        measured = max(extents) if axis == "longest" else extents[AXES[axis]]
        if measured <= 0:
            raise UserError(f"mesh has zero extent along {axis}")
        return known_length / measured
    # Photogrammetry and image-to-3D output comes in meters (or unit cubes).
    return 1000.0 if max(extents) < 5 else 1.0


def drop_debris(mesh: trimesh.Trimesh, keep_ratio: float = 0.01) -> int:
    """Remove disconnected pieces with less than keep_ratio of the largest piece's surface area."""
    labels = trimesh.graph.connected_component_labels(mesh.face_adjacency, node_count=len(mesh.faces))
    sizes = np.bincount(labels, weights=mesh.area_faces)
    keep = sizes >= keep_ratio * sizes.max()
    if keep.all():
        return 0
    mesh.update_faces(keep[labels])
    mesh.remove_unreferenced_vertices()
    return int((~keep).sum())


def normalize(src, out_stl, out_glb, scale=None, known_length=None, axis="longest", up=None, clean=True) -> dict:
    progress("loading")
    mesh = load_mesh(src)
    log(f"loaded {len(mesh.faces)} triangles")

    up = up or ("y" if Path(src).suffix.lower() in Y_UP_FORMATS else "z")
    if up == "y":
        mesh.apply_transform(Y_TO_Z)

    factor = choose_scale(mesh.extents, scale, known_length, axis)
    mesh.apply_scale(factor)

    removed = 0
    if clean:
        progress("cleaning", 0.4)
        removed = drop_debris(mesh)
        trimesh.repair.fix_normals(mesh)
        log(f"removed {removed} small disconnected pieces")

    if len(mesh.faces) > MAX_FACES:
        progress("decimating", 0.6)
        mesh = mesh.simplify_quadric_decimation(face_count=MAX_FACES)
        log(f"decimated to {len(mesh.faces)} triangles")

    lo, hi = mesh.bounds
    mesh.apply_translation([-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]])

    progress("writing", 0.8)
    for path in (out_stl, out_glb):
        Path(path).expanduser().parent.mkdir(parents=True, exist_ok=True)
    mesh.export(out_stl)
    # Same frame as the STL (mm, Z-up) so the viewer can overlay them.
    mesh.export(out_glb)

    return {
        "stl": str(Path(out_stl).resolve()),
        "glb": str(Path(out_glb).resolve()),
        "bbox_mm": [round(float(v), 2) for v in mesh.extents],
        "triangles": len(mesh.faces),
        "scale_applied": factor,
        "up": up,
        "watertight": bool(mesh.is_watertight),
        "pieces_removed": removed,
    }
