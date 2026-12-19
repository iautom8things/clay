"""Dimensioned layout sheets. Coordinates are mm, with positive Y drawn upward."""

import json
import math
import re
import textwrap
import unicodedata
from pathlib import Path

from clay_py.events import UserError

WIDTH = 1200
MAX_HEIGHT = 2400
MARGIN = 48
FONT = 40
ROLES = {"body": "#344454", "pocket": "#2675a5", "held": "#34806b", "axis": "#667580"}
TYPES = {"rect", "circle", "poly", "line", "grid", "sweep"}


def _object(value, where):
    if not isinstance(value, dict):
        raise UserError(f"{where} must be an object.")
    return value


def _number(value, where, positive=False, unit="mm"):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or (isinstance(value, float) and not math.isfinite(value)):
        raise UserError(f"{where} must be a finite number in {unit}.")
    if abs(value) > 10000 or (positive and value <= 0):
        raise UserError(f"{where} must be {'positive and ' if positive else ''}within 10000 {unit}.")
    return float(value)


def _point(value, where, positive=False):
    if not isinstance(value, list) or len(value) != 2:
        raise UserError(f"{where} must be [x, y].")
    return [_number(v, where, positive) for v in value]


def _text(value, where, required=False):
    if value is None and not required:
        return ""
    if not isinstance(value, str) or (required and not value.strip()):
        raise UserError(f"{where} must be nonempty text.")
    if len(value) > 80 or any(unicodedata.category(c).startswith("C") or c in "\n\r\u2028\u2029" for c in value):
        raise UserError(f"{where} must be one line of at most 80 characters, with no control characters.")
    return value.strip()


def _points(value, where):
    if not isinstance(value, list) or not 2 <= len(value) <= 256:
        raise UserError(f"{where} needs 2 to 256 points.")
    return [_point(p, where) for p in value]


def _array(value, where, limit):
    if not isinstance(value, list) or len(value) > limit:
        raise UserError(f"{where} must be a list of at most {limit} items.")
    return value


def _keys(value, allowed, where):
    extra = set(value) - set(allowed)
    if extra:
        raise UserError(f"Remove {', '.join(sorted(extra))} from {where}. Sheets choose their own project output path.")


def _placement(raw, index, where):
    origin = raw.get("origin", [0, 0, 0])
    if not isinstance(origin, list) or len(origin) != 3:
        raise UserError(f"{where}.origin must be [x, y, z].")
    origin = [_number(v, f"{where}.origin") for v in origin]
    plane = raw.get("plane", {"u": [1, 0, 0], "v": [0, 1, 0] if index == 0 else [0, 0, 1]})
    _object(plane, f"{where}.plane")
    _keys(plane, {"u", "v"}, f"{where}.plane")
    vectors = []
    for key in ["u", "v"]:
        values = plane.get(key)
        if not isinstance(values, list) or len(values) != 3:
            raise UserError(f"{where}.plane.{key} must have three unit-vector components.")
        vector = [_number(v, f"{where}.plane.{key}") for v in values]
        if abs(math.hypot(*vector) - 1) > 1e-6:
            raise UserError(f"{where}.plane.{key} must be a unit vector.")
        vectors.append(vector)
    if abs(sum(a * b for a, b in zip(*vectors))) > 1e-6:
        raise UserError(f"{where}.plane axes must be perpendicular.")
    return {"origin": origin, "plane": dict(zip(["u", "v"], vectors))}


