"""Closing an open mesh with the repair measured on real scans.

`close/1` is a copy of `negative.load_solid`'s inline repair: merge vertices; drop degenerate,
duplicate and unreferenced faces; fix the winding; close every boundary loop with a fan around its
centroid; fix the normals. negative.py keeps its own copy because its bytes are part of every
cached negative's key (Clay.Assembly's sweep_code). test_negative.py checks the two agree.

There is no hull fallback, and never trimesh.repair.fill_holes, which was never measured and warns
that non-convex holes "may result in bad answers". trimesh is imported inside `close`, because
importing it costs half a second and compose only repairs an open body.
"""

from collections import defaultdict
from typing import NamedTuple

import numpy as np


class Closed(NamedTuple):
    mesh: object  # trimesh.Trimesh, repaired; closed when the repair could close it
    loops: int  # openings filled
    widest_mm: float  # the widest of them, across; 0 when none was filled


def close(mesh) -> Closed:
    """A repaired copy of the trimesh `mesh`, with what the repair filled."""
    import trimesh

    mesh = mesh.copy()
    mesh.merge_vertices()
    mesh.update_faces(mesh.nondegenerate_faces())
    mesh.update_faces(mesh.unique_faces())
    mesh.remove_unreferenced_vertices()
    trimesh.repair.fix_winding(mesh)
    loops = boundary_loops(mesh) or []
    widest = max((across(mesh.vertices[loop]) for loop in loops), default=0.0)
    filled = fill_holes(mesh, loops)
    trimesh.repair.fix_normals(mesh)
    return Closed(mesh, filled, widest)


def boundary_loops(mesh) -> list[list[int]] | None:
    """Open edges chained into simple directed cycles; None when they don't close up."""
    edges = mesh.edges  # directed, in face winding order
    _, inverse, counts = np.unique(np.sort(edges, axis=1), axis=0, return_inverse=True, return_counts=True)
    boundary = edges[counts[inverse.ravel()] == 1]
    if not np.array_equal(np.sort(boundary[:, 0]), np.sort(boundary[:, 1])):
        return None  # some vertex has more open edges in than out
    following = defaultdict(list)
    for a, b in boundary.tolist():
        following[a].append(b)
    loops = []
    for start in list(following):
        while following[start]:
            # walk until a vertex repeats, cut that cycle off, carry on from there;
            # holes that touch at one vertex come out as separate loops
            path, seen = [start], {start: 0}
            while following[path[-1]]:
                v = following[path[-1]].pop()
                if v not in seen:
                    seen[v] = len(path)
                    path.append(v)
                    continue
                i = seen[v]
                loops.append(path[i:])
                for u in path[i + 1 :]:
                    del seen[u]
                del path[i + 1 :]
    return loops


def fill_holes(mesh, loops: list[list[int]]) -> int:
    """Close each boundary loop with a fan around its centroid. Returns the number of loops closed."""
    if not loops:
        return 0
    centers, fans = [], []
    for loop in loops:
        ring = np.array(loop)
        # each open edge a->b gets the triangle b->a->center, matching its neighbour's winding
        center = len(mesh.vertices) + len(centers)
        centers.append(mesh.vertices[ring].mean(axis=0))
        fans.append(np.column_stack([np.roll(ring, -1), ring, np.full(len(ring), center)]))
    mesh.vertices = np.vstack([mesh.vertices, centers])
    mesh.faces = np.vstack([mesh.faces, *fans])
    return len(loops)


def across(points: np.ndarray) -> float:
    """How wide an opening is: the farthest two of its corners, found by a double sweep from its
    centre. Never more than the true width, and exact for a round or oval opening."""
    a = points[np.argmax(np.linalg.norm(points - points.mean(axis=0), axis=1))]
    from_a = np.linalg.norm(points - a, axis=1)
    b = points[np.argmax(from_a)]
    return float(max(from_a.max(), np.linalg.norm(points - b, axis=1).max()))
