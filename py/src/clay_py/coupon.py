"""Read the fit coupon from one photo of it on the Clay mat: which labeled hole holds a peg.

The user leaves the peg in the tightest hole it slides into and, if they printed a second peg,
another in the tightest hole it presses into, handles off the front edge, and photographs the
coupon on the mat from above. An empty hole shows the paper through it; a hole holding a peg is
covered by the peg's handle, in the coupon's own filament. The mat check (trace.checked_mat)
gives a true-scale, top-down page; the coupon is found there by its row of holes, turned and
placed by its outline, and each hole is read open or covered. Nothing is learned: the layout is
holes.scad's and every threshold is written here.

The coupon frame is holes.scad's: x along the row from the 0 hole's end, y from the front edge
toward the wall, millimetres. On the page (y down) the wall lies to the left of the row's way.
"""

import math
from dataclasses import dataclass

import cv2
import numpy as np

from clay_py import trace
from clay_py.events import UserError

NOMINAL = 6.0  # the peg's diameter
GAPS = (0.0, 0.05, 0.10, 0.15, 0.20, 0.25, 0.30, 0.40)  # clearance per side, as labeled
LABELS = ("0", ".05", ".10", ".15", ".20", ".25", ".30", ".40")
PITCH = NOMINAL + 2 * max(GAPS) + 3
LENGTH = len(GAPS) * PITCH + 2
HOLE_Y = 2.5 + NOMINAL / 2 + max(GAPS)
WALL_Y = HOLE_Y + NOMINAL / 2 + max(GAPS) + 5.2
DEPTH = WALL_Y + 4

K = trace.PX_PER_MM
DISK_MM = 2.0  # inside the smallest hole, with room for blur and the plate's parallax
RING_MM = (4.0, 5.0)  # the plate round a hole: clear of the biggest hole and of the next one
MIN_CONTRAST = 15.0  # CIELAB: an open hole is at least this much nearer the paper than the plate round it
ROUND_CONTRAST = 8.0  # and still this much all the way round, where the coupon's edge has paper on one side
MAX_CANDIDATES = 40
ROW_MM = 1.0  # a hole's centre may sit this far off the row's line or its pitch
MIN_OPEN = 4  # open holes it takes to place the coupon
SCALE = (0.97, 1.03)  # the pitch measured over the expected: a coupon printed at 100% on a mat printed at 100%
PLATE_DE = 10.0  # CIELAB: the coupon looks this close to the plate between its holes
PLATE_SHARE = 0.3  # or this share of the plate's own distance from the paper, if more
RING_ON_PLATE = 0.7  # the share of the ring round a hole the plate's colour covers, beside a handle or not
BAND_MM = (2.0, 6.0)  # round the coupon's outline, where the paper should show
MIN_FIT = 0.35  # the outline's fit, inside less outside, of a placement worth reading: 0.40 to 0.94 on renders
MIN_MARGIN = 0.15  # how much better it must fit than any other placement: the next fit 0.20 or more worse
# A peg's handle hides its whole hole: next to no contrast, and the plate's colour over all its
# middle. A neighbour's handle, seen from off to one side, can hide part of a hole, which still
# shows paper; one in a neighbour's shade has less contrast, but not the plate's colour. On 192
# rendered photos a peg's hole showed at most 3% paper, and a neighbour's at least 20%.
SHOW_INSET_MM = 0.8  # a hole's middle: in from its edge by the blur and the plate's parallax
COVERED = 0.3  # under this share of an open hole's contrast
SHOWING = (0.1, 0.15)  # under the first share of its middle showing paper it is covered; under the second, unsure
# A peg's handle points off the front edge, so the plate's colour runs on well past the edge from
# its hole. One handle lying along the row hides the next hole too, with paper in front of both;
# at the row's end that is two holes covered, which would read as a slide and a press. The line
# starts past what such a handle reaches with parallax. On 174 rendered photos every handle within
# 25° of straight filled all of it, one turned 45° or more at most 61%, and one along the row none.
REACH_MM = (11.0, 19.0)  # along the handle from the hole's centre: 5 to 13 mm past the front edge
REACH_TURN = 25  # degrees either way of straight off the front edge
ON_HANDLE = 0.8  # the share of that line in the plate's colour


