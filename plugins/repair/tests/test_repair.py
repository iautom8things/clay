"""repair: the ladder closes broken meshes with the cheapest step and leaves good surface alone."""

import importlib.util
import os
import sys

import numpy as np
import pytest
import trimesh

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("repair_main", os.path.join(HERE, "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)
import deviation  # noqa: E402


def sphere():
    return trimesh.creation.icosphere(subdivisions=4, radius=20)


def broken(mesh, holes=((0, 0, 20), (20, 0, 0)), radius=4, flips=200, seed=3):
    """Holes punched around those points, some faces flipped, some duplicated."""
    rng = np.random.default_rng(seed)
    c = mesh.triangles_center
    keep = np.ones(len(c), bool)
    for p in holes:
        keep &= np.linalg.norm(c - np.asarray(p), axis=1) > radius
    f = mesh.faces[keep].copy()
    flip = rng.choice(len(f), flips, replace=False)
    f[flip] = f[flip][:, ::-1]
    f = np.vstack([f, f[:50]])
    return trimesh.Trimesh(mesh.vertices, f, process=False)


def test_a_broken_sphere_closes_without_a_wrap_and_keeps_its_surface():
    src = broken(sphere())
    assert not main.ok(main.check(src))
    out, steps, notes = main.repair(src, "auto", 50, 0.5, "all")
    assert steps == ["cleanup", "meshlab"]
    v = main.check(out)
    assert v["closed"] and v["manifold"]
    assert out.volume > 0
    dev = deviation.kept_and_added(src, out, samples=5000)
    assert dev["max_mm"] < 1e-3
    # Two holes 8 mm across: about 2 x pi x 4² of patch.
    assert 50 < dev["new_area_mm2"] < 150


def test_fill_mode_leaves_holes_wider_than_max_hole_open():
    src = broken(sphere(), holes=((0, 0, 20),), radius=12)
    out, steps, notes = main.repair(src, "fill", 10, 0.5, "all")
    assert "wrap" not in steps
    assert not main.check(out)["closed"]
    assert "wider than max_hole" in notes[-1]


def test_hole_sizes_are_mm_across():
    src = main.basic(broken(sphere(), holes=((0, 0, 20), (20, 0, 0)), radius=4))
    limit, small, big = main.hole_edges(src, 10)
    assert (small, big) == (2, 0) and limit > 3
    assert main.hole_edges(src, 5)[1:] == (0, 2)


def test_floaters_are_named_or_dropped():
    body = sphere()
    speck = trimesh.creation.icosphere(1, 0.5)
    speck.apply_translation((40, 0, 0))
    both = trimesh.util.concatenate([body, speck])
    kept, floaters = main.pieces(both, "all")
    assert len(kept.faces) == len(both.faces) and len(floaters) == 1
    kept, dropped = main.pieces(both, "largest")
    assert len(kept.faces) == len(body.faces) and len(dropped) == 1


def test_a_wrap_closes_what_filling_cant():
    src = sphere()
    # A mess: the sphere and a copy of half of it, offset and crossing it.
    half = trimesh.Trimesh(src.vertices + (3, 0, 0), src.faces[src.triangles_center[:, 2] > 0], process=False)
    mess = trimesh.util.concatenate([src, half])
    out, steps, _ = main.repair(mess, "wrap", 50, 1.0, "all")
    assert steps[-1] == "wrap"
    v = main.check(out)
    assert v["closed"] and v["manifold"]
    assert not main.skin(out, 1.0)


def test_skin_tells_a_sheet_from_a_solid():
    assert not main.skin(sphere(), 0.5)
    plate = trimesh.creation.box((100, 100, 0.3))
    assert main.skin(plate, 0.5)


def test_main_drops_a_floater_and_measures_against_what_it_kept(tmp_path):
    body = broken(sphere())
    speck = trimesh.creation.icosphere(subdivisions=1, radius=1)
    speck.apply_translation([40, 0, 0])
    stl = tmp_path / "ball.stl"
    trimesh.util.concatenate([body, speck]).export(stl)
    out = tmp_path / "out"
    out.mkdir()
    req = {"inputs": {"object": {"id": "ball", "stl": str(stl), "role": "part"}},
           "params": {"mode": "auto", "max_hole": 50, "detail": 0.5, "keep": "largest"},
           "out_dir": str(out), "work_dir": str(tmp_path)}
    result = main.main(req)
    assert result["data"]["deviation"]["max_mm"] < 1
    assert any("Dropped 1 loose piece" in w for w in result["warnings"])


def test_main_says_where_it_patched_and_looks_there(tmp_path):
    stl = tmp_path / "ball.stl"
    broken(sphere(), holes=((0, 0, 20),)).export(stl)
    out = tmp_path / "out"
    out.mkdir()
    moved = [1, 0, 0, 100, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    req = {"inputs": {"object": {"id": "ball", "name": "Ball", "stl": str(stl), "role": "part", "matrix": moved}},
           "params": {"mode": "auto", "max_hole": 50, "detail": 0.5, "keep": "all"},
           "out_dir": str(out), "work_dir": str(tmp_path)}
    result = main.main(req)
    patch = result["data"]["patches"][0]
    assert len(result["data"]["patches"]) == 1
    assert np.allclose(patch["center"], [0, 0, 20], atol=1.5)
    assert patch["normal"][2] > 0.9
    assert "closed 1 hole" in result["summary"] and result["summary"].startswith("Repaired Ball:")
    close_up = result["preview"]["views"][1]
    # In the world, where the object sits, looked at from above the patch.
    assert np.allclose(close_up["center"], [100, 0, 20], atol=1.5)
    assert close_up["elevation"] > 45


def test_overlapping_closed_pieces_are_merged_not_cut_apart():
    a = trimesh.creation.box((20, 20, 20))
    b = trimesh.creation.box((20, 20, 20))
    b.apply_translation((10, 10, 10))
    out, steps, notes = main.repair(trimesh.util.concatenate([a, b]), "auto", 50, 0.5, "all")
    assert steps[-1] == "union"
    assert main.ok(main.check(out))
    assert out.volume == pytest.approx(15000, rel=1e-6)
    assert len(out.split(only_watertight=False)) == 1


def test_a_small_solid_is_not_a_skin():
    assert not main.thin(trimesh.creation.icosphere(subdivisions=3, radius=1.5), 1.0)
