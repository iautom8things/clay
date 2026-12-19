"""What joins the pieces across each cut: dowel or filament-pin holes, dovetail keys and
jigsaw tabs. Places them in each contact patch of a cut with shapely, then carves them with a
handful of manifold3d booleans per cut."""

from __future__ import annotations

import math
from dataclasses import dataclass, field

import manifold3d as mf
import numpy as np
import shapely
from shapely.geometry import Point, Polygon
from shapely.geometry.base import BaseGeometry

from clay_py import orient
from clay_py import split_connectors as sc
from splitter import EPS, Avoid, Plane, fits, points, polygons, section

DOWELS = ["dowel_6", "dowel_5", "dowel_4", "dowel_3"]
PIN = "filament_pin"
WALL = 2.0  # mm of plastic around a dowel hole
PIN_WALL = 1.2  # around a filament pin: three perimeters
SKIN = 1.0  # mm of floor under a hole's bottom
MIN_ISLAND_MM2 = 60.0  # smaller contact patches get glue only
SPAN_PER_EXTRA = 60.0  # one more connector per this much span
DOVETAIL_FLARE = math.tan(math.radians(15))
KEY_SCALES = (1.0, 0.8, 0.65, 0.5)
SEGMENTS = 32


@dataclass
class Contact:
    """Where two pieces meet across a cut: `plus` lies above the plane, `minus` below."""

    cut: int
    plane: Plane
    plus: int
    minus: int
    region: BaseGeometry
    a: int = -1  # the piece put on (farther from piece 1)
    b: int = -1
    connectors: list = field(default_factory=list)
    kind: str = "none"


@dataclass
class Pin:
    item: str
    length: float
    hole_d: float
    xy: tuple
    feature: str


@dataclass
class Key:
    kind: str
    size: float
    t: tuple  # the key's long direction in the plane (u, v)
    s: tuple  # the direction it slides in (u, v)
    centre: tuple  # (u, v) of its middle on the plane
    into: int  # +1: it stands into the piece above the plane, -1 below
    length: float  # along s


@dataclass
class Magnet:
    item: str | None  # catalog id (e.g. magnet_6x2) or None for custom dimensions
    diameter: float  # nominal magnet diameter (mm)
    depth: float  # nominal magnet thickness (mm)
    pocket_d: float  # carved pocket diameter (mm)
    pocket_depth: float  # carved blind pocket depth per half (mm)
    xy: tuple  # (u, v) on the cut plane
    feature: str  # "press" or "glue"


@dataclass
class Pentagon:
    size: float  # circumdiameter (mm)
    height: float  # peg protrusion height (mm)
    clearance: float  # socket clearance (mm)
    xy: tuple  # (u, v) on the cut plane
    into: int  # +1: peg stands into plus (socket in plus, peg on minus); -1: into minus


def contacts(planes: list[Plane], meshes: list[mf.Manifold]) -> list[Contact]:
    """Every pair of pieces touching across a cut, with the patch they share."""
    sides = [[p.side(points(m)) for p in planes] for m in meshes]
    out = []
    for k, plane in enumerate(planes):
        above = [(i, section(m, plane, EPS)) for i, m in enumerate(meshes) if sides[i][k] == 1]
        below = [(i, section(m, plane, -EPS)) for i, m in enumerate(meshes) if sides[i][k] == -1]
        for i, si in above:
            if si.is_empty:
                continue
            for j, sj in below:
                if sj.is_empty:
                    continue
                region = si.intersection(sj)
                if region.area >= 1.0:
                    out.append(Contact(k, plane, i, j, region))
    return out


