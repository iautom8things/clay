"""clay-py plugin-check on meshes the gate must tell apart."""

import numpy as np
import trimesh
from manifold3d import Manifold

from clay_py.plugin_check import measure, plugin_check
from clay_py.negative import to_trimesh


def write(tmp_path, name, mesh) -> str:
    path = tmp_path / f"{name}.stl"
    mesh.export(path)
    return str(path)


def test_a_closed_box_is_closed_and_manifold(tmp_path):
    m = measure(write(tmp_path, "box", to_trimesh(Manifold.cube((20, 10, 5)))))
    assert m["closed"] and m["manifold"]
    assert m["open_edges"] == 0
    assert m["components"] == 1
    assert m["bbox"]["size"] == [20, 10, 5]
    assert abs(m["volume_mm3"] - 1000) < 0.1


def test_a_box_missing_a_face_is_open(tmp_path):
    box = to_trimesh(Manifold.cube((10, 10, 10)))
    open_box = trimesh.Trimesh(vertices=box.vertices, faces=box.faces[:-1], process=False)
    m = measure(write(tmp_path, "open", open_box))
    assert not m["closed"] and not m["manifold"]
    assert m["open_edges"] == 3


def test_vertices_a_hair_apart_are_welded(tmp_path):
    box = to_trimesh(Manifold.cube((10, 10, 10)))
    tris = box.triangles.reshape(-1, 3) + np.random.default_rng(1).uniform(-2e-6, 2e-6, (len(box.faces) * 3, 3))
    soup = trimesh.Trimesh(vertices=tris, faces=np.arange(len(tris)).reshape(-1, 3), process=False)
    assert measure(write(tmp_path, "soup", soup))["closed"]


def test_two_bodies_are_counted(tmp_path):
    two = Manifold.cube((5, 5, 5)) + Manifold.cube((5, 5, 5)).translate((10, 0, 0))
    out = plugin_check([write(tmp_path, "two", to_trimesh(two))])
    assert out["meshes"][0]["components"] == 2


def test_an_empty_file_is_an_error_not_a_crash(tmp_path):
    path = tmp_path / "empty.stl"
    path.write_bytes(b"")
    m = measure(str(path))
    assert m["triangles"] == 0 and "error" in m
