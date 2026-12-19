"""clay.drafting_sheets: real render, measured geometry, bounded input and CLI."""

import json
import math
import os
from pathlib import Path
import subprocess
import sys
import time

import pytest
from PIL import Image

from clay_py.drawing import MARGIN, ROLES, draw
from clay_py.events import UserError


@pytest.fixture
def example():
    return {
        "title": "6-vial case, closed",
        "views": [
            {"name": "Plan", "shapes": [
                {"type": "rect", "at": [0, 0], "size": [66, 44], "label": "Base"},
                {"type": "grid", "at": [12, 12], "count": [3, 2], "pitch": [21, 20], "d": 17.4, "role": "pocket", "label": "Pockets"},
                {"type": "line", "from": [0, 46], "to": [66, 46], "role": "axis", "label": "Hinge axis"}],
             "dims": [{"from": [0, 0], "to": [66, 0], "offset": -6}, {"from": [12, 12], "to": [33, 12], "offset": -3}]},
            {"name": "Side", "shapes": [
                {"type": "rect", "at": [0, 0], "size": [44, 42], "label": "Base"},
                {"type": "circle", "at": [46, 42], "d": 4, "role": "axis", "label": "Hinge"},
                {"type": "sweep", "pivot": [46, 42], "outline": [[0, 42], [44, 42], [44, 50], [0, 50]], "angle": [0, 180], "label": "Lid"},
                {"type": "sweep", "along": [0, 45], "outline": [[12, 2], [29, 2], [29, 42], [12, 42]], "role": "held", "label": "Vial lifts out"}],
             "dims": [{"from": [0, 0], "to": [0, 42], "offset": -6}]},
        ],
    }


@pytest.fixture
def painted(monkeypatch):
    from matplotlib.figure import Figure
    original = Figure.savefig
    result = {}

    def save(fig, *args, **kwargs):
        from matplotlib.patches import Polygon, FancyArrowPatch
        original(fig, *args, **kwargs)
        artists = [a for ax in fig.axes for a in [*ax.lines, *ax.patches, *ax.texts]]
        result.update({a.get_gid(): a for a in artists if a.get_gid()})
        result["patches"] = [p for ax in fig.axes for p in ax.patches]
        result["polygons"] = [p for p in result["patches"] if isinstance(p, Polygon)]
        result["arrows"] = [p for p in result["patches"] if isinstance(p, FancyArrowPatch)]
        result["texts"] = [t for ax in fig.axes for t in ax.texts]
        result["lines"] = [p for ax in fig.axes for p in ax.lines]
        result["text_boxes"] = [t.get_window_extent(fig.canvas.get_renderer()) for ax in fig.axes for t in ax.texts]
        result["renderer"] = fig.canvas.get_renderer()
    monkeypatch.setattr(Figure, "savefig", save)
    return result


def test_contract_all_shapes_and_roles_at_shared_scale(example, tmp_path, painted):
    example["views"][0]["shapes"].append({"type": "poly", "points": [[70, 0], [75, 0], [75, 10]], "closed": False, "role": "held"})
    example["views"][0]["shapes"].append({"type": "grid", "at": [80, 0], "count": [2, 2], "pitch": [4, 4], "size": [2, 3]})
    result = draw(example, tmp_path / "sheet.png")
    with Image.open(result["path"]) as image:
        assert image.size == (1200, result["height"])
        assert image.height <= 2400
    scale = result["scale_px_per_mm"]
    assert painted["shape:0:0"].get_width() / 66 == pytest.approx(scale)
    assert painted["shape:1:0"].get_width() / 44 == pytest.approx(scale)
    assert painted["shape:0:1"].get_hatch() == "//"
    assert painted["shape:1:1"].get_linestyle() == "-."
    circles = [p for p in painted["patches"] if p.get_gid() == "shape:0:1"]
    boxes = [p for p in painted["patches"] if p.get_gid() == "shape:0:4"]
    assert len(circles) == 6
    assert len(boxes) == 4
    assert all(p.radius / scale == pytest.approx(17.4 / 2) for p in circles)
    xs = sorted(set(p.center[0] for p in circles))
    ys = sorted(set(p.center[1] for p in circles))
    assert [(b - a) / scale for a, b in zip(xs, xs[1:])] == pytest.approx([21, 21])
    assert (ys[1] - ys[0]) / scale == pytest.approx(20)
    body = painted["shape:0:0"]
    assert (min(xs), min(ys)) == pytest.approx((body.get_x() + 12 * scale, body.get_y() + 12 * scale))
    assert min(p.get_x() + p.get_width() / 2 for p in boxes) == pytest.approx(body.get_x() + 80 * scale)
    assert max(p.get_y() + p.get_height() / 2 for p in boxes) == pytest.approx(body.get_y() + 44 * scale)
    assert all(p.get_width() / scale == pytest.approx(2) and p.get_height() / scale == pytest.approx(3) for p in boxes)
    from matplotlib.patches import Polygon
    outlines = [p for p in painted["patches"] if isinstance(p, Polygon)]
    assert len([p for p in outlines if not p.get_closed()]) == 1
    axis, = [line for line in painted["lines"] if line.get_linestyle() == "-."]
    assert (max(axis.get_xdata()) - min(axis.get_xdata())) / scale == pytest.approx(66)
    assert {"66 mm", "21 mm", "42 mm", "45 mm"} <= set(result["dims"])


def test_numbers_are_measured_from_actual_drawn_dimensions_and_sweeps(tmp_path, painted):
    spec = {"title": "Measured", "views": [{"shapes": [
        {"type": "sweep", "pivot": [0, 0], "angle": [0, 90], "outline": [[0, 0], [46, 0], [40, 4]]},
        {"type": "sweep", "along": [0, 45], "outline": [[0, 0], [2, 0], [2, 6], [0, 6]], "role": "held"}],
        "dims": [{"from": [0, 0], "to": [66, 0], "offset": -6}]}]}
    result = draw(spec, tmp_path / "measured.png")
    assert painted["dimension:0:0"].get_text() == "66 mm"
    assert painted["movement:0:0"].get_text() == "0° to 90°"
    assert painted["movement:0:1"].get_text() == "45 mm"
    assert result["dims"] == ["45 mm", "66 mm"]


def test_readable_on_a_phone_labels_do_not_clip_or_overlap(example, tmp_path, painted):
    result = draw(example, tmp_path / "phone.png")
    boxes = painted["text_boxes"]
    assert all(b.x0 >= 0 and b.y0 >= 0 and b.x1 <= 1200 and b.y1 <= result["height"] for b in boxes)
    moving_and_dims = [a for key, a in painted.items() if key.startswith(("movement:", "dimension:"))]
    renderer = painted["renderer"]
    labels = [a.get_window_extent(renderer) for a in moving_and_dims]
    assert all(not a.overlaps(b) for i, a in enumerate(labels) for b in labels[i + 1:])
    assert min(a.get_fontsize() / 72 * 100 * (350 / 1200) for a in moving_and_dims) >= 11