def orient_pairs(cs: list[Contact], first: int, n: int) -> list[str]:
    """Sets each contact's a (put on) and b (what it goes on) from a walk out of piece 1.
    Returns the pieces nothing reaches (labels for a warning)."""
    adj = {i: [] for i in range(n)}
    for c in cs:
        adj[c.plus].append(c.minus)
        adj[c.minus].append(c.plus)
    depth, queue = {first: 0}, [first]
    while queue:
        i = queue.pop(0)
        for j in sorted(adj[i]):
            if j not in depth:
                depth[j] = depth[i] + 1
                queue.append(j)
    for c in cs:
        dp, dm = depth.get(c.plus, math.inf), depth.get(c.minus, math.inf)
        c.a, c.b = (c.plus, c.minus) if (dp, c.plus) > (dm, c.minus) else (c.minus, c.plus)
    return [i for i in range(n) if i not in depth]


# --- Pins and dowels --------------------------------------------------------------------


def thickness(poly: Polygon) -> float:
    """Twice the radius of the largest circle inside."""
    try:
        circle = shapely.maximum_inscribed_circle(poly, tolerance=0.2)
        return 2 * float(shapely.length(circle))
    except Exception:  # very small or odd polygons
        return 2 * math.sqrt(max(poly.area, 0) / math.pi)


def span(poly: BaseGeometry) -> float:
    rect = _rect(poly)
    if rect.geom_type != "Polygon":
        return float(rect.length)
    xy = np.asarray(rect.exterior.coords)[:4]
    return float(max(np.linalg.norm(xy[1] - xy[0]), np.linalg.norm(xy[2] - xy[1])))


def _rect(poly: BaseGeometry) -> BaseGeometry:
    with np.errstate(divide="ignore", invalid="ignore"):  # shapely warns on collinear runs
        return poly.minimum_rotated_rectangle


def axes(poly: BaseGeometry) -> tuple[np.ndarray, np.ndarray, float, float]:
    """The long (t) and short (s) directions of the smallest box around it, and its sizes."""
    rect = _rect(poly)
    xy = np.asarray(rect.exterior.coords)[:4] if rect.geom_type == "Polygon" else None
    if xy is None:
        return np.array([1.0, 0.0]), np.array([0.0, 1.0]), span(poly), 0.0
    e1, e2 = xy[1] - xy[0], xy[2] - xy[1]
    l1, l2 = np.linalg.norm(e1), np.linalg.norm(e2)
    t, s = (e1 / l1, e2 / l2) if l1 >= l2 else (e2 / l2, e1 / l1)
    # one spelling per direction: the larger |component| positive, so results are repeatable
    t = t if t[int(np.argmax(np.abs(t)))] > 0 else -t
    s = s if s[int(np.argmax(np.abs(s)))] > 0 else -s
    return t, s, max(l1, l2), min(l1, l2)


def solid_through(c: Contact, meshes, depth: float, extra: float) -> BaseGeometry:
    """The patch where both pieces are solid from the plane down to `depth` (+ `extra`)."""
    region = c.region
    for h in (EPS, depth / 2, depth, depth + extra):
        region = region.intersection(section(meshes[c.plus], c.plane, h))
        region = region.intersection(section(meshes[c.minus], c.plane, -h))
        if region.is_empty:
            break
    return region


def keep_clear(plane: Plane, avoids: list[Avoid], reach: float, r: float, wall: float) -> BaseGeometry:
    """Discs on the plane around hardware within `reach` of it, grown by a hole and its wall."""
    u, v, n = plane.basis()
    discs = []
    for a in avoids:
        steps = max(2, int(np.linalg.norm(a.b - a.a)) + 1)
        for p in np.linspace(a.a, a.b, steps):
            if abs(float(p @ n) - plane.c) <= reach + a.r + wall:
                discs.append(Point(float(p @ u), float(p @ v)).buffer(a.r + r + wall, 16))
    return shapely.union_all(discs) if discs else Polygon()


