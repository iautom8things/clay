"""The plug and socket of a curve split (docs/PLUGINS.md 8.1): the fit field, the six area
stops, the automatic choices, and the cut itself.

The primary cap carries the plug; any other cap stays planar fill. Everything is measured in the
field's frame: `u`, `v` across the cut and `d` the pull direction (the piece slides off along +d).

    cs = caps.build_caps(seam)                     # pull direction and caps
    pieces = caps.split(seam, cs)                  # the planar cut, checked
    field = fit_field(cs, pieces)                  # layers on a 0.25 mm grid
    stop_list = stops(field, tolerance=0.2)        # stop k aims at (k/7)^2 of the cut's area
    auto = choose(field, stop_list, tolerance=0.2) # fill, stop, height, taper, tolerance, plug_on
    rest, piece, report = cut(seam, cs, field, fill="bulge", tolerance=0.2)

**Field** (`Field.describe()` and `Field.tobytes()`): float32, layer-major, each layer `ny` rows of
`nx` cells. Cell (i, j) is centred at `origin + (i + 0.5) * cell * u + (j + 0.5) * cell * v`; a
height h there is the point `+ h * d`. Layers:

- `inset`: signed distance to the primary cap's outline seen along d, positive inside;
- `height`: the cap's height along d (nearest value outside the outline);
- `depth_piece`, `depth_rest`: how far a ray from the cap runs through the piece along +d, or
  through the rest along -d, before it leaves (0 outside the outline).

**Stops.** Stop k's footprint is the set {inset >= t_k}, t_k bisected so its area is (k/7)^2 of
the cut's. A stop is feasible with the plug on a side when the socket wall `t_k - tol/cos(taper)`
is at least MIN_WALL, the plug side has ANCHOR depth under the footprint, and the socket side
has room for the plug plus the gap plus FLOOR. `max_height` is the tallest plug that room allows.

**The cut.** The primary cap is flattened to a land under the footprint, so the drafted walls keep
the gap exact; the land's height keeps it inside the part, and a land that won't fit shrinks. The plug is the footprint opened by the core radius, lofted from SINK under the
land to its height with each ring offset by the draft; the socket is the plug grown by
`tol/cos(taper)` on the walls and `tol` on top. A candidate is accepted only when the plug stays
inside the part and the socket grown by MIN_WALL stays inside its host (Manifold volumes, each
solid checked non-empty); otherwise the next smaller stop is tried, then 0.8 times the height.
A refusal names the quantity that stopped the plug: the cut's width, depth or thickness, the
room for its seat, or its socket's walls.
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from dataclasses import field as dc_field

import manifold3d as mf
import numpy as np
import shapely
from scipy import ndimage

from clay_py.caps import (
    MARGIN,
    OUTSIDE_TOL,
    OVERLAP,
    RIM_SKIP,
    Cap,
    Caps,
    Pieces,
    Refusal,
    Rim,
    Solid,
    bisect,
    edge_table,
    extraction,
    independent,
    overlap,
    samples,
    split,
    surgery,
)

CELL = 0.25  # mm, fit field grid
PAD = 1.0  # mm round the cut's outline
LAYERS = ("inset", "height", "depth_piece", "depth_rest")
STOPS = 6  # stop k aims at (k/7)^2 of the cut's area: AIMIA's 7-tick Area slider
AUTO_STOP = 4  # auto takes the largest feasible stop up to this one (32.7 %)
MIN_WALL = 1.2  # mm round the socket (printability.min_wall)
FLOOR = 1.2  # mm behind the socket
ANCHOR = 1.0  # mm of the plug's own piece under it
CORE = 1.0  # mm, the opening radius before the draft: no fins thinner than this
MIN_H, HEIGHT, MAX_H = 2.0, 5.0, 20.0  # mm: shortest plug, auto's tallest, the param's limit
TAPER = 10.0  # deg
XY_ERROR = 0.1  # mm, a printer's XY error: a smaller gap won't seat a tapered plug
LAND = 1.5  # mm the flat land reaches past the socket
BLEND = 1.0  # mm over which the land blends back into the cap
LAND_EDGE = 0.25  # mm: cap edges across the land's edge are split until shorter
LAND_ROUNDS = 12
RIM_CLEAR = 0.3  # mm the land keeps off the rim
SINK = 0.5  # mm the plug reaches into its own piece
RING_STEP = 0.25  # mm between ring points
LAYER = 0.25  # mm, the grown socket's slabs
ACCEPT = 0.05  # mm3 a plug, or a grown socket, may stick out
MAX_TRIES = 28
HEIGHT_STEP = 0.8
MIN_AREA = 4.0  # mm2, the smallest plug footprint
SHELL = 0.5  # mm3: a boolean's loose shells under this are dropped
VOLUME_TOL = 0.005  # the pieces' volumes add up to the part's minus the gap within this share
QUAD = 16  # shapely buffer segments per quarter circle
BISECT_MM = 1e-4  # insets are bisected to this
HEIGHT_MM = 0.05  # and the tallest plug a footprint holds to this
SIDES = ("piece", "rest")


def check_tolerance(tolerance: float) -> None:
    """The tolerance gate: a gap under the printer's XY error stops a tapered plug short."""
    if tolerance < XY_ERROR - 1e-9:
        raise Refusal("loose_seat", f"A gap under {XY_ERROR:.2f} mm won't let the plug seat.", tolerance=tolerance)


