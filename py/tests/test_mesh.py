import numpy as np
import pytest
import trimesh

from clay_py.compare import compare
from clay_py.normalize import choose_scale, normalize


def test_choose_scale():
    assert choose_scale([0.08, 0.1, 0.12]) == 1000.0  # meters
    assert choose_scale([80, 100, 120]) == 1.0  # already mm
    assert choose_scale([80, 100, 120], scale=2.5) == 2.5
    assert choose_scale([0.08, 0.1, 0.12], known_length=240, axis="longest") == pytest.approx(2000)
    assert choose_scale([0.08, 0.1, 0.12], known_length=40, axis="x") == pytest.approx(500)


def test_normalize_y_up_meters(tmp_path):
    # 20 x 30 x 40 mm box stored in meters, Y-up, off-center, plus a speck of debris
    box = trimesh.creation.box([0.02, 0.04, 0.03])
    box.apply_translation([1, 2, 3])
    speck = trimesh.creation.icosphere(radius=0.0005)
    speck.apply_translation([1.05, 2, 3])
    src = tmp_path / "in.obj"
    trimesh.util.concatenate([box, speck]).export(src)

    out = normalize(str(src), tmp_path / "r.stl", tmp_path / "r.glb")

    assert out["scale_applied"] == 1000.0
    assert out["pieces_removed"] == 1
    # Y-up height (40) becomes Z; source Z depth (30) becomes Y
    assert out["bbox_mm"] == pytest.approx([20, 30, 40])
    mesh = trimesh.load(tmp_path / "r.stl")
    assert mesh.bounds[0][2] == pytest.approx(0, abs=1e-6)
    assert mesh.bounds.mean(axis=0)[:2] == pytest.approx([0, 0], abs=1e-6)


def test_compare_detects_taller_model(tmp_path):
    ref = trimesh.creation.box([40, 40, 40])
    ref.apply_translation([0, 0, 20])
    taller = trimesh.creation.box([40, 40, 45])
    taller.apply_translation([0, 0, 22.5])
    ref.export(tmp_path / "ref.stl")
    taller.export(tmp_path / "model.stl")

    same = compare(tmp_path / "ref.stl", tmp_path / "ref.stl")
    assert same["max_dev_mm"] == 0
    assert "matches" in same["verdict"]

    out = compare(tmp_path / "model.stl", tmp_path / "ref.stl")
    assert out["bbox_delta_mm"] == pytest.approx([0, 0, 5])
    assert out["max_dev_mm"] == pytest.approx(5, abs=0.05)
    assert out["volume_ratio"] == pytest.approx(45 / 40, abs=1e-3)
    assert "5.0mm too tall" in out["verdict"]
    assert np.isclose(out["model_to_ref"]["max"], 5, atol=0.05)


def test_normalize_3mf(tmp_path):
    import zipfile

    box = trimesh.creation.box([20, 30, 40])
    verts_xml = "".join(
        f'<vertex x="{v[0]}" y="{v[1]}" z="{v[2]}"/>' for v in box.vertices
    )
    tris_xml = "".join(
        f'<triangle v1="{f[0]}" v2="{f[1]}" v3="{f[2]}"/>' for f in box.faces
    )
    model_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">'
        "<resources><object id=\"1\" type=\"model\"><mesh>"
        f"<vertices>{verts_xml}</vertices>"
        f"<triangles>{tris_xml}</triangles>"
        "</mesh></object></resources>"
        '<build><item objectid="1" transform="1 0 0 0 1 0 0 0 1 50 60 70"/></build>'
        "</model>"
    )
    src = tmp_path / "box.3mf"
    with zipfile.ZipFile(src, "w") as zf:
        zf.writestr("3D/3dmodel.model", model_xml)

    out = normalize(str(src), tmp_path / "box.stl", tmp_path / "box.glb")
    assert out["bbox_mm"] == pytest.approx([20, 30, 40])
    assert out["triangles"] == len(box.faces)
    mesh = trimesh.load(tmp_path / "box.stl")
    assert mesh.bounds[0][2] == pytest.approx(0, abs=1e-6)
