import glob
import json
import os
from pathlib import Path

import numpy as np
import pytest
import trimesh

from clay_py import mesh_repair
from clay_py import negative as negative_module
from clay_py.negative import hull, load_solid, negative, to_trimesh

# The repo's two eval scans: the planter is open (122 open edges), the knob closed. The plan
# measured seven real scans from a Clay workspace; CLAY_PY_SCANS, a glob, adds those or any others,
# e.g. CLAY_PY_SCANS='/path/to/workspace/*/.clay/reference.stl'.
EVAL = Path(__file__).resolve().parents[2] / "priv" / "eval" / "files"
SCANS = [EVAL / "broken_planter.stl", EVAL / "knob_scan.stl", *sorted(map(Path, glob.glob(os.environ.get("CLAY_PY_SCANS", ""))))]


def test_hull_keeps_every_point_it_was_given():
    # A clip corner grown by the clearance ball: Manifold.hull_points (3.5.4) left the
    # corner 0.231 mm from its wall here, where the ball puts it 0.3737 mm inside.
    points = np.load(Path(__file__).parent / "data" / "hull_repro_points.npy")
    shell = to_trimesh(hull(points))
    planes = np.einsum("ij,ij->i", shell.face_normals, shell.triangles[:, 0])
    assert (points @ shell.face_normals.T - planes).max() < 1e-6
    corner = np.array([-19.56, 24.5, 68.0])
    assert (planes - shell.face_normals @ corner).min() == pytest.approx(0.3737, abs=1e-3)


def test_a_hull_that_qhull_triangulates_with_a_zero_area_facet_still_builds():
    # A convex piece of a thin cup grown by the ball, at two poses as it tips. Scaled to the unit
    # box, Qhull split a flat facet into a zero-area triangle whose winding couldn't be told, and
    # the whole negative failed: "couldn't build a convex hull of 170 points (NotManifold)".
    points = np.load(Path(__file__).parent / "data" / "hull_sliver_points.npy")
    shell = to_trimesh(hull(points))
    assert shell.is_watertight
    planes = np.einsum("ij,ij->i", shell.face_normals, shell.triangles[:, 0])
    assert (points @ shell.face_normals.T - planes).max() < 1e-6


def test_a_path_of_two_segments_is_solid_all_along(tmp_path):
    # An L slides 30 mm along -X, then lifts 40 mm: two straight segments, each summed exactly.
    foot = trimesh.creation.box([20, 10, 10], trimesh.transformations.translation_matrix([10, 5, 5]))
    post = trimesh.creation.box([10, 10, 20], trimesh.transformations.translation_matrix([5, 5, 10]))
    trimesh.boolean.union([foot, post], engine="manifold").export(tmp_path / "l.stl")
    poses = [np.eye(4), trimesh.transformations.translation_matrix([-30, 0, 0]), trimesh.transformations.translation_matrix([-30, 0, 40])]
    (tmp_path / "poses.json").write_text(json.dumps({"matrices": [p.ravel().tolist() for p in poses]}))
    out = negative(tmp_path / "l.stl", tmp_path / "poses.json", 0.4, tmp_path / "n.stl")
    assert "exact Minkowski sum along 2 straight segments" in out["method"]
    assert out["clearance_mm"] >= 0.4 - 1e-6 and out["warnings"] == []
    mesh = trimesh.load(out["output"])
    # the foot's middle at the end of the slide, half way up the lift, and at the top
    assert mesh.contains([[-20, 5, 5], [-20, 5, 25], [-20, 5, 45]]).all()
    # the notch never meets the lift: above the foot's far end it stays empty until the post passes
    assert not mesh.contains([[15, 5, 15]]).any()
    solid, _ = load_solid(out["output"])
    assert solid.volume() == pytest.approx(mesh.volume, rel=1e-6)


def agree(path, monkeypatch):
    # load_solid's first look at the mesh always fails here, so a closed scan is repaired too
    real, looked = negative_module._solid, []

    def solid(mesh):
        looked.append(mesh)
        return None if len(looked) == 1 else real(mesh)

    monkeypatch.setattr(negative_module, "_solid", solid)
    _, note = load_solid(path)
    closed = mesh_repair.close(trimesh.load(path, force="mesh"))
    assert np.array_equal(closed.mesh.vertices, looked[1].vertices)
    assert np.array_equal(closed.mesh.faces, looked[1].faces)
    assert note == f"{path.name} was not closed, filled {closed.loops} hole{'s' * (closed.loops != 1)}"


@pytest.mark.parametrize("path", SCANS, ids=lambda p: p.parents[1].name if p.name == "reference.stl" else p.stem)
def test_mesh_repair_closes_a_scan_as_load_solid_does(path, monkeypatch):
    agree(path, monkeypatch)


def test_mesh_repair_turns_an_inside_out_scan_as_load_solid_does(tmp_path, monkeypatch):
    # The scans above already face out, so this is the one where fixing the normals turns it.
    mesh = trimesh.load(EVAL / "broken_planter.stl", force="mesh")
    mesh.invert()
    mesh.export(tmp_path / "planter.stl")
    agree(tmp_path / "planter.stl", monkeypatch)
