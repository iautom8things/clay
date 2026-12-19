"""Where a curve split cuts a part's surface: the seam (docs/PLUGINS.md 8.1).

A part's STL comes in with its face order kept, so face i is STL facet i. The piece to cut off is
marked one of three ways, and each ends as the same thing: a closed 2-manifold whose seam loops
are mesh edges, each face labelled piece or rest and tagged with the STL face it came from.

- **Seeds** (taps): part rules plus `keep`, resolved by the part engine (`clay_py.parts`). The
  piece is every face a `take` seed owns after `parts.replay` with each part's border snapped to
  its crease (`refine`), the same call the browser previews with, so the piece equals the preview
  on the same render. On the crease the cut can run straight into the part; a border left a face
  or two up a crease's wall makes the cut cross the air in the crease.
- **Curve**: closed loops of control points. Each pair of points is joined by the cheapest path on
  the welded vertex graph, cheaper along valleys; then the loops partition the surface. A curve
  that leaves the piece attached is completed by a min cut, which adds the missing seams.
- **Piece**: a face mask, taken as is.

Then, for all three: the largest island on each side, border loops with the piece on their left,
pinch vertices fixed by moving a face, each loop smoothed along the surface and embedded exactly by
splitting the faces it crosses.

    surf = seams.surface("boy.stl", name="Boy")       # or a trimesh, or (F, 3, 3) triangles
    s = seams.seam(surf, seeds=[{"at": [14.2, -3.0, 40.5], "keep": False}])
    s.vertices, s.faces          # the embedded mesh, a closed 2-manifold
    s.parent                     # each face's STL face id
    s.piece                      # each face: True on the piece
    s.stl_piece                  # each STL face: True on the piece, before smoothing
    s.loops                      # Loop(vertices, points, added, length_mm, drawn), longest first
    s.attached                   # True when a curve needed added seams to come off

A loop's `vertices` index `s.vertices`, in order with the piece on the left seen from outside, so
the face holding half-edge (a, b) of a loop is on the piece. `added` loops came from completion,
`drawn` ones follow the curve. Faces come out in STL order, a split face's pieces in its place;
an STL face welded down to a line has no area and is dropped.

Refusals raise `SeamError`, a `UserError` with a `code` from docs/PLUGINS.md 8.1 (`not_closed`,
`too_few_points`, `far_point`, `unreachable`, `self_crossing`, `backtrack`, `not_two_sided`,
`no_piece`, `whole_part`, `no_seam`, `pinch`) and `where`, points to mark.
"""

from __future__ import annotations

import time
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
import scipy.sparse as sp
import trimesh
from scipy.sparse.csgraph import breadth_first_order, connected_components, dijkstra, maximum_flow
from scipy.sparse.linalg import cg
from scipy.spatial import cKDTree

from clay_py.events import UserError

WELD = 1e-4  # mm, the viewer's weld
VALLEY_RADIUS = 1.0  # mm, geodesic smoothing radius of the valley strength
VALLEY_PERCENTILE = 97
ROUTE_CREASE = 0.85  # a drawn segment's cost: len * (1 - 0.85 v)
CUT_CREASE = 0.9  # completion's capacity: 1000 * len * (1 - 0.9 v) + 1
CUT_SCALE = 1000
CELL_MM, BAND_MM = 1.0, 2.0  # completion's coarse grid and its fine band
BACKTRACK = 0.3  # share of a drawn loop that may retrace itself
FAR_MM = 5.0  # a control point may sit this far off the surface
SMOOTH_STEP, SMOOTH_ITERS = 0.5, 20
DRIFT, DRIFT_DRAWN = 0.6, 0.3  # mm a loop may slide while smoothing
RESAMPLE = 0.5  # trace samples per mean edge length
SPIKE, SPIKE_RATIO = 1.5, 3.0  # a loop back within this many mean edges of itself along an arc this many times longer is a switchback
SNAP_MM, SNAP_FRAC = 0.02, 0.1  # a crossing this close to a vertex is the vertex
PINCH_ROUNDS = 64


class SeamError(UserError):
    """A refusal with a code (docs/PLUGINS.md 8.1) and the points to mark."""

    def __init__(self, code: str, message: str, where=()):
        super().__init__(message)
        self.code = code
        self.where = np.asarray(where, np.float64).reshape(-1, 3)


@dataclass
class Loop:
    vertices: np.ndarray  # vertex ids into Seam.vertices, piece on the left
    points: np.ndarray  # (n, 3) their positions
    added: bool  # completion found it; the user didn't mark it
    length_mm: float
    drawn: bool = False  # follows a drawn curve


@dataclass
class Seam:
    vertices: np.ndarray
    faces: np.ndarray
    parent: np.ndarray  # each face's STL face id
    piece: np.ndarray  # bool per face
    stl_piece: np.ndarray  # bool per STL face
    loops: list[Loop]
    attached: bool = False
    warnings: list[str] = field(default_factory=list)
    timings: dict = field(default_factory=dict)


# --------------------------------------------------------------------------- the surface


