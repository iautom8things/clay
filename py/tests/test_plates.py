import copy
import json
import shutil

import numpy as np
import pytest
import shapely
import trimesh
from shapely.geometry import Point, Polygon, box

from clay_py import _parser, _run, orient
from clay_py.export3mf import export3mf, laid_part, prepare
from clay_py.export3mf_plates import SPACING, TOWER, TOWER_GAP, bed_from, footprint, outline, placed, plan, prime_tower

X1C = {"printable_area": ["0x0", "256x0", "256x256", "0x256"], "printable_height": "250", "bed_exclude_area": ["0x0", "18x0", "18x28", "0x28"]}
A1M = {"printable_area": ["0x0", "180x0", "180x180", "0x180"], "printable_height": "180"}
needs_openscad = pytest.mark.skipif(not shutil.which("openscad"), reason="OpenSCAD isn't installed")


def shaped(pid, shape, **kw):
    """A part with `shape` as its footprint, centred on its box as orient.placed leaves a part."""
    x0, y0, x1, y1 = shape.bounds
    shape = shapely.affinity.translate(shape, -(x0 + x1) / 2, -(y0 + y1) / 2)
    return {"id": pid, "name": pid, "size": [x1 - x0, y1 - y0, 10], "footprint": shape, **kw}


def ell(pid, **kw):
    return shaped(pid, Polygon([(0, 0), (110, 0), (110, 25), (25, 25), (25, 110), (0, 110)]), **kw)


def triangle(pid, **kw):
    return shaped(pid, Polygon([(0, 0), (150, 0), (0, 90)]), **kw)


def ring(pid, **kw):
    return shaped(pid, Point(0, 0).buffer(60).difference(Point(0, 0).buffer(42)), **kw)


def boxed(parts):
    """The same parts packed by their boxes, as the old packer saw them."""
    return [{k: v for k, v in p.items() if k != "footprint"} for p in parts]


def assert_prints(plates, parts, bed):
    """The rules of docs/ASSEMBLY.md 4.3 on the real outlines: every part once, on the usable bed,
    SPACING from the excluded area and from every other part, pads included."""
    by_id = {p["id"]: p for p in parts}
    usable = box(*bed.usable).buffer(1e-6, join_style="mitre")
    assert sorted(o["id"] for pl in plates for o in pl["objects"]) == sorted(by_id)
    for pl in plates:
        shapes = [placed(outline(by_id[o["id"]]), o) for o in pl["objects"]]
        for k, s in enumerate(shapes):
            assert usable.contains(s), f"{pl['objects'][k]['id']} is off the bed"
            assert all(s.distance(box(*ex)) >= SPACING - 1e-6 for ex in bed.exclude), f"{pl['objects'][k]['id']} is in the excluded corner"
            assert all(s.distance(o) >= SPACING - 1e-6 for o in shapes[k + 1 :]), f"{pl['objects'][k]['id']} is too close to another part"


def test_real_shapes_keep_their_spacing_on_the_bed_and_off_the_excluded_corner():
    bed = bed_from(X1C)
    parts = [ell("l1"), ell("l2", pad=8.0), triangle("t1"), triangle("t2", pad=8.0), ring("r1"), shaped("disc", Point(0, 0).buffer(20), pad=8.0)]
    parts += [shaped(f"b{i}", box(0, 0, 20 + 9 * i, 12 + 5 * i)) for i in range(8)]
    plates = plan(parts, bed)
    assert_prints(plates, parts, bed)
    assert all(0 < pl["fill"] < 1 for pl in plates)


def test_interlocking_shapes_take_fewer_plates_than_their_boxes():
    bed = bed_from(X1C)
    brackets = [ell(f"l{i}") for i in range(5)] + [shaped(f"b{i}", box(0, 0, 22, 16)) for i in range(10)]
    assert len(plan(brackets, bed)) == 1 and len(plan(boxed(brackets), bed)) == 2
    wedges = [triangle(f"t{i}") for i in range(8)]
    plates = plan(wedges, bed)
    assert_prints(plates, wedges, bed)
    assert len(plates) == 2 and len(plan(boxed(wedges), bed)) == 4


