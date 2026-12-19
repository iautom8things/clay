"""thickness: measures a known thin wall, finds it as one spot, and draws the map."""

import importlib.util
import os
import sys

import numpy as np
import pytest
import trimesh

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("thickness_main", os.path.join(HERE, "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)
import heatmap  # noqa: E402


def cup(left=0.8, wall=2.0):
    """A 40 x 30 x 25 mm open box: walls and floor `wall` thick, the -X wall `left` thick."""
    outer = trimesh.creation.box((40, 30, 25), trimesh.transformations.translation_matrix((20, 15, 12.5)))
    w, d = 40 - left - wall, 30 - 2 * wall
    inner = trimesh.creation.box((w, d, 30), trimesh.transformations.translation_matrix((left + w / 2, 15, wall + 15)))
    return trimesh.boolean.difference([outer, inner], engine="manifold")


def test_the_thin_wall_is_one_spot_at_its_thickness():
    mesh = main.prepare(cup())
    t = main.measure(mesh, 4.0)
    spots = main.spots(mesh, t, 1.2)
    assert len(spots) == 1
    s = spots[0]
    assert s["min_mm"] == pytest.approx(0.8, abs=0.01)
    # Both faces of the 25 x 26 mm wall between the floor and the side walls.
    assert s["area_mm2"] == pytest.approx(2 * 23 * 26, rel=0.05)
    assert s["at"][0] in (pytest.approx(0, abs=0.01), pytest.approx(0.8, abs=0.01))


def test_a_cup_with_even_walls_has_no_spot():
    mesh = main.prepare(cup(left=2.0))
    t = main.measure(mesh, 4.0)
    assert main.spots(mesh, t, 1.2) == []
    assert np.nanmin(t[np.isfinite(t)]) == pytest.approx(2.0, abs=0.01)


def test_world_points_follow_the_object_matrix():
    m = np.eye(4)
    m[:3, 3] = (100, 0, 5)
    assert main.to_world(m.ravel().tolist(), [1, 2, 3]) == [101, 2, 8]


def test_big_meshes_are_measured_on_a_copy_of_at_most_100k_faces():
    sphere = trimesh.creation.icosphere(subdivisions=7, radius=20)  # 327,680 faces
    assert len(main.prepare(sphere).faces) <= main.MAX_SPLIT


def test_the_map_draws(tmp_path):
    mesh = main.prepare(cup())
    t = main.measure(mesh, 4.0)
    spots = main.spots(mesh, t, 1.2)
    heatmap.draw(mesh, t, 1.2, 4.0, "cup", spots, str(tmp_path / "map.png"))
    heatmap.closeup(mesh, t, 1.2, 4.0, spots[0], str(tmp_path / "worst.png"))
    from PIL import Image

    assert Image.open(tmp_path / "map.png").size == (1000, 1000)
    # The thin wall is red in the close-up.
    img = np.asarray(Image.open(tmp_path / "worst.png").convert("RGB"), float)
    red = (img[..., 0] > 150) & (img[..., 1] < 90)
    assert red.mean() > 0.2
