"""Trace each object's outline, in millimetres, from one photo of tools lying on the Clay mat.

docs/TRACING.md is the contract. The markers give a homography to a true-scale, top-down image at
10 px/mm. Objects are whatever differs from the paper once the paper's own lighting is divided
out, less the soft shadows beside them. Each edge then goes where the colour changes fastest, in
linear light, which is where a blurred edge really is.
"""

import json
import math
from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np
import shapely
from PIL import Image, ImageDraw
from scipy import ndimage
from shapely import affinity
from shapely.geometry import Polygon
from shapely.geometry.polygon import orient

from clay_py import mat
from clay_py.fonts import font
from clay_py.events import UserError, progress

PX_PER_MM = 10
RANSAC_MM = 1.0
MARKER_FIT_MM = 0.5  # a marker with a corner this far off the fit is dropped, while three others remain
RMS_WARN_MM = 1.0
EDGE_INSET_MM = 4.0  # the paper's edge wanders with the printer's offset; stay this far inside it
PRINT_MARGIN_MM = 1.5  # around printed marks, for blur and fit error
PAPER_DE = 8.0  # CIELAB distance from the paper (taken as white) below which a pixel is paper
# Lit paper seeds the watershed only this close to white, chroma counting double: divided by
# its own colour the paper is neutral, while a steel blade catching the lamp came within 3 L* of
# it on rendered photos, but a little blue or warm. A seed there would give the blade away.
PAPER_SEED_DE = 4.0
SHADED_DE = 12.0  # the paper a grey object's edge is seen from may be this far from white
SOLID_L = 45.0  # darker than this is an object, never a shadow
SOLID_CHROMA = 15.0  # more colourful than this is an object, never a shadow
SEED_INSET_PX = 1  # object seeds keep this far inside dark or colourful regions
EDGE_MIN = 1.2  # L* per pixel: steeper than the noise
SHARP_RATIO = (1.15, 1.5)  # bounds on gradient at 1 px over gradient at 3 px that counts as an edge
PAPER_MIN_MM2 = 50.0  # paper-coloured patches smaller than this may be a glint on a tool
SEED_GRADIENT = 2.0  # L* per pixel: a grey object's edge against the paper is at least this steep
SEED_EDGE_MM = 2.0  # and at least this long
SETTLED = 0.5  # and done: from 3 to 8 px past it the colour changes by less than this share of its step
REFINE_PX = 4  # how far the coarse mask may be off an edge
MIN_CONTRAST = 0.05  # linear-light distance between an object and its surroundings worth refining
STEEP = 0.05  # change per pixel, as a share of the object's contrast, on an edge's slope
FLAT = 1.0  # L* per pixel: an outline running where the colour changes less than this is a guess
FAINT_WARN_MM = 5.0
BITE_MM = 20.0  # a bite into an outline narrower than twice this, walled by guesses, is filled
# Share of a bite's walls that must be guesses. On rendered photos, false bites measured 0.48 and
# up; real concavities over 1 mm deep, 0.37 at most. Filling a real one only loosens a pocket.
BITE_FLAT = 0.4
BITE_WARN_MM = 1.0
INCOMPLETE_FLAT = 0.4  # an outline that is more guess than this may be missing part of its object
INCOMPLETE_BITE_MM = 5.0  # and so may one that needed a bite this deep filled
# A hole whose walls are more guess than this is the object's own face, not the paper. On
# rendered photos real holes, lit or in their tool's shadow, measured 0.1 at most; a light grey
# block's face trimmed as shadow 1.0 (and more than half of it looked like lit paper).
HOLE_FLAT = 0.5
HOLE_MAX_L = 102.5  # brighter than the paper is a highlight on the object, not paper
THIN_HOLE_MM = 3.0  # a hole thinner than this and 20 times as long is a highlight stripe
THIN_HOLE_RATIO = 20.0
SIMPLIFY_MM = 0.15
SHADOW_WARN_MM = 10.0
PARALLAX_THICKNESS_MM = 10.0  # the default thickness of a traced outline
PARALLAX_WARN_MM = 1.0
# The 35 mm equivalent focal length when the photo can't tell: the 2x zoom the mat asks for.
# Guessing long only leaves pockets loose; guessing 26 mm for a 2x photo would halve the height
# and take out twice the parallax.
PHONE_F35 = 52.0
FOCAL_TILT_DEG = 3.0  # the homography gives the focal length only of a photo tilted this much
PREVIEW_PX_PER_MM = 5
COLORS = ["#e11d48", "#2563eb", "#16a34a", "#ea580c", "#9333ea", "#0891b2", "#ca8a04", "#db2777", "#4f46e5", "#65a30d"]

_SRGB = np.arange(256) / 255.0
LINEAR = np.where(_SRGB <= 0.04045, _SRGB / 12.92, ((_SRGB + 0.055) / 1.055) ** 2.4).astype(np.float32)
LUMA = np.array([0.2126, 0.7152, 0.0722], np.float32)  # linear RGB
# linear RGB -> XYZ, scaled so the paper, (1, 1, 1) once its colour is divided out, is the white point
_XYZ = np.array([[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]], np.float32)
TO_XYZ = (_XYZ / _XYZ.sum(axis=1, keepdims=True)).T


@dataclass
class Fit:
    H: np.ndarray  # photo px -> page mm
    rms_mm: float
    used: list[int]
    rejected: list[int]


@dataclass
class Traced:
    poly: Polygon  # page mm, y down
    touches: list[str]
    shadow_mm: float = 0.0
    faint_mm: float = 0.0
    faint_share: float = 0.0  # of the outline's length
    bite_mm: float = 0.0  # deepest guessed bite filled in
    bite_len_mm: float = 0.0


# --- markers ----------------------------------------------------------------


def read_photo(path) -> tuple[np.ndarray, float | None]:
    """The photo (BGR, EXIF rotation applied) and its 35 mm equivalent focal length, if recorded."""
    from clay_py.upload_validation import validate_image
    validate_image(path)
    img = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if img is None:
        raise UserError(f"Can't read {Path(path).name} as an image.")
    try:
        with Image.open(path) as im:
            f35 = float(im.getexif().get_ifd(0x8769).get(0xA405) or 0) or None
    except (OSError, ValueError, TypeError, KeyError):  # no EXIF, or EXIF Pillow can't parse
        f35 = None
    return img, f35