def spread(area: BaseGeometry, count: int, gap: float) -> list[tuple]:
    """Up to `count` points in the area: the two farthest apart first, then each next the
    farthest from those chosen, never closer than `gap`. Deterministic."""
    if area.is_empty or count <= 0:
        return []
    lo_x, lo_y, hi_x, hi_y = area.bounds
    step = max(0.25, min(2.0, max(hi_x - lo_x, hi_y - lo_y) / 60))
    xs, ys = np.meshgrid(np.arange(lo_x, hi_x + step / 2, step), np.arange(lo_y, hi_y + step / 2, step))
    xs, ys = xs.ravel(), ys.ravel()
    inside = shapely.contains_xy(area, xs, ys)
    pts = np.column_stack([xs[inside], ys[inside]])
    if len(pts) == 0:
        rp = area.representative_point()
        return [(float(rp.x), float(rp.y))]
    if len(pts) > 2500:
        pts = pts[:: int(math.ceil(len(pts) / 2500))]
    if count == 1 or len(pts) == 1:
        c = area.centroid
        i = int(np.argmin(np.linalg.norm(pts - [c.x, c.y], axis=1)))
        return [tuple(map(float, pts[i]))]
    hull = pts[_hull_index(pts)]
    d = np.linalg.norm(hull[:, None] - hull[None], axis=2)
    i, j = np.unravel_index(int(np.argmax(d)), d.shape)
    chosen = [hull[i], hull[j]]
    if np.linalg.norm(chosen[0] - chosen[1]) < gap:
        c = area.centroid
        i = int(np.argmin(np.linalg.norm(pts - [c.x, c.y], axis=1)))
        return [tuple(map(float, pts[i]))]
    near = np.minimum(np.linalg.norm(pts - chosen[0], axis=1), np.linalg.norm(pts - chosen[1], axis=1))
    while len(chosen) < count:
        k = int(np.argmax(near))
        if near[k] < gap:
            break
        chosen.append(pts[k])
        near = np.minimum(near, np.linalg.norm(pts - pts[k], axis=1))
    return [tuple(map(float, p)) for p in sorted(chosen, key=lambda p: (round(p[0], 3), round(p[1], 3)))]


def _hull_index(pts: np.ndarray) -> np.ndarray:
    """Indices of the points on (or near) the convex hull, for the farthest pair."""
    try:
        from scipy.spatial import ConvexHull

        return ConvexHull(pts).vertices
    except Exception:
        return np.arange(len(pts))


