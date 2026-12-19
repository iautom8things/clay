"""Plates for a print export (docs/ASSEMBLY.md 4.3): which parts print together, and where.

Parts arrive turned to their print orientation. Small parts share plates by material and colour, so
a plate prints without filament changes; a tiny part (a pin, a clip) joins a plate of another colour
when it fits, and keeps its own colour through the AMS for its few layers.

Parts pack by their footprint, the silhouette seen from above, so a small part can sit in a large
one's corner or hole, and each may turn about Z in 15° steps, which never changes how it prints. The
bed is a raster of CELL mm cells. For each turn, an FFT correlation of the cells a plate has taken
with the part's finds every free spot at once; the spot that keeps the plate's parts most compact
wins. A raster takes every cell its shape touches, so it only ever widens a gap, and the placements
are checked against the footprints exactly at the end.
"""

import math
from collections import OrderedDict
from dataclasses import dataclass, field

import cv2
import numpy as np
import shapely
from scipy import fft
from shapely import affinity
from shapely.geometry import MultiPolygon, Polygon, box

from clay_py.events import UserError

SPACING = 8.0
TEST_PLATE = "Test prints (print first)"
TINY = 0.05  # of the usable bed: a colour this small rides on another colour's plate
TOWER = 45.0  # mm of bed a prime tower may take: 35 wide, its brim, and room for its depth
TOWER_WIDTH = 35.0  # mm, Bambu's prime_tower_width; TOWER keeps the extra for brim and depth
TOWER_MIN = 15.0  # smallest prime_tower_width still worth placing
TOWER_GAP = 5.0
BRIM = 3.0  # mm from a tower's square to the tower itself
QUARTERS = (0, 90, 180, 270)
FREE_TURNS = tuple(t for t in range(15, 360, 15) if t % 90)
CELL = 1.0  # mm: the packing raster
PIXEL = 0.25  # mm: the footprint raster
SLACK = 0.1  # mm more around every raster, so rounding `at` to 0.1 mm never closes a gap
KEPT = len(QUARTERS + FREE_TURNS)  # part cells' FFTs kept: one part's in every turn


@dataclass
class Bed:
    size: tuple = (256.0, 256.0)
    height: float = 250.0
    margin: float = 6.0
    exclude: list = field(default_factory=list)  # [[x0, y0, x1, y1], ...] in bed coordinates
    name: str = "X1C"  # the printer, for messages

    @property
    def usable(self) -> tuple:
        m = self.margin
        return (m, m, self.size[0] - m, self.size[1] - m)

    @property
    def usable_area(self) -> float:
        x0, y0, x1, y1 = self.usable
        return (x1 - x0) * (y1 - y0)


def bed_from(machine: dict | None, name: str = "X1C") -> Bed:
    """The bed from a machine profile's printable_area, printable_height and bed_exclude_area."""
    machine = machine or {}

    def pts(key):
        return [tuple(float(v) for v in p.split("x")) for p in machine.get(key) or []]

    area = pts("printable_area")
    size = (max(x for x, _ in area), max(y for _, y in area)) if area else (256.0, 256.0)
    ex = pts("bed_exclude_area")
    exclude = [[min(x for x, _ in ex), min(y for _, y in ex), max(x for x, _ in ex), max(y for _, y in ex)]] if len(ex) >= 3 else []
    height = float(machine.get("printable_height") or 250.0)
    return Bed(size=size, height=height, exclude=exclude, name=name)


# --- footprints ---------------------------------------------------------------


def footprint(mesh):
    """The XY silhouette of a placed mesh, holes kept (a small part can sit in a ring's): the
    PIXEL cells its triangles touch, traced, simplified and put on a 0.1 mm grid. That is within
    about 0.5 mm outside the silhouette and 0.15 mm inside it. A mesh with no area seen from above
    falls back to its XY box."""
    xy = np.asarray(mesh.vertices)[:, :2]
    if len(mesh.faces) and np.ptp(xy, axis=0).min() >= PIXEL:
        lo = xy.min(axis=0) - PIXEL
        cells = _touched((xy[np.asarray(mesh.faces)] - lo) / PIXEL)
        shape = _traced(cells, lo).simplify(PIXEL).buffer(0.1, join_style="mitre")
        shape = _polygons(shapely.set_precision(shape, 0.1))
        if not shape.is_empty:
            return shape
    w, d = np.maximum(np.ptp(xy, axis=0), PIXEL) if len(xy) else (PIXEL, PIXEL)
    return box(-w / 2, -d / 2, w / 2, d / 2)


def _touched(tri, chunk=65536) -> np.ndarray:
    """The unit cells (row i, column j covers [j, j+1] x [i, i+1]) any triangle touches."""
    rows = math.floor(tri[:, :, 1].max()) + 2
    cols = math.floor(tri[:, :, 0].max()) + 2
    runs = [_runs(tri[k : k + chunk]) for k in range(0, len(tri), chunk)]
    return _filled((rows, cols), *(np.concatenate(r) for r in zip(*runs, strict=True)))