def test_contract_accepts_four_views_and_four_hundred_shapes(tmp_path, painted):
    shape = {"type": "rect", "at": [0, 0], "size": [10, 10]}
    spec = {"title": "Bounded", "views": [{"shapes": [shape] * 100} for _ in range(4)]}
    draw(spec, tmp_path / "bounded.png")
    assert len([p for p in painted["patches"] if (p.get_gid() or "").startswith("shape:")]) == 400


@pytest.mark.parametrize("bad, message", [
    ({"title": "Bad", "views": []}, "1 to 4"),
    ({"title": "Bad", "views": [{"shapes": []}]}, "one shape"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "blob"}]}]}, ".type"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "line", "from": [0, 0], "to": [1, 1]}] * 401}]}, "400"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "line", "from": [0, 0], "to": [1, 1]}] * n} for n in [200, 201]]}, "400"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "circle", "at": [0, 0], "d": True}]}]}, "finite"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "circle", "at": [0, 0], "d": -1}]}]}, "positive"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "rect", "at": [0, 0], "size": [1e200, 2]}]}]}, "10000"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "line", "from": [float("nan"), 0], "to": [1, 1]}]}]}, "finite"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "line", "from": [0, 0], "to": [float("inf"), 1]}]}]}, "finite"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "circle", "at": [0, 0], "d": 1, "role": "magic"}]}]}, ".role"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "sweep", "outline": [[0, 0], [1, 1]], "pivot": [0, 0], "along": [0, 10]}]}]}, "either"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "sweep", "outline": [[0, 0], [1, 1]], "pivot": [0, 0], "angle": [0, 900]}]}]}, "360"),
    ({"title": "Bad", "views": [{"shapes": [{"type": {}}]}]}, ".type"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "rect", "role": [], "at": [0, 0], "size": [1, 1]}]}]}, ".role"),
    ({"title": "Bad", "views": [{"shapes": [{"type": "circle", "at": [0, 0], "d": 10**400}]}]}, "10000"),
    ({"title": "Bad\u202e", "views": []}, "control"),
    ({"title": "Bad\nlabel", "views": []}, "one line"),
    ({"title": "x" * 81, "views": []}, "80"),
    ({"title": "Bad", "views": [], "out": "../outside.png"}, "output path"),
])
def test_contract_bad_specs_are_plain_errors_and_draw_nothing(tmp_path, bad, message):
    with pytest.raises(UserError, match=message):
        draw(bad, tmp_path / "bad.png")
    assert list(tmp_path.iterdir()) == []


def test_contract_long_literal_labels_stay_inside_the_picture(example, tmp_path, painted):
    example["views"][0]["shapes"][0]["label"] = "W" * 80
    example["views"][0]["shapes"][1]["label"] = r"Price $5; not $\\bad{math}$"
    result = draw(example, tmp_path / "literal.png")
    assert all(b.x0 >= 0 and b.x1 <= result["width"] for b in painted["text_boxes"])


def test_fast_cli_cold_process_needs_no_openscad(example, tmp_path):
    source = tmp_path / "spec.json"
    source.write_text(json.dumps(example))
    out = tmp_path / "sheet.png"
    empty_path = tmp_path / "empty-path"
    empty_path.mkdir()
    start = time.monotonic()
    run = subprocess.run([sys.executable, "-c", "from clay_py import main; main()", "sheet", "--spec", str(source), "--out", str(out), "--root", str(tmp_path)], env=dict(os.environ, PATH=str(empty_path)), capture_output=True, text=True, timeout=5)
    elapsed = time.monotonic() - start
    assert run.returncode == 0, run.stderr
    event = json.loads(run.stdout.splitlines()[-1])
    assert event["event"] == "done"
    assert event["width"] == 1200
    assert elapsed < 3, elapsed
    with Image.open(out) as image:
        assert image.size == (1200, event["height"])


def _arrow_points(arrow):
    from matplotlib.path import Path as MplPath
    path = arrow.get_path()
    return [tuple(v) for v, code in zip(path.vertices, path.codes) if code != MplPath.CLOSEPOLY]


def _arrow_head(arrow):
    from matplotlib.path import Path as MplPath
    head = []
    path = arrow.get_path()
    for vertex, code in zip(path.vertices, path.codes):
        if code == MplPath.MOVETO:
            head = []
        if code != MplPath.CLOSEPOLY:
            head.append(tuple(vertex))
    return head


def _rgb(hex_color):
    return tuple(int(hex_color[i:i + 2], 16) for i in (1, 3, 5))


def _ink(path, hex_color, tolerance=20):
    """Pixels of one role's colour in the real PNG, as (xs, ys)."""
    import numpy as np

    target = np.array(_rgb(hex_color), dtype=np.int16)
    with Image.open(path) as image:
        arr = np.asarray(image.convert("RGB"), dtype=np.int16)
    ys, xs = np.nonzero(np.all(np.abs(arr - target) <= tolerance, axis=2))
    return xs.tolist(), ys.tolist()


def test_the_png_shows_the_drawing_at_the_reported_scale(tmp_path):
    spec = {"title": "Pixels", "views": [{"shapes": [
        {"type": "rect", "at": [0, 0], "size": [100, 50], "role": "pocket"},
        {"type": "circle", "at": [50, 80], "d": 10, "role": "held"},
    ]}]}
    result = draw(spec, tmp_path / "pixels.png")
    scale = result["scale_px_per_mm"]

    xs, ys = _ink(result["path"], ROLES["pocket"])
    assert xs, "the pocket is not on the page"
    assert (max(xs) - min(xs)) / scale == pytest.approx(100, abs=1.5)
    assert (max(ys) - min(ys)) / scale == pytest.approx(50, abs=1.5)

    held_xs, held_ys = _ink(result["path"], ROLES["held"])
    assert held_xs, "the held circle is not on the page"
    # Positive Y is up: the circle sits above the rectangle by 80 - 25 mm.
    middle = (min(ys) + max(ys)) / 2
    assert (middle - (min(held_ys) + max(held_ys)) / 2) / scale == pytest.approx(55, abs=1.5)


