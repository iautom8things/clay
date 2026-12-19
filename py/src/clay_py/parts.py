"""The part engine (docs/PLUGINS.md 2.7, the `part` region rule): a crease-aware merge tree
over a mesh's faces, the Python twin of assets/js/viewer/parts.js.

`prepare` builds the tree once per rendered STL. Every node is one contiguous range of
`face_order`, so a part is a node and its faces are a slice; `refine` snaps a part's border
onto its crease, which is what a Colors stroke paints. The steps match the viewer's
operation for operation (float64 maths in the same order, the same quantised stable sort
and tie-breaks), so both give bit-identical trees and a part rule the user painted in the
viewer resolves to the same faces here. assets/viewer-test/parts-parity.mjs and
py/tests/test_parts_parity.py hold them to that. Vectorised numpy is used only where the
result doesn't depend on order; the order-dependent steps are plain loops.

A mesh is always in STL order: face i is STL facet i (`prepare_stl` loads with
process=False).
"""

from __future__ import annotations

import hashlib
import heapq
import math
from dataclasses import dataclass, field

import numpy as np

NATURAL = 0.75  # the natural level: a click takes the highest part below it
STEP = 1.25  # each resize stop is at least this much bigger than the last

PARAMS = dict(
    beta=0.4,  # convex creases count this much of a concave one
    scale=0.01,  # weights are curvature x (scale x bbox diagonal)
    rho=0.0033,  # smoothing radius as a share of the diagonal: passes = (rho / spacing)^2
    lam=0.3,  # leaves never grow across an edge weighing more than this
    min_frac=2e-5,  # leaves smaller than this share of the area always merge (dust)
    max_frac=6e-4,  # leaves never grow past this share of the area
    small=0.004,  # regions under this share of the area merge cheaper (x sqrt(area / small))
    short=0.5,  # + short x (sqrt(smaller area) / boundary length - r0) when positive
    r0=0.5,
    wmax=8.0,  # quantisation range of edge weights
    sharp=0.9,  # an edge whose normals differ by more than this (|n1 - n2|, ~54 deg) weighs at least that
)

RISE = 1e-6  # a parent stands at least this much above its children
MIN_LENGTH = 1e-12  # a boundary shorter than this counts as this long
PASSES_MAX = 8
MIRROR_SAMPLES = 2000
MIRROR_MAX = 0.01  # share of the diagonal: the median mirrored centroid's distance
FAR_MM = 1.0  # a rule's point may sit this far off the surface, or 1 % of the diagonal
FAR_SHARE = 0.01
RESCALE = 0.01  # part_mm2 off by more than this share: try the point rescaled
SAME_POINT = 1e-6  # mm: the stored face wins when it is this close to the nearest
REACH = 0.75  # refine() takes faces this many leaves across (at most) from a part's border
CHUNK = 200_000  # faces per closest-point batch


@dataclass(eq=False)
class Tree:
    """The prepared mesh. Per face: leaf, face_order, face_area, cen (F x 3), tw (3F
    half-edge twins), hrank (3F: each half-edge's edge's place in crease order, refine()'s,
    -1 for none). Per place in that order: rh (the lower face's half-edge). Per node: parent, left, right,
    lo, hi, height, area. Per leaf: leafpos, leaf_start and rim_start (n + 1), over
    face_order and rim_order (the faces on their leaf's border). Leaves are nodes 0..n-1;
    `root` is the top. `band` is refine()'s reach in face hops."""

    F: int
    E: int
    n: int
    N: int
    root: int
    passes: int
    band: int
    diag: float
    total: float
    bbox: np.ndarray
    leaf: np.ndarray
    face_area: np.ndarray
    cen: np.ndarray
    tw: np.ndarray
    hrank: np.ndarray
    rh: np.ndarray
    parent: np.ndarray
    left: np.ndarray
    right: np.ndarray
    height: np.ndarray
    area: np.ndarray
    lo: np.ndarray
    hi: np.ndarray
    leafpos: np.ndarray
    face_order: np.ndarray
    leaf_start: np.ndarray
    rim_order: np.ndarray
    rim_start: np.ndarray
    triangles: np.ndarray = field(repr=False)
    sha256: str | None = None


def prepare_stl(path) -> Tree:
    """The tree of an STL file, faces in file order, with the file's sha256."""
    import trimesh

    with open(path, "rb") as fh:
        sha = hashlib.sha256(fh.read()).hexdigest()
    mesh = trimesh.load(path, force="mesh", process=False)
    tree = prepare(mesh.triangles)
    tree.sha256 = sha
    return tree


