"""Measure compliant features from the meshes (docs/COMPLIANCE.md 4.2 to 4.5).

Everything is in world millimetres. Each function returns a plain dict, or None when it
finds nothing that bends there.

- `beam_at`: the prong that carries a catch. Slices the flex body across the beam axis
  every 0.05 mm; the prong is the slice component nearest the catch, its root is where it
  merges with another component or its area passes twice its median, and each slice gives
  exact polygon moments (area, I, outer fibre c, depth h along the bend, width b).
- `ring_at`: the ring under an annular catch (diameter, wall, distance from the open end).
- `web`: a living hinge's thin webs, from sections across the hinge line rasterized at
  0.02 mm and their distance transform.
- `strip`: a flat spring's run thickness and run length, from one rasterized section.
- `bar_at`: a torsion bar's section and free length about its axis.
"""

import math

import numpy as np
from manifold3d import Manifold
from scipy import ndimage
from shapely import affinity
from shapely.geometry import LineString, Point, Polygon, box as shapely_box
from shapely.geometry.polygon import orient

STEP_MM = 0.05
REACH_MM = 150.0  # how far along its axis a beam may run from its catch
NEAR_MM = 30.0  # how far across the axis the slices look
LAND_MM = 0.01
CATCH_WINDOW_MM = 3.0
RASTER_MM = 0.02
HINGE_REACH_MM = 10.0
HINGE_FAR_MM = 35.0  # a long strap hinge (PETG folding 90° or more) runs this far
HINGE_FAR_RES_MM = 0.04
FIN_STEP_MM = 0.3
FIN_LOOK_MM = 2.0


# --- geometry helpers -----------------------------------------------------------


def _unit(v) -> np.ndarray:
    v = np.asarray(v, float)
    n = np.linalg.norm(v)
    return v / n if n > 1e-12 else v


def _frame(axis, bend=None) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """u along the bend (perpendicular to the axis), v across it, w along the axis."""
    w = _unit(axis)
    u = None
    if bend is not None:
        b = np.asarray(bend, float)
        b = b - (b @ w) * w
        if np.linalg.norm(b) > 1e-6:
            u = _unit(b)
    if u is None:
        seed = np.eye(3)[int(np.argmin(np.abs(w)))]
        u = _unit(seed - (seed @ w) * w)
    return u, np.cross(w, u), w


def _verts(solid: Manifold) -> np.ndarray:
    return np.asarray(solid.to_mesh().vert_properties)[:, :3]


def _near(solid: Manifold, center, half: float) -> Manifold:
    """The solid clipped to a cube round center, so big parts slice fast."""
    c = np.asarray(center, float)
    cube = Manifold.cube([2 * half] * 3).translate(list(c - half))
    clipped = solid ^ cube
    return clipped if not clipped.is_empty() else solid


def _signed_area(ring: np.ndarray) -> float:
    x, y = ring[:, 0], ring[:, 1]
    return 0.5 * float(np.dot(x, np.roll(y, -1)) - np.dot(y, np.roll(x, -1)))


def _local(solid, origin, frame) -> Manifold:
    """The solid in the (u, v, w) frame about origin."""
    rot = np.array(frame)
    m = np.zeros((3, 4))
    m[:, :3] = rot
    m[:, 3] = -rot @ np.asarray(origin, float)
    return _manifold(solid).transform(m)


def _cut(local: Manifold, t: float) -> list[Polygon]:
    """One connected component per polygon, holes kept (Manifold's own slicer)."""
    polys = []
    for comp in local.slice(float(t)).decompose():
        rings = [np.asarray(r, float) for r in comp.to_polygons() if len(r) >= 3]
        if not rings:
            continue
        areas = [_signed_area(r) for r in rings]
        k = int(np.argmax(areas))
        holes = [r for i, r in enumerate(rings) if i != k and areas[i] < 0]
        p = Polygon(rings[k], holes)
        if p.area > 1e-4:
            polys.append(p if p.is_valid else p.buffer(0))
    return polys