@pytest.mark.parametrize("angle", [[0, 90], [0, -110], [30, 120]])
def test_sweep_poses_turn_with_the_arc_and_reach_the_end(tmp_path, painted, angle):
    pivot, outline = [10, 20], [[10, 20], [56, 20], [50, 24]]
    spec = {"title": "Sweep", "views": [{"shapes": [{"type": "sweep", "pivot": pivot, "angle": angle, "outline": outline}]}]}
    result = draw(spec, tmp_path / "sweep.png")
    scale = result["scale_px_per_mm"]
    px, py = painted["pivot:0:0"].center

    def expected(fraction):
        a = math.radians(angle[0] + fraction * (angle[1] - angle[0]))
        return [(px + scale * (math.cos(a) * (x - pivot[0]) - math.sin(a) * (y - pivot[1])),
                 py - scale * (math.sin(a) * (x - pivot[0]) + math.cos(a) * (y - pivot[1]))) for x, y in outline]

    drawn = [p.get_xy()[:len(outline)].tolist() for p in painted["polygons"]]
    for fraction in [1 / 3, 2 / 3, 1, 0]:
        want = expected(fraction)
        assert any(all(point == pytest.approx(w, abs=0.01) for point, w in zip(pose, want)) for pose in drawn), fraction

    xs, ys = painted["sweep:0:0"].get_data()
    start = math.radians(angle[0])
    assert (xs[0], ys[0]) == pytest.approx((px + 46 * scale * math.cos(start), py - 46 * scale * math.sin(start)))
    end = math.radians(angle[1])
    assert (xs[-1], ys[-1]) == pytest.approx((px + 46 * scale * math.cos(end), py - 46 * scale * math.sin(end)))

    # The arrowhead lands on the end of the arc.
    head = _arrow_head(painted["sweep-arrow:0:0"])
    assert min(math.dist(point, (xs[-1], ys[-1])) for point in head) < 3


def test_an_along_sweep_moves_its_ghosts_and_arrow_the_way_it_says(tmp_path, painted):
    spec = {"title": "Lift", "views": [{"shapes": [{"type": "sweep", "along": [0, 45], "outline": [[0, 0], [2, 0], [2, 6], [0, 6]], "role": "held"}]}]}
    result = draw(spec, tmp_path / "lift.png")
    scale = result["scale_px_per_mm"]
    feet = [p.get_xy()[:4, 1].max() for p in painted["polygons"]]
    assert feet[3] > feet[0] > feet[1] > feet[2], "pixel Y falls as the pose lifts"
    _, ys = painted["sweep:0:0"].get_data()
    assert ys[1] < ys[0], "the arrow should point up the sheet"
    head = _arrow_head(painted["sweep-arrow:0:0"])
    assert min(point[1] for point in head) < ys[0] - scale * 40


@pytest.mark.parametrize("to, reads", [([17.4, 0], "17.4 mm"), ([30, 40], "50 mm"), ([0.25, 0], "0.25 mm")])
def test_a_dim_reads_the_true_distance_for_fractions_and_diagonals(tmp_path, painted, to, reads):
    spec = {"title": "Dims", "views": [{"shapes": [{"type": "rect", "at": [0, 0], "size": [40, 40]}], "dims": [{"from": [0, 0], "to": to, "offset": -6}]}]}
    result = draw(spec, tmp_path / "dims.png")
    assert result["dims"] == [reads]
    assert painted["dimension:0:0"].get_text() == reads


def test_a_diagonal_along_sweep_reads_its_true_distance(tmp_path):
    spec = {"title": "Lift", "views": [{"shapes": [{"type": "sweep", "along": [30, 40], "outline": [[0, 0], [2, 0], [2, 6]]}]}]}
    assert draw(spec, tmp_path / "lift.png")["dims"] == ["50 mm"]


def test_the_drawn_dimension_line_is_as_long_as_its_number_and_on_the_offset_side(tmp_path, painted):
    spec = {"title": "Dims", "views": [{"shapes": [{"type": "rect", "at": [0, 0], "size": [66, 44]}], "dims": [{"from": [0, 0], "to": [66, 0], "offset": -6}]}]}
    result = draw(spec, tmp_path / "dims.png")
    scale = result["scale_px_per_mm"]
    points = _arrow_points(painted["dimension-arrow:0:0"])
    ax, bx = min(p[0] for p in points), max(p[0] for p in points)
    ay = (min(p[1] for p in points) + max(p[1] for p in points)) / 2
    assert (bx - ax) / scale == pytest.approx(66, abs=4 / scale)
    # A negative offset on a left-to-right dim falls below the rectangle's foot, which is larger pixel Y.
    assert ay - painted["shape:0:0"].get_y() == pytest.approx((44 + 6) * scale)


def test_five_real_views_are_refused_for_being_five(tmp_path):
    view = {"shapes": [{"type": "rect", "at": [0, 0], "size": [1, 1]}]}
    with pytest.raises(UserError, match=r"at most 4\b"):
        draw({"title": "Bad", "views": [view] * 5}, tmp_path / "bad.png")
    assert list(tmp_path.iterdir()) == []


def _with_text(where, text):
    shape = {"type": "rect", "at": [0, 0], "size": [1, 1]}
    view = {"shapes": [shape]}
    if where == "shape":
        shape["label"] = text
    elif where == "view":
        view["name"] = text
    else:
        view["dims"] = [{"from": [0, 0], "to": [1, 0], "label": text}]
    return {"title": "Bad", "views": [view]}


@pytest.mark.parametrize("where", ["shape", "view", "dim"])
@pytest.mark.parametrize("text", ["two\nlines", "tab\x00null", "bidi‮", "line sep", "para sep", "x" * 81])
def test_every_label_stays_one_short_clean_line(tmp_path, where, text):
    with pytest.raises(UserError, match="one line"):
        draw(_with_text(where, text), tmp_path / "bad.png")
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("where", ["title", "shape", "view", "dim"])
def test_a_dollar_sign_is_literal_everywhere(tmp_path, where):
    # The committed literal-label test covers the legend only.
    text = r"$\bad{math}$"
    spec = _with_text("shape" if where == "title" else where, text)
    if where == "title":
        spec["views"][0]["shapes"][0].pop("label")
        spec["title"] = text
    draw(spec, tmp_path / "dollar.png")


RECT = {"type": "rect", "at": [0, 0], "size": [1, 1]}