def prepare(triangles, params=None) -> Tree:
    """The part tree of a (F, 3, 3) triangle array in STL order. Coordinates are taken as
    float32, as the STL (and the viewer) holds them."""
    P = dict(PARAMS, **(params or {}))
    pos = np.ascontiguousarray(np.asarray(triangles, dtype=np.float32).reshape(-1, 9))
    F = len(pos)
    if F == 0:
        raise ValueError("The mesh has no faces.")

    ids, verts = _weld(pos)
    tw = _twins(ids)
    adj = np.where(tw >= 0, tw // 3, -1)
    p = pos.astype(np.float64)
    nrm, face_area, cen = _geometry(p)
    flip = _orient(ids, tw, face_area)
    nrm = np.where(flip[:, None] == 1, -nrm, nrm)
    corners = p.reshape(-1, 3)
    mn, mx = corners.min(0), corners.max(0)
    d = mx - mn
    diag = math.sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2])
    L = P["scale"] * diag

    # Edges: face pairs f < g, ordered by (f, g) so a face's winding doesn't change the
    # order, and the signed curvature across each: positive (concave) when the normals turn
    # towards each other.
    h = np.arange(3 * F)
    f_of = h // 3
    keep = adj > f_of
    eh, ef, eg = h[keep], f_of[keep], adj[keep]
    o = np.lexsort((eg, ef))
    eh, ef, eg = eh[o], ef[o], eg[o]
    E = len(eh)
    k_of = eh - 3 * ef
    va, vb = ids[ef, k_of], ids[ef, (k_of + 1) % 3]
    lx, ly, lz = verts[va, 0] - verts[vb, 0], verts[va, 1] - verts[vb, 1], verts[va, 2] - verts[vb, 2]
    elen = np.sqrt(lx * lx + ly * ly + lz * lz)
    dx, dy, dz = cen[eg, 0] - cen[ef, 0], cen[eg, 1] - cen[ef, 1], cen[eg, 2] - cen[ef, 2]
    hd = np.sqrt(dx * dx + dy * dy + dz * dz)
    mx_, my_, mz_ = nrm[ef, 0] - nrm[eg, 0], nrm[ef, 1] - nrm[eg, 1], nrm[ef, 2] - nrm[eg, 2]
    theta = np.sqrt(mx_ * mx_ + my_ * my_ + mz_ * mz_)
    sigma = dx * mx_ + dy * my_ + dz * mz_
    signed = np.where(sigma > 0, theta, -theta)
    with np.errstate(divide="ignore", invalid="ignore"):
        kap = np.where(hd > 0, signed / np.where(hd > 0, hd, 1.0), 0.0)
    # Each face's edges, ascending (-1 for none), and the face across each.
    eidx = np.full(3 * F, -1, np.int64)
    eidx[eh] = np.arange(E)
    eidx[tw[eh]] = np.arange(E)
    fe = np.sort(eidx.reshape(F, 3), axis=1)
    fs = np.where(fe >= 0, fe, 0)
    own = np.arange(F)[:, None]
    fn = np.where(fe < 0, -1, np.where(ef[fs] == own, eg[fs], ef[fs])) if E else np.full((F, 3), -1)

    # Curvature per face: the length-weighted mean of its edges', smoothed over one-rings at
    # a fixed physical radius, so a finer mesh takes more passes.
    num = np.zeros(F)
    den = np.zeros(F)
    for kk in range(3):
        if not E:
            break
        ok = fe[:, kk] >= 0
        es = fs[:, kk]
        num = num + np.where(ok, kap[es] * elen[es], 0.0)
        den = den + np.where(ok, elen[es], 0.0)
    kf = np.where(den > 0, num / np.where(den > 0, den, 1.0), 0.0)
    passes = 1
    spacing = 0.0
    if E:
        spacing = _seqsum(hd) / E
        x = P["rho"] * diag / spacing if spacing > 0 else 1.0
        passes = int(min(PASSES_MAX, max(1.0, math.floor(x * x + 0.5))))
    for _ in range(passes):
        s = kf.copy()
        c = np.ones(F)
        for kk in range(3):
            g = fn[:, kk]
            ok = g >= 0
            s = s + np.where(ok, kf[np.where(ok, g, 0)], 0.0)
            c = c + np.where(ok, 1.0, 0.0)
        kf = s / c

    # Edge weights: concave crease strength (a convex one counts beta of it); a sharp (CAD)
    # edge weighs at least its normal turn. Quantised, then a stable sort.
    wm = (kf[ef] + kf[eg]) / 2 * L
    w = np.where(wm > 0, wm, -P["beta"] * wm)
    w = np.where(theta > P["sharp"], np.maximum(w, theta), w)
    q = np.floor(np.minimum(w, P["wmax"]) * (4294967295.0 / P["wmax"])).astype(np.int64)
    order = np.argsort(q, kind="stable")
    # refine()'s order: edges by their crease alone, the turn of the normals across each (a
    # convex one counts beta of it), unsmoothed. The smoothing that steadies the tree blurs a
    # lip next to a groove, a shoe's collar say, to nothing. hrank is each half-edge's edge's
    # place in it, rh the lower face's half-edge at each place.
    crease = np.where(sigma > 0, theta, P["beta"] * theta)
    cq = np.floor(np.minimum(crease, P["wmax"]) * (4294967295.0 / P["wmax"])).astype(np.int64)
    rh = eh[np.argsort(cq, kind="stable")]
    hrank = np.full(3 * F, -1, np.int64)
    hrank[rh] = np.arange(E)
    hrank[tw[rh]] = np.arange(E)
    total = _seqsum(face_area)

    leaf, n = _leaves(F, ids, tw, ef, eg, w, order, face_area, total, P)

    # Leaf adjacency: boundary length and length x weight per pair of leaves.
    la, lb = leaf[ef].tolist(), leaf[eg].tolist()
    el, wl = elen.tolist(), w.tolist()
    rag = {}
    for e in range(E):
        a, b = la[e], lb[e]
        if a == b:
            continue
        if a > b:
            a, b = b, a
        key = a * n + b
        cur = rag.get(key)
        if cur is None:
            rag[key] = [el[e], el[e] * wl[e]]
        else:
            cur[0] = cur[0] + el[e]
            cur[1] = cur[1] + el[e] * wl[e]
    leaf_area = [0.0] * n
    al = face_area.tolist()
    ll = leaf.tolist()
    for f in range(F):
        leaf_area[ll[f]] = leaf_area[ll[f]] + al[f]

    tree = _agglomerate(n, rag, leaf_area, total, P)
    lay = _layout(n, tree, leaf)
    rim = _rims(n, leaf, lay["leafpos"], tw)
    # refine()'s reach in face hops.
    band = max(1, math.floor(REACH * math.sqrt(P["max_frac"] * total) / spacing + 0.5)) if spacing > 0 else 1
    return Tree(
        F=F, E=E, n=n, passes=passes, band=band, diag=diag, total=total, bbox=np.array([mn, mx]),
        leaf=leaf.astype(np.int32), face_area=face_area, cen=cen, tw=tw.astype(np.int32),
        hrank=hrank.astype(np.int32), rh=rh.astype(np.int32), triangles=pos.reshape(-1, 3, 3), **tree, **lay, **rim,
    )  # fmt: skip