def detect(photo) -> dict[int, np.ndarray]:
    """Marker id -> its four corners in photo px, in the detector's order."""
    params = cv2.aruco.DetectorParameters()
    params.cornerRefinementMethod = cv2.aruco.CORNER_REFINE_SUBPIX
    gray = cv2.cvtColor(photo, cv2.COLOR_BGR2GRAY)
    corners, ids, _ = cv2.aruco.ArucoDetector(mat.dictionary(), params).detectMarkers(gray)
    found = {}
    for c, i in zip(corners, [] if ids is None else ids.ravel()):
        c = c.reshape(4, 2).astype(np.float64)
        # A second detection of an id is a pattern in some tool's texture; the real marker is bigger.
        if int(i) not in found or cv2.contourArea(c.astype(np.float32)) > cv2.contourArea(found[int(i)].astype(np.float32)):
            found[int(i)] = c
    return found


def _names(ids, paper) -> str:
    names = [mat.CORNERS[mat.PAPERS[paper]["ids"].index(i)] for i in ids]
    return names[0] if len(names) == 1 else ", ".join(names[:-1]) + " and " + names[-1]


def identify(found, paper: str) -> str:
    """Which mat is in the photo. Fewer than 3 of its markers is an error that says what to do."""
    counts = {p: sum(i in found for i in spec["ids"]) for p, spec in mat.PAPERS.items()}
    seen = max(counts, key=counts.get)
    if paper == "auto":
        paper = seen
    elif counts[paper] < 3 <= counts[seen]:
        raise UserError(f"The markers in this photo are from the {seen} mat, not {paper}.")
    n = counts[paper]
    if n == 0:
        raise UserError(
            "No Clay mat markers found. Photograph the whole mat from straight above, with all four "
            "black corner squares in the frame and nothing covering them."
        )
    if n < 3:
        missing = [i for i in mat.PAPERS[paper]["ids"] if i not in found]
        raise UserError(
            f"Found only {n} of the 4 Clay mat markers: the {_names(missing, paper)} "
            f"{'one is' if len(missing) == 1 else 'ones are'} missing. Retake the photo from straight above "
            "with the whole page in the frame, and keep hands, tools, shadows and glare off the black corner squares."
        )
    return paper


def fit_homography(found, paper) -> Fit:
    """Photo px -> page mm from every detected marker corner, with RANSAC. A marker whose
    corners still fit badly (partly covered, or on a bent corner of the page) is dropped as
    long as three others remain, and the rest are fitted again by least squares."""
    page = mat.markers(paper)
    used = [i for i in mat.PAPERS[paper]["ids"] if i in found]

    def residuals(H):
        return {i: np.linalg.norm(cv2.perspectiveTransform(found[i][None], H)[0] - page[i], axis=1) for i in used}

    H, _ = cv2.findHomography(np.concatenate([found[i] for i in used]), np.concatenate([page[i] for i in used]), cv2.RANSAC, RANSAC_MM)
    if H is None:
        raise UserError("The markers don't fit a flat page. Lay the mat flat and retake the photo from straight above.")
    rejected = []
    err = residuals(H)
    while len(used) > 3 and max(err[i].max() for i in used) > MARKER_FIT_MM:
        rejected.append(max(used, key=lambda i: err[i].max()))
        used.remove(rejected[-1])
        H, _ = cv2.findHomography(np.concatenate([found[i] for i in used]), np.concatenate([page[i] for i in used]), 0)
        err = residuals(H)
    return Fit(H, float(np.sqrt(np.mean(np.concatenate([err[i] for i in used]) ** 2))), used, rejected)


def camera(H_photo_from_page, size, f35=None) -> dict:
    """Where the phone was, from the homography: its height above the mat, its tilt, and the
    point on the page right below it (page mm). The focal length comes from EXIF, else from the
    homography when the photo is tilted enough to tell, else PHONE_F35."""
    w, h = size
    diag = math.hypot(w, h)
    G = np.array([[1, 0, -(w - 1) / 2], [0, 1, -(h - 1) / 2], [0, 0, 1]]) @ H_photo_from_page
    if f35:
        return _pose(G, f35 / 43.27 * diag)
    # K = diag(f, f, 1): the page's axes must come out perpendicular and of equal length.
    h1, h2 = G[:, 0], G[:, 1]
    a = np.array([h1[0] * h2[0] + h1[1] * h2[1], h1[0] ** 2 + h1[1] ** 2 - h2[0] ** 2 - h2[1] ** 2])
    b = np.array([h1[2] * h2[2], h1[2] ** 2 - h2[2] ** 2])
    u = -(a @ b) / (a @ a) if a @ a > 0 else 0
    f = 1 / math.sqrt(u) if u > 0 else None
    if f is not None and 0.3 * diag < f < 5 * diag and (pose := _pose(G, f))["tilt_deg"] >= FOCAL_TILT_DEG:
        return pose
    return _pose(G, PHONE_F35 / 43.27 * diag)


def _pose(G, f) -> dict:
    """The camera from G (the homography about the photo's centre) and a focal length in px."""
    A = np.diag([1 / f, 1 / f, 1]) @ G
    scale = 2 / (np.linalg.norm(A[:, 0]) + np.linalg.norm(A[:, 1]))
    if A[2, 2] < 0:  # the page is in front of the camera
        scale = -scale
    r1, r2, t = A[:, 0] * scale, A[:, 1] * scale, A[:, 2] * scale
    u, _, vt = np.linalg.svd(np.column_stack([r1, r2, np.cross(r1, r2)]))
    R = u @ vt
    centre = -R.T @ t
    return {
        "height_mm": float(abs(centre[2])),
        "tilt_deg": float(math.degrees(math.acos(min(1.0, abs(R[2, 2]))))),
        "nadir": centre[:2],
        "f_px": f,
    }


