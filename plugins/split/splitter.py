"""Planar cuts that make a part fit a printer, on manifold3d (clean room; no slicer code).

Everything here is pure geometry in the input object's own frame: planes, fitting a piece to a
printer, the greedy axis-aligned cut search, and splitting into pieces. connectors.py adds the
dowels and keys, main.py talks to Clay.
"""

from __future__ import annotations

import math
from dataclasses import dataclass

import manifold3d as mf
import numpy as np
import shapely
import trimesh
from shapely.geometry import MultiPoint, Polygon
from shapely.geometry.base import BaseGeometry

from clay_py import orient

AXES = {"x": (1.0, 0.0, 0.0), "y": (0.0, 1.0, 0.0), "z": (0.0, 0.0, 1.0)}
QUARTER_TURNS = [list(map(float, q)) for q in orient.QUARTER_TURNS]
EPS = 0.05  # mm off a cut plane where a piece's face is sliced
WINDOW = 0.25  # candidate cut planes lie within this share of the even spacing
STEP = 1.0  # mm between candidate planes
PLATE = 0.15  # a piece thinner than this share of its middle size is a plate: it prints flat
MAX_PIECES = 24
SHARED = 0.5  # the score a plane earns by matching one another piece was cut on


# --- Meshes ------------------------------------------------------------------------------


def to_manifold(mesh: trimesh.Trimesh) -> mf.Manifold:
    m = mf.Manifold(mf.Mesh(np.asarray(mesh.vertices, np.float32), np.asarray(mesh.faces, np.uint32)))
    return m


def to_trimesh(m: mf.Manifold) -> trimesh.Trimesh:
    mesh = m.to_mesh64() if hasattr(m, "to_mesh64") else m.to_mesh()
    return trimesh.Trimesh(np.asarray(mesh.vert_properties)[:, :3], np.asarray(mesh.tri_verts), process=False)


def load(path: str) -> tuple[trimesh.Trimesh, mf.Manifold | None]:
    """The mesh with its vertices welded, and its manifold, or None when it isn't one."""
    mesh = trimesh.load(path, force="mesh", process=True)
    mesh.merge_vertices()
    if len(mesh.faces) == 0 or not mesh.is_watertight:
        return mesh, None
    m = to_manifold(mesh)
    if m.status() != mf.Error.NoError or m.is_empty() or m.volume() <= 0:
        return mesh, None
    return mesh, m


def points(m: mf.Manifold) -> np.ndarray:
    return np.asarray(m.to_mesh().vert_properties, dtype=float)[:, :3]


def bounds(m: mf.Manifold) -> tuple[np.ndarray, np.ndarray]:
    b = m.bounding_box()
    return np.array(b[:3], dtype=float), np.array(b[3:], dtype=float)


def bounds_all(ms: list[mf.Manifold]) -> tuple[np.ndarray, np.ndarray]:
    boxes = [bounds(m) for m in ms]
    return np.min([b[0] for b in boxes], axis=0), np.max([b[1] for b in boxes], axis=0)


# --- Planes ------------------------------------------------------------------------------


@dataclass(frozen=True)
class Plane:
    """The plane n·p = c in the object's frame, n a unit vector with its first non-zero
    component positive, so one plane has one spelling."""

    n: tuple
    c: float

    @staticmethod
    def make(normal, c: float) -> "Plane":
        n = np.asarray(normal, dtype=float)
        n = n / np.linalg.norm(n)
        k = int(np.flatnonzero(np.abs(n) > 1e-9)[0])
        if n[k] < 0:
            n, c = -n, -c
        n = np.where(np.abs(n) < 1e-12, 0.0, n)
        return Plane(tuple(float(v) for v in n), round(float(c), 6))

    @staticmethod
    def through(point, normal) -> "Plane":
        n = np.asarray(normal, dtype=float)
        n = n / np.linalg.norm(n)
        return Plane.make(n, float(np.dot(n, point)))

    @property
    def normal(self) -> np.ndarray:
        return np.array(self.n)

    @property
    def axis(self) -> str | None:
        for name, a in AXES.items():
            if np.allclose(self.n, a):
                return name
        return None

    def basis(self) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """u, v, n, right-handed (u × v = n). For an axis plane u and v are axes too."""
        n = self.normal
        fixed = {"x": ((0, 1, 0), (0, 0, 1)), "y": ((0, 0, 1), (1, 0, 0)), "z": ((1, 0, 0), (0, 1, 0))}
        if self.axis:
            u, v = fixed[self.axis]
            return np.array(u, float), np.array(v, float), n
        a = np.eye(3)[int(np.argmin(np.abs(n)))]
        u = np.cross(a, n)
        u /= np.linalg.norm(u)
        return u, np.cross(n, u), n

    def to_plane(self) -> np.ndarray:
        """3x4: object frame to plane coordinates (u, v, height above the plane)."""
        u, v, n = self.basis()
        r = np.vstack([u, v, n])
        return np.hstack([r, np.array([[0.0], [0.0], [-self.c]])])

    def to_object(self, x: float, y: float, z: float = 0.0) -> np.ndarray:
        u, v, n = self.basis()
        return self.c * n + x * u + y * v + z * n

    def frame(self) -> np.ndarray:
        """4x4 placing plane coordinates in the object's frame."""
        u, v, n = self.basis()
        m = np.eye(4)
        m[:3, 0], m[:3, 1], m[:3, 2], m[:3, 3] = u, v, n, self.c * n
        return m

    def label(self) -> str:
        if self.axis:
            return f"{self.axis} = {self.c:g}"
        p = np.round(self.c * self.normal, 1)
        nn = np.round(self.normal, 3)
        return f"the plane through ({p[0]:g}, {p[1]:g}, {p[2]:g}) facing ({nn[0]:g}, {nn[1]:g}, {nn[2]:g})"

    def side(self, pts: np.ndarray) -> int:
        """+1 when every point is on or above the plane, -1 on or below, 0 when they straddle it."""
        d = pts @ self.normal - self.c
        if d.min() >= -1e-3:
            return 1
        if d.max() <= 1e-3:
            return -1
        return 0


