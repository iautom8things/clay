"""relief: a closed plaque, flat bottom on the bed, bright high unless inverted."""

import importlib.util
import os
import sys

import numpy as np
import trimesh
from PIL import Image

HERE = os.path.dirname(__file__)
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("relief_main", os.path.join(HERE, "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)


def stripes():
    a = np.zeros((60, 90), np.uint8)
    a[:, 45:] = 255
    return Image.fromarray(a, "L")


def test_bright_is_high_and_invert_swaps():
    h = main.heights(stripes(), 90, 60, 0.5, 0, False)
    assert h[:, :40].max() < 0.05 and h[:, 50:].min() > 0.95
    assert np.allclose(main.heights(stripes(), 90, 60, 0.5, 0, True), 1 - h)


def test_plaque_is_closed_and_flat_on_the_bed():
    z = 2 + 2 * main.heights(stripes(), 90, 60, 0.5, 0.5, False)
    v, f = main.plaque(z, 0.5)
    m = trimesh.Trimesh(v, f, process=True)
    assert m.is_watertight and m.is_winding_consistent and m.volume > 0
    assert np.isclose(m.bounds[0][2], 0) and np.isclose(m.bounds[1][2], 4, atol=1e-6)
    assert np.allclose(m.extents[:2], [44.5, 29.5])


def test_grid_follows_the_image_shape():
    cols, rows, res = main.grid(100, 1.5)
    assert np.isclose((cols - 1) * res, 100) and abs((rows - 1) * res - 66.7) < 0.2


def test_steep_share_flags_cliffs():
    flat = np.zeros((20, 20))
    cliff = flat.copy()
    cliff[:, 10:] = 5
    assert main.steep_share(flat, 0.5) == 0
    assert main.steep_share(cliff, 0.5) > 0.05