def test_a_small_part_sits_in_a_rings_hole():
    parts = [ring("ring"), shaped("peg", Point(0, 0).buffer(9))]
    [plate] = plan(parts, bed_from(X1C))
    at = {o["id"]: o for o in plate["objects"]}
    hole = Polygon(placed(outline(parts[0]), at["ring"]).interiors[0])
    assert hole.contains(placed(outline(parts[1]), at["peg"]))


def test_a_part_turns_freely_only_when_that_helps():
    bed = bed_from(X1C)
    [plate] = plan([{"id": "stick", "name": "Stick", "size": [300, 20, 5]}], bed)
    assert plate["objects"][0]["turn_z"] % 90 != 0, "300 mm only fits across the 244 mm bed diagonally"
    parts = [{"id": f"p{i}", "name": f"P{i}", "size": [30 + i * 7, 20 + i * 3, 10]} for i in range(14)]
    assert all(o["turn_z"] in (0, 90, 180, 270) for pl in plan(parts, bed) for o in pl["objects"]), "boxes keep quarter turns"


def test_a_custom_layout_is_kept_and_a_placement_that_cant_print_moves_with_its_reason():
    bed = bed_from(X1C)
    parts = [shaped(pid, box(0, 0, w, d), **kw) for pid, w, d, kw in [
        ("a", 60, 40, {}), ("b", 60, 40, {}), ("c", 30, 30, {}), ("d", 10, 10, {}), ("e", 40, 40, {"material": "petg"}), ("f", 20, 20, {})]]  # fmt: skip
    layout = {"plates": [
        {"objects": [{"id": "a", "at": [60, 200], "turn_z": 15}, {"id": "b", "at": [62, 202], "turn_z": 0}, {"id": "c", "at": [300, 10], "turn_z": 0},
                     {"id": "d", "at": [12, 20], "turn_z": 0}, {"id": "gone", "at": [100, 100], "turn_z": 0}]},
        {"objects": [{"id": "gone_too", "at": [100, 100], "turn_z": 0}]},
    ]}  # fmt: skip
    plates = plan(parts, bed, layout)
    assert_prints(plates, parts, bed)
    first = {o["id"]: o for o in plates[0]["objects"]}
    assert first["a"] == {"id": "a", "at": [60.0, 200.0], "turn_z": 15, "custom": True}
    assert {m["id"]: m["reason"] for m in plates[0]["moved"]} == {"b": "overlap", "c": "outside", "d": "excluded"}
    assert set(first) == {"a", "b", "c", "d", "f"} and not any(first[i]["custom"] for i in "bcdf"), "moved and new parts fill the hand-made plate first"
    assert [[o["id"] for o in pl["objects"]] for pl in plates[1:]] == [["e"]], "another material gets a plate of its own; empty plates go"


def test_the_prime_tower_corner_stays_free_on_a_plate_of_two_colours():
    bed = bed_from(A1M, "A1 mini")
    squares = [{"id": f"s{i}", "name": f"S{i}", "size": [75, 75, 5], "plate": "Mix"} for i in range(4)]
    assert len(plan(squares, bed)) == 1, "one colour: four fill the bed, corners and all"
    two = [{**s, "color": ["#ff0000", "#0000ff"][i % 2]} for i, s in enumerate(squares)]
    plates = plan(two, bed)
    assert len(plates) == 2
    x0, _, _, y1 = bed.usable
    by_id = {p["id"]: p for p in two}
    for pl in plates:
        if len({by_id[o["id"]]["color"] for o in pl["objects"]}) < 2:
            continue  # one colour prints no tower
        assert prime_tower(pl, by_id, bed) == (x0 + 3, y1 - TOWER + 3), "back left, as the export puts it"
        spot = box(x0, y1 - TOWER, x0 + TOWER, y1)
        assert all(placed(outline(by_id[o["id"]]), o).distance(spot) >= TOWER_GAP - 1e-6 for o in pl["objects"])


