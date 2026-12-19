"""How far one surface strays from another: sampled point-to-surface distances.

Exact (trimesh's closest point) on meshes up to EXACT_FACES triangles. Above that, each
sample checks only the triangles around its nearest vertices, which is exact on the dense,
even meshes (scans, decimations) that get that big, and seconds instead of minutes."""

import numpy as np
import trimesh
from scipy.spatial import cKDTree
from scipy.spatial.distance import pdist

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


def kept_and_added(before: trimesh.Trimesh, after: trimesh.Trimesh, samples: int = 20_000, new_mm: float = 0.2) -> dict:
    """For a repair: how far the original surface moved (before's samples to after), and how
    much of after is new surface (farther than new_mm from before: hole patches, a wrap's fill)."""
    pb = before.sample(samples, seed=1)
    pa = after.sample(samples, seed=2)
    moved = to_surface(pb, after)
    new = to_surface(pa, before) > new_mm
    return {
        "mean_mm": round(float(moved.mean()), 3),
        "p95_mm": round(float(np.percentile(moved, 95)), 3),
        "max_mm": round(float(moved.max()), 3),
        "new_area_mm2": round(float(after.area * new.mean()), 1),
    }


def patches(before: trimesh.Trimesh, after: trimesh.Trimesh, new_mm: float = 0.2) -> list[dict]:
    """The new surface of a repair as connected patches, largest first: each one's area,
    the middle of its box, how far it spans and which way it faces, in after's frame."""
    if len(after.faces) == 0 or len(before.faces) == 0:
        return []
    new = to_surface(after.triangles_center, before) > new_mm
    if not new.any():
        return []
    adj = after.face_adjacency
    linked = adj[new[adj[:, 0]] & new[adj[:, 1]]]
    labels = trimesh.graph.connected_component_labels(linked, node_count=len(after.faces))
    found = []
    for label in np.unique(labels[new]):
        faces = np.flatnonzero(new & (labels == label))
        corners = after.triangles[faces].reshape(-1, 3)
        lo, hi = corners.min(0), corners.max(0)
        normal = (after.face_normals[faces] * after.area_faces[faces, None]).sum(0)
        normal /= np.linalg.norm(normal) or 1
        found.append({
            "area_mm2": round(float(after.area_faces[faces].sum()), 1),
            "center": [round(float(v), 1) for v in (lo + hi) / 2],
            "across_mm": round(float(pdist(corners[:: max(1, len(corners) // 1000)]).max()) if len(corners) > 1 else 0.0, 1),
            "normal": [round(float(v), 3) for v in normal],
        })
    return sorted(found, key=lambda p: -p["area_mm2"])