def validate(spec):
    _object(spec, "Sheet")
    _keys(spec, {"title", "views"}, "the sheet")
    title = _text(spec.get("title"), "title", True)
    views = _array(spec.get("views"), "views", 4)
    if not views:
        raise UserError("Give the sheet 1 to 4 views, such as Plan and Side.")
    count = cells = dims_count = 0
    result = []
    for i, raw in enumerate(views):
        where = f"views[{i}]"
        _object(raw, where)
        _keys(raw, {"name", "shapes", "dims", "plane", "origin"}, where)
        name = _text(raw.get("name", f"View {i + 1}"), f"{where}.name", True)
        placement = _placement(raw, i, where)
        shapes = _array(raw.get("shapes"), f"{where}.shapes", 400)
        if not shapes:
            raise UserError(f"{where} needs at least one shape.")
        count += len(shapes)
        if count > 400:
            raise UserError("Use at most 400 shapes across all views.")
        normalized = []
        for j, item in enumerate(shapes):
            w = f"{where}.shapes[{j}]"
            _object(item, w)
            kind = item.get("type")
            if not isinstance(kind, str) or kind not in TYPES:
                raise UserError(f"{w}.type must be rect, circle, poly, line, grid or sweep.")
            role = item.get("role", "body")
            if not isinstance(role, str) or role not in ROLES:
                raise UserError(f"{w}.role must be body, pocket, held or axis.")
            shape = {"type": kind, "role": role, "label": _text(item.get("label"), f"{w}.label")}
            allowed = {"type", "role", "label"}
            if kind in {"rect", "circle", "grid"}:
                shape["at"] = _point(item.get("at"), f"{w}.at")
                allowed.add("at")
            if kind == "rect":
                shape["size"] = _point(item.get("size"), f"{w}.size", True)
                allowed.add("size")
            elif kind == "circle":
                shape["d"] = _number(item.get("d"), f"{w}.d", True)
                allowed.add("d")
            elif kind == "poly":
                shape["points"] = _points(item.get("points"), f"{w}.points")
                closed = item.get("closed", True)
                if not isinstance(closed, bool):
                    raise UserError(f"{w}.closed must be true or false.")
                shape["closed"] = closed
                allowed |= {"points", "closed"}
            elif kind == "line":
                shape["from"] = _point(item.get("from"), f"{w}.from")
                shape["to"] = _point(item.get("to"), f"{w}.to")
                allowed |= {"from", "to"}
            elif kind == "grid":
                n = item.get("count")
                if not isinstance(n, list) or len(n) != 2 or any(type(v) is not int or v < 1 or v > 400 for v in n):
                    raise UserError(f"{w}.count needs two positive whole numbers, each at most 400.")
                cells += n[0] * n[1]
                if cells > 1600:
                    raise UserError("Use at most 1600 grid cells per sheet; split larger layouts into several sheets.")
                shape["count"] = n
                shape["pitch"] = _point(item.get("pitch"), f"{w}.pitch")
                if any(pitch < 0 or (count > 1 and pitch == 0) for pitch, count in zip(shape["pitch"], n)):
                    raise UserError(f"{w}.pitch must be positive on a repeated axis, or zero on a one-cell axis.")
                if ("d" in item) == ("size" in item):
                    raise UserError(f"{w} needs either d or size, not both.")
                key = "d" if "d" in item else "size"
                shape[key] = _number(item[key], f"{w}.d", True) if key == "d" else _point(item[key], f"{w}.size", True)
                allowed |= {"count", "pitch", "d", "size"}
            elif kind == "sweep":
                shape["outline"] = _points(item.get("outline"), f"{w}.outline")
                if ("pivot" in item) == ("along" in item):
                    raise UserError(f"{w} needs either pivot with angle, or along.")
                if "pivot" in item:
                    shape["pivot"] = _point(item["pivot"], f"{w}.pivot")
                    angles = item.get("angle")
                    if not isinstance(angles, list) or len(angles) != 2:
                        raise UserError(f"{w}.angle needs [start, end] in degrees.")
                    shape["angle"] = [_number(a, f"{w}.angle", unit="degrees") for a in angles]
                    if any(abs(a) > 360 for a in shape["angle"]) or not 0 < abs(shape["angle"][1] - shape["angle"][0]) <= 360:
                        raise UserError(f"{w}.angle needs two different angles spanning at most 360 degrees.")
                    shape["radius"] = max(math.dist(p, shape["pivot"]) for p in shape["outline"])
                    if shape["radius"] == 0:
                        raise UserError(f"{w}.outline must extend beyond its pivot.")
                    allowed |= {"pivot", "angle"}
                else:
                    shape["along"] = _point(item["along"], f"{w}.along")
                    if math.hypot(*shape["along"]) == 0:
                        raise UserError(f"{w}.along must move the outline.")
                    if "angle" in item:
                        raise UserError(f"{w}.angle only works with pivot.")
                    allowed.add("along")
                allowed.add("outline")
            _keys(item, allowed, w)
            normalized.append(shape)
        dims = []
        for j, dim in enumerate(_array(raw.get("dims", []), f"{where}.dims", 100)):
            w = f"{where}.dims[{j}]"
            _object(dim, w)
            _keys(dim, {"from", "to", "offset", "label"}, w)
            a, b = _point(dim.get("from"), f"{w}.from"), _point(dim.get("to"), f"{w}.to")
            if math.dist(a, b) == 0:
                raise UserError(f"{w} needs two different endpoints.")
            dims.append({"from": a, "to": b, "offset": _number(dim.get("offset", 0), f"{w}.offset"), "label": _text(dim.get("label"), f"{w}.label")})
        dims_count += len(dims)
        if dims_count > 100:
            raise UserError("Use at most 100 dimensions per sheet.")
        result.append({"name": name, "shapes": normalized, "dims": dims, **placement})
    return {"title": title, "views": result}


