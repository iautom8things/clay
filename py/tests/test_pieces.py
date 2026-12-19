import numpy as np
import pytest
import trimesh

from clay_py.pieces import count, group_pieces


def box(size, at):
    return trimesh.creation.box(size).apply_translation(at)


def joined(*meshes):
    return trimesh.util.concatenate(meshes)


def test_one_body_is_one_piece():
    assert count(box([20, 20, 5], [0, 0, 2.5])) == 1


def test_bodies_apart_are_pieces_in_reading_order():
    # Back row first, then left to right.
    mesh = joined(box([10, 10, 5], [40, 0, 2.5]), box([10, 10, 5], [0, 0, 2.5]), box([10, 10, 5], [0, 40, 2.5]))
    labels = group_pieces(mesh)
    assert labels.max() + 1 == 3
    centre = {int(k): mesh.triangles_center[labels == k].mean(axis=0)[:2].round().tolist() for k in range(3)}
    assert centre == {0: [0, 40], 1: [0, 0], 2: [40, 0]}


def test_a_print_in_place_gap_keeps_one_piece():
    # A lid 0.4 mm over a tray: its corners are 10 mm in from the tray's, over the tray's big top face.
    assert count(joined(box([60, 60, 5], [0, 0, 2.5]), box([40, 40, 2], [0, 0, 6.4]))) == 1
    # 3 mm apart, they are two.
    assert count(joined(box([60, 60, 5], [0, 0, 2.5]), box([40, 40, 2], [0, 0, 9]))) == 2


def test_finely_meshed_bodies_close_together_are_one_piece():
    # A ring 0.3 mm round a long pin of 1024 sections: the pin's faces are long, thin and smaller
    # than a cell, and its corners are 20 mm from the ring.
    def pin(at=0):
        return trimesh.creation.cylinder(radius=1.0, height=50, sections=1024).apply_translation([at, 0, 25])

    ring = trimesh.creation.annulus(r_min=1.3, r_max=4.0, height=5, sections=1024).apply_translation([0, 0, 22.5])
    assert count(joined(pin(), ring)) == 1
    assert count(joined(pin(30), ring)) == 2


@pytest.mark.parametrize("z", [7.9, 5.0])
def test_a_sealed_pocket_belongs_to_the_body_around_it(z):
    # A sealed magnet pocket is a shell facing in: under a 0.6 mm cover, or 3.5 mm inside.
    block = trimesh.boolean.difference([box([30, 30, 10], [0, 0, 5]), trimesh.creation.cylinder(5, 3, sections=64).apply_translation([0, 0, z])], engine="manifold")
    assert len(block.split(only_watertight=False)) == 2
    assert count(block) == 1
    labels = group_pieces(joined(block, box([10, 10, 5], [40, 0, 2.5])))
    assert labels.max() == 1 and len(set(labels[: len(block.faces)])) == 1


def test_a_chain_of_close_bodies_is_one_piece():
    # Four bars 0.3 mm apart end to end: 31 mm long, one piece.
    assert count(joined(*[box([7.5, 5, 5], [x * 7.8, 0, 2.5]) for x in range(4)])) == 1


def test_slivers_and_specks_join_the_nearest_piece():
    flat = trimesh.Trimesh([[50, 0, 0], [60, 0, 0], [60, 10, 0], [50, 10, 0]], [[0, 1, 2], [0, 2, 3]], process=False)
    speck = box([0.5, 0.5, 0.5], [0, 30, 0.25])
    mesh = joined(box([20, 20, 5], [0, 0, 2.5]), box([20, 20, 5], [90, 0, 2.5]), flat, speck)
    labels = group_pieces(mesh)
    # The sheet is nearer the right block, the speck the left one.
    assert labels.max() == 1 and len(labels) == len(mesh.faces)
    left, right, sheet, specks = np.split(labels, [12, 24, 26])
    assert set(left) == {0} and set(right) == {1} and set(sheet) == {1} and set(specks) == {0}


def test_every_face_gets_a_piece_and_the_order_of_faces_holds():
    mesh = joined(box([10, 10, 5], [0, 0, 2.5]), box([10, 10, 5], [30, 0, 2.5]))
    labels = group_pieces(mesh)
    assert len(labels) == len(mesh.faces)
    assert np.array_equal(labels[:12], np.zeros(12)) and np.array_equal(labels[12:], np.ones(12))
