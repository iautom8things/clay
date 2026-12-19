"""Seams (clay_py.seams): taps and drawn curves become exact seam loops on the capsule figure,
completion finds the contacts a drawn loop misses, the embedding keeps every face's STL id and
a closed 2-manifold, and the refusals fire."""

import os
import time
from pathlib import Path

import numpy as np
import pytest
import shapely
import trimesh
from scipy.spatial import cKDTree
from test_caps import capsule_profile, revolve

import figure
from clay_py import parts, seams
from clay_py.seams import SeamError


@pytest.fixture(scope="module")
def fig():
    return figure.build()


@pytest.fixture(scope="module")
def surf(fig):
    return seams.surface(fig.triangles, "Figure")


@pytest.fixture(scope="module")
def tree(fig):
    return parts.prepare(fig.triangles)


def arm_seed(tree, fig, natural=False):
    """A tap on the right forearm, at the part a user would size it to: the stop whose area is
    nearest the arm with its hand (one Bigger from the forearm), or the natural part."""
    face, point, _ = parts.closest(tree, figure.FOREARM)
    arm = fig.mesh.area_faces[fig.part("arm_r")].sum()
    node = parts.natural(tree, face) if natural else min(parts.stops(tree, face), key=lambda n: abs(np.log(tree.area[n] / arm)))
    return dict(parts.describe(tree, node, face, point), keep=False)


def iou(fig, mask, part):
    a, want = fig.mesh.area_faces, fig.part(part)
    return a[mask & want].sum() / a[mask | want].sum()


@pytest.fixture(scope="module")
def taken(surf, tree, fig):
    return seams.seam(surf, seeds=[arm_seed(tree, fig)], tree=tree)


def test_a_tap_takes_the_arm_with_its_hand_and_its_three_seams(taken, fig):
    assert iou(fig, taken.stl_piece, "arm_r") >= 0.95
    assert len(taken.loops) == 3
    assert not any(loop.added or loop.drawn for loop in taken.loops)
    assert not taken.attached and taken.warnings == []


def test_the_natural_part_stays_on_the_arm(surf, tree, fig):
    s = seams.seam(surf, seeds=[arm_seed(tree, fig, natural=True)], tree=tree)
    a = fig.mesh.area_faces
    assert a[s.stl_piece & fig.part("arm_r")].sum() / a[s.stl_piece].sum() >= 0.95


def test_a_keep_seed_after_a_take_seed_keeps_its_part(tree, fig):
    take = arm_seed(tree, fig)
    keep = dict(arm_seed(tree, fig, natural=True), keep=True)
    alone = seams.piece_from_seeds(tree, [take])
    kept = seams.piece_from_seeds(tree, [take, keep])
    assert 0 < kept.sum() < alone.sum() and not (kept & ~alone).any()


def test_a_drawn_shoulder_curve_is_still_attached_and_completion_adds_the_contacts(surf, fig):
    s = seams.seam(surf, curve=[figure.shoulder_curve(fig).tolist()])
    assert s.attached
    drawn = [loop for loop in s.loops if loop.drawn]
    added = [loop for loop in s.loops if loop.added]
    assert len(drawn) == 1 and len(added) == 2
    # The elbow on the torso and the fist on the leg, both shorter than the shoulder.
    assert all(loop.length_mm < drawn[0].length_mm for loop in added)
    assert iou(fig, s.stl_piece, "arm_r") >= 0.95


def test_a_curve_that_separates_needs_nothing_added(surf, fig):
    s = seams.seam(surf, curve=[figure.NECK])
    assert not s.attached and len(s.loops) == 1 and s.loops[0].drawn
    centres = fig.mesh.triangles_center
    head = centres[:, 2] > 75
    assert np.abs(head ^ s.stl_piece).sum() / head.sum() < 0.05
    # The ring runs round the neck, smoothed and laid on the surface: about 2 pi 4 mm, no fold.
    assert s.warnings == []
    assert s.loops[0].length_mm == pytest.approx(2 * np.pi * 4, rel=0.05)


def test_the_figure_never_folds_through_itself(fig):
    """Manifold's hull of two spheres along z folded the neck through itself, and a ring round it
    doubled back on its way: the figure's capsules are Qhull's hulls."""
    for z in (62, 72, 75, 78):
        for ring in fig.mesh.section([0, 0, 1], [0, 0, z]).discrete:
            assert shapely.LinearRing(ring[:, :2]).is_simple


