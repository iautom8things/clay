"""How compliant joints go on, measured from the meshes (docs/COMPLIANCE.md 4.1), on the
fixtures of tests/fixtures/compliant (make.py draws them; specs.json places them)."""

import json
from pathlib import Path

import numpy as np
import pytest
import trimesh

from clay_py import mechanics_catch as catch
from clay_py.mechanics_common import LIMITS, compliant, joints_of
from clay_py.mechanics_world import load_bodies, place, translation

FIXTURES = Path(__file__).parent / "fixtures" / "compliant"
SPECS = json.loads((FIXTURES / "specs.json").read_text())
MATERIALS = {"pla": {"e_mpa": 2750, "mu_high": 0.5, "density": 1.24}}


def fixture(name: str) -> tuple[dict, dict, list[dict]]:
    s = SPECS[name]
    spec = {**s, "bodies": [{**b, "stl": str(FIXTURES / b["stl"])} for b in s["bodies"]], "materials": MATERIALS}
    return spec, load_bodies(spec, {}), joints_of(spec)


def engage(name: str, joint: str | None = None) -> dict:
    spec, bodies, joints = fixture(name)
    j = next(j for j in joints if compliant(j) and (joint is None or j["id"] == joint))
    return catch.engage(j, bodies, LIMITS, spec.get("fits"), joints, MATERIALS)


def test_a_split_pin_has_one_catch_per_prong_each_bending_its_real_amount():
    # The old check read the spread of both prongs' overlap together: 5.7 mm for 0.25 mm
    e = engage("f1_pin_block")
    assert e["ok"] and e["axis_from"] == "flex.axis"
    assert e["axis_w"] == pytest.approx([0, 0, -1], abs=1e-6)
    assert len(e["catches"]) == 2
    for c in e["catches"]:
        assert c["deflection_mm"] == pytest.approx(0.25, abs=0.03)
        assert not c["ring"]
        assert 20 < c["lead_deg"] < 40  # the bulb's 28° nose and the hole's chamfer
        assert c["rest_mm"] == 0
    # each prong bends toward the slot: opposite ways, across the pin
    a, b = (np.array(c["bend_w"]) for c in e["catches"])
    assert a @ b == pytest.approx(-1, abs=0.05) and abs(a[2]) < 0.05
    assert e["rest_gap_mm"] == pytest.approx(0.1, abs=0.03)  # the neck's 0.1 mm fit


def test_a_deeper_lip_measures_deeper_whatever_the_joint_says():
    assert [c["deflection_mm"] for c in engage("f5_pin_lip_mismatch")["catches"]] == pytest.approx([0.7, 0.7], abs=0.03)


def test_hooks_found_without_an_axis_by_searching():
    e = engage("f3_lid_two_hooks")
    assert e["ok"] and e["axis_from"] == "searched"
    assert e["axis_w"] == pytest.approx([0, 0, -1], abs=1e-6)
    assert [c["deflection_mm"] for c in e["catches"]] == pytest.approx([0.5, 0.5], abs=0.03)
    for c in e["catches"]:
        assert c["lead_deg"] == pytest.approx(22, abs=3)  # the barb's ramp
        assert c["return_deg"] > 76  # its flat top locks


def test_a_wrong_axis_hint_falls_back_to_the_measured_axis():
    e = engage("f3c_lid_hook_layers_lie")
    assert e["ok"] and e["axis_from"] == "searched" and e["axis_w"] == pytest.approx([0, 0, -1], abs=1e-6)


def test_a_square_barb_cant_be_pushed_on():
    e = engage("f8_hook_wall")
    assert not e["ok"] and e["reason"] == "wall"
    assert max(c["lead_deg"] for c in e["catches"]) > 63
    [issue] = catch.issues_of([e], fixture("f8_hook_wall")[1], None, set())
    assert issue["code"] == "snap_blocked" and issue["severity"] == "error"
    assert issue["message"].startswith("lid can't be pushed onto box: its catch meets a flat face")


def test_a_cap_over_a_bead_is_one_ring_catch_bending_radially():
    e = engage("f7_annular_cap")
    [c] = e["catches"]
    assert c["ring"] and e["ok"]
    assert c["deflection_mm"] == pytest.approx(0.3, abs=0.03)  # 10.4 bead in a 10.1 skirt
    assert c["lead_deg"] == pytest.approx(26.6, abs=3) and c["return_deg"] == pytest.approx(26.6, abs=3)


def test_grip_fins_are_six_catches_each_preloaded_at_rest():
    e = engage("f12_grip_fins")
    assert e["ok"] and len(e["catches"]) == 6
    for c in e["catches"]:
        assert c["deflection_mm"] == pytest.approx(0.15, abs=0.03)
        assert c["rest_mm"] == pytest.approx(0.15, abs=0.03)


