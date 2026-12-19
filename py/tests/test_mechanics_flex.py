"""The compliance checks (docs/COMPLIANCE.md 6): each kind's equations against hand numbers,
and flex_checks on real meshes with the engagements `mechanics_catch.engage` measured for them
(recorded from real runs, so these tests don't depend on the sweep)."""

import math
from types import SimpleNamespace

import numpy as np
import pytest
from fixtures.flex import shapes as S

from clay_py import mechanics_flex as flex

MATS = {
    "pla": {"title": "PLA", "e_mpa": 2750, "strain_once": 0.020, "strain_repeat": 0.012, "z_frac": 0.30, "mu": 0.35, "mu_low": 0.25, "mu_high": 0.50, "uts_mpa": 50, "rest_strain": 0.0025, "density": 1.24},
    "petg": {"title": "PETG", "e_mpa": 1800, "strain_once": 0.035, "strain_repeat": 0.021, "z_frac": 0.39, "mu": 0.30, "mu_low": 0.25, "mu_high": 0.50, "uts_mpa": 45, "rest_strain": 0.005, "density": 1.27},
}
PLA = MATS["pla"]
LIMITS = {"push_n": 40.0, "hold_n": 2.0}
UP_FLAT = (-1, 0, 0)  # the trophy pin lies on its flat
TROPHY_HINTS = {"length": 5.95, "thickness": 1.6, "width": 3.5, "deflection": 0.25, "axis": [0, 0, -1], "bend": [0, -1, 0], "lead_angle": 30, "return_angle": 45, "repeat": False}


def catch(point, bend, y, lead=29.4, ret=47.7, rest=0.0, ring=False):
    return {"point_w": list(point), "bend_w": list(bend), "deflection_mm": y, "ring": ring, "lead_deg": lead, "return_deg": ret, "rest_mm": rest, "at_mm": 0.0}


def eng(joint, axis, catches, host=None):
    return {"joint": joint, "axis_w": list(axis), "axis_from": "flex.axis", "ok": True, "reason": None, "host": host, "catches": catches}


def check(bodies, joints, engs=(), fits=None):
    groups = [SimpleNamespace(objects=[b.id], ground=False, centroid=np.zeros(3)) for b in bodies]
    return flex.flex_checks(groups, {b.id: b for b in bodies}, joints, MATS, LIMITS, list(engs), fits)


def codes(issues, joint=None):
    return sorted({i["code"] for i in issues if joint is None or i["joint"] == joint})


def small(bid):
    return S.body(bid, S.cube([40, 40, 0], [5, 5, 5]))


# --- the equations ------------------------------------------------------------------


def test_pla_fatigue_curve():
    assert [flex.eps_cyc(PLA, n) * 100 for n in (1e2, 1e3, 1e4)] == pytest.approx([1.09, 0.72, 0.47], abs=0.012)


def test_bayer_push_force_example():
    # Bayer's PC example: μ 0.6, a 30° ramp: W / P = 1.8
    assert flex.mating_force(1.0, 0.6, 30) == pytest.approx(1.8, abs=0.01)
    assert flex.mating_force(1.0, 0.5, 64) is None  # past atan(1 / 0.5) it self-locks
    assert flex.self_lock_deg(0.5) == pytest.approx(63.4, abs=0.1) and flex.self_lock_deg(0.25) == pytest.approx(76.0, abs=0.1)


def test_a_180_degree_pla_hinge_needs_about_52_mm():
    assert flex.hinge_length(0.4, 180, 0.012) == pytest.approx(52.4, abs=0.2)
    assert flex.living_hinge(0.4, 180, 52.36) == pytest.approx(0.012, rel=1e-3)
    assert flex.living_hinge(0.4, 180, 26.18, webs=2) == pytest.approx(0.012, rel=1e-3)