def _mm(value):
    return f"{value:.2f}".rstrip("0").rstrip(".") + " mm"


def _dim_label(label, length):
    label = " ".join(label.split())
    match = re.fullmatch(r"(?:(?P<name>[^\d]*?[^\W\d_])[\s=:,;/·-]+)?\(?\s*[ØR]?\s*(?P<value>[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?)\s*(?:mm)?\s*\)?", label)
    if match and f"{float(match.group('value')):.2f}" == f"{length:.2f}":
        name = (match.group("name") or "").strip(" ,;:/·-=()")
        return "" if name in {"Ø", "R"} else name
    return label


def _pose(shape, fraction):
    if "along" in shape:
        dx, dy = shape["along"]
        return [(x + fraction * dx, y + fraction * dy) for x, y in shape["outline"]]
    angle = math.radians(shape["angle"][0] + fraction * (shape["angle"][1] - shape["angle"][0]))
    px, py = shape["pivot"]
    c, s = math.cos(angle), math.sin(angle)
    return [(px + c * (x - px) - s * (y - py), py + s * (x - px) + c * (y - py)) for x, y in shape["outline"]]


def _bounds(view):
    points = []
    for shape in view["shapes"]:
        kind = shape["type"]
        if kind == "line":
            points += [shape["from"], shape["to"]]
        elif kind == "poly":
            points += shape["points"]
        elif kind == "sweep":
            for f in [0, 1 / 3, 2 / 3, 1]:
                points += _pose(shape, f)
            if "pivot" in shape:
                x, y = shape["pivot"]
                for px, py in shape["outline"]:
                    r = math.dist((px, py), (x, y))
                    base = math.atan2(py - y, px - x)
                    lo, hi = sorted(base + math.radians(a) for a in shape["angle"])
                    angles = [lo, hi] + [k * math.pi / 2 for k in range(math.ceil(lo / (math.pi / 2)), math.floor(hi / (math.pi / 2)) + 1)]
                    points += [(x + r * math.cos(a), y + r * math.sin(a)) for a in angles]
        else:
            x, y = shape["at"]
            if kind == "grid":
                nx, ny = shape["count"]
                px, py = shape["pitch"]
                sx, sy = [shape["d"]] * 2 if "d" in shape else shape["size"]
                points += [(x - sx / 2, y - sy / 2), (x + (nx - 1) * px + sx / 2, y + (ny - 1) * py + sy / 2)]
            elif kind == "circle":
                r = shape["d"] / 2
                points += [(x - r, y - r), (x + r, y + r)]
            else:
                sx, sy = shape["size"]
                points += [(x, y), (x + sx, y + sy)]
    for dim in view["dims"]:
        a, b = dim["from"], dim["to"]
        d = math.dist(a, b)
        nx, ny = -(b[1] - a[1]) / d, (b[0] - a[0]) / d
        points += [(p[0] + nx * dim["offset"], p[1] + ny * dim["offset"]) for p in [a, b]]
    xs, ys = zip(*points)
    return min(xs), min(ys), max(xs), max(ys)


def _movement(shape):
    if "along" in shape:
        return _mm(math.hypot(*shape["along"]))
    a, b = shape["angle"]
    return f"{a:g}° to {b:g}°"


