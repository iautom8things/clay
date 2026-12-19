import shutil

import numpy as np
import pytest
import trimesh
from manifold3d import Manifold
from PIL import Image
from shapely.geometry import Polygon

from clay_py import look
from clay_py.negative import BALL, minkowski, to_trimesh
from clay_py.printability import analyze_part, summary

needs_openscad = pytest.mark.skipif(shutil.which(look.OPENSCAD) is None, reason="openscad not installed")


def _matrix(translate=(0, 0, 0), rotate=(0, 0, 0)) -> list[float]:
    """Row-major, the OpenSCAD way: rotate X, then Y, then Z, then translate."""
    m = trimesh.transformations.euler_matrix(*np.radians(rotate), axes="sxyz")
    m[:3, 3] = translate
    return m.flatten().tolist()


def _box(path, size, center=(0, 0, 0)):
    b = trimesh.creation.box(size)
    b.apply_translation(center)
    b.export(path)
    return str(path)


def test_camera_follows_the_contract():
    right, up, back = look.basis(0, 0)  # azimuth 0 puts the camera on +X, looking back along -X
    assert back == pytest.approx([1, 0, 0])
    assert right == pytest.approx([0, 1, 0])
    assert up == pytest.approx([0, 0, 1])
    right, up, back = look.basis(-90, 0)  # the front, -Y
    assert back == pytest.approx([0, -1, 0])
    assert right == pytest.approx([1, 0, 0])
    right, up, back = look.basis(-90, 90)  # top-down, with front at the bottom of the image
    assert back == pytest.approx([0, 0, 1], abs=1e-2)
    assert up == pytest.approx([0, 1, 0], abs=1e-2)


@pytest.mark.parametrize("ortho", [False, True])
@pytest.mark.parametrize("aspect", [1.0, 1.6, 0.7])
def test_fit_centres_and_fills(ortho, aspect):
    pts = np.random.default_rng(1).normal(size=(500, 3)) * [40, 10, 25] + [100, -30, 12]
    cam = look.fit(pts, -60, 30, aspect, ortho=ortho)
    s = cam.ndc(pts)
    lo, hi = s.min(axis=0), s.max(axis=0)
    assert (lo + hi) / 2 == pytest.approx([0, 0], abs=0.02)
    assert max(hi.max(), -lo.min()) == pytest.approx(look.FILL, abs=0.02)


@needs_openscad
def test_render_matches_the_camera_model(tmp_path):
    """A marker projected with our camera must land on the object OpenSCAD drew there."""
    base = _box(tmp_path / "base.stl", [60, 40, 10], [0, 0, 5])
    dot = _box(tmp_path / "dot.stl", [6, 6, 6])
    at = np.array([25.0, 15.0, 30.0])
    specs = [
        {"id": "base", "stl": base, "matrix": _matrix((10, 0, 0), (0, 0, 30)), "color": "#9ca3af"},
        {"id": "dot", "stl": dot, "matrix": _matrix(at), "color": "#ff0000"},
    ]
    objs = look.load_objects(specs)
    view = {"title": "v", "azimuth": -60, "elevation": 30, "fit": None, "zoom": 1.0, "ortho": False}
    out = tmp_path / "v.png"
    look.render(objs, [view], out, size=(500, 400), legend=False)

    img = np.asarray(Image.open(out).convert("RGB")).astype(int)
    overlay = np.zeros(img.shape[:2], bool)
    overlay[:40, :120] = True  # the title
    overlay[315:, :85] = overlay[:85, 415:] = overlay[315:, 415:] = True  # where the axis arrows may go
    red = (img[:, :, 0] > 100) & (img[:, :, 1] < 60) & (img[:, :, 2] < 60) & ~overlay
    ys, xs = np.nonzero(red)
    cam = look.fit(np.vstack([o.points for o in objs]), -60, 30, 500 / 400)
    s = cam.ndc(objs[1].points)
    px, py = (s[:, 0] + 1) / 2 * 500, (1 - s[:, 1]) / 2 * 400
    assert [xs.min(), xs.max(), ys.min(), ys.max()] == pytest.approx([px.min(), px.max(), py.min(), py.max()], abs=3)

    ink = (np.abs(img - look.BG).sum(axis=2) > 30) & ~overlay
    cols, rows = np.nonzero(ink.any(axis=0))[0], np.nonzero(ink.any(axis=1))[0]
    assert max(np.ptp(cols) / 500, np.ptp(rows) / 400) == pytest.approx(look.FILL, abs=0.03)