def count_for(island: BaseGeometry, per_cut: int) -> int:
    if per_cut > 0:
        return per_cut
    return max(2, 1 + int(span(island) // SPAN_PER_EXTRA))


def _choices(item: dict) -> list[float]:
    """Stock lengths to try, best first: about 5 diameters for a dowel; a filament pin costs
    nothing, so 20 mm (or the nearest that fits) for a long grip."""
    d = float(item["d"])
    lengths = [float(x["mm"]) for x in item["lengths"]]
    if item["id"] == PIN:
        return sorted((L for L in lengths if L <= 20), key=lambda L: -L)
    good = [L for L in lengths if 2.5 * d <= L <= 8 * d] or lengths
    return sorted(good, key=lambda L: (abs(L - 5 * d), L))


def pins_for(c: Contact, meshes, island: Polygon, items: list[str], catalog: dict, fit: dict, feature: str, avoids: list[Avoid], per_cut: int) -> list[Pin]:
    """The best pins for one island of a contact: the largest item that fits, nearest 5 d long."""
    count = count_for(island, per_cut)
    for item_id in items:
        item = catalog[item_id]
        feat = feature if feature in item["features"] else "press"
        wall = PIN_WALL if item_id == PIN else WALL
        hole_d = float(item["features"][feat]["d"]) + float(fit.get("hole", 0.0))
        r = hole_d / 2
        for length in _choices(item):
            depth = length / 2 + float(item["features"][feat].get("extra", 0.5))
            solid = solid_through(c, meshes, depth, SKIN).intersection(island)
            gap = max(3 * float(item["d"]), 2 * (r + wall))
            spots = _deepest(solid, c.plane, avoids, depth, r, wall, float(item["d"]), count, gap)
            if spots:
                return [Pin(item_id, length, hole_d, xy, feat) for xy in spots]
    return []


def _deepest(solid, plane, avoids, depth, r, wall, d, count, gap) -> list[tuple]:
    """Spots at least `wall` in from every edge, moved as far inward as they can go while they
    stay spread (60% of their widest spacing) and as many: dowels in the middle of the wall."""

    def at(w):
        room = solid.buffer(-(r + w)).difference(keep_clear(plane, avoids, depth, r, w))
        return spread(room, count, gap)

    best = at(wall)
    if not best:
        return []
    width = _widest(best)
    w = max(wall, d)
    while True:
        spots = at(w)
        if len(spots) < len(best) or (len(best) > 1 and _widest(spots) < 0.6 * width):
            return best
        best, w = spots, w + 1.0


def _widest(spots) -> float:
    p = np.asarray(spots)
    return float(np.linalg.norm(p[:, None] - p[None], axis=2).max()) if len(p) > 1 else 0.0


def dowel_items(island: Polygon, choice: str, connector: str) -> list[str]:
    if connector == "pin" or choice == PIN:
        return [PIN]
    if choice != "auto":
        return [choice, PIN]
    t = thickness(island)
    fitting = [d for d in DOWELS if int(d.split("_")[1]) <= t / 3]
    return fitting + [PIN]


def hole_cutter(plane: Plane, pin: Pin, depth: float, up: np.ndarray | None) -> mf.Manifold:
    """The hole for one pin, through both pieces: a cylinder, or a teardrop pointing up when
    the hole lies within 60° of horizontal as printed."""
    r = pin.hole_d / 2
    circle = mf.CrossSection.circle(r, SEGMENTS)
    u, v, n = plane.basis()
    if up is not None and abs(float(up @ n)) < math.cos(math.radians(30)):
        phi = math.atan2(float(up @ v), float(up @ u))
        q = math.pi / 4
        point = [
            (0.0, 0.0),
            (r * math.cos(phi - q), r * math.sin(phi - q)),
            (r * math.sqrt(2) * math.cos(phi), r * math.sqrt(2) * math.sin(phi)),
            (r * math.cos(phi + q), r * math.sin(phi + q)),
        ]
        circle = circle + mf.CrossSection([np.array(point)])
    solid = circle.extrude(2 * depth).translate((0.0, 0.0, -depth))
    m = plane.frame() @ _translate(pin.xy[0], pin.xy[1], 0.0)
    return solid.transform(m[:3, :])


def pin_frame(plane: Plane, pin: Pin) -> dict:
    """The pin's hardware transform: origin on the cut plane, +Z along the cut normal."""
    u, v, n = plane.basis()
    p = plane.to_object(pin.xy[0], pin.xy[1])
    rot = np.column_stack([u, v, n])
    return {"translate": [round(float(x), 3) + 0.0 for x in p], "rotate": orient.euler(rot)}


def _translate(x, y, z) -> np.ndarray:
    m = np.eye(4)
    m[:3, 3] = (x, y, z)
    return m


# --- Dovetails and jigsaw tabs -----------------------------------------------------------


def key_profile(kind: str, size: float) -> mf.CrossSection:
    """The key's outline in (t, depth): its root 0.5 mm below the plane, standing `size`
    (dovetail) or 1.2 x `size` (jigsaw tab) into the other piece."""
    if kind == "dovetail":
        h, w0 = size, size
        w1 = w0 + 2 * h * DOVETAIL_FLARE
        return mf.CrossSection([np.array([(-w0 / 2, -0.5), (w0 / 2, -0.5), (w1 / 2, h), (-w1 / 2, h)])])
    d = size
    neck = mf.CrossSection([np.array([(-0.25 * d, -0.5), (0.25 * d, -0.5), (0.25 * d, 0.45 * d), (-0.25 * d, 0.45 * d)])])
    head = mf.CrossSection.circle(0.5 * d, SEGMENTS).translate((0.0, 0.7 * d))
    return neck + head


def key_depth(kind: str, size: float) -> float:
    return size if kind == "dovetail" else 1.2 * size


def key_width(kind: str, size: float) -> float:
    return size + 2 * size * DOVETAIL_FLARE if kind == "dovetail" else size


def default_key(kind: str, t_len: float) -> float:
    if kind == "dovetail":
        return float(np.clip(0.15 * t_len, 6.0, 14.0))
    return float(np.clip(0.1 * t_len, 8.0, 14.0))


def key_solid(plane: Plane, key: Key, grow: float) -> mf.Manifold:
    """The key (grow 0) or its socket (grow = the slip gap), extruded along s through the patch."""
    prof = key_profile(key.kind, key.size)
    if grow > 0:
        prof = prof.offset(grow, mf.JoinType.Miter)
    solid = prof.extrude(key.length).translate((0.0, 0.0, -key.length / 2))
    u, v, n = plane.basis()
    t3 = key.t[0] * u + key.t[1] * v
    n3 = n * key.into
    s3 = np.cross(t3, n3)
    o = plane.to_object(*key.centre)
    m = np.column_stack([t3, n3, s3, o])
    return solid.transform(m)


def keys_for(c: Contact, meshes, island: Polygon, kind: str, per_cut: int, box, extra_rotation, receivers: dict) -> list[Key]:
    """Keys across one island, sized down (and moved to the other side) until the piece that
    carries them still fits the printer. `receivers` holds each piece's extra points so far."""
    t, s, t_len, s_len = axes(island)
    count = per_cut or max(1, min(1 + int(t_len // SPAN_PER_EXTRA), int(t_len // (2.5 * key_width(kind, default_key(kind, t_len))))))
    centre = np.asarray(island.centroid.coords[0])
    proj = np.asarray(island.exterior.coords) @ t
    lo, hi = float(proj.min()), float(proj.max())
    spots = [lo + (hi - lo) * (i + 0.5) / count for i in range(count)]
    base = default_key(kind, t_len)
    for scale in KEY_SCALES:
        size = base * scale
        depth, width = key_depth(kind, size), key_width(kind, size)
        # the key stands in the piece that is put on (a); its socket is in b... or the other way
        for carrier, into in ((c.b, 1 if c.a == c.plus else -1), (c.a, 1 if c.b == c.plus else -1)):
            host = c.plus if into == 1 else c.minus
            deep = island
            for h in (EPS, depth / 2, depth + WALL):
                deep = deep.intersection(section(meshes[host], c.plane, h * into))
            keys = []
            for pos in spots:
                strip = _strip(t, s, pos, width + 2 * WALL, centre, s_len + 10)
                need = strip.intersection(island)
                if (need.is_empty or need.area <= 0 or _extent(need, t) < width + 2 * WALL - 1e-6
                        or strip.intersection(deep).area < 0.9 * need.area):
                    keys = []
                    break
                mid = centre + (pos - float(centre @ t)) * t
                keys.append(Key(kind, size, tuple(t), tuple(s), tuple(map(float, mid)), into, s_len + 4))
            if not keys:
                continue
            extra = [points(key_solid(c.plane, k, 0.0)) for k in keys]
            pts = np.vstack([points(meshes[carrier]), *receivers.get(carrier, []), *extra])
            if fits(pts, box, extra_rotation):
                receivers.setdefault(carrier, []).extend(extra)
                return keys
    return []


def _extent(geom: BaseGeometry, axis) -> float:
    """How far `geom` reaches along `axis`: a key and its walls must fit inside the patch, or
    its socket cuts the piece's edge off."""
    along = shapely.get_coordinates(geom) @ np.asarray(axis)
    return float(along.max() - along.min())


def _strip(t, s, pos, width, centre, length) -> Polygon:
    """A rectangle across the patch: `width` along t centred at `pos`, `length` along s."""
    t, s = np.asarray(t), np.asarray(s)
    mid = np.asarray(centre) + (pos - float(np.asarray(centre) @ t)) * t
    corners = [mid + a * width / 2 * t + b * length / 2 * s for a, b in ((-1, -1), (1, -1), (1, 1), (-1, 1))]
    return Polygon(corners)


# --- Magnet pockets ----------------------------------------------------------------------


def magnet_items(island: Polygon, choice: str, catalog: dict, *, diameter: float = 0.0) -> list[str]:
    """Candidate magnet presets to try for `island`, largest first when `auto`."""
    if diameter > 0:
        return [choice if choice in sc.MAGNET_PRESETS else "custom"]
    if choice != "auto":
        return [choice]
    t = thickness(island)
    avail = [m for m in sc.MAGNET_ORDER if m in catalog] or list(sc.MAGNET_ORDER)
    fitting = [m for m in avail if sc.MAGNET_PRESETS[m][0] + 2 * WALL <= t]
    return fitting or avail[-1:]


def magnets_for(
    c: Contact,
    meshes,
    island: Polygon,
    choice: str,
    catalog: dict,
    fit: dict,
    feature: str,
    avoids: list[Avoid],
    per_cut: int,
    *,
    diameter: float = 0.0,
    depth: float = 0.0,
    clearance: float = 0.0,
) -> list[Magnet]:
    """Validated mirrored blind magnet pockets for one contact island: checks wall margin,
    depth through both halves (no surface break), hardware clearance, and no overlap."""
    count = count_for(island, per_cut)
    for preset in magnet_items(island, choice, catalog, diameter=diameter):
        item_id, nom_d, nom_t, pocket_d, pocket_depth, feat = sc.magnet_dimensions(
            preset,
            catalog,
            diameter=diameter,
            depth=depth,
            clearance=clearance,
            fit_name=feature,
            fit=fit,
        )
        r = pocket_d / 2.0
        solid = solid_through(c, meshes, pocket_depth, SKIN).intersection(island)
        if solid.is_empty:
            continue
        gap = max(2.0 * (r + WALL) + 2.0, 2.5 * nom_d)
        spots = _deepest(solid, c.plane, avoids, pocket_depth, r, WALL, nom_d, count, gap)
        if spots:
            return [Magnet(item_id, nom_d, nom_t, pocket_d, pocket_depth, xy, feat) for xy in spots]
    return []


def magnet_cutter(plane: Plane, mag: Magnet, up: np.ndarray | None) -> mf.Manifold:
    """Cylindrical blind pocket cutter mirrored across the cut plane (teardropped if horizontal)."""
    u, v, n = plane.basis()
    phi = None
    if up is not None and abs(float(up @ n)) < math.cos(math.radians(30)):
        phi = math.atan2(float(up @ v), float(up @ u))
    solid = sc.magnet_pocket_cutter(mag.pocket_d, mag.pocket_depth, teardrop_phi=phi, segments=SEGMENTS)
    m = plane.frame() @ _translate(mag.xy[0], mag.xy[1], 0.0)
    return solid.transform(m[:3, :])


def magnet_frame(plane: Plane, mag: Magnet, side: int) -> dict:
    """Hardware transform for one disc magnet (`side`: -1 in minus facing +n, +1 in plus facing -n).

    `priv/hardware/magnet.scad` places the magnet at `z in [-t, 0]` with z = 0 facing the mating part.
    """
    u, v, n = plane.basis()
    p = plane.to_object(mag.xy[0], mag.xy[1])
    rot = np.column_stack([u, v, n]) if side < 0 else np.column_stack([u, -v, -n])
    return {"translate": [round(float(x), 3) + 0.0 for x in p], "rotate": orient.euler(rot)}


# --- Keyed pentagonal pegs ---------------------------------------------------------------


def _pentagon_frame(plane: Plane, peg: Pentagon) -> np.ndarray:
    u, v, n = plane.basis()
    o = plane.to_object(peg.xy[0], peg.xy[1])
    # Flip v when into == -1 to keep a right-handed basis (det = +1) with +Z along into * n.
    e2 = v if peg.into > 0 else -v
    e3 = n * peg.into
    return np.column_stack([u, e2, e3, o])


def pentagon_peg(plane: Plane, peg: Pentagon) -> mf.Manifold:
    """The keyed 5-sided peg in object coordinates."""
    return sc.pentagon_peg_solid(peg.size, peg.height).transform(_pentagon_frame(plane, peg))


def pentagon_socket(plane: Plane, peg: Pentagon) -> mf.Manifold:
    """The matching keyed 5-sided socket with clearance in object coordinates."""
    return sc.pentagon_socket_solid(peg.size, peg.height, peg.clearance).transform(_pentagon_frame(plane, peg))


def pentagons_for(
    c: Contact,
    meshes,
    island: Polygon,
    per_cut: int,
    fit: dict,
    feature: str,
    avoids: list[Avoid],
    box,
    extra_rotation,
    receivers: dict,
    *,
    peg_size: float = 0.0,
    peg_height: float = 0.0,
    clearance: float = 0.0,
) -> list[Pentagon]:
    """Place self-aligning anti-rotation keyed pentagonal pegs on `island`.

    Validates out-of-bounds wall margin, socket depth (no surface break), hardware clearance,
    non-overlapping spacing, and printer bed fit with protruding pegs.
    """
    t = thickness(island)
    count = per_cut if per_cut > 0 else max(1, min(3, 1 + int(span(island) // SPAN_PER_EXTRA)))
    gap_tol = (
        float(clearance)
        if clearance > 0
        else float(fit.get("slip" if feature == "slip" else "press", sc.DEFAULT_CLEARANCE))
    )
    gap_tol = max(0.05, gap_tol)

    if peg_size > 0:
        sizes = [float(peg_size)]
    else:
        base = float(np.clip(0.45 * t, 4.5, 12.0))
        sizes = [round(base * s, 2) for s in KEY_SCALES if base * s >= 4.0] or [4.0]

    for size in sizes:
        height = float(peg_height) if peg_height > 0 else round(float(np.clip(0.8 * size, 3.0, 8.0)), 2)
        outer_r = sc.pentagon_outer_radius(size, gap_tol)
        min_gap = max(2.0 * (outer_r + WALL) + 2.0, 2.4 * size)

        for carrier, into in ((c.b, 1 if c.a == c.plus else -1), (c.a, 1 if c.b == c.plus else -1)):
            host = c.plus if into == 1 else c.minus
            sock_depth = height + gap_tol
            deep = island
            for h in (EPS, sock_depth / 2.0, sock_depth, sock_depth + SKIN):
                deep = deep.intersection(section(meshes[host], c.plane, h * into))
                if deep.is_empty:
                    break
            if deep.is_empty:
                continue
            # Also require solid anchor inside carrier so the peg root doesn't overhang.
            deep = deep.intersection(section(meshes[carrier], c.plane, -min(1.5, height / 2.0) * into))
            if deep.is_empty:
                continue
            spots = _deepest(deep, c.plane, avoids, sock_depth, outer_r, WALL, size, count, min_gap)
            if not spots:
                continue
            pegs = [Pentagon(size, height, gap_tol, xy, into) for xy in spots]
            extra = [points(pentagon_peg(c.plane, k)) for k in pegs]
            pts = np.vstack([points(meshes[carrier]), *receivers.get(carrier, []), *extra])
            if fits(pts, box, extra_rotation):
                receivers.setdefault(carrier, []).extend(extra)
                return pegs
    return []