def section(m: mf.Manifold, plane: Plane, height: float = 0.0) -> BaseGeometry:
    """The solid's cross-section `height` mm above the plane, as shapely polygons in (u, v)."""
    rings = m.transform(plane.to_plane()).slice(height).to_polygons()
    geom: BaseGeometry = Polygon()
    for ring in rings:
        if len(ring) >= 3:
            geom = geom.symmetric_difference(Polygon(ring).buffer(0))
    return shapely.make_valid(geom) if not geom.is_valid else geom


def polygons(geom: BaseGeometry) -> list[Polygon]:
    if geom.is_empty:
        return []
    if isinstance(geom, Polygon):
        return [geom]
    return [g for g in getattr(geom, "geoms", []) if isinstance(g, Polygon) and not g.is_empty]


# --- Fitting a printer -------------------------------------------------------------------


def room(printer: dict, margin: float) -> np.ndarray:
    """The usable volume less the margin on every side (and once on top)."""
    ux, uy, uz = (float(v) for v in printer["usable"])
    return np.array([ux - 2 * margin, uy - 2 * margin, uz - margin])


def plate_like(extents) -> bool:
    e = sorted(float(v) for v in extents)
    return e[0] < PLATE * e[1]


def _hull_points(pts: np.ndarray) -> np.ndarray:
    try:
        return trimesh.convex.convex_hull(pts).vertices
    except Exception:  # flat or degenerate: the points themselves do
        return pts


ANGLES = np.radians(np.arange(0.0, 180.0, 1.0))
_DIRS = np.stack([np.cos(ANGLES), np.sin(ANGLES)])
_PERP = np.stack([-np.sin(ANGLES), np.cos(ANGLES)])


def yaw_fit(pts2: np.ndarray, rx: float, ry: float) -> float | None:
    """The turn about Z (degrees) that fits these footprint points in rx by ry, closest to
    square with the axes, or None."""
    w = np.ptp(pts2 @ _DIRS, axis=0)
    h = np.ptp(pts2 @ _PERP, axis=0)
    ok = (w <= rx + 1e-6) & (h <= ry + 1e-6)
    if not ok.any():
        return None
    deg = np.degrees(ANGLES[ok])
    off = np.minimum(np.abs(deg - 90.0), np.minimum(deg, 180.0 - deg))
    return float(deg[int(np.argmin(off))])


def pose(rotate, yaw: float) -> list[float]:
    """rotate, then the turn about Z, as one OpenSCAD rotate([rx, ry, rz])."""
    r = orient.rotation(rotate)
    c, s = math.cos(math.radians(yaw)), math.sin(math.radians(yaw))
    z = np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]])
    return orient.euler(z @ r)


def fit_poses(pts: np.ndarray, box: np.ndarray, rotations) -> list[list[float]]:
    """Every rotation (with its turn about Z) in which these points fit the box."""
    hull = _hull_points(pts)
    flat = plate_like(np.ptp(hull, axis=0))
    thin = float(min(np.ptp(hull, axis=0)))
    out = []
    for rot in rotations:
        p = hull @ orient.rotation(rot).T
        height = float(np.ptp(p[:, 2]))
        if height > box[2] + 1e-6 or (flat and height > thin * 1.01 + 1e-6):
            continue
        yaw = yaw_fit(p[:, :2], box[0], box[1])
        if yaw is not None:
            out.append(pose(rot, yaw) if yaw else [float(v) for v in rot])
    return out