# --- the rectified page ------------------------------------------------------


def _shape(paper) -> tuple[int, int]:
    w, h = mat.page_size(paper)
    return round(h * PX_PER_MM), round(w * PX_PER_MM)


def rectify(photo, H, paper) -> tuple[np.ndarray, np.ndarray]:
    """The page at 10 px/mm (pixel (u, v) is page (u/10, v/10) mm), and where the photo covers it."""
    rows, cols = _shape(paper)
    M = np.diag([PX_PER_MM, PX_PER_MM, 1.0]) @ H
    rect = cv2.warpPerspective(photo, M, (cols, rows), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    seen = cv2.warpPerspective(np.full(photo.shape[:2], 255, np.uint8), M, (cols, rows), flags=cv2.INTER_NEAREST)
    return rect, cv2.erode(seen, np.ones((5, 5), np.uint8)) > 0


def blocked(paper, seen) -> tuple[np.ndarray, list[str]]:
    """Where no object can be traced, labelled by why: 0 is traceable, else 1 + the index in the list."""
    rows, cols = seen.shape
    inset = round(EDGE_INSET_MM * PX_PER_MM)
    why = np.ones((rows, cols), np.uint8)
    why[inset:-inset, inset:-inset] = 0
    names = ["the edge of the page"]

    def box(name, x0, y0, x1, y1, margin=PRINT_MARGIN_MM):
        names.append(name)
        v0, v1 = max(0, math.floor((y0 - margin) * PX_PER_MM)), min(rows, math.ceil((y1 + margin) * PX_PER_MM) + 1)
        u0, u1 = max(0, math.floor((x0 - margin) * PX_PER_MM)), min(cols, math.ceil((x1 + margin) * PX_PER_MM) + 1)
        why[v0:v1, u0:u1] = len(names)

    for i, corners in mat.markers(paper).items():
        box(f"the {_names([i], paper)} marker", *corners.min(axis=0), *corners.max(axis=0))
    for name, b in mat.printed_boxes(paper).items():
        box(f"the printed {name}", *b)
    names.append("the edge of the photo")
    why[~seen] = len(names)
    return why, names


def paper_colour(lin, ok) -> np.ndarray:
    """The paper's colour under this photo's light at every pixel: a smooth fit, at 1 px/mm, to
    the bright paper around the objects. Dividing by it removes gradients, casts and vignetting."""
    k = PX_PER_MM
    rows, cols = ok.shape
    r, c = rows // k, cols // k
    small = cv2.resize(lin[: r * k, : c * k], (c, r), interpolation=cv2.INTER_AREA)
    good = cv2.resize(ok[: r * k, : c * k].astype(np.float32), (c, r), interpolation=cv2.INTER_AREA) > 0.99
    y = np.where(good, small @ LUMA, 0).astype(np.float32)
    # Paper is bright and has the page's own tint. Without both tests the middle of a tool wider
    # than the window below would count as the brightest paper around it.
    tint = small / np.maximum(small.sum(axis=2, keepdims=True), 1e-6)
    lit = good & (y >= 0.6 * np.percentile(y[good], 90))
    paperish = lit & (np.abs(tint - np.median(tint[lit], axis=0)).max(axis=2) < 0.04)
    top = cv2.dilate(np.where(paperish, y, 0), np.ones((25, 25), np.uint8))  # the brightest paper within 12 mm
    seed = (paperish & (y > 0.9 * top)).astype(np.float32)
    model = np.zeros_like(small)
    weight = np.zeros(seed.shape, np.float32)
    for sigma in (6, 20, 60):  # mm; wider only where the narrower fit has too little paper to go on
        w = cv2.GaussianBlur(seed, (0, 0), sigma)
        m = cv2.GaussianBlur(small * seed[..., None], (0, 0), sigma) / np.maximum(w, 1e-6)[..., None]
        take = (weight < 0.05) & (w >= 0.05)
        model[take] = m[take]
        weight = np.maximum(weight, np.where(take, w, 0))
    if (weight < 0.05).any():
        model[weight < 0.05] = np.median(small[seed > 0], axis=0) if seed.any() else 1.0
    return cv2.resize(model, (cols, rows), interpolation=cv2.INTER_LINEAR)


def lab(n) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """CIE L*, a* and b* of linear RGB with the paper as white."""
    xyz = n @ TO_XYZ
    f = np.where(xyz > 0.008856, np.cbrt(np.maximum(xyz, 0)), 7.787 * xyz + 16 / 116)
    return 116 * f[..., 1] - 16, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])


def _disk(r):
    return cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * r + 1, 2 * r + 1))


def _gradient(channels, sigma) -> np.ndarray:
    """Gradient magnitude per pixel at scale `sigma` px, over all the channels (a list of
    single-channel images, one at a time to keep memory down on a whole page)."""
    squared = np.zeros(channels[0].shape, np.float32)
    for channel in channels:
        blur = cv2.GaussianBlur(channel, (0, 0), sigma)
        squared += (cv2.Sobel(blur, cv2.CV_32F, 1, 0) / 8) ** 2 + (cv2.Sobel(blur, cv2.CV_32F, 0, 1) / 8) ** 2
    return np.sqrt(squared)


def sharpness(fine, broad, squares) -> float:
    """Fine over broad gradient along the printed markers' edges: what a sharp edge looks like
    in this photo. The blurriest marker counts, since blur grows toward the far side of a tilt."""
    ratios = []
    for (x0, y0), (x1, y1) in squares:
        v0, v1 = max(0, round(y0 * PX_PER_MM) - 10), round(y1 * PX_PER_MM) + 10
        u0, u1 = max(0, round(x0 * PX_PER_MM) - 10), round(x1 * PX_PER_MM) + 10
        f, b = fine[v0:v1, u0:u1], broad[v0:v1, u0:u1]
        ridge = f > 0.6 * f.max()
        ratios.append(float(np.median(f[ridge] / np.maximum(b[ridge], 1e-6))))
    return min(ratios)


