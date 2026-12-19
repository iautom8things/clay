"""Surface texture by displacement: the geometry, pure and vectorised.

The method (a clean-room take on the published BumpMesh recipe; none of its
code or images):

1. weld the mesh and refuse it unless it is closed
2. pick the region's faces, minus faces that look into the part (bores,
   pockets, the inside of a cup) when outside_only
3. subdivide region faces by longest-edge bisection with shared edge
   midpoints, so neighbours always share the new vertices and the mesh stays
   closed, plus Delaunay flips between coplanar faces so CAD slivers turn
   into well-shaped triangles instead of ever thinner ones; with keep_clear,
   then drop the pieces close to another part, at rest or along its motion,
   and any patch beside them too small to hold the pattern
4. smooth vertex normals from the undisplaced mesh, never across a crease
   (dihedral over 30 degrees)
5. a height per vertex from the tile through a projection (triplanar, box,
   cylinder or wrap with a seamless whole number of tiles around, sphere, planar)
6. move each vertex along its normal by depth x height x fade, where the fade
   is 0 on the region's boundary and on creases and eases to 1 within
   `edge_fade` of them (graph distance), so edges stay crisp and no vertex
   is ever split; it eases off over twice the depth from inside corners
   (pushed out) and outside corners (pushed in), so a corner's two faces
   never meet; in and both never cut more
   than 40% of the material behind a point, measured along its normal and
   four tilted rays so a dent beside a corner or a thin wall sees that wall
7. decimate to the triangle budget when over it (or rerun coarser if that
   would break the mesh), then check it is closed and manifold
"""

from __future__ import annotations

import math
import time
from dataclasses import dataclass, field, replace

import numpy as np
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import dijkstra

import clay_region
import texture_tiles

CREASE_DEG = 30.0
WELD_MM = 1e-5
MIN_RESOLUTION = 0.12
# Faces per mm2 of region at edge length L is about 1 / (FACE_AREA * L^2):
# measured on boxes, cylinders and a scan, the subdivision lands at 0.16 to 0.18.
FACE_AREA = 0.17
# A face that casts no rays takes the answer of one of its nearest cast faces, if that
# one points within about 45 degrees of it.
BORROW_FROM = 12
BORROW_FACING = 0.7
# Texture stays this far beyond its depth from another part.
CLEARANCE_MM = 0.5
# On a part that meets others, a patch too small to hold this many tiles shows only lumps,
# so it stays plain.
MIN_PATCH_TILES = 2
NO_ROOM = "Every textured face of {name} is close to another part: turn off Keep off other parts (keep_clear) to texture them anyway."


class TextureError(Exception):
    """Something the user can fix; main.py turns it into a UserError."""


@dataclass
class Result:
    vertices: np.ndarray
    faces: np.ndarray
    stats: dict = field(default_factory=dict)
    warnings: list = field(default_factory=list)
    region: np.ndarray | None = None  # the welded input's faces that were textured


# --- mesh basics --------------------------------------------------------------------


def weld(vertices, faces, kept=False):
    """Joins vertices within WELD_MM and drops faces that collapse to a line.
    Returns (v, f), and with `kept` each face's index in `faces` too: regions
    that name faces (a viewer selection) count them in the input's order."""
    v = np.asarray(vertices, dtype=np.float64)
    f = np.asarray(faces, dtype=np.int64).reshape(-1, 3)
    key = np.round(v / WELD_MM).astype(np.int64)
    _, first, inverse = np.unique(key, axis=0, return_index=True, return_inverse=True)
    v2 = v[first]
    f2 = inverse.reshape(-1)[f]
    keep = (f2[:, 0] != f2[:, 1]) & (f2[:, 1] != f2[:, 2]) & (f2[:, 0] != f2[:, 2])
    f2 = f2[keep]
    used = np.unique(f2)
    remap = np.full(len(v2), -1, np.int64)
    remap[used] = np.arange(len(used))
    return (v2[used], remap[f2], np.flatnonzero(keep)) if kept else (v2[used], remap[f2])


