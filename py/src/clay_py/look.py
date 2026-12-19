"""Render placed meshes from any direction with OpenSCAD, for an agent to look at.

The spec is in docs/SCENES.md. Each view gets its own OpenSCAD preview render. The camera is
fitted to the framed objects' vertices, so they fill about 80% of the panel. Each panel shows
world axis arrows, and orthographic panels show a scale bar.
"""

import json
import math
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import trimesh
from PIL import Image, ImageColor, ImageDraw

from clay_py import mesh_input
from clay_py.events import UserError, log
from clay_py.fonts import font

OPENSCAD = "openscad"
FOV = 22.5  # OpenSCAD's vertical field of view, degrees
FILL = 0.8
BG = (248, 248, 248)  # the Tomorrow colour scheme's background
INK = (17, 24, 39)
MUTED = (75, 85, 99)
PALETTE = ["#f59e0b", "#60a5fa", "#34d399", "#f472b6", "#a78bfa", "#f87171", "#2dd4bf", "#facc15"]
AXES = [("X", (220, 38, 38)), ("Y", (22, 163, 74)), ("Z", (37, 99, 235))]
DEFAULT_VIEWS = [
    {"title": "Iso", "azimuth": -60, "elevation": 30},
    {"title": "Front", "azimuth": -90, "elevation": 0, "ortho": True},
    {"title": "Right", "azimuth": 0, "elevation": 0, "ortho": True},
    {"title": "Top", "azimuth": -90, "elevation": 90, "ortho": True},
]
SIDES = ["right", "back-right", "back", "back-left", "left", "front-left", "front", "front-right"]


@dataclass
class Obj:
    id: str
    label: str
    stl: Path
    matrix: np.ndarray  # 4x4, object frame -> world
    rgb: tuple
    alpha: float
    highlight: bool
    points: np.ndarray  # world-space vertices, for framing
    legend: bool = True  # false for a laser part's burn film, drawn with its part


@dataclass
class Camera:
    center: np.ndarray
    basis: np.ndarray  # rows: image right, image up, towards the eye (world vectors)
    dist: float
    ortho: bool
    aspect: float

    @property
    def eye(self):
        return self.center + self.basis[2] * self.dist

    def arg(self) -> str:
        return ",".join(f"{v:.4f}" for v in (*self.eye, *self.center))

    def ndc(self, pts) -> np.ndarray:
        """World points to normalized image coordinates, [-1, 1] with y up."""
        q = (np.atleast_2d(pts) - self.center) @ self.basis.T
        depth = self.dist if self.ortho else np.maximum(self.dist - q[:, 2], 1e-6)
        t = math.tan(math.radians(FOV / 2))
        return np.column_stack([q[:, 0] / (depth * t * self.aspect), q[:, 1] / (depth * t)])

    def px_per_mm(self, h) -> float:
        return h / (2 * self.dist * math.tan(math.radians(FOV / 2)))


# --- cameras ---------------------------------------------------------------


def basis(azimuth, elevation) -> np.ndarray:
    """Camera axes for a camera placed at `azimuth` (from +X, counterclockwise from above) and
    `elevation` (above XY). Elevation stops short of the poles so azimuth still sets which way is
    up in the image, just as it does in OpenSCAD's vector camera."""
    az = math.radians(azimuth)
    el = math.radians(max(-89.9, min(89.9, elevation)))
    back = np.array([math.cos(el) * math.cos(az), math.cos(el) * math.sin(az), math.sin(el)])
    right = np.array([-math.sin(az), math.cos(az), 0.0])
    return np.array([right, np.cross(back, right), back])