def hole_x(i: int) -> float:
    return 1 + PITCH * (i + 0.5)


def _kernel(r0_mm: float, r1_mm: float) -> np.ndarray:
    r = round(r1_mm * K)
    k = np.zeros((2 * r + 1, 2 * r + 1), np.float32)
    cv2.circle(k, (r, r), r, 1.0, -1)
    if r0_mm:
        cv2.circle(k, (r, r), round(r0_mm * K), 0.0, -1)
    return k / k.sum()


def contrast(away) -> np.ndarray:
    """How much nearer the paper a hole-sized disk is than the ring of plate round it, at every
    pixel: `away` is each pixel's CIELAB distance from the paper. High at an open hole's centre."""
    return cv2.filter2D(away, -1, _kernel(*RING_MM)) - cv2.filter2D(away, -1, _kernel(0, DISK_MM))


def candidates(away, c) -> np.ndarray:
    """Local peaks of `contrast` with plate all the way round them, strongest first:
    [[x_mm, y_mm, contrast], ...]."""
    apart = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (6 * K + 1, 6 * K + 1))
    peak = (c >= cv2.dilate(c, apart)) & (c >= MIN_CONTRAST)
    ys, xs = np.nonzero(peak)
    order = np.argsort(-c[ys, xs])[: MAX_CANDIDATES * 4]
    ys, xs = ys[order], xs[order]
    disk = cv2.filter2D(away, -1, _kernel(0, DISK_MM))[ys, xs]
    soft = cv2.GaussianBlur(away, (0, 0), K / 2)
    turns = np.linspace(0, 2 * math.pi, 24, endpoint=False)
    r = sum(RING_MM) / 2 * K
    ring = cv2.remap(soft, (xs[:, None] + r * np.cos(turns)).astype(np.float32), (ys[:, None] + r * np.sin(turns)).astype(np.float32), cv2.INTER_LINEAR)
    keep = np.percentile(ring, 10, axis=1) - disk >= ROUND_CONTRAST
    ys, xs = ys[keep][:MAX_CANDIDATES], xs[keep][:MAX_CANDIDATES]
    return np.column_stack([xs / K, ys / K, c[ys, xs]])


def row(cands) -> tuple[np.ndarray, np.ndarray, dict[int, int]]:
    """The longest run of candidates a pitch apart in a line: the origin and the pitch vector
    (page mm) by least squares, and each inlier's step along the row from the origin, as
    {index into cands: step}. Errors when fewer than MIN_OPEN line up."""
    best, best_key = None, (0, 0.0)
    pts = cands[:, :2]
    for i in range(len(cands)):
        for j in range(i + 1, len(cands)):
            v = pts[j] - pts[i]
            dist = float(np.hypot(*v))
            steps = round(dist / PITCH)
            if not 1 <= steps <= len(GAPS) - 1 or abs(dist - steps * PITCH) > ROW_MM:
                continue
            u = v / dist
            rel = pts - pts[i]
            along, off = rel @ u, rel @ np.array([-u[1], u[0]])
            n = np.round(along / PITCH)
            hit = (np.abs(off) < ROW_MM) & (np.abs(along - n * PITCH) < ROW_MM)
            taken = {}
            for m in np.nonzero(hit)[0]:  # strongest first, so a step keeps its strongest candidate
                taken.setdefault(int(n[m]), int(m))
            if max(taken) - min(taken) > len(GAPS) - 1:
                continue
            key = (len(taken), float(cands[list(taken.values()), 2].sum()))
            if key > best_key:
                best, best_key = {m: k for k, m in taken.items()}, key
    if best is None or len(best) < MIN_OPEN:
        raise UserError(
            "Clay couldn't find the fit coupon's row of holes. Lay the coupon flat inside the markers, holes up, with "
            "each peg's handle pointing off the front edge, and retake the photo from straight above. A white or light "
            "grey coupon doesn't stand out from the paper: pick your readings instead."
        )
    idx = list(best)
    steps = np.array([best[m] for m in idx], float)
    A = np.column_stack([np.ones_like(steps), steps])
    (o, w), *_ = np.linalg.lstsq(A, pts[idx], rcond=None)
    return o, w, best