def _sides(plug_on: str) -> tuple[str, ...]:
    if plug_on in SIDES:
        return (plug_on,)
    if plug_on != "auto":
        raise ValueError(f"plug_on must be auto, piece or rest, not {plug_on!r}")
    return SIDES


def _other(side: str) -> str:
    return "rest" if side == "piece" else "piece"


# --------------------------------------------------------------------------- the field


@dataclass
class Field:
    origin: np.ndarray  # the grid's corner, on the plane through the primary cap's centroid
    u: np.ndarray
    v: np.ndarray
    d: np.ndarray
    cell: float
    nx: int
    ny: int
    layers: np.ndarray  # (4, ny, nx) float32
    footprint: shapely.Polygon  # the primary cap's outline, grid coordinates (mm from origin)

    def layer(self, name: str) -> np.ndarray:
        return self.layers[LAYERS.index(name)]

    def centres(self) -> tuple[np.ndarray, np.ndarray]:
        x = (np.arange(self.nx) + 0.5) * self.cell
        y = (np.arange(self.ny) + 0.5) * self.cell
        return np.meshgrid(x, y)

    def point(self, x, y, h) -> np.ndarray:
        x, y, h = (np.asarray(a, float) for a in (x, y, h))
        return self.origin + x[..., None] * self.u + y[..., None] * self.v + h[..., None] * self.d

    def describe(self) -> dict:
        r = lambda a: np.round(np.asarray(a, float), 6).tolist()  # noqa: E731
        return {"origin": r(self.origin), "u": r(self.u), "v": r(self.v), "d": r(self.d), "cell": self.cell,
                "size": [self.nx, self.ny], "layers": list(LAYERS)}

    def tobytes(self) -> bytes:
        return np.ascontiguousarray(self.layers, np.float32).tobytes()


def fit_field(caps: Caps, pieces: Pieces) -> Field:
    cap = caps.primary
    u, v, d = caps.u, caps.v, caps.d
    X, T = cap.points, cap.triangles
    tri = X[T]
    area = 0.5 * np.linalg.norm(np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0]), axis=1)
    centre = (tri.mean(axis=1) * area[:, None]).sum(axis=0) / area.sum()
    rim = X[: cap.n] - centre
    rx, ry = rim @ u, rim @ v
    x0 = math.floor((rx.min() - PAD) / CELL) * CELL
    y0 = math.floor((ry.min() - PAD) / CELL) * CELL
    nx = int(math.ceil((rx.max() + PAD - x0) / CELL))
    ny = int(math.ceil((ry.max() + PAD - y0) / CELL))
    origin = centre + x0 * u + y0 * v
    F0 = shapely.Polygon(np.column_stack([rx - x0, ry - y0]))
    out = Field(origin, u, v, d, CELL, nx, ny, np.zeros((4, ny, nx), np.float32), F0)

    gx, gy = out.centres()
    inside = shapely.contains_xy(F0, gx, gy)
    dist = shapely.distance(shapely.points(gx.ravel(), gy.ravel()), F0.exterior).reshape(gx.shape)
    out.layers[0] = np.where(inside, dist, -dist)

    h = _raster(X, T, out)
    hole = np.isnan(h)
    if hole.all():
        raise ValueError("the cap covers no field cell")
    if hole.any():
        idx = ndimage.distance_transform_edt(hole, return_distances=False, return_indices=True)
        h = h[tuple(idx)]
    out.layers[1] = h

    at = np.flatnonzero(inside.ravel())
    P = out.point(gx.ravel()[at], gy.ravel()[at], h.ravel()[at])
    for k, (solid, sign) in ((2, (pieces.piece, 1.0)), (3, (pieces.rest, -1.0))):
        depth = np.zeros(nx * ny)
        depth[at] = solid.depth(P, sign * d)
        out.layers[k] = depth.reshape(ny, nx)
    return out