def _runs(v):
    """For convex polygons v (N, k, 2) in cell units, the cells each touches in each row it spans:
    rows, first and last columns. A row band cuts a convex polygon in one run, from the least to
    the most x its edges reach inside the band."""
    y = v[:, :, 1]
    r0 = np.floor(y.min(axis=1)).astype(np.int64)
    n = np.floor(y.max(axis=1)).astype(np.int64) - r0 + 1
    which = np.repeat(np.arange(len(v)), n)
    row = np.repeat(r0, n) + np.arange(int(n.sum())) - np.repeat(np.cumsum(n) - n, n)
    a = v[which]
    b = np.roll(a, -1, axis=1)
    lo = row[:, None].astype(float)
    ya, yb, xa, xb = a[..., 1], b[..., 1], a[..., 0], b[..., 0]
    c0, c1 = np.maximum(np.minimum(ya, yb), lo), np.minimum(np.maximum(ya, yb), lo + 1)
    dy = np.where(ya == yb, 1.0, yb - ya)
    t0 = np.where(ya == yb, 0.0, (c0 - ya) / dy)
    t1 = np.where(ya == yb, 1.0, (c1 - ya) / dy)
    x0, x1 = xa + t0 * (xb - xa), xa + t1 * (xb - xa)
    inside = c0 <= c1
    first = np.where(inside, np.minimum(x0, x1), np.inf).min(axis=1)
    last = np.where(inside, np.maximum(x0, x1), -np.inf).max(axis=1)
    return row, np.floor(first), np.floor(last)


def _filled(shape, row, first, last) -> np.ndarray:
    """A grid with the given runs of cells set; runs past its edges are cut."""
    rows, cols = shape
    j0 = np.clip(first, 0, cols).astype(np.int64)
    j1 = np.clip(last + 1, 0, cols).astype(np.int64)
    keep = (row >= 0) & (row < rows) & (j0 < j1)
    at = row[keep] * (cols + 1)
    n = rows * (cols + 1)
    d = np.bincount(at + j0[keep], minlength=n) - np.bincount(at + j1[keep], minlength=n)
    return np.cumsum(d.reshape(rows, cols + 1), axis=1)[:, :cols] > 0


def _traced(cells, lo):
    """The outline of a footprint raster's cells, through their centres, in mm."""
    contours, hierarchy = cv2.findContours(cells.astype(np.uint8), cv2.RETR_CCOMP, cv2.CHAIN_APPROX_SIMPLE)
    polys = []
    if hierarchy is None:
        return MultiPolygon()
    links = hierarchy[0]

    def mm(c):
        return lo + (c[:, 0, :] + 0.5) * PIXEL

    for k, c in enumerate(contours):
        if links[k][3] != -1 or len(c) < 3:
            continue
        holes, h = [], links[k][2]
        while h != -1:
            if len(contours[h]) >= 3:
                holes.append(mm(contours[h]))
            h = links[h][0]
        polys.append(shapely.make_valid(Polygon(mm(c), holes)))
    return _polygons(shapely.union_all(polys)) if polys else MultiPolygon()


def _polygons(geom):
    """geom's polygons: a Polygon, or a MultiPolygon of several (lines and points dropped)."""
    parts = [p for g in getattr(geom, "geoms", [geom]) for p in getattr(g, "geoms", [g]) if isinstance(p, Polygon) and not p.is_empty]
    return parts[0] if len(parts) == 1 else MultiPolygon(parts)


def _cells(geom, origin, shape) -> np.ndarray:
    """The cells of a CELL mm grid (origin its low corner in mm, shape its rows and columns) that
    geom touches: those its outline crosses, and those whose centres lie inside it."""
    segs = []
    for poly in getattr(geom, "geoms", [geom]):
        for ring in (poly.exterior, *poly.interiors):
            c = (np.asarray(ring.coords) - origin) / CELL
            segs.append(np.stack([c[:-1], c[1:]], axis=1))
    s = np.concatenate(segs)
    edges = _filled(shape, *_runs(s))
    # Inside: each row's centre line crosses the outline an odd number of times to the left.
    (xa, ya), (xb, yb) = s[:, 0].T, s[:, 1].T
    lo, hi = np.minimum(ya, yb), np.maximum(ya, yb)
    r0 = np.ceil(lo - 0.5).astype(np.int64)
    n = np.maximum(np.ceil(hi - 0.5).astype(np.int64) - r0, 0)
    which = np.repeat(np.arange(len(s)), n)
    row = np.repeat(r0, n) + np.arange(int(n.sum())) - np.repeat(np.cumsum(n) - n, n)
    t = (row + 0.5 - ya[which]) / (yb[which] - ya[which])
    x = xa[which] + t * (xb[which] - xa[which])
    rows, cols = shape
    j = np.clip(np.ceil(x - 0.5), 0, cols).astype(np.int64)
    keep = (row >= 0) & (row < rows)
    crossings = np.bincount(row[keep] * (cols + 1) + j[keep], minlength=rows * (cols + 1))
    inside = np.cumsum(crossings.reshape(rows, cols + 1), axis=1)[:, :cols] % 2 == 1
    return edges | inside