@pytest.mark.parametrize("shape, message", [
    ({"type": "grid", "at": [0, 0], "count": [401, 1], "pitch": [1, 1], "d": 1}, ".count"),
    ({"type": "grid", "at": [0, 0], "count": [41, 40], "pitch": [1, 1], "d": 1}, "1600"),
    ({"type": "grid", "at": [0, 0], "count": [2, 2], "pitch": [1, 1]}, "either d or size"),
    ({"type": "grid", "at": [0, 0], "count": [2, 2], "pitch": [1, 1], "d": 1, "size": [1, 1]}, "either d or size"),
    ({"type": "poly", "points": [[0, 0]] * 257}, "256"),
    ({"type": "poly", "points": [[0, 0], [1, 1]], "closed": "yes"}, ".closed"),
    ({"type": "rect", "at": [0], "size": [1, 1]}, r"\[x, y\]"),
    ({"type": "rect", "at": [0, 0], "size": [1, 1], "out": "x.png"}, "output path"),
    ({"type": "sweep", "outline": [[1, 1], [2, 2]], "pivot": [0, 0], "angle": [10, 10]}, "different angles"),
    ({"type": "sweep", "outline": [[0, 0], [0, 0]], "pivot": [0, 0], "angle": [0, 90]}, "beyond its pivot"),
    ({"type": "sweep", "outline": [[1, 1], [2, 2]], "along": [0, 0]}, "move the outline"),
    ({"type": "sweep", "outline": [[1, 1], [2, 2]], "along": [0, 1], "angle": [0, 90]}, "only works with pivot"),
])
def test_bad_shapes_are_plain_errors(tmp_path, shape, message):
    with pytest.raises(UserError, match=message):
        draw({"title": "Bad", "views": [{"shapes": [shape]}]}, tmp_path / "bad.png")
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("view, message", [
    ({"shapes": [RECT], "dims": [{"from": [1, 1], "to": [1, 1]}]}, "two different endpoints"),
    ({"shapes": [RECT], "dims": [{"from": [0, 0], "to": [1, 0], "out": "x"}]}, "output path"),
    ({"shapes": [RECT], "out": "x"}, "output path"),
    ({"shapes": [{"type": "rect", "at": [-9000, 0], "size": [9000, 1]}, {"type": "rect", "at": [9000, 0], "size": [9000, 1]}]}, "20000"),
])
def test_bad_views_are_plain_errors(tmp_path, view, message):
    with pytest.raises(UserError, match=message):
        draw({"title": "Bad", "views": [view]}, tmp_path / "bad.png")
    assert list(tmp_path.iterdir()) == []


def test_dims_are_limited_across_the_sheet(tmp_path):
    view = {"shapes": [RECT], "dims": [{"from": [0, 0], "to": [1, 0]}] * 30}
    with pytest.raises(UserError, match="at most 100 dimensions per sheet"):
        draw({"title": "Bad", "views": [view] * 4}, tmp_path / "bad.png")


def test_dimensions_that_share_a_midpoint_refuse_misleading_leaders(tmp_path):
    dims = [{"from": [0, 0], "to": [66, 0], "offset": -6}, {"from": [10, 0], "to": [56, 0], "offset": -6}, {"from": [20, 0], "to": [46, 0], "offset": -6}]
    with pytest.raises(UserError, match="Dimension labels overlap"):
        draw({"title": "Dims", "views": [{"shapes": [{"type": "rect", "at": [0, 0], "size": [66, 44]}], "dims": dims}]}, tmp_path / "dims.png")
    assert not (tmp_path / "dims.png").exists()


@pytest.mark.parametrize("view", [
    {"shapes": [{"type": "sweep", "along": [0, 200], "outline": [[0, 0], [20, 0], [20, 6]]}]},
    {"shapes": [RECT, {"type": "grid", "at": [0, 0], "count": [20, 1], "pitch": [50, 1], "d": 5}]},
    {"shapes": [{"type": "rect", "at": [0, 0], "size": [20, 20]}], "dims": [{"from": [0, 0], "to": [20, 0], "offset": -300}]},
])
def test_everything_drawn_stays_on_the_page(tmp_path, painted, view):
    result = draw({"title": "Bounds", "views": [view]}, tmp_path / "bounds.png")
    points = [tuple(xy) for p in painted["polygons"] for xy in p.get_xy()]
    points += [xy for a in painted["arrows"] for xy in _arrow_points(a)]
    from matplotlib.patches import Circle
    for key, artist in list(painted.items()):
        if isinstance(artist, Circle):
            points.append(artist.center)
    assert all(0 <= x <= result["width"] and 0 <= y <= result["height"] for x, y in points)


def test_held_is_dashed_and_a_pocket_polygon_is_hatched(tmp_path, painted):
    spec = {"title": "Roles", "views": [{"shapes": [
        {"type": "rect", "at": [0, 0], "size": [10, 10], "role": "held"},
        {"type": "poly", "points": [[20, 0], [30, 0], [30, 10]], "role": "pocket"},
        {"type": "sweep", "along": [0, 5], "outline": [[40, 0], [45, 0], [45, 5]], "role": "held"},
    ]}]}
    draw(spec, tmp_path / "roles.png")
    assert painted["shape:0:0"].get_linestyle() == "--"
    assert painted["polygons"][0].get_hatch() == "//"
    assert all(p.get_linestyle() == "--" for p in painted["polygons"][1:])


def _cli(tmp_path, *args, **env):
    run = subprocess.run([sys.executable, "-c", "from clay_py import main; main()", *args],
                         env=dict(os.environ, **env), capture_output=True, text=True, timeout=60)
    return run, json.loads(run.stdout.splitlines()[-1]) if run.stdout.strip() else None


@pytest.fixture
def small_spec(tmp_path):
    source = tmp_path / "spec.json"
    source.write_text(json.dumps({"title": "T", "views": [{"shapes": [RECT]}]}))
    return source


def test_cli_passes_root_so_the_output_guard_runs(tmp_path, small_spec):
    root, outside = tmp_path / "project", tmp_path / "outside"
    root.mkdir()
    outside.mkdir()
    _, event = _cli(tmp_path, "sheet", "--spec", str(small_spec), "--out", str(outside / "bad.png"), "--root", str(root))
    assert event["event"] == "error" and "inside the project" in event["message"]
    assert list(outside.iterdir()) == []


def test_cli_follows_a_symlinked_ancestor_of_the_root_like_macos_var(tmp_path, small_spec):
    real = tmp_path / "real"
    (real / "project").mkdir(parents=True)
    (tmp_path / "alias").symlink_to(real, target_is_directory=True)
    root = tmp_path / "alias" / "project"
    _, event = _cli(tmp_path, "sheet", "--spec", str(small_spec), "--out", str(root / "sheet.png"), "--root", str(root))
    assert event["event"] == "done"
    assert (real / "project" / "sheet.png").exists()


def test_cli_refuses_a_symlink_root_and_a_missing_root(tmp_path, small_spec):
    real = tmp_path / "real"
    real.mkdir()
    (tmp_path / "link").symlink_to(real, target_is_directory=True)
    for root, message in [(tmp_path / "link", "not a symlink"), (tmp_path / "missing", "existing folder")]:
        _, event = _cli(tmp_path, "sheet", "--spec", str(small_spec), "--out", str(root / "s.png"), "--root", str(root))
        assert event["event"] == "error" and message in event["message"]


def test_cli_refuses_a_symlink_folder_that_stays_inside_the_project(tmp_path, small_spec):
    root = tmp_path / "project"
    (root / "real").mkdir(parents=True)
    (root / "alias").symlink_to(root / "real", target_is_directory=True)
    _, event = _cli(tmp_path, "sheet", "--spec", str(small_spec), "--out", str(root / "alias/s.png"), "--root", str(root))
    assert event["event"] == "error" and "not symlinks" in event["message"]
    assert list((root / "real").iterdir()) == []