def _raster(X, T, f: Field) -> np.ndarray:
    """The cap's height at each cell centre (NaN where it doesn't reach): a height field, so each
    centre lies in one triangle seen along d."""
    rel = X - f.origin
    x, y, z = rel @ f.u / f.cell - 0.5, rel @ f.v / f.cell - 0.5, rel @ f.d
    tx, ty, tz = x[T], y[T], z[T]
    i0 = np.clip(np.ceil(tx.min(axis=1)), 0, f.nx - 1).astype(np.int64)
    i1 = np.clip(np.floor(tx.max(axis=1)), -1, f.nx - 1).astype(np.int64)
    j0 = np.clip(np.ceil(ty.min(axis=1)), 0, f.ny - 1).astype(np.int64)
    j1 = np.clip(np.floor(ty.max(axis=1)), -1, f.ny - 1).astype(np.int64)
    ni, nj = np.maximum(i1 - i0 + 1, 0), np.maximum(j1 - j0 + 1, 0)
    cnt = ni * nj
    rep = np.repeat(np.arange(len(T)), cnt)
    k = np.arange(len(rep)) - np.repeat(np.cumsum(cnt) - cnt, cnt)
    ii, jj = i0[rep] + k % ni[rep], j0[rep] + k // ni[rep]
    ax, ay, bx, by, cx, cy = tx[rep, 0], ty[rep, 0], tx[rep, 1], ty[rep, 1], tx[rep, 2], ty[rep, 2]
    den = (by - cy) * (ax - cx) + (cx - bx) * (ay - cy)
    ok = np.abs(den) > 1e-12
    den = np.where(ok, den, 1.0)
    l1 = ((by - cy) * (ii - cx) + (cx - bx) * (jj - cy)) / den
    l2 = ((cy - ay) * (ii - cx) + (ax - cx) * (jj - cy)) / den
    l3 = 1.0 - l1 - l2
    hit = ok & (l1 >= -1e-9) & (l2 >= -1e-9) & (l3 >= -1e-9)
    out = np.full(f.nx * f.ny, np.nan)
    zz = l1 * tz[rep, 0] + l2 * tz[rep, 1] + l3 * tz[rep, 2]
    out[(jj * f.nx + ii)[hit]] = zz[hit]
    return out.reshape(f.ny, f.nx)


# --------------------------------------------------------------------------- stops


@dataclass
class Stop:
    stop: int
    area_pct: float
    t: float  # mm: the footprint is {inset >= t}
    wall: float  # mm round the socket at the cut
    footprint: shapely.Polygon = dc_field(repr=False)
    max_height: dict = dc_field(default_factory=dict)  # side carrying the plug -> mm, 0 when it can't
    socket_depth: dict = dc_field(default_factory=dict)  # side carrying the plug -> mm of room behind its socket and walls
    anchor: dict = dc_field(default_factory=dict)  # side carrying the plug -> mm of its own piece under it
    walls: dict = dc_field(default_factory=dict)  # side carrying the plug -> the socket's walls, not its mouth, limit the room
    bend: float = 0.0  # mm the cap rises and falls under the grown socket
    narrow: bool = False
    ok: bool = False
    why: str = ""

    def feasible(self, side: str, height: float = MIN_H) -> bool:
        return self.max_height.get(side, 0.0) >= max(height, MIN_H) - 1e-9

    def as_dict(self) -> dict:
        return {"stop": self.stop, "area_pct": round(self.area_pct, 1), "t": round(self.t, 2),
                "max_height": {k: _down(v) for k, v in self.max_height.items()}, "ok": self.ok, "why": self.why}


def _down(mm: float) -> float:
    """A height to 0.01 mm, rounded down: sent back as a param, it still fits the room it was clamped to."""
    return math.floor(mm * 100 + 1e-9) / 100


def inradius(poly) -> float:
    lo, hi = 0.0, max(poly.bounds[2] - poly.bounds[0], poly.bounds[3] - poly.bounds[1])
    while hi - lo > BISECT_MM:
        mid = (lo + hi) / 2
        if poly.buffer(-mid, quad_segs=QUAD).is_empty:
            hi = mid
        else:
            lo = mid
    return lo


def inset_for(poly, frac: float, r_in: float | None = None) -> float:
    """The inset whose footprint holds `frac` of the polygon's area."""
    lo, hi = 0.0, inradius(poly) if r_in is None else r_in
    a0 = poly.area
    while hi - lo > BISECT_MM:
        mid = (lo + hi) / 2
        if poly.buffer(-mid, quad_segs=QUAD).area / a0 > frac:
            lo = mid
        else:
            hi = mid
    return (lo + hi) / 2


def outline(footprint, height: float, taper: float = TAPER):
    """The plug's base: the footprint opened by the core radius CORE + height * tan(taper), so
    no strip is too narrow for its drafted top, and its largest piece kept. None when under
    MIN_AREA."""
    r = CORE + height * math.tan(math.radians(taper))
    g = footprint.buffer(-r, quad_segs=QUAD).buffer(r, quad_segs=QUAD)
    if g.is_empty:
        return None
    if g.geom_type != "Polygon":
        g = max(g.geoms, key=lambda p: p.area)
    g = shapely.Polygon(g.exterior)
    return g if g.area >= MIN_AREA else None


def tallest(footprint, taper: float = TAPER, upto: float = MAX_H) -> float:
    """The tallest plug the footprint holds, up to `upto`: its opening grows with the height
    (outline), so a tall plug on a narrow footprint vanishes. 0 when not even MIN_H fits."""
    if outline(footprint, MIN_H, taper) is None:
        return 0.0
    lo, hi = MIN_H, max(upto, MIN_H)
    if outline(footprint, hi, taper) is not None:
        return hi
    while hi - lo > HEIGHT_MM:
        mid = (lo + hi) / 2
        lo, hi = (mid, hi) if outline(footprint, mid, taper) is not None else (lo, mid)
    return lo


