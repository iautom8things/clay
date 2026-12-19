"""How far one surface strays from another: sampled point-to-surface distances.

Exact (trimesh's closest point) on meshes up to EXACT_FACES triangles. Above that, each
sample checks only the triangles around its nearest vertices, which is exact on the dense,
even meshes (scans, decimations) that get that big, and seconds instead of minutes."""

import numpy as np
import trimesh
from scipy.spatial import cKDTree

EXACT_FACES = 200_000
NEAREST = 8


def to_surface(points: np.ndarray, mesh: trimesh.Trimesh) -> np.ndarray:
    """Unsigned distance from each point to mesh's surface."""
    if len(mesh.faces) <= EXACT_FACES:
        return trimesh.proximity.closest_point(mesh, points)[1]
    faces = np.asarray(mesh.faces)
    order = np.argsort(faces.ravel(), kind="stable")
    owner = order // 3
    counts = np.bincount(faces.ravel(), minlength=len(mesh.vertices))
    starts = np.concatenate([[0], np.cumsum(counts)[:-1]])
    _, near = cKDTree(mesh.vertices).query(points, k=NEAREST)
    pv = near.ravel()
    pi = np.repeat(np.arange(len(points)), NEAREST)
    n = counts[pv]
    pi = np.repeat(pi, n)
    offs = np.arange(n.sum()) - np.repeat(np.cumsum(n) - n, n)
    fi = owner[np.repeat(starts[pv], n) + offs]
    closest = trimesh.triangles.closest_point(mesh.triangles[fi], points[pi])
    d = np.linalg.norm(closest - points[pi], axis=1)
    out = np.full(len(points), np.inf)
    np.minimum.at(out, pi, d)
    return out


def between(a: trimesh.Trimesh, b: trimesh.Trimesh, samples: int = 20_000) -> dict:
    """Both ways: from a's surface to b's and b's to a's. mean over both, max of both, mm."""
    pa = a.sample(samples, seed=1) if a.area > 0 else np.zeros((0, 3))
    pb = b.sample(samples, seed=2) if b.area > 0 else np.zeros((0, 3))
    d = np.concatenate([to_surface(pa, b), to_surface(pb, a)])
    if len(d) == 0:
        return {"mean_mm": 0.0, "max_mm": 0.0, "p95_mm": 0.0}
    return {"mean_mm": round(float(d.mean()), 3), "p95_mm": round(float(np.percentile(d, 95)), 3), "max_mm": round(float(d.max()), 3)}