def layouts(o, w, steps) -> list[tuple[np.ndarray, np.ndarray, np.ndarray, dict]]:
    """Every way the eight holes fit the found ones: both ways round, at every offset. Each is
    (coupon origin, x axis, y axis) in page mm, and which hole each found step is."""
    lo, hi = min(steps.values()), max(steps.values())
    pitch = float(np.hypot(*w))
    out = []
    for way in (1, -1):
        ex = way * w / pitch
        ey = np.array([ex[1], -ex[0]])  # toward the wall: to the left of the row's way, y being down
        for first in range(len(GAPS) - (hi - lo)):
            # hole `first` is the found step at the row's start, whichever way round that is
            start = lo if way == 1 else hi
            at = o + start * w
            origin = at - hole_x(first) * pitch / PITCH * ex - HOLE_Y * ey
            holes = {s: first + way * (s - start) for s in steps.values()}
            out.append((origin, ex * pitch / PITCH, ey * pitch / PITCH, holes))
    return out


def _poly(origin, ex, ey, pts) -> np.ndarray:
    return np.array([origin + x * ex + y * ey for x, y in pts]) * K


def fit_score(nonpaper, origin, ex, ey) -> float:
    """How well a placement's outline fits: the share of not-paper inside it, less the share
    in a band round it."""
    rows, cols = nonpaper.shape

    def mask(grow):
        m = np.zeros((rows, cols), np.uint8)
        corners = [(-grow, -grow), (LENGTH + grow, -grow), (LENGTH + grow, DEPTH + grow), (-grow, DEPTH + grow)]
        cv2.fillConvexPoly(m, np.round(_poly(origin, ex, ey, corners) * 16).astype(np.int32), 1, cv2.LINE_8, 4)
        return m.astype(bool)

    inside = mask(-0.5)
    for i in range(len(GAPS)):
        c = (origin + hole_x(i) * ex + HOLE_Y * ey) * K
        cv2.circle(inside.view(np.uint8), tuple(np.round(c * 16).astype(int)), round((NOMINAL / 2 + 1) * K * 16), 0, -1, cv2.LINE_8, 4)
    band = mask(BAND_MM[1]) & ~mask(BAND_MM[0])
    if not inside.any() or not band.any():
        return -1.0
    return float(nonpaper[inside].mean() - nonpaper[band].mean())


def _disk_pixels(lab, centre, r_mm, inner_mm=0.0) -> np.ndarray:
    """The colours of the disk of radius `r_mm` round `centre` (page mm), less the disk of
    `inner_mm`; none off the page."""
    x, y = np.round(np.asarray(centre) * K).astype(int)
    r = round(r_mm * K)
    rows, cols = lab.shape[:2]
    if not (r <= x < cols - r and r <= y < rows - r):
        return np.empty((0, 3), np.float32)
    yy, xx = np.mgrid[-r : r + 1, -r : r + 1]
    d2 = xx**2 + yy**2
    return lab[y - r : y + r + 1, x - r : x + r + 1][(d2 <= r * r) & (d2 >= (inner_mm * K) ** 2)]


def _mean_lab(lab, centre, r_mm) -> np.ndarray:
    pixels = _disk_pixels(lab, centre, r_mm)
    return pixels.mean(axis=0) if len(pixels) else np.full(3, np.nan)


@dataclass
class Page:
    lab: np.ndarray  # CIELAB with the paper as white, at K px/mm
    away: np.ndarray  # each pixel's CIELAB distance from the paper; 0 where nothing can be read
    contrast: np.ndarray
    paper: str
    fit: trace.Fit
    traceable: np.ndarray  # off the mat's printing and inside the photo (trace.blocked)


@dataclass
class Placement:
    origin: np.ndarray  # the coupon frame's origin on the page, mm
    ex: np.ndarray  # one coupon mm along the row, in page mm
    ey: np.ndarray  # and one toward the wall
    plate: np.ndarray  # the coupon's colour, CIELAB
    match: float  # how near the plate's colour a pixel of the coupon is
    typical: float  # an open hole's contrast

    def hole(self, i: int) -> np.ndarray:
        return self.origin + hole_x(i) * self.ex + HOLE_Y * self.ey