def stops(field: Field, tolerance: float, taper: float = TAPER, plug_on: str = "auto") -> list[Stop]:
    """The six stops and how tall a plug each holds on each side. Depths count from the land,
    flat at the cap's mean height under the plug. The room behind the socket is the least depth
    under its mouth, and under its walls (the socket grown by MIN_WALL, drafted as the cut grows
    it) wherever they reach deeper than the part goes."""
    tan, cos = math.tan(math.radians(taper)), math.cos(math.radians(taper))
    g = tolerance / cos
    grow = g + MIN_WALL / cos
    F0 = field.footprint
    inset, h = field.layer("inset"), field.layer("height")
    r_in = inradius(F0)
    allowed = _sides(plug_on)
    out = []
    for k in range(1, STOPS + 1):
        t = inset_for(F0, (k / 7) ** 2, r_in)
        P = F0.buffer(-t, quad_segs=QUAD)
        s = Stop(k, 100.0 * P.area / F0.area, t, t - g, P)
        on, mouth = inset >= t, inset >= t - g
        lift = (float(h[on].mean()) if on.any() else 0.0) - h  # the land over each cell, along d
        s.bend = float(np.ptp(h[inset >= t - grow])) if (inset >= t - grow).any() else 0.0
        depth = {"piece": field.layer("depth_piece") - lift, "rest": field.layer("depth_rest") + lift}
        # A cell `t - inset` past the plug's edge is under the grown socket up to this height.
        with np.errstate(divide="ignore"):
            reach = (grow - (t - inset)) / tan if tan > 0 else np.where(inset >= t - grow, np.inf, -np.inf)
        anchor = s.anchor
        for side in SIDES:
            other = depth[_other(side)]
            anchor[side] = float(depth[side][on].min()) if on.any() else 0.0
            deep = float(other[mouth].min()) if mouth.any() else 0.0
            under = ~mouth & (reach > 0) & (other < reach)
            walls = float(other[under].min()) if under.any() else math.inf
            s.walls[side] = walls < deep
            s.socket_depth[side] = min(deep, walls)
        # The tallest plug the footprint holds, looked for only as high as either side has room.
        room = {side: float(np.clip(s.socket_depth[side] - tolerance - FLOOR, 0.0, MAX_H)) for side in SIDES}
        top = tallest(P, taper, max(room.values()))
        s.narrow = top < MIN_H
        for side in SIDES:
            good = s.wall >= MIN_WALL - 1e-9 and not s.narrow and anchor[side] >= ANCHOR
            s.max_height[side] = min(room[side], top) if good else 0.0
        s.ok = any(s.feasible(side) for side in allowed)
        if not s.ok:
            if s.narrow:
                s.why = "Too narrow for a plug"
            elif s.wall < MIN_WALL - 1e-9:
                s.why = f"Walls under {MIN_WALL:g} mm"
            elif all(anchor[side] < ANCHOR for side in allowed):
                s.why = "Too thin to hold a plug"
            elif all(s.walls[side] for side in allowed if anchor[side] >= ANCHOR):
                s.why = "Its socket would break through"
            else:
                s.why = f"Too shallow for a {MIN_H:g} mm plug"
        out.append(s)
    return out


def auto_height(stop: Stop, side: str) -> float:
    h = min(HEIGHT, 0.6 * stop.socket_depth[side] - FLOOR)
    return float(np.clip(h, MIN_H, max(stop.max_height[side], MIN_H)))


def _best_stop(stop_list: list[Stop], side: str) -> Stop | None:
    fit = [s for s in stop_list if s.feasible(side)]
    small = [s for s in fit if s.stop <= AUTO_STOP]
    return (small or fit or [None])[-1]


def choose(field: Field, stop_list: list[Stop], tolerance: float, taper: float = TAPER, plug_on: str = "auto",
           name: str = "the part") -> dict:
    """Auto: the side whose largest feasible stop (up to AUTO_STOP) holds the bigger plug, that
    stop, and min(HEIGHT, 0.6 * room - FLOOR) for the height. Planar when nothing fits."""
    best = None
    for side in _sides(plug_on):
        s = _best_stop(stop_list, side)
        if s is None:
            continue
        h = auto_height(s, side)
        volume = s.footprint.area * h
        if best is None or volume > best[0] + 1e-9:
            best = (volume, side, s, h)
    if best is None:
        return {"fill": "planar", "stop": 0, "area_pct": 0.0, "height": 0.0, "taper": taper, "tolerance": tolerance,
                "plug_on": _sides(plug_on)[0], "why": no_room(field, stop_list, tolerance, taper, plug_on, name)}
    _, side, s, h = best
    return {"fill": "bulge", "stop": s.stop, "area_pct": round(s.area_pct, 1), "height": _down(h), "taper": taper,
            "tolerance": tolerance, "plug_on": side, "why": ""}


