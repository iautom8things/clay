"""Laser parts (docs/LASER.md): OpenSCAD's 2D layers to a flat part, what stops it cutting or
engraving well, and SVG sheets for xTool Studio.

A laser part's .scad draws 2D shapes on three layers. `cut` is the material that stays: every
boundary of it is a closed path the laser cuts through. `engrave` is filled regions burned into
the top face, all at one setting: one solid colour in the file, never a shade of grey. `score`
is regions whose closed outline the laser traces at low power. Clay exports each layer from
OpenSCAD as SVG and reads it back here as a shapely region, so every path is closed by
construction, and checks the SVG it writes to prove it.

Coordinates are the part's own frame: millimetres, +Y up, as OpenSCAD's top view shows it. The
3D part is that region extruded from z = 0 to the sheet's thickness.
"""

import json
import math
import re
from pathlib import Path

import numpy as np
import shapely
import shapely.affinity
from manifold3d import CrossSection, FillRule, Manifold
from PIL import Image, ImageColor, ImageDraw
from shapely.geometry import MultiPolygon, Polygon, box
from shapely.ops import nearest_points, unary_union
from shapely.strtree import STRtree

from clay_py.events import UserError, progress
from clay_py.files import replace
from clay_py.fonts import font

LAYERS = ("cut", "score", "engrave")
# One discrete colour per operation, LightBurn's palette 02, 01 and 00, which xTool Studio
# also turns into one layer each.
COLORS = {"cut": "#ff0000", "score": "#0000ff", "engrave": "#000000"}
STROKE_MM = 0.1
DECIMALS = 4
# How the 3D preview shows marks: engraving as a shallow burn, a score as a fine groove.
ENGRAVE_DEPTH = 0.3
SCORE_WIDTH = 0.2
SCORE_DEPTH = 0.15
# How thick the burn film the viewer draws on the floor of a mark is.
FILM = 0.02
# A layer of marks with nothing cut is shown on a plate this much bigger than the marks.
MARK_MARGIN = 5.0
# Narrowest burn that shows: the P3's M lens spot is 0.15 x 0.18 mm.
FINE_ENGRAVE = 0.15
# The P3's standard bed is slats: a piece whose longer side is under this falls between them.
TINY_PIECE_MM = 10.0
CRUMB = 0.25  # thin regions smaller than CRUMB * feature² are corner crumbs, not features
MITRE = 2.0  # mitre limit: corners of 60° or more keep their point through an opening
MAX_LISTED = 6
EMPTY = MultiPolygon()


# Reading OpenSCAD's 2D export


def read_openscad_svg(path) -> MultiPolygon:
    """The region an OpenSCAD 2D SVG export draws. It writes every contour as an absolute
    `M x,y L x,y ... z` subpath with y negated; holes are contours inside others."""
    text = Path(path).read_text()
    rings = []
    for d in re.findall(r'<path[^>]*?\sd="([^"]*)"', text, flags=re.S):
        rings.extend(_subpaths(d))
    return assemble(rings)


def _subpaths(d: str) -> list[list[tuple[float, float]]]:
    out = []
    for chunk in re.split(r"[Mm]", d):
        nums = [float(n) for n in re.findall(r"-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?", chunk)]
        pts = [(nums[i], -nums[i + 1]) for i in range(0, len(nums) - 1, 2)]
        if len(pts) >= 3:
            out.append(pts)
    return out


def assemble(rings) -> MultiPolygon:
    """Closed rings to a region by even-odd nesting: a ring inside an even number of others
    is an outline, inside an odd number a hole in the smallest ring around it."""
    polys = [p for p in (shapely.make_valid(Polygon(r)) for r in rings) if not p.is_empty and p.area > 1e-9]
    polys = [_largest_polygon(p) for p in polys]
    if not polys:
        return EMPTY
    tree = STRtree(polys)
    areas = [p.area for p in polys]
    reps = [p.representative_point() for p in polys]
    parents = []
    for i, p in enumerate(polys):
        around = [
            j for j in tree.query(reps[i]) if j != i and areas[j] > areas[i] and polys[j].contains(reps[i])
        ]
        parents.append(sorted(around, key=lambda j: areas[j]))
    depth = [len(a) for a in parents]
    holes: dict[int, list] = {}
    for i, around in enumerate(parents):
        if depth[i] % 2 == 1:
            holes.setdefault(around[0], []).append(polys[i].exterior.coords)
    shells = [Polygon(polys[i].exterior.coords, holes.get(i, [])) for i in range(len(polys)) if depth[i] % 2 == 0]
    return as_multi(unary_union([shapely.make_valid(s) for s in shells]))


def _largest_polygon(geom) -> Polygon:
    parts = [g for g in getattr(geom, "geoms", [geom]) if isinstance(g, Polygon)]
    return max(parts, key=lambda g: g.area) if parts else Polygon()


def as_multi(geom) -> MultiPolygon:
    if geom is None or geom.is_empty:
        return EMPTY
    if isinstance(geom, MultiPolygon):
        return geom
    if isinstance(geom, Polygon):
        return MultiPolygon([geom])
    return MultiPolygon([g for g in getattr(geom, "geoms", []) if isinstance(g, Polygon) and not g.is_empty])


def to_json(region) -> list[dict]:
    out = []
    for p in as_multi(region).geoms:
        out.append(
            {
                "exterior": _ring_json(p.exterior),
                "holes": [_ring_json(h) for h in p.interiors],
            }
        )
    return out


def _ring_json(ring) -> list[list[float]]:
    coords = list(ring.coords)[:-1]
    return [[round(x, DECIMALS), round(y, DECIMALS)] for x, y in coords]


def from_json(polys) -> MultiPolygon:
    return as_multi(unary_union([Polygon(p["exterior"], p.get("holes") or []) for p in polys or []]))


def load_layers(path) -> dict:
    data = json.loads(Path(path).read_text())
    data["regions"] = {name: from_json(data.get(name)) for name in LAYERS}
    return data