@needs_openscad
def test_section_cut_faces_stay_dark_next_to_a_ghost(tmp_path):
    """A transparent object's cut plane once blended over every opaque cut face."""
    solid = _box(tmp_path / "solid.stl", [40, 40, 40], [0, 0, 20])
    ghost = _box(tmp_path / "ghost.stl", [10, 10, 60], [0, 30, 30])
    objs = look.load_objects(
        [
            {"id": "solid", "stl": solid, "color": "#f59e0b"},
            {"id": "ghost", "stl": ghost, "color": "#60a5fa", "alpha": 0.4},
        ]
    )
    section = {"axis": "x", "offset": 0.0, "keep": "below"}
    view = look._views(None, section)[1]  # looks straight at the cut face
    out = tmp_path / "cut.png"
    look.render(objs, [view], out, size=(400, 400), section=section, legend=False)
    r, g, b = Image.open(out).convert("RGB").getpixel((200, 230))
    assert r > 2 * b and r < 160  # darker orange, not the orange itself or a blue-grey tint


def _union(*meshes):
    return trimesh.boolean.union(list(meshes), engine="manifold")


def _cube(size, corner):
    b = trimesh.creation.box(size)
    b.apply_translation(np.array(corner) + np.array(size) / 2)
    return b


def test_printability_finds_what_was_planted():
    part = _union(
        _cube([60, 40, 3], [0, 0, 0]),
        _cube([10, 10, 23], [5, 5, 0]),  # stem
        _cube([30, 10, 3], [5, 5, 20]),  # its top sticks out: a flat ceiling
        _cube([3, 10, 11], [30, 5, 12]),  # a bar hanging from that top down to z = 12
        _cube([0.8, 20, 15], [40, 10, 0]),  # 0.8 mm fin
        _cube([3, 3, 40], [50, 30, 0]),  # 3 x 3 x 40 pin
    )
    floating = _cube([5, 5, 5], [20, 30, 30])
    a = analyze_part(trimesh.util.concatenate([part, floating]), min_wall=1.2, max_overhang=45)
    kinds = [i["kind"] for i in a["issues"]]
    where = {k: [i["where"] for i in a["issues"] if i["kind"] == k] for k in set(kinds)}

    assert kinds.count("island") == 2
    assert [20.0, 30.0, 30.0] in where["island"] or any(w[2] == 30.0 for w in where["island"])
    assert any(w[2] == pytest.approx(12.0) for w in where["island"])
    assert kinds.count("thin_wall") == 1 and a["thin"][0]["min"] == pytest.approx(0.8, abs=0.02)
    assert kinds.count("tall_thin") == 1 and where["tall_thin"][0][:2] == pytest.approx([51.5, 31.5], abs=0.5)
    assert a["stats"]["bed_contact_mm2"] == pytest.approx(60 * 40, rel=0.01)
    # the floating cube's underside is an island, not also an overhang
    assert not any(w[2] == pytest.approx(30.0) for w in where["overhang"])


def test_a_45_degree_chamfer_and_a_1_2_mm_wall_are_at_the_limit_not_past_it():
    # A gridfinity foot's side profile: straight up, then out at exactly 45°.
    profile = Polygon([(0, 0), (10, 0), (10, 5), (15, 10), (0, 10)])
    foot = trimesh.creation.extrude_polygon(profile, 20)
    foot.apply_transform(trimesh.transformations.rotation_matrix(np.pi / 2, [1, 0, 0]))
    foot.apply_translation([0, 20, 0])
    wall = _cube([1.19, 20, 15], [30, 0, 0])  # a 1.2 mm wall, measured a hair thin
    a = analyze_part(trimesh.util.concatenate([_union(foot), wall]), min_wall=1.2, max_overhang=45)

    assert [i for i in a["issues"] if i["kind"] in ("overhang", "thin_wall")] == []