def rings(shape) -> list[dict]:
    """A footprint as JSON: [{"outer": [[x, y], ...], "holes": [[[x, y], ...], ...]}], 0.1 mm."""

    def pts(ring):
        return [[round(x, 1), round(y, 1)] for x, y in list(ring.coords)[:-1]]

    return [{"outer": pts(p.exterior), "holes": [pts(h) for h in p.interiors]} for p in getattr(shape, "geoms", [shape])]


def outline(part):
    """A part's footprint grown by its pad (tree supports reach past it), in its placed frame: what
    stays on the bed and SPACING from every other part. The size box when it has no footprint."""
    shape = part.get("footprint")
    if shape is None:
        w, d = part["size"][:2]
        shape = box(-w / 2, -d / 2, w / 2, d / 2)
    pad = part.get("pad") or 0.0
    return shape.buffer(pad) if pad else shape


def placed(shape, entry):
    """A placed-frame shape where a plate entry puts it: turned turn_z about its origin, then moved to `at`."""
    turned = affinity.rotate(shape, entry["turn_z"], origin=(0, 0))
    return affinity.translate(turned, *entry["at"])


# --- packing ---------------------------------------------------------------


class Piece:
    """One part's packing data: its outline, and its cells in each turn."""

    def __init__(self, part):
        self.part, self.id = part, part["id"]
        self.footprint = outline({**part, "pad": 0})
        self.shape = outline(part)
        pad = part.get("pad") or 0.0
        self.grown = self.footprint.buffer(pad + SPACING / 2 + SLACK)
        self.room = self.footprint.buffer(SPACING / 2).area  # the bed it takes with its spacing
        x0, y0, x1, y1 = self.shape.bounds
        self.side, self.box_area = max(x1 - x0, y1 - y0), (x1 - x0) * (y1 - y0)
        self.colours = {_colour(part), *(c.lower() for c in part.get("paint") or ())}
        self.alone = None
        self.overflow = False
        self._masks, self._bounds = {}, {}

    def least(self, turn, cluster) -> int:
        """The smallest box cost (Nest.best) this piece in this turn can leave on a plate: a shape
        w mm wide touches at least ceil(w / CELL) columns."""
        if turn not in self._bounds:
            self._bounds[turn] = affinity.rotate(self.grown, turn, origin=(0, 0)).bounds
        x0, y0, x1, y1 = self._bounds[turn]
        h, w = math.ceil((y1 - y0) / CELL), math.ceil((x1 - x0) / CELL)
        if cluster:
            h, w = max(h, cluster[2] - cluster[0]), max(w, cluster[3] - cluster[1])
        return (h + 2) * (w + 2) if turn % 90 else h * w

    def mask(self, turn):
        """(cells, where the cells' low corner sits in the turned frame, the cells' tight [r0, c0,
        r1, c1), the turned outline's bounds)."""
        if turn not in self._masks:
            g = affinity.rotate(self.grown, turn, origin=(0, 0))
            x0, y0, x1, y1 = g.bounds
            corner = (math.floor(x0 / CELL) * CELL, math.floor(y0 / CELL) * CELL)
            cells = _cells(g, corner, (math.floor((y1 - corner[1]) / CELL) + 1, math.floor((x1 - corner[0]) / CELL) + 1))
            rows, cols = np.flatnonzero(cells.any(axis=1)), np.flatnonzero(cells.any(axis=0))
            tight = (rows[0], cols[0], rows[-1] + 1, cols[-1] + 1)
            self._masks[turn] = (cells, corner, tight, affinity.rotate(self.shape, turn, origin=(0, 0)).bounds)
        return self._masks[turn]