def _weld(pos):
    """Vertex ids by first appearance of each position on a 1e-4 mm grid, and the position
    of each id's first corner."""
    p = pos.reshape(-1, 3)
    bits = np.ascontiguousarray(np.floor(p.astype(np.float64) * 1e4 + 0.5).astype(np.int32))
    key = bits.view(np.dtype((np.void, 12))).ravel()
    _, first, inv = np.unique(key, return_index=True, return_inverse=True)
    order = np.argsort(first, kind="stable")
    rank = np.empty_like(order)
    rank[order] = np.arange(len(order))
    ids = rank[inv.ravel()].reshape(-1, 3).astype(np.int64)
    verts = p[first[order]].astype(np.float64)
    return ids, verts


def _twins(ids):
    """Half-edge 3f + k runs from corner k to k + 1 of face f. An edge with exactly two
    half-edges pairs them; open, degenerate and non-manifold edges get -1."""
    nv = int(ids.max()) + 1
    b = np.roll(ids, -1, axis=1)
    lo = np.minimum(ids, b).ravel()
    hi = np.maximum(ids, b).ravel()
    key = lo * nv + hi
    key[lo == hi] = -1
    order = np.argsort(key, kind="stable")
    ks = key[order]
    starts = np.flatnonzero(np.r_[True, ks[1:] != ks[:-1]])
    counts = np.diff(np.r_[starts, len(ks)])
    tw = np.full(len(key), -1, np.int64)
    two = starts[(counts == 2) & (ks[starts] >= 0)]
    h1, h2 = order[two], order[two + 1]
    tw[h1] = h2
    tw[h2] = h1
    return tw


def _geometry(p):
    ax, ay, az, bx, by, bz, cx, cy, cz = (p[:, i] for i in range(9))
    e1x, e1y, e1z = bx - ax, by - ay, bz - az
    e2x, e2y, e2z = cx - ax, cy - ay, cz - az
    nx = e1y * e2z - e1z * e2y
    ny = e1z * e2x - e1x * e2z
    nz = e1x * e2y - e1y * e2x
    ln = np.sqrt(nx * nx + ny * ny + nz * nz)
    safe = np.where(ln > 0, ln, 1.0)
    nrm = np.stack([np.where(ln > 0, nx / safe, 0.0), np.where(ln > 0, ny / safe, 0.0), np.where(ln > 0, nz / safe, 0.0)], 1)
    cen = np.stack([(ax + bx + cx) / 3, (ay + by + cy) / 3, (az + bz + cz) / 3], 1)
    return nrm, ln / 2, cen