def fits(pts: np.ndarray, box: np.ndarray, extra_rotation=None) -> bool:
    rotations = QUARTER_TURNS + ([list(extra_rotation)] if extra_rotation else [])
    return bool(fit_poses(pts, box, rotations))


def overflow(extents, box: np.ndarray, allowance: float = 0.0) -> tuple[int, int, float] | None:
    """(axis, pieces along it, the longest a piece may be along it) for the worst overflow of an
    axis-aligned box, sizes matched largest to largest; a plate keeps its thickness vertical.
    When the same number of pieces could lie flat, they must: a long piece printed standing
    up is weak across its layers. None when it fits."""
    ext = np.asarray(extents, dtype=float)
    if plate_like(ext):
        thin = int(np.argmin(ext))
        order = [i for i in np.argsort(-ext, kind="stable") if i != thin] + [thin]
        caps = sorted(box[:2], reverse=True) + [box[2]]
    else:
        order = list(np.argsort(-ext, kind="stable"))
        caps = sorted(box, reverse=True)
    worst, ratio = None, 1.0
    for axis, cap in zip(order, caps):
        cap = max(cap - allowance, 1.0)
        r = ext[axis] / cap
        if r > ratio + 1e-9:
            k = int(math.ceil(r - 1e-9))
            flat = max(min(box[0], box[1]) - allowance, 1.0)
            if int(math.ceil(ext[axis] / flat - 1e-9)) == k:
                cap = flat
            worst, ratio = (int(axis), k, float(cap)), r
    return worst


# --- Choosing cuts -----------------------------------------------------------------------


@dataclass
class Avoid:
    """Something a cut and a connector keep clear of: a segment (hardware) with a radius."""

    a: np.ndarray
    b: np.ndarray
    r: float
    label: str
    holes: bool = False  # it carves a hole in the part (rather than sitting against it)

    def gap(self, plane: Plane) -> float:
        """Distance from the plane to the segment's nearest point, less its radius."""
        da, db = float(self.a @ plane.normal - plane.c), float(self.b @ plane.normal - plane.c)
        if da * db <= 0:
            return -self.r
        return min(abs(da), abs(db)) - self.r


def hardware_avoids(hardware: list[dict], catalog: dict) -> list[Avoid]:
    """Each copy of the input's hardware as a segment along its own Z, with its widest radius."""
    out = []
    for h in hardware or []:
        item = catalog.get(h.get("item")) or {}
        dims = item.get("dims") or {}
        length = float(h.get("length") or dims.get("length") or dims.get("h") or dims.get("t") or dims.get("m") or 10)
        widest = max(float(item.get("d") or 3), *(float(dims[k]) for k in ("head_d", "s", "od", "d") if isinstance(dims.get(k), (int, float))))
        r = widest / 2 * (1.16 if "s" in dims else 1.0)
        kind = item.get("kind")
        if kind == "pin":
            z0, z1 = -length / 2, length / 2
        elif kind in ("washer", "bearing", "spring"):
            z0, z1 = 0.0, length
        else:
            z0, z1 = -length, float(dims.get("head_h") or 0.0)
        for copy in h.get("copies") or []:
            m = np.array(copy, dtype=float).reshape(4, 4)
            a = (m @ [0, 0, z0, 1])[:3]
            b = (m @ [0, 0, z1, 1])[:3]
            out.append(Avoid(a, b, r, h.get("id", "hardware"), bool(h.get("feature"))))
    return out


def _thin_share(sec: BaseGeometry, width: float) -> float:
    """The share of the section narrower than `width` (what an opening by width/2 removes)."""
    if sec.is_empty or sec.area <= 0 or width <= 0:
        return 0.0
    opened = sec.buffer(-width / 2).buffer(width / 2)
    return max(0.0, 1.0 - opened.area / sec.area)