class _Slices:
    """Sections along w about origin every `step`, cut only when first read, so a walk along a
    beam slices only as far as the beam runs. The solid is clipped to `across` mm round the
    axis and `reach` mm along it."""

    def __init__(self, solid, origin, frame, step=STEP_MM, across=NEAR_MM, reach=REACH_MM):
        local = _local(solid, origin, frame)
        clip = Manifold.cube([2 * across, 2 * across, 2 * reach]).translate([-across, -across, -reach])
        self.local = local ^ clip
        b = np.array(self.local.bounding_box()).reshape(2, 3) if not self.local.is_empty() else np.zeros((2, 3))
        self.heights = np.arange(b[0, 2] + step / 2, b[1, 2], step)
        self.cache: dict[int, list[Polygon]] = {}

    def __len__(self) -> int:
        return len(self.heights)

    def __getitem__(self, i: int) -> list[Polygon]:
        if i not in self.cache:
            self.cache[i] = _cut(self.local, self.heights[i])
        return self.cache[i]


def _sections(solid, origin, frame, heights) -> list[list[Polygon]]:
    """Polygons of the solid cut by planes origin + t w, in (u, v) coordinates about origin."""
    local = _local(solid, origin, frame)
    return [_cut(local, t) for t in heights]


def _manifold(solid) -> Manifold:
    if isinstance(solid, Manifold):
        return solid
    from clay_py.negative import to_manifold

    return to_manifold(solid)


def moments(poly: Polygon) -> dict:
    """Exact area, centroid and centroidal second moments of a polygon with holes."""
    poly = orient(poly, 1.0)
    a = sx = sy = ixx = iyy = ixy = 0.0
    for ring in [poly.exterior, *poly.interiors]:
        p = np.asarray(ring.coords)[:, :2]
        x0, y0, x1, y1 = p[:-1, 0], p[:-1, 1], p[1:, 0], p[1:, 1]
        cr = x0 * y1 - x1 * y0
        a += cr.sum() / 2
        sx += ((x0 + x1) * cr).sum() / 6
        sy += ((y0 + y1) * cr).sum() / 6
        ixx += ((x0**2 + x0 * x1 + x1**2) * cr).sum() / 12
        iyy += ((y0**2 + y0 * y1 + y1**2) * cr).sum() / 12
        ixy += ((x0 * y1 + 2 * x0 * y0 + 2 * x1 * y1 + x1 * y0) * cr).sum() / 24
    cx, cy = sx / a, sy / a
    return {"area": a, "c": np.array([cx, cy]), "j": np.array([[ixx - a * cx * cx, ixy - a * cx * cy], [ixy - a * cx * cy, iyy - a * cy * cy]])}


def _world_box(points_uvt, origin, frame) -> list[list[float]]:
    u, v, w = frame
    p = np.asarray(points_uvt, float)
    world = np.asarray(origin, float) + np.outer(p[:, 0], u) + np.outer(p[:, 1], v) + np.outer(p[:, 2], w)
    return [[round(float(x), 2) for x in world.min(axis=0)], [round(float(x), 2) for x in world.max(axis=0)]]


def _uvt(poly: Polygon, t: float) -> np.ndarray:
    xy = np.asarray(poly.exterior.coords)[:, :2]
    return np.column_stack([xy, np.full(len(xy), t)])


# --- beams ------------------------------------------------------------------------


def _walk(sections, start: int, step: int, prong: Polygon) -> tuple[int, str, list[tuple[int, Polygon]]]:
    """Follow one component from slice `start` in direction `step`. Returns the last slice
    index on the prong, how it stopped (`end` when it ran out, `sibling` when it merged with
    another component, `body` when its area passed twice its median) and the prong slices."""
    track = [(start, prong)]
    areas = [prong.area]
    i = start
    while 0 <= i + step < len(sections):
        prev_all = sections[i]
        cands = [p for p in sections[i + step] if p.intersects(track[-1][1])]
        if not cands:
            return i, "end", track
        nxt = max(cands, key=lambda p: p.intersection(track[-1][1]).area)
        joined = [q for q in prev_all if q.intersects(nxt) and q.intersection(nxt).area > 1e-4]
        if len(joined) > 1:
            return i, "sibling", track
        if len(areas) >= 4 and nxt.area > 2 * float(np.median(areas)):
            return i, "body", track
        i += step
        track.append((i, nxt))
        areas.append(nxt.area)
    return i, "end", track