def no_room(field: Field, stop_list: list[Stop], tolerance: float, taper: float = TAPER, plug_on: str = "auto",
            name: str = "the part") -> str:
    """Why no stop holds a plug, with the quantity that stops it: the cut's width, else the
    material the plug stands on, else the depth behind its socket. Each is the best any stop
    and side reaches."""
    sides = _sides(plug_on)
    wide = [s for s in stop_list if not s.narrow and s.wall >= MIN_WALL - 1e-9]
    if not wide:
        g = tolerance / math.cos(math.radians(taper))
        across = 2 * inradius(field.footprint)
        need = 2 * (MIN_WALL + g + CORE + MIN_H * math.tan(math.radians(taper)))
        return _no_room(f"the cut is {across:.1f} mm across and a plug needs {need:.1f}")
    held = [(s.socket_depth[side], s.stop) for s in wide for side in sides if s.anchor[side] >= ANCHOR]
    if held:
        deep, k = max(held)
        if deep > 0:
            return _no_room(f"the cut is {deep:.1f} mm deep and a plug needs {MIN_H + tolerance + FLOOR:.1f}")
    else:
        thick, side, k = max((s.anchor[side], side, s.stop) for s in wide for side in sides)
        if thick > 0:
            return _no_room(f"{_who(side, name)} is {thick:.1f} mm thick behind the cut and a plug needs {ANCHOR:.1f} to stand on")
    # The land itself would leave the part: the cut is too curved under the plug.
    return _no_room(f"the cut bends {stop_list[k - 1].bend:.1f} mm under the plug, too much for a flat seat inside {name}")


def _no_room(why: str) -> str:
    return f"No room for a plug: {why}. Planar fill glues flat."


def _who(side: str, name: str) -> str:
    return "the piece" if side == "piece" else name


def no_fit(tried: list[dict], name: str = "the part") -> str | None:
    """Why every plug the stops allowed failed when built, from the reason most of them failed
    for, with its best quantity. None when none was built."""
    built = [t for t in tried if t.get("why") in FAILED]
    if not built:
        return None
    counts: dict = {}
    for t in built:
        counts[t["why"]] = counts.get(t["why"], 0) + 1
    why = max(counts, key=counts.get)  # ties: the first seen
    mine = [t for t in built if t["why"] == why]
    if why == "land":
        return _no_room(f"a flat seat for it lacks {min(t['land_mm'] for t in mine):.1f} mm of room inside {name}")
    if why == "outside":
        return _no_room(f"the plug would stick out of {name} by {min(t['plug_out'] for t in mine):.2f} mm³")
    if why == "breach":
        host = _who(_other(mine[0]["side"]), name)
        return _no_room(f"the walls round its socket in {host} would be under {MIN_WALL:g} mm")
    return _no_room(PLAIN[why].format(host=_who(_other(mine[0]["side"]), name)))


# Why a built plug failed, beyond land, outside and breach, which no_fit measures.
PLAIN = {
    "narrow": "the cut narrows too much for a plug that tall",
    "taper": "the tapered walls would cross",
    "empty": "the plug comes out empty",
    "loose": "its socket would cut {host} in two",
    "overlap": "the plug and socket would overlap",
    "volume": "the pieces wouldn't add up to the part",
    "blocked": "the plug would catch as the piece slides off",
}
FAILED = {"land", "outside", "breach", *PLAIN}


# --------------------------------------------------------------------------- the cut


def cut(seam, caps: Caps, field: Field, *, fill: str = "bulge", area: float = 0.0, height: float = 0.0,
        taper: float = TAPER, tolerance: float = 0.2, plug_on: str = "auto", name: str = "the part",
        pieces: Pieces | None = None, stop_list: list[Stop] | None = None):
    """The two pieces, rest first, as trimesh meshes whose `face_attributes["parent"]` holds each
    face's STL face (-1 on faces the cut made), and a report. `area` 0 and `height` 0 choose
    automatically; a given area takes the nearest feasible stop. `pieces` and `stop_list` save
    the work when the caller has them for the same caps, tolerance, taper and plug_on."""
    pieces = pieces or split(seam, caps, name)
    report = {
        "fill": fill,
        "pull": np.round(caps.d, 6).tolist(),
        "seams": [{"loop": c.index, "primary": c.primary, "cap_mm2": round(c.area, 1), "length_mm": round(c.length, 1)} for c in caps.caps],
        "plug": None,
        "checks": list(pieces.checks),
        "warnings": list(caps.warnings),
    }
    if fill == "planar":
        report["volumes"] = {"part": round(pieces.volume, 3), "rest": round(pieces.rest.volume, 3), "piece": round(pieces.piece.volume, 3)}
        report["overlap_mm3"] = round(overlap(pieces.rest, pieces.piece), 4)
        return pieces.rest.mesh(), pieces.piece.mesh(), report
    if fill != "bulge":
        raise ValueError(f"fill must be planar or bulge, not {fill!r}")
    check_tolerance(tolerance)
    stop_list = stop_list or stops(field, tolerance, taper, plug_on)
    auto = choose(field, stop_list, tolerance, taper, plug_on, name)
    if auto["fill"] == "planar":
        forced = _sides(plug_on)
        if len(forced) == 1 and _breaks_through(stop_list, forced[0]):
            raise Refusal("wall_breach", f"A plug on this side would break through {_who(_other(forced[0]), name)}.")
        raise Refusal("no_plug_room", auto["why"])
    sides = _sides(plug_on)
    if len(sides) == 2 and auto["plug_on"] == "rest":
        sides = ("rest", "piece")

    tried, breach = [], False
    for side in sides:
        first = _first_stop(stop_list, side, area)
        if first is None:
            tried.append({"side": side, "why": "no feasible stop"})
            continue
        h0 = height if height > 0 else auto_height(first, side)
        h = h0
        while len(tried) < MAX_TRIES:
            for s in reversed(stop_list[: first.stop]):
                if len(tried) >= MAX_TRIES:
                    break
                rec = {"side": side, "stop": s.stop, "height": round(h, 2)}
                tried.append(rec)
                if not s.feasible(side, h):
                    rec["why"] = s.why or "too shallow at this height"
                    continue
                got = _attempt(seam, caps, field, s, side, h, taper, tolerance, rec)
                breach |= rec.get("why") in ("breach", "outside")
                if got is None:
                    continue
                rest, piece, info = got
                if side != sides[0]:
                    where = "the piece" if side == "piece" else name
                    report["warnings"].append(f"The plug moved to {where}: the other side has no room for it.")
                smaller = [f"{s.area_pct:.0f} %"] if s.stop != first.stop else []
                smaller += [f"{h:.1f} mm high"] if abs(h - h0) > 1e-9 else []
                if smaller:
                    report["warnings"].append(f"The plug shrank to {' and '.join(smaller)} to fit.")
                report["plug"] = info["plug"]
                report["volumes"] = info["volumes"]
                report["overlap_mm3"] = info["overlap_mm3"]
                report["checks"] += [
                    {"code": "walls", "ok": True, "mm": round(s.wall, 2), "text": f"Walls at least {s.wall:.1f} mm round the socket"},
                    {"code": "seat", "ok": True, "mm": tolerance, "text": f"{tolerance:.2f} mm gap round the plug"},
                ]
                report["warnings"] += info["warnings"]
                report["tried"] = tried
                return rest.mesh(), piece.mesh(), report
            if h * HEIGHT_STEP < MIN_H - 1e-9:
                break
            h *= HEIGHT_STEP
    if len(sides) == 1 and breach:
        raise Refusal("wall_breach", f"A plug on this side would break through {_who(_other(sides[0]), name)}.", tried=tried)
    raise Refusal("no_plug_room", no_fit(tried, name) or no_room(field, stop_list, tolerance, taper, plug_on, name), tried=tried)