def test_the_strain_limit():
    assert flex.strain_limit(PLA, False, None) == (0.02, "once")
    assert flex.strain_limit(PLA, True, None) == (0.012, "repeat")
    limit, basis = flex.strain_limit(PLA, True, 1000)
    assert (round(limit, 4), basis) == (0.0072, "cycles 1000")
    assert flex.strain_limit(PLA, False, None, f=1.0)[0] == pytest.approx(0.006)  # upright: z_frac
    assert flex.orient_factor(PLA, 0.5) == pytest.approx(0.65)  # a 45° beam
    assert flex.strain_limit(PLA, False, None, sharp=True)[0] == pytest.approx(0.02 / 1.5)
    assert flex.tolerance([0, 1, 0], [0, 0, 1], None) == 0.1
    assert flex.tolerance([0, 0, 1], [0, 0, 1], None) == 0.2
    assert flex.tolerance([0, 1, 0], [0, 0, 1], {"slop": 0.15, "source": "measured"}) == 0.15


def test_annular_and_torsion_equations():
    a = flex.annular(0.6, 20.0, 1.5, 2750, "inner", 0.5)
    assert a["strain"] == pytest.approx(0.03) and a["end_factor"] == 1.0
    k = 23.0 / 20.0
    assert a["x"] == pytest.approx(0.62 * ((k - 1) / (k + 1)) / ((k * k + 1) / (k * k - 1) + 0.35))
    assert a["p_n"] == pytest.approx(0.6 * 20 * 2750 * a["x"])
    far = flex.annular(0.6, 20.0, 1.5, 2750, "inner", 1.8 * math.sqrt(30) * 2)
    assert far["end_factor"] == pytest.approx(3.0)
    t = flex.torsion(0.1, 7.0, 2.0, 2.0, True, 2750)
    assert t["gamma"] == pytest.approx(1.0 * 0.1 / 7.0)
    sq = flex.torsion(0.1, 7.0, 2.0, 2.0, False, 2750)
    assert sq["gamma"] == pytest.approx(0.1 * 2.0 * (0.141 / 0.208) / 7.0)


def test_spring_and_bistable_tables():
    s = flex.flat_spring("serpentine", 4.0, 1.0, 20.0, 5.0, 2750, runs=5)
    assert s["strain"] == pytest.approx(6 * 0.8 * 0.5 / 400) and s["rate"] == pytest.approx(12 * 2750 * (5 / 12) / 8000 / 5)
    assert flex.flat_spring("cantilever", 1.0, 1.0, 20.0, 5.0, 2750)["strain"] == pytest.approx(3 * 0.5 / 400)
    assert flex.flat_spring("spiral", 0, 1.0, 100.0, 5.0, 2750, theta_deg=90)["strain"] == pytest.approx(math.pi / 2 / 200)
    b = flex.bistable(3.0, 1.0, 30.0, 5.0, 2750)
    assert b["strain"] == pytest.approx(2 * math.pi**2 * 3 / 900) and b["bistable"] and b["snap_n"] == pytest.approx(2 * b["back_n"])


# --- the trophy -----------------------------------------------------------------------


def trophy(hints=None):
    pin = S.body("snap_pin_1", S.stl("trophy_snap_pin.stl"), up=UP_FLAT)
    f = {"body": "snap_pin_1", "axis": [0, 0, 1], "axis_w": [0, 0, 1], **(hints or {})}
    joints = [
        {"id": "pin1_in_bottom", "type": "snap", "a": "snap_pin_1", "b": "ball_left", "flex": f},
        {"id": "top_on_pin1", "type": "snap", "a": "ball_right", "b": "snap_pin_1", "flex": f},
    ]
    low = [catch((0, 2.7, -8.6), (0, -1, 0), 0.242), catch((0, -2.7, -8.6), (0, 1, 0), 0.252)]
    high = [catch((0, 2.7, 8.6), (0, -1, 0), 0.252, ret=46.7), catch((0, -2.7, 8.6), (0, 1, 0), 0.252, ret=45.4)]
    engs = [eng("pin1_in_bottom", [0, 0, -1], low, "ball_left"), eng("top_on_pin1", [0, 0, 1], high, "ball_right")]
    bodies = [pin, S.body("ball_left", S.cube([30, 0, 0], [60, 40, 20])), S.body("ball_right", S.cube([30, 0, 30], [60, 40, 20]))]
    return check(bodies, joints, engs)