def beam_at(solid, axis_w, point_w, bend_w, at_point=False) -> dict | None:
    """The prong under a catch. `axis_w` is the beam's axis (the insertion axis), `point_w`
    the catch, `bend_w` the line the catch bends along (either sign). The load sits on the
    catch's land (its widest slices), at the end nearest the root; with `at_point` it sits at
    `point_w` itself, for a plain beam with no bump whose tip is the catch (a grip fin)."""
    point = np.asarray(point_w, float)
    frame = _frame(axis_w, bend_w)
    u, v, w = frame
    sections = _Slices(solid, point, frame)
    heights = sections.heights
    if len(heights) < 3:
        return None
    i0 = int(np.argmin(np.abs(heights)))
    if not sections[i0]:
        return None
    at = Point(0.0, 0.0)
    prong = min(sections[i0], key=lambda p: p.distance(at))
    if prong.distance(at) > 2.0:
        return None
    ends = {s: _walk(sections, i0, s, prong) for s in (1, -1)}
    merged = [s for s in (1, -1) if ends[s][1] != "end"]
    if not merged:
        return None
    root_dir = merged[0] if len(merged) == 1 else min(merged, key=lambda s: abs(ends[s][0] - i0))
    tip_dir = -root_dir
    root_i, how, root_track = ends[root_dir]
    tip_i, _, tip_track = ends[tip_dir]
    # slices from root to tip, in order
    slices = list(reversed(root_track)) + tip_track[1:]
    t_root = heights[root_i] + root_dir * STEP_MM / 2
    # which side the catch is on: the prong bends away from it
    m0 = moments(prong)
    side = -1.0 if m0["c"][0] > 0 else 1.0  # +1: the catch is on +u
    reach = np.array([side * np.asarray(p.exterior.coords)[:, 0].max() if side > 0 else -np.asarray(p.exterior.coords)[:, 0].min() for _, p in slices])
    ts = np.array([heights[k] for k, _ in slices])
    near = np.abs(ts) <= CATCH_WINDOW_MM
    if not near.any():
        near = np.ones(len(ts), bool)
    top = reach[near].max()
    land = np.where(near & (reach >= top - LAND_MM))[0]
    from_root = np.abs(ts - t_root)
    k_catch = int(np.argmin(np.abs(ts))) if at_point else int(land[np.argmin(from_root[land])])
    length = float(from_root[k_catch])
    rows = []
    for k in range(len(slices)):
        if from_root[k] > length + 1e-9:
            continue
        p = slices[k][1]
        m = moments(p)
        xs = np.asarray(p.exterior.coords)[:, 0]
        ys = np.asarray(p.exterior.coords)[:, 1]
        c = float(side * (xs - m["c"][0]).max()) if side > 0 else float((m["c"][0] - xs).max())
        rows.append([float(from_root[k]), float(m["area"]), float(m["j"][0, 0]), c, float(np.ptp(xs)), float(np.ptp(ys)), float(m["j"][1, 1])])
    if len(rows) < 3:
        return None
    rows.sort(key=lambda r: r[0])
    sec = np.array(rows)
    # root radius: fit a circle to how much deeper than the beam the first 1 mm is
    # (a fillet or a round slot end of radius R adds e(s) with (R - e)² + (R - s)² = R²)
    far = (sec[:, 0] >= 1.0) & (sec[:, 0] <= 2.0)
    h_ref = float(np.median(sec[far, 4])) if far.any() else float(sec[-1, 4])
    near_root = (sec[:, 0] <= 1.0) & (sec[:, 4] - h_ref > 0.01)
    e, s_ = sec[near_root, 4] - h_ref, sec[near_root, 0]
    # a round's depth at the root is about its radius; a taper's is not, so cap the fit by it
    root_radius = min(float(np.median(e + s_ + np.sqrt(2 * e * s_))), 1.5 * float(e.max()) + 0.05) if len(e) else 0.0
    # the gap behind the prong at the catch, along the bend
    cp = slices[k_catch][1]
    others = [p for p in sections[slices[k_catch][0]] if not p.equals(cp)]
    cx, cy = moments(cp)["c"]
    xs = np.asarray(cp.exterior.coords)[:, 0]
    back = xs.min() if side > 0 else xs.max()
    ray = LineString([(back - side * 1e-3, cy), (back - side * 60.0, cy)])
    slot = room = None
    hits = [(Point(back, cy).distance(ray.intersection(p)), p) for p in others if ray.intersects(p)]
    if hits:
        gap, hit = min(hits, key=lambda g: g[0])
        if hit.area < 3 * cp.area:
            slot = round(float(gap), 3)
        else:
            room = round(float(gap), 3)
    round_root = how == "sibling" and slot is not None and root_radius >= 0.4 * slot
    pts = np.vstack([_uvt(p, heights[k]) for k, p in slices])
    # Rooted at both ends (a lid's skirt panel between its corners, a solid spring shoe): the
    # whole span, so the flex check models a beam held at both ends. Taken as a cantilever to
    # the nearer root it would read half the strain.
    both = None
    if len(merged) == 2:
        span = []
        for k in range(len(slices)):
            p = slices[k][1]
            m = moments(p)
            xs = np.asarray(p.exterior.coords)[:, 0]
            span.append([float(from_root[k]), float(m["j"][0, 0]), float(max(xs.max() - m["c"][0], m["c"][0] - xs.min()))])
        span.sort(key=lambda r: r[0])
        both = {"span_mm": round(span[-1][0] + STEP_MM / 2, 3), "sections": [[round(r[0], 3), round(r[1], 5), round(r[2], 4)] for r in span]}
    return {
        "fixed_both": both,
        "length_mm": round(length, 3),
        "root_w": [round(float(x), 3) for x in point + t_root * w],
        "tip_w": [round(float(x), 3) for x in point + heights[tip_i] * w],
        "catch_w": [round(float(x), 3) for x in point + ts[k_catch] * w],
        "axis_w": [round(float(x), 4) for x in (tip_dir * w)],
        "bend_w": [round(float(x), 4) for x in (-side * u)],
        "sections": [[round(r[0], 3), round(r[1], 4), round(r[2], 5), round(r[3], 4), round(r[4], 4), round(r[5], 4)] for r in rows],
        "root_radius_mm": round(root_radius, 3),
        "round_root": bool(round_root),
        "merge": how,
        "slot_mm": slot,
        "room_mm": room,
        "i_side_mm4": round(float(sec[0, 6]), 5),
        "region_w": _world_box(pts, point, frame),
        "h_mm": round(h_ref, 3),
    }