def look(image, paper: str = "auto") -> Page:
    """The mat-checked photo as a top-down page in CIELAB, and the holes' contrast on it."""
    photo, paper, fit = trace.checked_mat(image, paper)
    rect, seen = trace.rectify(photo, fit.H, paper)
    why, _ = trace.blocked(paper, seen)
    traceable = why == 0
    n = trace.LINEAR[rect[..., ::-1]]
    n /= np.maximum(trace.paper_colour(n, traceable), 1e-4)
    lab = np.dstack(trace.lab(n)).astype(np.float32)
    del n
    away = np.where(traceable, np.hypot(100 - lab[..., 0], np.hypot(lab[..., 1], lab[..., 2])), 0).astype(np.float32)
    return Page(lab, away, contrast(away), paper, fit, traceable)


def place(page: Page) -> Placement:
    """Where the coupon lies: its row of open holes, then which way round and which hole is which,
    from its outline and the plate's colour wherever a hole wasn't seen open. When only something
    in another colour over those holes keeps the outline from fitting, it says so."""
    cands = candidates(page.away, page.contrast)
    o, w, found = row(cands)
    scale = float(np.hypot(*w)) / PITCH
    if not SCALE[0] <= scale <= SCALE[1]:
        raise UserError(
            f"The coupon's holes are {scale * PITCH:.1f} mm apart instead of {PITCH:.1f}. Print the coupon and the mat "
            "at 100%, with scaling off, and retake the photo."
        )
    # Halfway between holes is plate, or the handle of a peg beside it: the coupon's own colour.
    steps = sorted(set(found.values()))
    plate = np.nanmedian([_mean_lab(page.lab, o + (s + half) * w, 1.5) for s in steps for half in (-0.5, 0.5)], axis=0)
    match = max(PLATE_DE, PLATE_SHARE * float(np.hypot(100 - plate[0], np.hypot(*plate[1:]))))
    nonpaper = page.away > trace.PAPER_DE

    def rings(origin, ex, ey, holes):  # round each hole it didn't see open: covered, partly hidden or off the coupon
        centres = [origin + hole_x(i) * ex + HOLE_Y * ey for i in range(len(GAPS)) if i not in holes.values()]
        return [_disk_pixels(page.lab, c, RING_MM[1], RING_MM[0]) for c in centres]

    def share(ring, near):
        return len(ring) > 0 and near(ring).mean() >= RING_ON_PLATE

    def on_plate(ring):
        return np.linalg.norm(ring - plate, axis=1) <= match

    def on_something(ring):
        return np.hypot(100 - ring[:, 0], np.hypot(ring[:, 1], ring[:, 2])) > trace.PAPER_DE

    scored = []
    for origin, ex, ey, holes in layouts(o, w, found):
        if all(share(ring, on_plate) for ring in rings(origin, ex, ey, holes)):
            scored.append((fit_score(nonpaper, origin, ex, ey), (origin, ex, ey)))
    if not scored and any(
        all(share(ring, on_something) for ring in rings(origin, ex, ey, holes))
        and fit_score(nonpaper, origin, ex, ey) >= MIN_FIT
        for origin, ex, ey, holes in layouts(o, w, found)
    ):
        raise UserError(
            "Something that isn't the coupon's colour lies over its holes, such as a peg printed in another filament. "
            "Clay finds a peg by its handle in the coupon's own colour: print the pegs in the coupon's filament, clear "
            "anything else off the coupon and retake the photo."
        )
    scored.sort(key=lambda s: -s[0])
    if not scored or scored[0][0] < MIN_FIT or len(scored) > 1 and scored[0][0] - scored[1][0] < MIN_MARGIN:
        raise UserError(
            "Clay couldn't tell which way round the coupon lies. Lay it flat inside the markers, clear of other things, "
            "with each peg's handle pointing off the front edge, and retake the photo from straight above."
        )
    return Placement(*scored[0][1], plate, match, float(np.median(cands[list(found), 2])))