def test_legacy_trophy_fixture_is_measured_and_flags_tight_strain():
    numbers, issues = trophy()
    assert "overstrained" in codes(issues)
    assert "flex_on_big_part" not in codes(issues) and "flex_upright" not in codes(issues)
    for row in numbers.values():
        assert row["measured"] and row["kind"] == "cantilever" and row["catches"] == 2
        assert 6.8 <= row["length_mm"] <= 7.3 and row["thickness_mm"] == pytest.approx(1.6, abs=0.02)
        assert row["strain"] > row["limit"] and row["basis"] == "once" and row["tol_mm"] == 0.2
        assert row["slot_mm"] == pytest.approx(1.8) and not row["across_layers"]
        for prong in row["prongs"]:
            assert prong["force_n"] == pytest.approx(5.0, rel=0.1)  # about 5 N per prong
        assert 11 <= row["push_n"] <= 17  # two prongs, μ 0.5 on a 29° ramp
        assert row["pull_n"] > row["push_n"] and row["hold_n"] < 5
        assert "weak_hold" in codes(issues)


def test_the_trophys_typed_numbers_do_not_match_its_pins():
    numbers, issues = trophy(TROPHY_HINTS)
    [m] = [i for i in issues if i["code"] == "flex_mismatch" and i["joint"] == "pin1_in_bottom"]
    assert "length 5.95 mm, measured 7.2" in m["message"] and m["message"].startswith("snap_pin_1 (its end in ball_left):")
    assert "thickness" not in m["message"] and "deflection" not in m["message"]
    assert numbers["pin1_in_bottom"]["declared"]["length"] == 5.95


# --- the diagnosis fixtures -------------------------------------------------------------


def lid_hook(up, hints=None):
    lid = S.body("lid", S.stl("f3_lid.stl"), up=up)
    f = {"body": "lid", **(hints or {})}
    joints = [{"id": "lid_snap", "type": "snap", "a": "lid", "b": "box", "flex": f}]
    e = eng("lid_snap", [0, 0, -1], [catch((18.25, 0, 9.975), (-1, 0, 0), 0.5, lead=27.6, ret=60)], "box")
    return check([lid, small("box")], joints, [e])


def test_f3c_a_hook_printed_upright_is_derated_and_its_wrong_axis_reported():
    numbers, issues = lid_hook((0, 0, 1), {"axis": [1, 0, 0], "axis_w": [1, 0, 0]})
    row = numbers["lid_snap"]
    assert row["orient"] == pytest.approx(0.3) and row["across_layers"]
    assert row["limit"] == pytest.approx(0.02 * 0.3 / 1.5)  # upright, and a sharp root
    assert {"flex_upright", "overstrained", "sharp_root", "flex_mismatch"} <= set(codes(issues))
    [m] = [i for i in issues if i["code"] == "flex_mismatch"]
    assert "axis [1, 0, 0]" in m["message"] and "90° off" in m["message"]


def test_the_same_hook_printed_on_its_side_passes():
    numbers, issues = lid_hook((0, 1, 0))
    assert numbers["lid_snap"]["orient"] == 1.0 and "overstrained" not in codes(issues) and "flex_upright" not in codes(issues)