def fin_at(solid, axis_w, point_w, bend_w=None) -> dict | None:
    """A grip fin under a catch. Fins in a hole bend in the plane across the insertion axis
    `axis_w`: the fin's direction is the long side of the least rectangle round the flex
    body's section across the axis, within FIN_LOOK_MM of the catch, and the beam is measured
    along it (and a little way along the fin from the catch, since a slice through the very
    tip may still touch the wall). Fins on a lid's rim run along the axis, as a hook does.
    The more slender of the two, at least twice as long as it is deep, is the fin. Returns
    `beam_at`'s dict."""
    across = _fin_across(solid, axis_w, point_w, bend_w)
    along = beam_at(solid, axis_w, point_w, bend_w)
    found = [b for b in (across, along) if b is not None and b["h_mm"] > 0 and b["length_mm"] >= 2 * b["h_mm"]]
    return max(found, key=lambda b: b["length_mm"] / b["h_mm"]) if found else None


def beam_across(solid, axis_w, point_w, bend_w=None) -> dict | None:
    """A leaf spring lying across the insertion axis `axis_w` with the catch at its tip (a lid's
    side latch, a horizontal leaf-spring snap): measured as a grip fin across the hole is, the
    load at the catch. Returns `beam_at`'s dict."""
    return _fin_across(solid, axis_w, point_w, bend_w)


def _fin_across(solid, axis_w, point_w, bend_w=None) -> dict | None:
    w = _unit(axis_w)
    u0, v0, _ = _frame(w, bend_w)
    point = np.asarray(point_w, float)
    near = [p for p in _cut(_local(_near(_manifold(solid), point, FIN_LOOK_MM + 1.0), point, (u0, v0, w)), 0.0)]
    look = Point(0.0, 0.0).buffer(FIN_LOOK_MM)
    bits = [g for p in near for g in _parts(p.intersection(look))]
    if not bits:
        return None
    fin = min(bits, key=lambda g: g.distance(Point(0.0, 0.0)))
    if fin.distance(Point(0.0, 0.0)) > 1.0 or fin.area < 1e-3:
        return None
    rect = np.asarray(fin.minimum_rotated_rectangle.exterior.coords)[:4]
    sides = [rect[1] - rect[0], rect[2] - rect[1]]
    along = max(sides, key=lambda e: float(np.hypot(*e)))
    d = _unit(along[0] * u0 + along[1] * v0)
    found = []
    for shift in (0.0, FIN_STEP_MM, -FIN_STEP_MM):
        b = beam_at(solid, d, point + shift * d, np.cross(w, d), at_point=True)
        if b is not None and b["h_mm"] > 0 and b["length_mm"] >= 2 * b["h_mm"]:
            found.append(b)
    return max(found, key=lambda b: b["length_mm"] / b["h_mm"]) if found else None


