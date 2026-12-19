import numpy as np
import pytest
import trimesh

from clay_py import orient


@pytest.mark.parametrize("rotate", [[0, 0, 0], [90, 0, 0], [0, -90, 0], [30, 45, 60], [180, 0, 90], [-120, 10, 5]])
def test_euler_inverts_openscad_rotation(rotate):
    r = orient.rotation(rotate)
    assert np.allclose(orient.rotation(orient.euler(r)), r, atol=1e-4)


def test_rotation_matches_openscad_order():
    # OpenSCAD's rotate([90, 0, 90]) turns X first: +Y goes to +Z, then Z spins it, so +Y ends at +Z.
    assert np.allclose(orient.rotation([90, 0, 90]) @ [0, 1, 0], [0, 0, 1], atol=1e-9)
    assert np.allclose(orient.rotation([90, 0, 90]) @ [1, 0, 0], [0, 1, 0], atol=1e-9)


def lid():
    """A 60 x 40 plate with a lip hanging under it, modelled as it sits on a box."""
    plate = trimesh.creation.box([60, 40, 3])
    plate.apply_translation([0, 0, 1.5])
    lip = trimesh.creation.box([50, 30, 3])
    lip.apply_translation([0, 0, -1.5])
    return trimesh.boolean.union([plate, lip], engine="manifold")


def test_placed_sets_the_part_on_the_bed_centred():
    m, matrix = orient.placed(lid(), [180, 0, 0])
    lo, hi = m.bounds
    assert lo[2] == pytest.approx(0)
    assert (lo[0] + hi[0]) / 2 == pytest.approx(0) and (lo[1] + hi[1]) / 2 == pytest.approx(0)
    # The same matrix moves other points (pockets) with the mesh.
    assert np.allclose(trimesh.transform_points(lid().vertices, matrix), m.vertices)


def test_a_lid_with_a_lip_prints_upside_down():
    best = orient.choose(lid())
    assert best["candidates"][0]["overhang_area_mm2"] == 0
    down = orient.rotation(best["best"]).T @ [0, 0, -1]
    assert np.allclose(down, [0, 0, 1], atol=1e-6), "the plate's top faces the bed"


def test_candidates_put_different_faces_down_and_include_a_tilted_hull_face():
    wedge = trimesh.Trimesh(vertices=[[0, 0, 0], [40, 0, 0], [0, 20, 0], [40, 20, 0], [0, 0, 20], [0, 20, 20]], faces=[[0, 2, 1], [1, 2, 3], [0, 1, 4], [2, 5, 3], [0, 4, 5], [0, 5, 2], [1, 3, 5], [1, 5, 4]])
    cands = orient.candidates(wedge)
    assert 6 <= len(cands) <= orient.MAX_CANDIDATES
    downs = [orient.rotation(c).T @ [0, 0, -1] for c in cands]
    slope = np.array([1, 0, 2]) / np.sqrt(5)  # the wedge's sloped face, outward
    assert any(np.allclose(d, slope, atol=1e-3) for d in downs)


def test_a_flex_beam_standing_up_and_a_pocket_facing_down_cost_score():
    beam = trimesh.creation.box([60, 8, 2])
    flat = orient.score(beam, [0, 0, 0], {"flex": [{"axis": [1, 0, 0]}]})
    upright = orient.score(beam, [0, 90, 0], {"flex": [{"axis": [1, 0, 0]}]})
    assert upright["score"] - flat["score"] > orient.FLEX_PENALTY - 500
    assert any("bends across layers" in n for n in upright["notes"])

    holes = {"holes": [{"axis": [0, 0, 1], "feature": "insert"}]}
    up, down = orient.score(beam, [0, 0, 0], holes), orient.score(beam, [180, 0, 0], holes)
    assert down["score"] - up["score"] == pytest.approx(orient.POCKET_PENALTY, abs=1)


def test_fits_the_usable_bed_only():
    assert orient.score(trimesh.creation.box([240, 10, 10]), [0, 0, 0])["fits_bed"]
    too_long = orient.score(trimesh.creation.box([250, 10, 10]), [0, 0, 0])
    assert not too_long["fits_bed"] and too_long["score"] > orient.TOO_BIG / 2


def test_bed_fit_is_scored_on_the_printer_the_export_is_for():
    bar = trimesh.creation.box([200, 30, 10])
    assert orient.score(bar, [0, 0, 0])["fits_bed"]
    small = orient.score(bar, [0, 0, 0], {"bed": [180, 180, 180], "printer": "A1 mini"})
    assert not small["fits_bed"]
    assert "180 x 180 x 180 mm A1 mini" in small["notes"][0]
