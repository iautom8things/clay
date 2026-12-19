"""The gate's own verdict on a mesh (docs/PLUGINS.md 4.3), without clay-py.

This plugin runs in its own environment (it uses PyMeshLab, GPL-3.0) and never
imports clay_py, so the two checks are repeated here: `closed` means every edge
is shared by an even number of faces once vertices within 1e-5 mm are welded,
and `manifold` is manifold3d's verdict after its own merge."""

import numpy as np
from manifold3d import Manifold, Mesh
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree

WELD_MM = 1e-5


def weld(points: np.ndarray):
    uniq, inverse = np.unique(points, axis=0, return_inverse=True)
    pairs = cKDTree(uniq).query_pairs(WELD_MM, output_type="ndarray")
    if len(pairs):
        graph = coo_matrix((np.ones(len(pairs)), (pairs[:, 0], pairs[:, 1])), shape=(len(uniq),) * 2)
        _, labels = connected_components(graph, directed=False)
    else:
        labels = np.arange(len(uniq))
    first = np.zeros(labels.max() + 1, dtype=np.int64)
    first[labels[::-1]] = np.arange(len(labels))[::-1]
    return uniq[first], labels[inverse.ravel()].reshape(-1, 3)


def open_edges(vertices: np.ndarray, faces: np.ndarray) -> int:
    if len(faces) == 0:
        return 0
    v, f = weld(np.asarray(vertices, float)[faces].reshape(-1, 3))
    f = f[(f[:, 0] != f[:, 1]) & (f[:, 1] != f[:, 2]) & (f[:, 0] != f[:, 2])]
    edges = np.sort(np.concatenate([f[:, [0, 1]], f[:, [1, 2]], f[:, [2, 0]]]), axis=1)
    _, counts = np.unique(edges[:, 0].astype(np.int64) * len(v) + edges[:, 1], return_counts=True)
    return int(np.count_nonzero(counts % 2))


def manifold(vertices: np.ndarray, faces: np.ndarray) -> bool:
    tris = np.asarray(vertices, float)[faces]
    try:
        mesh = Mesh(
            vert_properties=tris.reshape(-1, 3).astype(np.float32),
            tri_verts=np.arange(len(tris) * 3, dtype=np.uint32).reshape(-1, 3),
        )
        mesh.merge()
        return Manifold(mesh).status().name == "NoError"
    except Exception:  # noqa: BLE001 - any refusal means "not manifold"
        return False


def verdict(vertices, faces) -> dict:
    n = open_edges(vertices, faces)
    return {"closed": n == 0, "open_edges": n, "manifold": manifold(vertices, faces)}
