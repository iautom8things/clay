"""clay-py plugin-check: the numbers Clay's plugin gate checks (docs/PLUGINS.md 4.3).

Per mesh: triangles, the box, `closed` (after welding vertices within 1e-5 mm,
every edge is shared by an even number of faces, so a pinch edge where two
sheets meet still counts as closed, as in printability), `open_edges`,
`manifold` (manifold3d accepts it once its own merge has joined what it can),
the volume and the number of separate bodies. Clay decides what passes.
"""

from __future__ import annotations

import numpy as np
import trimesh
from manifold3d import Manifold, Mesh
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree

from clay_py import mesh_input
from clay_py.events import log

WELD_MM = 1e-5


def plugin_check(paths: list[str]) -> dict:
    return {"meshes": [measure(p) for p in paths]}


def measure(path: str) -> dict:
    try:
        mesh = mesh_input.load(path, force="mesh", process=False)
        tris = np.asarray(mesh.triangles, dtype=np.float64)
    except Exception as e:  # an unreadable file is a result, not a crash
        return {"path": path, "triangles": 0, "error": f"can't read it: {e}"}

    if len(tris) == 0:
        return {"path": path, "triangles": 0, "error": "it has no triangles"}

    points = tris.reshape(-1, 3)
    finite = bool(np.isfinite(points).all())
    lo, hi = points.min(axis=0), points.max(axis=0)
    out = {
        "path": path,
        "triangles": int(len(tris)),
        "bbox": {"min": _round(lo), "max": _round(hi), "size": _round(hi - lo)},
        "finite": finite,
    }
    if not finite:
        return {**out, "closed": False, "open_edges": None, "manifold": False, "volume_mm3": None, "components": None}

    verts, faces = _weld(points)
    faces = faces[(faces[:, 0] != faces[:, 1]) & (faces[:, 1] != faces[:, 2]) & (faces[:, 0] != faces[:, 2])]
    open_edges = _odd_edges(faces, len(verts))
    volume = abs(float(trimesh.Trimesh(vertices=verts, faces=faces, process=False).volume)) if len(faces) else 0.0
    log(f"{path}: {len(tris)} triangles, {open_edges} open edges")
    return {
        **out,
        "closed": open_edges == 0,
        "open_edges": int(open_edges),
        "manifold": _manifold(tris),
        "volume_mm3": round(volume, 1),
        "components": _components(faces, len(verts)),
    }


def _round(v) -> list[float]:
    return [round(float(x), 6) for x in v]


def _weld(points: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Vertices within WELD_MM of each other become one; returns (vertices, faces)."""
    uniq, inverse = np.unique(points, axis=0, return_inverse=True)
    pairs = cKDTree(uniq).query_pairs(WELD_MM, output_type="ndarray")
    if len(pairs):
        n = len(uniq)
        graph = coo_matrix((np.ones(len(pairs)), (pairs[:, 0], pairs[:, 1])), shape=(n, n))
        _, labels = connected_components(graph, directed=False)
    else:
        labels = np.arange(len(uniq))
    first = np.zeros(labels.max() + 1, dtype=np.int64)
    first[labels[::-1]] = np.arange(len(labels))[::-1]
    return uniq[first], labels[inverse.ravel()].reshape(-1, 3)


def _edge_keys(faces: np.ndarray, n: int) -> np.ndarray:
    edges = np.sort(np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]]), axis=1)
    return edges[:, 0].astype(np.int64) * n + edges[:, 1]


def _odd_edges(faces: np.ndarray, n: int) -> int:
    if len(faces) == 0:
        return 0
    _, counts = np.unique(_edge_keys(faces, n), return_counts=True)
    return int(np.count_nonzero(counts % 2))


def _components(faces: np.ndarray, n: int) -> int:
    if len(faces) == 0:
        return 0
    rows = np.concatenate([faces[:, 0], faces[:, 1]])
    cols = np.concatenate([faces[:, 1], faces[:, 2]])
    graph = coo_matrix((np.ones(len(rows)), (rows, cols)), shape=(n, n))
    count, labels = connected_components(graph, directed=False)
    return int(len(np.unique(labels[np.unique(faces)])))


def _manifold(tris: np.ndarray) -> bool:
    """manifold3d's verdict, after its own merge of coincident vertices."""
    try:
        mesh = Mesh(
            vert_properties=tris.reshape(-1, 3).astype(np.float32),
            tri_verts=np.arange(len(tris) * 3, dtype=np.uint32).reshape(-1, 3),
        )
        mesh.merge()
        return Manifold(mesh).status().name == "NoError"
    except Exception as e:  # noqa: BLE001 - any refusal means "not manifold"
        log(f"manifold3d refused it: {e}")
        return False