def grey_seeds(L, sharp, paper, grey) -> np.ndarray:
    """Grey pixels just behind a sharp edge seen from lit paper. Only an object has such an
    edge: a shadow fades into the paper, so however grey the object, it gets seeds and its
    shadow doesn't. An edge is a line: a few sharp-looking pixels on their own are noise. And
    an object's edge is a step, done within a few pixels, where a crisp shadow's is a ramp still
    darkening past them: seeds there would give the object its shadow."""
    _, labels, stats, _ = cv2.connectedComponentsWithStats(sharp.view(np.uint8), connectivity=8)
    long = stats[:, cv2.CC_STAT_AREA] >= SEED_EDGE_MM * PX_PER_MM
    long[0] = False
    touching = long[labels] & (cv2.dilate(paper.view(np.uint8), np.ones((3, 3), np.uint8)) > 0)
    ys, xs = np.nonzero(touching)
    blur = cv2.GaussianBlur(L, (0, 0), 1.0)
    gx, gy = cv2.Sobel(blur, cv2.CV_32F, 1, 0)[ys, xs], cv2.Sobel(blur, cv2.CV_32F, 0, 1)[ys, xs]
    norm = np.maximum(np.hypot(gx, gy), 1e-6)
    rows, cols = L.shape

    def at(depth):  # px from the edge, away from the paper (down the gradient)
        return (np.clip(np.round(ys - depth * gy / norm).astype(int), 0, rows - 1),
                np.clip(np.round(xs - depth * gx / norm).astype(int), 0, cols - 1))

    step, beyond = blur[at(-3)] - blur[at(3)], blur[at(3)] - blur[at(8)]
    settled = beyond < SETTLED * step
    seeds = np.zeros(L.shape, bool)
    for depth in (4, 6, 8):
        ty, tx = at(depth)
        seeds[ty[settled], tx[settled]] = True
    return seeds & grey


def _big(mask) -> np.ndarray:
    """The patches of a paper-coloured mask too big to be a glint on a tool."""
    _, labels, stats, _ = cv2.connectedComponentsWithStats(mask.view(np.uint8), connectivity=4)
    big = stats[:, cv2.CC_STAT_AREA] >= PAPER_MIN_MM2 * PX_PER_MM**2
    big[0] = False
    return big[labels]


def segment(rect, traceable, squares) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Object pixels, the shadow pixels trimmed off them, where the colour is too flat for an
    edge (an outline running there is a guess), and what the paper looks like: 1 where it's lit
    paper, 2 where something is brighter than the paper (a highlight), else 0. `squares` are
    the found markers' (min, max) corners in page mm."""
    n = LINEAR[rect[..., ::-1]]  # linear light, then divided by the paper's own colour
    n /= np.maximum(paper_colour(n, traceable), 1e-4)
    L, a, b = lab(n)
    chroma = np.hypot(a, b)
    paper_like = traceable & (np.hypot(100 - L, chroma) < PAPER_DE)
    white = np.hypot(100 - L, 2 * chroma) < PAPER_SEED_DE
    shaded = traceable & (np.hypot(100 - L, chroma) < SHADED_DE)
    paperish = np.where(L > HOLE_MAX_L, 2, paper_like).astype(np.uint8)
    solid = traceable & ((L < SOLID_L) | (chroma > SOLID_CHROMA))
    del chroma

    # Sharp means the gradient mostly vanishes when the image is blurred a little more, as it
    # does along the markers' printed edges. A shadow's soft edge hardly changes. That holds
    # whatever the contrast, so it finds a grey tool's edge as well as a black one's.
    fine, broad = (_gradient([L], sigma) for sigma in (1.0, 3.0))
    ratio = min(max(1 + 0.5 * (sharpness(fine, broad, squares) - 1), SHARP_RATIO[0]), SHARP_RATIO[1])
    sharp = (fine > EDGE_MIN) & (fine > ratio * broad)

    # Seeds: lit paper (paper-coloured and too big to be a glint on a tool), and objects (dark,
    # colourful, or grey behind a sharp edge). A watershed then gives every other pixel, shadows
    # included, to the seed that reaches it over the lowest ridge. The height is how much
    # steeper the colour changes at 1 px than at 3 px: a ridge along an object's edge, however
    # faint, a yellow handle's against its grey shadow included, and flat across paper, shadows
    # and the insides of objects alike.
    paper = _big(paper_like)
    # A raised steel shaft sits in a soft halo of its own shade: its edge is seen from paper a
    # little darker than lit paper, which still puts the object on the edge's darker side.
    seeds = grey_seeds(L, sharp & (fine > SEED_GRADIENT), _big(shaded), traceable & ~paper_like & ~solid & ~sharp)
    markers = np.zeros(L.shape, np.int32)
    markers[(paper & white) | ~traceable] = 1
    # A round tool's flank darkens as it turns away, and can meet its own shadow with hardly an
    # edge between: a seed on that edge would flood the shadow. Seeds keep inside it.
    markers[(cv2.erode(solid.view(np.uint8), _disk(SEED_INSET_PX)) > 0) | seeds] = 2
    colour = [L, a * 0.5, b * 0.5]  # chroma is noisier in a JPEG, so it counts for less
    edge = _gradient(colour, 1.0)
    steeper = np.maximum(edge - _gradient(colour, 3.0), 0)
    del colour, L, a, b, fine, broad
    height = np.clip(cv2.GaussianBlur(steeper, (0, 0), 1.5) * 1000, 0, 65535).astype(np.uint16)
    markers = ndimage.watershed_ift(height, markers)

    coarse = cv2.morphologyEx((traceable & (markers != 1)).view(np.uint8), cv2.MORPH_OPEN, np.ones((3, 3), np.uint8))
    return refine(coarse.astype(bool), n, traceable), (markers == 1) & ~paper_like & traceable, edge < FLAT, paperish