def outlines(region) -> list:
    """Every closed boundary of a region: its outlines and its holes' outlines."""
    rings = []
    for p in as_multi(region).geoms:
        rings.append(p.exterior)
        rings.extend(p.interiors)
    return rings


def length(region) -> float:
    return sum(r.length for r in outlines(region))


# The part: its layers to a flat 3D part and laser.json


def part(spec_path) -> dict:
    spec = json.loads(Path(spec_path).read_text())
    t = float(spec["thickness"])
    if t <= 0:
        raise UserError("the sheet's thickness must be more than 0 mm")
    regions = {}
    for name in LAYERS:
        path = (spec.get("layers") or {}).get(name)
        regions[name] = read_openscad_svg(path) if path else EMPTY
    cut, score, engrave = regions["cut"], regions["score"], regions["engrave"]
    if cut.is_empty and score.is_empty and engrave.is_empty:
        raise UserError(
            "it draws nothing to cut or mark: put the part's outline in clay_cut(), "
            "and marks in clay_engrave() or clay_score()"
        )
    warnings = []
    body = cut
    if cut.is_empty:
        x0, y0, x1, y1 = unary_union([score, engrave]).bounds
        body = as_multi(box(x0 - MARK_MARGIN, y0 - MARK_MARGIN, x1 + MARK_MARGIN, y1 + MARK_MARGIN))
        warnings.append("nothing is cut, only marked: the view shows the marks on a blank")

    solid = extrude(body, t)
    depth = min(ENGRAVE_DEPTH, t / 3)
    burned = engrave.intersection(body)
    groove = _score_groove(score).intersection(body)
    if not burned.is_empty:
        solid = solid - extrude(burned, t).translate((0, 0, t - depth))
    if not groove.is_empty:
        solid = solid - extrude(groove, t).translate((0, 0, t - min(SCORE_DEPTH, depth)))
    # Each file is written beside the last and renamed over it, so a run stopped at its
    # deadline leaves the last one whole, and the render's published hard link keeps its bytes.
    replace(Path(spec["stl"]), lambda tmp: write_stl(tmp, solid))

    # The burn: a film on the floor of each engraving and score groove, which the viewer and
    # looks draw dark, as the laser leaves it.
    marks = spec.get("marks")
    if marks:
        film = Manifold()
        if not burned.is_empty:
            film = film + extrude(burned, FILM).translate((0, 0, t - depth))
        if not groove.is_empty:
            film = film + extrude(groove, FILM).translate((0, 0, t - min(SCORE_DEPTH, depth)))
        if film.is_empty():
            Path(marks).unlink(missing_ok=True)
        else:
            replace(Path(marks), lambda tmp: write_stl(tmp, film))

    everything = unary_union([cut, score, engrave])
    stats = layer_stats(cut, score, engrave)
    data = {
        "version": 1,
        "thickness": t,
        "cut": to_json(cut),
        "score": to_json(score),
        "engrave": to_json(engrave),
        "bbox": _bbox(everything),
        "stats": stats,
    }
    replace(Path(spec["json"]), lambda tmp: tmp.write_text(json.dumps(data)))
    return {"stats": stats, "bbox": data["bbox"], "warnings": warnings}


def write_stl(path, solid: Manifold) -> None:
    """A binary STL, without loading trimesh: a render pays for every import."""
    mesh = solid.to_mesh()
    v = np.asarray(mesh.vert_properties[:, :3], dtype=np.float64)
    tri = v[np.asarray(mesh.tri_verts, dtype=np.int64)]
    normals = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    lengths = np.linalg.norm(normals, axis=1, keepdims=True)
    normals = np.divide(normals, lengths, out=np.zeros_like(normals), where=lengths > 0)
    records = np.zeros(len(tri), dtype=[("n", "<f4", 3), ("v", "<f4", (3, 3)), ("attr", "<u2")])
    records["n"] = normals
    records["v"] = tri
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        f.write(b"clay laser part".ljust(80, b" "))
        f.write(np.uint32(len(tri)).tobytes())
        f.write(records.tobytes())


def _score_groove(score):
    if score.is_empty:
        return EMPTY
    return as_multi(unary_union([r.buffer(SCORE_WIDTH / 2, cap_style="flat") for r in outlines(score)]))


def extrude(region, height) -> Manifold:
    contours = [np.asarray(r.coords[:-1], dtype=np.float64) for r in outlines(region)]
    if not contours:
        return Manifold()
    return Manifold.extrude(CrossSection(contours, FillRule.EvenOdd), height)


def _bbox(region) -> list:
    if region.is_empty:
        return [[0, 0], [0, 0]]
    x0, y0, x1, y1 = region.bounds
    return [[round(x0, 3), round(y0, 3)], [round(x1, 3), round(y1, 3)]]


def layer_stats(cut, score, engrave) -> dict:
    pieces = list(as_multi(cut).geoms)
    return {
        "pieces": len(pieces),
        "holes": sum(len(p.interiors) for p in pieces),
        "paths": len(outlines(cut)) + len(outlines(score)) + len(as_multi(engrave).geoms),
        "cut_length_mm": round(length(cut), 1),
        "score_length_mm": round(length(score), 1),
        "engrave_area_mm2": round(as_multi(engrave).area, 1),
        "area_mm2": round(as_multi(cut).area, 1),
    }


# Cuttability and etchability


def check(spec_path, out_dir) -> dict:
    """What would stop this part cutting or engraving well, as numbered issues and a picture.
    spec: {"part", "name", "layers": laser.json, "material": {...}, "bed": [w, h]}."""
    spec = json.loads(Path(spec_path).read_text())
    data = load_layers(spec["layers"])
    material = spec["material"]
    issues = issues_for(data, material, spec.get("bed") or [915, 458])
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    image = replace(out / f"{spec.get('part') or 'part'}.png", lambda tmp: draw_part(data, material, issues, tmp))
    stats = dict(data.get("stats") or {})
    stats["time_s"] = round(job_seconds(data["regions"], material))
    return {
        "summary": summary(spec.get("name") or spec.get("part") or "part", data, material, issues, stats),
        "issues": issues,
        "image": str(image),
        "stats": stats,
    }


