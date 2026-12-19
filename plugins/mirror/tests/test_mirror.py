"""mirror: the mirror image stays in its box, closed and outward facing."""

import importlib.util
import os

import numpy as np
import pytest
import trimesh

spec = importlib.util.spec_from_file_location("mirror_main", os.path.join(os.path.dirname(__file__), "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)


def l_shape():
    a = trimesh.creation.box((30, 10, 5), trimesh.transformations.translation_matrix((15, 5, 2.5)))
    b = trimesh.creation.box((10, 20, 5), trimesh.transformations.translation_matrix((5, 20, 2.5)))
    return trimesh.boolean.union([a, b], engine="manifold")


def test_mirror_keeps_the_box_and_flips_the_shape():
    mesh = l_shape()
    out = main.mirror(mesh, "x")
    assert np.allclose(out.bounds, mesh.bounds)
    assert out.is_watertight and out.volume > 0
    assert abs(out.volume - mesh.volume) < 1e-6
    # The leg at small x moves to large x.
    assert out.vertices[out.vertices[:, 1] > 25][:, 0].min() >= 20 - 1e-9


def test_mirror_twice_is_the_original():
    mesh = l_shape()
    back = main.mirror(main.mirror(mesh, "y"), "y")
    assert np.allclose(np.sort(back.vertices, axis=0), np.sort(mesh.vertices, axis=0))


def test_mirror_z_flips_top_and_bottom_and_stays_watertight():
    a = trimesh.creation.box((20, 20, 4), trimesh.transformations.translation_matrix((0, 0, 2)))
    b = trimesh.creation.box((6, 6, 10), trimesh.transformations.translation_matrix((0, 0, 9)))
    mesh = trimesh.boolean.union([a, b], engine="manifold")
    out = main.mirror(mesh, "z")
    assert np.allclose(out.bounds, mesh.bounds)
    assert out.is_watertight and out.volume > 0
    assert abs(out.volume - mesh.volume) < 1e-6
    # The wide base originally at z=0..4 now sits at the top z=10..14.
    top_verts = out.vertices[out.vertices[:, 2] > 11]
    assert top_verts[:, 0].max() - top_verts[:, 0].min() > 19.5


def frame(x, y, z):
    m = np.eye(4)
    m[:3, 3] = (x, y, z)
    return m.ravel().tolist()


def test_holes_on_the_mirror_plane_or_in_pairs_stay_put():
    lo, hi = np.array([0, 0, 0]), np.array([40, 20, 10])
    centred = {"id": "screw", "feature": "clearance", "copies": [frame(20, 5, 10)]}
    pair = {"id": "pair", "feature": "clearance", "copies": [frame(5, 10, 10), frame(35, 10, 10)]}
    off = {"id": "off", "feature": "clearance", "copies": [frame(5, 10, 10)]}
    pinned = {"id": "magnet", "feature": None, "copies": [frame(5, 10, 10)]}
    assert main.moved_holes([centred, pair, pinned], "x", lo, hi) == []
    assert main.moved_holes([centred, off], "x", lo, hi) == ["off"]
    assert main.moved_holes([pair], "y", lo, hi) == []


def request(volumes):
    stand = {"id": "stand", "name": "Stand", "stl": "unused.stl", "hardware": [], "volumes": volumes}
    return {"inputs": {"object": stand}, "params": {"axis": "x"}}


def test_a_part_with_volumes_is_refused_before_anything_loads():
    hole = {"id": "stand_hole", "name": "Hole", "kind": "carve"}
    slot = {"id": "stand_slot", "name": "Slot", "kind": "carve"}

    with pytest.raises(main.cp.UserError) as one:
        main.main(request([hole]))

    assert str(one.value) == (
        "Mirroring the Stand would move its Hole off where it sits. "
        "Remove it, or ask in the chat to write it into the code first."
    )

    with pytest.raises(main.cp.UserError) as two:
        main.main(request([hole, slot]))

    assert str(two.value) == (
        "Mirroring the Stand would move its Hole and Slot off where they sit. "
        "Remove them, or ask in the chat to write them into the code first."
    )
    assert main.volumes_refusal(request([])["inputs"]["object"]) is None
    # A request from before volumes, or one built by hand, carries none.
    assert main.volumes_refusal({"name": "Stand"}) is None