def _orient(ids, tw, area):
    """1 per face that flips to agree with its neighbours: a BFS over the twins (a twin
    running the same way means the neighbour is flipped); each connected component keeps
    the orientation that covers more of it."""
    F = len(ids)
    flat = ids.ravel()
    paired = tw >= 0
    # Per half-edge: the face across it, and 1 when its twin runs the same way.
    nb = np.where(paired, tw // 3, -1).tolist()
    turn = (paired & (flat == flat[np.where(paired, tw, 0)])).astype(np.int8).tolist()
    al = area.tolist()
    flip = [0] * F
    seen = [False] * F
    for root in range(F):
        if seen[root]:
            continue
        seen[root] = True
        queue = [root]
        i = 0
        a0 = a1 = 0.0
        while i < len(queue):
            f = queue[i]
            i += 1
            ff = flip[f]
            if ff:
                a1 = a1 + al[f]
            else:
                a0 = a0 + al[f]
            for h in (3 * f, 3 * f + 1, 3 * f + 2):
                g = nb[h]
                if g < 0 or seen[g]:
                    continue
                seen[g] = True
                flip[g] = ff ^ turn[h]
                queue.append(g)
        if a1 > a0:
            for f in queue:
                flip[f] ^= 1
    return np.array(flip, np.int8)


def _leaves(F, ids, tw, ef, eg, w, order, face_area, total, P):
    """A capped Kruskal flood: regions grow across edges lighter than lam up to max_frac of
    the area; dust (under min_frac) always joins. Leaves are numbered by first face."""
    parent = list(range(F))
    size = face_area.tolist()
    lam, amin, amax = P["lam"], P["min_frac"] * total, P["max_frac"] * total

    def find(x):
        r = x
        while parent[r] != r:
            r = parent[r]
        while parent[x] != r:
            parent[x], x = r, parent[x]
        return r

    for a, b, light in zip(ef[order].tolist(), eg[order].tolist(), (w[order] <= lam).tolist()):
        if parent[a] != a:
            a = find(a)
        if parent[b] != b:
            b = find(b)
        if a == b:
            continue
        sa, sb = size[a], size[b]
        if (light and sa + sb <= amax) or sa < amin or sb < amin:
            if sa < sb or (sa == sb and a > b):
                a, b = b, a
            parent[b] = a
            size[a] = sa + sb
    # A face with no paired edge (a duplicate, a sliver on a non-manifold edge) joins the
    # leaf of the first paired face sharing one of its corners.
    orphan = (tw.reshape(-1, 3) < 0).all(axis=1)
    if orphan.any():
        paired = np.flatnonzero(~orphan)
        corners = ids.reshape(-1, 3)
        v, at = np.unique(corners[paired].ravel(), return_index=True)
        first = np.full(int(ids.max()) + 1, -1)
        first[v] = paired[at // 3]
        for f in np.flatnonzero(orphan).tolist():
            for g in first[corners[f]].tolist():
                if g >= 0:
                    a, b = find(g), find(f)
                    if a != b:
                        parent[b] = a
                        size[a] = size[a] + size[b]
                    break
    # Every face's root, by pointer jumping.
    roots = np.array(parent)
    while not np.array_equal(up := roots[roots], roots):
        roots = up
    _, first_face, inv = np.unique(roots, return_index=True, return_inverse=True)
    rank = np.empty(len(first_face), np.int64)
    rank[np.argsort(first_face, kind="stable")] = np.arange(len(first_face))
    return rank[inv.ravel()], len(first_face)


def _seqsum(a) -> float:
    """A left-to-right sum, as the viewer's loop adds (numpy's sum is pairwise)."""
    return float(np.cumsum(a)[-1]) if len(a) else 0.0


def _merge_cost(blen, bsum, aa, ab, small, short, r0):
    """The mean crease weight along a boundary; a small region merges cheaper, and a
    boundary short for the smaller side's size (a neck) dearer."""
    lo = min(aa, ab)
    length = blen if blen > MIN_LENGTH else MIN_LENGTH
    m = bsum / length
    s = lo / small
    if s < 1.0:
        m = m * math.sqrt(s)
    r = math.sqrt(lo) / length - r0
    if r > 0.0:
        m = m + short * r
    return m


def _agglomerate(n, rag, leaf_area, total, P):
    """Average linkage over the leaf adjacency, cheapest boundary first. Heights strictly
    rise up the tree, so "the highest ancestor at or below a level" is one node and areas
    along a chain strictly rise too. Separate bodies are chained under virtual roots."""
    small = P["small"] * total
    sh, r0 = P["short"], P["r0"]
    N = max(1, 2 * n - 1)
    nb = [dict() for _ in range(n)]
    for key, (length, s) in rag.items():
        a, b = divmod(key, n)
        nb[a][b] = [length, s]
        nb[b][a] = [length, s]
    area = leaf_area + [0.0] * (N - n)
    height = [0.0] * N
    left = [-1] * N
    right = [-1] * N
    parent = [-1] * N
    alive = [True] * n + [False] * (N - n)
    heap = []
    for key, (length, s) in rag.items():
        a, b = divmod(key, n)
        heap.append((_merge_cost(length, s, area[a], area[b], small, sh, r0), a, b))
    heapq.heapify(heap)
    nxt = n
    while heap:
        c, a, b = heapq.heappop(heap)
        if not (alive[a] and alive[b]):
            continue
        t = nxt
        nxt += 1
        height[t] = max(c, height[a] + RISE, height[b] + RISE)
        left[t], right[t] = a, b
        parent[a] = parent[b] = t
        alive[a] = alive[b] = False
        alive[t] = True
        area[t] = area[a] + area[b]
        m = {}
        for x in (a, b):
            for y, (length, s) in nb[x].items():
                if y == a or y == b:
                    continue
                cur = m.get(y)
                m[y] = [length, s] if cur is None else [cur[0] + length, cur[1] + s]
                del nb[y][x]
        nb.append(m)
        for y, (length, s) in m.items():
            nb[y][t] = [length, s]
            cost = _merge_cost(length, s, area[t], area[y], small, sh, r0)
            heapq.heappush(heap, (cost, y, t) if y < t else (cost, t, y))
        nb[a] = nb[b] = None
    roots = [i for i in range(nxt) if alive[i]]
    top = max(height[:nxt]) if nxt > n else 0.0
    head = 0
    while len(roots) - head > 1:
        a, b = roots[head], roots[head + 1]
        head += 2
        t = nxt
        nxt += 1
        height[t] = max(top + 1.0, height[a] + RISE, height[b] + RISE)
        left[t], right[t] = a, b
        parent[a] = parent[b] = t
        area[t] = area[a] + area[b]
        roots.append(t)
    cut = slice(0, nxt)
    return dict(
        N=nxt, root=roots[-1], height=np.array(height[cut]), area=np.array(area[cut]),
        left=np.array(left[cut], np.int32), right=np.array(right[cut], np.int32), parent=np.array(parent[cut], np.int32),
    )  # fmt: skip


def _layout(n, tree, leaf):
    """A depth-first leaf order, so each node's leaves, and so its faces, are one range."""
    N, left, right = tree["N"], tree["left"].tolist(), tree["right"].tolist()
    lo = [0] * N
    hi = [0] * N
    leafpos = [0] * n
    at = 0
    stack = [(tree["root"], 0)]
    while stack:
        v, st = stack.pop()
        if v < n:
            lo[v] = at
            leafpos[v] = at
            at += 1
            hi[v] = at
            continue
        if st == 0:
            lo[v] = at
            stack.append((v, 1))
            stack.append((right[v], 0))
            stack.append((left[v], 0))
        else:
            hi[v] = at
    leafpos = np.array(leafpos, np.int32)
    lp = leafpos[leaf]
    face_order = np.argsort(lp, kind="stable").astype(np.int32)
    leaf_start = np.r_[0, np.cumsum(np.bincount(lp, minlength=n))].astype(np.int32)
    return dict(lo=np.array(lo, np.int32), hi=np.array(hi, np.int32), leafpos=leafpos, face_order=face_order, leaf_start=leaf_start)


def _rims(n, leaf, leafpos, tw):
    """The faces on their leaf's border, in leaf order as face_order: a node's border runs
    through rim_order[rim_start[lo] : rim_start[hi]]."""
    across = np.where(tw >= 0, leaf[np.maximum(tw, 0) // 3], -1).reshape(-1, 3)
    on = np.flatnonzero(((across >= 0) & (across != leaf[:, None])).any(axis=1))
    lp = leafpos[leaf[on]]
    rim_order = on[np.argsort(lp, kind="stable")].astype(np.int32)
    rim_start = np.r_[0, np.cumsum(np.bincount(lp, minlength=n))].astype(np.int32)
    return dict(rim_order=rim_order, rim_start=rim_start)


# --- walking the tree --------------------------------------------------------------------


def _chain(tree, leaf):
    v = int(leaf)
    while v >= 0:
        yield v
        v = int(tree.parent[v])


def _climb(tree, leaf, cap):
    best = int(leaf)
    v = int(tree.parent[best])
    while v >= 0 and tree.height[v] <= cap:
        best = v
        v = int(tree.parent[v])
    return best


def _holds(tree, v, p) -> bool:
    return bool(tree.lo[v] <= p < tree.hi[v])


def natural(tree: Tree, face: int, cap: float = NATURAL) -> int:
    """The highest ancestor of the face's leaf at or below `cap`: the part a click takes."""
    return _climb(tree, tree.leaf[face], cap)


def face_range(tree: Tree, node: int) -> tuple[int, int]:
    """The node's faces as [start, end) into tree.face_order."""
    return int(tree.leaf_start[tree.lo[node]]), int(tree.leaf_start[tree.hi[node]])


def faces(tree: Tree, node: int) -> np.ndarray:
    a, b = face_range(tree, node)
    return tree.face_order[a:b]


def region(tree: Tree, strokes, face: int, key, cap: float = NATURAL) -> int:
    """The node a click on `face` with `key` takes, given the strokes so far ({node, face,
    key}): parts.js region(). The highest ancestor of its leaf at or below `cap`, unless that
    is exactly another key's stroke: then its child under the cursor."""
    leaf = int(tree.leaf[face])
    D = _climb(tree, leaf, cap)
    if D == leaf or not any(s["key"] != key and s["node"] == D for s in strokes):
        return D
    v = leaf
    while tree.parent[v] != D:
        v = int(tree.parent[v])
    return v


def stops(tree: Tree, face: int, strokes=(), key=None, cap: float = NATURAL) -> list[int]:
    """The resize ladder at a face, smallest first, through the part a click takes now and
    up to the whole mesh: parts.js stops()."""
    at = region(tree, strokes, face, key, cap)
    below = []
    for v in _chain(tree, tree.leaf[face]):
        if v == at:
            break
        below.append(v)
    out = []
    last = tree.area[at]
    for v in reversed(below):
        if tree.area[v] * STEP > last:
            continue
        out.append(v)
        last = tree.area[v]
    out.reverse()
    out.append(at)
    for v in list(_chain(tree, at))[1:]:
        if tree.area[v] >= STEP * tree.area[out[-1]]:
            out.append(v)
    return out


def layers(tree: Tree, nodes) -> list[int]:
    """The order strokes on `nodes` paint in: the biggest part first, equal parts in their
    order, so smaller strokes sit on top: parts.js layers()."""
    return sorted(range(len(nodes)), key=lambda i: -float(tree.area[nodes[i]]))


# --- part rules (docs/PLUGINS.md 2.7) ------------------------------------------------------


def _round4(x) -> float:
    return math.floor(float(x) * 1e4 + 0.5) / 1e4


def describe(tree: Tree, node: int, face: int, point, sha: str | None = None) -> dict:
    """The part rule for `node`, clicked at `point` on `face`, on the render `sha`."""
    rule = {"at": [_round4(x) for x in point], "face": int(face), "area_mm2": float(tree.area[node]), "part_mm2": float(tree.total)}
    if sha:
        rule["stl_sha256"] = sha
    return rule


def _nearest_area(tree, leaf, target):
    """The ancestor of `leaf` whose area is nearest `target` by ratio; ties go to the lower node."""
    best, bd = int(leaf), math.inf
    for v in _chain(tree, leaf):
        a = float(tree.area[v])
        d = abs(math.log(a / target)) if a > 0 else math.inf
        if d < bd:
            bd, best = d, v
    return best


def _positive(x) -> bool:
    return isinstance(x, (int, float)) and not isinstance(x, bool) and x > 0


def _point(at):
    try:
        p = [float(x) for x in at]
    except (TypeError, ValueError):
        p = []
    if len(p) != 3 or not all(math.isfinite(x) for x in p):
        raise ValueError(f"A part rule's at is a point [x, y, z], not {at!r}.")
    return np.array(p)


def resolve(tree: Tree, rule: dict, sha: str | None = None) -> int:
    """A part rule back to its node: parts.js resolve(). On the render it was made on its
    face's chain holds a node of exactly its area; elsewhere the face nearest `at` and the
    area by ratio, following a uniform rescale. Raises ValueError when `at` is off the
    surface by more than max(1 mm, 1 % of the diagonal)."""
    return follow(tree, rule, sha)[0]


def follow(tree: Tree, rule: dict, sha: str | None = None) -> tuple[int, dict]:
    """resolve(), and the rule rewritten for this render: its face, the point on the surface,
    the node's area and the part's, and this render's hash. On the render it was made on
    the rewrite equals the rule."""
    sha = sha or tree.sha256
    at = _point(rule.get("at"))
    face = rule.get("face")
    valid = isinstance(face, (int, np.integer)) and not isinstance(face, bool) and 0 <= face < tree.F
    scale = 1.0
    if sha and rule.get("stl_sha256") == sha and valid:
        f, point = int(face), at
    else:
        far = max(FAR_MM, FAR_SHARE * tree.diag)
        part = rule.get("part_mm2")
        ratio = tree.total / part if _positive(part) else 1.0
        f, point, d = closest(tree, at)
        if abs(ratio - 1) > RESCALE:
            s = math.sqrt(ratio)
            mn, mx = tree.bbox
            for c in (np.zeros(3), (mn + mx) / 2):
                g, q, e = closest(tree, c + (at - c) * s)
                if e < d:
                    f, point, d, scale = g, q, e, ratio
        if not d <= far:
            raise ValueError(f"The part's point is {d:.1f} mm from the surface: paint it again.")
        if scale == 1.0 and valid and math.sqrt(_distances(tree.triangles[face : face + 1], at)[0][0]) <= d + SAME_POINT:
            f = int(face)
    area = rule.get("area_mm2")
    if _positive(area):
        node = _nearest_area(tree, tree.leaf[f], float(area) * scale)
    else:
        node = natural(tree, f)
    return node, describe(tree, node, f, point, sha)


def replay(tree: Tree, items, refine=False) -> np.ndarray:
    """Each face's owner among `items` ({rule, key}): the item's index, or -1. Items paint
    in layers() order, so smaller parts sit on top. With `refine` each part's border is
    snapped to its crease (refine()), keeping the item's own face, and parts of one key stay
    joined."""
    owner = np.full(tree.F, -1, np.int32)
    placed = [follow(tree, item["rule"]) for item in items]
    for i in layers(tree, [node for node, _ in placed]):
        node, rule = placed[i]
        key = items[i].get("key")
        same = [] if key is None else [n for j, (n, _) in enumerate(placed) if j != i and items[j].get("key") == key]
        owner[_refine(tree, node, keep=[rule["face"]], same=same) if refine else faces(tree, node)] = i
    return owner


# --- a part's border on its crease -----------------------------------------------------------

IN, OUT, ALIKE = 1, 2, 3


def refine(tree: Tree, node: int, keep=(), same=()) -> np.ndarray:
    """The node's faces with its border snapped to the creases: parts.js refine(). Faces
    within reach of the border, on each side, are taken again by the minimax rule (a seeded
    watershed) from the faces further in and out, joining across edges in order of their
    crease (hrank). The reach is tree.band hops, or less than half the depth of a side
    thinner than that; a piece of either side wholly within reach (a hole in the part, say)
    keeps all its faces. Faces within reach in `keep` (a stroke's own face) are inner seeds
    too. The nodes in `same` (parts painted alike) that lie outside this one are no border:
    their faces next to the band are seeds of their own, and a face they take stays as it
    was, so two parts of one colour stay joined and neither takes the other's faces. A face
    no seed reaches stays as it was too. Returns the kept faces in face_order order, then the
    gained ones ascending."""
    from scipy import sparse
    from scipy.sparse.csgraph import connected_components

    a, b = face_range(tree, node)
    vlo, vhi = int(tree.lo[node]), int(tree.hi[node])
    tw = tree.tw
    lp = tree.leafpos[tree.leaf]
    inside = (lp >= vlo) & (lp < vhi)
    alike = np.zeros(tree.F, bool)
    for v in same:
        lo, hi = int(tree.lo[v]), int(tree.hi[v])
        if hi <= vlo or lo >= vhi:
            alike |= (lp >= lo) & (lp < hi)
    part = inside | alike
    hop = np.arange(3)

    def across(fs):
        h = (3 * fs[:, None] + hop).ravel()
        t = tw[h]
        ok = t >= 0
        return h[ok], np.repeat(fs, 3)[ok], t[ok] // 3

    # The faces by hop level from the border, both sides at once.
    _, f, g = across(tree.rim_order[tree.rim_start[vlo] : tree.rim_start[vhi]])
    cross = ~part[g]
    front = np.unique(np.r_[f[cross], g[cross]])
    if not len(front):
        return tree.face_order[a:b].copy()
    level = np.full(tree.F, -1, np.int32)
    level[front] = 0
    seen, walked = [front], [front]
    for d in range(tree.band + 1):
        _, f, g = across(front)
        front = np.unique(g[(level[g] < 0) & (part[g] == part[f]) & ~alike[g]])
        if not len(front):
            break
        level[front] = d + 1
        seen.append(front)
        if d < tree.band:
            walked.append(front)
    # The faces of parts alike next to the walked ones: seeds of their own past the band.
    _, f, g = across(np.concatenate(walked))
    seeds = np.unique(g[alike[g] & (level[g] < 0)])
    level[seeds] = tree.band + 1
    near = np.concatenate([*seen, seeds])
    side = np.where(inside[near], IN, np.where(alike[near], ALIKE, OUT))
    lv = level[near]
    reach = tree.band
    for s in (IN, OUT):
        last = int(lv[side == s].max())
        if last <= tree.band:
            reach = min(reach, (last - 1) // 2)
    if reach < 0:
        return tree.face_order[a:b].copy()
    m = len(near)
    local = np.full(tree.F, -1, np.int64)
    local[near] = np.arange(m)
    # Faces within reach are free, but for a piece of a side that lies wholly within it.
    _, f, g = across(near)
    f, g = local[f], local[g]
    ok = g >= 0
    ok[ok] = side[f[ok]] == side[g[ok]]
    graph = sparse.coo_matrix((np.ones(int(ok.sum())), (f[ok], g[ok])), shape=(m, m))
    _, piece = connected_components(graph, directed=False)
    top = np.full(piece.max() + 1, -1)
    np.maximum.at(top, piece, lv)
    loose = (lv <= reach) & (top[piece] > reach)
    free = np.zeros(tree.F, bool)
    free[near[loose]] = True

    # The edges near the border (at least one end free), in order of their crease.
    h, f, g = across(near[loose])
    ok = (level[g] >= 0) & ~((g < f) & free[g])
    ranks = np.sort(tree.hrank[h[ok]])
    ranks = ranks[ranks >= 0]
    hs = tree.rh[ranks]
    xs, ys = local[hs // 3].tolist(), local[tw[hs] // 3].tolist()
    lab = np.where(loose, 0, side)
    u = local[np.asarray(keep, np.int64)]
    u = u[u >= 0]
    lab[u[lab[u] == 0]] = IN
    lab = lab.tolist()
    uf = list(range(m))
    for x, y in zip(xs, ys):
        while uf[x] != x:
            uf[x] = uf[uf[x]]
            x = uf[x]
        while uf[y] != y:
            uf[y] = uf[uf[y]]
            y = uf[y]
        if x == y:
            continue
        lx, ly = lab[x], lab[y]
        if lx and ly and lx != ly:
            continue
        uf[y] = x
        if not lx:
            lab[x] = ly
    got = []
    for u in range(m):
        x = u
        while uf[x] != x:
            x = uf[x]
        got.append(lab[x])
    got = np.array(got)
    moved = ((side == IN) & (got == OUT)) | ((side == OUT) & (got == IN))
    drop = np.zeros(tree.F, bool)
    drop[near[moved & (side == IN)]] = True
    own = tree.face_order[a:b]
    return np.r_[own[~drop[own]], np.sort(near[moved & (side == OUT)])].astype(np.int32)


_refine = refine  # replay()'s `refine` argument hides the function


# --- the surface near a point ---------------------------------------------------------------


def _distances(tri, p):
    """Squared distance from p to each triangle and the closest points (Ericson's regions),
    in parts.js closestOnFace's arithmetic and order."""
    t = np.asarray(tri, dtype=np.float64)
    a, b, c = t[:, 0], t[:, 1], t[:, 2]
    px, py, pz = (float(x) for x in p)
    ax, ay, az = a[:, 0], a[:, 1], a[:, 2]
    bx, by, bz = b[:, 0], b[:, 1], b[:, 2]
    cx, cy, cz = c[:, 0], c[:, 1], c[:, 2]
    abx, aby, abz = bx - ax, by - ay, bz - az
    acx, acy, acz = cx - ax, cy - ay, cz - az
    apx, apy, apz = px - ax, py - ay, pz - az
    d1 = abx * apx + aby * apy + abz * apz
    d2 = acx * apx + acy * apy + acz * apz
    bpx, bpy, bpz = px - bx, py - by, pz - bz
    d3 = abx * bpx + aby * bpy + abz * bpz
    d4 = acx * bpx + acy * bpy + acz * bpz
    cpx, cpy, cpz = px - cx, py - cy, pz - cz
    d5 = abx * cpx + aby * cpy + abz * cpz
    d6 = acx * cpx + acy * cpy + acz * cpz
    vc = d1 * d4 - d3 * d2
    vb = d5 * d2 - d1 * d6
    va = d3 * d6 - d5 * d4
    with np.errstate(divide="ignore", invalid="ignore"):
        v1 = d1 / (d1 - d3)
        w2 = d2 / (d2 - d6)
        w3 = (d4 - d3) / (d4 - d3 + (d5 - d6))
        denom = 1 / (va + vb + vc)
        vi, wi = vb * denom, vc * denom
        cases = [
            (d1 <= 0) & (d2 <= 0),
            (d3 >= 0) & (d4 <= d3),
            (vc <= 0) & (d1 >= 0) & (d3 <= 0),
            (d6 >= 0) & (d5 <= d6),
            (vb <= 0) & (d2 >= 0) & (d6 <= 0),
            (va <= 0) & (d4 - d3 >= 0) & (d5 - d6 >= 0),
        ]
        zero, one = np.zeros_like(d1), np.ones_like(d1)
        u = np.select(cases, [zero, one, v1, zero, zero, 1 - w3], vi)
        v = np.select(cases, [zero, zero, zero, one, w2, w3], wi)
        qx, qy, qz = ax + u * abx + v * acx, ay + u * aby + v * acy, az + u * abz + v * acz
        ex, ey, ez = px - qx, py - qy, pz - qz
        d = ex * ex + ey * ey + ez * ez
    return np.where(np.isnan(d), np.inf, d), np.stack([qx, qy, qz], 1)


def closest(tree: Tree, point) -> tuple[int, np.ndarray, float]:
    """The surface point nearest `point`: (face, point, distance); the lowest face wins a tie."""
    best, bd, bp = -1, math.inf, np.asarray(point, dtype=np.float64)
    for s in range(0, tree.F, CHUNK):
        d, q = _distances(tree.triangles[s : s + CHUNK], point)
        i = int(np.argmin(d))
        if d[i] < bd:
            best, bd, bp = s + i, float(d[i]), q[i]
    return best, bp, math.sqrt(bd)


# --- mirror ----------------------------------------------------------------------------------


def mirror(tree: Tree) -> dict | None:
    """The part's mirror plane {axis (0 x, 1 y), offset, score}, or None: parts.js mirror()."""
    from scipy.spatial import cKDTree

    if not (tree.total > 0 and tree.diag > 0):
        return None
    cen = tree.cen
    mid = [_seqsum(cen[:, k] * tree.face_area) / tree.total for k in (0, 1)]
    S = min(MIRROR_SAMPLES, tree.F)
    pick = (np.arange(S, dtype=np.int64) * tree.F) // S
    kd = cKDTree(cen)
    best = None
    for axis in (0, 1):
        offset = mid[axis]
        p = cen[pick].copy()
        p[:, axis] = 2 * offset - p[:, axis]
        _, g = kd.query(p)
        dx, dy, dz = cen[g, 0] - p[:, 0], cen[g, 1] - p[:, 1], cen[g, 2] - p[:, 2]
        d = np.sort(np.sqrt(dx * dx + dy * dy + dz * dz))
        score = float(d[S >> 1]) / tree.diag
        if best is None or score < best["score"]:
            best = {"axis": axis, "offset": offset, "score": score}
    return best if best["score"] <= MIRROR_MAX else None


def twin(tree: Tree, rule: dict, plane: dict, sha: str | None = None) -> dict | None:
    """A rule's mirror image across `plane`, or None in a centred part: parts.js twin()."""
    sha = sha or tree.sha256
    node = resolve(tree, rule, sha)
    p = _point(rule["at"])
    p[plane["axis"]] = 2 * plane["offset"] - p[plane["axis"]]
    f, q, _ = closest(tree, p)
    leaf = int(tree.leaf[f])
    if _holds(tree, node, tree.leafpos[leaf]):
        return None
    return describe(tree, _nearest_area(tree, leaf, float(tree.area[node])), f, q, sha)