def refine(obj, n, traceable) -> np.ndarray:
    """Move every edge of the coarse mask onto the steepest point of the change from the object's
    colour to its surroundings' (paper or shadow), in linear light, where the second derivative
    across the edge crosses zero. Unlike a midpoint between the two colours, that point doesn't
    move when a shadow beside the edge fades out."""
    o = obj.view(np.uint8)
    grown = cv2.dilate(o, _disk(REFINE_PX)) > 0
    core = cv2.erode(o, _disk(REFINE_PX)) > 0
    ring = (cv2.dilate(o, _disk(3 * REFINE_PX)) > 0) & ~grown & traceable
    band = grown & ~core & traceable
    win = (6 * REFINE_PX + 1,) * 2

    def near(mask):
        """Each channel's mean over `mask` near every pixel, and how many pixels that took."""
        weight = cv2.boxFilter(mask.astype(np.float32), -1, win, normalize=False)
        means = [cv2.boxFilter(n[..., c] * mask, -1, win, normalize=False) / np.maximum(weight, 1e-6) for c in range(3)]
        return means, weight

    inside, w_in = near(core)
    outside, w_out = near(ring)
    dd = sum((i - o) ** 2 for i, o in zip(inside, outside))
    # 1 on the object, 0 around it: the colour projected onto the line between the two
    t = sum((n[..., c] - outside[c]) * (inside[c] - outside[c]) for c in range(3)) / np.maximum(dd, 1e-9)
    del inside, outside
    ts = cv2.GaussianBlur(np.clip(t, -0.5, 1.5), (0, 0), 1.5)  # blurring an edge doesn't move its steepest point
    tx, ty = cv2.Sobel(ts, cv2.CV_32F, 1, 0) / 8, cv2.Sobel(ts, cv2.CV_32F, 0, 1) / 8
    txx, tyy, txy = (cv2.Sobel(ts, cv2.CV_32F, dx, dy) / 4 for dx, dy in ((2, 0), (0, 2), (1, 1)))
    across = tx * tx * txx + 2 * tx * ty * txy + ty * ty * tyy  # second derivative along the gradient
    steep = tx * tx + ty * ty > STEEP**2
    ok = band & (w_in > 0) & (w_out > 0) & (dd > MIN_CONTRAST**2)
    out = obj.copy()
    out[ok] = np.where(steep[ok], across[ok] < 0, t[ok] > 0.5)
    # Slivers and pinholes under half a millimetre go, and so do the small notches where a
    # colour change inside an object (a handle meeting its blade) reaches the outline.
    out = cv2.morphologyEx(out.view(np.uint8), cv2.MORPH_OPEN, _disk(2))
    return cv2.morphologyEx(out, cv2.MORPH_CLOSE, _disk(2)) > 0


# --- outlines -----------------------------------------------------------------


def _ring(contour, x0, y0) -> np.ndarray:
    return (contour.reshape(-1, 2) + [x0, y0]) / PX_PER_MM


def _closing(mask, r) -> np.ndarray:
    """Closing by a disk of radius r px, from two exact distance transforms (a 400 px disk
    kernel would take seconds). The mask is padded, so the page's edge doesn't hold it open."""
    padded = np.pad(mask, r + 2)
    far = cv2.distanceTransform((~padded).view(np.uint8), cv2.DIST_L2, cv2.DIST_MASK_PRECISE)
    grown = far <= r
    back = cv2.distanceTransform(grown.view(np.uint8), cv2.DIST_L2, cv2.DIST_MASK_PRECISE)
    return (back > r)[r + 2 : -(r + 2), r + 2 : -(r + 2)]


def fill_bites(me, flat) -> tuple[np.ndarray, float, float]:
    """Fill the bites out of an object's outline whose walls run over flat colour, where the
    outline is a guess (steel beside a shadow as dark as itself): a real notch, such as a
    wrench's jaw, has sharp edges all round. A pocket cut from a guess should err large, so
    the tool still goes in. Holes are left to `real_hole`. Returns the mask, the deepest bite
    filled and its length (px)."""
    solid = ndimage.binary_fill_holes(me)
    bites = _closing(solid, round(BITE_MM * PX_PER_MM)) & ~solid
    if not bites.any():
        return me, 0.0, 0.0
    n, lab = cv2.connectedComponents(bites.view(np.uint8), connectivity=8)
    rim = me & (cv2.erode(me.view(np.uint8), np.ones((3, 3), np.uint8)) == 0)
    beside = ndimage.maximum_filter(lab, size=3)[rim]  # the bite each rim pixel walls, if any
    walls = np.bincount(beside, minlength=n)
    guessed = np.bincount(beside, weights=flat[rim], minlength=n)
    take = (walls > 0) & (guessed >= BITE_FLAT * walls)
    take[0] = False
    if not take.any():
        return me, 0.0, 0.0
    filled = take[lab]
    depth = cv2.distanceTransform((~me).view(np.uint8), cv2.DIST_L2, cv2.DIST_MASK_PRECISE)[filled].max()
    length = float(guessed[take].sum())
    return me | filled, float(depth), length


def real_hole(hole, paperish, walls_flat) -> bool:
    """Whether a hole in an outline shows the paper (a wrench's ring, a pair of pliers' handle
    loop), lit or in the tool's own shadow, and isn't part of the tool: a light grey tool's own
    face trimmed as shadow is walled by guesses, where a real hole has sharp edges, and a
    highlight is brighter than the paper, or a thin stripe along a glossy tool's rounded edge.
    `paperish` is segment's map over the hole's window, `walls_flat` the share of the hole's
    walls that run over flat colour."""
    (_, _), (a, b), _ = cv2.minAreaRect(np.column_stack(np.nonzero(hole)).astype(np.float32))
    thin, long = min(a, b) / PX_PER_MM, max(a, b) / PX_PER_MM
    if thin < THIN_HOLE_MM and long > THIN_HOLE_RATIO * max(thin, 0.1):
        return False
    return (paperish[hole] == 2).mean() <= 0.5 and walls_flat < HOLE_FLAT