def edges_of(f: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Unique undirected edges (k, 2) and each face's three edge ids (m, 3);
    edge i of a face runs from its vertex i to vertex i + 1."""
    a = f.reshape(-1)
    b = f[:, [1, 2, 0]].reshape(-1)
    lo, hi = np.minimum(a, b), np.maximum(a, b)
    n = int(f.max()) + 1 if len(f) else 1
    uniq, inv = np.unique(lo * n + hi, return_inverse=True)
    return np.column_stack([uniq // n, uniq % n]), inv.reshape(-1, 3)


def open_edges(f: np.ndarray) -> int:
    """Edges shared by an odd number of faces (the gate's `closed` test)."""
    if len(f) == 0:
        return 0
    _, eid = edges_of(f)
    counts = np.bincount(eid.ravel())
    return int(np.count_nonzero(counts % 2))


def manifold_ok(v: np.ndarray, f: np.ndarray) -> bool:
    """manifold3d's verdict, made the way the host's gate makes it."""
    from manifold3d import Manifold, Mesh

    tris = v[f].reshape(-1, 3).astype(np.float32)
    try:
        mesh = Mesh(vert_properties=tris, tri_verts=np.arange(len(tris), dtype=np.uint32).reshape(-1, 3))
        mesh.merge()
        return Manifold(mesh).status().name == "NoError"
    except Exception:  # noqa: BLE001 - any refusal means not manifold
        return False


def crease_edges(v, f, normals) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Unique edges, a mask of the creases (two faces meeting at more than
    CREASE_DEG, or an edge that isn't shared by exactly two faces) and a mask
    of the creases that are valleys: inside corners, where faces pushed out
    run into each other."""
    edges, eid = edges_of(f)
    count = np.bincount(eid.ravel(), minlength=len(edges))
    order = np.argsort(eid.ravel(), kind="stable")
    face_of = np.repeat(np.arange(len(f)), 3)[order]
    starts = np.concatenate([[0], np.cumsum(count)[:-1]])
    crease = count != 2
    two = np.flatnonzero(count == 2)
    a, b = face_of[starts[two]], face_of[starts[two] + 1]
    na, nb = normals[a], normals[b]
    valid = (np.linalg.norm(na, axis=1) > 0) & (np.linalg.norm(nb, axis=1) > 0)
    dot = np.einsum("ij,ij->i", na, nb)
    crease[two] = valid & (dot < math.cos(math.radians(CREASE_DEG)))
    valley = np.zeros(len(edges), bool)
    centres = v[f].mean(axis=1)
    valley[two] = crease[two] & (np.einsum("ij,ij->i", centres[b] - centres[a], na) > 1e-9)
    return edges, crease, valley


# --- subdivision --------------------------------------------------------------------


def subdivide(v, f, active, length, max_faces, flip_rounds=6, parents=False):
    """Splits the longest edge of every active face while it is longer than
    `length`, at its midpoint, and re-triangulates every face with a split
    edge (active or not), until no active face has a long edge. Splits are
    per edge, so the faces on both sides of an edge always share its
    midpoint: closed in, closed out. After each round, Delaunay flips between
    coplanar active faces round off the slivers CAD meshes are made of (a
    cylinder's side is strips of 1 x 18 mm needles), which bisection alone
    would keep halving across. Children inherit `active`. Returns
    (v, f, active, rounds), and each face's original face after them with
    `parents` (a flip keeps one of its two faces' originals)."""
    v = np.asarray(v, np.float64)
    f = np.asarray(f, np.int64)
    active = np.array(active, bool)  # a copy: when nothing splits, the caller edits what comes back
    parent = np.arange(len(f))
    done = (lambda v, f, a, r: (v, f, a, r, parent)) if parents else (lambda v, f, a, r: (v, f, a, r))
    for rounds in range(1, 80):
        edges, eid = edges_of(f)
        lengths = np.linalg.norm(v[edges[:, 0]] - v[edges[:, 1]], axis=1)
        face_len = lengths[eid[active]]
        longest = eid[active][np.arange(len(face_len)), np.argmax(face_len, axis=1)]
        split = np.zeros(len(edges), bool)
        split[longest] = True
        split &= lengths > length
        if not split.any():
            return done(v, f, active, rounds - 1)
        mid_id = np.full(len(edges), -1, np.int64)
        mid_id[split] = len(v) + np.arange(split.sum())
        v = np.vstack([v, (v[edges[split, 0]] + v[edges[split, 1]]) / 2])
        # children inherit their face's original and whether it is active, as one tag
        f, tag = _split_faces(v, f, parent * 2 + active, mid_id[eid])
        active, parent = tag % 2 == 1, tag // 2
        for _ in range(flip_rounds):
            if not _flip(v, f, active):
                break
        if len(f) > max_faces:
            raise TextureError(f"subdivision passed {max_faces:,} faces")
    return done(v, f, active, rounds)


def _flip(v, f, active) -> int:
    """One pass of Delaunay edge flips, in place, between pairs of coplanar
    active faces; an independent set, so no face flips twice. Returns how many."""
    idx = np.flatnonzero(active)
    if len(idx) < 2:
        return 0
    fa = f[idx]
    edges, eid = edges_of(fa)
    flat = eid.ravel()
    count = np.bincount(flat, minlength=len(edges))
    order = np.argsort(flat, kind="stable")
    starts = np.concatenate([[0], np.cumsum(count)[:-1]])
    two = np.flatnonzero(count == 2)
    i1, i2 = order[starts[two]], order[starts[two] + 1]
    f1, s1, f2, s2 = i1 // 3, i1 % 3, i2 // 3, i2 % 3
    p, q = fa[f1, s1], fa[f1, (s1 + 1) % 3]
    o1, o2 = fa[f1, (s1 + 2) % 3], fa[f2, (s2 + 2) % 3]
    ok = (fa[f2, s2] == q) & (o1 != o2)
    n1, a1 = clay_region.face_normals(v, fa[f1])
    n2, a2 = clay_region.face_normals(v, fa[f2])
    ok &= (a1 > 1e-12) & (a2 > 1e-12) & (np.einsum("ij,ij->i", n1, n2) > 1 - 1e-9)

    def angle(o):
        x, y = v[p] - v[o], v[q] - v[o]
        c = np.einsum("ij,ij->i", x, y) / (np.linalg.norm(x, axis=1) * np.linalg.norm(y, axis=1) + 1e-300)
        return np.arccos(np.clip(c, -1, 1))

    excess = angle(o1) + angle(o2) - np.pi
    ok &= excess > 1e-6
    if not ok.any():
        return 0
    # the new edge must not exist already
    n = len(v)
    keys = edges[:, 0] * n + edges[:, 1]
    new = np.sort(np.column_stack([o1, o2]), axis=1)
    ok &= ~np.isin(new[:, 0] * n + new[:, 1], keys)
    cand = np.flatnonzero(ok)
    if len(cand) == 0:
        return 0
    # independent set: an edge flips when it is the best candidate of both its faces
    prio = excess[cand] + np.arange(len(cand)) * 1e-12
    best = np.full(len(fa), -np.inf)
    np.maximum.at(best, f1[cand], prio)
    np.maximum.at(best, f2[cand], prio)
    win = cand[(best[f1[cand]] == prio) & (best[f2[cand]] == prio)]
    f[idx[f1[win]]] = np.column_stack([o1[win], p[win], o2[win]])
    f[idx[f2[win]]] = np.column_stack([o1[win], o2[win], q[win]])
    return len(win)


def _split_faces(v, f, active, mids):
    """Re-triangulates faces given each edge's midpoint (-1 where unsplit)."""
    s = mids >= 0
    n = s.sum(axis=1)
    out_f, out_a = [f[n == 0]], [active[n == 0]]

    def rolled(sel, r):
        idx = (np.arange(3)[None, :] + r[:, None]) % 3
        return np.take_along_axis(f[sel], idx, 1), np.take_along_axis(mids[sel], idx, 1)

    one = np.flatnonzero(n == 1)
    if len(one):
        r = np.argmax(s[one], axis=1)  # the split edge becomes edge 0
        fv, m = rolled(one, r)
        out_f += [np.column_stack([fv[:, 0], m[:, 0], fv[:, 2]]), np.column_stack([m[:, 0], fv[:, 1], fv[:, 2]])]
        out_a += [active[one]] * 2

    two = np.flatnonzero(n == 2)
    if len(two):
        r = (np.argmin(s[two], axis=1) - 1) % 3  # the unsplit edge becomes edge 1
        fv, m = rolled(two, r)
        v0, v1, v2, m01, m20 = fv[:, 0], fv[:, 1], fv[:, 2], m[:, 0], m[:, 2]
        # the quad m01, v1, v2, m20 splits along its shorter diagonal
        d_a = np.linalg.norm(v[m01] - v[v2], axis=1)
        d_b = np.linalg.norm(v[v1] - v[m20], axis=1)
        use_a = d_a <= d_b
        t1 = np.where(use_a[:, None], np.column_stack([m01, v1, v2]), np.column_stack([m01, v1, m20]))
        t2 = np.where(use_a[:, None], np.column_stack([m01, v2, m20]), np.column_stack([v1, v2, m20]))
        out_f += [np.column_stack([v0, m01, m20]), t1, t2]
        out_a += [active[two]] * 3

    three = np.flatnonzero(n == 3)
    if len(three):
        fv, m = f[three], mids[three]
        out_f += [
            np.column_stack([fv[:, 0], m[:, 0], m[:, 2]]),
            np.column_stack([fv[:, 1], m[:, 1], m[:, 0]]),
            np.column_stack([fv[:, 2], m[:, 2], m[:, 1]]),
            m,
        ]
        out_a += [active[three]] * 4
    return np.vstack(out_f), np.concatenate(out_a)


# --- normals and fade ---------------------------------------------------------------


def vertex_normals(v, f, edges, crease, iterations):
    """Area-weighted vertex normals, then `iterations` rounds of averaging with
    neighbours across non-crease edges, so scan noise and facets smooth out but
    a crease never blends its two sides."""
    cross = np.cross(v[f[:, 1]] - v[f[:, 0]], v[f[:, 2]] - v[f[:, 0]])
    n = np.zeros_like(v)
    for k in range(3):
        for c in range(3):
            n[:, c] += np.bincount(f[:, k], weights=cross[:, c], minlength=len(v))
    n = _unit(n)
    if iterations > 0:
        smooth = edges[~crease]
        rows = np.concatenate([smooth[:, 0], smooth[:, 1], np.arange(len(v))])
        cols = np.concatenate([smooth[:, 1], smooth[:, 0], np.arange(len(v))])
        adj = coo_matrix((np.ones(len(rows)), (rows, cols)), shape=(len(v), len(v))).tocsr()
        for _ in range(iterations):
            n = _unit(adj @ n)
    return n


def _smooth(e0, e1, x):
    t = np.clip((x - e0) / (e1 - e0), 0, 1)
    return t * t * (3 - 2 * t)


def _unit(x):
    norm = np.linalg.norm(x, axis=1, keepdims=True)
    return np.divide(x, norm, out=np.zeros_like(x), where=norm > 1e-12)


def fade(v, edges, seeds, distance):
    """0 at the seed vertices, easing (smoothstep) to 1 at `distance` mm along
    the mesh's edges."""
    out = np.ones(len(v))
    if not seeds.any():
        return out
    if distance <= 0:
        out[seeds] = 0
        return out
    w = np.linalg.norm(v[edges[:, 0]] - v[edges[:, 1]], axis=1) + 1e-12
    graph = coo_matrix((w, (edges[:, 0], edges[:, 1])), shape=(len(v), len(v))).tocsr()
    d = dijkstra(graph, directed=False, indices=np.flatnonzero(seeds), min_only=True, limit=distance)
    return _smooth(0, 1, d / distance)


# --- projections --------------------------------------------------------------------


@dataclass
class Frame:
    """How surface positions become tile coordinates."""

    kind: str  # triplanar, box, cylinder, wrap, sphere, planar
    axis: np.ndarray
    center: np.ndarray
    radius: float = 0.0
    tile_w: float = 1.0  # mm across the tile
    tile_h: float = 1.0  # mm down the tile
    rotation: float = 0.0  # degrees
    around: int = 0  # cylinder, wrap and sphere: tiles around
    fallback: bool = False  # cylinder: triplanar where the surface doesn't face out from the axis
    outline: Outline | None = None  # wrap: the loop the pattern runs along
    offset: tuple = (0.0, 0.0)  # mm, slides the pattern across and along the surface


def basis(axis):
    """Two unit vectors perpendicular to `axis`, the first as close to +X (or +Y
    for the X axis) as possible, so planar coordinates read the way you'd expect."""
    a = axis / np.linalg.norm(axis)
    ref = np.array([0.0, 1.0, 0.0]) if abs(a[0]) > 0.9 else np.array([1.0, 0.0, 0.0])
    e1 = ref - a * (ref @ a)
    e1 /= np.linalg.norm(e1)
    return e1, np.cross(a, e1)


def axis_vector(name):
    return np.eye(3)["xyz".index(name)]


def round_shape(v, f, mask, axis):
    """How round the region is about `axis` through its centroid: the
    fraction of its area whose normal points straight out from the axis
    (within 14 degrees), times the share of 10 degree directions around the
    axis those normals cover (a plate's long sides point out from an axis
    too, but only two ways), the centre and the mean radius. A cylinder or a
    cup is near 1, a mug with its handle about 0.8, a box or plate under 0.2."""
    normals, areas = clay_region.face_normals(v, f)
    sel = mask & (areas > 0)
    if not sel.any():
        return 0.0, np.zeros(3), 0.0
    n, w = normals[sel], areas[sel]
    c = v[f[sel]].mean(axis=1)
    centre = (c * w[:, None]).sum(0) / w.sum()
    rel = c - centre
    rel -= np.outer(rel @ axis, axis)
    r = np.linalg.norm(rel, axis=1)
    align = np.einsum("ij,ij->i", n, _unit(rel))  # 1 when the normal points straight out
    out = align > 0.97
    radial = float(w[out].sum() / w.sum())
    e1, e2 = basis(axis)
    azimuth = np.degrees(np.arctan2(n[out] @ e2, n[out] @ e1))
    bins = np.bincount(((azimuth + 180) // 10).astype(int) % 36, weights=w[out], minlength=36)
    coverage = float(np.count_nonzero(bins > 1e-3 * w.sum()) / 36)
    radial *= min(1.0, coverage / 0.5)
    return radial, centre, float((r * w).sum() / w.sum())


def choose_projection(v, f, mask, projection, axis):
    """The projection and axis to use. auto picks cylinder (with a triplanar
    fallback where the surface doesn't face out from the axis, such as a
    handle) when most of the region faces out from one axis: a knob, a cup,
    a handle. Walls all round an axis get wrap, so the pattern runs on around
    a box's corners. Otherwise triplanar."""
    names = ["x", "y", "z"] if axis == "auto" else [axis]
    choice = projection
    shapes = {nm: round_shape(v, f, mask, axis_vector(nm)) for nm in names}
    name = max(names, key=lambda nm: shapes[nm][0])
    radial, centre, r = shapes[name]
    a = axis_vector(name)
    fallback = False
    if choice == "auto":
        projection, fallback = ("cylinder", True) if radial > 0.5 and r > 0 else ("triplanar", False)
    if choice == "wrap" or (choice == "auto" and projection == "triplanar"):
        walled = next((nm for nm in names if walls_all_round(v, f, mask, axis_vector(nm))), None)
        if walled or choice == "wrap":
            projection, name = "wrap", walled or names[-1]
            a = axis_vector(name)
    if projection == "planar" and axis == "auto":
        normals, areas = clay_region.face_normals(v, f)
        mean = (normals[mask] * areas[mask, None]).sum(0)
        name = "xyz"[int(np.argmax(np.abs(mean)))]
        a = axis_vector(name)
    return projection, name, a, centre, r, fallback


def seamless(circumference, tile_w, tile_h, rotation):
    """Adjusts tile size and rotation (by the least) so a whole number of tiles
    meets itself around a circumference. Returns (scale factor, rotation, tiles
    around)."""
    rot = math.radians(rotation)
    m = round(circumference * math.cos(rot) / tile_w)
    k = round(-circumference * math.sin(rot) / tile_h)
    if m == 0 and k == 0:
        m = 1
    rot2 = math.atan2(-k * tile_h, m * tile_w)
    factor = (circumference * math.cos(rot2) / (m * tile_w)) if m else (-circumference * math.sin(rot2) / (k * tile_h))
    return factor, math.degrees(rot2), max(abs(m), abs(k))


def heights(v, n, frame: Frame, tile: np.ndarray):
    """Height 0..1 at each vertex through the frame's projection."""

    def at(a_mm, b_mm):
        r = math.radians(frame.rotation)
        c, s = math.cos(r), math.sin(r)
        a2 = c * a_mm + s * b_mm + frame.offset[0]
        b2 = -s * a_mm + c * b_mm + frame.offset[1]
        return texture_tiles.sample(tile, a2 / frame.tile_w, -b2 / frame.tile_h)

    if frame.kind == "cylinder" and frame.fallback:
        rel = v - frame.center
        rel -= np.outer(rel @ frame.axis, frame.axis)
        n_perp = n - np.outer(n @ frame.axis, frame.axis)
        sideways = np.linalg.norm(n_perp, axis=1)
        align = np.einsum("ij,ij->i", _unit(n_perp), _unit(rel))
        side = _smooth(0.2, 0.4, sideways)
        w = side * _smooth(0.75, 0.92, align) + (1 - side)
        h = np.zeros(len(v))
        cyl = w > 1e-4
        h[cyl] = w[cyl] * heights(v[cyl], n[cyl], replace(frame, fallback=False), tile)
        tri = w < 1 - 1e-4
        h[tri] += (1 - w[tri]) * heights(v[tri], n[tri], replace(frame, kind="triplanar"), tile)
        return h

    if frame.kind == "wrap":
        # A chamfer reads as wall; a face that looks along the axis, or a wall that stands
        # off the loop (a flange, a step), reads triplanar: past the loop's corner the
        # nearest point on it stops changing, which would smear the pattern flat.
        e1, e2 = basis(frame.axis)
        off, i = frame.outline.tree.query(np.column_stack([v @ e1, v @ e2]), workers=-1)
        w = (1 - _smooth(0.7, 0.92, np.abs(n @ frame.axis))) * (1 - _smooth(0.5, 1.5, off))
        h = np.zeros(len(v))
        wall = w > 1e-4
        h[wall] = w[wall] * at(i[wall] * (frame.outline.length / len(frame.outline.points)), v[wall] @ frame.axis)
        cap = w < 1 - 1e-4
        h[cap] += (1 - w[cap]) * heights(v[cap], n[cap], replace(frame, kind="triplanar"), tile)
        return h

    if frame.kind in ("triplanar", "box"):
        planes = [(1, 2), (0, 2), (0, 1)]  # X faces read (y, z), Y faces (x, z), Z faces (x, y)
        absn = np.abs(n)
        if frame.kind == "triplanar":
            w = absn**4
        else:
            top = absn.max(axis=1, keepdims=True)
            w = np.clip((absn - (top - 0.15)) / 0.15, 0, 1)
        w /= np.maximum(w.sum(axis=1, keepdims=True), 1e-12)
        h = np.zeros(len(v))
        for i, (p, q) in enumerate(planes):
            sel = w[:, i] > 1e-4
            # mirror the reading on back-facing planes so text and photos aren't reversed
            sign = np.where(n[sel, i] < 0, -1.0, 1.0)
            if i == 1:
                sign = -sign
            h[sel] += w[sel, i] * at(sign * v[sel, p], v[sel, q])
        return h

    a = frame.axis
    e1, e2 = basis(a)
    rel = v - frame.center
    height = rel @ a
    x1, x2 = rel @ e1, rel @ e2
    if frame.kind == "planar":
        return at(x1, x2)
    theta = np.arctan2(x2, x1)
    if frame.kind == "cylinder":
        side = at(theta * frame.radius, height)
        cap = at(x1, x2)
        na = np.abs(n @ a)
        w_side, w_cap = (1 - na**2) ** 2, na**4
        return (w_side * side + w_cap * cap) / np.maximum(w_side + w_cap, 1e-12)
    # sphere: longitude around the axis, latitude as arc length
    rho = np.linalg.norm(rel, axis=1)
    lat = np.arcsin(np.clip(height / np.maximum(rho, 1e-9), -1, 1))
    return at(theta * frame.radius, lat * frame.radius)


# --- wrap ---------------------------------------------------------------------------


@dataclass
class Outline:
    """A closed loop around the part, so a point's nearest loop point says how far around it is."""

    points: np.ndarray  # (k, 2), evenly spaced, anticlockwise about the axis
    length: float
    tree: object = None


def outline_of(v, f, mask, axis, step):
    """The loop the walls make around `axis`: the shortest of a few sections through
    the region, so a latch or a lug standing off a wall doesn't bend the loop for the
    whole wall. None when no section closes."""
    import shapely
    import trimesh
    from scipy.spatial import cKDTree
    from shapely.geometry.polygon import orient

    e1, e2 = basis(axis)
    _, areas = clay_region.face_normals(v, f)
    levels = v[f[mask]].mean(axis=1) @ axis
    order = np.argsort(levels)
    cum = np.cumsum(areas[mask][order])
    mesh = trimesh.Trimesh(v, f, process=False)
    best = None
    for q in (0.2, 0.35, 0.5, 0.65, 0.8):
        h = levels[order[np.searchsorted(cum, q * cum[-1])]] + 1e-4  # off any vertex
        segs = trimesh.intersections.mesh_plane(mesh, axis, axis * h)
        if len(segs) == 0:
            continue
        flat = np.round(np.stack([segs @ e1, segs @ e2], axis=-1), 6)
        polys = shapely.get_parts(shapely.polygonize(shapely.linestrings(flat)))
        if len(polys) == 0:
            continue
        rings = [shapely.Polygon(p.exterior) for p in polys]
        ring = max(rings, key=lambda r: r.area)
        if best is None or ring.length < best.length:
            best = ring
    if best is None:
        return None
    line = orient(best, 1.0).exterior
    n = int(np.clip(line.length / step, 16, 200_000))
    at = shapely.line_interpolate_point(line, np.arange(n) * line.length / n)
    pts = shapely.get_coordinates(at)
    return Outline(pts, float(line.length), cKDTree(pts))


def walls_all_round(v, f, mask, axis):
    """Whether the region is walls around `axis`, on three or more sides of it."""
    normals, areas = clay_region.face_normals(v, f)
    sel = mask & (areas > 0)
    if not sel.any():
        return False
    n, w = normals[sel], areas[sel]
    wall = np.abs(n @ axis) < 0.35
    if w[wall].sum() < 0.8 * w.sum():
        return False
    e1, e2 = basis(axis)
    az = np.degrees(np.arctan2(n[wall] @ e2, n[wall] @ e1))
    sides = np.bincount(((az + 180) // 30).astype(int) % 12, weights=w[wall], minlength=12)
    balance = np.linalg.norm((n[wall] * w[wall, None]).sum(axis=0)) / w[wall].sum()
    return np.count_nonzero(sides > 0.01 * w[wall].sum()) >= 3 and balance < 0.35


# --- rays ---------------------------------------------------------------------------


def _intersector(mesh):
    from trimesh.ray.ray_triangle import RayMeshIntersector

    return RayMeshIntersector(mesh)


def ray_proxy(mesh, faces=30000):
    """The mesh, or a decimated copy of it when it is big, for ray tests, and
    how far to start rays off the surface so the copy's error doesn't matter."""
    if len(mesh.faces) <= faces:
        return mesh, 1e-3
    import fast_simplification
    import trimesh

    pv, pf = fast_simplification.simplify(mesh.vertices, mesh.faces, target_reduction=1 - faces / len(mesh.faces))
    proxy = trimesh.Trimesh(pv, pf, process=False)
    return proxy, max(0.05, 0.02 * float(np.sqrt(mesh.area / len(pf))))


def hidden_faces(mesh, mask, tilt_deg=35.0, max_rays=12000):
    """Region faces that look into the part itself: bores, holes, slots,
    pocket walls and the inside of a cup. A face is hidden when a ray along
    its normal hits the part and so do at least three of four rays tilted
    `tilt_deg` off it, so a wall that merely faces a handle a little way
    off still counts as outside. A big region casts from its largest faces and
    a scatter of the others; the rest take the answer of a near cast face that
    points their way, so a pocket's answer doesn't cross a wall. A face with no
    such neighbour casts its own rays, up to `max_rays` more, and past that it
    counts as outside."""
    every = np.flatnonzero(mask)
    out = np.zeros(len(mask), bool)
    if len(every) == 0:
        return out
    proxy, eps = ray_proxy(mesh)
    rays = _intersector(proxy)
    normals, centres = mesh.face_normals, mesh.triangles_center
    c, s_ = math.cos(math.radians(tilt_deg)), math.sin(math.radians(tilt_deg))

    def cast(idx):
        n = normals[idx]
        origins = centres[idx] + n * eps
        cand = np.flatnonzero(rays.intersects_any(origins, n))
        nc, oc = n[cand], origins[cand]
        e1 = np.cross(nc, np.where(np.abs(nc[:, [2]]) < 0.9, [[0, 0, 1.0]], [[1.0, 0, 0]]))
        e1 /= np.linalg.norm(e1, axis=1, keepdims=True)
        e2 = np.cross(nc, e1)
        hits = np.zeros(len(cand), int)
        for d in (e1, -e1, e2, -e2):
            hits += rays.intersects_any(oc, c * nc + s_ * d)
        return cand[hits >= 3]

    if len(every) <= max_rays:
        out[every[cast(every)]] = True
        return out
    by_area = every[np.argsort(-mesh.area_faces[every], kind="stable")]
    largest, others = by_area[: max_rays // 2], by_area[max_rays // 2 :]
    idx = np.concatenate([largest, np.random.default_rng(0).choice(others, max_rays - len(largest), replace=False)])
    out[idx[cast(idx)]] = True
    from scipy.spatial import cKDTree

    rest = np.setdiff1d(every, idx)
    _, near = cKDTree(centres[idx]).query(centres[rest], k=min(BORROW_FROM, len(idx)))
    near = near.reshape(len(rest), -1)
    aligned = np.einsum("ijk,ik->ij", normals[idx[near]], normals[rest]) > BORROW_FACING
    found = aligned.any(axis=1)
    pick = near[found, aligned[found].argmax(axis=1)]
    out[rest[found]] = out[idx[pick]]
    alone = rest[~found][:max_rays]
    out[alone[cast(alone)]] = True
    return out


def wall_thickness(mesh, points, normals, tilt_deg=35.0, max_rays=20000, max_tilted=6000, seed=0):
    """How much material lies behind each point: the shortest hit of a ray
    inward (against its normal) and of four rays tilted `tilt_deg` off it, so
    a dent beside a corner or another wall sees that wall too. At most
    `max_rays` points cast straight in and `max_tilted` at a slant; the
    others take their nearest cast point's value."""
    if len(points) == 0:
        return np.zeros(0)
    proxy, eps = ray_proxy(mesh)
    rays = _intersector(proxy)
    rng = np.random.default_rng(seed)
    c, s_ = math.cos(math.radians(tilt_deg)), math.sin(math.radians(tilt_deg))

    def cast(limit, tilted):
        pick = np.arange(len(points)) if len(points) <= limit else rng.choice(len(points), limit, replace=False)
        inward = -normals[pick]
        origins = points[pick] + inward * eps
        directions = [inward]
        if tilted:
            e1 = np.cross(inward, np.where(np.abs(inward[:, [2]]) < 0.9, [[0, 0, 1.0]], [[1.0, 0, 0]]))
            e1 /= np.linalg.norm(e1, axis=1, keepdims=True)
            e2 = np.cross(inward, e1)
            directions = [c * inward + s_ * e1, c * inward - s_ * e1, c * inward + s_ * e2, c * inward - s_ * e2]
        t = np.full(len(pick), np.inf)
        for direction in directions:
            locs, ray_idx, _ = rays.intersects_location(origins, direction, multiple_hits=False)
            if len(ray_idx):
                t[ray_idx] = np.minimum(t[ray_idx], np.linalg.norm(locs - origins[ray_idx], axis=1) + eps)
        if len(pick) == len(points):
            return t
        from scipy.spatial import cKDTree

        _, near = cKDTree(points[pick]).query(points)
        return t[near]

    return np.minimum(cast(max_rays, False), cast(max_tilted, True))


def small_patches(f, active, areas, crease_ids, min_area, cleared):
    """Active faces in a smooth patch (bounded by creases and plain faces) under `min_area`
    that shares an edge with a `cleared` face, so a small patch far from any other part keeps
    its texture. The biggest patch is never one of them."""
    from scipy.sparse.csgraph import connected_components

    _, eid = edges_of(f)
    n_edges = int(eid.max()) + 1
    order = np.argsort(eid.ravel(), kind="stable")
    count = np.bincount(eid.ravel(), minlength=n_edges)
    starts = np.concatenate([[0], np.cumsum(count)[:-1]])
    two = np.flatnonzero(count == 2)
    a, b = order[starts[two]] // 3, order[starts[two] + 1] // 3
    both = active[a] & active[b] & ~crease_ids[two]
    graph = coo_matrix((np.ones(both.sum()), (a[both], b[both])), shape=(len(f), len(f)))
    _, labels = connected_components(graph, directed=False)
    patch = np.bincount(labels, weights=areas * active)
    touches = np.zeros(len(patch), bool)
    touches[labels[a[active[a] & cleared[b]]]] = True
    touches[labels[b[active[b] & cleared[a]]]] = True
    keep = (patch >= min_area) | ~touches
    keep[np.argmax(patch)] = True
    return active & ~keep[labels]


def surface_points(vertices, faces, spacing, limit=1_000_000):
    """A mesh's vertices and random points on its faces, about `spacing` apart."""
    import trimesh

    mesh = trimesh.Trimesh(vertices, faces, process=False)
    count = int(min(mesh.area / spacing**2, limit))
    return np.vstack([mesh.vertices, trimesh.sample.sample_surface(mesh, count, seed=0)[0]])


def clearance(params) -> float:
    """How far from another part the texture stays: its depth, so it can't reach, and a gap."""
    return float(params["depth"]) + CLEARANCE_MM


def clear_faces(v, f, region, normals, areas, others, mm, min_patch, rules):
    """Region faces to leave as they are: those wholly within `mm` of another part, which
    therefore keep their exact mesh unless decimated, and the small patches their removal
    leaves. A face only partly close to one is subdivided first, and the pass clears its
    pieces. Painted strokes are what the user asked for, however small, so they stay."""
    idx = np.flatnonzero(region)
    corners = v[f[idx]].reshape(-1, 3)
    near = near_others(others, np.vstack([corners, v[f[idx]].mean(axis=1)]), mm)
    whole = near[: len(corners)].reshape(-1, 3).all(axis=1) & near[len(corners) :]
    out = np.zeros(len(region), bool)
    out[idx[whole]] = True
    if out.any() and not clay_region.has_strokes(rules):
        _, crease, _ = crease_edges(v, f, normals)
        out |= small_patches(f, region & ~out, areas, crease, min_patch, out)
    return out


def near_others(others, points, mm):
    """Which points lie within `mm` of another part, at rest or anywhere along its
    motion. `others` is [(vertices, faces, [4x4 pose in this part's frame, ...]), ...].
    Coarse cells are tried first, so a pose far from most of the part costs little.
    A distance to sampled points runs about 10 % over the true one at the sampling
    density, so this reaches that much further and almost never comes up short."""
    from scipy.spatial import cKDTree

    near = np.zeros(len(points), bool)
    spacing = mm / 4
    mm *= 1.1
    size = max(mm, 1.0)
    cells, which = np.unique(np.floor(points / size).astype(np.int64), axis=0, return_inverse=True)
    which = which.reshape(-1)
    centres = (cells + 0.5) * size
    reach = mm + size * math.sqrt(3) / 2
    for vertices, faces, poses in others:
        tree = cKDTree(surface_points(vertices, faces, spacing))
        for pose in poses:
            r, t = pose[:3, :3], pose[:3, 3]
            d, _ = tree.query((centres - t) @ r, distance_upper_bound=reach)
            todo = np.flatnonzero(np.isfinite(d)[which] & ~near)
            if len(todo):
                d, _ = tree.query((points[todo] - t) @ r, distance_upper_bound=mm)
                near[todo[np.isfinite(d)]] = True
    return near


# --- the whole pass -----------------------------------------------------------------


def texture(vertices, faces, tile: texture_tiles.Tile, params: dict, name: str = "it", progress=lambda s, x: None, neighbours=()):
    """Textures a closed mesh. `params` as the manifest's, resolved, with
    `scale` already in mm (> 0). `neighbours` are the parts to keep off, as near_others
    takes them. Returns a Result."""
    t0 = time.perf_counter()
    times = {}
    warnings = []
    import trimesh

    v, f, kept = weld(vertices, faces, kept=True)
    raw = (np.asarray(vertices, np.float64), np.asarray(faces, np.int64).reshape(-1, 3), kept)
    if open_edges(f):
        raise TextureError(f"{name} isn't closed: run repair first.")
    base = trimesh.Trimesh(v, f, process=False)
    normals, areas = clay_region.face_normals(v, f)

    progress("Choosing the surface", 0.08)
    try:
        # Painted strokes cover parts of faces: every face they touch is subdivided,
        # and the pieces outside the paint are left out after (the pass's `fine`).
        region = clay_region.select(raw[0], raw[1], params["region"], superset=True)[kept]
    except clay_region.RegionError as e:
        raise TextureError(f"The region is wrong: {e}.") from e
    hidden = np.zeros(len(f), bool)
    if params.get("outside_only", True):
        hidden = hidden_faces(base, region)
        region &= ~hidden
    if not region.any():
        raise TextureError(f"The region picks no faces of {name}: widen it (docs/PLUGINS.md 2.7).")
    # The projection reads the region as asked, so a part's pattern doesn't change when a
    # neighbour moves, and it matches what the panel says it picked.
    wanted = region.copy()
    if neighbours:
        progress("Keeping off other parts", 0.12)
        min_patch = MIN_PATCH_TILES * float(params["scale"]) ** 2 * tile.aspect
        region &= ~clear_faces(v, f, region, normals, areas, neighbours, clearance(params), min_patch, params["region"])
        if not region.any():
            raise TextureError(NO_ROOM.format(name=name))
    region_area = float(areas[region].sum())
    times["region_s"] = time.perf_counter() - t0

    projection, axis_name, axis, centre, radius, fallback = choose_projection(
        v, f, wanted, params["projection"], params["axis"])
    if projection == "sphere":
        lo, hi = v[f[wanted]].reshape(-1, 3).min(0), v[f[wanted]].reshape(-1, 3).max(0)
        centre = (lo + hi) / 2
        radius = float(np.linalg.norm(v[f[wanted]].reshape(-1, 3) - centre, axis=1).mean())

    scale = float(params["scale"])
    tile_w, tile_h = scale, scale * tile.aspect
    rotation = float(params.get("rotation", 0))
    around = 0
    if projection in ("cylinder", "sphere"):
        factor, rotation, around = seamless(2 * math.pi * radius, tile_w, tile_h, rotation)
        tile_w, tile_h = tile_w * factor, tile_h * factor
    outline = None
    if projection == "wrap":
        outline = outline_of(v, f, wanted, axis, min(0.05, tile_w / 64))
        if outline is None:
            projection = "triplanar"
            if params["projection"] == "wrap":
                warnings.append("No closed loop around the walls: blended from three sides instead.")
        else:
            factor, rotation, around = seamless(outline.length, tile_w, tile_h, rotation)
            tile_w, tile_h = tile_w * factor, tile_h * factor
    offset = tuple(float(x) for x in (params.get("offset") or (0, 0)))
    frame = Frame(projection, axis, centre, radius, tile_w, tile_h, rotation, around, fallback, outline, offset)

    depth = float(params["depth"])
    length = float(params["resolution"]) or max(MIN_RESOLUTION, min(tile_w / tile.detail, depth))
    length = max(length, MIN_RESOLUTION)
    budget = int(params["max_triangles"])
    others = int((~region).sum())
    estimate = region_area / (FACE_AREA * length**2) + others
    if estimate > budget:
        coarse = length * math.sqrt(estimate / (0.9 * budget))
        warnings.append(
            f"To stay under {budget:,} triangles the mesh is {coarse:.2f} mm fine instead of {length:.2f} mm; "
            f"raise max_triangles for a crisper texture."
        )
        length = coarse

    first_pass = wanted & ~region
    pass_ = _Pass(v, f, raw, region, areas, tile, frame, params, base, name, progress, times, neighbours, first_pass)
    out_v, out_f = pass_.run(length)
    decimated = False
    if len(out_f) > budget:
        progress("Decimating", 0.8)
        t1 = time.perf_counter()
        dv, df = decimate(out_v, out_f, budget)
        times["decimate_s"] = time.perf_counter() - t1
        if closed_and_manifold(dv, df, times):
            out_v, out_f, decimated = dv, df, True
        else:
            coarse = length * math.sqrt(len(out_f) / (0.9 * budget))
            warnings.append(
                f"To stay under {budget:,} triangles the mesh is {coarse:.2f} mm fine instead of {length:.2f} mm; "
                f"raise max_triangles for a crisper texture."
            )
            length = coarse
            out_v, out_f = pass_.run(length)

    progress("Checking", 0.9)
    if not closed_and_manifold(out_v, out_f, times):
        raise TextureError(f"The textured {name} came out open or not manifold; nothing changed.")
    if len(out_f) > budget:
        raise TextureError(f"{name} needs more than {budget:,} triangles: raise max_triangles or set a coarser resolution.")
    if pass_.clamped:
        warnings.append(
            f"The walls are thin in places: {pass_.clamped:,} points went in only 40% of the wall instead of the full depth."
        )
    times["total_s"] = time.perf_counter() - t0
    sf_count, rounds, iterations, clamped = pass_.faces, pass_.rounds, pass_.iterations, pass_.clamped
    textured_area = region_area - pass_.cleared

    stats = {
        "triangles_before": int(len(faces)),
        "triangles_subdivided": sf_count,
        "triangles_after": int(len(out_f)),
        "decimated": decimated,
        "resolution_mm": round(length, 3),
        "projection": projection,
        "axis": axis_name if projection in ("cylinder", "sphere", "planar", "wrap") else None,
        "tile_mm": [round(tile_w, 3), round(tile_h, 3)],
        "rotation_deg": round(rotation, 2),
        "tiles_around": around or None,
        "radius_mm": round(radius, 2) if projection in ("cylinder", "sphere") else None,
        "region_area_mm2": round(textured_area, 1),
        "region_fraction": round(textured_area / float(areas.sum()), 3),
        "hidden_faces": int(hidden.sum()),
        "kept_clear_mm2": round(float(areas[first_pass].sum()) + pass_.cleared, 1),
        "subdivision_rounds": rounds,
        "normal_smoothing": iterations,
        "clamped_points": clamped,
        "seconds": {k: round(x, 2) for k, x in times.items()},
    }
    return Result(out_v, out_f, stats, warnings, region)


class _Pass:
    """Subdivide, normals, fade, sample and displace at one resolution; run
    again at a coarser one when decimation can't be used."""

    def __init__(self, v, f, raw, region, areas, tile, frame, params, base, name, progress, times, neighbours, first_pass):
        # raw: the input's vertices and faces, and each welded face's index among them
        # first_pass: the faces clear_faces left out; `cleared` is the area this pass adds to them
        self.v, self.f, self.raw, self.region, self.areas = v, f, raw, region, areas
        self.tile, self.frame, self.params, self.base = tile, frame, params, base
        self.name, self.progress, self.times = name, progress, times
        self.neighbours, self.first_pass = neighbours, first_pass
        self.cleared = 0.0
        self.faces = self.rounds = self.iterations = self.clamped = 0

    def run(self, length):
        p, times, frame, tile = self.params, self.times, self.frame, self.tile
        self.progress("Subdividing", 0.2)
        t1 = time.perf_counter()
        try:
            sv, sf, sact, self.rounds, parent = subdivide(
                self.v, self.f, self.region, length, max_faces=max(4 * int(p["max_triangles"]), 4_000_000),
                parents=True)
        except TextureError:
            raise TextureError(
                f"{self.name} would need too many triangles at {length:.2f} mm: set a coarser resolution."
            ) from None
        if clay_region.has_strokes(p["region"]):
            rv, rf, kept = self.raw
            sact &= clay_region.fine(rv, rf, p["region"], sv, sf, kept[parent])
            if not sact.any():
                raise TextureError(f"The painted area misses {self.name}'s textured faces: paint it again.")
        self.faces = int(len(sf))
        times["subdivide_s"] = time.perf_counter() - t1
        beside = self.first_pass[parent]
        self.cleared = 0.0
        if self.neighbours:
            self.progress("Keeping off other parts", 0.35)
            t1 = time.perf_counter()
            keep = np.flatnonzero(sact)
            near = near_others(self.neighbours, sv[sf[keep]].mean(axis=1), clearance(p))
            self.cleared = float(clay_region.face_normals(sv, sf[keep[near]])[1].sum())
            sact[keep[near]] = False
            beside[keep[near]] = True
            times["keep_clear_s"] = time.perf_counter() - t1
            if not sact.any():
                raise TextureError(NO_ROOM.format(name=self.name))

        self.progress("Normals", 0.45)
        t1 = time.perf_counter()
        snormals, sareas = clay_region.face_normals(sv, sf)
        edges, crease, valley = crease_edges(sv, sf, snormals)
        # As in clear_faces, a painted stroke stays however small it is.
        if beside.any() and not clay_region.has_strokes(p["region"]):
            scraps = small_patches(sf, sact, sareas, crease, MIN_PATCH_TILES * frame.tile_w * frame.tile_h, beside)
            self.cleared += float(sareas[scraps].sum())
            sact = sact & ~scraps
        mean_edge = float(np.sqrt(np.mean(self.areas[self.region]) * 2))
        self.iterations = int(np.clip(round((mean_edge / length) ** 2 / 4), 2, 12))
        vn = vertex_normals(sv, sf, edges, crease, self.iterations)
        seeds = np.zeros(len(sv), bool)
        seeds[sf[~sact].ravel()] = True
        seeds[edges[crease].ravel()] = True
        w_fade = fade(sv, edges, seeds, float(p["edge_fade"]))
        # The two faces of a corner run into each other unless the texture eases off over
        # twice its depth from it: pushed out at an inside corner, pushed in at an outside one.
        out_share = {"out": 1.0, "in": 0.0, "both": 0.5}[p["direction"]]
        for corners, share in ((valley, out_share), (crease & ~valley, 1.0 - out_share)):
            reach = 2 * float(p["depth"]) * share
            if reach > float(p["edge_fade"]) and corners.any():
                near = np.zeros(len(sv), bool)
                near[edges[corners].ravel()] = True
                w_fade = np.minimum(w_fade, fade(sv, edges, near, reach))
        times["normals_s"] = time.perf_counter() - t1

        self.progress("Sampling the texture", 0.6)
        t1 = time.perf_counter()
        moving = np.flatnonzero(w_fade > 0)
        px_mm = tile.h.shape[1] / frame.tile_w
        # blurred to the vertex spacing (no aliasing), and by `smoothing` mm when asked
        sigma = math.hypot(0.5 * length, float(p.get("smoothing", 0))) * px_mm
        h = heights(sv[moving], vn[moving], frame, texture_tiles.blurred(tile.h, sigma))
        if p.get("invert"):
            h = 1 - h
        d = float(p["depth"]) * (h + {"out": 0.0, "in": -1.0, "both": -0.5}[p["direction"]])
        self.clamped = 0
        if p["direction"] != "out":
            inward = np.flatnonzero(d < 0)
            limit = -0.4 * wall_thickness(self.base, sv[moving[inward]], vn[moving[inward]])
            self.clamped = int(np.count_nonzero(d[inward] < limit))
            d[inward] = np.maximum(d[inward], limit)
        out_v = sv.copy()
        out_v[moving] += vn[moving] * (d * w_fade[moving])[:, None]
        times["displace_s"] = time.perf_counter() - t1
        return out_v, sf


def closed_and_manifold(v, f, times) -> bool:
    t1 = time.perf_counter()
    ok = open_edges(f) == 0 and manifold_ok(v, f)
    times["check_s"] = times.get("check_s", 0) + time.perf_counter() - t1
    return ok


def decimate(v, f, budget):
    """QEM decimation (fast-simplification) to the budget."""
    import fast_simplification

    ratio = 1 - budget / len(f)
    pv, pf = fast_simplification.simplify(v.astype(np.float64), f.astype(np.int64), target_reduction=float(ratio))
    return np.asarray(pv, np.float64), np.asarray(pf, np.int64)
