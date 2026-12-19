"""Laser parts and the xTool P3 export (clay_py.laser, docs/LASER.md)."""

import json
import re

import pytest
import shapely
from shapely.geometry import MultiPolygon, Point, Polygon, box
from shapely.ops import unary_union

from clay_py import laser

BASSWOOD = {
    "id": "basswood_3",
    "title": "Basswood plywood, 3 mm",
    "thickness": 3.0,
    "kerf": 0.15,
    "min_feature": 1.5,
    "min_gap": 0.5,
    "min_hole": 1.0,
    "stock": [[300, 300]],
    "settings": {
        "cut": {"power": 80, "speed": 50, "passes": 1},
        "score": {"power": 15, "speed": 200, "passes": 1},
        "engrave": {"power": 20, "speed": 600, "lines_per_cm": 100},
    },
}
BED = [915, 458]


def _data(cut=None, score=None, engrave=None):
    regions = {"cut": cut, "score": score, "engrave": engrave}
    return {"thickness": 3.0, "regions": {k: laser.as_multi(v) for k, v in regions.items()}}


def _kinds(issues):
    return [i["kind"] for i in issues]


def _plate(w=40, h=30):
    return box(0, 0, w, h)


# Reading OpenSCAD's SVG


def test_rings_nest_even_odd():
    outline = [(0, 0), (30, 0), (30, 30), (0, 30)]
    hole = [(5, 5), (25, 5), (25, 25), (5, 25)]
    island = [(10, 10), (20, 10), (20, 20), (10, 20)]
    region = laser.assemble([outline, hole, island])
    assert len(region.geoms) == 2
    assert region.area == pytest.approx(900 - 400 + 100)
    ring = next(p for p in region.geoms if p.interiors)
    assert Polygon(ring.interiors[0]).area == pytest.approx(400)


def test_openscad_svg_y_is_negated(tmp_path):
    svg = tmp_path / "part.svg"
    svg.write_text(
        '<svg xmlns="http://www.w3.org/2000/svg"><path d="M 0,-0 L 10,-0 L 10,-5 L 0,-5 z '
        'M 2,-1 L 4,-1 L 4,-3 L 2,-3 z" stroke="black" fill="lightgray"/></svg>'
    )
    region = laser.read_openscad_svg(svg)
    assert region.bounds == pytest.approx((0, 0, 10, 5))
    assert region.area == pytest.approx(50 - 4)


# Kerf


def test_kerf_compensation_grows_outlines_and_shrinks_holes():
    part = box(0, 0, 20, 20).difference(box(7, 7, 13, 13))
    path = laser.compensate(part, 0.2)
    p = path.geoms[0]
    assert Polygon(p.exterior).bounds == pytest.approx((-0.1, -0.1, 20.1, 20.1))
    assert Polygon(p.interiors[0]).bounds == pytest.approx((7.1, 7.1, 12.9, 12.9))


def test_a_slot_narrower_than_the_kerf_vanishes():
    part = box(0, 0, 20, 20).difference(box(5, 5, 5.1, 15))
    assert len(laser.outlines(laser.compensate(part, 0.2))) == 1


# Cuttability


def test_a_plain_plate_cuts_cleanly():
    assert laser.issues_for(_data(cut=_plate()), BASSWOOD, BED) == []


def test_a_thin_finger_is_a_thin_wall():
    finger = box(40, 10, 50, 10.8)
    kinds = _kinds(laser.issues_for(_data(cut=_plate().union(finger)), BASSWOOD, BED))
    assert "thin_wall" in kinds


def test_a_thin_bridge_holds_two_areas():
    bridged = box(0, 0, 20, 20).union(box(30, 0, 50, 20)).union(box(20, 9.5, 30, 10.3))
    assert "thin_bridge" in _kinds(laser.issues_for(_data(cut=bridged), BASSWOOD, BED))


def test_a_narrow_slot_is_a_narrow_gap():
    slotted = _plate().difference(box(10, 5, 10.3, 25))
    assert "narrow_gap" in _kinds(laser.issues_for(_data(cut=slotted), BASSWOOD, BED))


def test_a_tiny_round_hole_is_small():
    holed = _plate().difference(Point(20, 15).buffer(0.35))
    assert "small_hole" in _kinds(laser.issues_for(_data(cut=holed), BASSWOOD, BED))


def test_the_middle_of_an_o_drops_out():
    o = Point(20, 15).buffer(10).difference(Point(20, 15).buffer(6))
    middle = Point(20, 15).buffer(4)
    issues = laser.issues_for(_data(cut=unary_union([o, middle])), BASSWOOD, BED)
    assert "drop_out" in _kinds(issues)


def test_a_tiny_piece_falls_through_the_slats():
    pieces = unary_union([_plate(), box(60, 0, 65, 5)])
    assert "tiny_piece" in _kinds(laser.issues_for(_data(cut=pieces), BASSWOOD, BED))