class Nest:
    """The packing raster of one bed: its cells, what every plate starts with, and the plates
    already packed for a group of parts."""

    def __init__(self, bed):
        self.bed = bed
        x0, y0, x1, y1 = bed.usable
        margin = math.ceil(SPACING / 2 + SLACK) + 2  # a part's cells reach past the usable bed by half the spacing
        self.origin = (x0 - margin * CELL, y0 - margin * CELL)
        self.shape = (math.ceil((y1 - y0) / CELL) + 2 * margin, math.ceil((x1 - x0) / CELL) + 2 * margin)
        self.fft = (fft.next_fast_len(self.shape[0]), fft.next_fast_len(self.shape[1], real=True))
        self.excluded = np.zeros(self.shape, bool)
        for ex in bed.exclude:
            self.excluded |= _cells(box(*ex).buffer(SPACING / 2 + SLACK), self.origin, self.shape)
        self.towers = {c: _cells(box(c[0], c[1], c[0] + TOWER, c[1] + TOWER).buffer(TOWER_GAP - SPACING / 2 + SLACK), self.origin, self.shape) for c in tower_corners(bed)}
        self.packed = {}
        self._spectra = OrderedDict()

    def at(self, piece, turn, i, j) -> list[float]:
        """The bed point a piece's origin goes to when its cells' low corner is cell (i, j)."""
        corner = piece.mask(turn)[1]
        return [round(self.origin[0] + j * CELL - corner[0], 1), round(self.origin[1] + i * CELL - corner[1], 1)]

    def spectra(self, piece, turns):
        """The conjugate FFTs of a piece's cells in these turns. The last KEPT are kept, so a piece
        trying plate after plate computes its turns once. Keeping more buys nothing: by the time
        another of _pack's orders places the same piece, the pieces between have pushed it out."""
        missing = [t for t in turns if (piece.id, t) not in self._spectra]
        if missing:
            stack = np.zeros((len(missing), *self.fft))
            for k, t in enumerate(missing):
                cells = piece.mask(t)[0]
                stack[k, : cells.shape[0], : cells.shape[1]] = cells
            for t, s in zip(missing, np.conj(fft.rfft2(stack, axes=(-2, -1), workers=-1)), strict=True):
                self._spectra[(piece.id, t)] = s
        for t in turns:
            self._spectra.move_to_end((piece.id, t))
        while len(self._spectra) > KEPT:
            self._spectra.popitem(last=False)
        return np.stack([self._spectra[(piece.id, t)] for t in turns])

    def best(self, spectrum, piece, cluster):
        """The free spot that leaves the plate's parts in the smallest box: (cost, row, -column,
        turn rank, turn, i, j), or None. A free turn must beat a quarter turn by more than a cell
        all round, so a tie keeps the plate tidy. Then the spot nearest the front, then the right,
        so a plate fills its left corners last: the X1C's excluded corner is front left, and the
        prime tower's first corner back left."""
        x0, y0, x1, y1 = self.bed.usable
        best = None
        for turns in (QUARTERS, FREE_TURNS):
            # Only the turns whose cells fit the grid and whose own box could still tie the best spot.
            turns = tuple(t for t in turns if (not best or piece.least(t, cluster) <= best[0]) and all(np.less_equal(piece.mask(t)[0].shape, self.shape)))
            if not turns:
                continue
            free = fft.irfft2(spectrum[None] * self.spectra(piece, turns), s=self.fft, axes=(-2, -1), workers=-1)
            for t, c in zip(turns, free, strict=True):
                cells, corner, (r0, c0, r1, c1), (sx0, sy0, sx1, sy1) = piece.mask(t)
                # The outline stays on the usable bed, with room for `at` to round by 0.05 mm.
                i0 = max(0, math.ceil((y0 + 0.05 - sy0 - self.origin[1] + corner[1]) / CELL - 1e-9))
                i1 = min(self.shape[0] - cells.shape[0], math.floor((y1 - 0.05 - sy1 - self.origin[1] + corner[1]) / CELL + 1e-9))
                j0 = max(0, math.ceil((x0 + 0.05 - sx0 - self.origin[0] + corner[0]) / CELL - 1e-9))
                j1 = min(self.shape[1] - cells.shape[1], math.floor((x1 - 0.05 - sx1 - self.origin[0] + corner[0]) / CELL + 1e-9))
                if i0 > i1 or j0 > j1:
                    continue
                ok = c[i0 : i1 + 1, j0 : j1 + 1] < 0.5
                if not ok.any():
                    continue
                i, j = np.arange(i0, i1 + 1), np.arange(j0, j1 + 1)
                if cluster:
                    h = np.maximum(cluster[2], i + r1) - np.minimum(cluster[0], i + r0)
                    w = np.maximum(cluster[3], j + c1) - np.minimum(cluster[1], j + c0)
                else:
                    h, w = np.full(len(i), r1 - r0), np.full(len(j), c1 - c0)
                if t % 90:
                    h, w = h + 2, w + 2
                cost = np.where(ok, h[:, None] * w[None, :], np.inf)
                least = float(cost.min())
                bi = int(np.flatnonzero((cost == least).any(axis=1))[0])
                bj = int(np.flatnonzero(cost[bi] == least)[-1])
                bi, bj = i0 + bi, j0 + bj
                spot = (least, bi + r0, -(bj + c1), (QUARTERS + FREE_TURNS).index(t), t, bi, bj)
                if best is None or spot[:4] < best[:4]:
                    best = spot
        return best


