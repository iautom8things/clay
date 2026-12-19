import json
import os
import sys

import numpy as np
import pytest
import trimesh

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import clay_region as cr  # noqa: E402


def box(size=(20, 20, 20), at=(0, 0, 0)):
    m = trimesh.creation.box(extents=size)
    m.apply_translation(np.asarray(at, float) + np.asarray(size) / 2)
    return m


def faces_facing(m, d):
    return m.face_normals @ np.asarray(d, float) > 0.99


def test_no_region_selects_everything():
    m = box()
    assert cr.select(m.vertices, m.faces, {}).all()
    assert cr.select(m.vertices, m.faces, None).all()


def test_sides_and_exclude_top_bottom():
    m = trimesh.creation.cylinder(radius=10, height=20, sections=48)
    sides = cr.select(m.vertices, m.faces, {"include": [{"side": "sides"}]})
    default = cr.select(m.vertices, m.faces, {"exclude": [{"side": "top"}, {"side": "bottom"}]})
    caps = np.abs(m.face_normals[:, 2]) > 0.99
    assert (sides == ~caps).all()
    assert (default == ~caps).all()


@pytest.mark.parametrize("side,d", [("top", (0, 0, 1)), ("bottom", (0, 0, -1)), ("front", (0, -1, 0)),
                                    ("back", (0, 1, 0)), ("left", (-1, 0, 0)), ("right", (1, 0, 0))])
def test_each_side(side, d):
    m = box()
    assert (cr.select(m.vertices, m.faces, {"include": [{"side": side}]}) == faces_facing(m, d)).all()


def test_within_deg_on_a_sphere():
    m = trimesh.creation.icosphere(subdivisions=3)
    tight = cr.select(m.vertices, m.faces, {"include": [{"normal": [0, 0, 1], "within_deg": 10}]})
    wide = cr.select(m.vertices, m.faces, {"include": [{"normal": [0, 0, 2], "within_deg": 45}]})
    assert 0 < tight.sum() < wide.sum()
    assert (m.face_normals[wide][:, 2] >= np.cos(np.radians(45)) - 1e-6).all()


def test_box_and_z_band_use_centroids():
    m = trimesh.creation.box(extents=(10, 10, 40))
    band = cr.select(m.vertices, m.faces, {"include": [{"z": [-5, 5]}]})
    c = m.triangles_center[:, 2]
    assert (band == ((c >= -5) & (c <= 5))).all()
    in_box = cr.select(m.vertices, m.faces, {"include": [{"box": [[0, -10, -30], [10, 10, 30]]}]})
    assert (in_box == (m.triangles_center[:, 0] >= 0)).all()


def test_include_any_exclude_wins():
    m = box()
    r = {"include": [{"side": "left"}, {"side": "right"}], "exclude": [{"side": "right"}]}
    assert (cr.select(m.vertices, m.faces, r) == faces_facing(m, (-1, 0, 0))).all()


def test_inside_a_resolved_object(tmp_path):
    m = trimesh.creation.cylinder(radius=10, height=40, sections=32)
    m = m.subdivide().subdivide()
    zone = box((40, 40, 10), at=(-20, -20, 0))
    stl = tmp_path / "grip_zone.stl"
    zone.export(stl)
    mask = cr.select(m.vertices, m.faces, {"include": [{"inside": {"id": "grip_zone", "stl": str(stl)}}]})
    c = m.triangles_center[:, 2]
    assert mask.any()
    assert (mask == ((c > 0) & (c < 10))).all()


def test_near_a_resolved_object(tmp_path):
    m = box((20, 20, 20)).subdivide().subdivide()
    probe = box((2, 2, 2), at=(-6, 9, 9))  # sits 6 mm left of the box, mid height
    stl = tmp_path / "probe.stl"
    probe.export(stl)
    r = {"include": [{"near": {"id": "probe", "stl": str(stl)}, "mm": 8}]}
    mask = cr.select(m.vertices, m.faces, r)
    closest = trimesh.proximity.closest_point(probe, m.triangles_center)[1]
    assert mask.any()
    assert (mask == (closest <= 8)).all()


