"""What counts as a piece of a part: the bodies of its mesh, grouped by what prints as one thing.

A part's STL can hold several separate bodies: a plate of articulated skeletons, a sign and its
loose letters. Bodies less than about half a millimetre apart are one piece, so a print-in-place
joint stays one piece, and so does a chain of them. A cavity (a shell facing inward, like a sealed
magnet pocket) belongs to the body around it, and fragments (shells under SOLID_MM3, or thinner
than THIN) join the piece nearest them. The Bambu export writes each piece as its own part of the
part's object (export3mf_volumes.py), and the volume tools are to use the same count.
"""

import numpy as np
import trimesh
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree

from clay_py import printability as pr

GAP = 1.0  # mm: surfaces closer than GAP / 2 join, never ones more than GAP * √3 apart
SOLID_MM3 = 1.0  # a body smaller than this, or thinner than THIN, is a fragment
THIN = 0.1  # mm
ROW = 10.0  # mm: pieces whose centres are this close front to back read as one row
MAX_POINTS = 1_000_000  # surface samples of each kind, so a huge part stays a few seconds


def group_pieces(mesh: trimesh.Trimesh, gap: float = GAP) -> np.ndarray:
    """Each face's piece, 0-based and numbered in reading order (back row first, then left to
    right), so names don't change with the mesh's face order. All zeros for one piece."""
    faces, verts = np.asarray(mesh.faces), np.asarray(mesh.vertices)
    if len(faces) == 0:
        return np.zeros(0, np.int64)
    # A mesh of its own, so trimesh's edge caches go when this returns.
    mesh = trimesh.Trimesh(verts, faces, process=False)
    body = np.unique(pr.face_labels(mesh), return_inverse=True)[1]
    n = body.max() + 1
    if n == 1:
        return np.zeros(len(faces), np.int64)
    tri = verts[faces]
    order = np.argsort(body, kind="stable")
    starts = np.searchsorted(body[order], np.arange(n))
    lo = np.minimum.reduceat(tri.min(axis=1)[order], starts)
    hi = np.maximum.reduceat(tri.max(axis=1)[order], starts)
    # Signed, about each body's own corner, so an open shell's stays as small as the shell.
    rel = tri - lo[body][:, None, :]
    volume = np.bincount(body, np.einsum("ij,ij->i", rel[:, 0], np.cross(rel[:, 1], rel[:, 2])) / 6, n)
    thick = (hi - lo).min(axis=1) >= THIN
    solid, cavity = (volume >= SOLID_MM3) & thick, (volume <= -SOLID_MM3) & thick
    if solid.sum() <= 1:
        return np.zeros(len(faces), np.int64)

    a, b = _near(mesh, body, solid | cavity, gap)
    joins = [(a, b)]
    for c in np.flatnonzero(cavity):
        around = np.flatnonzero(solid & np.all((lo <= lo[c]) & (hi >= hi[c]), axis=1))
        if len(around):
            joins.append(([c], [around[np.argmin(np.prod(hi[around] - lo[around], axis=1))]]))
    fragments = np.flatnonzero(~(solid | cavity))
    if len(fragments):
        kept = np.flatnonzero(solid[body])
        _, nearest = cKDTree(verts[faces[kept, 0]]).query(verts[faces[order[starts[fragments]], 0]])
        joins.append((fragments, body[kept[nearest]]))
    group = _components(n, np.concatenate([j[0] for j in joins]), np.concatenate([j[1] for j in joins]))
    piece = np.unique(group[body], return_inverse=True)[1]
    return _reading_order(piece, tri)


def count(mesh: trimesh.Trimesh, gap: float = GAP) -> int:
    labels = group_pieces(mesh, gap)
    return int(labels.max()) + 1 if len(labels) else 0


def _components(n, a, b) -> np.ndarray:
    return connected_components(coo_matrix((np.ones(len(a)), (a, b)), shape=(n, n)), directed=False)[1]


def _near(mesh, body, kept, gap) -> tuple[np.ndarray, np.ndarray]:
    """Pairs of `kept` bodies whose surfaces share or touch a grid cell of half the gap: always
    when closer than gap / 2, never when further apart than gap * √3. Besides the vertices, faces
    larger than a cell are sampled (two big flat faces close together count though their corners
    are far apart), and so are edges longer than a cell (long thin faces, as fine cylinders have),
    each with a budget of its own so neither starves the other."""
    faces, verts = np.asarray(mesh.faces), np.asarray(mesh.vertices)
    cell = gap / 2
    keep = np.flatnonzero(kept[body])
    owner = np.zeros(len(verts), np.int64)
    owner[faces[keep]] = body[keep, None]
    used = np.unique(faces[keep])
    points, labels = [verts[used]], [owner[used]]

    area = mesh.area_faces[keep]
    big = keep[area > cell * cell]
    samples = int(min(2 * area[area > cell * cell].sum() / (cell * cell), MAX_POINTS))
    if samples:
        p, face = trimesh.sample.sample_surface(trimesh.Trimesh(verts, faces[big], process=False), samples, seed=0)
        points.append(p)
        labels.append(body[big[face]])

    edges = faces[keep][:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    edges = np.unique(np.sort(edges[np.linalg.norm(verts[edges[:, 0]] - verts[edges[:, 1]], axis=1) > cell], axis=1), axis=0)
    if len(edges):
        start, along = verts[edges[:, 0]], verts[edges[:, 1]] - verts[edges[:, 0]]
        length = np.linalg.norm(along, axis=1)
        m = np.ceil(length / max(cell / 2, length.sum() / MAX_POINTS)).astype(np.int64)
        edge = np.repeat(np.arange(len(edges)), m)
        t = (np.arange(len(edge)) - np.repeat(np.cumsum(m) - m, m)) / m[edge]
        points.append(start[edge] + t[:, None] * along[edge])
        labels.append(owner[edges[edge, 0]])
    points, labels = np.concatenate(points), np.concatenate(labels)

    n = len(kept)
    ijk = np.floor((points - points.min(axis=0)) / cell).astype(np.int64) + 1
    dims = ijk.max(axis=0) + 2
    key = (ijk[:, 0] * dims[1] + ijk[:, 1]) * dims[2] + ijk[:, 2]
    rows = np.unique(key * n + labels)
    row_cell, row_body = rows // n, rows % n
    cells, first = np.unique(row_cell, return_index=True)
    lead = row_body[first]
    # Every body in a cell joins the cell's first; each cell's first joins its neighbours'.
    a, b = [row_body], [lead[np.searchsorted(cells, row_cell)]]
    for dx in (-1, 0, 1):
        for dy in (-1, 0, 1):
            for dz in (-1, 0, 1):
                if (dx, dy, dz) <= (0, 0, 0):
                    continue
                other = cells + (dx * dims[1] + dy) * dims[2] + dz
                at = np.searchsorted(cells, other).clip(0, len(cells) - 1)
                hit = cells[at] == other
                a.append(lead[hit])
                b.append(lead[at[hit]])
    return np.concatenate(a), np.concatenate(b)


def _reading_order(piece, tri) -> np.ndarray:
    k = piece.max() + 1
    centre = np.zeros((k, 2))
    np.add.at(centre, piece, tri.mean(axis=1)[:, :2])
    centre /= np.bincount(piece, minlength=k)[:, None]
    rank = np.lexsort((centre[:, 0], -np.round(centre[:, 1] / ROW)))
    return np.argsort(rank)[piece]