def _parts(geom) -> list[Polygon]:
    if geom.is_empty:
        return []
    if isinstance(geom, Polygon):
        return [geom]
    return [g for g in getattr(geom, "geoms", []) if isinstance(g, Polygon) and g.area > 1e-4]


# --- rings ------------------------------------------------------------------------


def _ring_poly(polys: list[Polygon], at: Point) -> Polygon | None:
    rings = [p for p in polys if p.interiors]
    if not rings:
        return None
    return min(rings, key=lambda p: p.exterior.distance(at) if not p.contains(at) else 0.0)


def ring_at(solid, axis_w, point_w, other=None) -> dict | None:
    """The ring an annular catch sits on: mean diameter, wall, and how far the catch is from
    the tube's open end. None when the section there has no hole (a solid boss). `other`,
    the part it snaps onto, tells a hub (the other part inside: contact on the bore) from a
    hollow shaft (the other part outside)."""
    point = np.asarray(point_w, float)
    frame = _frame(axis_w)
    u, v, w = frame
    step = 0.1
    sections = _Slices(solid, point, frame, step=step, across=80.0, reach=80.0)
    heights = sections.heights
    if len(heights) == 0:
        return None
    i0 = int(np.argmin(np.abs(heights)))
    ring = _ring_poly(sections[i0], Point(0, 0))
    if ring is None:
        return None
    hole = max(ring.interiors, key=lambda r: Polygon(r).area)
    r_out = math.sqrt(Polygon(ring.exterior).area / math.pi)
    r_in = math.sqrt(Polygon(hole).area / math.pi)
    center = Polygon(hole).centroid
    r_pt = center.distance(Point(0, 0))
    contact = "inner" if abs(r_pt - r_in) <= abs(r_pt - r_out) else "outer"
    if other is not None:
        theirs = _sections(_near(_manifold(other), point, 80.0), point, frame, [heights[i0]])[0]
        inside = sum(p.intersection(Polygon(hole)).area for p in theirs)
        outside = sum(p.difference(Polygon(ring.exterior)).area for p in theirs)
        if inside or outside:
            contact = "inner" if inside >= outside else "outer"
    # walk both ways: the open end is where the ring runs out still hollow
    ends, pts = [], [_uvt(ring, 0.0)]
    for s in (1, -1):
        i, prev = i0, ring
        while 0 <= i + s < len(sections):
            nxt = [p for p in sections[i + s] if p.intersects(prev)]
            if not nxt:
                ends.append(abs(heights[i] - heights[i0]) + step / 2)
                break
            p = max(nxt, key=lambda q: q.intersection(prev).area)
            if not p.interiors:
                break  # closed: a cap's top or a solid end
            i, prev = i + s, p
            if abs(heights[i] - heights[i0]) <= 3.0:
                pts.append(_uvt(p, heights[i]))
        else:
            ends.append(abs(heights[i] - heights[i0]) + step / 2)
    pts = np.vstack(pts)
    return {
        "d_mm": round(r_out + r_in, 3),
        "d_in_mm": round(2 * r_in, 3),
        "d_out_mm": round(2 * r_out, 3),
        "wall_mm": round(r_out - r_in, 3),
        "contact": contact,
        "from_end_mm": round(min(ends), 3) if ends else None,
        "region_w": _world_box(pts, point, frame),
    }


# --- rasters (webs and strips) ------------------------------------------------------


def _raster(polys: list[Polygon], center, half: float, res: float = RASTER_MM) -> tuple[np.ndarray, np.ndarray]:
    """Boolean image of the polygons in a square of half-size `half` round center, and the
    (u, v) of pixel (0, 0)."""
    from matplotlib.path import Path as MPath

    n = int(math.ceil(2 * half / res))
    x0 = np.array(center, float) - half
    xs = x0[0] + (np.arange(n) + 0.5) * res
    ys = x0[1] + (np.arange(n) + 0.5) * res
    gx, gy = np.meshgrid(xs, ys, indexing="ij")
    pts = np.column_stack([gx.ravel(), gy.ravel()])
    img = np.zeros(n * n, bool)
    window = shapely_box(x0[0], x0[1], x0[0] + 2 * half, x0[1] + 2 * half)
    for p in polys:
        if not p.intersects(window):
            continue
        b = p.bounds
        sel = (pts[:, 0] >= b[0]) & (pts[:, 0] <= b[2]) & (pts[:, 1] >= b[1]) & (pts[:, 1] <= b[3])
        if not sel.any():
            continue
        inside = MPath(np.asarray(p.exterior.coords)[:, :2]).contains_points(pts[sel])
        for h in p.interiors:
            inside &= ~MPath(np.asarray(h.coords)[:, :2]).contains_points(pts[sel])
        img[np.where(sel)[0][inside]] = True
    return img.reshape(n, n), x0


