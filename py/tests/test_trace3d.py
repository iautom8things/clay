"""Thick tools trace too big away from the lens, and trace.footprint takes that back out.

The analytic tests project a box and a cylinder from a known camera onto the mat, which is what
a perfect tracer would see. The rendered ones are clay_py.synth3d photos of library tools at
their real thickness, traced end to end; docs/TRACING.md, Accuracy, has the study they come from.
"""

import json
import math
import shutil
from pathlib import Path

import numpy as np
import pytest
from shapely import affinity
from shapely.geometry import MultiPoint, Polygon, box

from clay_py import synth, synth3d, trace

needs_openscad = pytest.mark.skipif(shutil.which("openscad") is None, reason="the tools are rendered with openscad")
CLEARANCE_MM = 0.5  # a pocket's default clearance: a tool sticking out by up to this still goes in


def _seen(points3d, cam) -> np.ndarray:
    """Where the lens at height H over the nadir sees each 3D point on the mat."""
    p = np.asarray(points3d, float)
    nadir, h = np.asarray(cam["nadir"]), cam["height_mm"]
    return nadir + (p[:, :2] - nadir) * (h / (h - p[:, 2:3]))


def _box(x0, y0, x1, y1, t, cam) -> tuple[Polygon, Polygon]:
    """A box's footprint and its outline as the lens sees it."""
    corners = [(x, y, z) for x in (x0, x1) for y in (y0, y1) for z in (0, t)]
    return box(x0, y0, x1, y1), MultiPoint(_seen(corners, cam)).convex_hull


def _cylinder(x0, x1, y, d, cam) -> tuple[Polygon, Polygon]:
    """A cylinder lying along x on the mat: its footprint and its outline as the lens sees it."""
    a = np.linspace(0, 2 * math.pi, 180, endpoint=False)
    rim = [(x, y + d / 2 * math.cos(t), d / 2 + d / 2 * math.sin(t)) for x in (x0, x1) for t in a]
    return box(x0, y - d / 2, x1, y + d / 2), MultiPoint(_seen(rim, cam)).convex_hull


def _reach(poly, cam):
    return float(np.linalg.norm(np.asarray(poly.exterior.coords) - cam["nadir"], axis=1).max())


# --- the geometry ------------------------------------------------------------------------


@pytest.mark.parametrize("h", [280.0, 500.0])
def test_a_straight_tool_comes_back_to_its_footprint_and_never_smaller(h):
    cam = {"height_mm": h, "nadir": [20.0, -15.0]}
    for x0, y0, t in ((30, 40, 40), (-110, -90, 25), (-20, 60, 12)):
        foot, seen = _box(x0, y0, x0 + 60, y0 + 40, t, cam)
        parallax = _reach(foot, cam) * t / (h - t)
        assert seen.difference(foot).area > 0 and synth.hausdorff(seen, foot) == pytest.approx(parallax, rel=0.05)
        fixed = trace.footprint(seen, cam, t, "straight")
        # It holds the box, at most a third of the parallax loose: room a real case needs for
        # its rounded edges and the parts standing out partway up.
        assert fixed.buffer(1e-6).contains(foot)
        assert synth.hausdorff(fixed, foot) <= parallax / 3 + 0.05


@pytest.mark.parametrize("h", [280.0, 500.0])
def test_a_round_tool_shifts_back_and_still_holds_it(h):
    cam = {"height_mm": h, "nadir": [0.0, 0.0]}
    for y, d in ((70, 12), (-120, 22)):
        foot, seen = _cylinder(-60, 60, y, d, cam)
        # its near side is hidden under it too, so the outline as seen doesn't even hold the tool
        assert not seen.contains(foot)
        fixed = trace.footprint(seen, cam, d, "round")
        assert synth3d.pocket_fit(foot, fixed)["tight"] <= 0.05
        # loose only where a flat end shows its top rim and the flanks' tangents sit off halfway
        assert synth.hausdorff(fixed, foot) <= _reach(foot, cam) * d / 2 / (h - d) + 0.1


def test_an_uneven_tool_only_grows_toward_the_lens():
    # a chisel: a 22 mm handle on a 4.5 mm blade, 13 cm from the point under a phone 30 cm up
    cam = {"height_mm": 300.0, "nadir": [0.0, 0.0]}
    handle_foot, handle = _cylinder(-90, 0, 130, 22, cam)
    blade_foot, blade = _box(0, 130 - 9.5, 80, 130 + 9.5, 4.5, cam)
    foot, seen = handle_foot.union(blade_foot), handle.union(blade)
    # As traced, the handle's near side is hidden under it, and the blade can't slide over to
    # make room: it doesn't go in, clearance and all.
    assert synth3d.pocket_fit(foot, seen)["tight"] > CLEARANCE_MM
    fixed = trace.footprint(seen, cam, 22, "uneven")
    assert fixed.buffer(1e-6).contains(seen)  # nothing is cut, so the blade keeps all of itself
    assert synth3d.pocket_fit(foot, fixed)["tight"] <= 0.05
    # a correction for the handle's height all round cuts into the blade instead
    straight = trace.footprint(seen, cam, 22, "straight")
    assert synth3d.pocket_fit(foot, straight)["tight"] > CLEARANCE_MM


