"""Measuring compliant features from meshes (docs/COMPLIANCE.md 4), against hand calculations."""

import math

import pytest
from fixtures.flex import shapes as S

from clay_py import mechanics_flex as flex
from clay_py import mechanics_measure as measure

E = 2750.0


def test_a_constant_beam_measures_as_the_textbook_rectangle():
    b = measure.beam_at(S.straight_hook(), [0, 0, 1], [2.9, 3, 20.7], [1, 0, 0])
    assert b["length_mm"] == pytest.approx(20.0, abs=0.06)
    assert b["h_mm"] == pytest.approx(2.0, abs=0.01)
    s, area, i_mm4, c, h, w = b["sections"][3]
    assert (area, i_mm4, c, h, w) == pytest.approx((12.0, 6 * 2**3 / 12, 1.0, 2.0, 6.0), abs=1e-3)
    assert b["merge"] == "body" and b["root_radius_mm"] == 0.0 and not b["round_root"]
    m = flex.cantilever(b["sections"], E)
    # ε = 1.5 h y / L², P = E b h³ y / (4 L³), per mm of bend
    assert m["strain_per_mm"] == pytest.approx(1.5 * 2 / b["length_mm"] ** 2, rel=0.01)
    assert m["n_per_mm"] == pytest.approx(E * 6 * 8 / (4 * b["length_mm"] ** 3), rel=0.01)
    assert m["peak_at_mm"] < 0.1  # at the root


def test_a_tapered_beam_matches_bayers_design_2():
    b = measure.beam_at(S.tapered_hook(), [0, 1, 0], [1.5, 20.7, 3], [1, 0, 0])
    assert b["length_mm"] == pytest.approx(20.0, abs=0.06)
    first, end = b["sections"][0], b["sections"][-3]
    assert first[4] == pytest.approx(2.0, abs=0.01) and end[4] == pytest.approx(1.0, abs=0.01)
    m = flex.cantilever(b["sections"], E)
    # Bayer: y = 1.09 ε L² / h for a thickness tapering to h / 2
    assert m["strain_per_mm"] == pytest.approx(2.0 / (1.09 * b["length_mm"] ** 2), rel=0.02)
    assert b["root_radius_mm"] < 0.5  # a taper is not a fillet


def test_the_trophy_pin_measures_its_real_prongs():
    pin = S.stl("trophy_snap_pin.stl")
    for y in (2.7, -2.7):
        b = measure.beam_at(pin, [0, 0, 1], [0, y, -8.6], [0, 1, 0])
        assert 6.8 <= b["length_mm"] <= 7.3
        assert b["h_mm"] == pytest.approx(1.6, abs=0.02) and b["sections"][-1][5] == pytest.approx(3.5, abs=0.01)
        assert b["slot_mm"] == pytest.approx(1.8, abs=0.01) and b["round_root"]
        assert b["root_radius_mm"] == pytest.approx(0.9, abs=0.1)  # the slot ends in a 1.8 mm round
        m = flex.cantilever(b["sections"], E)
        # the engineering probe: 4.9 N and 1.18 % at 0.234 mm (eng note 13.1)
        assert m["n_per_mm"] * 0.234 == pytest.approx(4.9, rel=0.05)
        assert m["strain_per_mm"] * 0.234 == pytest.approx(0.0118, rel=0.05)


def test_a_slotted_pin_finger_is_an_annular_sector():
    pin = S.slotted_pin()
    b = measure.beam_at(pin, [0, 0, 1], [3.2, 0, 11.7], [1, 0, 0])
    area, xbar, i_c = S.sector_moments(2.0, 3.0, math.radians(35))
    _, a, i_mm4, c, _, _ = b["sections"][2]
    assert (a, i_mm4, c) == pytest.approx((area, i_c, 3.0 - xbar), rel=0.01)
    assert b["length_mm"] == pytest.approx(10.0, abs=0.06) and b["merge"] == "sibling"
    assert measure.ring_at(pin, [0, 0, 1], [3.2, 0, 11.7]) is None  # slit into fingers: no ring


def test_the_annular_cap_ring():
    cap = S.stl("f7_cap.stl")
    r = measure.ring_at(cap, [0, 0, -1], [0, 0, 12.775])
    assert r["d_in_mm"] == pytest.approx(20.2, abs=0.05) and r["wall_mm"] == pytest.approx(1.5, abs=0.05)
    assert r["contact"] == "inner" and r["from_end_mm"] == pytest.approx(0.8, abs=0.1)


