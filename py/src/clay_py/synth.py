"""Synthetic phone photos of tools on the Clay mat, with exact ground truth, for testing tracing.

A photo starts from the rendered mat and lays top views of library models on it (rendered with
OpenSCAD and projected straight down) in dark, coloured and steel finishes. Each part casts a
soft shadow offset by its height, the light falls off across the page, the paper has a colour
cast, and a phone sees it all tilted, rotated and slightly blurred, with sensor noise and JPEG.
The outlines tracing must recover are known exactly, in the scene frame of docs/TRACING.md.

    uv run --project py python -m clay_py.synth --out DIR [--count 24]   # accuracy study
"""

import argparse
import functools
import json
import math
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np
import shapely
import shapely.prepared

from PIL import Image
from shapely import affinity
from shapely.geometry import Polygon, box
from shapely.ops import unary_union

from clay_py import mat, mesh_input

LIBRARY = Path(__file__).resolve().parents[3] / "priv" / "library"
PAGE_PX_PER_MM = 12  # the page is drawn a little finer than a phone sees it
SHADE_PX_PER_MM = 4  # light and shadow are smooth, so they're drawn coarser
PAPER = np.array([0.86, 0.85, 0.83])  # linear albedo
INK = np.array([0.035, 0.035, 0.04])
PAINTS = {  # linear albedo
    "black": (0.030, 0.030, 0.034),
    "dark steel": (0.075, 0.080, 0.085),
    "steel": (0.30, 0.31, 0.33),
    "red": (0.42, 0.035, 0.03),
    "orange": (0.70, 0.17, 0.02),
    "yellow": (0.66, 0.44, 0.03),
    "blue": (0.03, 0.10, 0.42),
    "green": (0.04, 0.24, 0.06),
    "wood": (0.42, 0.22, 0.09),
}
HANDLES = ["red", "orange", "yellow", "blue", "green", "wood", "black"]


@dataclass(frozen=True)
class Tool:
    model: str
    params: tuple  # ((name, value), ...) for the library module
    heights: tuple  # (handle, head) in mm above the paper: they set each part's shadow
    split: float | None = None  # tool-frame x where the handle ends and the head begins
    finish: str = "two-tone"  # two-tone, colour, dark or steel
    loop: bool = False  # close the handles into a loop, so the outline has a hole


KIT = {
    "pliers": Tool("pliers", (("length", 160), ("width", 40)), (12, 12), split=-12, loop=True),
    "pencil": Tool("pencil", (), (7, 7), finish="colour"),
    "ruler": Tool("steel_ruler", (("length", 150), ("width", 19), ("thickness", 0.8)), (0.8, 0.8), finish="steel"),
    "chisel": Tool("chisel", (("blade_length", 60), ("handle_length", 90)), (30, 5), split=0),
    "screwdriver": Tool("screwdriver", (("handle_length", 85), ("shaft_length", 70)), (32, 19), split=7.5),
    "knife": Tool("utility_knife", (), (19, 19), finish="colour"),
    "hex keys": Tool("hex_key_set", (("length", 90),), (28, 28), finish="dark"),
    "small screwdriver": Tool(
        "screwdriver", (("handle_length", 60), ("handle_d", 22), ("shaft_length", 40), ("shaft_d", 4), ("tip_width", 4.5)), (22, 13), split=10
    ),
    "small hex keys": Tool("hex_key_set", (("length", 70), ("height", 24), ("thickness", 20)), (20, 20), finish="dark"),
}


@functools.cache
def top_view(model: str, params: tuple) -> Polygon:
    """A library model's silhouette seen from straight above, in its own frame (mm): the exact
    union of its triangles projected onto XY."""
    with tempfile.TemporaryDirectory() as tmp:
        src, stl = Path(tmp) / "m.scad", Path(tmp) / "m.stl"
        args = ", ".join(f"{k} = {v}" for k, v in params)
        src.write_text(f"use <{LIBRARY / model}.scad>\n{model}({args});\n")
        subprocess.run(["openscad", "--backend=manifold", "-o", str(stl), str(src)], check=True, capture_output=True)
        mesh = mesh_input.load(stl, force="mesh")
    t = mesh.triangles[:, :, :2]
    twice = (t[:, 1, 0] - t[:, 0, 0]) * (t[:, 2, 1] - t[:, 0, 1]) - (t[:, 1, 1] - t[:, 0, 1]) * (t[:, 2, 0] - t[:, 0, 0])
    union = unary_union([Polygon(tri) for tri, a in zip(t, twice) if abs(a) > 1e-9])
    # close the hairline gaps between triangles that the union leaves as zero-area holes
    return union.buffer(0.01, join_style="mitre").buffer(-0.01, join_style="mitre")