def handle(page: Page, at: Placement, i: int) -> float:
    """The most of a line from hole `i` off the front edge (REACH_MM along it, turned up to
    REACH_TURN either way) that has the plate's colour: near 1 under a handle pointing off the
    front edge, near 0 over paper. The mat's printing doesn't count, so dark ink by the front
    edge can't pass for a black or grey coupon's handle."""
    rows, cols = page.lab.shape[:2]
    d = np.linspace(*REACH_MM, 33)
    best = 0.0
    for turn in np.radians(np.arange(-REACH_TURN, REACH_TURN + 1, 5)):
        pts = (at.hole(i) + np.outer(d * math.sin(turn), at.ex) - np.outer(d * math.cos(turn), at.ey)) * K
        x, y = np.round(pts).astype(int).T
        inside = (0 <= x) & (x < cols) & (0 <= y) & (y < rows)
        x, y = x[inside], y[inside]
        lab = page.lab[y, x][page.traceable[y, x]]
        best = max(best, float((np.linalg.norm(lab - at.plate, axis=1) <= at.match).sum()) / len(d))
    return best


def holes(page: Page, at: Placement) -> list[dict]:
    """Each hole's contrast at its middle, as a share of an open hole's, the share of its middle
    that isn't the plate's colour (what shows through it), and how much of a line off the front
    edge from it has the plate's colour (`handle`)."""
    rows, cols = page.contrast.shape
    r = round(ROW_MM * K)
    out = []
    for i in range(len(GAPS)):
        x, y = np.round(at.hole(i) * K).astype(int)
        patch = page.contrast[max(0, y - r) : min(rows, y + r + 1), max(0, x - r) : min(cols, x + r + 1)]
        share = max(0.0, float(patch.max()) / at.typical) if patch.size else 0.0
        middle = _disk_pixels(page.lab, at.hole(i), NOMINAL / 2 + GAPS[i] - SHOW_INSET_MM)
        showing = float((np.linalg.norm(middle - at.plate, axis=1) > at.match).mean()) if len(middle) else 0.0
        reach = handle(page, at, i)
        out.append({"label": LABELS[i], "contrast": round(share, 2), "showing": round(showing, 2), "handle": round(reach, 2)})
    return out


def read(image, paper: str = "auto") -> dict:
    page = look(image, paper)
    at = place(page)
    seen = holes(page, at)
    covered = [i for i, h in enumerate(seen) if h["contrast"] < COVERED and h["showing"] < SHOWING[0]]
    unsure = [h["label"] for i, h in enumerate(seen) if i not in covered and h["showing"] < SHOWING[1]]
    if unsure:
        raise UserError(
            f"Clay can't tell whether a peg is in the {_names(unsure)} {'hole' if len(unsure) == 1 else 'holes'}. "
            "Turn each peg's handle to point straight off the front edge, keep shadows off the coupon, and retake the photo."
        )
    if not covered:
        raise UserError("Clay found no peg in the coupon. Leave the peg in the tightest hole it slides into and retake the photo.")
    if len(covered) > 2:
        raise UserError(
            f"Clay found {len(covered)} holes covered ({_names([LABELS[i] for i in covered])}). Leave one peg in the "
            "tightest hole it slides into, and at most one more in the tightest it presses into, each handle pointing "
            "straight off the front edge, and retake the photo."
        )
    lying = [LABELS[i] for i in covered if seen[i]["handle"] < ON_HANDLE]
    if lying:
        raise UserError(
            f"Clay can't see a handle pointing off the front edge from the {_names(lying)} "
            f"{'hole' if len(lying) == 1 else 'holes'}: a handle lying along the row covers the next hole too. Turn each "
            "peg's handle to point straight off the front edge and retake the photo."
        )
    return {
        "slip": GAPS[covered[-1]],
        "press": GAPS[covered[0]] if len(covered) == 2 else None,
        "holes": [{**h, "covered": i in covered} for i, h in enumerate(seen)],
        "paper": page.paper,
        "marker_rms_mm": round(page.fit.rms_mm, 3),
    }


def _names(labels) -> str:
    return labels[0] if len(labels) == 1 else ", ".join(labels[:-1]) + " and " + labels[-1]
