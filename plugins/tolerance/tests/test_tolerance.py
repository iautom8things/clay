"""tolerance: the coupon renders as closed, separate pieces; readings become a fit."""

import importlib.util
import os
import shutil
import subprocess
import sys

import pytest
import trimesh

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("tolerance_main", os.path.join(HERE, "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)
import coupon  # noqa: E402

REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
CATALOG = os.path.join(REPO, "priv", "hardware", "index.json")
BOSL2 = os.path.join(REPO, "plugins", "bosl2", "lib")


def params(**kw):
    p = {"mode": "record", "printer": "x1c", "material": "pla", "nominal": 6,
         "press": -1, "slip": -1, "free": -1, "hole": -1, "slop": -1, "steel": -1, "note": ""}
    return {**p, **kw}


def test_labels_read_as_printed():
    assert [coupon.label(g) for g in coupon.GAPS] == ["0", ".05", ".10", ".15", ".20", ".25", ".30", ".40"]


def test_readings_keep_only_what_was_read():
    fit, notes, warnings = main.readings(params(slip=0.15, press=0.05), CATALOG)
    assert fit == {"slip": 0.15, "press": 0.05}
    assert notes == [] and warnings == []


def test_a_steel_dowel_reading_sets_hole_against_the_catalog_allowance():
    # The catalog's 6 mm dowel slip hole is 6.25; the dowel slides into 6 + 2 * 0.15 = 6.30.
    fit, notes, _ = main.readings(params(steel=0.15), CATALOG)
    assert fit == {"hole": pytest.approx(0.05)}
    assert "slides at .15" in notes[0]


def test_odd_readings_warn_and_empty_ones_refuse():
    _, _, warnings = main.readings(params(slip=0.05, press=0.2), CATALOG)
    assert "looser than slip" in warnings[0]
    with pytest.raises(main.cp.UserError, match="Nothing to record"):
        main.readings(params(), CATALOG)
    with pytest.raises(main.cp.UserError, match="outside"):
        main.readings(params(hole=-0.5), CATALOG)


@pytest.mark.skipif(not shutil.which("openscad"), reason="needs openscad")
@pytest.mark.parametrize("piece", ["holes", "pegs", "hinges", "thread", "bolt"])
def test_each_piece_renders_closed(tmp_path, piece):
    if piece in ("thread", "bolt") and not os.path.isdir(os.path.join(BOSL2, "BOSL2")):
        pytest.skip("needs the bosl2 plugin")
    scad = {
        "holes": lambda: coupon.holes_scad(6, "X1C PLA"),
        "pegs": lambda: coupon.pegs_scad(6, "X1C PLA", -20),
        "hinges": lambda: coupon.hinges_scad("X1C PLA", 0, -40),
        "thread": lambda: coupon.thread_scad("X1C PLA", 27),
        "bolt": lambda: coupon.bolt_scad(62, 39),
    }[piece]()
    src, stl = tmp_path / f"{piece}.scad", tmp_path / f"{piece}.stl"
    src.write_text(scad)
    env = {**os.environ, "OPENSCADPATH": BOSL2}
    subprocess.run(["openscad", "--backend=manifold", "-o", str(stl), str(src)], check=True, env=env, capture_output=True)
    mesh = trimesh.load(stl, force="mesh")
    assert mesh.is_watertight
    # Each hinge is two bodies that turn on each other: 3 hinges, 6 bodies.
    assert len(mesh.split(only_watertight=False)) == (6 if piece == "hinges" else 1)


def test_the_hinge_gaps_are_the_ones_labelled(tmp_path):
    if not shutil.which("openscad"):
        pytest.skip("needs openscad")
    src, stl = tmp_path / "h.scad", tmp_path / "h.stl"
    src.write_text(coupon.hinges_scad("X1C PLA", 0, 0))
    subprocess.run(["openscad", "--backend=manifold", "-o", str(stl), str(src)], check=True, capture_output=True)
    bodies = sorted(trimesh.load(stl, force="mesh").split(only_watertight=False), key=lambda b: b.bounds[0][0])
    for k, gap in enumerate(coupon.HINGE_GAPS):
        a, b = bodies[2 * k], bodies[2 * k + 1]
        # The closest approach of the two leaves is the gap (the cones' normal gap, the knuckles' axial gap).
        d = trimesh.proximity.signed_distance(a, b.sample(20000, seed=1))
        assert -d.max() == pytest.approx(gap, abs=0.03)