def outline(tool: Tool) -> Polygon:
    poly = top_view(tool.model, tool.params)
    if tool.loop:  # pliers-like: a bar across the handle ends and the throat filled make a hole
        x0 = poly.bounds[0]
        poly = unary_union([poly, box(x0, -10, x0 + 6, 10), box(-35, -8, -6, 8)])
    return poly


def parts(tool: Tool, rng) -> list[tuple[Polygon, tuple, float]]:
    """(polygon in the tool's frame, linear albedo, height) for each differently finished part."""
    poly = outline(tool)
    if tool.finish == "colour":
        return [(poly, PAINTS[rng.choice(["red", "orange", "yellow", "blue", "green"])], tool.heights[0])]
    if tool.finish == "dark":
        return [(poly, PAINTS[rng.choice(["black", "dark steel"])], tool.heights[0])]
    if tool.finish == "steel":
        return [(poly, PAINTS["steel"], tool.heights[0])]
    minx, miny, maxx, maxy = poly.bounds
    handle = poly.intersection(box(minx - 1, miny - 1, tool.split, maxy + 1))
    head = poly.intersection(box(tool.split, miny - 1, maxx + 1, maxy + 1))
    return [
        (handle, PAINTS[rng.choice(HANDLES)], tool.heights[0]),
        (head, PAINTS[rng.choice(["dark steel", "steel"])], tool.heights[1]),
    ]


# --- laying tools on the page -----------------------------------------------------


def _pose(poly, angle, x, y):
    """Tool frame (seen from above, y up) to page mm (y down): flip, turn, then move."""
    return affinity.translate(affinity.rotate(affinity.scale(poly, 1, -1, origin=(0, 0)), angle, origin=(0, 0)), x, y)


def place(names, paper, rng, touch=None, want=None, gap=6.0):
    """Page poses (angle, x, y) for up to `want` of the tools, in order, apart from each other
    inside the markers; a tool that doesn't fit is skipped. With `touch` (a marker id) the first
    tool is pushed against that marker until it overlaps it."""
    x0, y0, x1, y1 = mat.working_area(paper)
    placed = []
    for k, name in enumerate(names):
        if len(placed) == (want or len(names)):
            break
        shape = outline(KIT[name])
        if k == 0 and touch is not None:
            square = Polygon(mat.markers(paper)[touch])
            cx, cy = np.asarray(square.centroid.coords[0])
            ix, iy = (x0 if cx < (x0 + x1) / 2 else x1), (y0 if cy < (y0 + y1) / 2 else y1)
            away = np.array([ix - cx, iy - cy]) / math.hypot(ix - cx, iy - cy)
            angle = math.degrees(math.atan2(away[1], away[0])) + rng.uniform(-20, 20)
            at = np.array([ix, iy]) + away * 150
            while not _pose(shape, angle, *at).intersects(square):
                at -= away * 0.2
            at -= away * 1.0  # a millimetre over the marker's edge
            placed.append((name, angle, *at))
            continue
        # Packed the way people lay tools out: mostly lengthwise, side by side, from one edge.
        others = [shapely.prepared.prep(_pose(outline(KIT[n]), a, px, py).buffer(gap)) for n, a, px, py in placed]
        for _ in range(40):
            angle = rng.normal(90, 6) if rng.random() < 0.85 else rng.uniform(0, 180)
            p = _pose(shape, angle, 0, 0)
            bx0, by0, bx1, by1 = p.bounds
            if bx1 - bx0 > x1 - x0 - 6 or by1 - by0 > y1 - y0 - 6:
                continue
            xs = np.arange(x0 + 3 - bx0, x1 - 3 - bx1, 1.0)[:: rng.choice([1, -1])]
            ys = rng.uniform(y0 + 3 - by0, y1 - 3 - by1, 3)
            spot = next(((x, y) for x in xs for y in ys if not any(o.intersects(affinity.translate(p, x, y)) for o in others)), None)
            if spot:
                placed.append((name, angle, *spot))
                break
    return placed