class Sheet:
    """A plate being packed: the cells its parts take, its parts, and its prime tower's corner."""

    def __init__(self, nest):
        self.nest = nest
        self.taken = np.zeros(nest.shape, bool)
        self.entries, self.pieces = [], []
        self.colours = set()
        self.tower = None
        self.cluster = None  # [r0, c0, r1, c1) of its parts' cells
        self._spectrum = None

    def place(self, piece) -> bool:
        """Puts piece where the plate stays most compact, when it fits. A piece that would make the
        plate print a second colour first takes the first free corner for the prime tower."""
        tower = self.tower
        if tower is None and len(self.colours | piece.colours) > 1:
            tower = next((c for c in self.nest.towers if not (self.nest.towers[c] & self.taken).any()), None)
            if tower is None:
                return False
        spot = self.nest.best(self._blocked(tower), piece, self.cluster)
        if spot is None:
            return False
        *_, turn, i, j = spot
        cells, _, (r0, c0, r1, c1), _ = piece.mask(turn)
        self.taken[i : i + cells.shape[0], j : j + cells.shape[1]] |= cells
        self.tower = tower
        self._add(piece, {"id": piece.id, "at": self.nest.at(piece, turn, i, j), "turn_z": turn, "custom": False}, (i + r0, j + c0, i + r1, j + c1))
        return True

    def put(self, piece, entry):
        """Puts piece where entry says (a hand-made placement, or one part alone)."""
        cells = _cells(placed(piece.grown, entry), self.nest.origin, self.nest.shape)
        self.taken |= cells
        rows, cols = np.flatnonzero(cells.any(axis=1)), np.flatnonzero(cells.any(axis=0))
        bounds = (rows[0], cols[0], rows[-1] + 1, cols[-1] + 1) if len(rows) and len(cols) else (0, 0, self.nest.shape[0], self.nest.shape[1])
        self._add(piece, entry, bounds)

    def _add(self, piece, entry, cells):
        self.entries.append(entry)
        self.pieces.append(piece)
        self.colours |= piece.colours
        c = self.cluster
        self.cluster = cells if c is None else (min(c[0], cells[0]), min(c[1], cells[1]), max(c[2], cells[2]), max(c[3], cells[3]))
        self._spectrum = None

    def _blocked(self, tower):
        if self._spectrum is None or self._spectrum[0] != tower:
            blocked = self.taken | self.nest.excluded
            if tower is not None:
                blocked = blocked | self.nest.towers[tower]
            self._spectrum = (tower, fft.rfft2(blocked.astype(float), s=self.nest.fft, workers=-1))
        return self._spectrum[1]

    @property
    def area(self) -> int:
        c = self.cluster
        return (c[2] - c[0]) * (c[3] - c[1]) if c else 0


ORDERS = (
    lambda p: (-p.shape.area, p.id),
    lambda p: (-p.side, p.id),
    lambda p: (-p.box_area, p.id),
)


def _pack(pieces, nest) -> list[Sheet]:
    """Pieces onto as few plates as they fit, each on the first plate that takes it, largest first;
    the best of a few orders of "largest" (fewest plates, then the smallest boxes)."""
    key = tuple(p.id for p in pieces)
    if key not in nest.packed:
        best, seen = None, set()
        for order in ORDERS:
            seq = sorted(pieces, key=order)
            if tuple(p.id for p in seq) in seen:
                continue
            seen.add(tuple(p.id for p in seq))
            sheets = []
            for piece in seq:
                if not any(s.place(piece) for s in sheets):
                    sheet = Sheet(nest)
                    if not sheet.place(piece):  # fits only exactly, past what the raster can see
                        sheet.put(piece, piece.alone)
                    sheets.append(sheet)
            score = (len(sheets), sum(s.area for s in sheets))
            if best is None or score < best[0]:
                best = (score, sheets)
        nest.packed[key] = best[1]
    return nest.packed[key]


# --- the bed's rules, exactly ---------------------------------------------------------------


def tower_corners(bed, side: float = TOWER) -> list[tuple[float, float]]:
    """Low corners of the `side` squares a prime tower may take, in the order it takes them: back
    left, back right, front right, front left; not those on the excluded area or off the usable bed."""
    x0, y0, x1, y1 = bed.usable
    corners = [(x0, y1 - side), (x1 - side, y1 - side), (x1 - side, y0), (x0, y0)]
    out = []
    for x, y in corners:
        if x < x0 - 1e-9 or y < y0 - 1e-9 or x + side > x1 + 1e-9 or y + side > y1 + 1e-9:
            continue
        if any(_overlap((x, y, x + side, y + side), ex) for ex in bed.exclude):
            continue
        out.append((x, y))
    return out


def _overlap(a, b) -> bool:
    return a[0] < b[2] - 1e-9 and b[0] < a[2] - 1e-9 and a[1] < b[3] - 1e-9 and b[1] < a[3] - 1e-9


def _fault(shape, bed, others=(), tower=None) -> str | None:
    """What keeps a placed outline from printing there: off the usable bed (`outside`), within
    SPACING of the excluded area (`excluded`) or of another part, or TOWER_GAP of the prime tower
    (`overlap`); None when it is clear."""
    if not box(*bed.usable).buffer(1e-6, join_style="mitre").contains(shape):
        return "outside"
    if any(shape.distance(box(*ex)) < SPACING - 1e-6 for ex in bed.exclude):
        return "excluded"
    if tower is not None and shape.distance(box(tower[0], tower[1], tower[0] + TOWER, tower[1] + TOWER)) < TOWER_GAP - 1e-6:
        return "overlap"
    if any(shape.distance(o) < SPACING - 1e-6 for o in others):
        return "overlap"
    return None