def outlines(mask, why, names, shadow, flat, paperish, min_area) -> list[Traced]:
    """One polygon per object (page mm), holes and all, dropping anything under `min_area` mm²."""
    count, labels, stats, _ = cv2.connectedComponentsWithStats(mask.view(np.uint8), connectivity=8)
    min_px = min_area * PX_PER_MM**2
    far = round(3 * SHADOW_WARN_MM * PX_PER_MM)
    traced = []
    for i in range(1, count):
        if stats[i, cv2.CC_STAT_AREA] < min_px:
            continue
        x, y, w, h = stats[i, :4]
        x0, y0 = max(0, x - far), max(0, y - far)
        x1, y1 = min(mask.shape[1], x + w + far), min(mask.shape[0], y + h + far)
        me = labels[y0:y1, x0:x1] == i
        flat_w = flat[y0:y1, x0:x1] & (cv2.dilate((why[y0:y1, x0:x1] > 0).view(np.uint8), np.ones((5, 5), np.uint8)) == 0)
        # Holes first: one that doesn't show the paper is part of the object.
        hole_n, hole_lab = cv2.connectedComponents((ndimage.binary_fill_holes(me) & ~me).view(np.uint8), connectivity=4)
        for k in range(1, hole_n):
            hole = hole_lab == k
            if hole.sum() < min_px:
                continue
            walls = me & (cv2.dilate(hole.view(np.uint8), np.ones((3, 3), np.uint8)) > 0)
            if not real_hole(hole, paperish[y0:y1, x0:x1], float(flat_w[walls].mean()) if walls.any() else 0.0):
                me |= hole
        me, bite_px, bite_len_px = fill_bites(me, flat_w)
        contours, tree = cv2.findContours(me.view(np.uint8), cv2.RETR_CCOMP, cv2.CHAIN_APPROX_NONE)
        outer = max((c for c, t in zip(contours, tree[0]) if t[3] < 0), key=cv2.contourArea)
        holes = [_ring(c, x0, y0) for c, t in zip(contours, tree[0]) if t[3] >= 0 and cv2.contourArea(c) >= min_px]
        # The contour runs through the edge pixels' centres, half a pixel inside the edge. Growing
        # it by that half pixel also rejoins the pieces a one-pixel neck splits a contour into.
        poly = shapely.make_valid(Polygon(_ring(outer, x0, y0), [h for h in holes if len(h) >= 3]))
        poly = poly.buffer(0.5 / PX_PER_MM, join_style="mitre")
        if poly.geom_type != "Polygon":
            poly = max(poly.geoms, key=lambda g: g.area)
        poly = Polygon(poly.exterior, [r for r in poly.interiors if Polygon(r).area >= min_area])

        edge = (cv2.dilate(me.view(np.uint8), np.ones((5, 5), np.uint8)) > 0) & ~me
        touched = np.unique(why[y0:y1, x0:x1][edge])
        touches = [names[k - 1] for k in touched if k > 0]

        # Shadow trimmed right beside this object: how far out it reaches.
        beside = shadow[y0:y1, x0:x1] & ~me
        reach = 0.0
        if beside.any():
            _, parts = cv2.connectedComponents(beside.view(np.uint8), connectivity=8)
            attached = np.unique(parts[edge & beside])
            attached = attached[attached > 0]
            if len(attached):
                dist = cv2.distanceTransform((~me).view(np.uint8), cv2.DIST_L2, 5)
                reached = dist[np.isin(parts, attached)]
                reach = float(np.percentile(reached, 99)) / PX_PER_MM if len(reached) else 0.0
        # Where the outline runs over flat colour it's a guess, unless it was cut there by a mask.
        rim = me & (cv2.erode(me.view(np.uint8), np.ones((3, 3), np.uint8)) == 0)
        faint = float((rim & flat_w).sum())
        share = faint / max(float(rim.sum()), 1.0)
        traced.append(Traced(poly, touches, reach, faint / PX_PER_MM, share, bite_px / PX_PER_MM, bite_len_px / PX_PER_MM))
    return traced


def reading_order(traced) -> list[Traced]:
    """Top to bottom, then left to right. An object joins a row when it overlaps the row's first
    object vertically by at least half the shorter one's height, so a long tool lying beside a
    short one shares its row."""

    def level(a, b):
        (_, a0, _, a1), (_, b0, _, b1) = a.poly.bounds, b.poly.bounds
        return min(a1, b1) - max(a0, b0) >= 0.5 * min(a1 - a0, b1 - b0)

    rows = []
    for t in sorted(traced, key=lambda t: t.poly.bounds[1]):
        row = next((r for r in rows if level(r[0], t)), None)
        if row is None:
            rows.append([t])
        else:
            row.append(t)
    return [t for row in rows for t in sorted(row, key=lambda t: t.poly.bounds[0])]


def scene_object(ident, poly, paper, touches) -> dict:
    """An outline in the scene frame: page centre at the origin, +Y toward the top of the page."""
    w, h = mat.page_size(paper)
    scene = orient(affinity.affine_transform(poly, [1, 0, 0, -1, -w / 2, h / 2]), 1.0)
    scene = orient(scene.simplify(SIMPLIFY_MM, preserve_topology=True), 1.0)
    cx, cy = scene.centroid.x, scene.centroid.y

    def rel(ring):
        return [[round(x - cx, 2), round(y - cy, 2)] for x, y in ring.coords[:-1]]

    minx, miny, maxx, maxy = scene.bounds
    return {
        "id": ident,
        "points": rel(scene.exterior),
        "holes": [rel(r) for r in scene.interiors],
        "centroid": [round(cx, 2), round(cy, 2)],
        "bbox_mm": [round(maxx - minx, 2), round(maxy - miny, 2)],
        "area_mm2": round(scene.area, 1),
        "touches_edge": bool(touches),
    }


# --- warnings and pictures ------------------------------------------------------


