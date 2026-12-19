"""clay-py fasteners against small synthetic parts: a lid on a block, held by an M3 screw."""

import json
from pathlib import Path

import numpy as np
import pytest
from manifold3d import Manifold

from clay_py.fasteners import run
from clay_py.negative import to_trimesh

CATALOG = json.loads((Path(__file__).resolve().parents[2] / "priv/hardware/index.json").read_text())
ITEMS = {i["id"]: i for i in CATALOG["items"]}


def box(x0, y0, z0, x1, y1, z1) -> Manifold:
    return Manifold.cube((x1 - x0, y1 - y0, z1 - z0)).translate((x0, y0, z0))


def hole(d, z0, z1) -> Manifold:
    return Manifold.cylinder(z1 - z0, d / 2, d / 2, 48).translate((0, 0, z0))


def write(tmp_path, name, solid) -> str:
    path = tmp_path / f"{name}.stl"
    to_trimesh(solid).export(path)
    return str(path)


def eye(z=0.0, x=0.0):
    m = np.eye(4)
    m[0, 3], m[2, 3] = x, z
    return m.ravel().tolist()


def screw(item="m3_shcs", length=12, z=6.0, holes=None, copies=None, hid="screws"):
    return {"id": hid, "item": ITEMS[item], "length": length, "params": {}, "stl": "", "copies": copies or [eye(z)],
            "holes": holes or {}, "shapes": {}, "parent": "lid", "joint": None}


def check(tmp_path, parts, hardware):
    spec = {"parts": [{"id": i, "role": "part", "stl": write(tmp_path, i, s), "matrix": eye(), "print_up": [0, 0, 1]} for i, s in parts],
            "hardware": hardware}
    path = tmp_path / "spec.json"
    path.write_text(json.dumps(spec))
    return run(path, tmp_path / "out")


def codes(result, severity=None):
    return sorted({i["code"] for i in result["issues"] if severity in (None, i["severity"])})


# lid: 6 mm plate on z in [0, 6] with a 3.5 clearance hole; block below, z in [-20, 0]
LID = box(-15, -10, 0, 15, 10, 6) - hole(3.5, -1, 7)


def block(d=None, depth=20.0):
    b = box(-15, -10, -20, 15, 10, 0)
    return b - hole(d, -depth, 1) if d else b


def test_tap_hole_deep_enough_passes(tmp_path):
    r = check(tmp_path, [("lid", LID), ("base", block(2.5, 12))], [screw(length=16, holes={"lid": "clearance", "base": "tap"})])
    assert codes(r) == []
    base = next(p for p in r["fasteners"][0]["parts"] if p["id"] == "base")
    assert base["engage_mm"] == pytest.approx(10.0, abs=0.3)  # tip at z = -10


def test_modelled_thread_grips_and_needs_one_and_a_half_d(tmp_path):
    # an M8 lid on a block with a modelled thread: the hole is the thread's minor diameter plus BOSL2's 4 * slop
    lid = box(-15, -10, 0, 15, 10, 6) - hole(9.1, -1, 7)
    m8 = lambda length: screw("m8_shcs", length=length, holes={"lid": "clearance", "base": "thread"})
    deep = check(tmp_path, [("lid", lid), ("base", block(7.25, 25))], [m8(25)])
    assert codes(deep) == []
    short = check(tmp_path, [("lid", lid), ("base", block(7.25, 25))], [m8(16)])
    issue = next(i for i in short["issues"] if i["code"] == "short_engagement")
    assert "12" in issue["message"]  # 1.5 d for a modelled thread, not the tap's 2 d


def test_no_hole_in_the_block_is_hole_missing(tmp_path):
    r = check(tmp_path, [("lid", LID), ("base", block())], [screw(holes={"lid": "clearance"})])
    assert "hole_missing" in codes(r, "error")
    issue = next(i for i in r["issues"] if i["code"] == "hole_missing")
    assert issue["objects"] == ["screws", "base"]


def test_clearance_only_is_no_thread(tmp_path):
    r = check(tmp_path, [("lid", LID), ("base", block(3.5))], [screw(holes={"lid": "clearance", "base": "clearance"})])
    assert codes(r, "error") == ["no_thread"]
    assert "m3_insert" in next(i for i in r["issues"] if i["code"] == "no_thread")["fix"]


def test_short_tap_and_protruding_tip(tmp_path):
    # a 4 mm block: 1 mm of thread under a 6 mm lid with the screw seated on top, and the tip out the bottom
    thin = box(-15, -10, -4, 15, 10, 0) - hole(2.5, -5, 1)
    r = check(tmp_path, [("lid", LID), ("base", thin)], [screw(length=12, z=6.0, holes={"lid": "clearance", "base": "tap"})])
    assert "short_engagement" in codes(r, "error")
    assert "protrudes" in codes(r, "warning")
    protrude = next(i for i in r["issues"] if i["code"] == "protrudes")
    by = float(protrude["message"].split("comes ")[1].split(" mm")[0])
    assert by == pytest.approx(2.0, abs=0.15)  # sampled every 0.1 mm along the axis
    assert protrude["fix"] == "Use the 10 mm length."


def test_screw_pairs_with_insert_and_bottoms_out_without_relief(tmp_path):
    insert = {"id": "inserts", "item": ITEMS["m3_insert"], "length": None, "params": {}, "stl": "", "copies": [eye(0.0)],
              "holes": {"base": "insert"}, "shapes": {}, "parent": "base", "joint": None}
    base = block(4.0, 6.7)
    ok = check(tmp_path, [("lid", LID), ("base", base)], [screw(length=12, holes={"lid": "clearance"}), insert])
    assert codes(ok) == []
    assert ok["fasteners"][0]["pair"] == "inserts"

    long = check(tmp_path, [("lid", LID), ("base", base)], [screw(length=16, holes={"lid": "clearance"}), insert])
    assert "bottoms_out" in codes(long, "error")
    assert "hole_missing" not in codes(long)


def test_misaligned_nut(tmp_path):
    nut = {"id": "nut", "item": ITEMS["m3_nut"], "length": None, "params": {}, "stl": "", "copies": [eye(-14.0, x=1.0)],
           "holes": {}, "shapes": {}, "parent": "base", "joint": None}
    base = box(-15, -10, -14, 15, 10, 0) - hole(3.5, -15, 1)
    r = check(tmp_path, [("lid", LID), ("base", base)], [screw(length=25, holes={"lid": "clearance", "base": "clearance"}), nut])
    assert "misaligned" in codes(r, "error")
    assert r["fasteners"][0]["pair"] == "nut"


def test_thin_wall_near_an_edge(tmp_path):
    # the hole 2.3 mm from the block's edge: 0.55 mm of wall
    edge = box(-15, -10, -20, 15, 10, 0).translate((-12.7, 0, 0)) - hole(2.5, -12, 1)
    lid = box(-15, -10, 0, 15, 10, 6).translate((-12.7, 0, 0)) - hole(3.5, -1, 7)
    r = check(tmp_path, [("lid", lid), ("base", edge)], [screw(holes={"lid": "clearance", "base": "tap"})])
    assert "thin_wall" in codes(r, "warning")
    wall = next(p for p in r["fasteners"][0]["parts"] if p["id"] == "base")["min_wall_mm"]
    assert wall == pytest.approx(2.3 - 1.25, abs=0.1)


def test_floating_copy(tmp_path):
    r = check(tmp_path, [("lid", LID)], [screw(copies=[eye(200.0)])])
    assert codes(r) == ["floating"]


def test_spec_without_hardware(tmp_path):
    assert check(tmp_path, [("lid", LID)], []) == {"fasteners": [], "issues": []}