def _output(out, root):
    out = Path(out).absolute()
    if root is not None:
        supplied = Path(root).absolute()
        try:
            root = supplied.resolve(strict=True)
        except OSError as e:
            raise UserError("The sheet project must be an existing folder.") from e
        if not root.is_dir() or supplied.is_symlink():
            raise UserError("The sheet project must be a folder, not a symlink.")
        if out.is_relative_to(supplied):
            out = root / out.relative_to(supplied)
        if not out.resolve().is_relative_to(root):
            raise UserError("The sheet output must stay inside the project.")
        current = out
        while current != root:
            if current.is_symlink():
                raise UserError("The sheet output must use folders inside the project, not symlinks.")
            if current.parent == current:
                raise UserError("The sheet output must stay inside the project.")
            current = current.parent
    elif out.is_symlink():
        raise UserError("The sheet output must not be a symlink.")
    return out


def draw(spec, out, root=None):
    spec = validate(spec)
    out = _output(out, root)
    import matplotlib
    matplotlib.use("Agg")
    from matplotlib import pyplot as plt
    from matplotlib.patches import Circle, Polygon, Rectangle, FancyArrowPatch
    from matplotlib.font_manager import FontProperties
    from matplotlib.path import Path as PlotPath
    from matplotlib.transforms import Bbox

    dpi = 100
    fig = plt.figure(figsize=(WIDTH / dpi, MAX_HEIGHT / dpi), dpi=dpi, facecolor="white")
    try:
        ax = fig.add_axes((0, 0, 1, 1))
        renderer = fig.canvas.get_renderer()
        font = FontProperties(family="DejaVu Sans", size=FONT * 72 / dpi)
        bold = FontProperties(family="DejaVu Sans", size=FONT * 72 / dpi, weight="bold")

        def wrap(text, width, weight="normal"):
            columns = max(1, int(width / (FONT * 0.55)))
            while columns:
                lines = textwrap.wrap(text, width=columns, break_long_words=True)
                if all(renderer.get_text_width_height_descent(t, bold if weight == "bold" else font, False)[0] <= width for t in lines):
                    return lines
                columns -= 1
            raise UserError("A label cannot fit on the sheet. Use simpler text.")

        panels = []
        title_lines = wrap(spec["title"], WIDTH - 100, "bold")
        header = 42 + 54 * len(title_lines)
        reserved = header
        for view in spec["views"]:
            labels = []
            seen = set()
            for shape in view["shapes"]:
                label = shape["label"]
                if shape["type"] == "sweep":
                    label = f"{label or 'Movement'} · {_movement(shape)}"
                key = (shape["role"], shape["type"] == "sweep", label)
                if label and key not in seen:
                    seen.add(key)
                    labels.append((shape, wrap(label, (WIDTH - 160) / 2 - 45)))
            rows = [max(len(x[1]) for x in labels[i:i + 2]) for i in range(0, len(labels), 2)]
            legend_height = sum(n * 46 + 12 for n in rows)
            bounds = _bounds(view)
            if max(bounds[2] - bounds[0], bounds[3] - bounds[1]) > 20000:
                raise UserError("Keep each view within 20000 mm; reduce its grid count or pitch.")
            name_lines = wrap(view["name"], WIDTH - 100, "bold")
            panels.append((view, bounds, labels, rows, legend_height, name_lines))
            reserved += 20 + 50 * len(name_lines) + 2 * MARGIN + legend_height + 20
        if reserved > MAX_HEIGHT * 2 / 3:
            raise UserError("There are too many labels to fit legibly. Use shorter labels or split the sheet.")
        widths = [max(b[2] - b[0], 1) for _, b, *_ in panels]
        heights = [max(b[3] - b[1], 1) for _, b, *_ in panels]
        scale = min((WIDTH - 2 * MARGIN) / max(widths), (MAX_HEIGHT - reserved) / sum(heights))
        height = min(MAX_HEIGHT, math.ceil(reserved + scale * sum(heights)))
        height = max(height, 320)
        fig.set_size_inches(WIDTH / dpi, height / dpi)
        ax.set_xlim(0, WIDTH)
        ax.set_ylim(height, 0)
        ax.axis("off")
        dimensions = []
        stage_views = []
        top = 24
        for line in title_lines:
            ax.text(50, top, line, va="top", fontsize=FONT * 72 / dpi, color=ROLES["body"], weight="bold", parse_math=False)
            top += 54
        top = header

        for vi, (view, bounds, labels, rows, legend_height, name_lines) in enumerate(panels):
            xmin, ymin, xmax, ymax = bounds
            drawing_height = max(ymax - ymin, 1) * scale
            left = (WIDTH - (xmax - xmin) * scale) / 2
            drawing_top = top + 20 + 50 * len(name_lines) + MARGIN
            drawing_bottom = drawing_top + drawing_height
            occupied = []
            leaders = []
            def xy(p):
                return left + (p[0] - xmin) * scale, drawing_top + (ymax - p[1]) * scale
            # Keep the PNG's measured label layout and exact pixel-to-mm mapping.
            body = [s for s in view["shapes"] if s["role"] == "body" and s["type"] != "sweep"]
            stage_views.append({
                **view,
                "bounds": list(bounds),
                "body_bounds": list(_bounds({"shapes": body, "dims": []})) if body else None,
                "crop": [0, drawing_top - MARGIN, WIDTH, drawing_height + 2 * MARGIN],
                "pixel_origin": list(xy([0, 0])),
                "annotations": [],
            })
            dimension_geometry = []
            for dim in view["dims"]:
                a, b = dim["from"], dim["to"]
                length = math.dist(a, b)
                normal = [-(b[1] - a[1]) / length, (b[0] - a[0]) / length]
                ends = [[p[k] + normal[k] * dim["offset"] for k in [0, 1]] for p in [a, b]]
                dimension_geometry.append((length, ends, xy(ends[0]), xy(ends[1])))
            dimension_spans = [(start, end) for _, _, start, end in dimension_geometry]
            def label(text, point, gid, color=ROLES["body"], clear_span=None, leader_to=None, own_span=None):
                lines = wrap(text, WIDTH - 80)
                w = max(renderer.get_text_width_height_descent(t, font, False)[0] for t in lines) + 16
                h = len(lines) * 46 + 8
                choices = [point]
                if clear_span:
                    a, b = clear_span
                    choices.append((a[0] - (point[0] - b[0]), a[1] - (point[1] - b[1])))
                step = h + 12
                for offset in [0, -step, step, -2 * step, 2 * step, -3 * step, 3 * step]:
                    for x, y in choices:
                        cx = min(max(x, w / 2 + 20), WIDTH - w / 2 - 20)
                        cy = min(max(y + offset, drawing_top - MARGIN + h / 2), drawing_bottom + MARGIN - h / 2)
                        box = (cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2)
                        if clear_span:
                            spans = []
                            for a, b in dimension_spans:
                                span = (min(a[0], b[0]) - 4, min(a[1], b[1]) - 4, max(a[0], b[0]) + 4, max(a[1], b[1]) + 4)
                                spans.append(span)
                            if any(box[0] < span[2] and box[2] > span[0] and box[1] < span[3] and box[3] > span[1] for span in spans):
                                continue
                        anchor = leader_to or (x, y)
                        path = PlotPath([anchor, (cx, cy)]) if abs(cx - anchor[0]) + abs(cy - anchor[1]) > 12 else None
                        if path and any(path.intersects_bbox(Bbox.from_extents(*b)) for b in occupied):
                            continue
                        if path and any(path.intersects_bbox(Bbox.from_extents(min(a[0], b[0]) - 1, min(a[1], b[1]) - 1, max(a[0], b[0]) + 1, max(a[1], b[1]) + 1)) for a, b in dimension_spans if (a, b) != own_span):
                            continue
                        if any(leader.intersects_bbox(Bbox.from_extents(*box)) for leader in leaders):
                            continue
                        if not any(box[0] < b[2] + 8 and box[2] > b[0] - 8 and box[1] < b[3] + 8 and box[3] > b[1] - 8 for b in occupied):
                            occupied.append(box)
                            stage_views[-1]["annotations"].append({"text": text, "lines": lines, "color": color, "box": list(box), "point": [cx, cy]})
                            artist = ax.text(cx, cy, "\n".join(lines), ha="center", va="center", fontsize=FONT * 72 / dpi, color=color, parse_math=False, bbox={"facecolor": "white", "edgecolor": "none", "pad": 0.1})
                            artist.set_gid(gid)
                            if path:
                                leaders.append(path)
                                leader, = ax.plot([anchor[0], cx], [anchor[1], cy], color=color, linewidth=0.7)
                                leader.set_gid(f"leader:{gid}")
                            return
                raise UserError(f'Dimension labels overlap: "{text}" in {view["name"]} has no clear spot. Move that one, or drop it.')
            def polygon(points, color, alpha=1, closed=True, held=False):
                patch = Polygon([xy(p) for p in points], closed=closed, facecolor=color if closed else "none", edgecolor=color, linewidth=1.7, linestyle="--" if held else "-." if role == "axis" else "-")
                if closed:
                    patch.set_facecolor(matplotlib.colors.to_rgba(color, 0.06 * alpha))
                patch.set_edgecolor(matplotlib.colors.to_rgba(color, alpha))
                if role == "pocket": patch.set_hatch("//")
                ax.add_patch(patch)
            for line_index, name in enumerate(name_lines):
                ax.text(50, top + 8 + line_index * 50, name, va="top", fontsize=FONT * 72 / dpi, color=ROLES["body"], weight="bold", parse_math=False)
            for si, shape in enumerate(view["shapes"]):
                kind, role = shape["type"], shape["role"]
                color = "#bd582d" if kind == "sweep" and "pivot" in shape else ROLES[role]
                if kind in {"rect", "circle", "grid"}:
                    nx, ny = shape.get("count", [1, 1])
                    px, py = shape.get("pitch", [0, 0])
                    for ix in range(nx):
                        for iy in range(ny):
                            at = [shape["at"][0] + ix * px, shape["at"][1] + iy * py]
                            if "d" in shape:
                                patch = Circle(xy(at), shape["d"] * scale / 2)
                            else:
                                sx, sy = shape["size"]
                                if kind == "grid":
                                    at = [at[0] - sx / 2, at[1] - sy / 2]
                                patch = Rectangle(xy([at[0], at[1] + sy]), sx * scale, sy * scale)
                            patch.set_edgecolor(color)
                            patch.set_facecolor(matplotlib.colors.to_rgba(color, 0.06))
                            patch.set_linewidth(1.7)
                            if role == "pocket": patch.set_hatch("//")
                            if role == "held": patch.set_linestyle("--")
                            if role == "axis": patch.set_linestyle("-.")
                            patch.set_gid(f"shape:{vi}:{si}")
                            ax.add_patch(patch)
                elif kind == "line":
                    a, b = xy(shape["from"]), xy(shape["to"])
                    ax.plot([a[0], b[0]], [a[1], b[1]], color=color, linewidth=1.5, linestyle="-." if role == "axis" else "-")
                elif kind == "poly":
                    polygon(shape["points"], color, closed=shape["closed"], held=role == "held")
                else:
                    for f, alpha in [(1 / 3, 0.18), (2 / 3, 0.24), (1, 0.45), (0, 1)]:
                        polygon(_pose(shape, f), color, alpha, held=role == "held")
                    if "pivot" in shape:
                        pivot = shape["pivot"]
                        far = max(shape["outline"], key=lambda p: math.dist(p, pivot))
                        angle = math.atan2(far[1] - pivot[1], far[0] - pivot[0])
                        angles = [angle + math.radians(shape["angle"][0] + i / 90 * (shape["angle"][1] - shape["angle"][0])) for i in range(91)]
                        points = [[pivot[0] + shape["radius"] * math.cos(a), pivot[1] + shape["radius"] * math.sin(a)] for a in angles]
                        pxs, pys = zip(*(xy(p) for p in points))
                        line, = ax.plot(pxs, pys, color=color, linewidth=2, linestyle="--")
                        line.set_gid(f"sweep:{vi}:{si}")
                        a, b = xy(points[-3]), xy(points[-1])
                        pivot_xy = xy(pivot)
                        dot = Circle(pivot_xy, 5, facecolor=color)
                        dot.set_gid(f"pivot:{vi}:{si}")
                        ax.add_patch(dot)
                        mid = angles[len(angles) // 2]
                        text_at = xy([pivot[0] + (shape["radius"] + 6) * math.cos(mid), pivot[1] + (shape["radius"] + 6) * math.sin(mid)])
                    else:
                        a_mm = [sum(p[k] for p in shape["outline"]) / len(shape["outline"]) for k in [0, 1]]
                        b_mm = [a_mm[k] + shape["along"][k] for k in [0, 1]]
                        a, b = xy(a_mm), xy(b_mm)
                        line, = ax.plot([a[0], b[0]], [a[1], b[1]], color=color, linestyle="--", linewidth=2)
                        line.set_gid(f"sweep:{vi}:{si}")
                        text_at = ((a[0] + b[0]) / 2 + 45, (a[1] + b[1]) / 2)
                        dimensions.append(_movement(shape))
                    arrow = FancyArrowPatch(a, b, arrowstyle="-|>", mutation_scale=18, color=color, linewidth=1.5, shrinkA=0, shrinkB=0)
                    arrow.set_gid(f"sweep-arrow:{vi}:{si}")
                    ax.add_patch(arrow)
                    label(_movement(shape), text_at, f"movement:{vi}:{si}", color)
            for di, dim in enumerate(view["dims"]):
                a, b = dim["from"], dim["to"]
                length, ends, start, end = dimension_geometry[di]
                for source, target in zip([a, b], ends):
                    aa, bb = xy(source), xy(target)
                    ax.plot([aa[0], bb[0]], [aa[1], bb[1]], color="#7e8c98", linewidth=0.8)
                arrow = FancyArrowPatch(start, end, arrowstyle="<->", mutation_scale=min(16, max(4, math.dist(start, end) / 2)), color=ROLES["body"], linewidth=1, shrinkA=0, shrinkB=0)
                arrow.set_gid(f"dimension-arrow:{vi}:{di}")
                ax.add_patch(arrow)
                measured = _mm(length)
                dimensions.append(measured)
                name = _dim_label(dim["label"], length)
                text = measured + (f" · {name}" if name else "")
                point = ((start[0] + end[0]) / 2, (start[1] + end[1]) / 2)
                leader_to = point
                text_width = renderer.get_text_width_height_descent(text, font, False)[0] + 16
                clear_span = None
                distance = math.dist(start, end)
                ux, uy = (end[0] - start[0]) / distance, (end[1] - start[1]) / distance
                text_height = len(wrap(text, WIDTH - 80)) * 46 + 8
                if abs(ux) * text_width + abs(uy) * (text_height + 24) > distance:
                    shift = abs(ux) * text_width / 2 + abs(uy) * 27 + 20
                    point = (end[0] + ux * shift, end[1] + uy * shift)
                    clear_span = (start, end)
                label(text, point, f"dimension:{vi}:{di}", clear_span=clear_span, leader_to=leader_to, own_span=(start, end))
            y = drawing_bottom + MARGIN
            index = 0
            for row_height in rows:
                for column in range(2):
                    if index >= len(labels): break
                    shape, lines = labels[index]
                    x = 60 + column * (WIDTH - 120) / 2
                    color = "#bd582d" if shape["type"] == "sweep" and "pivot" in shape else ROLES[shape["role"]]
                    ax.plot([x, x + 24], [y + 22, y + 22], color=color, linewidth=3)
                    ax.text(x + 38, y, "\n".join(lines), va="top", fontsize=FONT * 72 / dpi, color=ROLES["body"], parse_math=False)
                    index += 1
                y += row_height * 46 + 12
            top = y + 20
            ax.plot([50, WIDTH - 50], [top - 12, top - 12], color="#e3e8ec", linewidth=1)
        out.parent.mkdir(parents=True, exist_ok=True)
        fig.savefig(out, dpi=dpi, facecolor="white")
        return {"path": str(out), "width": WIDTH, "height": height, "dims": dimensions, "scale_px_per_mm": scale, "sheet": {"version": 1, "title": spec["title"], "scale_px_per_mm": scale, "views": stage_views}}
    finally:
        plt.close(fig)


def sheet(spec_file, out, root=None):
    source = Path(spec_file)
    if source.stat().st_size > 2_000_000:
        raise UserError("Keep the sheet specification under 2 MB.")
    try:
        spec = json.loads(source.read_text())
    except RecursionError as e:
        raise UserError("The sheet JSON is nested too deeply. Use flat views, shapes and point lists.") from e
    except (ValueError, UnicodeError) as e:
        raise UserError("The sheet specification must be valid UTF-8 JSON.") from e
    return draw(spec, out, root)