class Surface:
    """A closed triangle mesh welded at 1e-4 mm with its STL face order kept, its edge tables and
    the valley strength of every edge and vertex. Faces welded down to a line (two corners on one
    vertex) stay in `F` for their ids but are left out of every graph (`live`)."""

    def __init__(self, triangles: np.ndarray, name: str = "the part"):
        t0 = time.perf_counter()
        self.name = name
        self.triangles = np.ascontiguousarray(triangles, np.float64).reshape(-1, 3, 3)
        self.V, self.F = _weld(self.triangles)
        F = self.F
        self.live = (F[:, 0] != F[:, 1]) & (F[:, 1] != F[:, 2]) & (F[:, 2] != F[:, 0])
        self._edges()
        V = self.V
        cross = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
        norm = np.linalg.norm(cross, axis=1)
        self.farea = norm / 2
        self.fn = cross / np.maximum(norm, 1e-30)[:, None]
        self.cen = V[F].mean(axis=1)
        self.elen = np.linalg.norm(V[self.E[:, 0]] - V[self.E[:, 1]], axis=1)
        self.mean_edge = float(self.elen.mean())
        self._valley()
        self.timings = {"surface": time.perf_counter() - t0}
        self._vf = self._projector = self._route = None

    def _edges(self):
        F, n = self.F, len(self.V)
        live = np.flatnonzero(self.live)
        he = F[live][:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)  # face k's half-edges k*3 + j
        lo, hi = he.min(axis=1), he.max(axis=1)
        key = lo * n + hi
        uniq, inv, count = np.unique(key, return_inverse=True, return_counts=True)
        if count.min() != 2 or count.max() != 2:
            opened, shared = int((count == 1).sum()), int((count > 2).sum())
            bad = uniq[count != 2]
            what = [f"{opened} open edge{'s' if opened != 1 else ''}"] if opened else []
            what += [f"{shared} edge{'s' if shared != 1 else ''} shared by more than two faces"] if shared else []
            raise SeamError("not_closed", f"{_upper(self.name)} isn't closed ({', '.join(what)}): repair it first.", self.V[bad // n])
        forward = he[:, 0] < he[:, 1]
        if np.bincount(inv, weights=forward, minlength=len(uniq)).min() != 1:
            bad = uniq[np.bincount(inv, weights=forward, minlength=len(uniq)) != 1]
            raise SeamError("not_closed", f"{_upper(self.name)} has faces turned inside out: repair it first.", self.V[bad // n])
        self.E = np.stack([uniq // n, uniq % n], axis=1)
        self.ekey = uniq
        face = np.repeat(live, 3)
        # EF[e, 0] holds half-edge lo -> hi: it is the face on the left of the edge walked lo -> hi.
        self.EF = np.empty((len(uniq), 2), np.int64)
        self.EF[inv[forward], 0] = face[forward]
        self.EF[inv[~forward], 1] = face[~forward]
        self.FE = np.full((len(F), 3), -1, np.int64)
        self.FE[live] = inv.reshape(-1, 3)

    def _valley(self):
        """Valley strength in [0, 1]: the signed dihedral (positive in a valley), averaged onto
        vertices by edge length, diffused over a VALLEY_RADIUS geodesic radius, divided by its
        97th percentile and clipped."""
        f0, f1 = self.EF[:, 0], self.EF[:, 1]
        cos = np.clip(np.einsum("ij,ij->i", self.fn[f0], self.fn[f1]), -1, 1)
        rise = np.einsum("ij,ij->i", self.cen[f1] - self.cen[f0], self.fn[f0])
        flat = (self.farea[f0] < 1e-12) | (self.farea[f1] < 1e-12)  # a zero-area face has no normal
        signed = np.where(flat, 0.0, np.arccos(cos) * np.sign(rise))
        n = len(self.V)
        w = self.elen
        acc = np.bincount(self.E[:, 0], signed * w, n) + np.bincount(self.E[:, 1], signed * w, n)
        cnt = np.bincount(self.E[:, 0], w, n) + np.bincount(self.E[:, 1], w, n)
        vs = _diffuse(self, acc / np.maximum(cnt, 1e-12), VALLEY_RADIUS)
        es = 0.5 * (vs[self.E[:, 0]] + vs[self.E[:, 1]])
        scale = np.percentile(np.abs(es), VALLEY_PERCENTILE) + 1e-12
        self.valley = np.clip(es / scale, 0, 1)
        self.valley_v = np.clip(vs / scale, 0, 1)

    def adjacency(self, w: np.ndarray) -> sp.csr_matrix:
        n = len(self.V)
        a, b = self.E[:, 0], self.E[:, 1]
        return sp.csr_matrix((np.r_[w, w], (np.r_[a, b], np.r_[b, a])), shape=(n, n))

    def edge_ids(self, a, b) -> np.ndarray:
        """Edge ids of vertex pairs; -1 where there is no edge."""
        a, b = np.asarray(a, np.int64), np.asarray(b, np.int64)
        key = np.minimum(a, b) * len(self.V) + np.maximum(a, b)
        at = np.searchsorted(self.ekey, key).clip(0, len(self.ekey) - 1)
        return np.where(self.ekey[at] == key, at, -1)

    def vertex_faces(self, v: int) -> np.ndarray:
        if self._vf is None:
            live = np.flatnonzero(self.live)
            corner = self.F[live].ravel()
            m = sp.csr_matrix((np.repeat(live, 3), (corner, np.arange(len(corner)))), shape=(len(self.V), len(corner)))
            self._vf = (m.data, m.indptr)
        faces, start = self._vf
        return faces[start[v] : start[v + 1]]

    def project(self, points) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Closest surface points: (points, faces, distances)."""
        if self._projector is None:
            self._projector = _Projector(self, np.flatnonzero(self.live), step=3.0)
        return self._projector(points)

    def left_face(self, a, b) -> np.ndarray:
        """The face holding half-edge a -> b of each edge."""
        e = self.edge_ids(a, b)
        return np.where(np.asarray(a) < np.asarray(b), self.EF[e, 0], self.EF[e, 1])


def surface(src, name: str = "the part") -> Surface:
    """A Surface from an STL path, a trimesh or (F, 3, 3) triangles, in STL face order."""
    if isinstance(src, Surface):
        return src
    if isinstance(src, (str, Path)):
        src = read_stl(src)
    if isinstance(src, trimesh.Trimesh):
        src = np.asarray(src.vertices)[np.asarray(src.faces)]
    return Surface(np.asarray(src), name)


def read_stl(path) -> np.ndarray:
    """An STL's triangles in file order: a binary file read directly, anything else by trimesh."""
    raw = Path(path).read_bytes()
    if len(raw) >= 84:
        n = int(np.frombuffer(raw, np.uint32, 1, 80)[0])
        if len(raw) == 84 + 50 * n:
            rows = np.frombuffer(raw, np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]), n, 84)
            return rows["v"].astype(np.float64)
    mesh = trimesh.load(str(path), process=False, force="mesh")
    return np.asarray(mesh.vertices)[np.asarray(mesh.faces)]


def _weld(tri: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Corners rounded to WELD share a vertex; ids in order of first appearance, as the viewer's
    weld numbers them."""
    corners = tri.reshape(-1, 3)
    q = np.round(corners / WELD).astype(np.int64)
    q -= q.min(axis=0)
    span = q.max(axis=0) + 1
    if np.log2(span.astype(np.float64)).sum() < 62:
        key = (q[:, 0] * span[1] + q[:, 1]) * span[2] + q[:, 2]
        _, first, inv = np.unique(key, return_index=True, return_inverse=True)
    else:
        order = np.lexsort((q[:, 2], q[:, 1], q[:, 0]))
        s = q[order]
        new = np.r_[True, np.any(s[1:] != s[:-1], axis=1)]
        group = np.cumsum(new) - 1
        inv = np.empty(len(q), np.int64)
        inv[order] = group
        first = np.full(group[-1] + 1, len(q), np.int64)
        np.minimum.at(first, group, order)
    rank = np.empty(len(first), np.int64)
    rank[np.argsort(first, kind="stable")] = np.arange(len(first))
    ids = rank[inv.ravel()]
    V = np.empty((len(first), 3))
    V[ids] = corners
    return V, ids.reshape(-1, 3)


def _diffuse(s: Surface, x: np.ndarray, radius: float) -> np.ndarray:
    """Heat diffusion of a vertex field to an RMS spread of `radius` mm, as two implicit steps of
    a length-weighted Laplacian, so the reach is in mm whatever the mesh's resolution."""
    w = 1.0 / np.maximum(s.elen, 0.1 * s.mean_edge) ** 2
    L = s.adjacency(w)
    deg = np.bincount(s.E.ravel(), minlength=len(s.V)).astype(np.float64)
    lap = sp.diags(np.asarray(L.sum(axis=1)).ravel()) - L
    t = radius * radius / 8  # two steps of t each: E|x|^2 = 4 * 2t = r^2
    A = (sp.diags(deg / 4) + t * lap).tocsr()
    M = sp.diags(1.0 / A.diagonal())
    for _ in range(2):
        x, _ = cg(A, deg / 4 * x, x0=x, M=M, rtol=1e-4, maxiter=200)
    return x


class _Projector:
    """Exact closest points on a set of faces. Each face is sampled so every point of it lies
    within `rho` of a sample (a long sliver gets many), and the samples go in a KD-tree. The
    nearest sample bounds a point's distance from above, so every face that could hold a closer
    point has a sample within that bound plus `rho`; exact point-triangle distances decide among
    those. With `facing`, a normal per point, faces turned away from it lose to any face that
    isn't, so a point near a thin gap stays on its own side."""

    def __init__(self, s: Surface, faces: np.ndarray, step: float = 1.0):
        """`step` is the sample spacing in mean edge lengths: coarser builds faster and queries
        slower."""
        self.s, self.faces = s, np.asarray(faces, np.int64)
        tri = s.V[s.F[self.faces]]
        longest = np.linalg.norm(tri - np.roll(tri, 1, axis=1), axis=2).max(axis=1)
        n = np.clip(np.ceil(longest / max(step * s.mean_edge, 1e-9)), 1, 64).astype(np.int64)
        self.rho = float((longest / n).max()) * 2 / 3 + 1e-9  # a sub-triangle's centroid to its corners
        points, owner = [tri.mean(axis=1)], [np.arange(len(tri))]
        for k in np.unique(n[n > 1]):
            sel = np.flatnonzero(n == k)
            bary = _grid(int(k))
            points.append(np.einsum("bj,fjd->fbd", bary, tri[sel]).reshape(-1, 3))
            owner.append(np.repeat(sel, len(bary)))
        self.owner = np.concatenate(owner)
        self.tree = cKDTree(np.concatenate(points))

    def __call__(self, points, facing=None):
        points = np.asarray(points, np.float64).reshape(-1, 3)
        bound, _ = self.tree.query(points, k=1)
        near = self.tree.query_ball_point(points, bound + self.rho)
        count = np.fromiter((len(x) for x in near), np.int64, len(points))
        row = np.repeat(np.arange(len(points)), count)
        face = self.owner[np.concatenate(near).astype(np.int64)] if count.sum() else np.zeros(0, np.int64)
        pair = np.unique(row * len(self.faces) + face)
        row, face = pair // len(self.faces), pair % len(self.faces)
        close = trimesh.triangles.closest_point(self.s.V[self.s.F[self.faces[face]]], points[row])
        d = np.linalg.norm(close - points[row], axis=1)
        away = np.zeros(len(d), bool)
        if facing is not None:
            away = np.einsum("ij,ij->i", self.s.fn[self.faces[face]], np.asarray(facing).reshape(-1, 3)[row]) <= 0
        first = np.lexsort((face, d, away, row))
        first = first[np.r_[True, row[first][1:] != row[first][:-1]]]
        return close[first], self.faces[face[first]], d[first]


def _grid(n: int) -> np.ndarray:
    """Barycentric centroids of the n * n sub-triangles of a triangle split n ways per side."""
    up = [((i + 1 / 3) / n, (j + 1 / 3) / n) for i in range(n) for j in range(n - i)]
    down = [((i + 2 / 3) / n, (j + 2 / 3) / n) for i in range(n - 1) for j in range(n - 1 - i)]
    ab = np.array(up + down)
    return np.c_[ab, 1 - ab.sum(axis=1)]


# --------------------------------------------------------------------------- marking


def piece_from_seeds(tree, seeds, name: str = "the part") -> np.ndarray:
    """Faces a `take` seed owns after the part engine replays the seeds, each part's border
    snapped to its crease."""
    from clay_py import parts

    items = []
    for s in seeds:
        rule = {k: s[k] for k in ("at", "face", "area_mm2", "part_mm2", "stl_sha256") if k in s}
        items.append({"rule": rule, "key": "keep" if s.get("keep") else "take"})
    try:
        owner = np.asarray(parts.replay(tree, items, refine=True))
    except ValueError as e:
        raise SeamError("far_point", f"A seed is off {name}'s surface: tap the part itself.") from e
    take = np.array([it["key"] == "take" for it in items] + [False])
    return take[np.where(owner >= 0, owner, len(items))]


def route(s: Surface, points) -> list[int]:
    """A closed vertex cycle through the control points (each snapped to the nearest vertex of
    the face under it), each segment the cheapest path with cost len * (1 - 0.85 v): exactly what
    an A* with an admissible heuristic finds. There-and-back spurs are cancelled; a loop that
    retraces more than BACKTRACK of its length, or visits a vertex twice, is refused."""
    points = np.asarray(points, np.float64).reshape(-1, 3)
    if len(points) < 3:
        raise SeamError("too_few_points", "A curve needs at least 3 points.", points)
    close, faces, dist = s.project(points)
    far = dist > FAR_MM
    if far.any():
        raise SeamError("far_point", f"A point of the curve is {dist.max():.1f} mm off {s.name}: put it on the part.", points[far])
    corners = s.F[faces]
    ids = corners[np.arange(len(points)), np.argmin(np.linalg.norm(s.V[corners] - close[:, None], axis=2), axis=1)]
    ids = [int(v) for k, v in enumerate(ids) if k == 0 or v != ids[k - 1]]
    if len(ids) > 1 and ids[0] == ids[-1]:
        ids.pop()
    if len(ids) < 3:
        raise SeamError("too_few_points", "A curve needs at least 3 points.", points)
    if s._route is None:
        s._route = s.adjacency(s.elen * (1.0 - ROUTE_CREASE * s.valley) + 1e-9)
    G = s._route
    cyc: list[int] = []
    for a, b in zip(ids, ids[1:] + ids[:1]):
        gap = float(np.linalg.norm(s.V[a] - s.V[b]))
        for limit in (3 * gap + 5.0, np.inf):
            dist, pred = dijkstra(G, indices=a, return_predecessors=True, limit=limit)
            if np.isfinite(dist[b]):
                break
        if not np.isfinite(dist[b]):
            raise SeamError("unreachable", "Those points are on separate bodies.", s.V[[a, b]])
        path = [b]
        while path[-1] != a:
            path.append(int(pred[path[-1]]))
        cyc += path[::-1][:-1]
    routed = _length(s.V, cyc)
    cyc = _despur(cyc)
    retraced = 1.0 - _length(s.V, cyc) / max(routed, 1e-12) if len(cyc) >= 3 else 1.0
    if len(cyc) < 3 or retraced > BACKTRACK:
        raise SeamError("backtrack", "The curve doubles back on itself.", points)
    vals, counts = np.unique(cyc, return_counts=True)
    if (counts > 1).any():
        raise SeamError("self_crossing", "The curve crosses itself: undo the last point.", s.V[vals[counts > 1]])
    return cyc


def piece_from_curve(s: Surface, curve, seeds=()) -> tuple[np.ndarray, np.ndarray, bool]:
    """(piece mask, the loops' edge ids, attached): the loops cut the surface; when they don't
    separate it, a min cut adds the cheapest seams that do. The piece is the smaller side by area,
    unless a seed says which side it is: the last take seed's side, or the side opposite the last
    keep seed."""
    loops = [route(s, pts) for pts in curve]
    if not loops:
        raise SeamError("too_few_points", "A curve needs at least 3 points.")
    cut = np.unique(np.concatenate([s.edge_ids(c, np.roll(c, -1)) for c in loops]))
    side, attached = _two_sides(s, cut)
    if side is None:
        side = _complete(s, loops)
        attached = True
    side = side.astype(bool)
    area = s.farea * s.live
    piece = side if area[side].sum() <= area[~side].sum() else ~side
    if len(seeds):
        _, faces, _ = s.project([sd["at"] for sd in seeds])
        take = [k for k, sd in enumerate(seeds) if not sd.get("keep")]
        k = take[-1] if take else len(seeds) - 1
        on = side[faces[k]]
        piece = side if on != bool(seeds[k].get("keep")) else ~side
    return piece, cut, attached


def _two_sides(s: Surface, cut: np.ndarray):
    """Side labels when the cut edges divide the surface into two sides, else (None, True)."""
    lab = _components(s, cut)
    a, b = lab[s.EF[cut, 0]], lab[s.EF[cut, 1]]
    if (a == b).any():
        return None, True
    n = lab.max() + 1
    g = sp.csr_matrix((np.ones(len(a)), (a, b)), shape=(n, n))
    color = np.full(n, -1)
    for start in np.unique(a):
        if color[start] >= 0:
            continue
        order, pred = breadth_first_order(g, start, directed=False)
        color[start] = 0
        for v in order[1:]:
            color[v] = 1 - color[pred[v]]
    if (color[a] == color[b]).any():
        raise SeamError("not_two_sided", f"These curves don't divide {s.name} into two sides.", s.V[s.E[cut, 0]])
    return color[lab] == 1, False


def _components(s: Surface, cut: np.ndarray) -> np.ndarray:
    keep = np.ones(len(s.E), bool)
    keep[cut] = False
    nf = len(s.F)
    f0, f1 = s.EF[keep, 0], s.EF[keep, 1]
    # A dead face joins the face before it, so every face has a label.
    dead = np.flatnonzero(~s.live)
    f0, f1 = np.r_[f0, dead], np.r_[f1, np.maximum(dead - 1, 0) if len(dead) else dead]
    return connected_components(sp.csr_matrix((np.ones(len(f0)), (f0, f1)), shape=(nf, nf)), directed=False)[1]


def _complete(s: Surface, loops: list[list[int]]) -> np.ndarray:
    """Completion: a min cut on the face dual with the loop edges removed, faces left of the
    loops on one side and faces right of them on the other; capacity 1000 len (1 - 0.9 v) + 1.
    With several loops, each after the first is turned whichever way cuts cheaper."""
    cap = np.round(CUT_SCALE * s.elen * (1.0 - CUT_CREASE * s.valley)).astype(np.int64) + 1
    cut = np.zeros(len(s.E), bool)
    cut[np.concatenate([s.edge_ids(c, np.roll(c, -1)) for c in loops])] = True

    def sides(c):
        c = np.asarray(c)
        return s.left_face(c, np.roll(c, -1)), s.left_face(np.roll(c, -1), c)

    def solve(src, snk):
        side = _two_level(s, cap, cut, src, snk)
        crossing = ~cut & (side[s.EF[:, 0]] != side[s.EF[:, 1]])
        return side, int(cap[crossing].sum())

    src, snk = sides(loops[0])
    for c in loops[1:]:
        left, right = sides(c)
        tries = [(np.r_[src, left], np.r_[snk, right]), (np.r_[src, right], np.r_[snk, left])]
        src, snk = min(tries, key=lambda t: solve(*t)[1])
    return solve(src, snk)[0]


def _two_level(s: Surface, cap, cut, src, snk) -> np.ndarray:
    """The min cut's source side, solved coarse then fine: faces grouped by CELL_MM grid cell
    (each cell's connected pieces apart, so a cell never bridges a loop or a gap), cut on that
    graph, then cut again at full resolution in a BAND_MM band round the coarse seam with the
    faces outside it fixed. A full-resolution max flow takes about a second at 184k faces."""
    nf = len(s.F)
    keep = ~cut
    f0, f1 = s.EF[:, 0], s.EF[:, 1]
    ijk = np.floor(s.cen / CELL_MM).astype(np.int64)
    ijk -= ijk.min(axis=0)
    span = ijk.max(axis=0) + 1
    cell = (ijk[:, 0] * span[1] + ijk[:, 1]) * span[2] + ijk[:, 2]
    inside = keep & (cell[f0] == cell[f1])
    cluster = connected_components(sp.csr_matrix((np.ones(inside.sum()), (f0[inside], f1[inside])), shape=(nf, nf)), directed=False)[1]
    across = keep & (cluster[f0] != cluster[f1])
    reach, _ = _mincut(cluster.max() + 1, cluster[f0[across]], cluster[f1[across]], cap[across], cluster[src], cluster[snk])
    side = reach[cluster]

    seam_e = keep & (side[f0] != side[f1])
    if not seam_e.any():
        return side
    d = dijkstra(s.adjacency(s.elen), indices=np.unique(s.E[seam_e]), min_only=True, limit=BAND_MM)
    band = s.live & np.isfinite(d[s.F]).any(axis=1)
    idx = np.full(nf, -1, np.int64)
    idx[band] = np.arange(band.sum())
    both = keep & band[f0] & band[f1]
    edge_in, edge_out = keep & band[f0] & ~band[f1], keep & band[f1] & ~band[f0]
    inner = np.r_[f0[edge_in], f1[edge_out]]
    outer = np.r_[f1[edge_in], f0[edge_out]]
    bsrc = np.r_[inner[side[outer]], src[band[src]]]
    bsnk = np.r_[inner[~side[outer]], snk[band[snk]]]
    breach, _ = _mincut(int(band.sum()), idx[f0[both]], idx[f1[both]], cap[both], idx[bsrc], idx[bsnk])
    side = side.copy()
    side[band] = breach
    return side


def _mincut(n, a, b, cap, src, snk):
    """Faces on the source side of a minimum cut, and the cut's capacity."""
    src, snk = np.unique(src), np.unique(snk)
    both = np.intersect1d(src, snk)
    src, snk = np.setdiff1d(src, both), np.setdiff1d(snk, both)
    S, T = n, n + 1
    big = min(int(cap.sum()) + 1, 2**31 - 1)
    rows = np.concatenate([a, b, np.full(len(src), S), snk])
    cols = np.concatenate([b, a, src, np.full(len(snk), T)])
    caps = np.concatenate([cap, cap, np.full(len(src), big), np.full(len(snk), big)])
    G = sp.csr_matrix((np.minimum(caps, 2**31 - 1).astype(np.int32), (rows, cols)), shape=(n + 2, n + 2))
    G.sum_duplicates()
    res = maximum_flow(G, S, T, method="dinic")
    R = (G - res.flow).tocsr()
    R.data[R.data < 0] = 0
    R.eliminate_zeros()
    reach = np.zeros(n + 2, bool)
    reach[breadth_first_order(R, S, directed=True, return_predecessors=False)] = True
    return reach[:n], int(res.flow_value)


# --------------------------------------------------------------------------- the seam


def seam(src, seeds=None, curve=None, piece=None, tree=None, name: str = "the part") -> Seam:
    """The seam for one marking: `seeds` (part rules plus `keep`), `curve` (closed loops of
    control points, with `seeds` only choosing the side) or `piece` (a face mask). `tree` is the
    part engine's tree of the same STL for `seeds`, prepared here when absent (with the file's
    sha256 when `src` is a path, so rules made on this render take their stored face)."""
    s = surface(src, name)
    times = dict(s.timings)
    t = time.perf_counter()
    attached, drawn = False, None
    if curve:
        mask, drawn, attached = piece_from_curve(s, curve, seeds or ())
    elif seeds:
        if tree is None:
            from clay_py import parts

            t_tree = time.perf_counter()
            tree = parts.prepare_stl(src) if isinstance(src, (str, Path)) else parts.prepare(s.triangles)
            times["parts_prepare"] = time.perf_counter() - t_tree
            t = time.perf_counter()
        mask = piece_from_seeds(tree, seeds, s.name)
    elif piece is not None:
        mask = np.asarray(piece, bool).copy()
    else:
        raise SeamError("no_piece", "Nothing is marked to take off.")
    times["mark"] = time.perf_counter() - t

    t = time.perf_counter()
    warnings: list[str] = []
    mask, cycles = _settle(s, mask, warnings)
    times["loops"] = time.perf_counter() - t

    t = time.perf_counter()
    kinds = [drawn is not None and bool(np.isin(s.edge_ids(c, np.roll(c, -1)), drawn).mean() >= 0.5) for c in cycles]
    traces = [_trace(s, c, DRIFT_DRAWN if d else DRIFT) for c, d in zip(cycles, kinds)]
    times["smooth"] = time.perf_counter() - t

    t = time.perf_counter()
    out = _embed_best(s, cycles, traces)
    if out is None:
        raise SeamError("pinch", "The seam touches itself: move the curve a little.", s.V[np.concatenate(cycles)])
    V2, F2, parent, loops2, side, fell = out
    if fell:
        warnings.append(f"{fell} seam{'s' if fell > 1 else ''} kept to the mesh's own edges: the smoothed line couldn't be laid on the surface.")
    times["embed"] = time.perf_counter() - t

    loops = []
    for c, d in zip(loops2, kinds):
        c = np.asarray(c, np.int64)
        loops.append(Loop(c, V2[c], bool(curve) and not d, _length(V2, c), bool(curve) and bool(d)))
    order = sorted(range(len(loops)), key=lambda k: (-loops[k].length_mm, int(loops[k].vertices.min())))
    return Seam(V2, F2, parent, side, mask, [loops[k] for k in order], attached, list(dict.fromkeys(warnings)), times)


def _settle(s: Surface, mask: np.ndarray, warnings: list[str]) -> tuple[np.ndarray, list[list[int]]]:
    """Largest island on each side, then the border loops, with pinch vertices fixed by moving
    one face at a time."""
    for _ in range(PINCH_ROUNDS):
        mask = _islands(s, mask, warnings)
        cycles, pinch = _border(s, mask)
        if not pinch:
            return mask, cycles
        mask = _unpinch(s, mask, pinch[0])
    raise SeamError("pinch", "The seam touches itself at a point: move the curve a little.", s.V[pinch])


def _islands(s: Surface, mask: np.ndarray, warnings: list[str]) -> np.ndarray:
    """On each side, the largest component that meets the other side stays and the rest flip;
    a whole body on its own (a second shell) stays where it is."""
    live_area = s.farea * s.live
    if not (mask & s.live).any():
        raise SeamError("no_piece", "Nothing is marked to take off.")
    if (mask | ~s.live).all():
        raise SeamError("whole_part", f"The marked piece is all of {s.name}: keep part of it.")
    f0, f1 = s.EF[:, 0], s.EF[:, 1]
    nf = len(s.F)
    out = mask.copy()
    for k in (True, False):
        same = (out[f0] == k) & (out[f1] == k)
        g = sp.csr_matrix((np.ones(same.sum()), (f0[same], f1[same])), shape=(nf, nf))
        lab = connected_components(g, directed=False)[1]
        on = (out == k) & s.live
        border = out[f0] != out[f1]
        meets = np.zeros(nf, bool)
        meets[lab[np.r_[f0[border], f1[border]]]] = True
        sizes = np.bincount(lab[on], weights=live_area[on], minlength=nf) * meets
        if not sizes.any():
            raise SeamError("no_seam", f"The marked piece is already a separate body of {s.name}: there is nothing to cut.")
        big = int(np.argmax(sizes))
        drop = on & (lab != big) & meets[lab]
        if sizes.sum() - sizes[big] > 0.01 * sizes.sum():
            n = int((sizes > 0).sum())
            warnings.append(
                f"The marking held {n} separate pieces: took the largest."
                if k
                else f"Cutting there leaves {n - 1} loose bit{'s' if n > 2 else ''}: they stay on the piece."
            )
        out[drop] = not k
    # A dead face goes with the face before it.
    dead = np.flatnonzero(~s.live)
    out[dead] = out[np.maximum(dead - 1, 0)]
    return out


def _border(s: Surface, mask: np.ndarray) -> tuple[list[list[int]], list[int]]:
    """Border loops with the piece on the left (each runs along its piece face's winding), and
    the vertices where the border touches itself."""
    f0, f1 = s.EF[:, 0], s.EF[:, 1]
    e = np.flatnonzero(mask[f0] != mask[f1])
    lo, hi = s.E[e, 0], s.E[e, 1]
    fwd = mask[f0[e]]  # EF[:, 0] runs lo -> hi
    a, b = np.where(fwd, lo, hi), np.where(fwd, hi, lo)
    vals, counts = np.unique(a, return_counts=True)
    pinch = vals[counts > 1].tolist()
    if pinch:
        return [], pinch
    nxt = dict(zip(a.tolist(), b.tolist()))
    cycles, seen = [], set()
    for start in sorted(nxt):
        if start in seen:
            continue
        cyc, v = [], start
        while v not in seen:
            seen.add(v)
            cyc.append(v)
            v = nxt[v]
        cycles.append(cyc)
    return cycles, []


def _unpinch(s: Surface, mask: np.ndarray, v: int) -> np.ndarray:
    """Move the one face round v that leaves the fewest border edges at v (smallest first)."""
    fan = s.vertex_faces(v)
    edges = np.unique(s.FE[fan].ravel())
    edges = edges[(s.E[edges] == v).any(axis=1)]
    best = None
    for f in sorted(fan.tolist(), key=lambda f: (s.farea[f], f)):
        trial = mask.copy()
        trial[f] = not trial[f]
        n = int((trial[s.EF[edges, 0]] != trial[s.EF[edges, 1]]).sum())
        if best is None or n < best[0]:
            best = (n, f)
    out = mask.copy()
    out[best[1]] = not out[best[1]]
    return out


# --------------------------------------------------------------------------- smooth and trace


def _trace(s: Surface, cyc: list[int], drift: float):
    """The loop without its switchbacks, smoothed along the surface, then traced across the faces
    it crosses: a list of crossings ('v', vertex) or ('e', edge, t), t along E[edge, 0] ->
    E[edge, 1]. None when the smoothed loop can't be traced cleanly; the caller keeps the raw
    loop."""
    cyc = _unspike(s, cyc)
    P0 = s.V[cyc]
    proj = _patch(s, cyc, drift)
    P, faces, _ = proj(P0)
    for _ in range(SMOOTH_ITERS):
        P, faces = _smooth_step(s, proj, P, faces, P0, drift)
    h = RESAMPLE * s.mean_edge
    nxt = np.roll(P, -1, axis=0)
    seg = np.linalg.norm(nxt - P, axis=1)
    m = np.maximum(np.ceil(seg / h).astype(np.int64), 1)
    k = np.repeat(np.arange(len(P)), m)
    t = (np.arange(m.sum()) - np.repeat(np.cumsum(m) - m, m)) / m[k]
    Q = P[k] + t[:, None] * (nxt - P)[k]
    Q, qf, _ = proj(Q, s.fn[faces[k]])
    out = []
    for i in range(len(Q)):
        j = (i + 1) % len(Q)
        here = _on_edge(s, qf[i], Q[i])
        step = _cross(s, proj, Q[i], qf[i], Q[j], qf[j])
        if step is None:
            return None
        out += ([here] if here else []) + step
    return _clean(s, out)


def _unspike(s: Surface, cyc: list[int]) -> list[int]:
    """Switchbacks cut out: where the loop comes back within SPIKE mean edges of itself along an
    arc SPIKE_RATIO times longer than the shortest way across, the shortest way replaces the arc.
    Smoothing would otherwise pull the two sides of a switchback together until the loop touched
    itself, and a cap can't span a loop that folds back."""
    cyc = list(cyc)
    G = None
    while len(cyc) > 3:
        P = s.V[cyc]
        cum = np.r_[0.0, np.cumsum(np.linalg.norm(np.roll(P, -1, axis=0) - P, axis=1))]
        pairs = np.array(sorted(cKDTree(P).query_pairs(SPIKE * s.mean_edge)), np.int64).reshape(-1, 2)
        i, j = pairs[:, 0], pairs[:, 1]
        along = cum[j] - cum[i]
        arc = np.minimum(along, cum[-1] - along)
        gap = np.linalg.norm(P[i] - P[j], axis=1)
        tries = np.flatnonzero(arc > SPIKE_RATIO * np.maximum(gap, 0.5 * s.mean_edge))
        if not len(tries):
            return cyc
        G = s.adjacency(s.elen) if G is None else G
        for k in tries[np.lexsort((i[tries], -arc[tries]))]:
            a, b = int(i[k]), int(j[k])
            dist, pred = dijkstra(G, indices=cyc[a], return_predecessors=True, limit=arc[k] / SPIKE_RATIO)
            if np.isfinite(dist[cyc[b]]):
                break
        else:
            return cyc
        way = [cyc[b]]
        while way[-1] != cyc[a]:
            way.append(int(pred[way[-1]]))
        way = way[::-1]  # cyc[a] ... cyc[b]
        cyc = cyc[: a + 1] + way[1:-1] + cyc[b:] if along[k] <= cum[-1] - along[k] else cyc[a : b + 1] + way[::-1][1:-1]
    return cyc


def _patch(s: Surface, cyc, drift):
    """A projector onto the faces within reach of the loop along the surface, so a loop can't
    jump to a surface it merely comes close to."""
    G = s.adjacency(s.elen)
    d = dijkstra(G, indices=cyc, min_only=True, limit=drift + 3 * s.mean_edge)
    near = np.isfinite(d)
    faces = np.flatnonzero(s.live & near[s.F].any(axis=1))
    return _Projector(s, faces)


def _smooth_step(s, proj, P, f, P0, drift):
    """One tangential Laplacian step, held within `drift` of the start and put back on the
    surface."""
    tgt = 0.5 * (np.roll(P, 1, axis=0) + np.roll(P, -1, axis=0))
    n = s.fn[f]
    delta = SMOOTH_STEP * (tgt - P)
    delta -= np.einsum("ij,ij->i", delta, n)[:, None] * n
    moved = P + delta - P0
    far = np.linalg.norm(moved, axis=1)
    moved *= np.minimum(1.0, drift / np.maximum(far, 1e-12))[:, None]
    Q, f, _ = proj(P0 + moved, n)
    return Q, f


def _cross(s: Surface, proj, p, fp, q, fq, depth: int = 0):
    """Crossings of the step from p (on face fp) to q (on face fq): none on a common face, the
    shared edge's point nearest the step for faces side by side, the edges round a shared vertex
    for faces meeting at a corner, else the step halved on the surface. When halving stalls (the
    step spans a sharp valley, its midpoint landing back on a wall) the fewest faces from one to
    the other. Every crossing sits on an edge of the face before it and of the face after it,
    which is what the embedding needs."""
    A, B = _touching(s, fp, p), _touching(s, fq, q)
    if set(A) & set(B):
        return []
    edges = {int(e): f for f in A for e in s.FE[f]}
    shared = sorted({int(e) for g in B for e in s.FE[g] if int(e) in edges})
    if shared:
        e = min(shared, key=lambda e: _nearest_on_edge(s, e, p, q)[1])
        return [_snap(s, e, _nearest_on_edge(s, e, p, q)[0])]
    corners = sorted(set(s.F[A].ravel().tolist()) & set(s.F[B].ravel().tolist()))
    for v in sorted(corners, key=lambda v: _segment_distance(s.V[v], p, q)):
        fan = _fan(s, v, [f for f in A if v in s.F[f]], set(B))
        if fan is not None:
            return [_snap(s, e, _nearest_on_edge(s, e, p, q)[0]) for e in fan]
    if depth >= 4:
        path = _face_path(s, A, set(B))
        return None if path is None else [_snap(s, e, _nearest_on_edge(s, e, p, q)[0]) for e in path]
    m, fm, _ = proj(0.5 * (p + q)[None], (s.fn[fp] + s.fn[fq])[None])
    m, fm = m[0], int(fm[0])
    first, second = _cross(s, proj, p, fp, m, fm, depth + 1), _cross(s, proj, m, fm, q, fq, depth + 1)
    if first is None or second is None:
        return None
    here = _on_edge(s, fm, m)
    return first + ([here] if here else []) + second


def _face_path(s: Surface, start, end, limit: int = 256):
    """Edges crossed by the fewest-faces walk from a face in `start` to one in `end`."""
    prev = {int(f): None for f in start}
    queue = list(prev)
    k = 0
    while k < min(len(queue), limit):
        f = queue[k]
        k += 1
        for e in s.FE[f]:
            g = int(s.EF[e, 1] if s.EF[e, 0] == f else s.EF[e, 0])
            if g in prev:
                continue
            prev[g] = (f, int(e))
            if g in end:
                out = []
                while prev[g] is not None:
                    g, e = prev[g]
                    out.append(e)
                return out[::-1]
            queue.append(g)
    return None


def _fan(s: Surface, v, start, end):
    """Edges round vertex v crossed going from a face in `start` to one in `end`, the shorter way
    round."""
    best = None
    for f in start:
        for first in (e for e in s.FE[f] if v in s.E[e]):
            cur, e, out = f, int(first), []
            for _ in range(64):
                out.append(e)
                f0, f1 = s.EF[e]
                cur = int(f1 if f0 == cur else f0)
                if cur in end:
                    if best is None or len(out) < len(best):
                        best = out
                    break
                if cur == f:
                    break
                e = next(int(x) for x in s.FE[cur] if x != e and v in s.E[x])
    return best


def _nearest_on_edge(s: Surface, e, p, q) -> tuple[float, float]:
    """(t, distance): the point of edge e, t along E[e, 0] -> E[e, 1], nearest the segment pq."""
    a, b = s.V[s.E[e, 0]], s.V[s.E[e, 1]]
    d1, d2, r = b - a, q - p, a - p
    aa, ee, ff, cc, bb = d1 @ d1, d2 @ d2, d2 @ r, d1 @ r, d1 @ d2
    den = aa * ee - bb * bb
    t = np.clip((bb * ff - cc * ee) / den, 0, 1) if den > 1e-18 * aa * ee else 0.5
    u = np.clip((bb * t + ff) / max(ee, 1e-30), 0, 1)
    t = np.clip((bb * u - cc) / max(aa, 1e-30), 0, 1)
    return float(t), float(np.linalg.norm(a + t * d1 - p - u * d2))


def _segment_distance(x, p, q) -> float:
    d = q - p
    u = np.clip((x - p) @ d / max(d @ d, 1e-30), 0, 1)
    return float(np.linalg.norm(p + u * d - x))


def _on_edge(s: Surface, f, x):
    """x as a crossing when it lies on an edge or a vertex of face f, else None."""
    bary = trimesh.triangles.points_to_barycentric(s.V[s.F[f]][None], np.asarray(x)[None])[0]
    zero = np.flatnonzero(bary < 1e-7)
    if len(zero) == 0:
        return None
    if len(zero) >= 2:
        return ("v", int(s.F[f][({0, 1, 2} - set(zero[:2].tolist())).pop()]))
    k = (zero[0] + 1) % 3
    e, a = int(s.FE[f, k]), int(s.F[f][k])
    t = bary[(k + 1) % 3] / max(bary[k] + bary[(k + 1) % 3], 1e-30)
    return _snap(s, e, t if s.E[e, 0] == a else 1 - t)


def _touching(s: Surface, f, x) -> list[int]:
    """The faces x lies on: f, both faces of an edge x is on, or the fan of a vertex x is at."""
    at = _on_edge(s, f, x)
    if at is None:
        return [int(f)]
    if at[0] == "e":
        return [int(g) for g in s.EF[at[1]]]
    return s.vertex_faces(at[1]).tolist()


def _snap(s: Surface, e, t):
    near = min(SNAP_MM, SNAP_FRAC * s.elen[e])
    if t * s.elen[e] < near:
        return ("v", int(s.E[e, 0]))
    if (1 - t) * s.elen[e] < near:
        return ("v", int(s.E[e, 1]))
    return ("e", int(e), t)


def _key(p):
    return (p[0], p[1]) if p[0] == "v" else (p[0], p[1], round(p[2], 9))


def _clean(s: Surface, pts):
    """Tidy a traced loop: drop repeats and there-and-back spurs, cancel a dip in and straight
    back out through one edge, and bridge any step whose ends share no face with the fewest faces
    between them. None unless every step then crosses one face (or runs along an edge) and no
    point repeats."""
    pts = _tidy(s, pts)
    out = []
    for i, a in enumerate(pts):
        b = pts[(i + 1) % len(pts)]
        out.append(a)
        if _chord_face(s, a, b) is None:
            path = _face_path(s, _faces_of(s, a), set(_faces_of(s, b).tolist()))
            if path is None:
                return None
            pa, pb = _position(s, a), _position(s, b)
            out += [_snap(s, e, _nearest_on_edge(s, e, pa, pb)[0]) for e in path]
    pts = _tidy(s, out)
    keys = [_key(p) for p in pts]
    if len(pts) < 3 or len(set(keys)) != len(keys):
        return None
    if any(_chord_face(s, a, b) is None for a, b in zip(pts, pts[1:] + pts[:1])):
        return None
    return pts


def _tidy(s: Surface, pts):
    """Local fixes until none applies, then each point the loop visits twice loses the shorter
    of the two loops between the visits (an excursion: what is left still steps face to face)."""
    pts = list(pts)
    while len(pts) >= 3:
        changed = True
        while changed and len(pts) >= 3:
            changed = False
            n = len(pts)
            for i in range(n):
                z, a, b, c = pts[i - 1], pts[i], pts[(i + 1) % n], pts[(i + 2) % n]
                if _key(a) == _key(b):
                    drop = {(i + 1) % n}
                elif _key(a) == _key(c):
                    drop = {(i + 1) % n, (i + 2) % n}
                elif a[0] == b[0] == "e" and a[1] == b[1] and _chord_face(s, z, c) is not None:
                    drop = {i, (i + 1) % n}
                else:
                    continue
                pts = [p for k, p in enumerate(pts) if k not in drop]
                changed = True
                break
        seen: dict = {}
        for j, p in enumerate(pts):
            i = seen.setdefault(_key(p), j)
            if i != j:
                break
        else:
            return pts
        pts = pts[i:j] if j - i > len(pts) - (j - i) else pts[:i] + pts[j:]
    return pts


def _faces_of(s: Surface, p) -> np.ndarray:
    return s.vertex_faces(p[1]) if p[0] == "v" else s.EF[p[1]]


def _position(s: Surface, p) -> np.ndarray:
    if p[0] == "v":
        return s.V[p[1]]
    a, b = s.V[s.E[p[1]]]
    return a + p[2] * (b - a)


# --------------------------------------------------------------------------- embed


def _embed_best(s: Surface, cycles, traces):
    """Embed the smoothed loops; a loop whose trace fails or clashes keeps its own mesh edges.
    Returns (V, F, parent, cycles, piece, how many fell back) or None."""
    raw = [[("v", int(v)) for v in c] for c in cycles]
    use = [t if t is not None else r for t, r in zip(traces, raw)]
    fell = sum(t is None for t in traces)
    out = _embed(s, use)
    if out is not None:
        return out + (fell,)
    use = list(raw)
    for k, t in enumerate(traces):
        if t is None:
            continue
        trial = use[:k] + [t] + use[k + 1 :]
        if _embed(s, trial) is not None:
            use = trial
        else:
            fell += 1
    out = _embed(s, use)
    return None if out is None else out + (fell,)


def _embed(s: Surface, loops):
    """Split the faces the loops cross so every loop runs along mesh edges (split-faithful's
    embed). Each new face keeps its parent STL face id; faces come out in STL order, a split face's
    pieces in its place. Returns (V, F, parent, cycles, piece) with the piece on every loop's left,
    or None when the loops clash or the result isn't a closed 2-manifold."""
    V, F, nv = s.V, s.F, len(s.V)
    new_pts: list[np.ndarray] = []
    on_edge: dict[int, list] = {}  # edge -> [(t, vertex)]
    taken: dict = {}
    chords: dict[int, list] = {}  # face -> [(a, b)]
    cycles = []
    for loop in loops:
        ids = []
        for p in loop:
            k = _key(p)
            if k in taken:
                return None
            if p[0] == "v":
                v = p[1]
            else:
                e, t = p[1], p[2]
                v = nv + len(new_pts)
                a, b = s.E[e]
                new_pts.append(V[a] + t * (V[b] - V[a]))
                on_edge.setdefault(e, []).append((t, v))
            taken[k] = v
            ids.append(v)
        for i, (p, r) in enumerate(zip(loop, loop[1:] + loop[:1])):
            f = _chord_face(s, p, r)
            if f is None:
                return None
            if f >= 0:
                chords.setdefault(f, []).append((ids[i], ids[(i + 1) % len(ids)]))
        cycles.append(ids)
    V2 = np.vstack([V, np.array(new_pts).reshape(-1, 3)])

    split = set(chords)
    for e in on_edge:
        split.update(int(f) for f in s.EF[e])
    pieces = {}
    for f in sorted(split):
        tris = _split_face(s, V2, f, on_edge, chords.get(f, []))
        if tris is None:
            return None
        pieces[f] = tris
    whole = s.live.copy()
    whole[list(pieces)] = False
    new = [t for f in sorted(pieces) for t in pieces[f]]
    born = [f for f in sorted(pieces) for _ in pieces[f]]
    F2 = np.vstack([F[whole], np.array(new, np.int64).reshape(-1, 3)])
    parent = np.r_[np.flatnonzero(whole), np.array(born, np.int64)]
    order = np.argsort(parent, kind="stable")
    F2, parent = F2[order], parent[order]
    cycles = [_shortcut(F2, c) for c in cycles]
    side = _sides(V2, F2, cycles)
    if side is None:
        return None
    return V2, F2, parent, cycles, side


def _chord_face(s: Surface, p, r):
    """The face a step of the loop crosses: -1 when it runs along an edge, None when the two
    points share no face."""
    if p[0] == "v" and r[0] == "v":
        return -1 if s.edge_ids(p[1], r[1]) >= 0 else None
    if p[0] == "e" and r[0] == "e":
        if p[1] == r[1]:
            return -1
        common = set(s.EF[p[1]].tolist()) & set(s.EF[r[1]].tolist())
    else:
        (_, v), (_, e, _) = (p, r) if p[0] == "v" else (r, p)
        if v in s.E[e]:
            return -1
        common = set(s.vertex_faces(v).tolist()) & set(s.EF[e].tolist())
    return common.pop() if len(common) == 1 else None


def _split_face(s: Surface, V2, f, on_edge, chords):
    """Triangles of face f cut along its chords: its ring with the edge points in order, split by
    each chord, each convex piece ear-clipped without slivers."""
    tri = s.F[f]
    ring = []
    for k in range(3):
        a, b = int(tri[k]), int(tri[(k + 1) % 3])
        ring.append(a)
        e = int(s.FE[f, k])
        pts = sorted(on_edge.get(e, []))
        if s.E[e, 0] != a:
            pts = sorted((1 - t, v) for t, v in pts)
        ring += [v for _, v in pts]
    polys = [ring]
    for a, b in chords:
        for i, poly in enumerate(polys):
            if a in poly and b in poly:
                ia, ib = poly.index(a), poly.index(b)
                if (ib - ia) % len(poly) in (1, len(poly) - 1):
                    break
                lo, hi = min(ia, ib), max(ia, ib)
                polys[i : i + 1] = [poly[lo : hi + 1], poly[hi:] + poly[: lo + 1]]
                break
        else:
            return None
    origin = V2[tri[0]]
    ex = V2[tri[1]] - origin
    ex /= np.linalg.norm(ex)
    ey = np.cross(s.fn[f], ex)
    out = []
    for poly in polys:
        xy = (V2[poly] - origin) @ np.stack([ex, ey], axis=1)
        out += [[poly[i] for i in t] for t in _ear_clip(xy)]
    return out


def _ear_clip(xy: np.ndarray) -> list[tuple[int, int, int]]:
    """Triangles of a convex polygon whose sides may hold collinear points: clip the fattest ear
    at a corner, never one that leaves the rest flat."""
    idx = list(range(len(xy)))
    out = []

    def area(i, j, k):
        a, b, c = xy[i], xy[j], xy[k]
        return 0.5 * ((b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]))

    while len(idx) > 3:
        total = sum(area(idx[0], idx[i], idx[i + 1]) for i in range(1, len(idx) - 1))
        best = None
        for k in range(len(idx)):
            i, j, l = idx[k - 1], idx[k], idx[(k + 1) % len(idx)]
            ear = area(i, j, l)
            if ear <= 1e-12 * max(total, 1e-30) or total - ear <= 1e-9 * total:
                continue
            sides = [np.linalg.norm(xy[i] - xy[j]), np.linalg.norm(xy[j] - xy[l]), np.linalg.norm(xy[l] - xy[i])]
            quality = ear / max(sides) ** 2
            if best is None or quality > best[0]:
                best = (quality, k)
        if best is None:
            best = (0, int(np.argmax([area(idx[k - 1], idx[k], idx[(k + 1) % len(idx)]) for k in range(len(idx))])))
        k = best[1]
        out.append((idx[k - 1], idx[k], idx[(k + 1) % len(idx)]))
        idx.pop(k)
    out.append(tuple(idx))
    return out


def _shortcut(F2, cyc):
    """a -> x -> b goes a -> b where (a, x, b) is a face: otherwise a cap triangle would copy a
    mesh triangle."""
    faces = {tuple(sorted(f)) for f in F2[np.isin(F2, cyc).sum(axis=1) >= 3].tolist()}
    out = list(cyc)
    changed = True
    while changed and len(out) > 3:
        changed = False
        for i in range(len(out)):
            a, x, b = out[i - 1], out[i], out[(i + 1) % len(out)]
            if tuple(sorted((a, x, b))) in faces:
                out.pop(i)
                changed = True
                break
    return out


def _sides(V2, F2, cycles):
    """The piece mask of the embedded mesh: flood fill without crossing a loop, the piece being
    every component on a loop's left. None unless the mesh is a closed, consistently wound
    2-manifold (every half-edge has exactly one reverse) and every loop has the piece on its
    left only."""
    n, nf = len(V2), len(F2)
    he = F2[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    key = he[:, 0] * n + he[:, 1]
    order = np.argsort(key)
    ordered = key[order]
    if (ordered[1:] == ordered[:-1]).any():
        return None
    at = np.searchsorted(ordered, he[:, 1] * n + he[:, 0]).clip(0, len(key) - 1)
    if (ordered[at] != he[:, 1] * n + he[:, 0]).any():
        return None
    twin = order[at]
    loop = []
    for c in cycles:
        a, b = np.asarray(c, np.int64), np.roll(np.asarray(c, np.int64), -1)
        h = np.searchsorted(ordered, a * n + b).clip(0, len(key) - 1)
        if (ordered[h] != a * n + b).any():
            return None
        loop.append(order[h])
    loop = np.concatenate(loop)
    cut = np.zeros(len(key), bool)
    cut[loop] = True
    cut[twin[loop]] = True
    one = (np.arange(len(key)) < twin) & ~cut
    f0, f1 = np.flatnonzero(one) // 3, twin[one] // 3
    lab = connected_components(sp.csr_matrix((np.ones(len(f0)), (f0, f1)), shape=(nf, nf)), directed=False)[1]
    piece = np.zeros(lab.max() + 1, bool)
    piece[lab[loop // 3]] = True
    if piece[lab[twin[loop] // 3]].any():
        return None
    return piece[lab]


def _upper(name: str) -> str:
    return name[:1].upper() + name[1:]


def _length(V, cyc) -> float:
    P = V[np.asarray(cyc)]
    return float(np.linalg.norm(P - np.roll(P, -1, axis=0), axis=1).sum())


def _despur(cyc: list[int]) -> list[int]:
    """Cancel there-and-back steps (a b a -> a), round the ends too."""
    out: list[int] = []
    for v in cyc:
        if len(out) >= 2 and out[-2] == v:
            out.pop()
        else:
            out.append(v)
    changed = True
    while changed and len(out) > 2:
        changed = False
        if out[0] == out[-1]:
            out.pop()
            changed = True
        elif out[1] == out[-1]:
            out.pop(0)
            changed = True
        elif out[0] == out[-2]:
            out.pop()
            out.pop()
            changed = True
    return out