def fit(points, azimuth, elevation, aspect, ortho=False, zoom=1.0, center=None, size=None) -> Camera:
    """Camera looking from (azimuth, elevation) that centres `points` and fills FILL of the panel.

    With `center`, it aims at that world point instead, and `size` sets how many mm span the
    panel's shorter side there; without `size` the scale is what `points` would get."""
    b = basis(azimuth, elevation)
    t = math.tan(math.radians(FOV / 2))
    if center is not None and size:
        dist = float(size) / 2 / (t * min(1.0, aspect))
        return Camera(np.asarray(center, dtype=float), b, dist / max(zoom, 1e-3), ortho, aspect)
    if center is not None:
        cam = fit(points, azimuth, elevation, aspect, ortho, zoom)
        cam.center = np.asarray(center, dtype=float)
        return cam
    center = (points.min(axis=0) + points.max(axis=0)) / 2
    if ortho:
        q = (points - center) @ b.T
        lo, hi = q.min(axis=0), q.max(axis=0)
        center = center + b[0] * (lo[0] + hi[0]) / 2 + b[1] * (lo[1] + hi[1]) / 2
        half = max((hi[1] - lo[1]) / 2, (hi[0] - lo[0]) / 2 / aspect, 0.5)
        return Camera(center, b, half / (FILL * t) / max(zoom, 1e-3), True, aspect)

    def distance(center):
        """Smallest distance that keeps every point inside FILL of the frame."""
        q = (points - center) @ b.T
        need = q[:, 2] + np.maximum(np.abs(q[:, 0]) / aspect, np.abs(q[:, 1])) / (FILL * t)
        return max(float(need.max()), 1.0)

    # Perspective makes near parts look bigger, so recentre on the projected extent a few times.
    for _ in range(4):
        dist = distance(center)
        s = Camera(center, b, dist, False, aspect).ndc(points)
        mid = (s.min(axis=0) + s.max(axis=0)) / 2
        center = center + b[0] * mid[0] * dist * t * aspect + b[1] * mid[1] * dist * t
    return Camera(center, b, distance(center) / max(zoom, 1e-3), False, aspect)


def direction(azimuth, elevation) -> str:
    """Where the camera sits, in the project's words: front is -Y, right is +X."""
    if elevation >= 75:
        return "top-down"
    if elevation <= -75:
        return "bottom-up"
    side = SIDES[round((azimuth % 360) / 45) % 8]
    vert = ", above" if elevation >= 15 else ", below" if elevation <= -15 else ""
    return f"from {side}{vert}"


# --- scene ---------------------------------------------------------------


def _matrix(m, where) -> np.ndarray:
    if m is None:
        return np.eye(4)
    a = np.asarray(m, dtype=float)
    if a.size != 16:
        raise UserError(f"{where}: matrix needs 16 numbers (row-major), got {a.size}")
    return a.reshape(4, 4)


def _rgb(color, i) -> tuple:
    try:
        return ImageColor.getrgb(color or PALETTE[i % len(PALETTE)])[:3]
    except ValueError as e:
        raise UserError(f"bad colour {color!r}") from e


def load_objects(specs) -> list[Obj]:
    objs = []
    for i, o in enumerate(specs):
        oid = str(o.get("id") or f"object_{i}")
        stl = Path(o.get("stl") or "").expanduser()
        if not stl.is_file():
            raise UserError(f"object {oid}: mesh not found: {stl}")
        mesh = mesh_input.load(stl, force="mesh", process=False)
        if len(mesh.faces) == 0:
            raise UserError(f"object {oid}: {stl} has no triangles")
        m = _matrix(o.get("matrix"), f"object {oid}")
        objs.append(
            Obj(
                id=oid,
                label=str(o.get("label") or oid),
                stl=stl.resolve(),
                matrix=m,
                rgb=_rgb(o.get("color"), i),
                alpha=float(np.clip(o.get("alpha", 1.0), 0.0, 1.0)),
                highlight=bool(o.get("highlight", False)),
                points=trimesh.transform_points(mesh.vertices, m),
                legend=bool(o.get("legend", True)),
            )
        )
    if any(o.highlight for o in objs):
        for o in objs:
            o.alpha = 1.0 if o.highlight else min(o.alpha, 0.15)
    return objs


def _bounds(objs):
    pts = np.vstack([o.points for o in objs])
    return pts.min(axis=0), pts.max(axis=0)


def _clip(points, section):
    """Points pushed onto the kept side of the section, so framing ignores what was cut away."""
    if not section:
        return points
    i = "xyz".index(section["axis"])
    out = points.copy()
    if section["keep"] == "below":
        out[:, i] = np.minimum(out[:, i], section["offset"])
    else:
        out[:, i] = np.maximum(out[:, i], section["offset"])
    return out


def _section(section):
    if not section:
        return None
    axis, keep = section.get("axis", "z"), section.get("keep", "below")
    if axis not in ("x", "y", "z") or keep not in ("below", "above"):
        raise UserError('section needs axis "x"|"y"|"z" and keep "below"|"above"')
    return {"axis": axis, "offset": float(section.get("offset", 0.0)), "keep": keep}