def _centred(pieces, entries, bed, tower=None) -> list[dict] | None:
    """The entries slid together toward the bed's middle, or nudged from there clear of the
    excluded area and the prime tower; None when no such spot is clear."""
    shapes = [placed(p.shape, e) for p, e in zip(pieces, entries, strict=True)]
    fx0, fy0, fx1, fy1 = shapely.union_all([placed(p.footprint, e) for p, e in zip(pieces, entries, strict=True)]).bounds
    sx0, sy0, sx1, sy1 = shapely.union_all(shapes).bounds
    x0, y0, x1, y1 = bed.usable
    lo, hi = (x0 - sx0, y0 - sy0), (x1 - sx1, y1 - sy1)
    want = (min(max((bed.size[0] - fx0 - fx1) / 2, lo[0]), hi[0]), min(max((bed.size[1] - fy0 - fy1) / 2, lo[1]), hi[1]))
    shifts = [want]
    blocks = [(ex, SPACING) for ex in bed.exclude] + ([((tower[0], tower[1], tower[0] + TOWER, tower[1] + TOWER), TOWER_GAP)] if tower else [])
    for (ex0, ey0, ex1, ey1), gap in blocks:
        # Round away from the obstruction. A nearest tenth can lose 0.05 mm
        # of clearance even with plenty of space left on the other side.
        shifts += [
            (math.ceil((ex1 + gap - sx0) * 10 - 1e-6) / 10, want[1]),
            (math.floor((ex0 - gap - sx1) * 10 + 1e-6) / 10, want[1]),
            (want[0], math.ceil((ey1 + gap - sy0) * 10 - 1e-6) / 10),
            (want[0], math.floor((ey0 - gap - sy1) * 10 + 1e-6) / 10),
        ]
    shifts.sort(key=lambda s: math.hypot(s[0] - want[0], s[1] - want[1]))
    for dx, dy in shifts:
        dx, dy = _tenth(dx, lo[0], hi[0]), _tenth(dy, lo[1], hi[1])
        if dx is not None and dy is not None and all(_fault(affinity.translate(s, dx, dy), bed, tower=tower) is None for s in shapes):
            return [{**e, "at": [round(e["at"][0] + dx, 1), round(e["at"][1] + dy, 1)]} for e in entries]
    return None


def _tenth(v, lo, hi) -> float | None:
    """v on the 0.1 mm grid `at` keeps, within [lo, hi]; None when no tenth is."""
    lo, hi = math.ceil(lo * 10 - 1e-6) / 10, math.floor(hi * 10 + 1e-6) / 10
    return min(max(round(v, 1), lo), hi) if lo <= hi else None


def _alone(piece, bed) -> dict | None:
    """One part alone on a plate: centred on the bed and nudged clear of the excluded area, in the
    first turn that fits (quarter turns first); None when no turn does."""
    for turn in QUARTERS + FREE_TURNS:
        spot = _centred([piece], [{"id": piece.id, "at": [0.0, 0.0], "turn_z": turn, "custom": False}], bed)
        if spot:
            return spot[0]
    return None


def _check(pieces, entries, bed, tower):
    """Proof that a plate prints: every rule above, exactly, on its footprints."""
    shapes = [placed(p.shape, e) for p, e in zip(pieces, entries, strict=True)]
    for k, (e, s) in enumerate(zip(entries, shapes, strict=True)):
        fault = _fault(s, bed, shapes[k + 1 :], tower)
        if fault:
            raise RuntimeError(f"plate packing broke its rules: {e['id']} ({fault})")


# --- plates ---------------------------------------------------------------


def _too_big(part, bed: Bed) -> str:
    """Only blame support clearance if the same footprint fits without it."""
    x0, y0, x1, y1 = bed.usable
    w, d, h = part["size"]
    if h > bed.height:
        return f"{part['id']} is {h:.0f} mm tall printed this way: the {bed.name} prints {bed.height:.0f} mm. Turn it or split it."
    uw, ud = x1 - x0, y1 - y0
    pad = part.get("pad")
    if pad and _alone(Piece({**part, "pad": 0}), bed):
        return (
            f"{part['id']} is {w:.0f} x {d:.0f} mm. With {pad:g} mm on each side for supports, "
            f"it doesn't fit the {bed.name}'s usable {uw:.0f} x {ud:.0f} mm bed. "
            "Check the supports or change the print orientation."
        )
    corner = " clear of its no-go corner" if bed.exclude and ((w <= uw and d <= ud) or (d <= uw and w <= ud)) else ""
    return f"{part['id']} is {w:.0f} x {d:.0f} mm: it doesn't fit the {bed.name}'s usable {uw:.0f} x {ud:.0f} mm bed{corner} at any turn. Split it."