def test_a_face_path_reaches_past_the_next_face(surf):
    # Three faces on from a face, walking through faces that share an edge.
    f = 1000
    hop = {f: None}
    for _ in range(3):
        for g in list(hop):
            for e in surf.FE[g]:
                hop.setdefault(int(surf.EF[e, 1] if surf.EF[e, 0] == g else surf.EF[e, 0]), g)
    far = next(g for g in hop if g not in {f} | {int(x) for e in surf.FE[f] for x in surf.EF[e]})
    path = seams._face_path(surf, [f], {far})
    assert path is not None and len(path) >= 2
    at = f
    for e in path:
        assert at in surf.EF[e]
        at = int(surf.EF[e, 1] if surf.EF[e, 0] == at else surf.EF[e, 0])
    assert at == far


def test_a_switchback_is_cut_out():
    # A ring of edges round a capsule with a spur two rows up and back down beside it.
    V, F, _ = revolve(capsule_profile(6.0, -20, 20), 96)
    s = seams.surface(V[F])
    ids = cKDTree(s.V).query(V)[1]  # the welded id of each of V's vertices
    rows = np.flatnonzero(np.isclose(V[:, 0], 0.0) & (np.linalg.norm(V[:, 1:], axis=1) > 5))
    a = rows[0]
    up = a + 96
    ring = [int(ids[a + i]) for i in range(96)]
    spur = [int(ids[x]) for x in (up + 10, up + 96 + 10, up + 96 + 11, up + 11)]
    cyc = ring[:11] + spur + ring[11:]
    assert (s.edge_ids(cyc, np.roll(cyc, -1)) >= 0).all()
    assert seams._unspike(s, cyc) == ring


def test_a_seed_with_a_curve_chooses_the_side(surf, fig):
    s = seams.seam(surf, curve=[figure.NECK], seeds=[{"at": [0, 0, 97], "keep": True}])
    assert fig.mesh.triangles_center[s.stl_piece][:, 2].max() < 76
    s = seams.seam(surf, curve=[figure.NECK], seeds=[{"at": [0, 0, 20], "keep": False}])
    assert fig.mesh.triangles_center[s.stl_piece][:, 2].max() < 76


def test_noise_still_finds_the_arm(fig):
    lumpy = figure.noisy(fig, 0.1)
    s = seams.seam(lumpy.triangles, curve=[figure.shoulder_curve(fig).tolist()])
    assert iou(lumpy, s.stl_piece, "arm_r") >= 0.95
    assert sum(loop.added for loop in s.loops) == 2


def test_the_embedding_is_exact(taken, fig):
    mesh = trimesh.Trimesh(taken.vertices, taken.faces, process=False)
    assert mesh.is_watertight and mesh.is_winding_consistent
    assert mesh.euler_number == fig.mesh.euler_number
    # Every STL face is there, split or whole, its pieces filling it exactly and lying in its plane.
    parent = taken.parent
    assert np.array_equal(np.unique(parent), np.arange(len(fig.mesh.faces)))
    assert np.all(np.diff(parent) >= 0)
    area = np.bincount(parent, mesh.area_faces, len(fig.mesh.faces))
    assert np.allclose(area, fig.mesh.area_faces, rtol=1e-6, atol=1e-9)
    normal = fig.mesh.face_normals[parent]
    offset = np.einsum("ij,ij->i", normal, fig.mesh.triangles[parent, 0])
    for k in range(3):
        assert np.abs(np.einsum("ij,ij->i", normal, taken.vertices[taken.faces[:, k]]) - offset).max() < 1e-6
    split = np.bincount(parent) > 1
    assert split.sum() > 0
    # No sliver: the snap keeps new faces off the old corners.
    assert mesh.area_faces.min() > 1e-7


def test_the_loops_are_mesh_edges_with_the_piece_on_their_left(taken):
    he = {(int(a), int(b)): f for f, tri in enumerate(taken.faces) for a, b in zip(tri, np.roll(tri, -1))}
    for loop in taken.loops:
        v = loop.vertices
        for a, b in zip(v, np.roll(v, -1)):
            assert taken.piece[he[(int(a), int(b))]] and not taken.piece[he[(int(b), int(a))]]
        assert loop.length_mm == pytest.approx(np.linalg.norm(loop.points - np.roll(loop.points, -1, axis=0), axis=1).sum())
    # The piece is the part the loops close off, and the seam moved it little.
    moved = np.abs(np.bincount(taken.parent, taken.piece.astype(float)) / np.bincount(taken.parent) - taken.stl_piece)
    assert moved.mean() < 0.01