def _breaks_through(stop_list: list[Stop], side: str) -> bool:
    """Every stop wide enough, and with the material to hold a plug on `side`, has its socket's
    walls breaking out of the other side."""
    held = [s for s in stop_list if not s.narrow and s.wall >= MIN_WALL - 1e-9 and s.anchor[side] >= ANCHOR]
    return bool(held) and all(s.walls[side] for s in held)


def _first_stop(stop_list: list[Stop], side: str, area: float) -> Stop | None:
    if area <= 0:
        return _best_stop(stop_list, side)
    fit = [s for s in stop_list if s.feasible(side)]
    return min(fit, key=lambda s: (abs(s.area_pct - area), -s.stop)) if fit else None


def _attempt(seam, caps: Caps, field: Field, stop: Stop, side: str, h: float, taper: float, tol: float, rec: dict):
    """One candidate, built and accepted, or None with `rec["why"]` set."""
    tan, cos = math.tan(math.radians(taper)), math.cos(math.radians(taper))
    g = tol / cos
    P = outline(stop.footprint, h, taper)
    if P is None:
        rec["why"] = "narrow"
        return None
    landed = _land(caps, field, P, tol, g + MIN_WALL / cos, rec)
    if landed is None:
        rec["why"] = "land"
        return None
    land, z_land = landed
    rest, piece = surgery(seam, caps.replace(land))
    carrier, host = (piece, rest) if side == "piece" else (rest, piece)
    d = field.d
    axis = -d if side == "piece" else d
    flip = side == "piece"
    e2 = -field.v if flip else field.v
    O = field.origin + z_land * d
    place = np.column_stack([field.u, e2, axis, O])
    ring = _ring(P, flip)
    plug = _loft([ring, ring, _offset(ring, -h * tan)], [-SINK, 0.0, h])
    socket = _loft([_offset(ring, g), _offset(ring, g), _offset(ring, g - (h + tol) * tan)], [-SINK, 0.0, h + tol])
    grown = _grown(ring, g + MIN_WALL / cos, tan, h + tol + FLOOR)
    if plug is None or socket is None or grown is None:
        rec["why"] = "taper"
        return None
    plug, socket, grown = (m.transform(place) for m in (plug, socket, grown))
    for m in (plug, socket, grown):
        if m.status() != mf.Error.NoError or m.is_empty() or m.volume() <= 0:
            rec["why"] = "empty"
            return None
    out = (plug - caps.solid.manifold).volume()
    wide = (grown - host.manifold).volume()
    rec.update(plug_out=round(out, 4), breach=round(wide, 4))
    if out >= ACCEPT or wide >= ACCEPT:
        rec["why"] = "outside" if out >= ACCEPT else "breach"
        bad = (grown - host.manifold) if wide >= ACCEPT else (plug - caps.solid.manifold)
        bb = np.asarray(bad.bounding_box(), float)
        rec["at"] = np.round((bb[:3] + bb[3:]) / 2, 2).tolist()
        return None

    warnings = []
    carrier2, w1 = _whole(Solid.of(mf.Manifold.batch_boolean([carrier.manifold, plug], mf.OpType.Add), [carrier]))
    host2, w2 = _whole(Solid.of(mf.Manifold.batch_boolean([host.manifold, socket], mf.OpType.Subtract), [host]))
    if carrier2 is None or host2 is None:
        rec["why"] = "loose"
        return None
    warnings += w1 + w2
    rest2, piece2 = (host2, carrier2) if side == "piece" else (carrier2, host2)
    shared = overlap(rest2, piece2)
    if shared >= OVERLAP:
        rec["why"] = "overlap"
        return None
    part = caps.solid.volume
    gap = ((socket - plug) ^ host.manifold).volume()
    if abs(rest2.volume + piece2.volume - (part - gap)) > VOLUME_TOL * part:
        rec["why"] = "volume"
        return None
    if len(extraction(piece2, rest2, d)):
        rec["why"] = "blocked"
        return None
    rec["ok"] = True
    r = lambda a, k=4: np.round(np.asarray(a, float), k).tolist()  # noqa: E731
    info = {
        "plug": {"on": side, "stop": stop.stop, "area_pct": round(stop.area_pct, 1), "height": round(h, 2), "taper": taper,
                 "gap": tol, "wall_min": round(stop.wall, 2), "footprint_mm2": round(P.area, 1), "land": round(z_land, 4),
                 "frame": {"origin": r(O, 6), "x": r(field.u, 6), "y": r(e2, 6), "axis": r(axis, 6)}, "outline": r(ring)},
        "volumes": {"part": round(part, 3), "rest": round(rest2.volume, 3), "piece": round(piece2.volume, 3), "gap": round(gap, 3)},
        "overlap_mm3": round(shared, 4),
        "warnings": warnings,
    }
    return rest2, piece2, info