def _mat_scad(m) -> str:
    return "[" + ",".join("[" + ",".join(f"{v:.6g}" for v in row) + "]" for row in m) + "]"


def _color_scad(rgb, alpha) -> str:
    return f"[{rgb[0] / 255:.3f},{rgb[1] / 255:.3f},{rgb[2] / 255:.3f}],{alpha:.3f}"


def scad_source(objs, cam: Camera, section, bounds) -> str:
    """One view's scene. Opaque objects first, then transparent ones far to near, so OpenSCAD's
    preview blends them in a sensible order."""
    depth = {o.id: float(((o.points.min(axis=0) + o.points.max(axis=0)) / 2) @ cam.basis[2]) for o in objs}
    order = sorted(objs, key=lambda o: (o.alpha < 1, depth[o.id]))
    lines = []
    step = max(0.02, 5e-5 * float(np.linalg.norm(bounds[1] - bounds[0])))
    for i, o in enumerate(order):
        if o.alpha <= 0:
            continue
        body = f"multmatrix({_mat_scad(o.matrix)}) import({json.dumps(str(o.stl))}, convexity=10);"
        if not section:
            lines.append(f"color({_color_scad(o.rgb, o.alpha)}) {body}")
            continue
        # Coplanar cut planes bleed into each other in OpenSCAD's preview: one object's cutter
        # colour covers every cut face. So each object cuts a hair deeper than the one before.
        # Opaque cut faces take the cutter's darker colour; a ghost's would only muddy it.
        cut = tuple(int(c * 0.55) for c in o.rgb) if o.alpha >= 1 else o.rgb
        lines.append(f"intersection() {{ color({_color_scad(o.rgb, o.alpha)}) {body} color({_color_scad(cut, o.alpha)}) {_half_space(section, bounds, i * step)} }}")
    return "\n".join(lines) + "\n"


def _half_space(section, bounds, eps=0.0) -> str:
    """The kept side of the section as a box a little larger than the scene, which keeps depth precision."""
    lo, hi = bounds[0] - 10, bounds[1] + 10
    i = "xyz".index(section["axis"])
    if section["keep"] == "below":
        hi[i] = section["offset"] - eps
    else:
        lo[i] = section["offset"] + eps
    return f"translate([{','.join(f'{v:.4f}' for v in lo)}]) cube([{','.join(f'{v:.4f}' for v in np.maximum(hi - lo, 1e-3))}]);"


def _openscad(scad: Path, png: Path, cam: Camera, w, h):
    cmd = [
        OPENSCAD, "--backend=manifold", f"--imgsize={w},{h}", f"--camera={cam.arg()}",
        "--colorscheme=Tomorrow", f"--projection={'o' if cam.ortho else 'p'}", "-o", str(png), str(scad),
    ]  # fmt: skip
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0 or not png.exists():
        raise UserError(f"openscad failed: {res.stderr.strip()[-800:]}")


# --- drawing ---------------------------------------------------------------


def _wrap(draw, text, fnt, width) -> list[str]:
    lines, cur = [], ""
    for word in text.split(" "):
        trial = f"{cur} {word}".strip()
        if cur and draw.textlength(trial, font=fnt) > width:
            lines.append(cur)
            cur = word
        else:
            cur = trial
    return lines + [cur] if cur else lines


def _label(draw, xy, text, fnt, fill=INK):
    """Text on a translucent pad so it stays readable over geometry. No text, no pad."""
    if not text:
        return
    x0, y0, x1, y1 = draw.textbbox(xy, text, font=fnt)
    draw.rounded_rectangle((x0 - 5, y0 - 3, x1 + 5, y1 + 3), radius=4, fill=(*BG, 215))
    draw.text(xy, text, fill=fill, font=fnt)