# --- drawing the page -----------------------------------------------------------


def _fill(img, poly, value, scale):
    """Draw a polygon given in page mm, where pixel j spans [j, j + 1) / scale mm."""
    for p in getattr(poly, "geoms", [poly]):
        if p.is_empty or p.geom_type != "Polygon":
            continue
        rings = [np.round((np.asarray(r.coords)[:, :2] * scale - 0.5) * 16).astype(np.int32) for r in (p.exterior, *p.interiors)]
        cv2.fillPoly(img, rings[:1], value, cv2.LINE_8, shift=4)
        for hole in rings[1:]:
            cv2.fillPoly(img, [hole], 0, cv2.LINE_8, shift=4)


def _coverage(poly, scale, k=4):
    """How much of each page pixel (at `scale` px/mm) a polygon in page mm covers, as a patch
    and its top-left pixel. Drawn k times finer and half a fine pixel smaller, because
    cv2.fillPoly also fills every pixel an edge passes through."""
    minx, miny, maxx, maxy = poly.bounds
    c0, r0 = math.floor(minx * scale) - 1, math.floor(miny * scale) - 1
    c1, r1 = math.ceil(maxx * scale) + 1, math.ceil(maxy * scale) + 1
    fine = np.zeros(((r1 - r0) * k, (c1 - c0) * k), np.uint8)
    inset = poly.buffer(-0.5 / (scale * k), join_style="mitre")
    _fill(fine, affinity.translate(inset, -c0 / scale, -r0 / scale), 255, scale * k)
    return cv2.resize(fine, (c1 - c0, r1 - r0), interpolation=cv2.INTER_AREA).astype(np.float32) / 255, (r0, c0)


def page(paper, laid, rng, shadow="soft", cover=()):
    """The page in linear light at PAGE_PX_PER_MM: albedo times light, with shadows on the
    paper. `shadow` is soft, big or none."""
    w_mm, h_mm = mat.page_size(paper)
    s = PAGE_PX_PER_MM
    rows, cols = round(h_mm * s), round(w_mm * s)
    printed = np.asarray(mat.render(paper)[0])
    ink = cv2.resize(printed, (cols, rows), interpolation=cv2.INTER_NEAREST_EXACT) < 128
    tint = PAPER * rng.uniform(0.97, 1.03, 3)
    albedo = np.empty((rows, cols, 3), np.float32)
    albedo[:] = tint
    albedo[ink] = INK
    for marker_id in cover:  # a sticky note over the marker
        (mx0, my0), (mx1, my1) = mat.markers(paper)[marker_id].min(axis=0) - 5, mat.markers(paper)[marker_id].max(axis=0) + 5
        albedo[round(my0 * s) : round(my1 * s), round(mx0 * s) : round(mx1 * s)] = tint * 0.97

    # Light and shadow, drawn coarse: one light for the whole photo, soft edges on every shadow.
    k = SHADE_PX_PER_MM
    shade = np.ones((round(h_mm * k), round(w_mm * k)), np.float32)
    if shadow != "none":
        big = shadow == "big"
        zenith = math.radians(rng.uniform(45, 52) if big else rng.uniform(10, 32))
        azimuth = rng.uniform(0, 2 * math.pi)
        strength = rng.uniform(0.45, 0.55) if big else rng.uniform(0.15, 0.4)
        on_tool = np.zeros_like(shade)
        for poly, _, height in laid:
            offset = height * math.tan(zenith) * np.array([math.cos(azimuth), math.sin(azimuth)])
            cast = np.zeros_like(shade)
            _fill(cast, affinity.translate(poly, *offset), 1.0, k)
            sigma = (0.4 + height * (0.03 if big else rng.uniform(0.05, 0.12))) * k
            shade *= 1 - strength * cv2.GaussianBlur(cast, (0, 0), sigma)
            _fill(on_tool, poly, 1.0, k)
        shade *= 1 - 0.15 * cv2.GaussianBlur(on_tool, (0, 0), 0.8 * k)  # contact shadow
    lit = albedo * cv2.resize(shade, (cols, rows), interpolation=cv2.INTER_LINEAR)[..., None]
    for poly, paint, _ in laid:  # tools on top, their edges anti-aliased
        cov, (r0, c0) = _coverage(poly, s)
        patch = lit[r0 : r0 + cov.shape[0], c0 : c0 + cov.shape[1]]
        cov = cov[: patch.shape[0], : patch.shape[1], None]
        patch *= 1 - cov
        patch += cov * np.asarray(paint, np.float32)

    yy, xx = np.mgrid[0 : shade.shape[0], 0 : shade.shape[1]] / k
    d = rng.uniform(0, 2 * math.pi)
    ramp = ((xx - w_mm / 2) * math.cos(d) + (yy - h_mm / 2) * math.sin(d)) / math.hypot(w_mm, h_mm)
    light = (1 + rng.uniform(0.25, 0.45) * ramp) * (1 - 0.15 * (((xx - w_mm / 2) / w_mm) ** 2 + ((yy - h_mm / 2) / h_mm) ** 2))
    light = cv2.resize(light.astype(np.float32), (cols, rows), interpolation=cv2.INTER_LINEAR)
    cast = np.array([1.0, rng.uniform(0.94, 1.0), rng.uniform(0.84, 0.97)]) if rng.random() < 0.6 else np.array([rng.uniform(0.9, 0.97), rng.uniform(0.95, 1.0), 1.0])
    return lit * light[..., None] * cast.astype(np.float32)