def test_smoothing_stays_near_the_raw_seam(surf, taken):
    raw = np.concatenate([np.asarray(c) for c in seams._border(surf, taken.stl_piece)[0]])
    tree = trimesh.proximity.ProximityQuery(trimesh.PointCloud(surf.V[raw]))
    for loop in taken.loops:
        d, _ = tree.vertex(loop.points)
        assert d.max() <= seams.DRIFT + surf.mean_edge


def test_two_runs_give_identical_bytes(surf, tree, fig):
    def run():
        s = seams.seam(fig.triangles, seeds=[arm_seed(tree, fig)], tree=tree)
        parts_ = [s.vertices, s.faces, s.parent, s.piece, s.stl_piece] + [x for loop in s.loops for x in (loop.vertices, loop.points)]
        return b"".join(np.ascontiguousarray(p).tobytes() for p in parts_)

    assert run() == run()


def test_a_pinch_moves_one_face(surf):
    # Two faces meeting only at a vertex: the seam would touch itself there.
    v = int(np.argmax(np.bincount(surf.F[surf.live].ravel())))
    fan = surf.vertex_faces(v)
    a = int(fan[0])
    c = next(int(f) for f in fan if not set(surf.FE[f]) & set(surf.FE[a]))
    mask = np.zeros(len(surf.F), bool)
    mask[[a, c]] = True
    assert seams._border(surf, mask)[1] == [v]
    fixed = seams._unpinch(surf, mask, v)
    assert (fixed != mask).sum() == 1 and seams._border(surf, fixed)[1] == []


def test_refusals(fig, surf):
    with pytest.raises(SeamError, match=r"isn't closed \(\d+ open edges\)") as e:
        seams.surface(figure.holed(fig).triangles, "Figure")
    assert e.value.code == "not_closed" and len(e.value.where)

    def refused(code, **kw):
        with pytest.raises(SeamError) as e:
            seams.seam(surf, **kw)
        assert e.value.code == code, e.value
        return e.value

    neck = np.array(figure.NECK)
    refused("too_few_points", curve=[neck[:2].tolist()])
    refused("far_point", curve=[(neck + [0, 0, 40]).tolist()])
    # A bow tie on the torso's back: its diagonals cross.
    y = np.sqrt(11**2 - 4**2)
    refused("self_crossing", curve=[[[-4, y, 45], [4, y, 55], [4, y, 45], [-4, y, 55]]])
    # Three points in a row down the back: the way back retraces the way out.
    refused("backtrack", curve=[[[0, 11, 45], [0, 11, 50], [0, 11, 55]]])
    refused("no_piece", piece=np.zeros(len(fig.mesh.faces), bool))
    refused("whole_part", piece=np.ones(len(fig.mesh.faces), bool))
    refused("no_piece")
    two = figure.with_ball(fig)
    ball = seams.surface(two.triangles)
    with pytest.raises(SeamError) as e:
        seams.seam(ball, curve=[[figure.FOREARM.tolist(), [40, 0, 14], [44, 0, 10]]])
    assert e.value.code == "unreachable"
    with pytest.raises(SeamError) as e:
        seams.seam(ball, piece=two.labels == "ball")
    assert e.value.code == "no_seam"


def test_a_second_body_stays_with_the_rest(fig):
    two = figure.with_ball(fig)
    s = seams.seam(two.triangles, curve=[figure.shoulder_curve(fig).tolist()])
    assert not s.stl_piece[two.labels == "ball"].any() and s.warnings == []
    assert iou(two, s.stl_piece, "arm_r") >= 0.95


def test_a_seed_off_the_surface_is_refused(surf, tree):
    with pytest.raises(SeamError) as e:
        seams.seam(surf, seeds=[{"at": [0, 0, 200], "keep": False}], tree=tree)
    assert e.value.code == "far_point"


TESTMESH = os.environ.get("CLAY_TESTMESH")


@pytest.mark.skipif(not TESTMESH, reason="set CLAY_TESTMESH to the folder holding boy.stl")
def test_boy_forearm_tap_within_budget():
    path = Path(TESTMESH) / "boy.stl"
    tree = parts.prepare_stl(path)
    face, point, _ = parts.closest(tree, [14.0, -2.5, 34.0])
    seed = dict(parts.describe(tree, parts.natural(tree, face), face, point, tree.sha256), keep=False)
    best, s = None, None
    for _ in range(2):
        t = time.perf_counter()
        s = seams.seam(path, seeds=[seed], tree=tree, name="Boy")
        best = min(best or 1e9, time.perf_counter() - t)
    assert best <= 1.0
    assert len(s.loops) >= 2
    mesh = trimesh.Trimesh(s.vertices, s.faces, process=False)
    assert mesh.is_watertight and mesh.is_winding_consistent