def score_plane(m: mf.Manifold, plane: Plane, even: float, window: float, avoids: list[Avoid], d_nom: float, wall: float) -> tuple[float, dict]:
    """Lower is better: a small, simple, solid section away from hardware and steps, with room
    for connectors, near the even position."""
    sec = section(m, plane)
    area = sec.area
    if area <= 0:
        return math.inf, {"area": 0.0}
    before, after = section(m, plane, -2.0).area, section(m, plane, 2.0).area
    parts = polygons(sec)
    holes = sum(len(p.interiors) for p in parts)
    cost = {
        "step": 2.0 * abs(after - before) / area,
        "thin": 2.0 * _thin_share(sec, 3 * d_nom),
        "pieces": 0.3 * (holes + max(0, len(parts) - 1)),
        "hardware": 10.0 * sum(1 for a in avoids if a.gap(plane) < 3.0),
        "off_centre": 0.5 * abs(plane.c - even) / max(window, 1e-9),
    }
    if d_nom > 0:
        inner = sec.buffer(-(d_nom / 2 + wall))
        if inner.is_empty:
            cost["no_room"] = 5.0
        else:
            span = max(np.ptp(np.asarray(g.exterior.coords), axis=0).max() for g in polygons(inner))
            if span < 3 * d_nom:
                cost["no_room"] = 1.5
    return sum(cost.values()), {"area": area, **cost}


def auto_planes(m: mf.Manifold, axis: int, k: int, cap: float, avoids: list[Avoid], d_nom: float, wall: float, chosen=()) -> list[Plane]:
    """k - 1 planes across `axis`, each the best scored within WINDOW of an even position,
    keeping every piece at most `cap` long along the axis. A plane another piece was already
    cut on scores a little better, so neighbouring pieces share their cuts."""
    lo, hi = bounds(m)
    spacing = (hi[axis] - lo[axis]) / k
    window = WINDOW * spacing
    normal = np.eye(3)[axis]
    out, prev = [], lo[axis]
    for i in range(1, k):
        even = lo[axis] + i * spacing
        best = None
        for off in np.arange(-math.floor(window), math.floor(window) + STEP / 2, STEP):
            at = float(round(even) + off)  # whole millimetres: easy to say, easy to check
            if not lo[axis] + 1 < at < hi[axis] - 1:
                continue
            if at - prev > cap + 1e-6 or hi[axis] - at > (k - i) * cap + 1e-6:
                continue
            plane = Plane.make(normal, at)
            cost, _ = score_plane(m, plane, even, window, avoids, d_nom, wall)
            if plane in chosen:
                cost -= SHARED
            key = (round(cost, 6), abs(at - even), at)
            if best is None or key < best[0]:
                best = (key, plane)
        if best:
            out.append(best[1])
            prev = best[1].c
    return out


def cut(m: mf.Manifold, plane: Plane) -> list[mf.Manifold]:
    """The solid cut by the plane, each connected body its own piece."""
    above, below = m.split_by_plane(list(plane.n), plane.c)
    return [b for half in (above, below) if not half.is_empty() for b in half.decompose() if b.volume() > 1e-3]


def plan_cuts(m: mf.Manifold, box: np.ndarray, explicit: list[Plane], avoids: list[Avoid], d_nom: float, wall: float, allowance: float = 0.0, extra_rotation=None) -> tuple[list[mf.Manifold], list[Plane]]:
    """Pieces and the planes that made them. Explicit planes cut every piece they cross, as
    given; with none, greedy axis-aligned cuts go on until every piece fits."""
    pieces, planes = [m], []
    if explicit:
        for plane in explicit:
            nxt = []
            for p in pieces:
                if plane.side(points(p)) == 0:
                    nxt += cut(p, plane)
                else:
                    nxt.append(p)
            if len(nxt) > len(pieces):
                planes.append(plane)
            pieces = nxt
        return pieces, planes

    queue = [m]
    pieces = []
    while queue:
        if len(queue) + len(pieces) > MAX_PIECES:
            raise TooMany()
        p = queue.pop(0)
        pts = points(p)
        if fits(pts, box, extra_rotation) and _fits_with(pts, box, allowance):
            pieces.append(p)
            continue
        lo, hi = bounds(p)
        worst = overflow(hi - lo, box, allowance)
        if worst is None:  # fits as a box with the allowance, but not the hull test: halve the longest side
            longest = int(np.argmax(hi - lo))
            worst = (longest, 2, float((hi - lo)[longest]))
        axis, k, cap = worst
        new = auto_planes(p, axis, k, cap, avoids, d_nom, wall, planes)
        if not new:
            pieces.append(p)
            continue
        parts = [p]
        for plane in new:
            if plane not in planes:
                planes.append(plane)
            parts = [q for part in parts for q in (cut(part, plane) if plane.side(points(part)) == 0 else [part])]
        queue += parts
    return pieces, planes


def _fits_with(pts: np.ndarray, box: np.ndarray, allowance: float) -> bool:
    return allowance <= 0 or fits(pts, box - [allowance, allowance, 0])


class TooMany(Exception):
    pass


def size_text(extents) -> str:
    return " x ".join(f"{v:.0f}" for v in extents)