def pin_in_block(stl, z, catches):
    pin = S.body("pin", S.stl(stl), up=UP_FLAT, translate=(0, 0, z))
    f = {"body": "pin", "length": 6.85, "thickness": 1.6, "width": 3.5, "deflection": 0.25, "axis": [0, 0, -1], "axis_w": [0, 0, -1]}
    joints = [{"id": "pin_in_block", "type": "snap", "a": "pin", "b": "block", "flex": f}]
    return check([pin, S.body("block", S.cube([-10, -10, 0], [20, 20, 15]))], joints, [eng("pin_in_block", [0, 0, -1], catches, "block")])


def test_f5_a_deep_lip_is_overstrained_and_mismatched():
    numbers, issues = pin_in_block("f5_pin.stl", 15, [catch((0.038, -2.602, 7.042), (0, 1, 0), 0.694, lead=46.9), catch((-0.007, 2.628, 7.029), (0, -1, 0), 0.694, lead=46.9)])
    row = numbers["pin_in_block"]
    assert row["deflection_mm"] == pytest.approx(0.70, abs=0.01) and row["strain"] == pytest.approx(0.0446, abs=0.001)
    assert {"overstrained", "flex_mismatch"} <= set(codes(issues))
    [o] = [i for i in issues if i["code"] == "overstrained"]
    assert o["message"].startswith("pin: its prongs bend 0.89 mm at the tight end") and "Lengthen the prongs to" in o["fix"]


def test_f6_a_small_pin_is_overstrained():
    numbers, issues = pin_in_block("f6_pin.stl", 10, [catch((0, -1.482, 5.774), (0, 1, 0), 0.196, lead=27.8, ret=42.1), catch((0, 1.483, 5.773), (0, -1, 0), 0.196, lead=27.8, ret=42.1)])
    assert numbers["pin_in_block"]["strain"] > 0.02 and "overstrained" in codes(issues)


def test_f7_the_annular_cap_is_overstrained_in_its_hoop():
    cap = S.body("cap", S.stl("f7_cap.stl"), up=(0, 0, -1))
    joints = [{"id": "cap_on_tube", "type": "snap", "a": "cap", "b": "tube", "flex": {"body": "cap", "kind": "annular"}}]
    e = eng("cap_on_tube", [0, 0, -1], [catch((0, 0, 12.775), (-1, 0, 0), 0.305, lead=26.6, ret=26.6, ring=True)], "tube")
    numbers, issues = check([cap, small("tube")], joints, [e])
    row = numbers["cap_on_tube"]
    assert row["kind"] == "annular" and row["d_mm"] == pytest.approx(20.2, abs=0.05) and row["wall_mm"] == pytest.approx(1.5, abs=0.05)
    assert row["strain_nominal"] == pytest.approx(0.030, abs=0.001) and row["strain"] == pytest.approx(0.050, abs=0.001)
    [o] = [i for i in issues if i["code"] == "overstrained"]
    assert "Slit the skirt into 4 or more fingers" in o["fix"] and not row["across_layers"]


def test_a_cantilever_catch_on_a_ring_is_treated_as_annular():
    cap = S.body("cap", S.stl("f7_cap.stl"), up=(0, 0, -1))
    joints = [{"id": "cap_on_tube", "type": "snap", "a": "cap", "b": "tube", "flex": {"body": "cap"}}]
    e = eng("cap_on_tube", [0, 0, -1], [catch((0, 0, 12.775), (-1, 0, 0), 0.305, ring=True)], "tube")
    numbers, _ = check([cap, small("tube")], joints, [e])
    assert numbers["cap_on_tube"]["kind"] == "annular"


def hinge(up, material="pla", travel=(0, 180), solid=None):
    case = S.body("case", solid or S.flat_hinge(), up=up, material=material)
    joints = [{"id": "lid_hinge", "type": "flexure", "a": "case", "axis_w": [1, 0, 0], "origin_w": [15, 0, 0.2], "travel": list(travel), "flex": {"body": "case", "kind": "living_hinge"}}]
    return check([case], joints)