def _land(caps: Caps, field: Field, P, tol: float, grow: float, rec: dict) -> tuple[Cap, float] | None:
    """The primary cap flattened to one height over the footprint grown by tol + LAND, kept
    RIM_CLEAR off the rim and blending back over BLEND, and that height. The height is the cap's
    mean under the plug, moved where needed so every cell of the land has room above and below
    it (the depth layers). A land that still won't fit first keeps further off the rim, as far
    as the socket grown by `grow` allows, then shrinks to LAND / 2 and to the gap alone; when
    none fits, None, with `rec["land_mm"]` the room the best one lacked."""
    gx, gy = field.centres()
    h = field.layer("height")
    under = shapely.contains_xy(P, gx, gy)
    mean = float(h[under].mean()) if under.any() else float(h.mean())
    above, below = field.layer("depth_piece"), field.layer("depth_rest")
    need = np.minimum(MARGIN, 0.5 * field.layer("inset"))
    clear = shapely.distance(P, field.footprint.exterior) - grow  # the grown socket's way off the rim
    tries = [(RIM_CLEAR, LAND)] + [(c, LAND) for c in (clear / 2, clear) if c > RIM_CLEAR + 0.05]
    short = math.inf
    for rim, land in tries + [(RIM_CLEAR, LAND / 2), (RIM_CLEAR, 0.0)]:
        zone = P.buffer(tol + land, quad_segs=QUAD).intersection(field.footprint.buffer(-rim, quad_segs=QUAD))
        if zone.is_empty:
            continue
        cells = shapely.contains_xy(zone, gx, gy) & (above > 0) & (below > 0)
        lo = float((h - below + need)[cells].max()) if cells.any() else mean
        hi = float((h + above - need)[cells].min()) if cells.any() else mean
        if lo > hi + 1e-6:
            short = min(short, lo - hi)
            continue
        # From the mean towards the cap's height where the land lacks most room, halfway first.
        z = min(max(mean, lo), hi)
        cap, lacks, toward = _flatten(caps, field, zone, z)
        far = min(max(toward, lo), hi)
        for z in ((z + far) / 2, far) if cap is None and abs(far - z) > 1e-3 else ():
            cap, lacks, _ = _flatten(caps, field, zone, z)
            if cap is not None:
                break
        if cap is not None:
            return cap, z
        short = min(short, lacks)
    rec["land_mm"] = round(short, 2)
    return None


