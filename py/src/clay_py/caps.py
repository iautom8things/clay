"""Cut surfaces for a curve split (docs/PLUGINS.md 8.1): the pull direction, one cap per seam loop,
and the surgery that turns a seam into two closed pieces.

The input is a seam: a closed, embedded 2-manifold whose seam loops are mesh edges. This module
reads five fields of it, so a `seams.Seam` works as is, and so does anything else with them:

    seam.vertices   (V, 3) float, part frame
    seam.faces      (F, 3) int, outward
    seam.parent     (F,) int, the STL face each face came from
    seam.piece      (F,) bool, True on the piece cut off
    seam.loops      vertex cycles (arrays, or objects with `.vertices`), the piece on the left:
                    the face holding half-edge (a, b) of a loop is on the piece

The pieces come apart along one direction `d`: the piece slides off along +d, and the rest stays.
Each loop gets a cap that is a height field over the plane normal to d, so no cap face can fold
(every cap normal . d > 0) and nothing stops the piece sliding off. Caps are built facing +d, the
rest's side out; the piece uses them reversed. A cap is pushed inside the part where it pokes out,
moving along d only so it stays a height field.

    caps = build_caps(seam, name="Boy")     # raises Refusal: hooked, no_pull_direction, cap_outside
    caps.d                                  # the pull direction
    caps.caps[0]                            # the primary cap (largest); the others are planar fill
    tris, ranges = caps.triangles()         # float32 (T, 3, 3), each cap's (start, count), primary first
    pieces = split(seam, caps, name="Boy")  # surgery, checked; raises thin_piece, hooked, cap_outside

Refusals raise `Refusal`, a `UserError` whose message is the panel text, with its `code`
(docs/PLUGINS.md 8.1) and `where`, points in the part frame to mark.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field

import manifold3d as mf
import numpy as np
import scipy.sparse as sp
import shapely
import trimesh
from scipy.sparse.linalg import splu
from scipy.spatial import Delaunay, QhullError, cKDTree

from clay_py.events import UserError

DIRECTIONS = 500  # coarse Fibonacci directions over the sphere
FINE, FINE_DEG = 200, 15.0  # then this many within this cone of the best
CAP_EDGE = 0.8  # mm, interior spacing of a cap
MINIMAL_ITERS = 6  # minimal-graph iterations after the harmonic start
MARGIN = 0.4  # mm a cap point stays inside the part (half its distance to the rim, if less)
PUSH_ROUNDS = 8
PUSH_STEP = 0.2  # mm between the positions a stuck cap point tries along d
PUSH_TRIES = (16, 48, 192, 768)  # positions a stuck point tries, nearest first, batch by batch
OUTSIDE_TOL = 0.02  # mm a cap sample may sit outside before it counts as poking out
RIM_SKIP = 0.05  # mm: samples this close to the rim are on the skin, not checked
RIM_BAND = 1.5  # mm from the rim where thickness isn't judged
THIN = 1.0  # mm behind a cap
THIN_SPOTS = 3  # this many thinner spots refuse the cut
OVERLAP = 0.05  # mm3 the two pieces may share
EXTRACT_RAYS = 1500
EXTRACT_SKIP = 0.05  # mm: hits closer than this are where the pieces touch
EPS = 1e-3  # mm: a ray hit closer than this is the surface it starts on
NEAR_CELL = 0.5  # mm, spatial hash cell for distance queries
GRID_PAD = 2.0  # mm the hash reaches past the queries that built it
RAY = np.array([1e-3 * math.sqrt(2.0), 1e-3 * math.sqrt(3.0), 1.0]) / math.sqrt(1.0 + 5e-6)  # inside tests cast along this
CHUNK = 4.0  # mm per ray_cast segment


class Refusal(UserError):
    """A cut this module won't make: its code (docs/PLUGINS.md 8.1), the panel text as the message,
    and `where`, points to mark in the part frame."""

    def __init__(self, code: str, text: str, where=(), **data):
        super().__init__(text)
        self.code = code
        self.text = text
        self.where = np.asarray(where, np.float64).reshape(-1, 3)
        self.data = data

    def as_dict(self) -> dict:
        return {"code": self.code, "text": self.text, "where": np.round(self.where, 3).tolist(), **self.data}


def slide_text() -> str:
    return "This piece can't slide off in a straight line. Cut it lower, or add a cut at the marked spot."


def outside_text(seam, name: str) -> str:
    """cap_outside's text: a drawn curve can move; a tapped piece can grow or shrink."""
    drawn = any(getattr(lp, "drawn", False) for lp in seam.loops)
    return f"The cut would poke out of {name} here: {'move the curve' if drawn else 'mark a bigger or smaller piece'}."


# --------------------------------------------------------------------------- solids


