import json

import numpy as np
import pytest
import trimesh
from manifold3d import Manifold

from clay_py.negative import BALL_OVERSHOOT, load_solid, negative, to_manifold, to_trimesh


def row_major(m) -> list[float]:
    return np.asarray(m, dtype=float).ravel().tolist()


def move(x=0.0, y=0.0, z=0.0, rz=0.0, rx=0.0):
    """translate(x, y, z) rotate([rx, 0, rz]), the OpenSCAD way."""
    m = trimesh.transformations.rotation_matrix(np.radians(rz), [0, 0, 1]) @ trimesh.transformations.rotation_matrix(np.radians(rx), [1, 0, 0])
    m[:3, 3] = [x, y, z]
    return m


def smallest_gap(fixture: trimesh.Trimesh, negative_stl, poses, clearance) -> float:
    """How close the fixture comes, at any of the poses, to anything outside the negative."""
    solid, carved = to_manifold(fixture), load_solid(negative_stl)[0]
    lo, hi = np.array(carved.bounding_box()).reshape(2, 3)
    outside = Manifold.cube(tuple(hi - lo + 2)).translate(tuple(lo - 1)) - carved
    return min(solid.transform(p[:3]).min_gap(outside, 2 * clearance) for p in poses)


def run_negative(tmp_path, mesh: trimesh.Trimesh, poses, clearance):
    mesh.export(tmp_path / "fixture.stl")
    (tmp_path / "poses.json").write_text(json.dumps({"matrices": [row_major(p) for p in poses]}))
    out = negative(tmp_path / "fixture.stl", tmp_path / "poses.json", clearance, tmp_path / "negative.stl")
    solid, repair = load_solid(out["output"])
    assert repair is None, "the negative must load back as a closed manifold"
    return out, trimesh.load(out["output"])


def grown(size, c):
    """The range a side of `size` may grow to: the gap is between c and BALL_OVERSHOOT * c on each side."""
    return pytest.approx(size + c * (1 + BALL_OVERSHOOT), abs=c * (BALL_OVERSHOOT - 1) + 0.01)


def l_shape() -> trimesh.Trimesh:
    """An L in the XZ plane, 10 mm deep in Y: the notch is x 10..20, z 10..20."""
    foot = trimesh.creation.box([20, 10, 10], trimesh.transformations.translation_matrix([10, 5, 5]))
    post = trimesh.creation.box([10, 10, 20], trimesh.transformations.translation_matrix([5, 5, 10]))
    return trimesh.boolean.union([foot, post], engine="manifold")


def test_single_pose_cube_grows_by_clearance(tmp_path):
    out, mesh = run_negative(tmp_path, trimesh.creation.box([20, 20, 20]), [np.eye(4)], 0.5)
    assert mesh.extents.tolist() == [grown(20, 0.5)] * 3
    assert "convex" in out["method"]


def test_translation_sweep_covers_the_whole_lift(tmp_path):
    c = 0.4
    lift = [move(z=30 * i / 24) for i in range(25)]
    _, mesh = run_negative(tmp_path, trimesh.creation.box([20, 20, 20]), lift, c)
    assert mesh.extents[2] == grown(20 + 30, c)
    assert -10 - c * BALL_OVERSHOOT - 0.01 <= mesh.bounds[0][2] <= -10 - c


def test_non_convex_translation_keeps_the_notch_empty(tmp_path):
    # sliding along Y never passes through the notch, so a hull-of-everything would be wrong
    out, mesh = run_negative(tmp_path, l_shape(), [move(y=40 * i / 24) for i in range(25)], 0.5)
    assert "exact Minkowski sum along 1 straight segment" in out["method"]
    assert not mesh.contains([[15, 5, 15], [15, 45, 15]]).any()
    assert mesh.contains([[5, 25, 5], [15, 25, 5], [5, 25, 15]]).all()
    assert mesh.extents.tolist() == [grown(20, 0.5), grown(50, 0.5), grown(20, 0.5)]


