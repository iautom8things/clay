"""A closed slab from a thickness grid: one relief face, one smooth face, closed sides.

Lithophane and relief share this file (each plugin ships its own copy, since a
plugin only reads its own folder). Every face is built with numpy index
arithmetic, never a loop of booleans.

The grid `t` is (rows, cols): row 0 is the bottom edge (low v), column 0 the
left edge (low u). `place(i, j, t)` maps column indices, row indices and a
thickness to points; t = 0 is the smooth face. The smooth face only needs the
bottom and top rows, since it is flat along v: each column is one quad, which
keeps the triangle count close to the relief face's alone.
"""

import numpy as np


def slab(t, place, closed_u=False):
    """(vertices, faces) of the closed slab, faces wound outward."""
    rows, cols = t.shape
    jj, ii = np.mgrid[0:rows, 0:cols]
    front = place(ii.ravel(), jj.ravel(), t.ravel())
    i = np.arange(cols)
    back = np.concatenate([place(i, np.zeros(cols, int), np.zeros(cols)),
                           place(i, np.full(cols, rows - 1), np.zeros(cols))])
    verts = np.concatenate([front, back])

    f = lambda j, i: j * cols + i  # noqa: E731 - front index
    nf = rows * cols
    b0 = lambda i: nf + i  # noqa: E731 - back, bottom row
    b1 = lambda i: nf + cols + i  # noqa: E731 - back, top row

    ci = np.arange(cols if closed_u else cols - 1)
    cn = (ci + 1) % cols
    rj = np.arange(rows - 1)
    J, I = np.meshgrid(rj, ci, indexing="ij")
    In = (I + 1) % cols
    a, b, c, d = f(J, I), f(J, In), f(J + 1, In), f(J + 1, I)
    faces = [np.stack([a, b, c], -1).reshape(-1, 3), np.stack([a, c, d], -1).reshape(-1, 3)]

    # Smooth face, one quad per column, wound opposite to the relief face.
    faces += [np.stack([b0(ci), b1(cn), b0(cn)], -1), np.stack([b0(ci), b1(ci), b1(cn)], -1)]
    # Bottom and top edges: relief row to smooth row.
    faces += [np.stack([f(0, ci), b0(cn), f(0, cn)], -1), np.stack([f(0, ci), b0(ci), b0(cn)], -1)]
    top = rows - 1
    faces += [np.stack([f(top, ci), f(top, cn), b1(cn)], -1), np.stack([f(top, ci), b1(cn), b1(ci)], -1)]

    if not closed_u:
        # Left and right edges: a fan from the relief column to the two smooth corners.
        mid = (rows - 1) // 2
        for col, sign in ((0, -1), (cols - 1, 1)):
            j = np.arange(rows - 1)
            corner = np.where(j < mid, b0(col), b1(col))
            tri = np.stack([f(j, col), corner, f(j + 1, col)], -1) if sign > 0 else \
                np.stack([f(j, col), f(j + 1, col), corner], -1)
            closing = [f(mid, col), b0(col), b1(col)] if sign > 0 else [f(mid, col), b1(col), b0(col)]
            faces += [tri, np.array([closing])]

    faces = np.concatenate(faces).astype(np.int64)
    if signed_volume(verts, faces) < 0:
        faces = faces[:, ::-1]
    return verts, faces


def signed_volume(verts, faces):
    a, b, c = verts[faces[:, 0]], verts[faces[:, 1]], verts[faces[:, 2]]
    return float(np.einsum("ij,ij->i", a, np.cross(b, c)).sum() / 6.0)