def _axes(draw, cam: Camera, x, y, size, fnt):
    """World axis arrows as this camera sees them, like a CAD view cube."""
    r = size + fnt.size
    draw.rounded_rectangle((x - r, y - r, x + r, y + r), radius=8, fill=(*BG, 200))
    for name, rgb in AXES:
        e = np.eye(3)["XYZ".index(name)]
        v = np.array([cam.basis[0] @ e, -(cam.basis[1] @ e)])
        if np.linalg.norm(v) < 0.25:  # pointing at or away from the camera
            r = 4
            draw.ellipse((x - r, y - r, x + r, y + r), outline=rgb, width=2)
            if cam.basis[2] @ e > 0:
                draw.ellipse((x - 1, y - 1, x + 1, y + 1), fill=rgb)
            draw.text((x + 7, y - size * 0.5), name, fill=rgb, font=fnt, anchor="lm")
            continue
        tip = (x + v[0] * size, y + v[1] * size)
        draw.line([(x, y), tip], fill=rgb, width=3)
        u = v / np.linalg.norm(v)
        head = [tip, (tip[0] - 7 * u[0] + 4 * u[1], tip[1] - 7 * u[1] - 4 * u[0]), (tip[0] - 7 * u[0] - 4 * u[1], tip[1] - 7 * u[1] + 4 * u[0])]
        draw.polygon(head, fill=rgb)
        draw.text((tip[0] + 9 * u[0], tip[1] + 9 * u[1]), name, fill=rgb, font=fnt, anchor="mm")


def _axes_spot(grid, x, y, pw, ph, reach, ortho) -> tuple[float, float]:
    """Where the axis arrows cover the least of the panel: its bottom-left corner unless the model
    or a marker is there, then the emptier of the top-right and, without a scale bar, the
    bottom-right. When all are covered (a close-up), bottom-left."""
    near, right, low = reach + 8, pw - reach - 8, ph - reach - 8
    spots = [(near, low), (right, near)] + ([] if ortho else [(right, low)])

    def empty(spot):
        cx, cy = x + spot[0], y + spot[1]
        box = np.asarray(grid.crop((int(cx - reach), int(cy - reach), int(cx + reach), int(cy + reach))), dtype=int)
        return float((np.abs(box - BG).sum(axis=2) < 12).mean())

    scores = [empty(s) for s in spots]
    best = int(np.argmax(scores))
    if scores[0] >= 0.97 or scores[best] < 0.5:
        best = 0
    return x + spots[best][0], y + spots[best][1]


def _scale_bar(draw, cam: Camera, x1, y, pw, ph, fnt):
    """A round-numbered bar about a fifth of the panel wide, anchored at its right end."""
    ppm = cam.px_per_mm(ph)
    target = pw / 5 / ppm
    mm = min((s * 10**k for k in range(-1, 5) for s in (1, 2, 5)), key=lambda v: abs(math.log(v / target)))
    length = mm * ppm
    x0 = x1 - length
    draw.line([(x0, y), (x1, y)], fill=INK, width=3)
    for xx in (x0, x1):
        draw.line([(xx, y - 6), (xx, y + 6)], fill=INK, width=2)
    text = f"{mm:g} mm"
    draw.text(((x0 + x1) / 2, y - 8), text, fill=INK, font=fnt, anchor="md")


def _marker(draw, xy, text, rgb, fnt):
    x, y = xy
    r = max(11, fnt.size * 0.75)
    draw.ellipse((x - r, y - r, x + r, y + r), fill=(*rgb, 235), outline=(255, 255, 255), width=2)
    draw.text((x, y), text, fill=(255, 255, 255), font=fnt, anchor="mm")


def _layout(n, w, h) -> tuple[int, int]:
    """Columns and rows that keep panels closest to square."""
    best = None
    for cols in range(1, n + 1):
        rows = math.ceil(n / cols)
        score = abs(math.log((w / cols) / (h / rows))) + 0.05 * (cols * rows - n)
        if best is None or score < best[0]:
            best = (score, cols, rows)
    return best[1], best[2]