def test_bridge_and_cantilever_are_told_apart():
    bridge = _union(_cube([10, 10, 20], [0, 0, 0]), _cube([10, 10, 20], [40, 0, 0]), _cube([50, 10, 4], [0, 0, 20]))
    r = analyze_part(bridge)["over"][0]
    assert r["flat"] and r["held"] == "both"
    assert 2 * r["reach"] == pytest.approx(30, abs=1.5)

    shelf = _union(_cube([10, 20, 30], [0, 0, 0]), _cube([25, 20, 4], [0, 0, 26]))
    r = analyze_part(shelf)["over"][0]
    assert r["held"] == "one"
    assert r["reach"] == pytest.approx(15, abs=1)

    # A wall under one end doesn't make it a bridge: nothing holds the shelf across from its root.
    r = analyze_part(_union(shelf, _cube([25, 2, 26], [0, 0, 0])))["over"][0]
    assert (r["held"], r["reach"]) == ("one", pytest.approx(15, abs=1))


def test_a_pockets_rounded_edges_still_hold_its_ceiling():
    # A tunnel cut the way clay_negative cuts: a box grown by the clearance ball, so every edge is
    # rounded 0.4 mm. The rounding's first facets barely drop, and the ceiling once read "no wall
    # under any edge; it needs support" instead of a 10 mm bridge.
    block = Manifold.cube((40, 20, 20)).translate((-20, -10, 0))
    tunnel = minkowski(Manifold.cube((50, 9.2, 5.2)).translate((-25, -4.6, 6.4)), BALL * 0.4)
    r = analyze_part(to_trimesh(block - tunnel))["over"][0]
    assert r["flat"] and r["held"] == "both"
    assert 2 * r["reach"] == pytest.approx(10, abs=1)


def test_clean_block_has_no_issues():
    a = analyze_part(_cube([30, 20, 10], [0, 0, 0]))
    assert a["issues"] == []


def test_pinch_edges_count_as_closed():
    # Two blocks meeting along one edge: closed, but that edge has four faces, as parts
    # cut with a swept negative often do. Only real holes should raise the warning.
    pinched = trimesh.util.concatenate([_cube([10, 10, 10], [0, 0, 0]), _cube([10, 10, 10], [10, 10, 0])])
    pinched.merge_vertices()
    assert not pinched.is_watertight
    assert analyze_part(pinched)["stats"]["watertight"]

    open_box = _cube([10, 10, 10], [0, 0, 0])
    open_box.update_faces(np.arange(len(open_box.faces)) > 1)
    assert not analyze_part(open_box)["stats"]["watertight"]


def test_zero_volume_slivers_are_counted_not_reported():
    # Booleans can leave pieces with nothing to print: an open sheet, a closed but flat shell, a
    # needle. Each once came out as an island "floating 6 mm above the bed (0 mm³)".
    block = _cube([30, 20, 10], [0, 0, 0])
    sheet = trimesh.Trimesh([[40, 0, 6], [50, 0, 6], [50, 10, 6], [40, 10, 6]], [[0, 1, 2], [0, 2, 3]], process=False)
    flat = trimesh.Trimesh([[5, 25, 3], [15, 25, 3], [10, 32, 3], [10, 28, 3]], [[0, 1, 2], [0, 3, 1], [1, 3, 2], [2, 3, 0]], process=False)
    needle = _cube([20, 0.001, 0.001], [5, -5, 8])
    a = analyze_part(trimesh.util.concatenate([block, sheet, flat, needle]))
    assert a["issues"] == []
    assert (a["stats"]["slivers"], a["stats"]["bodies"], a["stats"]["size_mm"]) == (3, 1, [30, 20, 10])
    assert "Ignored 3 zero-volume sliver" in summary("block", a, 1.2, 45)


def test_on_bed_heights_start_at_the_turned_parts_own_bottom():
    # printability with `rotate`: the turned shelf sits at z = -48 in its own frame, and a sliver
    # hangs under it. On the bed the shelf rests on its real bottom, not on the sliver.
    shelf = _union(_cube([10, 20, 30], [0, 0, -48]), _cube([25, 20, 4], [0, 0, -22]))
    sliver = _cube([5, 5, 0.001], [0, 0, -53])
    a = analyze_part(trimesh.util.concatenate([shelf, sliver]), on_bed=True)
    assert (a["stats"]["bed_z"], a["stats"]["slivers"], a["placed"][2, 3]) == (0, 1, 48)
    [ceiling] = [i for i in a["issues"] if i["kind"] == "overhang"]
    assert ceiling["where"][2] == pytest.approx(26)
