"""Wall measurements preserve hits and misses across bounded ray batches."""

import numpy as np
import pytest
import trimesh
from clay_py.printability import _thickness_batch, thickness


def test_many_rays_measure_the_far_wall_and_keep_misses():
    mesh = trimesh.creation.box((20, 30, 0.8))
    points = np.tile([0, 0, 0.4], (777, 1))
    points[1::3, 0] = 30
    normals = np.tile([0, 0, 1], (777, 1))
    result = thickness(mesh, points, normals, 1.2)
    assert result[::3] == pytest.approx(np.full(259, 0.8))
    assert result[2::3] == pytest.approx(np.full(259, 0.8))
    assert np.isinf(result[1::3]).all()
    assert np.isinf(thickness(mesh, points, normals, 0.5)).all()


def test_empty_rays_return_empty_measurements():
    mesh = trimesh.creation.box()
    assert thickness(mesh, np.empty((0, 3)), np.empty((0, 3)), 2).shape == (0,)


@pytest.mark.parametrize("nearest", [0, -1])
def test_triangle_batches_keep_the_nearest_hit(nearest):
    count = 65_537
    faces = np.tile(
        [[[-20, -20, -0.4], [-20, 20, -0.4], [20, -20, -0.4]]], (count, 1, 1)
    )
    faces[nearest, :, 2] = -0.1
    face_normals = np.tile([0, 0, -1], (count, 1))

    class OrderedCandidates:
        def intersection_v(self, lower, upper):
            return np.arange(count), np.array([count], dtype=np.uint64)

    # Fix candidate order to test both continuation and accumulation across batches.
    surface = OrderedCandidates(), faces, face_normals
    out = np.array([np.inf])
    _thickness_batch(surface, np.array([[0, 0, 0.4]]), np.array([[0, 0, 1]]), 1.2, out)
    assert out == pytest.approx([0.5])