def _footer(draw, objs, views, section, notes, width, fonts, dots=(), measure_only=False, top=0) -> int:
    """Legend swatches, then view directions and conventions. Returns the height used."""
    legend_f, note_f = fonts
    pad, y = 12, top + 10
    x = pad
    row_h = legend_f.size + 10
    # An object at alpha 0 is only there to frame a view by (hidden, but named in `fit`).
    items = [(o.label + (" (highlighted)" if o.highlight else "") + (" (ghost)" if o.alpha < 0.5 else ""), o) for o in objs if o.alpha > 0 and o.legend]
    items += [(label, rgb) for label, rgb in dots]
    for text, item in items:
        item_w = 22 + draw.textlength(text, font=legend_f) + 22
        if x > pad and x + item_w > width - pad:
            x, y = pad, y + row_h
        if not measure_only:
            sw = legend_f.size
            box = (x, y + 2, x + sw, y + 2 + sw)
            if not isinstance(item, Obj):
                draw.ellipse(box, fill=item, outline=(255, 255, 255))
            elif item.alpha < 1:
                ghost = tuple(int(c * item.alpha + b * (1 - item.alpha)) for c, b in zip(item.rgb, BG, strict=True))
                draw.rectangle(box, fill=ghost, outline=item.rgb, width=2)
            else:
                draw.rectangle(box, fill=item.rgb, outline=INK if item.highlight else item.rgb, width=2 if item.highlight else 1)
            draw.text((x + sw + 8, y), text, fill=INK, font=legend_f)
        x += item_w
    y += row_h + 2
    parts = ["Views: " + "; ".join(_view_note(v) for v in views) + "."]
    if section:
        sign = "<=" if section["keep"] == "below" else ">="
        parts.append(f"Section: only {section['axis']} {sign} {section['offset']:g} mm is kept; cut faces are drawn darker.")
    parts.append("Z is up, front is -Y, right is +X. Arrows show world X (red), Y (green), Z (blue). Units are mm.")
    parts += notes or []
    for para in parts:
        for line in _wrap(draw, para, note_f, width - 2 * pad):
            if not measure_only:
                draw.text((pad, y), line, fill=MUTED, font=note_f)
            y += note_f.size + 5
    return y - top + 6


def _view_note(v) -> str:
    how = "ortho" if v["ortho"] else "perspective"
    zoom = f", zoom {v['zoom']:g}" if v["zoom"] != 1 else ""
    if v.get("center") is not None:
        zoom += ", aimed at [" + ", ".join(f"{c:g}" for c in v["center"]) + "]" + (f", {v['size']:g} mm across" if v.get("size") else "")
    return f"{v['title']} {direction(v['azimuth'], v['elevation'])} (az {v['azimuth']:g}°, el {v['elevation']:g}°, {how}{zoom})"


def section_views(section) -> list[dict]:
    """Default views for a section: straight at the cut face, and an iso from the same side."""
    below = section["keep"] == "below"
    if section["axis"] == "z":
        return [
            {"title": "Section iso", "azimuth": -60, "elevation": 50 if below else -40},
            {"title": "Cut face", "azimuth": -90, "elevation": 90 if below else -90, "ortho": True},
        ]
    az = {"x": 0, "y": 90}[section["axis"]] + (0 if below else 180)
    return [
        {"title": "Section iso", "azimuth": az + (30 if az == 180 else -30), "elevation": 30},
        {"title": "Cut face", "azimuth": az, "elevation": 0, "ortho": True},
    ]


def _views(specs, section=None) -> list[dict]:
    out = []
    for i, v in enumerate(specs or (section_views(section) if section else DEFAULT_VIEWS)):
        out.append(
            {
                "title": str(v["title"]) if v.get("title") is not None else f"View {i + 1}",
                "azimuth": float(v.get("azimuth", -60)),
                "elevation": float(v.get("elevation", 30)),
                "fit": v.get("fit"),
                "zoom": float(v.get("zoom") or 1.0),
                "ortho": bool(v.get("ortho", False)),
                "center": _point(v.get("center"), f"view {i + 1} center"),
                "size": float(v["size"]) if v.get("size") else None,
            }
        )
    return out


def _point(p, where):
    if p is None:
        return None
    a = np.asarray(p, dtype=float)
    if a.shape != (3,) or not np.isfinite(a).all():
        raise UserError(f"{where} must be [x, y, z]")
    return a.tolist()