def test_a_ratchet_measures_a_catch_per_tooth_along_its_slide():
    e = engage("f13_ratchet")
    assert e["axis_from"] == "moving joint" and e["axis_w"] == pytest.approx([-1, 0, 0], abs=1e-6)
    assert e["ok"] and len(e["catches"]) == 4
    for c in e["catches"]:
        assert c["deflection_mm"] == pytest.approx(0.5, abs=0.03)
        assert c["lead_deg"] < 30 and c["return_deg"] > 76  # ramps in, sheer out: one way


def test_a_connector_pinned_tighter_than_the_slip_fit_is_flagged():
    spec, bodies, _ = fixture("f1_pin_block")
    e = engage("f1_pin_block")
    [issue] = catch.issues_of([e], bodies, None, {"pin"})
    assert issue["code"] == "tight_fit" and issue["severity"] == "warning"
    assert "0.10 mm from block's hole wall" in issue["message"] and "0.15 mm" in issue["message"]
    measured = {"pla": {"slip": 0.08, "slop": 0.1, "source": "measured"}}
    assert catch.issues_of([e], bodies, measured, {"pin"}) == []


def test_a_block_gripping_two_rods_is_not_flagged_tight():
    # A block whose fins hold two rods is the flex body to two parts, so it counts as a
    # connector, but fins are meant to touch the rod they grip.
    _, bodies, _ = fixture("f12_grip_fins")
    assert catch.issues_of([engage("f12_grip_fins")], bodies, None, {"block"}) == []


def test_passable_takes_a_piece_on_a_catch_within_its_bend_and_nothing_else():
    _, bodies, _ = fixture("f1_pin_block")
    e = engage("f1_pin_block")
    pin, block = bodies["pin"].solid, bodies["block"].solid
    up = np.array([0, 0, 1.0])
    moved = place(pin, translation(up * 0.7))  # the bulbs in the neck
    found = catch.pieces(moved ^ block, LIMITS["catch_mm3"])
    assert len(found) == 2
    for piece in found:
        ok, k = catch.passable(piece, up, [e], LIMITS, moved={"pin"}, delta=up * 0.7, mover=moved, other=block)
        assert ok and k["joint"] == "pin_in_block"
        # sideways it is not the catch: a pin can't bend its way out through a wall
        ok, _ = catch.passable(piece, np.array([1.0, 0, 0]), [e], LIMITS, moved={"pin"}, delta=up * 0.7)
        assert not ok
    # a lump of rigid plastic where no catch was measured blocks
    lump = trimesh.creation.box([1, 1, 1])
    lump.apply_translation([6, 6, 10])
    assert catch.passable(lump, up, [e], LIMITS)[0] is False


def _barb(return_deg: float, lead_deg: float = 30.0, h: float = 1.6, depth: float = 0.4, top: float = 12.0, b: float = 5.0):
    """A 1.6 mm beam with a 0.4 mm barb whose faces are lead_deg and return_deg off the beam,
    and a lip resting 0.02 mm over its return face."""
    from types import SimpleNamespace

    from manifold3d import CrossSection, Manifold

    lead = depth / np.tan(np.radians(lead_deg))
    ret = depth / np.tan(np.radians(return_deg)) if return_deg < 89.9 else 0.0
    pts = [(0, -3), (h, -3), (h, top - lead), (h + depth, top), (h + depth, top + 0.05), (h, top + 0.05 + ret), (h, top + ret + 1.5), (0, top + ret + 1.5)]
    cs = CrossSection([pts]) if CrossSection([pts]).area() > 0 else CrossSection([pts[::-1]])
    hook = cs.extrude(b).rotate([90, 0, 0]).translate([0, b, 0]) + Manifold.cube([7.6, b + 4, 3]).translate([-6, -2, -6])
    lip = Manifold.cube([4, b + 4, 3]).translate([h + 0.02, -2, top + 0.05 + ret + 0.02])
    bodies = {"hook": SimpleNamespace(id="hook", solid=hook, material="pla"), "box": SimpleNamespace(id="box", solid=lip, material="pla")}
    j = {"id": "j", "type": "snap", "a": "hook", "b": "box", "flex": {"body": "hook"}, "axis_w": [0, 0, -1]}
    return catch.engage(j, bodies, LIMITS, None, [j], {"pla": {"mu_high": 0.5, "mu_low": 0.25}})


@pytest.mark.parametrize("face", [30, 45, 55, 70])
def test_a_barbs_faces_read_within_a_few_degrees(face):
    [c] = _barb(face)["catches"]
    assert c["deflection_mm"] == pytest.approx(0.38, abs=0.03)
    assert c["return_deg"] == pytest.approx(face, abs=4)
    assert c["lead_deg"] == pytest.approx(30, abs=4)


def test_a_square_return_face_reads_as_locking():
    [c] = _barb(90)["catches"]
    assert c["return_deg"] > 80