def test_flat_tools_and_tools_without_sides_stay_as_traced():
    cam = {"height_mm": 400.0, "nadir": [35.0, -20.0]}
    ruler = box(-80, 50, 70, 69)
    assert trace.footprint(ruler, cam, 10, None) is ruler
    assert trace.footprint(ruler, None, 10, "straight") is ruler
    for sides in trace.SIDES:
        assert synth.hausdorff(trace.footprint(ruler, cam, 0.8, sides), ruler) < 0.2


# --- rendered photos ------------------------------------------------------------------------


def _trace(truth, tmp_path):
    done = trace.trace(truth["photo"], tmp_path / "trace", "auto", 150.0)
    outlines = json.loads(Path(done["outlines"]).read_text())
    return done, outlines, {r["name"]: r for r in synth3d.compare(truth, outlines, {"fixed": trace.footprint})}


@needs_openscad
def test_thick_tools_from_40_cm_trace_too_big_and_come_back(tmp_path):
    truth = synth3d.photo(tmp_path / "photo.jpg", 7351, tools=["tape measure", "ruler", "block"], zoom=1, distance=400, tilt=6, spot="mixed")
    assert {t["name"] for t in truth["objects"]} == {"block", "tape measure", "ruler"}
    done, outlines, rows = _trace(truth, tmp_path)
    cam = truth["camera"]
    assert outlines["camera"]["height_mm"] == pytest.approx(cam["height_mm"], rel=0.01)
    assert outlines["camera"]["nadir"] == pytest.approx(cam["nadir"], abs=1.0)
    for t in truth["objects"]:
        r = rows[t["name"]]
        # the tracer holds everything the lens sees of the tool (it may take a shadow's fringe)
        assert r["found"] and not r["touches_edge"] and r["seen"]["under"] <= 0.6, (t["name"], r["seen"])
        parallax = r["reach_mm"] * t["thickness"] / (cam["height_mm"] - t["thickness"])
        if t["name"] == "ruler":  # flat: as true as a flat photo's, and a 0.8 mm top's parallax
            assert r["traced"]["hausdorff"] <= 0.5 + parallax and r["fixed/est"]["hausdorff"] <= 0.5 + parallax, r
            continue
        # As traced, the far side stands out by about the parallax of the tool's top...
        assert r["traced"]["over"] >= 0.6 * parallax, (t["name"], r["traced"], parallax)
        # ...and with its thickness and sides the pocket takes the tool, reaching past it by at
        # most about a third of that (give or take the tracer's own millimetre).
        fixed = r["fixed/est"]
        assert fixed["tight"] <= CLEARANCE_MM and fixed["over"] <= parallax / 3 + 1.0, (t["name"], fixed, parallax)


@needs_openscad
def test_uneven_tools_take_their_handles_in_without_cutting_their_blades(tmp_path):
    truth = synth3d.photo(tmp_path / "photo.jpg", 7302, tools=["screwdriver", "narrow chisel", "pen"], zoom=2, distance=500, tilt=4, spot="edge")
    assert {t["name"] for t in truth["objects"]} == {"screwdriver", "narrow chisel", "pen"}
    _, _, rows = _trace(truth, tmp_path)
    for name in ("screwdriver", "narrow chisel", "pen"):
        r = rows[name]
        assert r["found"] and r["seen"]["under"] <= 1.0, (name, r["seen"])
        assert r["fixed/est"]["tight"] <= CLEARANCE_MM, (name, r["fixed/est"])
        assert r["fixed/est"]["tight"] <= r["traced"]["tight"] + 0.05


@needs_openscad
def test_a_level_2x_photo_without_exif_still_finds_the_height(tmp_path):
    truth = synth3d.photo(tmp_path / "photo.jpg", 7303, tools=["pen"], zoom=2, distance=520, tilt=0.5, exif=False)
    photo, f35 = trace.read_photo(truth["photo"])
    assert f35 is None
    fit = trace.fit_homography(trace.detect(photo), "letter")
    cam = trace.camera(np.linalg.inv(fit.H), photo.shape[1::-1], f35)
    # Too level to tell the focal length, so it takes the mat's 2x: never the 1x guess that
    # would halve the height and take out twice the parallax.
    assert cam["height_mm"] == pytest.approx(truth["camera"]["height_mm"], rel=0.1)


@needs_openscad
def test_the_truth_is_the_footprint_and_the_silhouette_the_lens_sees(tmp_path):
    truth = synth3d.photo(tmp_path / "photo.jpg", 7304, tools=["block"], zoom=1, distance=450, tilt=10, spot="edge")
    (block,) = truth["objects"]
    assert block["thickness"] == pytest.approx(40, abs=0.01) and block["sides"] == "straight"
    assert block["polygon"].area == pytest.approx(60 * 40, rel=1e-3)
    cam = truth["camera"]
    x, y = block["polygon"].centroid.coords[0]
    turned = affinity.rotate(box(-30, -20, 30, 20), block["angle"], origin=(0, 0)).exterior.coords[:4]
    corners = [(cx + x, cy + y, z) for cx, cy in turned for z in (0, 40)]
    assert synth.hausdorff(block["seen"], MultiPoint(_seen(corners, cam)).convex_hull) <= 0.05
    assert synth3d.load(Path(truth["photo"]).with_suffix(".json"))["objects"][0]["seen"].equals_exact(block["seen"], 1e-6)