def parallax_warning(cam, objects, traced) -> str | None:
    """How much a tool 10 mm thick traces too big, for the worst objects. Their real thickness
    comes later (Clay.Tracing.parallax_mm has it per tool, from the camera in outlines.json)."""
    if cam["height_mm"] <= 2 * PARALLAX_THICKNESS_MM:
        return None
    z = PARALLAX_THICKNESS_MM
    worst = []
    for obj, t in zip(objects, traced):
        rho = np.linalg.norm(np.asarray(t.poly.exterior.coords) - cam["nadir"], axis=1).max()
        grow = rho * z / (cam["height_mm"] - z)
        if grow > PARALLAX_WARN_MM:
            worst.append((grow, obj["id"]))
    if not worst:
        return None
    worst.sort(reverse=True)
    listed = ", ".join(f"{g:.1f} mm on {i}" for g, i in worst[:4])
    return (
        f"Parallax: the phone was about {cam['height_mm'] / 10:.0f} cm above the mat and tilted "
        f"{cam['tilt_deg']:.0f}°, so a thick tool traces too big on its side away from the phone, "
        f"more the thicker it is: at {z:g} mm thick, up to {listed}. For snug pockets, retake from "
        "straight above with 2x zoom from about 50 cm."
    )


def camera_json(cam, paper) -> dict:
    """The camera estimate in the scene frame, for outlines.json: parallax at any thickness
    can be worked out (and taken back out) from it once the thickness is known."""
    w, h = mat.page_size(paper)
    nx, ny = cam["nadir"]
    return {
        "height_mm": round(cam["height_mm"], 1),
        "tilt_deg": round(cam["tilt_deg"], 1),
        "nadir": [round(float(nx) - w / 2, 2), round(h / 2 - float(ny), 2)],
    }


# --- parallax -----------------------------------------------------------------------------

# Where a tool's outline is seen from, by its `sides`: how far up its near sides (facing the
# point under the lens) and its far sides are, as shares of its thickness. A sharp box would
# be (0, 1), but real cases have rounded edges and parts standing out partway up (a tape's lock
# button): on rendered photos a third and two thirds took every one of them back without cutting
# into it. A round tool is widest halfway up. An uneven one, a thick round handle on a thin blade,
# has its handle's near side halfway up and its blade's far side low: moving only the near sides
# in, by half the thickness, never cuts into the blade.
SIDES = {"straight": (1 / 3, 2 / 3), "round": (0.5, 0.5), "uneven": (0.5, 0.0)}


def footprint(poly, camera, thickness, sides):
    """A traced outline (scene frame) less the parallax of a tool `thickness` mm tall: what it
    covers on the mat. A point z mm up traces scaled by H / (H - z) about the nadir, so the near
    sides come back by (H - z_near) / H and the far sides by (H - z_far) / H: the intersection of
    the two scaled copies, or their union where the near sides are seen from higher up. `camera`
    is outlines.json's. Without `sides` the outline stays as traced, as a flat tool's should."""
    if sides not in SIDES or not camera:
        return poly
    h, nadir = camera["height_mm"], tuple(camera["nadir"])
    near, far = (max(0.5, (h - share * thickness) / h) for share in SIDES[sides])
    a = affinity.scale(poly, near, near, origin=nadir)
    if near == far:
        return a
    b = affinity.scale(poly, far, far, origin=nadir)
    out = a.intersection(b) if near > far else a.union(b)
    return out if out.geom_type == "Polygon" else max(getattr(out, "geoms", []), key=lambda g: g.area, default=poly)


def _font(px):
    return font(px)


def preview(rect, paper, objects, traced, shadow, fit, path) -> None:
    """The rectified mat with each outline, its id and its size, and the trimmed shadows shaded."""
    s = PREVIEW_PX_PER_MM / PX_PER_MM
    rows, cols = round(rect.shape[0] * s), round(rect.shape[1] * s)
    base = cv2.resize(rect, (cols, rows), interpolation=cv2.INTER_AREA).astype(np.float32) * 0.8 + 51
    shade = cv2.resize(shadow.astype(np.float32), (cols, rows), interpolation=cv2.INTER_AREA)[..., None]
    base = base * (1 - 0.45 * shade) + 0.45 * shade * np.array([247, 85, 168], np.float32)  # BGR purple
    fill = base.copy()
    lines = []
    for k, (obj, t) in enumerate(zip(objects, traced)):
        rgb = tuple(int(COLORS[k % len(COLORS)][j : j + 2], 16) for j in (1, 3, 5))
        rings = [np.asarray(r.coords) for r in (t.poly.exterior, *t.poly.interiors)]
        pts = [np.round(r * PREVIEW_PX_PER_MM * 8).astype(np.int32) for r in rings]
        cv2.fillPoly(fill, pts, rgb[::-1], cv2.LINE_AA, shift=3)
        lines.append((pts, rgb))
    img = cv2.addWeighted(fill, 0.22, base, 0.78, 0).clip(0, 255).astype(np.uint8)
    for pts, rgb in lines:
        cv2.polylines(img, pts, True, (255, 255, 255), 4, cv2.LINE_AA, shift=3)
        cv2.polylines(img, pts, True, rgb[::-1], 2, cv2.LINE_AA, shift=3)

    footer = 64
    pil = Image.new("RGB", (cols, rows + footer), (255, 255, 255))
    pil.paste(Image.fromarray(img[..., ::-1]), (0, 0))
    draw = ImageDraw.Draw(pil)
    font = _font(22)
    taken = []
    for obj, t, (_, rgb) in zip(objects, traced, lines):
        w, h = obj["bbox_mm"]
        label = f"{obj['id']}  {w:.1f} x {h:.1f} mm"
        tw, th = draw.textbbox((0, 0), label, font=font)[2:]
        minx, miny, _, maxy = (v * PREVIEW_PX_PER_MM for v in t.poly.bounds)
        x = min(max(4, minx), cols - tw - 12)
        y = miny - th - 14 if miny - th - 14 > 4 else maxy + 6
        while any(abs(x - a) < tw + 12 and abs(y - b) < th + 10 for a, b in taken):
            y += th + 10
        taken.append((x, y))
        draw.rounded_rectangle([x, y, x + tw + 12, y + th + 8], radius=6, fill=rgb)
        draw.text((x + 6, y + 3), label, font=font, fill=(255, 255, 255))
    small = _font(20)
    summary = f"Clay mat, {paper}: {len(objects)} object{'s' if len(objects) != 1 else ''}, markers fit to {fit.rms_mm:.2f} mm"
    draw.text((12, rows + 8), summary, font=small, fill=(17, 24, 39))
    if shadow.any():
        draw.text((12, rows + 36), "Shaded purple: shadow trimmed off an outline", font=small, fill=(147, 51, 234))
    # 256 colours look the same here and halve the file the phone and the agent have to load.
    pil.quantize(256, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE).save(path, optimize=True)