def test_cli_refuses_in_hosted(tmp_path, small_spec):
    out = tmp_path / "s.png"
    _, event = _cli(tmp_path, "sheet", "--spec", str(small_spec), "--out", str(out), "--root", str(tmp_path), CLAY_HOSTED="true")
    assert event["event"] == "error" and "not available in hosted Clay" in event["message"]
    assert not out.exists()


@pytest.mark.parametrize("content, message", [("not json", "valid UTF-8 JSON"), (b"\xff\xfe", "valid UTF-8 JSON"), ("x" * 2_000_001, "under 2 MB")], ids=["text", "bytes", "big"])
def test_cli_bad_spec_files_are_plain_errors(tmp_path, content, message):
    source = tmp_path / "bad.json"
    source.write_bytes(content if isinstance(content, bytes) else content.encode())
    _, event = _cli(tmp_path, "sheet", "--spec", str(source), "--out", str(tmp_path / "s.png"), "--root", str(tmp_path))
    assert event["event"] == "error" and message in event["message"]
    assert not (tmp_path / "s.png").exists()


@pytest.mark.parametrize("label, length, reads", [
    ("35", 35, "35 mm"), ("35 mm", 35, "35 mm"),
    ("pocket 51.3", 51.3, "51.3 mm · pocket"),
    ("rim 10.85001", 10.85, "10.85 mm · rim"),
    ("rim 10.9", 10.85, "10.85 mm · rim 10.9"),
    ("gap .25", 0.25, "0.25 mm · gap"),
    ("1e2", 100, "100 mm"),
    ("Ø17", 17, "17 mm"), ("Ø 17 mm", 17, "17 mm"), ("R5", 5, "5 mm"), ("R 5 mm", 5, "5 mm"),
    ("(35)", 35, "35 mm"), ("pocket (51.3 mm)", 51.3, "51.3 mm · pocket"),
    ("L=66", 66, "66 mm · L"), ("wall = 2", 2, "2 mm · wall"),
    ("wall=2 mm", 2, "2 mm · wall"), ("pitch: 16.5", 16.5, "16.5 mm · pitch"),
    ("rim 10.852", 10.85, "10.85 mm · rim"),
    ("pocket   rim 51.3", 51.3, "51.3 mm · pocket rim"),
])
def test_dim_labels_do_not_repeat_the_measured_number(tmp_path, painted, label, length, reads):
    spec = {"title": "Measured", "views": [{"shapes": [dict(RECT, size=[100, 40])], "dims": [{"from": [0, 0], "to": [length, 0], "offset": -6, "label": label}]}]}
    draw(spec, tmp_path / "label.png")
    assert painted["dimension:0:0"].get_text() == reads


def test_short_dimensions_keep_their_labels_off_the_measured_span(tmp_path, painted):
    spec = {"title": "Walls and pin", "views": [{"shapes": [
        {"type": "rect", "at": [0, 0], "size": [60, 30]},
        {"type": "rect", "at": [2, 2], "size": [56, 26], "role": "pocket"},
        {"type": "circle", "at": [30, 32], "d": 3, "role": "axis"}], "dims": [
        {"from": [0, 15], "to": [2, 15], "offset": 0},
        {"from": [58, 15], "to": [60, 15], "offset": 0},
        {"from": [3, 0], "to": [3, 2], "offset": 0},
        {"from": [28.5, 32], "to": [31.5, 32], "offset": 0}]}]}
    result = draw(spec, tmp_path / "short.png")
    for i in range(4):
        arrow = painted[f"dimension-arrow:0:{i}"]
        span = arrow.get_path().get_extents(arrow.get_transform())
        box = painted[f"dimension:0:{i}"].get_bbox_patch().get_window_extent(painted["renderer"])
        assert not box.overlaps(span), i
        assert 0 <= box.x0 < box.x1 <= result["width"], i
        assert 0 <= box.y0 < box.y1 <= result["height"], i


@pytest.mark.parametrize("where", ["title", "view"])
def test_bold_titles_are_measured_in_the_font_that_is_drawn(tmp_path, painted, where):
    spec = {"title": "Title", "views": [{"name": "Plan", "shapes": [dict(RECT, size=[66, 44])]}]}
    if where == "title":
        spec["title"] = "M" * 31
    else:
        spec["views"][0]["name"] = "M" * 31
    result = draw(spec, tmp_path / "bold.png")
    assert all(b.x0 >= 0 and b.y0 >= 0 and b.x1 <= result["width"] and b.y1 <= result["height"] for b in painted["text_boxes"])


@pytest.mark.parametrize("views, per_view", [(1, 18), (2, 9)])
def test_long_legends_return_a_plain_error_before_the_drawing_becomes_a_speck(tmp_path, views, per_view):
    view = {"name": "Section", "shapes": [
        {"type": "rect", "at": [0, 0], "size": [120, 30], "label": "Part 0 long legend text that wraps across lines"},
        {"type": "sweep", "pivot": [120, 30], "outline": [[0, 30], [120, 30], [120, 34], [0, 34]], "angle": [0, -110], "label": "Lid sweep"},
        *[{"type": "circle", "at": [10 + i * 8, 10], "d": 5, "role": "pocket", "label": f"Part {i + 1} long legend text that wraps across lines"} for i in range(per_view - 2)]],
        "dims": [{"from": [0, 0], "to": [120, 0], "offset": -6}]}
    with pytest.raises(UserError, match="too many labels"):
        draw({"title": "Squeezed by legends", "views": [view] * views}, tmp_path / "speck.png")
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("count, pitch", [([1, 2], [0, 16]), ([2, 1], [16, 0]), ([1, 1], [0, 0])])
def test_grid_pitch_may_be_zero_on_an_axis_with_one_cell(tmp_path, painted, count, pitch):
    spec = {"title": "Grid", "views": [{"shapes": [{"type": "grid", "at": [0, 0], "count": count, "pitch": pitch, "d": 14}]}]}
    draw(spec, tmp_path / "grid.png")
    assert len([p for p in painted["patches"] if p.get_gid() == "shape:0:0"]) == math.prod(count)


@pytest.mark.parametrize("pitch", [[0, 16], [-1, 16], [16, 0]])
def test_repeated_grid_axes_need_positive_pitch(tmp_path, pitch):
    with pytest.raises(UserError, match="positive on a repeated axis"):
        draw({"title": "Grid", "views": [{"shapes": [{"type": "grid", "at": [0, 0], "count": [2, 2], "pitch": pitch, "d": 14}]}]}, tmp_path / "bad.png")