def _name(parts_by_id, entries, k) -> str:
    names = [parts_by_id[e["id"]]["name"] for e in entries]
    return ", ".join(names) if len(names) <= 3 else f"Small parts {k}"


def _colour(part) -> str:
    return (part.get("color") or "").lower()


def _material(part) -> str:
    return part.get("material") or "pla"


def _colour_groups(pieces, nest) -> list[list[Piece]]:
    """Parts of one material, grouped by colour. A colour whose parts cover under TINY of the bed
    joins the largest other group when they still pack onto one plate: a 1 g pin alone on a plate
    costs a warm-up and a plate swap, while a few filament changes in its layers cost little."""
    groups: dict[str, list] = {}
    for p in pieces:
        groups.setdefault(_colour(p.part), []).append(p)

    def area(group):
        return sum(p.room for p in group)

    big = sorted((g for g in groups.values() if area(g) >= TINY * nest.bed.usable_area), key=lambda g: -area(g))
    tiny = [g for g in groups.values() if area(g) < TINY * nest.bed.usable_area]
    for group in tiny:
        home = next((g for g in big if len(_pack(g + group, nest)) == len(_pack(g, nest))), None)
        if home is None:
            big.append(group)
        else:
            home.extend(group)
    return big


def _kept(layout, pieces, nest):
    """The plates of a hand-made layout, each keeping the placements that still print where they
    are, and why each other one has to move: {id: reason}."""
    sheets, moved, seen = [], {}, set()
    for plate in (layout or {}).get("plates") or []:
        sheet = Sheet(nest)
        for o in plate.get("objects") or []:
            piece = pieces.get(o.get("id"))
            if piece is None or piece.id in seen or piece.overflow:
                continue
            seen.add(piece.id)
            entry = {"id": piece.id, "at": [float(o["at"][0]), float(o["at"][1])], "turn_z": o.get("turn_z") or 0, "custom": True}
            fault = _fault(placed(piece.shape, entry), nest.bed, [placed(p.shape, e) for p, e in zip(sheet.pieces, sheet.entries, strict=True)])
            if fault:
                moved[piece.id] = fault
            else:
                sheet.put(piece, entry)
        if sheet.entries:
            if len(sheet.colours) > 1:
                sheet.tower = next((c for c in nest.towers if not (nest.towers[c] & sheet.taken).any()), None)
            sheets.append(sheet)
    return sheets, moved


def _kind(pieces, bed) -> tuple[str, str | None]:
    """What a hand-made plate holds, as the plates made by the rules say it: (kind, its name if fixed)."""
    parts = [p.part for p in pieces]
    if all(p.get("test") for p in parts):
        return "test", TEST_PLATE
    names = {p.get("plate") for p in parts}
    if len(names) == 1 and None not in names:
        return "named", names.pop()
    if len(parts) == 1 and pieces[0].room > bed.usable_area / 2:
        return "single", None
    return "packed", None


def _by_rules(pieces, nest) -> list[tuple[str, str | None, Sheet]]:
    """Plates for parts no layout places, by the rules of docs/ASSEMBLY.md 4.3, in print order."""
    bed = nest.bed
    tests = [p for p in pieces if p.part.get("test")]
    plates = [("test", TEST_PLATE, s) for s in _pack(tests, nest)] if tests else []
    rest = [p for p in pieces if not p.part.get("test")]
    named: dict[str, list] = {}
    for p in rest:
        if p.part.get("plate"):
            named.setdefault(p.part["plate"], []).append(p)
    others = [("named", name, s) for name, group in named.items() for s in _pack(group, nest)]
    small = []
    for p in rest:
        if p.part.get("plate"):
            continue
        if p.overflow or p.room > bed.usable_area / 2:
            sheet = Sheet(nest)
            sheet.put(p, p.alone)
            others.append(("single", None, sheet))
        else:
            small.append(p)
    for material in sorted({_material(p.part) for p in small}):
        for group in _colour_groups([p for p in small if _material(p.part) == material], nest):
            others += [("packed", None, s) for s in _pack(group, nest)]
    others.sort(key=lambda pl: -max(p.part["size"][0] * p.part["size"][1] for p in pl[2].pieces))
    return plates + others