def _flatten(caps: Caps, field: Field, zone, z_land: float) -> tuple[Cap | None, float, float]:
    """The primary cap at z_land over `zone`, blending back over BLEND (or by the rim).
    Triangles across the zone's edge are split until their edges are under LAND_EDGE, so the
    land is flat right up to it. Returns (cap, 0, z_land), or (None, the room the worst moved
    point lacks, the cap's height there)."""
    cap = caps.primary
    n = cap.n
    d = field.d
    h = (cap.points - field.origin) @ d
    base = cap.points - h[:, None] * d
    T = cap.triangles
    pinned = np.zeros(len(h), bool)
    for _ in range(LAND_ROUNDS):
        rel = base - field.origin
        on = shapely.contains_xy(zone, rel @ field.u, rel @ field.v)
        crossing = on[T].any(axis=1) & ~on[T].all(axis=1)
        _, key, _, length = edge_table(base + h[:, None] * d, T, n)
        long = crossing[:, None] & (length == length.max(axis=1, keepdims=True)) & (length > LAND_EDGE)
        edges = independent(key, long)
        if len(edges) == 0:
            break
        T, base, h, pinned = bisect(T, base, h, pinned, edges)
    rel = base - field.origin
    at = shapely.points(rel @ field.u, rel @ field.v)
    dist = shapely.distance(at, zone)
    # Back to the cap over BLEND, or by the rim where it comes sooner.
    rim = shapely.distance(at, field.footprint.exterior)
    w = np.clip(np.maximum(dist / BLEND, dist / np.maximum(dist + rim, 1e-9)), 0.0, 1.0)
    w = w * w * (3 - 2 * w)
    h2 = z_land + (h - z_land) * w
    h2[:n] = h[:n]
    X2 = base + h2[:, None] * d
    X2[:n] = cap.points[:n]
    # Only what the land moved is judged again: the cap itself already passed.
    moved = n + np.flatnonzero(np.abs(h2[n:] - h[n:]) > OUTSIDE_TOL)
    if len(moved):
        rim = Rim(X2[:n])
        lacks = np.minimum(MARGIN, 0.5 * rim.distance(X2[moved])) - caps.solid.signed(X2[moved], MARGIN + 0.2)
        if (lacks > 1e-3).any():
            k = int(np.argmax(lacks))
            return None, float(lacks[k]), float(h[moved[k]])
        touched = np.isin(T, moved).any(axis=1)
        pts = samples(X2, T[touched])
        was = (samples(base + h[:, None] * d, T[touched]) - field.origin) @ d
        far = rim.distance(pts) > RIM_SKIP
        out = -caps.solid.signed(pts[far], MARGIN)
        if (out > OUTSIDE_TOL).any():
            k = int(np.argmax(out))
            return None, float(out[k]), float(was[far][k])
    return Cap(cap.loop, cap.index, X2, T, cap.primary, cap.pushed, cap.min_inside), 0.0, z_land


def _ring(P, flip: bool) -> np.ndarray:
    """The footprint's outline resampled evenly, counter-clockwise in the plug's frame."""
    ext = P.exterior
    n = max(24, int(math.ceil(ext.length / RING_STEP)))
    pts = shapely.get_coordinates(shapely.line_interpolate_point(ext, np.arange(n) / n, normalized=True))
    if flip:
        pts[:, 1] = -pts[:, 1]
    if shapely.LinearRing(pts).is_ccw is False:
        pts = pts[::-1]
    return pts


def _offset(r: np.ndarray, delta: float) -> np.ndarray:
    """Each point moved `delta` along its outward normal (a CCW ring). Valid while |delta| stays
    under the outline's radius of curvature on that side, which the opening guarantees."""
    t = np.roll(r, -1, axis=0) - np.roll(r, 1, axis=0)
    t /= np.maximum(np.linalg.norm(t, axis=1, keepdims=True), 1e-30)
    return r + delta * np.stack([t[:, 1], -t[:, 0]], axis=1)


def _loft(rings: list[np.ndarray], zs: list[float]) -> mf.Manifold | None:
    """A closed solid through rings of equal length at heights zs, or None when a ring crosses
    itself."""
    if not all(shapely.LinearRing(r).is_simple for r in rings):
        return None
    k, n = len(rings), len(rings[0])
    V = np.vstack([np.column_stack([r, np.full(n, z)]) for r, z in zip(rings, zs)])
    i = np.arange(n)
    j = (i + 1) % n
    T = []
    for a in range(k - 1):
        o0, o1 = a * n, (a + 1) * n
        T += [np.column_stack([o0 + i, o0 + j, o1 + j]), np.column_stack([o0 + i, o1 + j, o1 + i])]
    T += [np.asarray(mf.triangulate([rings[0]]), np.int64)[:, ::-1], np.asarray(mf.triangulate([rings[-1]]), np.int64) + (k - 1) * n]
    m = mf.Manifold(mf.Mesh64(np.ascontiguousarray(V), np.vstack(T).astype(np.uint64)))
    return m if m.status() == mf.Error.NoError and m.volume() > 0 else None


def _grown(ring: np.ndarray, grow: float, tan: float, top: float) -> mf.Manifold | None:
    """The socket grown by the wall, as slabs LAYER thick, each as wide as its bottom: a little
    more than the true offset solid, never less."""
    cs = mf.CrossSection([ring])
    slabs = []
    for z0 in np.arange(0.0, top, LAYER):
        z1 = min(z0 + LAYER, top)
        sec = cs.offset(grow - z0 * tan, mf.JoinType.Round, 2.0, 64)
        if sec.is_empty():
            break
        slabs.append(mf.Manifold.extrude(sec, z1 - max(z0, 0.01)).translate((0, 0, max(z0, 0.01))))
    if not slabs:
        return None
    return mf.Manifold.batch_boolean(slabs, mf.OpType.Add)


def _whole(s: Solid) -> tuple[Solid | None, list[str]]:
    """The solid in one piece: loose shells under SHELL are dropped with a warning; a bigger one
    means the boolean broke the piece apart."""
    parts = s.manifold.decompose()
    if len(parts) == 1:
        return s, []
    parts.sort(key=lambda m: -m.volume())
    if any(p.volume() >= SHELL for p in parts[1:]):
        return None, []
    dropped = len(parts) - 1
    return Solid.of(parts[0], [s]), [f"Dropped {dropped} loose sliver{'s' if dropped > 1 else ''} the plug left behind."]
