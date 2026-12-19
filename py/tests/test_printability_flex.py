"""Thin walls inside a measured compliant feature are thin by design (docs/COMPLIANCE.md 10.5)."""

import pytest
import trimesh

from clay_py.printability import analyze_part


def _part_with_a_web():
    """Two 10 mm blocks joined by a 0.4 mm living hinge web, 20 mm wide."""
    left = trimesh.creation.box([10, 20, 10])
    left.apply_translation([-5.5, 0, 5])
    right = left.copy()
    right.apply_translation([11, 0, 0])
    web = trimesh.creation.box([1.2, 20, 0.4])
    web.apply_translation([0, 0, 0.2])
    return trimesh.boolean.union([left, right, web], engine="manifold")


def test_a_hinge_web_is_a_thin_wall_until_the_check_measured_it():
    part = _part_with_a_web()
    thin = [i for i in analyze_part(part)["issues"] if i["kind"] == "thin_wall"]
    assert thin

    a = analyze_part(part, flex_boxes=[[[-0.6, -10, 0], [0.6, 10, 0.4]]])
    assert not [i for i in a["issues"] if i["kind"] == "thin_wall"]
    assert a["stats"]["thin_by_design"] >= 1


def test_a_thin_wall_away_from_the_feature_still_counts():
    part = _part_with_a_web()
    a = analyze_part(part, flex_boxes=[[[20, 20, 20], [21, 21, 21]]])
    assert [i for i in a["issues"] if i["kind"] == "thin_wall"]


def _two_leaves(gap):
    """Two 10 mm blocks side by side, `gap` apart, as one print: a print-in-place pair."""
    left = trimesh.creation.box([10, 20, 10])
    left.apply_translation([-5 - gap / 2, 0, 5])
    right = left.copy()
    right.apply_translation([10 + gap, 0, 0])
    return trimesh.util.concatenate([left, right])


def test_two_pieces_closer_than_a_slicer_keeps_open_print_fused():
    [fused] = [i for i in analyze_part(_two_leaves(0.05))["issues"] if i["kind"] == "fused"]
    assert "0.05 mm apart" in fused["detail"]
    assert fused["where"][0] == 0


def test_two_pieces_with_room_between_them_print_apart():
    a = analyze_part(_two_leaves(0.3))
    assert not [i for i in a["issues"] if i["kind"] == "fused"]
    assert a["stats"]["fused_pairs"] == 0


def test_rotated_mask_keeps_original_facets_normals_and_print_transform(tmp_path, monkeypatch):
    import hashlib
    import numpy as np
    from clay_py import printability as pr

    # Unequal axes and shuffled facets expose axis swaps and face reordering.
    body = trimesh.creation.box([9, 17, 23])
    sliver = trimesh.Trimesh(vertices=[[40, 0, 0], [42, 0, 0], [40, 2, 0]], faces=[[0, 1, 2]], process=False)
    mesh = trimesh.util.concatenate([sliver, body])
    mesh.faces = mesh.faces[np.random.default_rng(7).permutation(len(mesh.faces))]
    path = tmp_path / "asymmetric.stl"
    mesh.export(path)
    monkeypatch.setattr(pr, "picture", lambda mesh, part, a, out, *rest: out.write_bytes(b"png"))
    rotate = [31, -17, 23]
    report = pr.printability(path, tmp_path / "out", rotate=rotate, on_bed=True)
    import json
    from pathlib import Path

    ref = report["facet_mask"]
    mask_bytes = Path(ref["path"]).read_bytes()
    assert hashlib.sha256(mask_bytes).hexdigest() == ref["h"]
    mask = json.loads(mask_bytes)
    raw = trimesh.load(path, process=False)
    transform = np.array(mask["print_transform"]).reshape(4, 4)
    turned = raw.copy().apply_transform(transform)
    expected = np.flatnonzero(pr.overhang_faces(turned, 0, 45))
    # The planar sliver is deliberately omitted by the analysis.
    expected = [int(i) for i in expected if raw.triangles[i, :, 0].max() < 30]
    assert mask["facets"] == expected
    assert expected
    assert report["stats"]["slivers"] == 1
    assert mask["mesh_h"] == hashlib.sha256(path.read_bytes()).hexdigest()
    assert mask["facet_count"] == len(raw.faces)
    assert mask["rotate"] == rotate
    np.testing.assert_allclose(mask["normals"], turned.face_normals[expected], atol=1e-7)
    np.testing.assert_allclose(mask["angles_deg"], np.degrees(np.arcsin(-turned.face_normals[expected, 2])), atol=1e-7)
    np.testing.assert_allclose(transform[:3, :3], trimesh.transformations.euler_matrix(*np.radians(rotate))[:3, :3])
    assert pr.analyze_part(turned)["stats"]["bed_z"] == 0


def test_invalid_mask_rotation_refuses(tmp_path):
    import pytest
    from clay_py.events import UserError
    from clay_py.printability import printability

    for rotate in [[0, float("nan"), 0], [0, float("inf"), 0], [0, 0]]:
        with pytest.raises(UserError, match="three finite degrees"):
            printability(tmp_path / "unused.stl", tmp_path / "out", rotate=rotate)


def test_a_picture_cut_off_mid_write_leaves_the_last_one_whole(tmp_path, monkeypatch):
    from clay_py import printability as pr

    path = tmp_path / "box.stl"
    trimesh.creation.box([10, 10, 10]).export(path)
    out = tmp_path / "out"
    out.mkdir()
    (out / "printability.png").write_bytes(b"last good picture")

    def cut_off(mesh, part, a, tmp, *rest):
        tmp.write_bytes(b"half a pic")
        raise TimeoutError("deadline")

    monkeypatch.setattr(pr, "picture", cut_off)

    with pytest.raises(TimeoutError):
        pr.printability(path, out)

    assert (out / "printability.png").read_bytes() == b"last good picture"
    assert sorted(f.name for f in out.iterdir()) == ["printability.png"]
