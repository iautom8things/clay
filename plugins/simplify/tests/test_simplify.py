"""simplify: hits the target, keeps a closed surface closed, and measures the change."""

import importlib.util
import os
import sys

import numpy as np
import pytest
import trimesh

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("simplify_main", os.path.join(HERE, "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)
import deviation  # noqa: E402


def sphere():
    return trimesh.creation.icosphere(subdivisions=6, radius=20)  # 81,920 faces


def test_target_and_ratio():
    assert main.target(100_000, 20_000, 0) == 20_000
    assert main.target(100_000, 20_000, 0.25) == 25_000


def test_simplify_keeps_a_sphere_closed_and_round():
    mesh = sphere()
    out = main.simplify(mesh, 10_000)
    assert abs(len(out.faces) - 10_000) <= 10
    assert main.health(out.vertices, out.faces) == {"closed": True, "manifold": True}
    dev = deviation.between(out, mesh, samples=5000)
    assert dev["max_mm"] < 0.1
    assert np.allclose(np.linalg.norm(out.vertices, axis=1), 20, atol=0.1)


def test_health_sees_a_hole():
    mesh = sphere()
    open_ = trimesh.Trimesh(mesh.vertices, mesh.faces[1:], process=False)
    assert main.health(open_.vertices, open_.faces)["closed"] is False


def test_fast_distance_matches_exact_on_dense_meshes(monkeypatch):
    mesh = sphere()
    pts = trimesh.creation.icosphere(subdivisions=3, radius=20.5).vertices
    exact = deviation.to_surface(pts, mesh)
    monkeypatch.setattr(deviation, "EXACT_FACES", 0)
    fast = deviation.to_surface(pts, mesh)
    assert np.allclose(fast, exact, atol=1e-6)
    assert exact.mean() == pytest.approx(0.5, abs=0.02)
