"""step_import: STEP files from build123d come in at size, on the bed, closed."""

import importlib.util
import json
import os

import numpy as np
import pytest
from build123d import Box, Cylinder, Pos, export_step, fillet

import clay_plugin as cp

spec = importlib.util.spec_from_file_location("step_main", os.path.join(os.path.dirname(__file__), "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)


def bracket(path):
    """A 40 x 20 x 6 mm plate with an 8 mm hole, its vertical edges filleted, off the origin."""
    plate = Box(40, 20, 6)
    plate = fillet(plate.edges().filter_by(lambda e: abs(e.tangent_at(0).Z) > 0.99), 3)
    part = Pos(100, 50, 30) * (plate - Cylinder(4, 10))
    export_step(part, str(path))
    return part


def read_stl(path):
    with open(path, "rb") as f:
        data = f.read()
    n = int.from_bytes(data[80:84], "little")
    rec = np.frombuffer(data, dtype=np.dtype([("n", "<3f4"), ("v", "<9f4"), ("a", "<u2")]), count=n, offset=84)
    return rec["v"].reshape(-1, 3, 3)


def closed(tris) -> bool:
    keys = np.round(tris, 4)
    edges = {}
    for t in keys:
        for a, b in ((0, 1), (1, 2), (2, 0)):
            e = tuple(sorted((tuple(t[a]), tuple(t[b]))))
            edges[e] = edges.get(e, 0) + 1
    return all(c % 2 == 0 for c in edges.values())


def request(tmp_path, step, **params):
    out = tmp_path / "out"
    out.mkdir(exist_ok=True)
    return {
        "inputs": {"file": {"path": str(step), "sha256": "x"}},
        "params": {"role": "part", "up": "z", "tolerance": 0.05, "angular_tolerance": 5, **params},
        "out_dir": str(out),
        "limits": {"max_triangles": 1_500_000},
    }


def test_a_step_part_comes_in_at_size_centred_on_the_bed_and_closed(tmp_path):
    step = tmp_path / "Bracket v2.step"
    part = bracket(step)
    res = main.main(request(tmp_path, step))
    [out] = res["outputs"]
    assert (out["id"], out["label"], out["role"]) == ("bracket_v2", "Bracket v2", "part")
    tris = read_stl(tmp_path / "out" / out["file"])
    lo, hi = tris.reshape(-1, 3).min(axis=0), tris.reshape(-1, 3).max(axis=0)
    assert np.allclose(hi - lo, [40, 20, 6], atol=0.01)
    assert np.allclose([lo[0] + hi[0], lo[1] + hi[1], lo[2]], 0, atol=0.01)
    assert closed(tris)
    assert res["data"]["solids"] == 1 and res["data"]["volume_cm3"] == pytest.approx(part.volume / 1000, rel=1e-3)
    assert res["summary"].startswith("Imported Bracket v2.step: 40.0 x 20.0 x 6.0 mm, 1 solid,")


def test_up_turns_a_y_up_file_and_a_coarser_tolerance_has_fewer_triangles(tmp_path):
    step = tmp_path / "b.stp"
    bracket(step)
    fine = main.main(request(tmp_path, step, up="y"))
    assert np.allclose(fine["data"]["size_mm"], [40, 6, 20], atol=0.01), "the file's +Y is up now"
    coarse = main.main(request(tmp_path, step, tolerance=0.5, angular_tolerance=10))
    assert coarse["data"]["triangles"] < fine["data"]["triangles"]


def test_a_file_that_isnt_step_says_so(tmp_path):
    bad = tmp_path / "notes.step"
    bad.write_text("hello")
    with pytest.raises(cp.UserError, match="isn't a STEP file"):
        main.main(request(tmp_path, bad))