def render(objs: list[Obj], views: list[dict], out, size=(1200, 1200), section=None, legend=True, markers=None, notes=None, dots=()) -> dict:
    """Render `views` of `objs` into one PNG: a grid of panels with titles, then a legend footer.

    markers: [{"at": [x, y, z], "label": "1", "color": "#hex"}], drawn as numbered dots on top.
    dots: extra legend entries [(label, rgb)] for marker colours.
    """
    if not objs:
        raise UserError("nothing to look at: no objects")
    w, h = int(size[0]), int(size[1])
    by_id = {o.id: o for o in objs}
    fonts = (font(max(13, w // 62)), font(max(12, w // 80)))
    title_f, small_f = font(max(15, w // 46)), font(max(11, w // 90))
    probe = ImageDraw.Draw(Image.new("RGB", (w, 10)))
    foot = _footer(probe, objs, views, section, notes, w, fonts, dots, measure_only=True) if legend else 0
    cols, rows = _layout(len(views), w, max(h - foot, 200))
    pw, ph = w // cols, max((h - foot) // rows, 120)

    bounds = _bounds(objs)
    cams = []
    for v in views:
        ids = v["fit"] or [o.id for o in objs if o.alpha > 0]
        missing = [i for i in ids if i not in by_id]
        if missing:
            raise UserError(f"view {v['title']}: fit names unknown objects {missing}; known: {sorted(by_id)}")
        pts = _clip(np.vstack([by_id[i].points for i in ids]), section)
        cams.append(fit(pts, v["azimuth"], v["elevation"], pw / ph, v["ortho"], v["zoom"], v.get("center"), v.get("size")))

    with tempfile.TemporaryDirectory(prefix="clay-look-") as tmp:
        jobs = []
        for i, cam in enumerate(cams):
            scad = Path(tmp) / f"view{i}.scad"
            scad.write_text(scad_source(objs, cam, section, bounds))
            jobs.append((scad, Path(tmp) / f"view{i}.png", cam))
        with ThreadPoolExecutor(len(jobs)) as pool:
            list(pool.map(lambda j: _openscad(j[0], j[1], j[2], pw, ph), jobs))
        grid = Image.new("RGB", (pw * cols, ph * rows + foot), BG)
        for i, (_, png, _) in enumerate(jobs):
            grid.paste(Image.open(png).convert("RGB"), ((i % cols) * pw, (i // cols) * ph))

    draw = ImageDraw.Draw(grid, "RGBA")
    for i, (v, cam) in enumerate(zip(views, cams, strict=True)):
        x, y = (i % cols) * pw, (i // cols) * ph
        placed = []
        for m in markers or []:
            s = cam.ndc(np.asarray(m["at"], dtype=float))[0]
            if abs(s[0]) > 1 or abs(s[1]) > 1:
                continue
            p = np.array([x + (s[0] + 1) / 2 * pw, y + (1 - s[1]) / 2 * ph])
            while any(np.linalg.norm(p - q) < 2.2 * max(11, small_f.size * 0.75) for q in placed):
                p[0] += max(11, small_f.size * 0.75) * 1.2  # side by side instead of stacked
            placed.append(p)
            _marker(draw, tuple(p), str(m["label"]), _rgb(m.get("color", "#111827"), 0), small_f)
        _label(draw, (x + 12, y + 10), v["title"], title_f)
        gizmo = max(22, min(pw, ph) // 16)
        ax, ay = _axes_spot(grid, x, y, pw, ph, gizmo + small_f.size, cam.ortho)
        _axes(draw, cam, ax, ay, gizmo, small_f)
        if cam.ortho:
            _scale_bar(draw, cam, x + pw - 16, y + ph - 16, pw, ph, small_f)
    for c in range(1, cols):
        draw.line([(c * pw, 0), (c * pw, ph * rows)], fill=(156, 163, 175), width=1)
    for r in range(1, rows):
        draw.line([(0, r * ph), (pw * cols, r * ph)], fill=(156, 163, 175), width=1)
    if legend:
        draw.line([(0, ph * rows), (pw * cols, ph * rows)], fill=(156, 163, 175), width=1)
        _footer(draw, objs, views, section, notes, pw * cols, fonts, dots, top=ph * rows)

    out = Path(out).expanduser()
    out.parent.mkdir(parents=True, exist_ok=True)
    grid.save(out)
    log(f"wrote {out}")
    return {"path": str(out.resolve()), "cameras": [c.arg() for c in cams]}


def look(spec_path, out) -> dict:
    path = Path(spec_path).expanduser()
    if not path.is_file():
        raise UserError(f"spec not found: {spec_path}")
    try:
        spec = json.loads(path.read_text())
    except json.JSONDecodeError as e:
        raise UserError(f"spec is not valid JSON: {e}") from e
    objs = load_objects(spec.get("objects") or [])
    section = _section(spec.get("section"))
    return render(
        objs,
        _views(spec.get("views"), section),
        out,
        size=spec.get("size") or [1200, 1200],
        section=section,
        legend=spec.get("legend", True),
        markers=spec.get("markers"),
    )