def _connects(mask: np.ndarray, a: np.ndarray, b: np.ndarray) -> bool:
    lab, _ = ndimage.label(mask)
    la = set(np.unique(lab[a & mask])) - {0}
    lb = set(np.unique(lab[b & mask])) - {0}
    return bool(la & lb)


def _neck(img: np.ndarray, x0, origin_uv, res: float, far: float = HINGE_REACH_MM) -> dict | None:
    """The thinnest neck between the two sides of a section, round origin_uv, looking out to
    `far` mm from it."""
    n = img.shape[0]
    xs = x0[0] + (np.arange(n) + 0.5) * res
    ys = x0[1] + (np.arange(n) + 0.5) * res
    gx, gy = np.meshgrid(xs, ys, indexing="ij")
    dist = np.hypot(gx - origin_uv[0], gy - origin_uv[1])
    sides = None
    for r in sorted({far, HINGE_REACH_MM, 6.0, 3.0, 1.5}, reverse=True):
        if r > far:
            continue
        lab, k = ndimage.label(img & (dist > r))
        if k >= 2:
            sizes = ndimage.sum(np.ones_like(lab), lab, range(1, k + 1))
            big = np.argsort(sizes)[::-1][:2] + 1
            a, b = lab == big[0], lab == big[1]
            if _connects(img, a, b):
                sides = (a, b, r)
                break
    if sides is None:
        return None
    a, b, reach = sides
    edt = ndimage.distance_transform_edt(img)
    lo, hi = 0.0, float(edt.max())
    for _ in range(14):
        mid = (lo + hi) / 2
        if _connects(edt >= mid, a, b):
            lo = mid
        else:
            hi = mid
    h = 2 * lo * res
    if h <= 0:
        return None
    # thin region: what an opening by a disc of 0.75 h removes
    r_px = 0.75 * h / res
    core = edt >= r_px
    opened = ndimage.distance_transform_edt(~core) <= r_px if core.any() else np.zeros_like(img)
    thin = img & ~opened & (dist <= max(reach, far) + 1.0)
    lab, k = ndimage.label(thin)
    webs = []
    for i in range(1, k + 1):
        comp = lab == i
        if _connects(img & ~comp, a, b):
            continue  # a fin or an edge, not a neck in series
        webs.append(comp)
    if not webs:
        return None
    # the thinnest web: the one holding the bottleneck
    minw = []
    for comp in webs:
        sl = ndimage.find_objects(comp.astype(int))[0]
        pad = int(r_px) + 2
        sl = tuple(slice(max(s.start - pad, 0), min(s.stop + pad, n)) for s in sl)
        local = ndimage.maximum_filter(edt[sl], size=2 * int(r_px) + 1)
        t_local = np.maximum(2 * local * res, h)
        c = comp[sl]
        length = float((res * res / t_local[c]).sum())
        ii, jj = np.nonzero(comp)
        pts = np.column_stack([xs[ii], ys[jj]])
        cov = np.cov((pts - pts.mean(axis=0)).T) if len(pts) > 2 else np.eye(2)
        evals, evecs = np.linalg.eigh(cov)
        proj = (pts - pts.mean(axis=0)) @ evecs
        fill = len(pts) * res * res / max(float(np.ptp(proj[:, 0]) + res) * float(np.ptp(proj[:, 1]) + res), 1e-9)
        minw.append({"h": float(2 * edt[comp].max() * res), "length": length, "normal": evecs[:, 0], "across": evecs[:, 1], "curved": bool(fill < 0.7), "pts": pts})
    best = min(minw, key=lambda m: m["h"])
    return {"h": h, "length": best["length"], "webs": len(webs), "normal": best["normal"], "across": best["across"], "curved": best["curved"], "pts": best["pts"]}