def issues_for(data, material, bed) -> list[dict]:
    regions = data["regions"]
    cut, score, engrave = regions["cut"], regions["score"], regions["engrave"]
    t = float(data.get("thickness") or material.get("thickness") or 3)
    issues = []

    def add(kind, severity, detail, where=None):
        issues.append({"kind": kind, "severity": severity, "detail": detail, "where": _pt(where) if where else None})

    everything = unary_union([cut, score, engrave])
    if everything.is_empty:
        add("empty", "error", "Nothing to cut or mark: the cut, score and engrave layers are all empty.")
        return _numbered(issues)

    if not cut.is_empty and material.get("cut") is False:
        add(
            "cannot_cut",
            "error",
            f"{material.get('title', 'This material')} can't be cut on the xTool P3, only engraved and scored: "
            "take the outline out of clay_cut() and mark a blank instead.",
        )
    x0, y0, x1, y1 = everything.bounds
    w, h = x1 - x0, y1 - y0
    bw, bh = bed
    if not ((w <= bw and h <= bh) or (w <= bh and h <= bw)):
        add(
            "too_big",
            "error",
            f"{_mm(w)} x {_mm(h)} mm doesn't fit the P3's {_mm(bw)} x {_mm(bh)} mm bed either way round: split it into pieces.",
            ((x0 + x1) / 2, (y0 + y1) / 2),
        )

    if not cut.is_empty:
        issues.extend(_thin(cut, float(material.get("min_feature") or max(1.0, t / 2))))
        issues.extend(_gaps(cut, float(material.get("min_gap") or 0.5)))
        issues.extend(_small_holes(cut, float(material.get("min_hole") or max(1.0, t / 2))))
        issues.extend(_pieces(cut))
    if not engrave.is_empty:
        issues.extend(_fine_engrave(engrave))
        if not cut.is_empty:
            outside = engrave.difference(cut.buffer(0.01))
            if outside.area > 1.0:
                add(
                    "engrave_outside",
                    "warning",
                    f"{_area(outside.area)} of engraving lies off the part, over a hole or the waste around it: it burns the scrap, or a neighbour on the sheet.",
                    outside.representative_point(),
                )
    if not score.is_empty and not cut.is_empty:
        loose = unary_union([r for r in outlines(score)]).difference(cut.buffer(0.01))
        if loose.length > 1.0:
            add(
                "score_outside",
                "warning",
                f"{_mm(loose.length)} mm of score line runs off the part: keep scores inside the cut outline.",
                loose.representative_point(),
            )
    return _numbered(issues)


def _thin(cut, feature) -> list[dict]:
    """Walls, fingers and bridges narrower than `feature`: what an opening of that width
    erases. One that holds two otherwise separate areas together is a bridge."""
    r = feature / 2
    opened = as_multi(cut.buffer(-r, join_style="mitre", mitre_limit=MITRE).buffer(r, join_style="mitre", mitre_limit=MITRE))
    thin = as_multi(cut.difference(opened.buffer(1e-6)))
    out = []
    thick = list(opened.geoms)
    tree = STRtree(thick) if thick else None
    for region in sorted(thin.geoms, key=lambda g: -g.area):
        if region.area < CRUMB * feature * feature:
            continue
        width = 2 * shapely.maximum_inscribed_circle(region, tolerance=0.01).length
        touching = 0
        if tree is not None:
            touching = sum(1 for j in tree.query(region.buffer(0.02)) if thick[j].distance(region) < 0.02)
        where = shapely.maximum_inscribed_circle(region, tolerance=0.01).coords[0]
        if touching >= 2:
            out.append({
                "kind": "thin_bridge",
                "severity": "warning",
                "detail": f"A bridge about {_mm(width)} mm wide holds two areas together; under {_mm(feature)} mm it chars through or snaps.",
                "where": _pt(where),
            })
        else:
            out.append({
                "kind": "thin_wall",
                "severity": "warning",
                "detail": f"A wall, finger or tip about {_mm(width)} mm wide; under {_mm(feature)} mm it chars, warps or snaps off.",
                "where": _pt(where),
            })
    return out[:MAX_LISTED]


def _gaps(cut, gap) -> list[dict]:
    """Slots and gaps narrower than `gap`: the kerf eats them, or the material between two
    close cuts chars through."""
    r = gap / 2
    closed = cut.buffer(r, join_style="mitre", mitre_limit=MITRE).buffer(-r, join_style="mitre", mitre_limit=MITRE)
    narrow = as_multi(closed.difference(cut.buffer(1e-6)))
    out = []
    for region in sorted(narrow.geoms, key=lambda g: -g.area):
        if region.area < CRUMB * gap * gap:
            continue
        width = 2 * shapely.maximum_inscribed_circle(region, tolerance=0.005).length
        where = shapely.maximum_inscribed_circle(region, tolerance=0.005).coords[0]
        out.append({
            "kind": "narrow_gap",
            "severity": "warning",
            "detail": f"A slot or gap about {_mm(width)} mm wide; under {_mm(gap)} mm the beam closes it up or chars the edges together.",
            "where": _pt(where),
        })
    return out[:MAX_LISTED]


def _small_holes(cut, smallest) -> list[dict]:
    out = []
    for p in as_multi(cut).geoms:
        for ring in p.interiors:
            hole = Polygon(ring)
            x0, y0, x1, y1 = hole.bounds
            across = min(x1 - x0, y1 - y0)
            # A long narrow hole is a slot: _gaps reports it.
            if across < smallest - 1e-6 and across >= 0.5 * max(x1 - x0, y1 - y0):
                out.append({
                    "kind": "small_hole",
                    "severity": "warning",
                    "detail": f"A hole {_mm(across)} mm across; under {_mm(smallest)} mm it chars and closes up in this material.",
                    "where": _pt(hole.centroid),
                })
    return out[:MAX_LISTED]