def test_a_solid_boss_has_no_beam_worth_the_name():
    b = measure.beam_at(S.boss(), [0, 0, 1], [3.2, 0, 3], [1, 0, 0])
    assert b["length_mm"] < b["h_mm"]
    assert measure.ring_at(S.boss(), [0, 0, 1], [3.2, 0, 3]) is None


def test_split_pin_slot():
    b = measure.beam_at(S.split_pin(slot=0.3), [0, 0, 1], [1.9, 0, 7.7], [1, 0, 0])
    assert b["slot_mm"] == pytest.approx(0.3, abs=0.01) and b["room_mm"] is None


def test_a_flat_living_hinge_web():
    w = measure.web(S.flat_hinge(), [1, 0, 0], [15, 0, 0.2], [0, 0, 1])
    assert w["thickness_mm"] == pytest.approx(0.4, abs=0.03)
    assert w["length_mm"] == pytest.approx(1.0, abs=0.1)
    assert w["webs"] == 1 and abs(w["normal_w"][2]) > 0.99 and abs(w["across_w"][1]) > 0.99 and not w["curved"]


def test_a_web_region_runs_the_whole_hinge_line():
    # the stations sit half a step in from the ends; printability leaves out the whole web
    (x0, _, _), (x1, _, _) = measure.web(S.flat_hinge(), [1, 0, 0], [15, 0, 0.2], [0, 0, 1])["region_w"]
    assert x0 == pytest.approx(0, abs=0.05) and x1 == pytest.approx(30, abs=0.05)


def test_a_c_loop_hinge_is_measured_along_its_arc():
    w = measure.web(S.c_loop(), [0, 0, 1], [5, 0, 5], [0, 0, 1])
    assert w["thickness_mm"] == pytest.approx(0.8, abs=0.04)
    assert w["length_mm"] == pytest.approx(math.pi * 4.6, rel=0.06)  # the half ring's mid arc
    assert w["curved"]


def test_webs_in_series_share_the_turn():
    w = measure.web(S.series_hinge(), [1, 0, 0], [10, 0, 0.25], [0, 0, 1])
    assert w["webs"] == 2 and w["thickness_mm"] == pytest.approx(0.5, abs=0.04)


def test_a_serpentine_spring_strip():
    s = measure.strip(S.serpentine(), [0, 0, 1])
    assert s["thickness_mm"] == pytest.approx(1.0, abs=0.05)
    assert s["run_length_mm"] == pytest.approx(112, rel=0.05)  # 5 runs of 20 plus 4 turns, area / h
    assert s["height_mm"] == pytest.approx(5.0)


@pytest.mark.parametrize("round_bar", [True, False])
def test_a_torsion_bar(round_bar):
    b = measure.bar_at(S.torsion_rocker(round_bar), [1, 0, 0], [0, 0, 5])
    assert b["length_mm"] == pytest.approx(7.0, abs=0.1) and b["bars"] == 2
    assert b["round"] is round_bar and b["t_mm"] == pytest.approx(2.0, abs=0.02)
    assert b["j_mm4"] == pytest.approx(math.pi / 2 if round_bar else 2 * 2**4 / 12, rel=0.02)


def test_a_grip_fin_in_a_hole_is_measured_across_the_hole():
    """A fin bends in the plane across the hole: its axis is the strip's own direction, 75°
    off the radial, its depth the strip's 1 mm, its length from the tip to the ring's wall."""
    b = measure.fin_at(S.fin_in_ring(), [0, 0, 1], [3.9, 0, 3], [1, 0, 0])
    a = math.radians(75)
    along = abs(b["axis_w"][0] * math.cos(a) + b["axis_w"][1] * math.sin(a))
    assert along == pytest.approx(1.0, abs=0.003)  # within 4.5°
    assert b["h_mm"] == pytest.approx(1.0, abs=0.05)
    # the strip meets the ring's r 6 wall about 3.8 mm from its tip
    assert 3.2 <= b["length_mm"] <= 4.3
    assert b["bend_w"][2] == pytest.approx(0.0, abs=1e-6)


def test_a_long_strap_hinge_past_the_near_window_is_measured_whole():
    """A PETG lid strap 0.4 mm thick and 40 mm long, wider than the 10 mm the fine search
    looks at: the far search finds all of it."""
    from manifold3d import Manifold

    left = Manifold.cube([10, 20, 6]).translate([-30, 0, 0])
    right = Manifold.cube([10, 20, 6]).translate([20, 0, 0])
    strap = Manifold.cube([42, 20, 0.4]).translate([-21, 0, 0])
    w = measure.web(left + right + strap, [0, 1, 0], [0, 10, 0.2])
    assert w["thickness_mm"] == pytest.approx(0.4, abs=0.06)
    assert w["length_mm"] == pytest.approx(40, rel=0.1)