def web(solid, axis_w, origin_w, up_w=None) -> dict | None:
    """A living hinge along `axis_w` through `origin_w`: its thinnest web's thickness and
    length across the hinge, how many webs share the turn, and the sheet's normal. It looks
    HINGE_REACH_MM round the hinge line at 0.02 mm, and when the web runs out of that window
    (a long PETG strap) again HINGE_FAR_MM round it at a coarser HINGE_FAR_RES_MM."""
    near = _web(solid, axis_w, origin_w, HINGE_REACH_MM, RASTER_MM)
    if near is not None and not near["clipped"]:
        return near["out"]
    far = _web(solid, axis_w, origin_w, HINGE_FAR_MM, HINGE_FAR_RES_MM)
    best = far or near
    return best["out"] if best else None


def _web(solid, axis_w, origin_w, reach: float, res: float) -> dict | None:
    origin = np.asarray(origin_w, float)
    frame = _frame(axis_w)
    u, v, w = frame
    solid = _manifold(solid)
    rel = _verts(solid) - origin
    perp = np.linalg.norm(rel - np.outer(rel @ w, w), axis=1)
    along = (rel @ w)[perp <= reach + 2]
    if len(along) == 0:
        return None
    lo, hi = float(along.min()), float(along.max())
    stations = lo + (np.arange(5) + 0.5) / 5 * (hi - lo)
    sections = _sections(solid, origin, frame, stations)
    found = []
    for t, polys in zip(stations, sections):
        if not polys:
            continue
        img, x0 = _raster(polys, (0.0, 0.0), reach + 2, res)
        neck = _neck(img, x0, (0.0, 0.0), res, reach)
        if neck:
            neck["t"] = float(t)
            found.append(neck)
    if not found:
        return None
    best = min(found, key=lambda n: n["h"])
    normal = best["normal"][0] * u + best["normal"][1] * v
    across = best["across"][0] * u + best["across"][1] * v
    pts = np.column_stack([best["pts"], np.full(len(best["pts"]), best["t"])])
    ext = [np.column_stack([n["pts"], np.full(len(n["pts"]), n["t"])]) for n in found]
    # a web found at an end station runs on to that end of the part: the stations sit half a
    # step in, and the region printability leaves out must cover the whole web
    for n, station, t_end in ((found[0], stations[0], lo), (found[-1], stations[-1], hi)):
        if n["t"] == station:
            ext.append(np.column_stack([n["pts"], np.full(len(n["pts"]), t_end)]))
    # a web that reaches the edge of the window may run on past it
    clipped = bool(np.hypot(best["pts"][:, 0], best["pts"][:, 1]).max() >= reach - 0.5)
    return {
        "clipped": clipped,
        "out": {
            "thickness_mm": round(best["h"], 3),
            "length_mm": round(best["length"], 3),
            "webs": int(max(n["webs"] for n in found)),
            "stations": len(found),
            "normal_w": [round(float(x), 4) for x in _unit(normal)],
            "across_w": [round(float(x), 4) for x in _unit(across)],
            "curved": bool(best["curved"]),
            "region_w": _world_box(np.vstack(ext + [pts]), origin, frame),
        },
    }