def test_f4_a_flat_pla_living_hinge_is_checked_by_its_length():
    numbers, issues = hinge((0, 0, 1))
    row = numbers["lid_hinge"]
    assert row["thickness_mm"] == pytest.approx(0.4, abs=0.03) and row["length_mm"] == pytest.approx(1.0, abs=0.1)
    assert row["strain"] == pytest.approx(flex.living_hinge(0.4, 180, row["length_mm"]), rel=0.05)
    assert row["basis"] == "cycles 1000" and row["limit"] == pytest.approx(0.0072, abs=1e-4) and row["cycles"] == 1000
    assert "overstrained" in codes(issues) and "across_layers" not in codes(issues)
    [o] = [i for i in issues if i["code"] == "overstrained"]
    assert "Lengthen the web to" in o["fix"] and o["message"].startswith("case: its 0.4 mm by")


def test_f4b_the_same_hinge_printed_upright_bends_across_layers():
    _, issues = hinge((0, 1, 0))
    assert "across_layers" in codes(issues)


def test_a_long_petg_hinge_for_a_small_turn_passes():
    numbers, issues = hinge((0, 0, 1), material="petg", travel=(0, 5), solid=S.flat_hinge(gap=3.0))
    assert numbers["lid_hinge"]["strain"] < numbers["lid_hinge"]["limit"] and not codes(issues)


# --- the new fixtures -------------------------------------------------------------------


def test_f9_a_catch_on_a_solid_boss_finds_no_flex():
    part = S.body("plug", S.boss())
    joints = [{"id": "plug_in", "type": "snap", "a": "plug", "b": "socket", "flex": {"body": "plug"}}]
    _, issues = check([part, small("socket")], joints, [eng("plug_in", [0, 0, 1], [catch((3.2, 0, 3), (1, 0, 0), 0.3)])])
    assert codes(issues) == ["no_flex_found"]


def test_f10_a_split_pin_with_a_narrow_slot_closes():
    pin = S.body("pin", S.split_pin(slot=0.3))
    joints = [{"id": "pin_in", "type": "snap", "a": "pin", "b": "block", "flex": {"body": "pin"}}]
    e = eng("pin_in", [0, 0, -1], [catch((1.9, 0, 7.7), (-1, 0, 0), 0.25), catch((-1.9, 0, 7.7), (1, 0, 0), 0.25)])
    _, issues = check([pin, small("block")], joints, [e])
    [s] = [i for i in issues if i["code"] == "slot_closes"]
    assert "close 0.9 mm" in s["message"] and "slot between them is 0.3 mm" in s["message"] and "1.2 mm" in s["fix"]


def big_lid():
    return S.straight_hook() + S.cube([-30, -20, -40], [60, 40, 35])


def test_f11_a_big_part_carrying_the_hook_is_warned():
    lid = S.body("lid", big_lid(), up=(0, 1, 0))
    joints = [{"id": "lid_snap", "type": "snap", "a": "lid", "b": "box", "flex": {"body": "lid"}}]
    _, issues = check([lid, small("box")], joints, [eng("lid_snap", [0, 0, -1], [catch((2.9, 3, 20.7), (-1, 0, 0), 0.5, ret=45)])])
    [w] = [i for i in issues if i["code"] == "flex_on_big_part"]
    assert w["message"].startswith("lid carries the bending catch and is a 8") and "snap pin or clip" in w["fix"]