# --- the command ------------------------------------------------------------------


def checked_mat(image, paper: str = "auto") -> tuple[np.ndarray, str, Fit]:
    """The photo, its paper and the markers' fit, when it shows the Clay mat flat enough to
    measure on. Errors say how to retake it."""
    photo, _ = read_photo(image)
    found = detect(photo)
    paper = identify(found, paper)
    fit = fit_homography(found, paper)
    if fit.rms_mm > RMS_WARN_MM:
        raise UserError(
            f"The markers only fit to {fit.rms_mm:.1f} mm, so the paper wasn't lying flat. Flatten it and retake the photo."
        )
    return photo, paper, fit


def mat_check(image, paper: str = "auto") -> dict:
    """Whether a photo shows the Clay mat well enough to measure on: the paper, how well its
    markers fit a flat page, and the markers it had to do without. Errors say how to retake it."""
    _, paper, fit = checked_mat(image, paper)
    missing = [i for i in mat.PAPERS[paper]["ids"] if i not in fit.used]
    return {"paper": paper, "marker_rms_mm": round(fit.rms_mm, 3), "markers": len(fit.used), "missing": _names(missing, paper) if missing else None}


def trace(image, out_dir, paper: str = "auto", min_area: float = 150.0) -> dict:
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    progress("finding the mat's markers", 0.05)
    photo, f35 = read_photo(image)
    found = detect(photo)
    paper = identify(found, paper)
    fit = fit_homography(found, paper)
    warnings = []
    missing = [i for i in mat.PAPERS[paper]["ids"] if i not in found]
    if missing:
        warnings.append(f"The {_names(missing, paper)} marker wasn't found; traced from the other three.")
    if fit.rejected:
        warnings.append(
            f"The {_names(fit.rejected, paper)} marker didn't line up with the others and was ignored: "
            "something covers part of it, or the page is bent there."
        )
    if fit.rms_mm > RMS_WARN_MM:
        warnings.append(
            f"The markers only fit to {fit.rms_mm:.1f} mm, so the paper wasn't lying flat. Flatten it and retake the photo."
        )

    progress("rectifying the page", 0.25)
    rect, seen = rectify(photo, fit.H, paper)
    why, names = blocked(paper, seen)
    progress("separating objects from the paper", 0.4)
    squares = [(c.min(axis=0), c.max(axis=0)) for i, c in mat.markers(paper).items() if i in fit.used]
    mask, shadow, flat, paperish = segment(rect, why == 0, squares)
    progress("tracing outlines", 0.8)
    traced = reading_order(outlines(mask, why, names, shadow, flat, paperish, min_area))
    objects = [scene_object(f"t{k + 1}", t.poly, paper, t.touches) for k, t in enumerate(traced)]

    for obj, t in zip(objects, traced):
        if t.touches:
            warnings.append(
                f"{obj['id']} touches {' and '.join(t.touches)}, so its outline is cut off there. "
                "Move it inside the markers and retake the photo."
            )
        if t.faint_share >= INCOMPLETE_FLAT or t.bite_mm >= INCOMPLETE_BITE_MM:
            obj["incomplete"] = True
            warnings.append(
                f"{obj['id']}: much of its outline is a guess, so part of it may be missing. A white, light grey or "
                "bare aluminium tool doesn't stand out from the paper: measure it instead of tracing it."
            )
        elif t.bite_mm >= BITE_WARN_MM:
            warnings.append(
                f"{obj['id']}: along {t.bite_len_mm:.0f} mm its edge was lost in a shadow as dark as the tool, so the "
                f"outline there is bridged from the edges either side, by up to {t.bite_mm:.1f} mm, and its pocket "
                "errs loose there. Softer, more even light avoids this."
            )
        elif t.faint_mm >= FAINT_WARN_MM:
            warnings.append(
                f"{obj['id']}: {t.faint_mm:.0f} mm of its outline runs along a shadow about as dark as the object, "
                "so it may be off by a millimetre or two there. Softer, more even light avoids this."
            )
        if t.shadow_mm >= SHADOW_WARN_MM:
            warnings.append(
                f"{obj['id']}: trimmed a shadow reaching {t.shadow_mm:.0f} mm beyond it. Check that side of its "
                "outline in the preview: a steel blade as light as the paper can pass for a shadow and be left "
                "out. Softer light from above avoids this."
            )
    cam = camera(np.linalg.inv(fit.H), photo.shape[1::-1], f35)
    if warning := parallax_warning(cam, objects, traced):
        warnings.append(warning)
    if not objects:
        warnings.append("Nothing traced. Objects need to stand out from the white paper: very light or white ones don't.")

    progress("writing outlines and preview", 0.9)
    outlines_path, preview_path, rectified_path = out / "outlines.json", out / "preview.png", out / "rectified.jpg"
    # The warnings travel with the outlines, so a phone that reloads still shows them.
    camera_est = camera_json(cam, paper)
    traced_json = {
        "paper": paper,
        "px_per_mm": PX_PER_MM,
        "marker_rms_mm": round(fit.rms_mm, 3),
        "camera": camera_est,
        "objects": objects,
        "warnings": warnings,
    }
    outlines_path.write_text(json.dumps(traced_json, indent=1))
    cv2.imwrite(str(rectified_path), rect, [cv2.IMWRITE_JPEG_QUALITY, 90])
    preview(rect, paper, objects, traced, shadow, fit, preview_path)
    return {
        "outlines": str(outlines_path),
        "preview": str(preview_path),
        "rectified": str(rectified_path),
        "paper": paper,
        "count": len(objects),
        "marker_rms_mm": round(fit.rms_mm, 3),
        "camera": camera_est,
        "warnings": warnings,
    }