def _pieces(cut) -> list[dict]:
    """Separate pieces: one sitting in another's hole falls out when it's cut free (the middle
    of an O in cut-through text); a very small one drops through the bed or blows away."""
    pieces = list(as_multi(cut).geoms)
    out = []
    holes = [(i, Polygon(h)) for i, p in enumerate(pieces) for h in p.interiors]
    for i, p in enumerate(pieces):
        rep = p.representative_point()
        inside = next((j for j, h in holes if j != i and h.contains(rep)), None)
        x0, y0, x1, y1 = p.bounds
        size = f"{_mm(x1 - x0)} x {_mm(y1 - y0)} mm"
        if inside is not None:
            out.append({
                "kind": "drop_out",
                "severity": "warning",
                "detail": f"A {size} piece sits in a hole and falls out once cut. If it's the middle of a letter, use a stencil font or bridges; if it's meant to be a piece of its own, fine.",
                "where": _pt(rep),
            })
        elif max(x1 - x0, y1 - y0) < TINY_PIECE_MM:
            out.append({
                "kind": "tiny_piece",
                "severity": "warning",
                "detail": f"A {size} piece falls between the P3's bed slats or blows off with the air assist: cut it on the honeycomb panel, or keep it joined by a tab.",
                "where": _pt(rep),
            })
    return out[:MAX_LISTED]


def _fine_engrave(engrave) -> list[dict]:
    r = FINE_ENGRAVE / 2
    opened = engrave.buffer(-r, join_style="mitre", mitre_limit=MITRE).buffer(r, join_style="mitre", mitre_limit=MITRE)
    lost = as_multi(engrave.difference(opened.buffer(1e-6)))
    lost_area = sum(g.area for g in lost.geoms if g.area > CRUMB * FINE_ENGRAVE**2)
    if lost_area < 0.5 or lost_area < 0.02 * engrave.area:
        return []
    biggest = max(lost.geoms, key=lambda g: g.area)
    return [{
        "kind": "fine_engrave",
        "severity": "warning",
        "detail": f"{_area(lost_area)} of engraving is thinner than {_mm(FINE_ENGRAVE)} mm and won't show: make strokes and text bigger or bolder.",
        "where": _pt(biggest.representative_point()),
    }]


def _numbered(issues) -> list[dict]:
    order = {"error": 0, "warning": 1, "info": 2}
    issues = sorted(issues, key=lambda i: order.get(i["severity"], 3))
    for n, issue in enumerate(issues, 1):
        issue["n"] = n
    return issues


def job_seconds(regions, material) -> float:
    """A rough job time from the material's settings: cut and score paths at their speed and
    passes, engraving line by line, plus a fifth for moves between them."""
    cut = material.get("settings", {}).get("cut") or {}
    score = material.get("settings", {}).get("score") or {}
    engrave = material.get("settings", {}).get("engrave") or {}
    s = 0.0
    if cut.get("speed"):
        s += length(regions["cut"]) * (cut.get("passes") or 1) / cut["speed"]
    if score.get("speed"):
        s += length(regions["score"]) / score["speed"]
    if engrave.get("speed"):
        s += engrave_seconds(regions["engrave"], engrave)
    return s * 1.2


def engrave_seconds(engrave, settings) -> float:
    """Line by line across each cluster of engraving (a word, a logo): its width plus the head's
    run-up at both ends, once per line of its height."""
    if engrave.is_empty:
        return 0.0
    interval = 10.0 / (settings.get("lines_per_cm") or 100)
    clusters = as_multi(unary_union([p.buffer(5) for p in as_multi(engrave).geoms]))
    s = 0.0
    for c in clusters.geoms:
        x0, y0, x1, y1 = c.intersection(engrave).bounds
        s += (y1 - y0) / interval * ((x1 - x0) + 10) / settings["speed"]
    return s


def summary(name, data, material, issues, stats) -> str:
    regions = data["regions"]
    title = material.get("title", material.get("id", "sheet"))
    thick = f"{_mm(data.get('thickness') or 0)} mm"
    pieces = stats.get("pieces", 0)
    lines = [
        f"{name}: {title}{'' if thick in title else f', {thick} thick'}, "
        f"{_size(unary_union(list(regions.values())))}.",
        f"Cut {pieces} {'piece' if pieces == 1 else 'pieces'}, {stats.get('cut_length_mm', 0)} mm of cut path; "
        f"{stats.get('score_length_mm', 0)} mm scored; {stats.get('engrave_area_mm2', 0)} mm² engraved. "
        f"About {_duration(stats.get('time_s', 0))} on the P3. Every path is closed; cut, score and engrave are one colour each.",
    ]
    if not issues:
        lines.append("Cuts and engraves cleanly: no thin bridges, narrow gaps, small holes, loose pieces or fine engraving.")
    for i in issues:
        where = f" Near ({i['where'][0]}, {i['where'][1]})." if i.get("where") else ""
        lines.append(f"{i['n']}. [{i['severity']}] {i['kind']}: {i['detail']}{where}")
    return "\n".join(lines)


# Pictures