# --- the phone --------------------------------------------------------------------


def phone(paper, rng, size, tilt, fill, f35):
    """A camera looking at the page: the homography from page mm to photo px, and where it was."""
    w, h = size
    w_mm, h_mm = mat.page_size(paper)
    f = f35 / 43.27 * math.hypot(w, h)
    K = np.array([[f, 0, (w - 1) / 2], [0, f, (h - 1) / 2], [0, 0, 1]])
    t, a, spin = math.radians(tilt), rng.uniform(0, 2 * math.pi), rng.uniform(0, 2 * math.pi)
    corners = np.array([[0, 0], [w_mm, 0], [w_mm, h_mm], [0, h_mm]], float)

    def homography(dist, aim):
        eye = np.array([*aim, 0.0]) + dist * np.array([math.sin(t) * math.cos(a), math.sin(t) * math.sin(a), -math.cos(t)])
        fwd = (np.array([*aim, 0.0]) - eye) / dist
        hint = np.array([math.cos(spin), math.sin(spin), 0.0])
        right = hint - hint @ fwd * fwd
        right /= np.linalg.norm(right)
        R = np.array([right, np.cross(fwd, right), fwd])
        tvec = -R @ eye
        return K @ np.column_stack([R[:, 0], R[:, 1], tvec]), eye

    aim, dist = np.array([w_mm / 2, h_mm / 2]), 400.0
    for _ in range(6):  # fill the frame as asked: projection size goes as 1 / distance
        H, _ = homography(dist, aim)
        p = cv2.perspectiveTransform(corners[None], H)[0]
        now = max(np.ptp(p[:, 0]) / w, np.ptp(p[:, 1]) / h)
        dist *= now / fill
    for _ in range(50):  # then slide it off centre, keeping the whole page in the frame
        shift = rng.uniform(-0.5, 0.5, 2) * (1 - fill) * np.array([w_mm, h_mm])
        H, eye = homography(dist, aim + shift)
        p = cv2.perspectiveTransform(corners[None], H)[0]
        if (p > 0.01 * np.array([w, h])).all() and (p < 0.99 * np.array([w, h])).all():
            break
    else:
        H, eye = homography(dist, aim)
    return H, {"tilt_deg": tilt, "f35": f35, "size": [w, h], "fill": fill, "height_mm": float(-eye[2]), "nadir": eye[:2].tolist(), "H": H.tolist()}


def encode(lin) -> np.ndarray:
    lin = np.clip(lin, 0, 1)
    return np.where(lin <= 0.0031308, 12.92 * lin, 1.055 * np.power(lin, 1 / 2.4) - 0.055)