def test_glass_cannot_be_cut():
    glass = {**BASSWOOD, "title": "Glass", "cut": False}
    issues = laser.issues_for(_data(cut=_plate()), glass, BED)
    assert issues[0]["kind"] == "cannot_cut" and issues[0]["severity"] == "error"


def test_too_big_for_the_bed_either_way_round():
    issues = laser.issues_for(_data(cut=box(0, 0, 950, 100)), BASSWOOD, BED)
    assert "too_big" in _kinds(issues)
    assert laser.issues_for(_data(cut=box(0, 0, 100, 900)), BASSWOOD, BED) == []


def test_engraving_off_the_part_and_too_fine():
    off = box(30, 10, 60, 20)
    assert "engrave_outside" in _kinds(laser.issues_for(_data(cut=_plate(), engrave=off), BASSWOOD, BED))
    hairlines = unary_union([box(5, 5 + 2 * i, 35, 5.1 + 2 * i) for i in range(10)])
    assert "fine_engrave" in _kinds(laser.issues_for(_data(cut=_plate(), engrave=hairlines), BASSWOOD, BED))


def test_errors_come_first_and_every_issue_is_numbered():
    glass = {**BASSWOOD, "cut": False}
    pieces = unary_union([_plate(), box(60, 0, 65, 5)])
    issues = laser.issues_for(_data(cut=pieces), glass, BED)
    assert issues[0]["severity"] == "error"
    assert [i["n"] for i in issues] == list(range(1, len(issues) + 1))


# Nesting


def _item(w, h, name="p"):
    return {"part": {"id": name}, "bounds": (0, 0, w, h), "regions": {}, "material": BASSWOOD}


def test_parts_pack_inside_the_sheet_without_overlap():
    items = [_item(80, 60, f"p{i}") for i in range(6)]
    sheets, too_big = laser.nest(items, (300, 300), BED, 3, 6)
    assert too_big == [] and len(sheets) == 1
    placed, (sw, sh) = sheets[0]
    boxes = []
    for it, (x, y), turn in placed:
        w, h = (80, 60) if turn == 0 else (60, 80)
        assert x >= 6 - 1e-9 and y >= 6 - 1e-9 and x + w <= sw - 6 + 1e-9 and y + h <= sh - 6 + 1e-9
        boxes.append(box(x, y, x + w, y + h))
    for i, a in enumerate(boxes):
        for b in boxes[i + 1 :]:
            assert a.intersection(b).area == 0


def test_the_first_part_sits_in_the_top_left_corner():
    sheets, _ = laser.nest([_item(50, 40)], (300, 300), BED, 3, 6)
    (_, (x, y), _), *_ = sheets[0][0]
    assert (x, y + 40) == pytest.approx((6, 300 - 6))


def test_a_full_sheet_spills_onto_another():
    sheets, _ = laser.nest([_item(200, 200, f"p{i}") for i in range(3)], (300, 300), BED, 3, 6)
    assert len(sheets) == 3


def test_a_part_bigger_than_the_stock_gets_a_bed_sized_sheet_and_too_big_is_reported():
    sheets, too_big = laser.nest([_item(500, 300), _item(1000, 600, "huge")], (300, 300), BED, 3, 6)
    assert [s[1] for s in sheets] == [(512, 312)]
    assert [it["part"]["id"] for it in too_big] == ["huge"]


# The SVG


def _svg(tmp_path, cut, score=None, engrave=None, size=(100, 100)):
    placed = [{"cut": laser.as_multi(cut), "score": laser.as_multi(score), "engrave": laser.as_multi(engrave)}]
    path = tmp_path / "sheet.svg"
    laser.write_svg(path, placed, size, title="test")
    return path.read_text()


def test_the_svg_is_clean_for_xtool_studio(tmp_path):
    part = box(10, 10, 60, 40).difference(Point(20, 25).buffer(3))
    text = _svg(tmp_path, part, score=box(30, 15, 50, 20), engrave=box(30, 25, 50, 35))
    assert laser.audit_svg(text) == []
    assert 'width="100mm" height="100mm" viewBox="0 0 100 100"' in text
    colours = set(re.findall(r'(?:fill|stroke)="(#[0-9a-f]{6})"', text))
    assert colours == {"#ff0000", "#0000ff", "#000000"}


def test_engraving_then_scores_then_holes_before_outlines(tmp_path):
    part = box(10, 10, 60, 40).difference(Point(20, 25).buffer(3))
    text = _svg(tmp_path, part, score=box(30, 15, 50, 20), engrave=box(30, 25, 50, 35))
    assert text.index('id="engrave"') < text.index('id="score"') < text.index('id="cut"')
    cuts = re.findall(r'<path d="([^"]*)"', text.split('id="cut"')[1])
    hole, outline = (Polygon(_points(d)) for d in cuts)
    assert hole.area < outline.area