def test_clearance_is_never_short(tmp_path):
    # A cylinder's side faces every horizontal direction, so a ball that dips inside the
    # sphere anywhere shows up as a short gap somewhere around it.
    cyl = trimesh.creation.cylinder(radius=15, height=20, sections=96)
    for c in (0.4, 2.0):
        _, mesh = run_negative(tmp_path, cyl, [np.eye(4)], c)
        side = cyl.sample(3000, seed=0)
        side = side[np.abs(side[:, 2]) < 9]
        _, dist, _ = trimesh.proximity.closest_point(mesh, side)
        assert c - 1e-3 <= dist.min() and dist.max() <= c * BALL_OVERSHOOT + 1e-3


def test_rotation_follows_the_arc_and_keeps_the_notch_empty(tmp_path):
    # Coarse poses on purpose: between 0 and 45 degrees the foot's far corner (radius 22.4)
    # draws an arc that the hull of the two poses alone cuts inside, down to radius 20.7.
    out, mesh = run_negative(tmp_path, l_shape(), [move(rz=a) for a in (0, 45, 90)], 0.4)
    assert "2 convex pieces" in out["method"]
    on_arc = [22.2 * np.cos(np.radians(49)), 22.2 * np.sin(np.radians(49)), 5]
    assert mesh.contains([on_arc, [0, 19, 5]]).all()
    # the post never gets further than 14.2 mm from the Z axis, so the notch stays clear
    assert not mesh.contains([[15, 5, 15]]).any()
    # extra poses along the arc, not one fat margin: the foot reaches x = 20 + about 0.45
    assert mesh.bounds[1][0] < 20.5


def test_poses_are_row_major(tmp_path):
    # a 40 mm bar from x=0; turning +90 about Z must put it along +Y, then shift it 100 in X
    bar = trimesh.creation.box([40, 10, 10], trimesh.transformations.translation_matrix([20, 0, 0]))
    _, mesh = run_negative(tmp_path, bar, [move(x=100, rz=90)], 0.5)
    lo, hi = mesh.bounds
    assert [lo[0], hi[0]] == pytest.approx([94.5, 105.5], abs=0.05)
    assert [lo[1], hi[1]] == pytest.approx([-0.5, 40.5], abs=0.05)


def test_a_turned_non_convex_fixture_is_swept_turned(tmp_path):
    # Poses that share a rotation take the exact translate-only sweep, which must still turn the L.
    out, mesh = run_negative(tmp_path, l_shape(), [move(x=100, rz=90), move(x=100, y=-30, rz=90)], 0.5)
    assert "exact Minkowski sum" in out["method"]
    # Turned a quarter about Z the L spans x -10..0 and y 0..20; then x + 100 and y - 30 along the path.
    lo, hi = mesh.bounds
    assert lo[:2] == pytest.approx([89.5, -30.5], abs=0.05)
    assert hi[:2] == pytest.approx([100.5, 20.5], abs=0.05)


def test_a_void_in_the_negative_is_filled(tmp_path):
    # A closed box with a 16 mm hollow: growing the hollow's walls leaves a void in the sum,
    # which would print as a loose lump inside the pocket.
    inner = trimesh.creation.box([16, 16, 16])
    inner.invert()
    hollow = trimesh.util.concatenate([trimesh.creation.box([20, 20, 20]), inner])
    out, mesh = run_negative(tmp_path, hollow, [np.eye(4)], 0.4)
    assert "exact Minkowski sum" in out["method"] and "filled 1 enclosed void" in out["method"]
    assert mesh.body_count == 1
    assert mesh.volume > 20**3
    assert out["clearance_mm"] == pytest.approx(0.4, abs=0.01)


def test_open_scan_gets_its_hole_filled(tmp_path):
    box = trimesh.creation.box([20, 20, 20])
    top = np.where(box.triangles_center[:, 2] > 9.9)[0]
    box.update_faces(np.setdiff1d(np.arange(len(box.faces)), top))
    box.export(tmp_path / "open.stl")
    solid, note = load_solid(tmp_path / "open.stl")
    assert "filled 1 hole" in note
    assert solid.volume() == pytest.approx(8000, rel=1e-6)