def photo(out, seed, paper="letter", tools=None, shadow="soft", touch=None, cover=(), tilt=None, fill=None, min_area=150.0):
    """Write a synthetic photo to `out` and return its ground truth. Tools default to pliers
    (with a hole), a thin one, and more up to three to six in all, as many as fit."""
    rng = np.random.default_rng(seed)
    want = len(tools) if tools is not None else int(rng.integers(3, 7))
    if tools is None:  # pliers, a thin tool, then whatever else fits
        thin = str(rng.choice(["pencil", "ruler"]))
        tools = ["pliers", thin] + [str(n) for n in rng.permutation([n for n in KIT if n not in ("pliers", thin)])]
    for _ in range(20):  # the first two tools, and three in all, must make it onto the page
        placed = place(tools, paper, rng, touch=touch, want=want)
        if {n for n, *_ in placed} >= set(tools[:2]) and len(placed) >= min(3, want):
            break
    laid, truth = [], []
    w_mm, h_mm = mat.page_size(paper)
    for name, angle, x, y in placed:
        tool = KIT[name]
        for poly, paint, height in parts(tool, rng):
            laid.append((_pose(poly, angle, x, y), paint, height))
        whole = _pose(outline(tool), angle, x, y)
        scene = affinity.affine_transform(whole, [1, 0, 0, -1, -w_mm / 2, h_mm / 2])
        scene = Polygon(scene.exterior, [r for r in scene.interiors if Polygon(r).area >= min_area])
        truth.append({"name": name, "polygon": scene})

    lit = page(paper, laid, rng, shadow=shadow, cover=cover)
    size = (4032, 3024) if rng.random() < 0.5 else (3024, 4032)
    tilt = rng.uniform(0, 20) if tilt is None else tilt
    fill = rng.uniform(0.6, 0.9) if fill is None else fill
    f35 = float(rng.choice([24, 26, 26, 26, 28]))
    H, cam = phone(paper, rng, size, tilt, fill, f35)
    s = PAGE_PX_PER_MM
    warp = H @ np.array([[1 / s, 0, 0.5 / s], [0, 1 / s, 0.5 / s], [0, 0, 1]])
    img = cv2.warpPerspective(lit, warp, size, flags=cv2.INTER_LINEAR)
    cover_frac = cv2.warpPerspective(np.ones(lit.shape[:2], np.float32), warp, size, flags=cv2.INTER_LINEAR)
    table = np.array(rng.choice([(0.22, 0.12, 0.05), (0.06, 0.06, 0.065), (0.35, 0.33, 0.3)]), np.float32)
    grain = cv2.resize(rng.uniform(0.8, 1.2, (size[1] // 64, size[0] // 64)).astype(np.float32), size, interpolation=cv2.INTER_CUBIC)
    img += (1 - cover_frac)[..., None] * table * grain[..., None]
    yy, xx = np.mgrid[0 : size[1], 0 : size[0]].astype(np.float32)
    r2 = ((xx - size[0] / 2) ** 2 + (yy - size[1] / 2) ** 2) / ((size[0] / 2) ** 2 + (size[1] / 2) ** 2)
    img *= (1 - rng.uniform(0.1, 0.3) * r2)[..., None] * rng.uniform(0.92, 1.05)
    img = cv2.GaussianBlur(img, (0, 0), rng.uniform(0.6, 1.2))
    srgb = encode(img) * 255 + rng.normal(0, rng.uniform(1.5, 3.5), img.shape) + rng.normal(0, 1.0, img.shape[:2] + (1,))
    rgb = np.clip(np.round(srgb), 0, 255).astype(np.uint8)
    exif = Image.Exif()
    exif[0x010F] = "Clay synth"
    exif[0x8769] = {0xA405: int(f35)}
    out = Path(out)
    out.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(rgb).save(out, "JPEG", quality=int(rng.integers(78, 93)), exif=exif)
    result = {"paper": paper, "photo": str(out), "objects": truth, "camera": cam, "shadow": shadow, "touch": touch, "cover": list(cover)}
    saved = [{"name": t["name"], "exterior": list(t["polygon"].exterior.coords), "holes": [list(r.coords) for r in t["polygon"].interiors]} for t in truth]
    out.with_suffix(".json").write_text(json.dumps({**result, "objects": saved}))
    return result


# --- checking a trace against the truth --------------------------------------------


def traced_polygon(obj) -> Polygon:
    """A traced object from outlines.json, at its place on the mat."""
    cx, cy = obj["centroid"]
    return affinity.translate(Polygon(obj["points"], obj["holes"]), cx, cy)


def hausdorff(a: Polygon, b: Polygon) -> float:
    """Symmetric Hausdorff distance between two outlines' boundaries, holes included."""
    pa = shapely.points(shapely.get_coordinates(shapely.segmentize(a.boundary, 0.05)))
    pb = shapely.points(shapely.get_coordinates(shapely.segmentize(b.boundary, 0.05)))
    return float(max(shapely.distance(pa, b.boundary).max(), shapely.distance(pb, a.boundary).max()))


def compare(truth, outlines) -> list[dict]:
    """Each true object against the traced object nearest its centroid: the Hausdorff distance
    with centroids aligned, the bbox size error, and how far the centroid is off."""
    traced = [(o, traced_polygon(o)) for o in outlines["objects"]]
    rows = []
    for t in truth["objects"]:
        want = t["polygon"]
        if not traced:
            rows.append({"name": t["name"], "found": False})
            continue
        o, got = min(traced, key=lambda og: og[1].centroid.distance(want.centroid))
        at = np.subtract(got.centroid.coords[0], want.centroid.coords[0])
        aligned = affinity.translate(got, -at[0], -at[1])
        minx, miny, maxx, maxy = want.bounds
        rows.append({
            "name": t["name"],
            "found": bool(np.hypot(*at) < 10),
            "id": o["id"],
            "hausdorff_mm": hausdorff(aligned, want),
            "bbox_err_mm": float(np.abs(np.subtract(o["bbox_mm"], [maxx - minx, maxy - miny])).max()),
            "centroid_err_mm": float(np.hypot(*at)),
            "holes": [len(o["holes"]), len(want.interiors)],
            "touches_edge": o["touches_edge"],
        })
    return rows


def study(out_dir, count=24, first_seed=1000) -> dict:
    """Trace `count` random synthetic photos and summarise the errors and timings."""
    from clay_py.trace import trace

    out = Path(out_dir)
    rows, photos = [], []
    for seed in range(first_seed, first_seed + count):
        paper = "a4" if seed % 4 == 3 else "letter"
        t0 = time.monotonic()
        truth = photo(out / f"{seed}.jpg", seed, paper=paper)
        t1 = time.monotonic()
        done = trace(truth["photo"], out / str(seed), "auto", 150.0)
        t2 = time.monotonic()
        result = compare(truth, json.loads(Path(done["outlines"]).read_text()))
        rows += [{**r, "seed": seed} for r in result]
        photos.append({
            "seed": seed, "paper": done["paper"], "tools": len(truth["objects"]), "traced": done["count"],
            "tilt_deg": round(truth["camera"]["tilt_deg"], 1), "fill": round(truth["camera"]["fill"], 2),
            "marker_rms_mm": done["marker_rms_mm"], "synth_s": round(t1 - t0, 1), "trace_s": round(t2 - t1, 1),
            "worst_hausdorff_mm": round(max(r.get("hausdorff_mm", math.inf) for r in result), 3),
            "warnings": done["warnings"],
        })
        print(json.dumps(photos[-1]), flush=True)
    found = [r for r in rows if r["found"]]
    hd = np.array([r["hausdorff_mm"] for r in found])
    bb = np.array([r["bbox_err_mm"] for r in found])
    ce = np.array([r["centroid_err_mm"] for r in found])
    summary = {
        "photos": len(photos),
        "objects": len(rows),
        "missed": len(rows) - len(found),
        "extra": sum(p["traced"] for p in photos) - len(found),
        "hausdorff_mm": {"mean": round(hd.mean(), 3), "p95": round(np.percentile(hd, 95), 3), "worst": round(hd.max(), 3)},
        "bbox_err_mm": {"mean": round(bb.mean(), 3), "worst": round(bb.max(), 3)},
        "centroid_err_mm": {"mean": round(ce.mean(), 3), "worst": round(ce.max(), 3)},
        "within_0.5mm": f"{int(((hd <= 0.5) & (bb <= 0.5)).sum())}/{len(rows)}",
        "trace_s": {"mean": round(np.mean([p["trace_s"] for p in photos]), 1), "worst": max(p["trace_s"] for p in photos)},
        "worst": sorted(found, key=lambda r: -r["hausdorff_mm"])[:5],
    }
    (out / "study.json").write_text(json.dumps({"summary": summary, "photos": photos, "objects": rows}, indent=1, default=str))
    return summary


if __name__ == "__main__":
    p = argparse.ArgumentParser(description="trace synthetic Clay mat photos and report the errors")
    p.add_argument("--out", required=True)
    p.add_argument("--count", type=int, default=24)
    p.add_argument("--seed", type=int, default=1000)
    a = p.parse_args()
    print(json.dumps(study(a.out, a.count, a.seed), indent=1, default=str))