def strip(solid, up_w, region_w=None, travel_w=None) -> dict | None:
    """A flat spring or bistable beam: the run thickness (the distance transform's ridge) and
    total run length (area / thickness) of the section at mid-height of `region_w` (or the
    whole solid), cut across print up. With `travel_w`, also how many runs a line along the
    travel crosses (`runs`) and the runs' span across it (`run_span_mm`)."""
    solid = _manifold(solid)
    frame = _frame(up_w)
    u, v, w = frame
    bounds = np.asarray(region_w, float) if region_w is not None else np.array(solid.bounding_box()).reshape(2, 3)
    mid = bounds.mean(axis=0)
    corners = np.array([[x, y, z] for x in bounds[:, 0] for y in bounds[:, 1] for z in bounds[:, 2]])
    hs = (corners - mid) @ w
    height = float(np.ptp(hs))
    polys = _sections(solid, mid, frame, [0.0])[0]
    if not polys:
        return None
    cu, cv = (corners - mid) @ u, (corners - mid) @ v
    clip = shapely_box(cu.min(), cv.min(), cu.max(), cv.max())
    polys = [p.intersection(clip) for p in polys]
    polys = [g for p in polys for g in (getattr(p, "geoms", None) or [p]) if isinstance(g, Polygon) and g.area > 1e-4]
    if not polys:
        return None
    half = max(cu.max() - cu.min(), cv.max() - cv.min()) / 2 + 0.5
    res = max(RASTER_MM, half / 600)
    img, x0 = _raster(polys, ((cu.max() + cu.min()) / 2, (cv.max() + cv.min()) / 2), half, res)
    if not img.any():
        return None
    edt = ndimage.distance_transform_edt(img)
    ridge = (edt == ndimage.maximum_filter(edt, size=3)) & img & (edt >= 2)
    if not ridge.any():
        return None
    t = 2 * edt[ridge] * res
    h = float(np.percentile(t, 25))
    thin = img & (ndimage.maximum_filter(edt, size=max(3, int(1.5 * h / res))) * 2 * res <= 1.5 * h)
    area = float(thin.sum() * res * res) or float(img.sum() * res * res)
    ii, jj = np.nonzero(thin if thin.any() else img)
    xs, ys = x0[0] + (ii + 0.5) * res, x0[1] + (jj + 0.5) * res
    pts = np.column_stack([xs, ys, np.zeros(len(xs))])
    out = {
        "thickness_mm": round(h, 3),
        "run_length_mm": round(area / h, 2),
        "height_mm": round(height, 3),
        "region_w": _world_box(pts, mid, frame),
    }
    if travel_w is not None and thin.any():
        t = np.asarray(travel_w, float)
        d = _unit([t @ u, t @ v])
        n = np.array([-d[1], d[0]])
        across = pts[:, :2] @ n
        lo, hi = float(across.min()), float(across.max())
        along = pts[:, :2] @ d
        counts = []
        for q in (0.3, 0.5, 0.7):
            c = lo + q * (hi - lo)
            ts = np.arange(along.min() - 1, along.max() + 1, res / 2)
            line = np.outer(ts, d) + c * n
            ii = np.clip(((line[:, 0] - x0[0]) / res).astype(int), 0, thin.shape[0] - 1)
            jj = np.clip(((line[:, 1] - x0[1]) / res).astype(int), 0, thin.shape[1] - 1)
            hit = thin[ii, jj]
            counts.append(int(np.count_nonzero(hit[1:] & ~hit[:-1])))
        out["runs"] = max(1, int(np.median(counts)))
        out["run_span_mm"] = round(hi - lo, 2)
    return out


# --- torsion bars ---------------------------------------------------------------------


def bar_at(solid, axis_w, origin_w) -> dict | None:
    """A torsion bar along `axis_w` through `origin_w`: its section (polar and Roark
    dimensions) and the free length from origin to where it meets its supports."""
    origin = np.asarray(origin_w, float)
    frame = _frame(axis_w)
    u, v, w = frame
    sections = _Slices(solid, origin, frame)
    heights = sections.heights
    if len(heights) < 3:
        return None
    i0 = int(np.argmin(np.abs(heights)))
    if not sections[i0]:
        return None
    start = min(sections[i0], key=lambda p: p.distance(Point(0, 0)))
    if start.distance(Point(0, 0)) > 1.0:
        return None
    # walk each way; the bar is the thinnest run, its free length how far it stays thin,
    # and a side counts when the bar ends in something thicker (its support)
    sides, bar = [], start
    for s in (1, -1):
        i, prev, areas, polys = i0, start, [start.area], [start]
        supported = False
        while 0 <= i + s < len(sections):
            cands = [p for p in sections[i + s] if p.intersects(prev)]
            if not cands:
                break
            prev = max(cands, key=lambda q: q.intersection(polys[-1]).area)
            i += s
            if prev.area > 2.5 * min(areas) and min(areas) < 0.8 * areas[0] or prev.area > 2.5 * areas[0]:
                supported = True
                break
            areas.append(prev.area)
            polys.append(prev)
        a = np.asarray(areas)
        thin = a <= 1.2 * a.min()
        if supported:
            sides.append(float(thin.sum() * STEP_MM))
        k = int(np.argmin(a))
        if polys[k].area < bar.area:
            bar = polys[k]
    if not sides:
        return None
    m = moments(bar)
    evals, evecs = np.linalg.eigh(m["j"])
    xy = np.asarray(bar.exterior.coords)[:, :2] - m["c"]
    t_mm = float(np.ptp(xy @ evecs[:, 0]))
    b_mm = float(np.ptp(xy @ evecs[:, 1]))
    return {
        "length_mm": round(min(sides), 3),
        "bars": len(sides),
        "t_mm": round(t_mm, 3),
        "b_mm": round(b_mm, 3),
        "j_mm4": round(float(evals.sum()), 4),
        "round": bool(abs(m["area"] - math.pi * t_mm * b_mm / 4) < 0.05 * m["area"]),
        "region_w": _world_box(_uvt(bar, 0.0), origin, frame),
    }