def test_svg_y_runs_down_from_the_top(tmp_path):
    text = _svg(tmp_path, box(0, 0, 10, 10), size=(100, 100))
    ys = [y for _, y in _points(re.findall(r'<path d="([^"]*)"', text)[0])]
    assert min(ys) == pytest.approx(90) and max(ys) == pytest.approx(100)


def _points(d):
    return [tuple(map(float, p.split(","))) for p in re.findall(r"-?[\d.]+,-?[\d.]+", d)]


@pytest.mark.parametrize(
    "bad, problem",
    [
        ('<path d="M 0,0 L 1,0 L 1,1"/>', "an open path"),
        ('<path d="M 0,0 L 1,0 L 1,1 Z" stroke="#808080"/>', "colour #808080"),
        ('<path d="M 0,0 L 1,0 L 1,1 Z" opacity="0.5"/>', "opacity"),
        ("<text>hi</text>", "text"),
        ('<g transform="scale(2)"></g>', "transform"),
        ('<path d="M 0,0 L 1,0 L 1,1 Z"/><path d="M 0,0 L 1,0 L 1,1 Z"/>', "drawn twice"),
    ],
)
def test_the_audit_catches_what_trips_a_laser(bad, problem):
    text = f'<svg width="10mm" height="10mm" viewBox="0 0 10 10">{bad}</svg>'
    assert any(problem in p for p in laser.audit_svg(text))


def test_the_audit_wants_millimetres():
    assert any("millimetres" in p for p in laser.audit_svg('<svg width="10" height="10"></svg>'))


# The export, end to end from a part's layers


def test_export_writes_compensated_sheets(tmp_path):
    part = box(0, 0, 50, 30).difference(box(10, 10, 20, 20))
    layers = tmp_path / "plate.laser.json"
    layers.write_text(json.dumps({"thickness": 3.0, "cut": laser.to_json(part), "score": [], "engrave": []}))
    spec = tmp_path / "spec.json"
    spec.write_text(json.dumps({
        "title": "Plate",
        "slug": "plate",
        "machine": {"bed": BED},
        "spacing": 3,
        "margin": 6,
        "parts": [{"id": "plate", "name": "Plate", "layers": str(layers), "material": BASSWOOD}],
    }))
    report = laser.export(spec, tmp_path / "out")

    assert [s["n"] for s in report["sheets"]] == [1]
    sheet = report["sheets"][0]
    assert sheet["size_mm"] == [300, 300] and sheet["time_s"] > 0
    text = open(sheet["file"]).read()
    assert laser.audit_svg(text) == []
    rings = [Polygon(_points(d)) for d in re.findall(r'<path d="([^"]*)"', text.split('id="cut"')[1])]
    hole, outline = sorted(rings, key=lambda r: r.area)
    w = lambda r: r.bounds[2] - r.bounds[0]
    assert w(outline) == pytest.approx(50.15) and w(hole) == pytest.approx(9.85)
    assert report["issues"] == []
    assert (tmp_path / "out" / "parts" / "plate.svg").exists()


def test_a_sheet_label_sits_clear_of_engraving_and_edges():
    plate = box(0, 0, 100, 60)
    word = box(30, 20, 70, 40)
    placed = {"cut": laser.as_multi(plate), "score": laser.EMPTY, "engrave": laser.as_multi(word)}
    x, y = laser._label_spot(placed, 4.5, (15, 2.5))
    label = box(x - 15, y - 2.5, x + 15, y + 2.5)
    assert plate.buffer(-4.5).contains(label)
    assert label.distance(word) >= 2 - 1e-6
    assert x == pytest.approx(50, abs=0.5)


def test_a_part_cut_off_mid_write_leaves_the_last_mesh_whole(tmp_path, monkeypatch):
    svg = tmp_path / "cut.svg"
    svg.write_text(
        '<svg xmlns="http://www.w3.org/2000/svg"><path d="M 0,-0 L 10,-0 L 10,-5 L 0,-5 z" '
        'stroke="black" fill="lightgray"/></svg>'
    )
    out = tmp_path / "out"
    out.mkdir()
    stl = out / "plate.stl"
    stl.write_bytes(b"last good mesh")
    spec = tmp_path / "spec.json"
    spec.write_text(
        json.dumps(
            {
                "thickness": 3.0,
                "layers": {"cut": str(svg)},
                "stl": str(stl),
                "json": str(out / "plate.laser.json"),
            }
        )
    )

    def cut_off(path, solid):
        with open(path, "wb") as f:
            f.write(b"half a mesh")
        raise TimeoutError("deadline")

    monkeypatch.setattr(laser, "write_stl", cut_off)

    with pytest.raises(TimeoutError):
        laser.part(spec)

    assert stl.read_bytes() == b"last good mesh"
    assert sorted(f.name for f in out.iterdir()) == ["plate.stl"]