def test_a_laid_out_part_carries_the_colours_its_extras_paint():
    part = {"name": "Board", "matrix": np.eye(4), "size": [200.0, 200.0, 6.0], "rotate": [0, 0, 0], "auto": False, "support": False,
            "pad": 0.0, "material": "pla", "color": "#E2C79C", "footprint": box(-100, -100, 100, 100)}  # fmt: skip
    assert "paint" not in laid_part(part) and laid_part(part)["color"] == "#e2c79c"
    assert laid_part({**part, "paint": ["#1C1A18", "#1c1a18", "#ffffff"]})["paint"] == ["#1c1a18", "#ffffff"]


def test_the_same_parts_always_get_the_same_plates():
    rng = np.random.default_rng(3)
    parts = [shaped(f"m{i}", box(0, 0, *rng.uniform(15, 90, 2)) if i % 3 else Point(0, 0).buffer(rng.uniform(8, 30)), color=["#111111", "#eeeeee"][i % 2]) for i in range(16)]
    assert plan(copy.deepcopy(parts), bed_from(X1C)) == plan(copy.deepcopy(parts), bed_from(X1C))


def test_footprint_keeps_holes_and_falls_back_to_the_box():
    mesh, _ = orient.placed(trimesh.creation.annulus(r_min=20, r_max=30, height=5, sections=128), [0, 0, 0])
    fp = footprint(mesh)
    assert len(fp.interiors) == 1
    true = Point(0, 0).buffer(30).difference(Point(0, 0).buffer(20))
    assert fp.contains(true.buffer(-0.2)) and true.buffer(0.6).contains(fp), "to about half a millimetre, hardly ever inside"
    wall = trimesh.Trimesh([[0, 0, 0], [10, 0, 0], [10, 0, 10]], [[0, 1, 2]])  # seen edge on from above
    assert footprint(wall).bounds == pytest.approx((-5, -0.125, 5, 0.125))


def write_parts(tmp_path):
    ell_mesh = trimesh.creation.extrude_polygon(Polygon([(0, 0), (90, 0), (90, 20), (20, 20), (20, 90), (0, 90)]), 6)
    hoop = trimesh.creation.annulus(r_min=24, r_max=34, height=5, sections=96)
    block = trimesh.creation.box([20, 14, 40])  # stands up as modelled: orient lays it down
    block.apply_translation([5, 5, 30])
    parts = []
    for pid, mesh, rotate, color in (("bracket", ell_mesh, [0, 0, 0], "#10b981"), ("hoop", hoop, [0, 0, 0], "#10b981"), ("block", block, None, "#ec4899")):
        mesh.export(tmp_path / f"{pid}.stl")
        parts.append({"id": pid, "name": pid.title(), "stl": str(tmp_path / f"{pid}.stl"), "rotate": rotate, "color": color})
    return parts


def test_the_orientation_cache_gives_the_same_part(tmp_path, monkeypatch):
    p = {**write_parts(tmp_path)[2], "material": "pla"}
    cold = prepare(p, 0.2, 0.2, [256, 256, 250], "X1C", tmp_path / "cache")
    assert len(list((tmp_path / "cache/orient").glob("*.json"))) == 1
    monkeypatch.setattr(orient, "choose", lambda *a, **k: pytest.fail("a cache hit doesn't score"))
    warm = prepare(p, 0.2, 0.2, [256, 256, 250], "X1C", tmp_path / "cache")
    for key in ("rotate", "auto", "candidate", "alternatives", "size", "pauses"):
        assert warm[key] == cold[key]
    assert np.array_equal(warm["matrix"], cold["matrix"]) and warm["footprint"].equals(cold["footprint"])


def run_plates(tmp_path, spec):
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    _run(_parser().parse_args(["plates", "--spec", str(tmp_path / "spec.json"), "--out", str(tmp_path / "plates.json")]))
    return json.loads((tmp_path / "plates.json").read_text())


