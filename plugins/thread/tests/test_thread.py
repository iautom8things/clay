"""thread: sizes, frames and entry points, then real cuts and studs made with OpenSCAD and BOSL2."""

import ast
import importlib.util
import os
import shutil
from pathlib import Path

import numpy as np
import pytest
import trimesh

import clay_plugin as cp

spec = importlib.util.spec_from_file_location("thread_main", os.path.join(os.path.dirname(__file__), "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)

PLUGINS = Path(__file__).resolve().parents[2]
LIBS = ":".join(str(PLUGINS / p / "lib") for p in ("bosl2", "threadlib"))
OPENSCAD = shutil.which("openscad")
needs_openscad = pytest.mark.skipif(OPENSCAD is None, reason="OpenSCAD isn't installed")


def box(x, y, z) -> trimesh.Trimesh:
    return trimesh.creation.box((x, y, z), trimesh.transformations.translation_matrix((0, 0, z / 2)))


def request(tmp_path, mesh, **params):
    stl = tmp_path / "part.stl"
    mesh.export(stl)
    for d in ("out", "work"):
        (tmp_path / d).mkdir(exist_ok=True)
    defaults = {"size": "M8", "kind": "internal", "at": [], "axis": [], "length": 0, "through": False}
    return {
        "inputs": {"object": {"id": "part", "stl": str(stl), "matrix": np.eye(4).ravel().tolist(), "print": {}}},
        "params": defaults | params,
        "out_dir": str(tmp_path / "out"),
        "work_dir": str(tmp_path / "work"),
        "context": {"fit": {"slop": 0.15}, "openscad": OPENSCAD, "openscadpath": LIBS},
    }


def output(tmp_path) -> trimesh.Trimesh:
    return trimesh.load(tmp_path / "out" / "part.stl", force="mesh")


def test_sizes():
    assert main.parse_size("M8") == {"lib": "bosl2", "d": 8.0, "pitch": 1.25, "label": "M8 x 1.25"}
    assert main.parse_size("M10x1")["pitch"] == 1.0
    assert main.parse_size("G1/2") == {"lib": "threadlib", "designator": "G1/2", "label": "G1/2"}
    with pytest.raises(cp.UserError, match="no ISO coarse pitch"):
        main.parse_size("M7")


def test_frame_points_z_along_the_axis_and_y_up():
    m = main.frame([1, 2, 3], [1, 0, 0], [0, 0, 1])
    assert np.allclose(m[:3, 2], [1, 0, 0]) and np.allclose(m[:3, 1], [0, 0, 1]) and np.allclose(m[:3, 3], [1, 2, 3])
    assert np.isclose(np.linalg.det(m[:3, :3]), 1.0)


def test_entry_is_the_surface_the_axis_meets_first():
    start, depth = main.entry(box(30, 30, 20), [3, 3, 50], [0, 0, -1], "internal")
    assert np.allclose(start, [3, 3, 20]) and depth == pytest.approx(20)
    start, _ = main.entry(box(30, 30, 20), [0, 0, 0], [0, 0, 1], "external")
    assert np.allclose(start, [0, 0, 20])


@needs_openscad
def test_a_blind_m8_hole_from_the_top(tmp_path):
    part = box(30, 30, 20)
    result = main.main(request(tmp_path, part))
    out = output(tmp_path)
    assert out.is_watertight
    # 16 mm (2 d) of thread: between a smooth bore at the mask's minor and major diameters
    minor, major = 8 - 1.0825 * 1.25 + 0.6, 8.6
    lost = part.volume - out.volume
    assert np.pi * (minor / 2) ** 2 * 16 < lost < np.pi * (major / 2 + 1.0) ** 2 * 17
    assert result["data"]["length_mm"] == 16 and result["warnings"] == []
    # a closed floor: the bottom 3 mm are solid
    floor = out.section(plane_origin=[0, 0, 2], plane_normal=[0, 0, 1]).to_2D()[0]
    assert all(len(p.interiors) == 0 for p in floor.polygons_full)


@needs_openscad
def test_a_short_part_gets_a_short_thread_and_a_warning(tmp_path):
    result = main.main(request(tmp_path, box(30, 30, 8)))
    assert result["data"]["length_mm"] == pytest.approx(6.5)
    assert any("1.5 d" in w for w in result["warnings"])


@needs_openscad
def test_a_stud_stands_on_the_top(tmp_path):
    main.main(request(tmp_path, box(30, 30, 10), size="M6", kind="external", length=20))
    out = output(tmp_path)
    assert out.is_watertight and out.body_count == 1
    assert out.bounds[1][2] == pytest.approx(30, abs=0.05)


@needs_openscad
def test_a_thread_that_breaks_out_is_refused(tmp_path):
    with pytest.raises(cp.UserError, match="breaks out"):
        main.main(request(tmp_path, box(10, 10, 20), size="M12"))


@needs_openscad
def test_a_named_pipe_thread_and_an_unknown_one(tmp_path):
    main.main(request(tmp_path, box(40, 40, 20), size="G1/2", through=True))
    assert output(tmp_path).is_watertight
    with pytest.raises(cp.UserError, match="no thread called G9/7"):
        main.main(request(tmp_path, box(40, 40, 20), size="G9/7"))


# US garden hose, 3/4-11.5 NH, from ASME B1.20.7 (inches): external and internal limits.
GHT_TPI = 11.5
GHT_EXT = {"major": (1.0455, 1.0625), "pitch": (0.9975, 1.0060), "minor_max": 0.9495}
GHT_INT = {"minor": (0.9595, 0.9765), "pitch": (1.0160, 1.0245), "major_min": 1.0725}


def table_row(designator):
    """[pitch, Rrotation, Dsupport, profile] for a designator, read from threadlib's table."""
    text = (PLUGINS / "threadlib" / "lib" / "threadlib" / "THREAD_TABLE.scad").read_text()
    row = next(line for line in text.splitlines() if line.startswith(f'["{designator}"'))
    return ast.literal_eval(row.rstrip(",")[len(f'["{designator}", '):-1])


def inches(mm):
    return mm / 25.4


@pytest.mark.parametrize("said", ["garden hose", "GHT", "3/4-11.5 NH", "3/4 ght"])
def test_a_garden_hose_thread_is_ght_not_bspp(said):
    spec = main.parse_size(said)
    assert spec["designator"] == "GHT" and spec["label"] == "GHT 3/4-11.5 NH"
    assert main.parse_size("1/4-20")["designator"] == "UNC-1/4" and main.parse_size("3/8-16")["designator"] == "UNC-3/8"


def test_the_ght_rows_match_the_standard():
    for designator, sign in (("GHT-ext", 1), ("GHT-int", -1)):
        pitch, r, support, profile = table_row(designator)
        assert 25.4 / pitch == pytest.approx(GHT_TPI)
        depth, base, crest = profile[2][0], abs(profile[0][1]), abs(profile[2][1])
        assert (base - crest) / depth == pytest.approx(np.tan(np.radians(30)), abs=1e-3)  # 60° form
        # the pitch diameter is where the tooth is half a pitch wide
        pd = 2 * (abs(r) + sign * (base - pitch / 4) / np.tan(np.radians(30)))
        if sign > 0:
            assert GHT_EXT["pitch"][0] < inches(pd) < GHT_EXT["pitch"][1]
            assert GHT_EXT["major"][0] < inches(2 * (r + depth)) < GHT_EXT["major"][1]
            assert inches(support) <= GHT_EXT["minor_max"] + 1e-4
        else:
            assert GHT_INT["pitch"][0] < inches(pd) < GHT_INT["pitch"][1]
            assert GHT_INT["minor"][0] < inches(2 * (-r - depth)) < GHT_INT["minor"][1]
            assert inches(support) >= GHT_INT["major_min"] - 1e-4


def radii(mesh, z):
    """Distances from the Z axis of the outline of a slice at height z, within 18 mm of it."""
    v = mesh.section(plane_origin=[0, 0, z], plane_normal=[0, 0, 1]).vertices
    r = np.linalg.norm(v[:, :2], axis=1)
    return r[r < 18]


def crest_pitch(mesh, r_min):
    """The pitch along Z from a section through the axis: the spacing of the crests beyond r_min."""
    v = mesh.section(plane_origin=[0, 0, 0], plane_normal=[0, 1, 0]).vertices
    zs = np.sort(v[v[:, 0] > r_min][:, 2])
    starts = zs[np.r_[True, np.diff(zs) > 0.5]]
    return float(np.median(np.diff(starts)))


@needs_openscad
def test_a_rendered_ght_stud_and_hole_measure_to_the_standard(tmp_path):
    main.main(request(tmp_path, box(40, 40, 10), size="garden hose", kind="external", length=15))
    stud = output(tmp_path)
    assert stud.is_watertight
    r = radii(stud, 17.5)
    assert GHT_EXT["major"][0] - 0.002 < inches(2 * r.max()) < GHT_EXT["major"][1]
    assert inches(2 * r.min()) <= GHT_EXT["minor_max"] + 0.002
    assert 25.4 / crest_pitch(stud, r.max() - 0.2) == pytest.approx(GHT_TPI, rel=0.01)

    main.main(request(tmp_path, box(40, 40, 20), size="GHT", through=True))
    nut = output(tmp_path)
    assert nut.is_watertight
    r = radii(nut, 10)
    assert GHT_INT["minor"][0] - 0.002 < inches(2 * r.min()) < GHT_INT["minor"][1] + 0.002
    assert inches(2 * r.max()) >= GHT_INT["major_min"] - 0.002