def mug(segments=32, radius=35.0, wall=1.2, height=60.0) -> trimesh.Trimesh:
    """A thin-walled mug hung upside down, mouth at z = 0, with a handle on +X."""
    body = Manifold.cylinder(height, radius, radius, segments) - Manifold.cylinder(height, radius - wall, radius - wall, segments).translate((0, 0, -3))
    handle = Manifold.cube((22, 10, 0.6 * height)).translate((radius - wall / 2, -5, 0.2 * height))
    handle -= Manifold.cube((14, 12, 0.6 * height - 12)).translate((radius + 2, -6, 0.2 * height + 6))
    return to_trimesh(body + handle)


def test_a_mug_lifted_off_its_rack_peg_and_tipped_leaves_the_peg_whole(tmp_path):
    # A snug peg fills the mug to 0.85 mm of its wall. The mug lifts 80 mm, then tips 30° toward
    # you: {"path": [{"translate": [0, 0, 80]}, {"translate": [0, 0, 80], "rotate": [30, 0, 0]}]},
    # sampled at t = i/24 as Clay does. The lift is summed exactly, and only the tip takes convex
    # pieces. When a turn anywhere sent the whole path through 64 pieces, pieces of the wall
    # hulled 2 mm hollows all the way up the lift and cut 2742 mm³ out of this peg.
    c, shell = 0.4, mug()
    poses = [move(z=160 * i / 24) for i in range(13)] + [move(z=80, rx=30 * (i - 12) / 12) for i in range(13, 25)]
    out, _ = run_negative(tmp_path, shell, poses, c)
    peg_r = (35 - 1.2) * np.cos(np.pi / 32) - 0.85
    peg = Manifold.cylinder(67, peg_r, peg_r, 64).translate((0, 0, -20))
    assert to_manifold(shell).min_gap(peg, 5) == pytest.approx(0.85, abs=0.01)
    assert (peg ^ load_solid(out["output"])[0]).volume() < 1e-3
    assert "exact Minkowski sum along 1 straight segment" in out["method"] and "convex pieces" in out["method"]
    # and the mug still clears the pocket by its clearance at the top and every 1.25° of the tip
    assert smallest_gap(shell, out["output"], [move(z=80, rx=a / 8) for a in range(0, 241, 10)], c) >= c - 1e-3


def test_an_l_bracket_turned_out_of_its_slot_clears_its_pocket_all_the_way(tmp_path):
    # A shelf bracket's foot sits in a slot, and it comes out by turning 90° about its heel (the
    # X axis): the foot swings up while the upright tips over toward -Y.
    foot = trimesh.creation.box([40, 20, 4], trimesh.transformations.translation_matrix([20, 10, 2]))
    upright = trimesh.creation.box([4, 20, 30], trimesh.transformations.translation_matrix([2, 10, 15]))
    bracket = trimesh.boolean.union([foot, upright], engine="manifold")
    c = 0.4
    out, mesh = run_negative(tmp_path, bracket, [move(rx=90 * i / 24) for i in range(25)], c)
    assert "convex pieces" in out["method"] and out["warnings"] == []
    # every half degree, not only the 25 poses it was given
    assert smallest_gap(bracket, out["output"], [move(rx=a / 2) for a in range(181)], c) >= c - 1e-3
    # A spot in the L's notch, 27.9 mm off the axis: the foot only reaches 20.4, so the part keeps it.
    assert not mesh.contains([[25, 10, 26]]).any()


def test_an_upright_cup_that_tips_gets_its_negative(tmp_path):
    # Scoring one of this cup's splits hulled a part cut flat along a face, and the whole negative
    # failed: "couldn't build a convex hull of 68 points (NotManifold)".
    cup = to_trimesh(Manifold.cylinder(50, 30, 30, 24) - Manifold.cylinder(50, 28.5, 28.5, 24).translate((0, 0, 3)))
    out, _ = run_negative(tmp_path, cup, [move(rx=20 * i / 6) for i in range(7)], 0.4)
    assert "convex pieces" in out["method"]
    assert smallest_gap(cup, out["output"], [move(rx=a / 2) for a in range(41)], 0.4) >= 0.4 - 1e-3