@needs_openscad
def test_the_plates_command_lays_out_what_the_export_prints(tmp_path):
    spec = {"root": str(tmp_path), "title": "Probe", "file": str(tmp_path / "export/probe.3mf"), "cache_dir": str(tmp_path / "cache"),
            "printer": {"id": "x1c", "title": "Bambu Lab X1C"}, "parts": write_parts(tmp_path)}  # fmt: skip
    out = run_plates(tmp_path, spec)
    assert not (tmp_path / "export").exists(), "no 3MF, pictures or STLs"
    assert out["printer_id"] == "x1c" and out["spacing"] == SPACING and out["tower_gap"] == TOWER_GAP
    assert out["bed"] == {"size": [256.0, 256.0], "height": 250, "margin": 6.0, "usable": [6.0, 6.0, 250.0, 250.0], "exclude": []}
    [plate] = out["plates"]
    assert set(plate) == {"n", "name", "kind", "fill", "moved", "objects", "tower"} and plate["n"] == 1 and plate["moved"] == []
    assert plate["tower"] == [6.0, 205.0, 51.0, 250.0], "two colours: the prime tower's square, back left"
    assert {o["id"] for o in plate["objects"]} == {"bracket", "hoop", "block"}
    assert all(set(o) == {"id", "at", "turn_z", "custom"} and o["custom"] is False for o in plate["objects"])
    block = out["parts"]["block"]
    assert set(block) == {"name", "matrix", "size", "rotate", "auto", "support", "pad", "material", "color", "footprint"}
    assert len(block["matrix"]) == 16 and block["auto"] and block["material"] == "pla" and block["color"] == "#ec4899"
    m = np.array(block["matrix"]).reshape(4, 4)
    stl = trimesh.load_mesh(tmp_path / "block.stl")
    assert trimesh.transform_points(stl.vertices, m).min(axis=0)[2] == pytest.approx(0, abs=1e-6), "the matrix sets the STL on the bed"
    on_bed = trimesh.transform_points(stl.vertices, m)
    assert np.ptp(on_bed, axis=0) == pytest.approx(block["size"], abs=0.01)
    assert (on_bed.min(axis=0) + on_bed.max(axis=0))[:2] == pytest.approx([0, 0], abs=1e-6), "the STL as loaded, offset and all, lands centred"
    [hoop] = out["parts"]["hoop"]["footprint"]
    assert len(hoop["holes"]) == 1 and all(len(pt) == 2 for pt in hoop["outer"])
    assert [(i["code"], i["objects"]) for i in out["issues"]] == [("auto_orientation", ["block"])]

    # The export packs the same plates, and keeps a layout the user made from them.
    report = export3mf(tmp_path / "spec.json", tmp_path / "export")
    assert [{k: o[k] for k in ("id", "at", "turn_z", "custom")} for o in report["plates"][0]["objects"]] == plate["objects"]
    assert report["plates"][0]["fill"] == plate["fill"]
    again = run_plates(tmp_path, {**spec, "layout": {"plates": [{"objects": [{k: o[k] for k in ("id", "at", "turn_z")} for o in plate["objects"]]}]}})
    assert again["plates"][0]["objects"] == [{**o, "custom": True} for o in plate["objects"]]

    # The export prints a hand-made layout as made: each part where the user put it, to the
    # hundredth, and a part that can't print there moved to fit, saying why.
    at = {o["id"]: o for o in plate["objects"]}
    layout = {"plates": [
        {"objects": [{k: at["bracket"][k] for k in ("id", "at", "turn_z")}, {"id": "hoop", "at": [300, 10], "turn_z": 0}]},
        {"objects": [{"id": "block", "at": [128.25, 128.5], "turn_z": 45}]},
    ]}  # fmt: skip
    (tmp_path / "spec.json").write_text(json.dumps({**spec, "layout": layout}))
    first, second = export3mf(tmp_path / "spec.json", tmp_path / "export")["plates"]
    kept = {o["id"]: {k: o[k] for k in ("at", "turn_z", "custom")} for o in first["objects"] + second["objects"]}
    assert kept["bracket"] == {"at": at["bracket"]["at"], "turn_z": at["bracket"]["turn_z"], "custom": True}
    assert kept["block"] == {"at": [128.25, 128.5], "turn_z": 45, "custom": True}
    assert not kept["hoop"]["custom"] and [o["id"] for o in first["objects"]] == ["bracket", "hoop"], "moved onto the plate it was on"
    assert first["moved"] == [{"id": "hoop", "reason": "outside"}] and second["moved"] == []