def draw_part(data, material, issues, path, px=900):
    regions = data["regions"]
    everything = unary_union(list(regions.values()))
    if everything.is_empty:
        Image.new("RGB", (px, px), "white").save(path)
        return
    x0, y0, x1, y1 = everything.bounds
    pad = max(x1 - x0, y1 - y0) * 0.06 + 2
    img, tf = _canvas(x0 - pad, y0 - pad, x1 + pad, y1 + pad, px, legend=True)
    d = ImageDraw.Draw(img)
    draw_regions(img, tf, regions, material)
    f = font(max(14, px // 45))
    for i in issues:
        if i.get("where"):
            cx, cy = tf(i["where"])
            r = max(11, px // 60)
            color = "#dc2626" if i["severity"] == "error" else "#ea580c"
            d.ellipse((cx - r, cy - r, cx + r, cy + r), fill=color, outline="white", width=2)
            d.text((cx, cy), str(i["n"]), fill="white", font=f, anchor="mm")
    _legend(d, img.size, regions, material, f)
    img.save(path)


def _canvas(x0, y0, x1, y1, px, legend=False):
    w, h = x1 - x0, y1 - y0
    scale = px / max(w, h)
    W, H = max(1, int(round(w * scale))), max(1, int(round(h * scale)))
    footer = 46 if legend else 0
    img = Image.new("RGB", (W, H + footer), "white")

    def tf(p):
        return ((p[0] - x0) * scale, (y1 - p[1]) * scale)

    tf.scale = scale
    return img, tf


def draw_regions(img, tf, regions, material, outline_px=2):
    """The part as it comes off the bed: the sheet's colour where material stays, engraving
    burned dark, score lines thin and dark, the cut paths red as xTool Studio shows them."""
    sheet = material.get("color") or "#e8cfa0"
    burn = material.get("engrave_color") or "#5b3a1e"
    _fill(img, tf, regions["cut"], sheet)
    _fill(img, tf, regions["engrave"], burn)
    d = ImageDraw.Draw(img)
    for ring in outlines(regions["score"]):
        d.line([tf(p) for p in ring.coords], fill=COLORS["score"], width=max(1, outline_px - 1))
    for ring in outlines(regions["cut"]):
        d.line([tf(p) for p in ring.coords], fill=COLORS["cut"], width=outline_px)


def _fill(img, tf, region, color):
    """Each polygon through a mask of its own, so a hole (the middle of an A) shows whatever
    lies beneath it rather than being painted over."""
    rgb = ImageColor.getrgb(color)
    for p in as_multi(region).geoms:
        outline = [tf(c) for c in p.exterior.coords]
        xs, ys = zip(*outline)
        x0, y0 = int(min(xs)) - 1, int(min(ys)) - 1
        x1, y1 = int(max(xs)) + 2, int(max(ys)) + 2
        mask = Image.new("L", (x1 - x0, y1 - y0), 0)
        m = ImageDraw.Draw(mask)
        m.polygon([(x - x0, y - y0) for x, y in outline], fill=255)
        for h in p.interiors:
            m.polygon([(tf(c)[0] - x0, tf(c)[1] - y0) for c in h.coords], fill=0)
        img.paste(rgb, (x0, y0, x1, y1), mask)


def _legend(d, size, regions, material, f):
    W, H = size
    y = H - 30
    x = 12
    items = [("cut", COLORS["cut"], "Cut")]
    if not regions["score"].is_empty:
        items.append(("score", COLORS["score"], "Score"))
    if not regions["engrave"].is_empty:
        items.append(("engrave", material.get("engrave_color") or "#5b3a1e", "Engrave"))
    for _, color, label in items:
        d.rectangle((x, y, x + 18, y + 18), fill=color)
        d.text((x + 24, y + 9), label, fill="#1c1917", font=f, anchor="lm")
        x += 24 + int(d.textlength(label, font=f)) + 22


# Sheets: nesting and the SVG


def export(spec_path, out_dir) -> dict:
    """Every laser part flat on sheets of its material, kerf compensated, as SVG for xTool
    Studio: one file per sheet and one per part, sheet pictures and the totals.
    spec: docs/LASER.md 4."""
    spec = json.loads(Path(spec_path).read_text())
    out = Path(out_dir)
    (out / "parts").mkdir(parents=True, exist_ok=True)
    (out / "sheets").mkdir(parents=True, exist_ok=True)
    for old in list((out / "parts").glob("*.svg")) + list((out / "sheets").glob("*")):
        old.unlink()
    spacing = float(spec.get("spacing", 3.0))
    margin = float(spec.get("margin", 5.0))
    bed = spec["machine"]["bed"]
    slug = spec.get("slug") or "laser"
    progress("reading the parts", 0.05)

    items = []
    issues = []
    for p in spec["parts"]:
        data = load_layers(p["layers"])
        material = p["material"]
        kerf = float(material.get("kerf") or 0)
        regions = data["regions"]
        toolpath = compensate(regions["cut"], kerf)
        lost = len(outlines(regions["cut"])) - len(outlines(toolpath))
        if lost > 0:
            issues.append(_issue(
                "kerf_lost", "warning",
                f"{p['id']}: {lost} {'hole or slot' if lost == 1 else 'holes or slots'} narrower than the {_mm(kerf)} mm kerf vanish once the cut path is offset for it.",
                [p["id"]],
            ))
        everything = unary_union([toolpath, regions["score"], regions["engrave"]])
        if everything.is_empty:
            issues.append(_issue("empty", "error", f"{p['id']}: nothing to cut or mark.", [p["id"]]))
            continue
        items.append({
            "part": p,
            "regions": {"cut": toolpath, "score": regions["score"], "engrave": regions["engrave"]},
            "design": regions,
            "bounds": everything.bounds,
            "material": material,
        })
        write_svg(out / "parts" / f"{p['id']}.svg", [(_placed(items[-1], (0, 0), 0, margin=0, origin=True))],
                  _size_of(everything.bounds), title=p.get("name") or p["id"])

    progress("laying out sheets", 0.4)
    sheets = []
    groups = {}
    for it in items:
        key = (not it["part"].get("test", False), it["material"]["id"], it["part"].get("sheet") or "")
        groups.setdefault(key, []).append(it)
    for key in sorted(groups, key=lambda k: (k[0], k[1], k[2])):
        test, _, name = not key[0], key[1], key[2]
        group = groups[key]
        material = group[0]["material"]
        stock = _stock(spec.get("sheet"), material, bed)
        placed, too_big = nest(group, stock, bed, spacing, margin)
        for it in too_big:
            issues.append(_issue(
                "too_big", "error",
                f"{it['part']['id']}: {_size_bounds(it['bounds'])} doesn't fit the P3's {_mm(bed[0])} x {_mm(bed[1])} mm bed: split it.",
                [it["part"]["id"]],
            ))
        for sheet_items, size in placed:
            n = len(sheets) + 1
            label = "Test cuts (cut first)" if test else (name or material.get("title") or material["id"])
            sheets.append({"n": n, "name": label, "test": test, "material": material, "size": size, "items": sheet_items})

    progress("writing the SVG", 0.7)
    report_sheets = []
    for s in sheets:
        file = out / "sheets" / f"{slug}_sheet{s['n']}_{s['material']['id']}.svg"
        write_svg(file, [_placed(it, at, turn, margin=0) for it, at, turn in s["items"]], s["size"],
                  title=f"{spec.get('title') or slug}: sheet {s['n']}, {s['material'].get('title')}")
        audit = audit_svg(file.read_text())
        if audit:
            issues.append(_issue("svg_audit", "error", f"sheet {s['n']}: " + "; ".join(audit), []))
        regions = _sheet_regions(s)
        image = out / "sheets" / f"sheet{s['n']}.png"
        draw_sheet(s, regions, image)
        report_sheets.append({
            "n": s["n"],
            "name": s["name"],
            "test": s["test"],
            "material": s["material"]["id"],
            "material_title": s["material"].get("title"),
            "thickness": s["material"].get("thickness"),
            "kerf": s["material"].get("kerf"),
            "size_mm": [round(s["size"][0], 1), round(s["size"][1], 1)],
            "file": str(file),
            "image": str(image),
            "parts": [
                {"id": it["part"]["id"], "name": it["part"].get("name"), "at": [round(at[0], 1), round(at[1], 1)], "turn": turn}
                for it, at, turn in s["items"]
            ],
            "cut_length_mm": round(length(regions["cut"]), 1),
            "score_length_mm": round(length(regions["score"]), 1),
            "engrave_area_mm2": round(regions["engrave"].area, 1),
            "paths": len(outlines(regions["cut"])) + len(outlines(regions["score"])) + len(regions["engrave"].geoms),
            "time_s": round(job_seconds(regions, s["material"])),
            "settings": s["material"].get("settings"),
            "preset": s["material"].get("preset"),
        })
    progress("drawing the sheets", 0.9)
    contact = out / "sheets" / "sheets.png"
    contact_sheet([r["image"] for r in report_sheets], [f"{r['n']}. {r['name']}" for r in report_sheets], contact)
    return {
        "sheets": report_sheets,
        "parts": [{"id": it["part"]["id"], "file": str(out / "parts" / f"{it['part']['id']}.svg")} for it in items],
        "issues": issues,
        "contact_sheet": str(contact) if report_sheets else None,
        "total_time_s": sum(r["time_s"] for r in report_sheets),
        "colors": COLORS,
    }


def compensate(cut, kerf) -> MultiPolygon:
    """The cut path for a part `cut` drawn at true size: every boundary moved out of the
    material by half the kerf, so outlines grow and holes shrink by it and the part comes out
    the size it was drawn."""
    if kerf <= 0 or cut.is_empty:
        return as_multi(cut)
    return as_multi(cut.buffer(kerf / 2, join_style="mitre", mitre_limit=4.0))


def _issue(code, severity, message, objects):
    return {"code": code, "severity": severity, "message": message, "objects": objects}


def _stock(override, material, bed):
    sizes = [override] if override else (material.get("stock") or [])
    for w, h in sizes:
        if (w <= bed[0] and h <= bed[1]) or (h <= bed[0] and w <= bed[1]):
            return (w, h) if w <= bed[0] and h <= bed[1] else (h, w)
    return tuple(bed)


def nest(items, stock, bed, spacing, margin):
    """Parts on as few sheets as fit: MaxRects, best short side fit, each part upright or
    turned a quarter. A part too big for the stock gets a sheet of its own up to the bed's
    size. Returns ([(items with (at, turn)), sheet size]), too_big)."""
    sheets = []
    too_big = []
    order = sorted(items, key=lambda it: -_area_bounds(it["bounds"]))
    W, H = stock
    pending = []
    for it in order:
        w, h = _size_of(it["bounds"])
        fits_stock = _fits((w, h), (W - 2 * margin, H - 2 * margin))
        if not fits_stock:
            if _fits((w, h), (bed[0] - 2 * margin, bed[1] - 2 * margin)) or _fits((w, h), bed):
                turn = 0 if w <= bed[0] - 2 * margin and h <= bed[1] - 2 * margin else 90
                ww, hh = (w, h) if turn == 0 else (h, w)
                sheets.append(([(it, (margin, margin), turn)], (ww + 2 * margin, hh + 2 * margin)))
            else:
                too_big.append(it)
            continue
        pending.append(it)

    open_sheets: list[tuple[list, _MaxRects]] = []
    for it in pending:
        w, h = _size_of(it["bounds"])
        placed = False
        for chosen, packer in open_sheets:
            spot = packer.insert(w + spacing, h + spacing)
            if spot:
                chosen.append((it, (spot[0] + margin, spot[1] + margin), spot[2]))
                placed = True
                break
        if not placed:
            packer = _MaxRects(W - 2 * margin + spacing, H - 2 * margin + spacing)
            spot = packer.insert(w + spacing, h + spacing)
            chosen = [(it, (spot[0] + margin, spot[1] + margin), spot[2])]
            open_sheets.append((chosen, packer))
    for chosen, _ in open_sheets:
        sheets.append((chosen, (W, H)))
    # The packer fills from the top left, as stock lies against the bed's top left corner;
    # sheet coordinates have +Y up, so each spot becomes its box's lower left corner.
    flipped = []
    for chosen, (sw, sh) in sheets:
        moved = []
        for it, (x, y), turn in chosen:
            w, h = _size_of(it["bounds"])
            if turn == 90:
                w, h = h, w
            moved.append((it, (x, sh - y - h), turn))
        flipped.append((moved, (sw, sh)))
    return flipped, too_big


class _MaxRects:
    """Free rectangles of a bin; a new box goes where its shorter leftover side is least."""

    def __init__(self, w, h):
        self.free = [(0.0, 0.0, w, h)]

    def insert(self, w, h):
        best = None
        for fx, fy, fw, fh in self.free:
            for turn, (bw, bh) in ((0, (w, h)), (90, (h, w))):
                if bw <= fw + 1e-9 and bh <= fh + 1e-9:
                    score = (min(fw - bw, fh - bh), max(fw - bw, fh - bh), fy, fx)
                    if best is None or score < best[0]:
                        best = (score, fx, fy, bw, bh, turn)
        if best is None:
            return None
        _, x, y, bw, bh, turn = best
        self._split(x, y, bw, bh)
        return (x, y, turn)

    def _split(self, x, y, w, h):
        out = []
        for fx, fy, fw, fh in self.free:
            if x >= fx + fw or x + w <= fx or y >= fy + fh or y + h <= fy:
                out.append((fx, fy, fw, fh))
                continue
            if x > fx:
                out.append((fx, fy, x - fx, fh))
            if x + w < fx + fw:
                out.append((x + w, fy, fx + fw - x - w, fh))
            if y > fy:
                out.append((fx, fy, fw, y - fy))
            if y + h < fy + fh:
                out.append((fx, y + h, fw, fy + fh - y - h))
        self.free = [r for r in out if not any(r != o and _inside(r, o) for o in out)]
        self.free = list(dict.fromkeys(self.free))


def _inside(a, b):
    return a[0] >= b[0] and a[1] >= b[1] and a[0] + a[2] <= b[0] + b[2] and a[1] + a[3] <= b[1] + b[3]


def _fits(size, room):
    w, h = size
    W, H = room
    return (w <= W + 1e-9 and h <= H + 1e-9) or (h <= W + 1e-9 and w <= H + 1e-9)


def _size_of(bounds):
    x0, y0, x1, y1 = bounds
    return (x1 - x0, y1 - y0)


def _area_bounds(bounds):
    w, h = _size_of(bounds)
    return w * h


def _size_bounds(bounds):
    w, h = _size_of(bounds)
    return f"{_mm(w)} x {_mm(h)} mm"


def _placed(it, at, turn, margin=0, origin=False):
    """The item's regions moved to `at` on the sheet (its box's lower left corner, sheet
    coordinates with +Y up from the sheet's bottom edge), turned `turn` degrees about its box."""
    x0, y0, x1, y1 = it["bounds"]
    w, h = x1 - x0, y1 - y0
    moved = {}
    for name, region in it["regions"].items():
        g = shapely.affinity.translate(region, -x0, -y0)
        if turn == 90:
            # A quarter turn counterclockwise, then back into the first quadrant.
            g = shapely.affinity.rotate(g, 90, origin=(0, 0))
            g = shapely.affinity.translate(g, h, 0)
        g = shapely.affinity.translate(g, at[0] + margin, at[1] + margin)
        moved[name] = as_multi(g)
    return moved


def _sheet_regions(sheet):
    placed = [_placed(it, at, turn) for it, at, turn in sheet["items"]]
    return {name: as_multi(unary_union([p[name] for p in placed])) for name in LAYERS}


def write_svg(path, placed, size, title=""):
    """An SVG for xTool Studio, 1 user unit = 1 mm, in the order its auto-plan runs: engraving,
    then scores, then cuts, and of the cuts every hole and inner outline before the outline
    around it, so a piece is never cut free before its holes and nothing shifts. Every path is
    closed and drawn in one of three flat colours, which Studio makes one layer each: engraving
    filled and outlined black, score blue and cut red hairlines. No greys, gradients,
    transparency, images, text, clips or transforms: Studio drops text and ignores clips."""
    W, H = size
    engrave = as_multi(unary_union([p["engrave"] for p in placed]))
    score_rings = [r for p in placed for r in outlines(p["score"])]
    cut_rings = _cut_order([p["cut"] for p in placed])

    def y(v):
        return H - v

    def d_ring(ring):
        pts = list(ring.coords)[:-1]
        return "M " + " L ".join(f"{_f(x)},{_f(y(yy))}" for x, yy in pts) + " Z"

    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{_f(W)}mm" height="{_f(H)}mm" viewBox="0 0 {_f(W)} {_f(H)}">',
        f"<title>{_xml(title)}</title>",
        f'<g id="engrave" fill="{COLORS["engrave"]}" stroke="{COLORS["engrave"]}" stroke-width="{STROKE_MM}" fill-rule="evenodd">',
    ]
    for p in engrave.geoms:
        lines.append(f'<path d="{" ".join(d_ring(r) for r in [p.exterior, *p.interiors])}"/>')
    lines.append("</g>")
    lines.append(f'<g id="score" fill="none" stroke="{COLORS["score"]}" stroke-width="{STROKE_MM}">')
    for ring in score_rings:
        lines.append(f'<path d="{d_ring(ring)}"/>')
    lines.append("</g>")
    lines.append(f'<g id="cut" fill="none" stroke="{COLORS["cut"]}" stroke-width="{STROKE_MM}">')
    for ring in cut_rings:
        lines.append(f'<path d="{d_ring(ring)}"/>')
    lines.append("</g>")
    lines.append("</svg>")
    Path(path).write_text("\n".join(lines) + "\n")


def _cut_order(regions):
    """Holes first, deepest first, then outlines, each group in rows from the bottom left so the
    head doesn't zigzag across the sheet."""
    inner, outer = [], []
    for region in regions:
        for p in as_multi(region).geoms:
            inner.extend(p.interiors)
            outer.append(p.exterior)
    # A piece inside another's hole must be cut before the hole's own outline.
    polys = [Polygon(r) for r in outer]
    depth = []
    for i, p in enumerate(polys):
        rep = p.representative_point()
        depth.append(sum(1 for j, q in enumerate(polys) if j != i and q.area > p.area and q.contains(rep)))

    def row(ring):
        x0, y0, _, _ = ring.bounds
        return (round(y0 / 50), x0)

    nested = sorted(range(len(outer)), key=lambda i: (-depth[i], row(outer[i])))
    return sorted(inner, key=row) + [outer[i] for i in nested]


def audit_svg(text) -> list[str]:
    """What in an SVG would trip a laser: open paths, colours outside the three operations,
    grey or transparent fills, gradients, images, text, transforms, strokes on fills. Empty
    when the file is clean."""
    problems = []
    if re.search(r"<(linearGradient|radialGradient|pattern|image|text|filter|mask|clipPath)\b", text):
        problems.append("it holds a gradient, image, text, filter, mask or clip")
    if re.search(r"\b(opacity|fill-opacity|stroke-opacity)=", text):
        problems.append("it sets an opacity")
    if "transform=" in text:
        problems.append("it has a transform")
    allowed = {c.lower() for c in COLORS.values()} | {"none"}
    for c in re.findall(r'(?:fill|stroke)="([^"]+)"', text):
        if c.lower() not in allowed:
            problems.append(f"colour {c} isn't one of cut, score or engrave")
    paths = re.findall(r'\sd="([^"]*)"', text)
    if len(paths) != len(set(paths)):
        problems.append("a path drawn twice, which the laser cuts twice")
    for d in paths:
        for sub in re.split(r"(?=M)", d.strip()):
            sub = sub.strip()
            if sub and not sub.endswith("Z"):
                problems.append("an open path")
                break
    if not re.search(r'width="[\d.]+mm" height="[\d.]+mm" viewBox="0 0 [\d.]+ [\d.]+"', text):
        problems.append("its size isn't in millimetres with a matching viewBox")
    return sorted(set(problems))


def draw_sheet(sheet, regions, path, px=1100):
    W, H = sheet["size"]
    img, tf = _canvas(0, 0, W, H, px, legend=True)
    d = ImageDraw.Draw(img)
    waste = sheet["material"].get("waste_color") or "#f5f5f4"
    d.rectangle((0, 0, W * tf.scale, H * tf.scale), fill=waste, outline="#a8a29e", width=2)
    draw_regions(img, tf, regions, sheet["material"], outline_px=1)
    f = font(max(13, px // 60))
    inset = float(sheet["material"].get("thickness") or 3) + 1.5
    for it, at, turn in sheet["items"]:
        w, h = _size_of(it["bounds"])
        if turn == 90:
            w, h = h, w
        label = it["part"].get("name") or it["part"]["id"]
        if d.textlength(label, font=f) > w * tf.scale:
            label = it["part"]["id"]
        if d.textlength(label, font=f) <= w * tf.scale:
            half = (d.textlength(label, font=f) / tf.scale / 2 + 1, f.size / tf.scale / 2 + 1)
            spot = _label_spot(_placed(it, at, turn), inset, half) or (at[0] + w / 2, at[1] + min(inset, h / 3))
            d.text(tf(spot), label, fill="#1c1917", font=f, anchor="mm", stroke_width=3, stroke_fill="white")
    _legend(d, img.size, regions, sheet["material"], f)
    img.save(path)


def _label_spot(placed, inset, half):
    """Where a label `half` (half width, half height, mm) fits on a placed part clear of its edges
    (fingers included), engraving and score lines: the spot nearest the part's middle, else the
    roomiest one. None when there's no room at all."""
    marks = unary_union([placed["engrave"].buffer(2), *[r.buffer(2) for r in outlines(placed["score"])]])
    free = placed["cut"].buffer(-inset).difference(marks)
    if free.is_empty:
        return None
    # Shrinking by the label's box: squash x so the box is square, mitre-shrink, stretch back.
    k = half[1] / half[0]
    squashed = shapely.affinity.scale(free, xfact=k, yfact=1, origin=(0, 0))
    fits = shapely.affinity.scale(squashed.buffer(-half[1], join_style="mitre"), xfact=1 / k, yfact=1, origin=(0, 0))
    if not fits.is_empty:
        return nearest_points(fits, placed["cut"].centroid)[0].coords[0]
    room = max(as_multi(free).geoms, key=lambda g: g.area)
    return shapely.maximum_inscribed_circle(room, tolerance=0.5).coords[0]


def contact_sheet(images, labels, path, width=1600):
    if not images:
        return
    tiles = [Image.open(p).convert("RGB") for p in images]
    cols = 1 if len(tiles) == 1 else 2
    tile_w = width // cols
    scaled = [t.resize((tile_w, max(1, int(t.height * tile_w / t.width)))) for t in tiles]
    rows = [scaled[i:i + cols] for i in range(0, len(scaled), cols)]
    head = 40
    height = sum(max(t.height for t in r) + head for r in rows)
    sheet = Image.new("RGB", (width, height), "white")
    d = ImageDraw.Draw(sheet)
    f = font(24)
    y = 0
    i = 0
    for r in rows:
        x = 0
        for t in r:
            d.text((x + 12, y + head // 2), labels[i], fill="#1c1917", font=f, anchor="lm")
            sheet.paste(t, (x, y + head))
            x += tile_w
            i += 1
        y += max(t.height for t in r) + head
    sheet.save(path)


# Small helpers


def _f(v) -> str:
    s = f"{v:.{DECIMALS}f}".rstrip("0").rstrip(".")
    return "0" if s in ("-0", "") else s


def _xml(s) -> str:
    return str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def _pt(p):
    if hasattr(p, "x"):
        return [round(p.x, 1), round(p.y, 1)]
    return [round(float(p[0]), 1), round(float(p[1]), 1)]


def _mm(v) -> str:
    v = float(v)
    if abs(v) >= 100:
        return str(int(round(v)))
    s = f"{v:.2f}".rstrip("0").rstrip(".")
    return s


def _area(a) -> str:
    return f"{_mm(a)} mm²"


def _size(region) -> str:
    if region.is_empty:
        return "empty"
    x0, y0, x1, y1 = region.bounds
    return f"{_mm(x1 - x0)} x {_mm(y1 - y0)} mm"


def _duration(seconds) -> str:
    seconds = int(round(seconds or 0))
    if seconds < 60:
        return f"{max(seconds, 1)} s"
    m = math.ceil(seconds / 60)
    return f"{m} min" if m < 60 else f"{m // 60} h {m % 60:02d} min"