class Solid:
    """A closed mesh and the queries a cut needs: Manifold for inside tests, rays and booleans,
    a spatial hash for distances to the surface nearby. `parent` tags faces with their STL face
    (-1 for faces the cut made)."""

    def __init__(self, vertices, faces, parent=None):
        self.vertices = np.ascontiguousarray(vertices, np.float64)
        self.faces = np.ascontiguousarray(faces, np.int64)
        self.parent = np.full(len(self.faces), -1, np.int64) if parent is None else np.asarray(parent, np.int64)
        self.id = mf.Manifold.reserve_ids(1)
        self.manifold = mf.Manifold(
            mf.Mesh64(
                self.vertices,
                self.faces.astype(np.uint64),
                run_index=np.array([0, 3 * len(self.faces)], np.uint64),
                run_original_id=np.array([self.id], np.uint32),
                face_id=np.arange(len(self.faces), dtype=np.uint64),
            )
        )
        if self.manifold.status() != mf.Error.NoError:
            raise ValueError(f"not a closed solid: {self.manifold.status()}")
        self.lo, self.hi = self.vertices.min(axis=0) - 1.0, self.vertices.max(axis=0) + 1.0
        self._tri = None
        self._box = None  # each triangle's bounds
        self._grids: dict = {}

    @classmethod
    def of(cls, m: mf.Manifold, sources=()) -> Solid:
        """A Manifold result as a Solid, its faces tagged through the sources they came from."""
        mesh = m.to_mesh64()
        V = np.array(mesh.vert_properties[:, :3], np.float64)
        F = np.array(mesh.tri_verts, np.int64)
        parent = np.full(len(F), -1, np.int64)
        fid = np.asarray(mesh.face_id, np.int64)
        runs = np.asarray(mesh.run_index, np.int64) // 3
        ids = np.asarray(mesh.run_original_id)
        by_id = {s.id: s for s in sources}
        for k, rid in enumerate(ids):
            src = by_id.get(int(rid))
            if src is not None:
                a, b = runs[k], runs[k + 1]
                parent[a:b] = src.parent[fid[a:b]]
        return cls(V, F, parent)

    @property
    def volume(self) -> float:
        return float(self.manifold.volume())

    @property
    def triangles(self) -> np.ndarray:
        if self._tri is None:
            self._tri = self.vertices[self.faces]
        return self._tri

    def mesh(self) -> trimesh.Trimesh:
        m = trimesh.Trimesh(self.vertices, self.faces, process=False)
        m.face_attributes["parent"] = self.parent.copy()
        return m

    def cast(self, origin, direction, lo: float = 0.0, hi: float = math.inf, stop: float | None = None) -> np.ndarray:
        """Where the ray from `origin` along unit `direction` crosses the surface between lo and hi
        (signed distances, sorted). Manifold culls a ray by its segment's bounding box, which a
        long slanted segment makes as big as the part, so the ray goes in CHUNK steps. With
        `stop`, it ends at the first step holding a hit past `stop`."""
        o, dd = np.asarray(origin, float), np.asarray(direction, float)
        with np.errstate(divide="ignore", invalid="ignore"):
            a, b = (self.lo - o) / dd, (self.hi - o) / dd
        t0 = np.nanmax(np.where(dd != 0, np.minimum(a, b), -math.inf))
        t1 = np.nanmin(np.where(dd != 0, np.maximum(a, b), math.inf))
        t, end = max(lo, t0), min(hi, t1)
        out = []
        while t < end:
            te = min(t + CHUNK, end)
            for h in self.manifold.ray_cast((o + dd * t).tolist(), (o + dd * te).tolist()):
                out.append(t + h.distance * (te - t))
            if stop is not None and out and out[-1] > stop:
                break
            t = te
        out = np.sort(np.round(np.array(out, np.float64), 9))
        return out[np.r_[True, out[1:] != out[:-1]]] if len(out) > 1 else out

    def hits(self, origin, direction) -> np.ndarray:
        """Where the whole line through `origin` along `direction` crosses the surface."""
        return self.cast(origin, direction, -math.inf, math.inf)

    def inside(self, points) -> np.ndarray:
        """Parity of a ray close to +z: Manifold casts it fast (a thin bounding box), and its
        slight tilt keeps it off the edges of axis-aligned meshes."""
        P = np.asarray(points, float).reshape(-1, 3)
        out = np.zeros(len(P), bool)
        top = self.hi[2] + 1.0
        for i, p in enumerate(P):
            end = p + RAY * (top - p[2]) / RAY[2]
            out[i] = len(self.manifold.ray_cast(p.tolist(), end.tolist())) % 2 == 1
        return out

    def depth(self, points, direction, skip: float = EPS) -> np.ndarray:
        """How far each point's ray along `direction` runs before it leaves the solid: the first
        hit past `skip`. 0 where there is none."""
        P = np.asarray(points, float).reshape(-1, 3)
        out = np.zeros(len(P))
        for i, p in enumerate(P):
            t = self.cast(p, direction, 0.0, math.inf, stop=skip)
            t = t[t > skip]
            out[i] = t[0] if len(t) else 0.0
        return out

    def near(self, points, cutoff: float):
        """Distance from each point to the surface, exact up to `cutoff` and `cutoff` beyond it,
        with the closest point and face (-1 beyond)."""
        P = np.asarray(points, float).reshape(-1, 3)
        n = len(P)
        dist = np.full(n, float(cutoff))
        closest = P.copy()
        face = np.full(n, -1, np.int64)
        if n == 0:
            return dist, closest, face
        g = self._grid(float(cutoff), P.min(axis=0) - cutoff, P.max(axis=0) + cutoff)
        if g is None:
            return dist, closest, face
        lo, cell, dims, key, owner = g
        ijk = np.floor((P - lo) / cell).astype(np.int64)
        pkey = (ijk[:, 0] * dims[1] + ijk[:, 1]) * dims[2] + ijk[:, 2]
        start, end = np.searchsorted(key, pkey, "left"), np.searchsorted(key, pkey, "right")
        cnt = end - start
        if cnt.sum() == 0:
            return dist, closest, face
        pid = np.repeat(np.arange(n), cnt)
        j = np.arange(len(pid)) - np.repeat(np.cumsum(cnt) - cnt, cnt) + np.repeat(start, cnt)
        tid = owner[j]
        cp = trimesh.triangles.closest_point(self.triangles[tid], P[pid])
        dd = np.linalg.norm(cp - P[pid], axis=1)
        best = np.lexsort((dd, pid))
        first = best[np.r_[True, pid[best][1:] != pid[best][:-1]]]
        hit = dd[first] < cutoff
        p = pid[first][hit]
        dist[p], closest[p], face[p] = dd[first][hit], cp[first][hit], tid[first][hit]
        return dist, closest, face

    def _grid(self, cutoff: float, lo, hi):
        """The spatial hash near() reads: each triangle in every cell within `cutoff` of it, over a
        box holding lo..hi. Kept per cutoff and grown by GRID_PAD when a query leaves it, so a
        cap pushed round after round hashes its neighbourhood once. None when no triangle is near."""
        have = self._grids.get(cutoff)
        if have is not None and np.all(lo >= have[0]) and np.all(hi <= have[1]):
            return have[2]
        if have is not None:
            lo, hi = np.minimum(lo, have[0]), np.maximum(hi, have[1])
        lo, hi = lo - GRID_PAD, hi + GRID_PAD
        if self._box is None:
            self._box = (self.triangles.min(axis=1), self.triangles.max(axis=1))
        tmin, tmax = self._box
        cand = np.flatnonzero(np.all(tmax >= lo - cutoff, axis=1) & np.all(tmin <= hi + cutoff, axis=1))
        cell = max(cutoff, NEAR_CELL)
        dims = np.floor((hi - lo) / cell).astype(np.int64) + 1
        if len(cand) == 0:
            self._grids[cutoff] = (lo, hi, None)
            return None
        a = np.clip(np.floor((tmin[cand] - cutoff - lo) / cell).astype(np.int64), 0, dims - 1)
        b = np.clip(np.floor((tmax[cand] + cutoff - lo) / cell).astype(np.int64), 0, dims - 1)
        span = b - a + 1
        count = span.prod(axis=1)
        rep = np.repeat(np.arange(len(cand)), count)
        k = np.arange(len(rep)) - np.repeat(np.cumsum(count) - count, count)
        sx, sy = span[rep, 0], span[rep, 1]
        key = ((a[rep, 0] + k % sx) * dims[1] + a[rep, 1] + (k // sx) % sy) * dims[2] + a[rep, 2] + k // (sx * sy)
        order = np.argsort(key, kind="stable")
        grid = (lo, cell, dims, key[order], cand[rep[order]])
        self._grids[cutoff] = (lo, hi, grid)
        return grid

    def signed(self, points, cutoff: float) -> np.ndarray:
        """Signed distance to the surface, positive inside, clipped to +-cutoff."""
        dist, _, _ = self.near(points, cutoff)
        return np.where(self.inside(points), dist, -dist)


# --------------------------------------------------------------------------- the seam


def _loops(seam) -> list[np.ndarray]:
    return [np.asarray(getattr(lp, "vertices", lp), np.int64) for lp in seam.loops]


def _parent(seam) -> np.ndarray:
    p = getattr(seam, "parent", None)
    return np.arange(len(seam.faces), dtype=np.int64) if p is None else np.asarray(p, np.int64)


def oriented(seam) -> list[np.ndarray]:
    """The seam's loops with the piece on their left, each checked to run along the border."""
    F = np.asarray(seam.faces, np.int64)
    piece = np.asarray(seam.piece, bool)
    nv = len(seam.vertices)
    he = F[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    on = np.repeat(piece, 3)
    keys = he[:, 0] * nv + he[:, 1]
    piece_he, rest_he = set(keys[on].tolist()), set(keys[~on].tolist())
    out = []
    for cyc in _loops(seam):
        k = cyc * nv + np.roll(cyc, -1)
        if all(x in piece_he for x in k.tolist()):
            out.append(cyc)
        elif all(x in rest_he for x in k.tolist()):
            out.append(cyc[::-1].copy())
        else:
            raise ValueError("a seam loop doesn't run along the piece's border")
    return out


# --------------------------------------------------------------------------- pull direction


def vector_area(L: np.ndarray) -> np.ndarray:
    return 0.5 * np.cross(L, np.roll(L, -1, axis=0)).sum(axis=0)


def frame(d) -> tuple[np.ndarray, np.ndarray]:
    """u, v with (u, v, d) right-handed and orthonormal."""
    d = np.asarray(d, float)
    a = np.eye(3)[int(np.argmin(np.abs(d)))]
    u = np.cross(a, d)
    u /= np.linalg.norm(u)
    return u, np.cross(d, u)


def fibonacci(n: int, cone_deg: float = 180.0, axis=None) -> np.ndarray:
    """n directions spread evenly over the sphere, or over a cone round `axis`."""
    i = np.arange(n) + 0.5
    cos = 1.0 - (1.0 - math.cos(math.radians(cone_deg))) * i / n
    sin = np.sqrt(np.clip(1.0 - cos * cos, 0.0, 1.0))
    th = math.pi * (1.0 + math.sqrt(5.0)) * i
    D = np.stack([np.cos(th) * sin, np.sin(th) * sin, cos], axis=1)
    if axis is None:
        return D
    u, v = frame(axis)
    return D @ np.stack([u, v, np.asarray(axis, float)])


def _simple(L: np.ndarray, d) -> bool:
    u, v = frame(d)
    poly = shapely.Polygon(np.stack([L @ u, L @ v], axis=1))
    return bool(poly.is_valid) and poly.area > 1e-9


def pull_direction(loops: list[np.ndarray]) -> tuple[np.ndarray, float]:
    """The direction the piece slides off along, and its score: the worst loop's projected area
    over its vector area (1 for a planar loop seen square on). Every loop must face +d and
    project to a simple polygon. Raises hooked or no_pull_direction."""
    VA = np.array([vector_area(np.asarray(L, float)) for L in loops])
    norm = np.maximum(np.linalg.norm(VA, axis=1), 1e-12)
    where = np.concatenate([np.asarray(L, float) for L in loops])

    def best(D):
        cos = (D @ VA.T) / norm
        score = cos.min(axis=1)
        for j in np.flatnonzero(score > 0)[np.argsort(-score[score > 0], kind="stable")]:
            if all(_simple(np.asarray(L, float), D[j]) for L in loops):
                return D[j], float(score[j])
        return None, float(score.max()) if len(score) else -1.0

    D = fibonacci(DIRECTIONS)
    d, top = best(D)
    if d is None:
        if top <= 0:
            raise Refusal("hooked", slide_text(), where)
        raise Refusal("no_pull_direction", slide_text(), where)
    # Each loop's own normal and their mean join the fine search: a planar cut pulls square.
    exact = np.vstack([VA / norm[:, None], VA.sum(axis=0) / max(np.linalg.norm(VA.sum(axis=0)), 1e-12)])
    d2, s2 = best(np.vstack([d[None], exact, fibonacci(FINE, FINE_DEG, d)]))
    return d2, s2


# --------------------------------------------------------------------------- caps


@dataclass
class Cap:
    loop: np.ndarray  # the seam's vertex ids round the rim, in order
    index: int  # which of the seam's loops
    points: np.ndarray  # (N, 3), the first len(loop) are the rim
    triangles: np.ndarray  # (M, 3) into points, facing +d, holding the loop's half-edges a -> b
    primary: bool = False
    pushed: int = 0  # interior points pinned back inside
    min_inside: float = math.inf  # mm, the closest an interior point comes to the skin

    @property
    def n(self) -> int:
        return len(self.loop)

    @property
    def area(self) -> float:
        X, T = self.points, self.triangles
        return float(0.5 * np.linalg.norm(np.cross(X[T[:, 1]] - X[T[:, 0]], X[T[:, 2]] - X[T[:, 0]]), axis=1).sum())

    @property
    def length(self) -> float:
        L = self.points[: self.n]
        return float(np.linalg.norm(np.roll(L, -1, axis=0) - L, axis=1).sum())

    def normals(self) -> np.ndarray:
        X, T = self.points, self.triangles
        nrm = np.cross(X[T[:, 1]] - X[T[:, 0]], X[T[:, 2]] - X[T[:, 0]])
        return nrm / np.maximum(np.linalg.norm(nrm, axis=1, keepdims=True), 1e-30)


@dataclass
class Caps:
    d: np.ndarray  # the piece slides off along +d
    u: np.ndarray
    v: np.ndarray
    score: float
    caps: list[Cap]  # primary first
    solid: Solid  # the whole part
    warnings: list[str] = field(default_factory=list)

    @property
    def primary(self) -> Cap:
        return self.caps[0]

    def triangles(self) -> tuple[np.ndarray, list[tuple[int, int]]]:
        """Every cap as float32 non-indexed triangles in the part frame, primary first, facing
        +d, and each cap's (start, count) in triangles."""
        out, ranges, at = [], [], 0
        for c in self.caps:
            out.append(c.points[c.triangles])
            ranges.append((at, len(c.triangles)))
            at += len(c.triangles)
        return np.concatenate(out).astype(np.float32), ranges

    def replace(self, cap: Cap) -> Caps:
        caps = [cap if c.index == cap.index else c for c in self.caps]
        return Caps(self.d, self.u, self.v, self.score, caps, self.solid, list(self.warnings))


def build_caps(seam, name: str = "the part") -> Caps:
    """The pull direction and a cap for each loop, pushed inside the part."""
    V = np.asarray(seam.vertices, np.float64)
    loops = oriented(seam)
    d, score = pull_direction([V[c] for c in loops])
    u, v = frame(d)
    solid = Solid(V, seam.faces)
    text = outside_text(seam, name)
    caps = [_cap(V, c, k, d, u, v, solid, text) for k, c in enumerate(loops)]
    caps.sort(key=lambda c: (-c.area, c.index))
    caps[0].primary = True
    warnings = []
    pushed = sum(c.pushed for c in caps)
    if pushed:
        warnings.append(f"{pushed} cut point{'s' if pushed > 1 else ''} moved back inside {name}.")
    return Caps(d, u, v, score, caps, solid, warnings)


def _cap(V, loop, index, d, u, v, solid, text) -> Cap:
    L = V[loop]
    n = len(loop)
    p2 = np.stack([L @ u, L @ v], axis=1)
    pts, tris = triangulate(p2)
    h = np.zeros(len(pts))
    h[:n] = L @ d
    h = minimal_graph(pts, tris, h, n)
    X = pts[:, :1] * u + pts[:, 1:2] * v + h[:, None] * d
    X[:n] = L
    he = set(map(tuple, tris[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2).tolist()))
    if (0, 1) not in he:
        raise ValueError("cap triangulation lost the loop's direction")
    cap = Cap(np.asarray(loop, np.int64), index, X, tris)
    _push(cap, d, solid, text)
    return cap


def triangulate(p2: np.ndarray, edge: float = CAP_EDGE) -> tuple[np.ndarray, np.ndarray]:
    """A counter-clockwise simple polygon triangulated with interior points about `edge` apart.
    The polygon's vertices come first, in order, and no polygon edge is split. Interior points sit
    on a hex grid at least half a spacing in from the outline, so Delaunay keeps every polygon edge
    and no triangle is a sliver; where it doesn't (a sharp notch), Manifold refines a 1 um prism
    over the polygon instead and its top is kept."""
    seg = np.linalg.norm(np.roll(p2, -1, axis=0) - p2, axis=1)
    target = max(edge, 1.05 * float(seg.max()))
    out = _delaunay(p2, target)
    return out if out is not None else _refined(p2, target)


def _delaunay(p2, target):
    n = len(p2)
    poly = shapely.Polygon(p2)
    inner = poly.buffer(-0.5 * target)
    grid = np.zeros((0, 2))
    if not inner.is_empty:
        x0, y0, x1, y1 = inner.bounds
        ys = np.arange(y0, y1 + target, target * math.sqrt(3) / 2)
        xs = np.arange(x0, x1 + target, target)
        gx, gy = np.meshgrid(xs, ys)
        gx = gx + (np.arange(len(ys))[:, None] % 2) * target / 2
        grid = np.column_stack([gx.ravel(), gy.ravel()])
        grid = grid[shapely.contains_xy(inner, grid[:, 0], grid[:, 1])]
    P = np.vstack([p2, grid])
    try:
        T = Delaunay(P).simplices.astype(np.int64)
    except QhullError:
        return None
    a, b, c = P[T[:, 0]], P[T[:, 1]], P[T[:, 2]]
    cross = (b - a)[:, 0] * (c - a)[:, 1] - (b - a)[:, 1] * (c - a)[:, 0]
    T[cross < 0] = T[cross < 0][:, ::-1]
    mid = (a + b + c) / 3
    T = T[shapely.contains_xy(poly, mid[:, 0], mid[:, 1]) & (np.abs(cross) > 1e-12)]
    he = set(map(tuple, T[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2).tolist()))
    i = np.arange(n)
    rim = all((int(k), int((k + 1) % n)) in he for k in i)
    # A triangulated polygon with N points, n on the outline, has 2N - n - 2 triangles.
    if not rim or len(T) != 2 * len(P) - n - 2:
        return None
    return P, T


def _refined(p2, target):
    n = len(p2)
    tris = np.asarray(mf.triangulate([p2]), np.int64).reshape(-1, 3)
    h = 1e-3
    Vt = np.vstack([np.column_stack([p2, np.zeros(n)]), np.column_stack([p2, np.full(n, h)])])
    i = np.arange(n)
    j = (i + 1) % n
    sides = np.concatenate([np.stack([i, j, j + n], 1), np.stack([i, j + n, i + n], 1)])
    F = np.vstack([tris[:, ::-1], tris + n, sides])
    m = mf.Manifold(mf.Mesh64(np.ascontiguousarray(Vt), F.astype(np.uint64)))
    if m.status() != mf.Error.NoError:
        return p2.copy(), tris
    mesh = m.refine_to_length(target).to_mesh64()
    P = np.array(mesh.vert_properties[:, :3], np.float64)
    T = np.array(mesh.tri_verts, np.int64)
    T = T[np.all(P[T][:, :, 2] > h / 2, axis=1)]
    used = np.unique(T)
    dist, idx = cKDTree(P[used, :2]).query(p2)
    rim = used[idx]
    if dist.max() > 1e-7 * max(1.0, float(np.ptp(p2))) or len(np.unique(rim)) != n:
        return p2.copy(), tris
    inner = np.setdiff1d(used, rim)
    new = np.full(len(P), -1, np.int64)
    new[rim] = np.arange(n)
    new[inner] = n + np.arange(len(inner))
    return np.vstack([p2, P[inner, :2]]), new[T]


def cotan_laplacian(X: np.ndarray, T: np.ndarray) -> sp.csr_matrix:
    """Cotangent Laplacian, weights clamped to [0, 25] so it stays an M-matrix (a solve never
    overshoots its boundary)."""
    n = len(X)
    I, J, W = [], [], []
    for k in range(3):
        i, j, o = T[:, k], T[:, (k + 1) % 3], T[:, (k + 2) % 3]
        a, b = X[i] - X[o], X[j] - X[o]
        if X.shape[1] == 3:
            cr = np.linalg.norm(np.cross(a, b), axis=1)
        else:
            cr = np.abs(a[:, 0] * b[:, 1] - a[:, 1] * b[:, 0])
        w = 0.5 * np.clip((a * b).sum(axis=1) / np.maximum(cr, 1e-12), 0.0, 50.0) + 1e-9
        I += [i, j]
        J += [j, i]
        W += [w, w]
    A = sp.coo_matrix((np.concatenate(W), (np.concatenate(I), np.concatenate(J))), shape=(n, n)).tocsr()
    return (sp.diags(np.asarray(A.sum(axis=1)).ravel()) - A).tocsr()


def _solve(Lap: sp.csr_matrix, h: np.ndarray, free: np.ndarray) -> np.ndarray:
    if not free.any():
        return h
    A = Lap[free][:, free].tocsc()
    B = Lap[free][:, ~free]
    out = h.copy()
    out[free] = splu(A).solve(-(B @ h[~free]))
    return out


def minimal_graph(p2: np.ndarray, tris: np.ndarray, h: np.ndarray, n: int, iters: int = MINIMAL_ITERS) -> np.ndarray:
    """Heights over the plane with the first n fixed: harmonic, then minimal-graph iterations that
    solve the height alone with 3D cotangent weights."""
    free = np.arange(len(p2)) >= n
    h = _solve(cotan_laplacian(p2, tris), h, free)
    for _ in range(iters):
        h = _solve(cotan_laplacian(np.column_stack([p2, h]), tris), h, free)
    return h


def _push(cap: Cap, d, solid: Solid, text: str) -> None:
    """Pin interior points that sit under the margin inside, each at the nearest place along d
    with room, and solve the rest again. A triangle that still pokes out between its corners (a
    cap cutting across an inner corner) has that edge split, and the new point is pushed in turn."""
    X, T, n = cap.points, cap.triangles, cap.n
    if len(X) == n:
        return
    rim = Rim(X[:n])
    h = X @ d
    base = X - h[:, None] * d
    pinned = np.zeros(len(X), bool)
    cutoff = MARGIN + 0.2
    for r in range(PUSH_ROUNDS + 1):
        P = X[n:]
        need = np.minimum(MARGIN, 0.5 * rim.distance(P))
        sd = solid.signed(P, cutoff)
        bad = np.flatnonzero(sd < need - 1e-3)
        cap.min_inside = float(sd.min())
        edges, at = _poking(X, T, n, rim, solid)
        if len(bad) == 0 and len(edges) == 0:
            break
        if r == PUSH_ROUNDS:
            raise Refusal("cap_outside", text, np.vstack([P[bad], at]))
        if len(bad):
            h[n + bad] += _room(solid, P[bad], d, need[bad], sd[bad])
            pinned[n + bad] = True
        if len(edges):
            T, base, h, pinned = bisect(T, base, h, pinned, edges)
        cap.pushed = int(pinned.sum())
        free = (np.arange(len(h)) >= n) & ~pinned
        h = _solve(cotan_laplacian(base + h[:, None] * d, T), h, free)
        X = base + h[:, None] * d
        X[:n] = cap.points[:n]
    cap.points, cap.triangles = X, T


def _poking(X, T, n, rim, solid) -> tuple[np.ndarray, np.ndarray]:
    """Interior edges to split where a cap triangle leaves the part between its corners: an edge
    whose midpoint is outside, or a triangle's longest interior edge when its centroid is. Also
    returns the points outside."""
    E, key, rim_edge, length = edge_table(X, T, n)
    mids = 0.5 * (X[E[..., 0]] + X[E[..., 1]])
    pts = np.vstack([X[T].mean(axis=1), mids.reshape(-1, 3)])
    check = rim.distance(pts) > RIM_SKIP
    out = np.zeros(len(pts), bool)
    out[check] = solid.signed(pts[check], MARGIN) < -OUTSIDE_TOL
    if not out.any():
        return np.zeros(0, np.int64), np.zeros((0, 3))
    m = len(T)
    want = out[m:].reshape(-1, 3) & ~rim_edge
    rows = np.flatnonzero(out[:m] & (length.max(axis=1) > 0))
    want[rows, np.argmax(length, axis=1)[rows]] = True
    return independent(key, want), pts[out]


def edge_table(X, T, n):
    """Each triangle's three edges: vertex pairs (sorted), keys a * N + b, whether each is a rim
    edge (never split), and lengths (-1 on rim edges)."""
    E = np.sort(T[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 3, 2), axis=2)
    key = E[..., 0] * len(X) + E[..., 1]
    gap = E[..., 1] - E[..., 0]
    rim_edge = (E[..., 1] < n) & ((gap == 1) | (gap == n - 1))
    length = np.linalg.norm(X[E[..., 0]] - X[E[..., 1]], axis=2)
    length[rim_edge] = -1.0
    return E, key, rim_edge, length


def independent(key: np.ndarray, want: np.ndarray) -> np.ndarray:
    """Edge keys to split, at most one per triangle, so splitting them all stays conforming."""
    picked, used = [], set()
    for t, k in sorted(zip(*np.nonzero(want)), key=lambda tk: int(key[tk])):
        e = int(key[t, k])
        if e in used:
            continue
        sharing = np.flatnonzero((key == e).any(axis=1)).tolist()
        if any(x in used for x in sharing):
            continue
        picked.append(e)
        used.add(e)
        used.update(sharing)
    return np.array(picked, np.int64)


def bisect(T, base, h, pinned, edges):
    """Split each edge (keyed a * N + b, a < b) at its midpoint, and its two triangles in two."""
    N = len(h)
    a, b = edges // N, edges % N
    ids = N + np.arange(len(edges))
    new = dict(zip(edges.tolist(), ids.tolist()))
    base = np.vstack([base, 0.5 * (base[a] + base[b])])
    h = np.concatenate([h, 0.5 * (h[a] + h[b])])
    pinned = np.concatenate([pinned, np.zeros(len(edges), bool)])
    out = []
    for t in T.tolist():
        for k in range(3):
            p, q, r = t[k], t[(k + 1) % 3], t[(k + 2) % 3]
            m = new.get(min(p, q) * N + max(p, q))
            if m is not None:
                out += [[p, m, r], [m, q, r]]
                break
        else:
            out.append(t)
    return np.array(out, np.int64), base, h, pinned


class Rim:
    """Distances to a closed polyline: the segments next to its nearest few vertices."""

    def __init__(self, L: np.ndarray):
        self.L = np.asarray(L, float)
        self.tree = cKDTree(self.L)

    def distance(self, P) -> np.ndarray:
        P = np.asarray(P, float).reshape(-1, 3)
        n = len(self.L)
        if len(P) == 0:
            return np.zeros(0)
        _, idx = self.tree.query(P, k=min(4, n))
        idx = idx.reshape(len(P), -1)
        best = np.full(len(P), np.inf)
        for k in range(idx.shape[1]):
            for a in (idx[:, k], (idx[:, k] - 1) % n):
                A, B = self.L[a], self.L[(a + 1) % n]
                AB = B - A
                t = np.clip(np.einsum("ij,ij->i", P - A, AB) / np.maximum(np.einsum("ij,ij->i", AB, AB), 1e-30), 0, 1)
                best = np.minimum(best, np.linalg.norm(A + t[:, None] * AB - P, axis=1))
        return best


def samples(X: np.ndarray, T: np.ndarray) -> np.ndarray:
    """Each triangle's centroid and edge midpoints."""
    tri = X[T]
    mids = 0.5 * (tri + np.roll(tri, -1, axis=1))
    return np.vstack([tri.mean(axis=1), mids.reshape(-1, 3)])


def _room(solid: Solid, P, d, need, sd) -> np.ndarray:
    """For each point, the move along d to the nearest position at least `need` inside. A point
    outside goes into the nearest stretch of the solid along d, up to THIN past its entry, so the
    material on both sides of the cap keeps some thickness. Without room anywhere, the roomiest
    position if the move is worth it. Positions are tried nearest first, in growing batches."""
    lists = []
    for i, p in enumerate(P):
        s = solid.hits(p, d)
        spans = s[: len(s) // 2 * 2].reshape(-1, 2)
        ranked = sorted(spans.tolist(), key=lambda ab: 0.0 if ab[0] <= 0 <= ab[1] else min(abs(ab[0]), abs(ab[1])))
        mine = []
        for a, b in ranked:
            lo, hi = a + need[i], b - need[i]
            grid = np.array([(a + b) / 2]) if hi < lo else np.append(np.arange(lo, hi, PUSH_STEP), hi)
            if a <= 0 <= b:
                target = 0.0
            elif abs(a) <= abs(b):
                target = a + min((b - a) / 2, need[i] + THIN)
            else:
                target = b - min((b - a) / 2, need[i] + THIN)
            mine.append(grid[np.argsort(np.abs(grid - target), kind="stable")])
        lists.append(np.concatenate(mine) if mine else np.zeros(0))
    out = np.zeros(len(P))
    best_sd, best_s = sd.copy(), np.zeros(len(P))
    open_ = np.ones(len(P), bool)
    at = 0
    for size in PUSH_TRIES:
        idx = [i for i in np.flatnonzero(open_) if len(lists[i]) > at]
        if not idx:
            break
        owner = np.concatenate([np.full(len(lists[i][at : at + size]), i) for i in idx])
        tries = np.concatenate([lists[i][at : at + size] for i in idx])
        # Every position lies inside a stretch of the solid: only its distance is unknown.
        dist, _, _ = solid.near(P[owner] + tries[:, None] * d, MARGIN + 0.2)
        for i in idx:
            k = np.flatnonzero(owner == i)
            good = k[dist[k] >= need[i] - 1e-3]
            if len(good):
                out[i] = tries[good[0]]
                open_[i] = False
                continue
            gain = dist[k] - 0.01 * np.abs(tries[k])
            j = k[np.argmax(gain)]
            if dist[j] - 0.01 * abs(tries[j]) > best_sd[i] - 0.01 * abs(best_s[i]):
                best_sd[i], best_s[i] = dist[j], tries[j]
        at += size
    for i in np.flatnonzero(open_):
        if best_sd[i] > sd[i] + 0.05:
            out[i] = best_s[i]
    return out


# --------------------------------------------------------------------------- surgery


@dataclass
class Pieces:
    rest: Solid
    piece: Solid
    checks: list[dict]
    volume: float  # the whole part's, mm3
    thickness: float | None  # mm behind a cap away from the rim; None when no points can be sampled


def surgery(seam, caps: Caps) -> tuple[Solid, Solid]:
    """The rest is its faces plus every cap; the piece its faces plus every cap reversed. They
    share the seam's vertices, so nothing is boolean'd and every skin face keeps its parent."""
    V0 = np.asarray(seam.vertices, np.float64)
    F0 = np.asarray(seam.faces, np.int64)
    piece = np.asarray(seam.piece, bool)
    parent = _parent(seam)
    verts, cap_faces, base = [V0], [], len(V0)
    for c in caps.caps:
        ids = np.concatenate([c.loop, base + np.arange(len(c.points) - c.n)])
        cap_faces.append(ids[c.triangles])
        verts.append(c.points[c.n :])
        base += len(c.points) - c.n
    V = np.vstack(verts)
    FC = np.vstack(cap_faces)
    none = np.full(len(FC), -1, np.int64)
    rest = _compact(V, np.vstack([F0[~piece], FC]), np.concatenate([parent[~piece], none]))
    cut = _compact(V, np.vstack([F0[piece], FC[:, ::-1]]), np.concatenate([parent[piece], none]))
    return rest, cut


def _compact(V, F, parent) -> Solid:
    used = np.unique(F)
    remap = np.full(len(V), -1, np.int64)
    remap[used] = np.arange(len(used))
    return Solid(V[used], remap[F], parent)


def split(seam, caps: Caps, name: str = "the part") -> Pieces:
    """Surgery, then the checks that need both pieces: each one solid, no shared volume,
    thickness behind the caps, and the piece sliding off along d."""
    rest, piece = surgery(seam, caps)
    for s, what in ((rest, "the rest"), (piece, "the piece")):
        if len(s.manifold.decompose()) != 1:
            raise ValueError(f"{what} falls apart: the seam must leave one island on each side")
    shared = overlap(rest, piece)
    if shared >= OVERLAP:
        raise Refusal("cap_outside", outside_text(seam, name), _middle(rest.manifold ^ piece.manifold))
    thick = thickness(caps, rest, piece, name)
    blocked = extraction(piece, rest, caps.d)
    if len(blocked):
        raise Refusal("hooked", slide_text(), blocked)
    checks = [
        {"code": "slides_off", "ok": True, "text": "Slides off straight"},
        {"code": "inside", "ok": True, "text": "The cut stays inside"},
        ({"code": "thickness", "ok": thick >= THIN, "mm": round(thick, 2), "text": f"At least {thick:.1f} mm behind the cut"}
         if thick is not None else
         {"code": "thickness", "ok": False, "text": "Thickness could not be measured away from the cut edge"}),
    ]
    return Pieces(rest, piece, checks, caps.solid.volume, thick)


def overlap(a: Solid, b: Solid) -> float:
    return float((a.manifold ^ b.manifold).volume())


def _middle(m: mf.Manifold) -> np.ndarray:
    bb = np.asarray(m.bounding_box(), float)
    return ((bb[:3] + bb[3:]) / 2)[None]


def thickness(caps: Caps, rest: Solid, piece: Solid, name: str) -> float | None:
    """Material behind every cap point away from the rim, along d into the piece and against d
    into the rest. THIN_SPOTS spots under THIN refuse the cut. No eligible points means no measurement."""
    d = caps.d
    pts = []
    for c in caps.caps:
        far = Rim(c.points[: c.n]).distance(c.points[c.n :]) > RIM_BAND
        pts.append(c.points[c.n :][far])
    P = np.concatenate(pts) if pts else np.zeros((0, 3))
    if len(P) == 0:
        return None
    tp = piece.depth(P, d)
    tr = rest.depth(P, -d)
    thin_p, thin_r = tp < THIN, tr < THIN
    if (thin_p | thin_r).sum() >= THIN_SPOTS:
        if thin_p.sum() >= thin_r.sum():
            who, t, k = "The piece", tp[thin_p].min(), thin_p
        else:
            who, t, k = name[:1].upper() + name[1:], tr[thin_r].min(), thin_r
        raise Refusal("thin_piece", f"{who} would be {t:.1f} mm thin behind the cut in {int(k.sum())} spots.", P[thin_p | thin_r])
    return float(min(tp.min(), tr.min()))


def extraction(piece: Solid, rest: Solid, d) -> np.ndarray:
    """Points of the piece that run into the rest when it slides along +d (empty when none)."""
    V = piece.vertices
    step = max(1, len(V) // EXTRACT_RAYS)
    P = V[::step][:EXTRACT_RAYS]
    blocked = [p for p in P if (rest.cast(p, d, EPS, math.inf, stop=EXTRACT_SKIP) > EXTRACT_SKIP).any()]
    return np.array(blocked).reshape(-1, 3)