@pytest.mark.parametrize("angle, message", [(None, r"\[start, end\] in degrees"), ([0, "bad"], "finite number in degrees"), ([0, 361], "360 degrees"), ([-200, 200], "360 degrees"), ([400, 450], "360 degrees")])
def test_angle_errors_use_angle_names_and_degrees(tmp_path, angle, message):
    shape = {"type": "sweep", "pivot": [0, 0], "outline": [[0, 0], [10, 0], [10, 2]]}
    if angle is not None:
        shape["angle"] = angle
    with pytest.raises(UserError, match=message):
        draw({"title": "Angles", "views": [{"shapes": [shape]}]}, tmp_path / "bad.png")


def test_cli_deep_nesting_returns_a_message_the_agent_can_act_on(tmp_path):
    source = tmp_path / "deep.json"
    source.write_text("[" * 200_000 + "0" + "]" * 200_000)
    _, event = _cli(tmp_path, "sheet", "--spec", str(source), "--out", str(tmp_path / "bad.png"), "--root", str(tmp_path))
    assert event["event"] == "error" and "nested too deeply" in event["message"]
    assert "RecursionError" not in event["message"]
    assert not (tmp_path / "bad.png").exists()


def test_recorded_three_view_case_keeps_the_plan_at_least_half_a_page_wide(tmp_path, painted):
    spec = {
        "title": '2 AA hinged case: lid opens 115 deg on a pin',
        "views": [
            {"name": 'Plan', "shapes": [
                {'at': [2.8, -17.5], 'label': 'body', 'role': 'body', 'size': [61.5, 35], 'type': 'rect'},
                {'at': [-2.5, 9.5], 'role': 'body', 'size': [5.3, 8], 'type': 'rect'},
                {'at': [-2.5, -17.5], 'role': 'body', 'size': [5.3, 8], 'type': 'rect'},
                {'at': [-2.5, -9.1], 'label': 'lid knuckle', 'role': 'body', 'size': [5.3, 18.2], 'type': 'rect'},
                {'at': [4.4, 0.6], 'role': 'pocket', 'size': [51.3, 15.3], 'type': 'rect'},
                {'at': [4.4, -15.9], 'role': 'pocket', 'size': [51.3, 15.3], 'type': 'rect'},
                {'at': [4.8, 1], 'label': 'AA', 'role': 'held', 'size': [50.5, 14.5], 'type': 'rect'},
                {'at': [4.8, -15.5], 'label': 'AA', 'role': 'held', 'size': [50.5, 14.5], 'type': 'rect'},
                {'at': [60, 0], 'd': 6.2, 'label': 'magnet', 'role': 'pocket', 'type': 'circle'},
                {'from': [0, -21], 'label': 'hinge axis', 'role': 'axis', 'to': [0, 21], 'type': 'line'},
                {'at': [-0.875, -15], 'label': 'pin', 'role': 'held', 'size': [1.75, 30], 'type': 'rect'},
            ], "dims": [
                {'from': [-3.9, -17.5], 'label': '68.2', 'offset': -8, 'to': [64.3, -17.5]},
                {'from': [64.3, -17.5], 'label': '35', 'offset': -6, 'to': [64.3, 17.5]},
                {'from': [4.4, 17.5], 'label': 'pocket 51.3', 'offset': 6, 'to': [55.7, 17.5]},
                {'from': [55.7, -17.5], 'label': '8.6', 'offset': -3, 'to': [64.3, -17.5]},
            ]},
            {"name": 'Side', "shapes": [
                {'at': [2.8, 0], 'label': 'base', 'role': 'body', 'size': [61.5, 10.85], 'type': 'rect'},
                {'at': [2.8, 10.85], 'label': 'lid', 'role': 'body', 'size': [61.5, 6.85], 'type': 'rect'},
                {'at': [0, 10.85], 'd': 5, 'role': 'body', 'type': 'circle'},
                {'at': [0, 10.85], 'd': 2, 'role': 'axis', 'type': 'circle'},
                {'at': [4.8, 1.6], 'role': 'held', 'size': [50.5, 14.5], 'type': 'rect'},
                {'angle': [0, 115], 'label': 'lid', 'outline': [[2.8, 10.85], [64.3, 10.85], [64.3, 17.7], [2.8, 17.7]], 'pivot': [0, 10.85], 'type': 'sweep'},
                {'along': [0, 26], 'label': 'AA lifts out', 'outline': [[4.8, 1.6], [55.3, 1.6], [55.3, 16.1], [4.8, 16.1]], 'type': 'sweep'},
            ], "dims": [
                {'from': [64.3, 0], 'label': '17.7', 'offset': -6, 'to': [64.3, 17.7]},
                {'from': [64.3, 0], 'label': 'rim 10.85', 'offset': -14, 'to': [64.3, 10.85]},
            ]},
            {"name": 'End section', "shapes": [
                {'at': [-17.5, 0], 'label': 'base', 'role': 'body', 'size': [35, 10.85], 'type': 'rect'},
                {'at': [-17.5, 10.85], 'label': 'lid', 'role': 'body', 'size': [35, 6.85], 'type': 'rect'},
                {'at': [-8.25, 8.85], 'd': 15.3, 'role': 'pocket', 'type': 'circle'},
                {'at': [8.25, 8.85], 'd': 15.3, 'role': 'pocket', 'type': 'circle'},
                {'at': [-8.25, 8.85], 'd': 14.5, 'label': 'AA', 'role': 'held', 'type': 'circle'},
                {'at': [8.25, 8.85], 'd': 14.5, 'label': 'AA', 'role': 'held', 'type': 'circle'},
            ], "dims": [
                {'from': [-8.25, 8.85], 'label': 'pitch 16.5', 'offset': 12, 'to': [8.25, 8.85]},
                {'from': [-17.5, 0], 'label': '35', 'offset': -5, 'to': [17.5, 0]},
            ]},
        ]}
    result = draw(spec, tmp_path / "recorded.png")
    arrow = painted["dimension-arrow:0:0"]
    points = arrow.get_transform().transform(_arrow_points(arrow))
    assert max(p[0] for p in points) - min(p[0] for p in points) >= result["width"] / 2


def test_every_shape_label_appears_in_its_view_legend(tmp_path, painted):
    spec = {"title": "Legend", "views": [
        {"shapes": [dict(RECT, size=[60, 40], label="Base"), {"type": "circle", "at": [30, 20], "d": 10, "role": "pocket", "label": "Pocket"}]},
        {"shapes": [dict(RECT, size=[60, 40], label="Base")]},
    ]}
    draw(spec, tmp_path / "legend.png")
    texts = [t.get_text() for t in painted["texts"]]
    assert texts.count("Pocket") == 1
    assert texts.count("Base") == 2