def test_a_straight_hook_matches_the_hand_numbers_end_to_end():
    lid = S.body("lid", S.straight_hook(), up=(0, 1, 0))
    joints = [{"id": "lid_snap", "type": "snap", "a": "lid", "b": "box", "flex": {"body": "lid", "repeat": True}}]
    numbers, issues = check([lid, small("box")], joints, [eng("lid_snap", [0, 0, -1], [catch((2.9, 3, 20.7), (-1, 0, 0), 1.0, lead=30, ret=45)])])
    row = numbers["lid_snap"]
    length = row["length_mm"]
    assert row["strain"] == pytest.approx(1.5 * 2 * 1.2 / length**2, rel=0.01)  # at bend + 0.2
    p = 2750 * 6 * 8 * 1.0 / (4 * length**3)
    assert row["push_n"] == pytest.approx(flex.mating_force(p, 0.5, 30), rel=0.02)
    assert row["pull_n"] == pytest.approx(flex.mating_force(p, 0.25, 45), rel=0.02)
    assert row["side_play_mm"] == pytest.approx(2 * length**3 / (3 * 2750 * 2 * 6**3 / 12), rel=0.02)
    assert row["basis"] == "repeat" and row["limit"] == pytest.approx(0.012 / 1.5)  # sharp root
    assert "sharp_root" in codes(issues)


def test_a_seated_catch_still_bent_is_preloaded():
    lid = S.body("lid", S.straight_hook(), up=(0, 1, 0))
    joints = [{"id": "lid_snap", "type": "snap", "a": "lid", "b": "box", "flex": {"body": "lid"}}]
    _, issues = check([lid, small("box")], joints, [eng("lid_snap", [0, 0, -1], [catch((2.9, 3, 20.7), (-1, 0, 0), 1.0, rest=0.5)])])
    assert "preloaded" in codes(issues)


def test_a_ratchet_detent_locks_one_way():
    lid = S.body("pawl", S.straight_hook(), up=(0, 1, 0))
    joints = [{"id": "ratchet", "type": "detent", "a": "rack", "b": "pawl", "flex": {"body": "pawl"}}]
    numbers, issues = check([lid, small("rack")], joints, [eng("ratchet", [0, 0, -1], [catch((2.9, 3, 20.7), (-1, 0, 0), 0.5, ret=88)])])
    [p] = [i for i in issues if i["code"] == "permanent_catch"]
    assert "locks one way" in p["message"] and p["severity"] == "warning"
    assert numbers["ratchet"]["basis"] == "cycles 100"


def test_grip_fins_report_their_hold():
    fins = S.body("socket", S.straight_hook(), up=(0, 1, 0))
    joints = [{"id": "handle_fins", "type": "press", "a": "handle", "b": "socket", "flex": {"body": "socket", "kind": "fins", "repeat": True}}]
    numbers, issues = check([fins, small("handle")], joints, [eng("handle_fins", [0, 0, -1], [catch((2.9, 3, 20.7), (-1, 0, 0), 0.3, rest=0.3, ret=0)])])
    row = numbers["handle_fins"]
    assert row["pull_n"] == pytest.approx(0.25 * 2750 * 6 * 8 * 0.3 / (4 * row["length_mm"] ** 3), abs=0.05)
    assert "preloaded" not in codes(issues)
    assert any("creep" in n for n in row["notes"])


def test_crush_ribs_keep_to_their_band_and_work_once():
    part = S.body("socket", S.straight_hook())
    joints = [{"id": "ribs", "type": "press", "a": "peg", "b": "socket", "flex": {"body": "socket", "kind": "crush_ribs", "repeat": True}}]
    _, issues = check([part, small("peg")], joints, [eng("ribs", [0, 0, -1], [catch((0, 0, 0), (1, 0, 0), 0.6), catch((0, 0, 0), (1, 0, 0), 0.02)])])
    assert codes(issues) == ["catch_shallow", "stiff", "weak_hold"]


def test_a_printed_serpentine_spring():
    part = S.body("housing", S.serpentine())
    joints = [{"id": "latch_spring", "type": "spring", "a": "latch", "b": "housing", "axis_w": [0, 1, 0], "travel": [0, 2], "flex": {"body": "housing", "kind": "spring"}}]
    numbers, issues = check([part, small("latch")], joints)
    row = numbers["latch_spring"]
    assert row["runs"] == 5 and row["length_mm"] == pytest.approx(20, abs=0.1) and row["thickness_mm"] == pytest.approx(1.0, abs=0.05)
    assert row["strain"] == pytest.approx(6 * 0.4 * row["thickness_mm"] / 2 / row["length_mm"] ** 2, rel=0.01)  # 2 mm over 5 runs
    assert row["limit"] == pytest.approx(flex.eps_cyc(PLA, 10_000), rel=1e-3)
    assert row["rate_n_mm"] == pytest.approx(12 * 2750 * 5 * row["thickness_mm"] ** 3 / 12 / row["length_mm"] ** 3 / 5, rel=0.01)
    assert not codes(issues)