def plan(parts: list[dict], bed: Bed, layout: dict | None = None, warnings: list[dict] | None = None) -> list[dict]:
    """Plates in print order. A part: {id, name, size: [x, y, z] as printed, material, color, test,
    plate, pad, footprint (its placed frame; the size box when missing), paint (more colours it
    prints with)}. layout: a hand-made arrangement to keep, {"plates": [{"objects": [{id, at,
    turn_z}]}]}. A plate: {name, kind, fill, moved: [{id, reason}], objects: [{id, at, turn_z,
    custom}]}: each part's placed frame turned turn_z° about Z, then moved to bed point `at`.

    A part that overflows the bed with support clearance drops its support pad with a warning; a
    part that still overflows the bed is centred on its own plate with a warning so it can be
    scaled or split in Bambu Studio rather than blocking export."""
    pieces = {p["id"]: Piece(p) for p in parts}
    for p in parts:
        piece = pieces[p["id"]]
        piece.alone = None if p["size"][2] > bed.height else _alone(piece, bed)
        if piece.alone is None:
            pad = p.get("pad") or 0.0
            no_pad = Piece({**p, "pad": 0.0}) if pad and p["size"][2] <= bed.height else None
            spot = _alone(no_pad, bed) if no_pad is not None else None
            if spot is not None:
                no_pad.alone = spot
                pieces[p["id"]] = no_pad
                p["pad"] = 0.0
                if warnings is not None:
                    warnings.append({
                        "code": "bed_overflow",
                        "objects": [p["id"]],
                        "message": f"{_too_big({**p, 'pad': pad}, bed)} Dropped support clearance so the part fits the bed.",
                    })
            else:
                piece.overflow = True
                piece.alone = {"id": piece.id, "at": [round(bed.size[0] / 2, 1), round(bed.size[1] / 2, 1)], "turn_z": 0, "custom": False}
                if warnings is not None:
                    warnings.append({
                        "code": "bed_overflow",
                        "objects": [p["id"]],
                        "message": f"{_too_big(p, bed)} Centred on its own plate so you can scale or cut it in Bambu Studio.",
                    })
    nest = Nest(bed)
    kept, moved = _kept(layout, pieces, nest)
    on_kept = {p.id for s in kept for p in s.pieces}
    loose = [pieces[p["id"]] for p in parts if p["id"] not in on_kept]
    rest = []
    for piece in sorted(loose, key=ORDERS[0]):
        fits = (
            ()
            if piece.overflow
            else (s for s in kept if all(_material(p.part) == _material(piece.part) and bool(p.part.get("test")) == bool(piece.part.get("test")) for p in s.pieces))
        )
        if not any(s.place(piece) for s in fits):
            rest.append(piece)
    order = {pid: k for k, pid in enumerate(pieces)}
    rest.sort(key=lambda p: order[p.id])
    plates = [(*_kind(s.pieces, bed), s) for s in kept] + _by_rules(rest, nest)

    by_id = {p["id"]: p for p in parts}
    out, counts, k = [], {}, 0
    for kind, name, sheet in plates:
        entries = sheet.entries
        overflow_sheet = any(p.overflow for p in sheet.pieces)
        if not overflow_sheet and not any(e["custom"] for e in entries):
            entries = _centred(sheet.pieces, entries, bed, sheet.tower) or entries
        if not overflow_sheet:
            _check(sheet.pieces, entries, bed, sheet.tower)
        if name:
            counts[name] = counts.get(name, 0) + 1
            name = name if counts[name] == 1 else f"{name} {counts[name]}"
        else:
            k += len(entries) > 3
            name = _name(by_id, entries, k)
        out.append({
            "name": name,
            "kind": kind,
            "fill": round(sum(p.footprint.area for p in sheet.pieces) / bed.usable_area, 3),
            "moved": [{"id": e["id"], "reason": moved[e["id"]]} for e in entries if e["id"] in moved],
            "objects": entries,
        })  # fmt: skip
    return out


def prime_tower(plate, parts, bed, side: float = TOWER) -> tuple[float, float] | None:
    """Where a plate's prime tower goes (its front-left corner, as wipe_tower_x/y): the first of
    tower_corners of `side` mm clear of the plate's outlines by TOWER_GAP. The CLI's own default
    (15, 220) is off the A1 mini's 180 mm bed and can sit on a large part; plan keeps that corner
    free on a plate of several colours it packs. None when no corner is clear: a hand-made plate,
    or one large part painted in several colours."""
    shapes = [placed(outline(parts[e["id"]]), e) for e in plate["objects"]]
    for x, y in tower_corners(bed, side):
        spot = box(x, y, x + side, y + side)
        if all(s.distance(spot) >= TOWER_GAP - 1e-6 for s in shapes):
            return round(x + BRIM, 1), round(y + BRIM, 1)
    return None


def fit_tower(plate, parts, bed) -> tuple[float, float, float] | None:
    """(wipe_x, wipe_y, reserved side) of the largest tower that clears a corner, or None.
    The reserved side is the tower's width plus the same room the full tower keeps for its brim
    and depth. A plate that cannot take TOWER_MIN gets no tower, and the export still writes."""
    extra = TOWER - TOWER_WIDTH
    width = TOWER_WIDTH
    while width >= TOWER_MIN - 1e-9:
        side = width + extra
        spot = prime_tower(plate, parts, bed, side)
        if spot is not None:
            return (*spot, side)
        width -= 1.0
    return None


def first_tower(bed) -> tuple[float, float]:
    """The prime tower's spot when no corner is clear: the first corner, wherever the parts are."""
    x, y = (tower_corners(bed) or [bed.usable[:2]])[0]
    return round(x + BRIM, 1), round(y + BRIM, 1)