def test_selection_file(tmp_path):
    m = box()
    f = tmp_path / "sel.json"
    f.write_text(json.dumps({"id": "sel_1", "object": "lid", "triangles": [0, 3, 5, 999]}))
    mask = cr.select(m.vertices, m.faces, {"include": [{"selection": {"id": "sel_1", "file": str(f)}}]})
    assert sorted(np.flatnonzero(mask)) == [0, 3, 5]


def painted(tmp_path, strokes, triangles):
    f = tmp_path / "sel.json"
    f.write_text(json.dumps({"id": "sel_1", "object": "lid", "triangles": triangles, "strokes": strokes}))
    return {"selection": {"id": "sel_1", "file": str(f)}}


def test_painted_strokes_cover_part_of_a_face_once_it_is_subdivided(tmp_path):
    m = box()  # 0..20 mm, two triangles a side
    front = np.flatnonzero(faces_facing(m, (0, -1, 0)))
    dab = [10, 0, 10, 3, 0, -1, 0]  # a 3 mm dab in the middle of the front
    rule = painted(tmp_path, [{"add": True, "dabs": [dab]}], front.tolist())
    region = {"include": [rule]}
    assert cr.has_strokes(region)
    assert sorted(np.flatnonzero(cr.select(m.vertices, m.faces, region, superset=True))) == sorted(front)
    sv, sf = trimesh.remesh.subdivide_to_size(m.vertices, m.faces, max_edge=0.5)
    sub = trimesh.Trimesh(sv, sf, process=False)
    # on a box, a piece's original face is one facing its way (both of a side select alike here)
    parent = np.argmax(sub.face_normals @ m.face_normals.T, axis=1)
    mask = cr.fine(m.vertices, m.faces, region, sv, sf, parent)
    c = sub.triangles_center[mask]
    assert len(c) and np.all(np.linalg.norm(c - [10, 0, 10], axis=1) <= 3)
    assert np.all(np.abs(c[:, 1]) < 1e-9)  # the front only, never the back through the wall
    # a later erase takes part of it back, in order
    rule = painted(tmp_path, [{"add": True, "all": True}, {"add": False, "dabs": [dab]}], list(range(12)))
    mask = cr.fine(m.vertices, m.faces, {"include": [rule]}, sv, sf, parent)
    assert not mask[np.linalg.norm(sub.triangles_center - [10, 0, 10], axis=1) < 2].any()
    assert mask.sum() > 0.9 * len(sf)


def test_painted_exclude_keeps_partly_painted_faces_in_the_superset(tmp_path):
    m = box()
    rule = painted(tmp_path, [{"add": True, "faces": [0]}, {"add": True, "dabs": [[10, 0, 10, 3, 0, -1, 0]]}], [0, 1])
    assert cr.select(m.vertices, m.faces, {"exclude": [rule]}, superset=True).all()
    assert not cr.select(m.vertices, m.faces, {"exclude": [rule]})[[0, 1]].any()


def test_components_largest_first():
    small = box((5, 5, 5), at=(30, 0, 0))
    big = box((20, 20, 20))
    m = trimesh.util.concatenate([small, big])
    largest = cr.select(m.vertices, m.faces, {"include": [{"component": "largest"}]})
    second = cr.select(m.vertices, m.faces, {"include": [{"component": 1}]})
    assert (largest == (m.triangles_center[:, 0] < 25)).all()
    assert (second == ~largest).all()


def test_components_weld_split_vertices():
    # an STL soup: every face has its own vertices, yet it is one body
    m = box()
    soup_v = m.vertices[m.faces].reshape(-1, 3)
    soup_f = np.arange(len(soup_v)).reshape(-1, 3)
    assert cr.select(soup_v, soup_f, {"include": [{"component": "largest"}]}).all()


@pytest.mark.parametrize("region,msg", [
    ({"include": [{"side": "up"}]}, "side must be"),
    ({"include": [{"inside": "grip_zone"}]}, "hasn't resolved"),
    ({"include": [{"shape": "x"}]}, "unknown region rule"),
    ({"only": []}, "only include and exclude"),
    ({"include": [{"component": -1}]}, "component must be"),
])
def test_bad_rules_say_what_is_wrong(region, msg):
    m = box()
    with pytest.raises(cr.RegionError, match=msg):
        cr.select(m.vertices, m.faces, region)