def test_a_bistable_beam_uses_the_declared_apex():
    beam = S.body("switch", S.cube([0, 0, 0], [30, 1, 5]) + S.cube([-5, -5, 0], [5, 11, 5]) + S.cube([30, -5, 0], [5, 11, 5]))
    joints = [{"id": "click", "type": "flexure", "a": "switch", "flex": {"body": "switch", "kind": "bistable", "deflection": 3.0}}]
    numbers, _ = check([beam], joints)
    row = numbers["click"]
    assert row["apex_mm"] == 3.0 and row["thickness_mm"] == pytest.approx(1.0, abs=0.05)
    assert row["strain"] == pytest.approx(2 * math.pi**2 * 3 * row["thickness_mm"] / row["length_mm"] ** 2, rel=1e-3)
    assert any("test piece" in n for n in row["notes"])


def test_a_torsion_rocker():
    part = S.body("latch", S.torsion_rocker(), up=(0, 0, 1))
    f = {"body": "latch", "kind": "torsion", "axis_w": [1, 0, 0]}
    joints = [{"id": "rocker", "type": "snap", "a": "lid", "b": "latch", "origin_w": [0, 0, 5], "flex": f}]
    numbers, issues = check([part, small("lid")], joints, [eng("rocker", [0, 0, -1], [catch((0, 9, 6), (0, 0, 1), 0.5, ret=45)])])
    row = numbers["rocker"]
    arm = math.hypot(9, 1)
    phi = math.asin((0.5 + 0.2) / arm)  # the bend runs along print Z: one layer of tolerance
    assert row["length_mm"] == pytest.approx(7.0, abs=0.1) and row["shear"]
    assert row["strain"] == pytest.approx(1.0 * phi / 7.0, rel=0.02) and row["limit"] == pytest.approx(1.35 * 0.02)
    assert "overstrained" not in codes(issues)


def test_without_an_engagement_the_hints_are_used_and_flagged():
    lid = S.body("lid", S.straight_hook(), up=(0, 1, 0))
    f = {"body": "lid", "length": 20, "thickness": 2, "width": 6, "deflection": 1, "axis": [0, 0, -1], "lead_angle": 30, "return_angle": 45}
    numbers, issues = check([lid, small("box")], [{"id": "lid_snap", "type": "snap", "a": "lid", "b": "box", "flex": f}])
    row = numbers["lid_snap"]
    assert not row["measured"] and row["strain"] == pytest.approx(1.5 * 2 * 1.2 / 400, rel=1e-3)
    assert "flex_unmeasured" in codes(issues)


@pytest.mark.parametrize("y, ret, expected", [(0.05, 90, "weak_hold"), (0.5, None, "hold_unmeasured")])
def test_lost_overlap_or_unknown_return_cannot_pass_retention(y, ret, expected):
    lid = S.body("lid", S.straight_hook(), up=(0, 1, 0))
    joints = [{"id": "snap", "type": "snap", "a": "lid", "b": "box", "flex": {"body": "lid"}}]
    numbers, issues = check([lid, small("box")], joints, [eng("snap", [0, 0, -1], [catch((2.9, 3, 20.7), (-1, 0, 0), y, ret=ret)])])
    assert expected in codes(issues)
    if y < .2:
        assert numbers["snap"]["hold_n"] == 0
        assert "permanent_catch" not in codes(issues)
    else:
        assert numbers["snap"]["hold_n"] is None
