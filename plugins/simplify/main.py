"""Simplify: fewer triangles, same shape (docs/PLUGINS.md, kind transform).

fast-simplification's quadric decimation, then the gate's own numbers (closed,
manifold) and how far the surface moved."""

import time

import fast_simplification
import numpy as np
import trimesh
from clay_py.plugin_check import _manifold, _odd_edges, _weld

import clay_plugin as cp
import deviation


def health(vertices: np.ndarray, faces: np.ndarray) -> dict:
    """The gate's verdict (docs/PLUGINS.md 4.3): closed after welding, and manifold."""
    tris = vertices[faces]
    v, f = _weld(tris.reshape(-1, 3))
    f = f[(f[:, 0] != f[:, 1]) & (f[:, 1] != f[:, 2]) & (f[:, 0] != f[:, 2])]
    return {"closed": _odd_edges(f, len(v)) == 0, "manifold": _manifold(tris)}


def target(n: int, target_triangles: int, ratio: float) -> int:
    return max(4, int(round(n * ratio))) if ratio > 0 else int(target_triangles)


def simplify(mesh: trimesh.Trimesh, keep: int) -> trimesh.Trimesh:
    v, f = fast_simplification.simplify(
        np.asarray(mesh.vertices, np.float64), np.asarray(mesh.faces, np.int64), target_reduction=1 - keep / len(mesh.faces)
    )
    return trimesh.Trimesh(vertices=v, faces=f, process=True)


def main(req):
    obj, p = req["inputs"]["object"], req["params"]
    cp.progress("Loading", 0.05)
    mesh = trimesh.load(obj["stl"], force="mesh", process=True)
    n = len(mesh.faces)
    keep = target(n, p["target_triangles"], p["ratio"])
    if keep >= n:
        raise cp.UserError(
            f"{obj['id']} has {n:,} triangles, already no more than {keep:,}: nothing to simplify. "
            "Give a lower target_triangles or a ratio."
        )
    before = health(mesh.vertices, mesh.faces)

    cp.progress("Simplifying", 0.2)
    started = time.monotonic()
    out = simplify(mesh, keep)
    seconds = time.monotonic() - started
    after = health(out.vertices, out.faces)

    cp.progress("Measuring the change", 0.6)
    dev = deviation.between(out, mesh)
    out.export(cp.out_path(req, f"{obj['id']}.stl"))

    warnings = []
    if before["closed"] and not after["closed"]:
        warnings.append(f"{obj['id']} was closed and isn't any more; run repair on it.")
    elif before["manifold"] and not after["manifold"]:
        warnings.append(f"{obj['id']} was manifold and isn't any more; run repair on it.")
    elif not before["closed"]:
        warnings.append(f"{obj['id']} wasn't closed before either; repair closes it.")
    if dev["max_mm"] > 0.5:
        warnings.append(f"Some detail moved up to {dev['max_mm']:g} mm; keep more triangles if that matters.")

    state = "closed and manifold" if after["closed"] and after["manifold"] else ("closed" if after["closed"] else "open")
    return {
        "summary": (
            f"Simplified {obj['id']} from {n:,} to {len(out.faces):,} triangles in {seconds:.1f} s; it is {state}, "
            f"and the surface moved {dev['mean_mm']:g} mm on average, {dev['max_mm']:g} mm at most."
        ),
        "outputs": [{"name": "mesh", "type": "mesh", "file": f"{obj['id']}.stl"}],
        "warnings": warnings,
        "data": {
            "triangles_before": n,
            "triangles_after": int(len(out.faces)),
            "seconds": round(seconds, 2),
            "deviation": dev,
            "before": before,
            "after": after,
        },
    }


if __name__ == "__main__":
    cp.run(main)
