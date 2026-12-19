"""lithophane: closed meshes in every shape, dark is thick, and the triangle cap holds."""

import importlib.util
import os
import sys

import numpy as np
import trimesh
from PIL import Image

HERE = os.path.dirname(__file__)
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("lithophane_main", os.path.join(HERE, "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)


def gradient(cols=40, rows=30):
    return np.tile(np.linspace(0, 1, cols), (rows, 1))


def mesh_of(t, res, shape):
    v, f = main.build(t, res, shape)
    return trimesh.Trimesh(v, f, process=True)


def test_dark_is_thick_unless_negative():
    t = main.thickness(np.array([0.0, 1.0]), 0.8, 3.0)
    assert np.allclose(t, [3.0, 0.8])
    assert np.allclose(main.thickness(np.array([0.0, 1.0]), 0.8, 3.0, positive=False), [0.8, 3.0])


def test_every_shape_is_closed_and_outward():
    t = main.framed(main.thickness(gradient(), 0.8, 3.0), 3, 4.0)
    for shape in ("flat", "curved", "cylinder"):
        tt = main.framed(main.thickness(gradient(), 0.8, 3.0), 3, 4.0, sides=False) if shape == "cylinder" else t
        m = mesh_of(tt, 0.5, shape)
        assert m.is_watertight and m.is_winding_consistent, shape
        assert m.volume > 0, shape


def test_flat_stands_up_with_the_smooth_face_toward_the_viewer():
    t = main.thickness(gradient(), 0.8, 3.0)
    m = mesh_of(t, 0.5, "flat")
    lo, hi = m.bounds
    assert np.isclose(hi[2] - lo[2], (t.shape[0] - 1) * 0.5)  # rows run up Z
    assert np.isclose(lo[1], 0) and np.isclose(hi[1], 3.0)  # smooth at y = 0, relief behind
    # The dark (thick) side of the gradient is on the viewer's left, as in the photo.
    left = m.vertices[m.vertices[:, 0] < lo[0] + 1]
    assert left[:, 1].max() > 2.9


def test_cylinder_goes_round_once():
    t = main.thickness(gradient(cols=60), 0.8, 3.0)
    m = mesh_of(t, 1.0, "cylinder")
    r0 = 60 * 1.0 / (2 * np.pi)
    assert np.isclose(np.hypot(*m.vertices[:, :2].T).max(), r0, atol=1e-6)


def test_grid_coarsens_to_the_triangle_cap():
    cols, rows, res, coarser = main.grid_size(240, 180, 0.1, 1_000_000)
    assert coarser and 2 * cols * rows <= 1_000_000 and res > 0.1
    assert main.grid_size(100, 80, 0.2, 1_500_000)[3] is False


def test_crop_to_keeps_the_middle():
    img = Image.new("L", (300, 100))
    assert main.crop_to(img, 1.0).size == (100, 100)
    assert main.crop_to(img, 6.0).size == (300, 50)


def test_stand_adds_a_foot_and_stays_one_body():
    t = main.thickness(gradient(), 0.8, 3.0)
    v, f = main.build(t, 0.5, "flat", z0=main.FOOT_H - main.SINK)
    m = main.with_stand(trimesh.Trimesh(v, f), 20)
    assert m.is_watertight and m.body_count == 1
    assert np.isclose(m.bounds[0][2], 0) and m.extents[1] >= 20


def test_nothing_hangs_out_past_45_degrees_standing_up():
    t = main.framed(np.full((10, 10), 0.8), 20, 4.0)
    t[3:6, 30] = 3.0  # a dark spot above a light one
    out = main.no_overhangs(t, 0.2)
    assert np.diff(out, axis=0).max() <= 0.2 * np.tan(np.radians(45)) + 1e-9
    assert np.isclose(out[-1, 25], 4.0) and np.isclose(out[0, 25], 4.0)  # the frame still gets to full
    assert np.all(out <= t)  # it only ever thins


def test_walls_fill_the_thickest_spot_so_no_infill_shows():
    for t in (3.0, 4.5, 8.0):
        walls = int(main.settings(t)["wall_loops"])
        assert 2 * walls * main.LINE_W >= t + 1  # the frame, max_thickness + 1, is all walls