def test_the_same_label_on_two_roles_keeps_both_legend_rows(tmp_path, painted):
    spec = {"title": "Legend", "views": [{"shapes": [
        dict(RECT, size=[60, 40], label="AA", role="held"),
        dict(RECT, at=[0, 50], size=[60, 40], label="AA", role="pocket"),
        dict(RECT, at=[0, 100], size=[60, 40], label="AA", role="pocket"),
    ]}]}
    draw(spec, tmp_path / "legend.png")
    assert [t.get_text() for t in painted["texts"]].count("AA") == 2


@pytest.mark.parametrize("angle", [[0, 180], [0, -180], [-30, 200]], ids=["over", "under", "past_both"])
def test_the_whole_swept_arc_stays_inside_its_panel(tmp_path, painted, angle):
    spec = {"title": "Arc", "views": [{"name": "Side", "shapes": [
        {"type": "sweep", "pivot": [0, 0], "angle": angle, "outline": [[0, 0], [100, 0], [100, 8], [0, 8]], "label": "Lid"},
    ]}]}
    result = draw(spec, tmp_path / "arc.png")
    xs, ys = painted["sweep:0:0"].get_data()
    assert MARGIN - 1 <= min(xs) and max(xs) <= result["width"] - MARGIN + 1, "arc leaves the panel sideways"
    assert min(ys) >= 42 + 54 + 20 + 50, "arc runs into the heading"
    legend = next(t for t in painted["texts"] if t.get_text().startswith("Lid"))
    assert max(ys) <= legend.get_position()[1], "arc runs into the legend"


def test_a_wider_second_view_sets_the_shared_scale(tmp_path, painted):
    spec = {"title": "Wide", "views": [
        {"shapes": [dict(RECT, size=[100, 40])]},
        {"shapes": [dict(RECT, size=[200, 40])]},
    ]}
    result = draw(spec, tmp_path / "wide.png")
    wide = painted["shape:1:0"]
    assert wide.get_x() >= 0 and wide.get_x() + wide.get_width() <= result["width"]


@pytest.mark.parametrize("where", ["title", "view"])
def test_wrapped_headings_do_not_print_on_top_of_each_other_or_the_drawing(tmp_path, painted, where):
    spec = {"title": "Title", "views": [{"name": "Plan", "shapes": [dict(RECT, size=[66, 44], label="Base")]}]}
    if where == "title":
        spec["title"] = "M" * 80
    else:
        spec["views"][0]["name"] = "M" * 80
    result = draw(spec, tmp_path / "heading.png")
    boxes = painted["text_boxes"]
    assert all(b.y0 >= 0 and b.y1 <= result["height"] for b in boxes), "something fell off the page"
    assert all(not a.overlaps(b) for i, a in enumerate(boxes) for b in boxes[i + 1:])
    # The drawing starts below the last heading line, in display coordinates (origin at the bottom).
    body = painted["shape:0:0"].get_window_extent(painted["renderer"])
    headings = [t.get_window_extent(painted["renderer"]) for t in painted["texts"] if set(t.get_text()) == {"M"}]
    assert body.y1 <= min(b.y0 for b in headings)


@pytest.mark.parametrize("mm", [4, 5, 6])
def test_a_label_barely_wider_than_its_span_still_clears_it(tmp_path, painted, mm):
    spec = {"title": "Short", "views": [{"shapes": [dict(RECT, size=[60, 30])], "dims": [{"from": [20, 15], "to": [20 + mm, 15]}]}]}
    draw(spec, tmp_path / "short.png")
    arrow = painted["dimension-arrow:0:0"]
    span = arrow.get_path().get_extents(arrow.get_transform())
    box = painted["dimension:0:0"].get_bbox_patch().get_window_extent(painted["renderer"])
    assert box.width > span.width, "this case needs a label wider than its span"
    assert not box.overlaps(span)


def test_dimension_arrowheads_stay_a_visible_size(tmp_path, painted):
    spec = {"title": "Arrows", "views": [{"shapes": [dict(RECT, size=[60, 30])], "dims": [
        {"from": [0, 0], "to": [60, 0], "offset": -6}, {"from": [0, 15], "to": [2, 15]}]}]}
    draw(spec, tmp_path / "arrows.png")
    assert painted["dimension-arrow:0:0"].get_mutation_scale() >= 8
    assert painted["dimension-arrow:0:1"].get_mutation_scale() >= 4


def test_a_lone_vertical_dimension_fits_on_a_slim_view_with_clear_arrowheads(tmp_path, painted):
    spec = {"title": "Slim case", "views": [{"name": "Front section", "shapes": [dict(RECT, size=[117.8, 20.6])],
        "dims": [{"from": [60, 0], "to": [60, 20.6], "offset": -8, "label": "thickness"}]}]}
    draw(spec, tmp_path / "slim.png")
    arrow = painted["dimension-arrow:0:0"]
    start, end = arrow.get_transform().transform(arrow._posA_posB)
    box = painted["dimension:0:0"].get_bbox_patch().get_window_extent(painted["renderer"])
    assert box.width > math.dist(start, end), "the old width test would move this label"
    assert box.contains(*((start + end) / 2)), "the label must sit on its own arrow"
    assert min(start[1], end[1]) + 12 < box.y0 < box.y1 < max(start[1], end[1]) - 12
    assert "leader:dimension:0:0" not in painted


@pytest.mark.parametrize("label, length", [
    ("M3", 3), ("3D", 3), ("6 vials", 6), ("2 x M3", 2), ("2 x M3", 3),
    ("2xM3", 2), ("2xM3", 3), ("M3 x 8", 3), ("M3 x 8", 8),
    ("M3x8", 3), ("M3x8", 8), ("3-5", 3), ("3-5", 5),
    ("35 - pocket", 35), ("wall 2 thick", 2),
])
def test_dim_label_cleanup_keeps_hardware_counts_ranges_and_middle_numbers(tmp_path, painted, label, length):
    spec = {"title": "Measured", "views": [{"shapes": [dict(RECT, size=[100, 40])], "dims": [{"from": [0, 0], "to": [length, 0], "offset": -6, "label": label}]}]}
    draw(spec, tmp_path / "label.png")
    assert painted["dimension:0:0"].get_text() == f"{length} mm · {label}"


@pytest.mark.parametrize("views", [[(60, 40), (15, 10)], [(66, 44), (44, 42), (8, 8)], [(118, 50), (20, 20)], [(300, 20), (20, 20)]], ids=["latch", "pin", "hinge", "long-part"])
def test_small_detail_views_draw_at_the_shared_scale(tmp_path, painted, views):
    spec = {"title": "Detail", "views": [{"shapes": [dict(RECT, size=list(size))]} for size in views]}
    result = draw(spec, tmp_path / "detail.png")
    for i, (width, _) in enumerate(views):
        assert painted[f"shape:{i}:0"].get_width() / width == pytest.approx(result["scale_px_per_mm"])


