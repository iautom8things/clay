"""fit_bed: shrinks evenly to the printer's usable volume, keeps the floor and footprint centre."""

import importlib.util
import os

import numpy as np
import pytest
import trimesh

spec = importlib.util.spec_from_file_location("fit_bed_main", os.path.join(os.path.dirname(__file__), "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)

A1MINI = [168, 168, 180]


def test_the_factor_fits_the_tightest_axis():
    assert main.factor([300, 100, 50], A1MINI, 2) == (168 - 4) / 300
    assert main.factor([100, 100, 400], A1MINI, 2) == (180 - 2) / 400
    assert main.factor([10, 10, 10], A1MINI, 2) == 1.0


def test_scale_keeps_the_floor_and_the_middle():
    mesh = trimesh.creation.box((300, 100, 50), trimesh.transformations.translation_matrix((10, 20, 25)))
    out = main.scale(mesh, 0.5)
    assert np.allclose(out.extents, [150, 50, 25])
    assert np.isclose(out.bounds[0][2], 0)
    assert np.allclose(out.bounds.mean(axis=0)[:2], [10, 20])
    assert out.is_watertight


def request(volumes):
    stand = {"id": "stand", "name": "Stand", "stl": "unused.stl", "hardware": [], "volumes": volumes}
    return {"inputs": {"object": stand}, "params": {"margin": 2}, "context": {"printer": {"usable": A1MINI}}}


def test_a_part_with_volumes_is_refused_before_anything_loads():
    hole = {"id": "stand_hole", "name": "Hole", "kind": "carve"}
    slot = {"id": "stand_slot", "name": "Slot", "kind": "carve"}

    with pytest.raises(main.cp.UserError) as one:
        main.main(request([hole]))

    assert str(one.value) == (
        "Shrinking the Stand to fit would shrink its Hole too. "
        'Split it to fit instead (plugins_search "split to fit"), or remove it first.'
    )

    with pytest.raises(main.cp.UserError) as two:
        main.main(request([hole, slot]))

    assert str(two.value).startswith("Shrinking the Stand to fit would shrink its Hole and Slot too.")
    assert str(two.value).endswith("or remove them first.")
    assert main.volumes_refusal(request([])["inputs"]["object"]) is None
    # A request from before volumes, or one built by hand, carries none.
    assert main.volumes_refusal({"name": "Stand"}) is None
