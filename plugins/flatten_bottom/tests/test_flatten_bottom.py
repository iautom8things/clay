"""flatten_bottom: trims a ragged base flat, caps cleanly, and seats flush on Z = 0."""

import importlib.util
import os

import numpy as np
import pytest
import trimesh

spec = importlib.util.spec_from_file_location(
    "flatten_bottom_main", os.path.join(os.path.dirname(__file__), "..", "main.py")
)
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)


def ragged_scan():
    # Solid 30x30x20 body sitting on z=2..22, with a narrow 4x4 spike sticking down to z=0.
    body = trimesh.creation.box((30, 30, 20), trimesh.transformations.translation_matrix((0, 0, 12)))
    spike = trimesh.creation.box((4, 4, 4), trimesh.transformations.translation_matrix((5, -3, 2)))
    return trimesh.boolean.union([body, spike], engine="manifold")


def test_auto_flatten_removes_ragged_spike_and_seats_on_zero():
    mesh = ragged_scan()
    assert abs(mesh.bounds[0][2] - 0.0) < 1e-6
    out, cut = main.flatten_bottom(mesh, 0.0)
    assert 2.0 <= cut <= 4.0
    assert out.is_watertight and out.volume > 0
    # Bottom sits flush at Z = 0.
    assert abs(out.bounds[0][2]) < 1e-6
    # Bottom faces now span the wide 30x30 body, not the 4x4 spike.
    bottom_verts = out.vertices[out.vertices[:, 2] < 1e-4]
    assert bottom_verts[:, 0].max() - bottom_verts[:, 0].min() > 29.0
    assert bottom_verts[:, 1].max() - bottom_verts[:, 1].min() > 29.0


def test_explicit_cut_mm_trims_exact_height():
    box = trimesh.creation.box((20, 20, 15), trimesh.transformations.translation_matrix((0, 0, 10.5)))
    # Original z is [3.0, 18.0] (height 15).
    out, cut = main.flatten_bottom(box, 2.5)
    assert cut == 2.5
    assert out.is_watertight
    assert abs(out.bounds[0][2]) < 1e-6
    assert abs(out.extents[2] - 12.5) < 1e-5


def test_cut_taller_than_mesh_is_refused():
    box = trimesh.creation.box((10, 10, 4))
    with pytest.raises(main.cp.UserError):
        main.flatten_bottom(box, 4.0)