@pytest.fixture
def chain():
    return {"title": "Two walls and slot on same offset", "views": [{"name": "Plan", "shapes": [
        dict(RECT, size=[100, 30]), dict(RECT, at=[40, 5], size=[4, 20], role="pocket", label="slot")], "dims": [
        {"from": [38, 3], "to": [40, 3], "offset": -3},
        {"from": [40, 3], "to": [44, 3], "offset": -3},
        {"from": [44, 3], "to": [46, 3], "offset": -3},
        {"from": [0, 0], "to": [100, 0], "offset": -8}]}]}


@pytest.mark.parametrize("dims, may_refuse", [
    pytest.param(None, False, id="middle"),
    pytest.param([{"from": [50, a], "to": [50, b], "offset": 3} for a, b in [(10, 12), (12, 16), (16, 19)]], True, id="vertical"),
    pytest.param([{"from": [a, 3], "to": [b, 3], "offset": -3} for a, b in [(0, 2), (2, 6), (6, 9)]], True, id="edge"),
    pytest.param([{"from": [50, 10], "to": [50, 12], "offset": 3}, {"from": [53, 2], "to": [53, 18], "offset": 3}], False, id="later-box"),
    pytest.param([{"from": [40, 3], "to": [42, 3], "offset": -3}, {"from": [43, -1], "to": [43, 19], "offset": 0}], False, id="other-arrow"),
])
def test_chained_short_labels_clear_every_arrow_and_lead_to_their_own(tmp_path, painted, chain, dims, may_refuse):
    if dims is not None:
        chain["views"][0]["dims"] = dims
    dims = chain["views"][0]["dims"]
    try:
        result = draw(chain, tmp_path / "chain.png")
    except UserError as error:
        assert may_refuse
        assert "Dimension labels overlap" in str(error)
        assert not (tmp_path / "chain.png").exists()
        return
    arrows = [painted[f"dimension-arrow:0:{i}"] for i in range(len(dims))]
    spans = [a.get_path().get_extents(a.get_transform()) for a in arrows]
    boxes = [painted[f"dimension:0:{i}"].get_bbox_patch().get_window_extent(painted["renderer"]) for i in range(len(dims))]
    for i, box in enumerate(boxes):
        if box.width > math.dist(dims[i]["from"], dims[i]["to"]) * result["scale_px_per_mm"]:
            assert f"leader:dimension:0:{i}" in painted
            assert all(not box.overlaps(span) for span in spans)
    assert all(not a.overlaps(b) for i, a in enumerate(boxes) for b in boxes[i + 1:])
    for i, arrow in enumerate(arrows):
        leader = painted.get(f"leader:dimension:0:{i}")
        if leader is None:
            continue
        path = leader.get_path().transformed(leader.get_transform())
        assert all(not path.intersects_bbox(box) for j, box in enumerate(boxes) if i != j)
        assert all(not path.intersects_bbox(span) for j, span in enumerate(spans) if i != j)
        start = leader.get_transform().transform((leader.get_xdata()[0], leader.get_ydata()[0]))
        assert arrow.get_path().get_extents(arrow.get_transform()).contains(*start)
        end = leader.get_transform().transform((leader.get_xdata()[-1], leader.get_ydata()[-1]))
        assert boxes[i].contains(*end)


@pytest.mark.parametrize("dims", [
    pytest.param([{"from": [38, 3], "to": [40, 3]}] * 100, id="crowded"),
    pytest.param([{"from": [a, 30], "to": [b, 30]} for a, b in [(0, 2), (2, 6), (6, 9)]], id="top-chain"),
])
def test_dimension_labels_return_a_plain_error_when_no_clear_place_exists(tmp_path, dims):
    with pytest.raises(UserError, match="Dimension labels overlap"):
        draw({"title": "Crowded", "views": [{"shapes": [dict(RECT, size=[100, 30])], "dims": dims}]}, tmp_path / "crowded.png")
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("kind, text", [("dimension", "2 mm · rim"), ("movement", "2 mm")])
def test_overlap_error_names_the_label_and_view(tmp_path, kind, text):
    view = {"name": "Front section", "shapes": [dict(RECT, size=[100, 30])]}
    if kind == "dimension":
        view["dims"] = [{"from": [38, 3], "to": [40, 3], "label": "rim"}] * 100
    else:
        view["shapes"] += [{"type": "sweep", "outline": [[38, 3], [40, 3], [40, 5], [38, 5]], "along": [2, 0]}] * 100
    with pytest.raises(UserError) as error:
        draw({"title": "Crowded", "views": [view]}, tmp_path / "crowded.png")
    assert str(error.value) == f'Dimension labels overlap: "{text}" in Front section has no clear spot. Move that one, or drop it.'
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("placement", [
    {"origin": [0, 0]}, {"origin": [True, 0, 0]},
    {"origin": [float("nan"), 0, 0]}, {"origin": [10001, 0, 0]},
    {"plane": {"u": [2, 0, 0], "v": [0, 1, 0]}},
    {"plane": {"u": [1, 0, 0], "v": [1, 0, 0]}},
    {"plane": {"u": [1, 0, 0], "v": [0, 1, 0], "extra": 1}},
])
def test_stage_refuses_bad_placement_before_writing(example, tmp_path, placement):
    example["views"][0].update(placement)
    output = tmp_path / "bad.png"
    with pytest.raises(UserError):
        draw(example, output)
    assert not output.exists()


def test_stage_preserves_measured_geometry_crop_and_rotated_plane(example, tmp_path):
    example["views"][0].update({"origin": [12, -5, 2], "plane": {"u": [0, 1, 0], "v": [0, 0, 1]}})
    result = draw(example, tmp_path / "stage.png")
    sheet = result["sheet"]
    assert sheet["scale_px_per_mm"] == result["scale_px_per_mm"]
    plan, side = sheet["views"]
    assert plan["origin"] == [12, -5, 2]
    assert plan["plane"] == {"u": [0, 1, 0], "v": [0, 0, 1]}
    assert plan["body_bounds"] == [0, 0, 66, 44]
    assert side["body_bounds"] == [0, 0, 44, 42]
    assert {a["text"] for a in plan["annotations"]} == {"66 mm", "21 mm"}
    assert any(a["text"] == "45 mm" for a in side["annotations"])
    assert side["plane"] == {"u": [1, 0, 0], "v": [0, 0, 1]}
    sweep = next(s for s in side["shapes"] if s["type"] == "sweep")
    assert sweep["radius"] == math.hypot(46, 8)
    assert result["dims"] == ["66 mm", "21 mm", "45 mm", "42 mm"]
    for view in sheet["views"]:
        x, y, w, h = view["crop"]
        assert x >= 0 and y >= 0 and x + w <= result["width"] and y + h <= result["height"]
        assert view["pixel_origin"][0] >= 0
