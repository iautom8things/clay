import hashlib
import json
import plistlib
import shutil
import zipfile
from xml.etree import ElementTree as ET

import numpy as np
import pytest
import trimesh

from clay_py import export3mf_bambu
from clay_py.events import UserError
from clay_py.export3mf import export3mf
from clay_py.export3mf_bambu import Bambu, CORE_NS


def test_standalone_cli_uses_explicit_profiles_and_version_without_a_mac_bundle(tmp_path, monkeypatch):
    monkeypatch.setattr(export3mf_bambu, "MAC_CONTENTS", tmp_path / "no-mac-bundle")
    cli = tmp_path / "bin/bambu-studio"
    cli.parent.mkdir()
    cli.touch()
    profiles = tmp_path / "share/profiles/BBL"
    machine = profiles / "machine"
    machine.mkdir(parents=True)
    (machine / "base.json").write_text(json.dumps({"layer_height": "0.2", "wall_loops": "2"}))
    (machine / "extra.json").write_text(json.dumps({"wall_loops": "4"}))
    (machine / "printer.json").write_text(json.dumps({"inherits": "base", "include": ["extra"], "printable_height": "180"}))

    bambu = Bambu(cli, profiles_root=profiles, version="02.08.02.61")
    assert bambu.version == "02.08.02.61"
    assert bambu.preset_path("machine", "printer") == machine / "printer.json"
    assert bambu.resolve("machine", "printer") == {"layer_height": "0.2", "wall_loops": "4", "printable_height": "180"}
    with pytest.raises(UserError, match="bambu_profiles_root to the BBL directory"):
        Bambu(cli, profiles_root=tmp_path / "missing", version="02.08.02.61")
    with pytest.raises(UserError, match="CLI isn't at"):
        Bambu(tmp_path / "missing-cli", profiles_root=profiles, version="02.08.02.61")


def test_mac_defaults_read_the_installed_bundle_independently_of_the_cli_location(tmp_path, monkeypatch):
    contents = tmp_path / "BambuStudio.app/Contents"
    (contents / "Resources/profiles/BBL").mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "02.08.02.61"}))
    monkeypatch.setattr(export3mf_bambu, "MAC_CONTENTS", contents)
    cli = tmp_path / "bambu-studio"
    cli.touch()

    bambu = Bambu(cli)
    assert bambu.profiles == contents / "Resources/profiles/BBL"
    assert bambu.version == "02.08.02.61"


def test_a_cli_waiting_on_a_dialog_is_stopped_and_leaves_no_result_json_behind(tmp_path, monkeypatch):
    cli = tmp_path / "bambu-studio"
    cli.write_text("#!/bin/sh\necho '{}' > result.json\nexec sleep 30\n")
    cli.chmod(0o755)
    profiles = tmp_path / "profiles"
    for kind in ("machine", "process", "filament"):
        (profiles / kind).mkdir(parents=True)
        (profiles / kind / "preset.json").write_text("{}")
    caller = tmp_path / "caller"
    caller.mkdir()
    monkeypatch.chdir(caller)

    bambu = Bambu(cli, profiles_root=profiles, version="02.08.02.61")
    with pytest.raises(UserError, match="was stopped"):
        bambu.project_settings("preset", "preset", ["preset"], ["#FFFFFF"], None, tmp_path / "probe.stl", timeout=1)
    assert list(caller.iterdir()) == []


@pytest.mark.skipif(not shutil.which("openscad"), reason="OpenSCAD isn't installed")
@pytest.mark.parametrize("cli", ["absent", None, ""])
def test_no_cli_exports_a_valid_plain_3mf_and_oriented_stls(tmp_path, cli):
    for name, size in (("box", [40, 30, 10]), ("cap", [20, 20, 4])):
        mesh = trimesh.creation.box(size)
        mesh.apply_translation([10, 20, 30])
        mesh.export(tmp_path / f"{name}.stl")
    spec = {
        "root": str(tmp_path), "title": 'Box & "cap"', "file": str(tmp_path / "export/box.3mf"),
        "bambu_profiles_root": "/not-installed", "bambu_version": "unused", "slice": True,
        "process_settings": {"wall_loops": "4"},
        "parts": [
            {"id": "box", "name": "Box & base", "stl": str(tmp_path / "box.stl"), "rotate": [90, 0, 0], "plate": "Base",
             "captive": [{"point": [10, 20, 30], "axis": [0, 0, 1], "depth": 2}]},
            {"id": "cap", "name": 'Cap "top"', "stl": str(tmp_path / "cap.stl"), "rotate": [0, 0, 0], "material": "tpu", "plate": "Cap"},
        ],
        "hooks": [{"plugin": "print_extras", "command": ["/must-not-run"], "objects": {"cap": {"settings": {"wall_loops": "6"}}}}],
    }
    if cli != "absent":
        spec["bambu_cli"] = cli
    path = tmp_path / "spec.json"
    path.write_text(json.dumps(spec))
    result = export3mf(path, tmp_path / "export")

    assert result["file"] == "export/box.3mf"
    assert result["sliced"] is False
    assert result["bambu_version"] is None and result["process"] is None
    assert result["total_time_s"] is None and result["total_grams"] is None
    assert result["process_settings"] == {} and result["attachments"] == []
    assert {issue["code"] for issue in result["issues"]} >= {"plain_3mf", "extras_skipped"}
    assert all(p["pauses"] == [] and p["time_s"] is None for p in result["plates"])
    assert all(p["filament_changes"] is None and p["support"] is False for p in result["plates"])
    assert all(f["preset"] is None for f in result["filaments"])
    assert result["extras"] == []
    assert (tmp_path / result["contact_sheet"]).is_file()
    assert all((tmp_path / plate["image"]).is_file() for plate in result["plates"])
    stls = {name: trimesh.load_mesh(tmp_path / f"export/stl/{name}.stl") for name in ("box", "cap")}
    np.testing.assert_allclose(stls["box"].extents, [40, 10, 30])
    for mesh in stls.values():
        assert mesh.is_watertight
        assert mesh.bounds[0, 2] == pytest.approx(0)

    file = tmp_path / result["file"]
    with zipfile.ZipFile(file) as package:
        assert package.testzip() is None
        assert set(package.namelist()) == {"[Content_Types].xml", "_rels/.rels", "3D/3dmodel.model"}
        content = ET.fromstring(package.read("[Content_Types].xml"))
        assert any(e.get("Extension") == "model" and e.get("ContentType") == "application/vnd.ms-package.3dmanufacturing-3dmodel+xml" for e in content)
        relationships = ET.fromstring(package.read("_rels/.rels"))
        assert len(relationships) == 1 and relationships[0].get("Target") == "/3D/3dmodel.model"
        xml = package.read("3D/3dmodel.model")
        assert b"BambuStudio" not in xml
        model = ET.fromstring(xml)
        assert model.get("unit") == "millimeter"
        ns = {"c": CORE_NS}
        objects = model.findall("c:resources/c:object", ns)
        items = model.findall("c:build/c:item", ns)
        assert {o.get("name") for o in objects} == {"Box & base", 'Cap "top"'}
        assert {o.get("id") for o in objects} == {i.get("objectid") for i in items}
        assert len(objects) == len(items) == 2

    geometry = {}
    for obj in objects:
        vertices = [[float(v.get(axis)) for axis in ("x", "y", "z")] for v in obj.findall("c:mesh/c:vertices/c:vertex", ns)]
        faces = [[int(f.get(index)) for index in ("v1", "v2", "v3")] for f in obj.findall("c:mesh/c:triangles/c:triangle", ns)]
        assert vertices and faces
        assert all(0 <= index < len(vertices) for face in faces for index in face)
        geometry[obj.get("id")] = trimesh.Trimesh(vertices=vertices, faces=faces)
    assert sum(mesh.volume for mesh in geometry.values()) == pytest.approx(13600)
    assert all(mesh.is_watertight for mesh in geometry.values())
    placed = []
    for item in items:
        mesh = geometry[item.get("objectid")].copy()
        values = np.array([float(v) for v in item.get("transform").split()])
        assert len(values) == 12
        transform = np.eye(4)
        transform[:3, :] = values.reshape(4, 3).T
        mesh.apply_transform(transform)
        assert mesh.bounds[0, 2] == pytest.approx(0)
        placed.append(mesh)
    assert placed[0].bounds[1, 0] < placed[1].bounds[0, 0] or placed[1].bounds[1, 0] < placed[0].bounds[0, 0]


def _plain_spec(tmp_path, parts, **extra):
    spec = {"root": str(tmp_path), "title": "Neck", "bambu_profiles_root": "/not-installed", "bambu_version": "unused", "parts": parts, **extra}
    path = tmp_path / "spec.json"
    path.write_text(json.dumps(spec))
    return path


def test_spare_copies_are_distinct_build_items_with_identical_meshes_and_package_paths(tmp_path):
    for name, size in (("left", [30, 20, 10]), ("right", [30, 20, 12]), ("key", [12, 6, 4])):
        trimesh.creation.box(size).export(tmp_path / f"{name}.stl")
    key = {"stl": str(tmp_path / "key.stl"), "rotate": [90, 0, 0], "material": "petg", "source_object_id": "key"}
    tmp, pub = tmp_path / "export/.tmp-x", tmp_path / "export/x"
    parts = [
        {"id": "left", "stl": str(tmp_path / "left.stl"), "rotate": [0, 0, 0]},
        {"id": "right", "stl": str(tmp_path / "right.stl"), "rotate": [0, 0, 0]},
        {**key, "id": "key", "name": "Key", "copy": 0, "copy_role": "use"},
        {**key, "id": "key-spare-1", "name": "Key, spare 1", "copy": 1, "copy_role": "spare"},
    ]
    result = export3mf(_plain_spec(tmp_path, parts, file=str(tmp / "neck.3mf"), publish_dir=str(pub)), tmp)

    # Written in the temporary folder, named where the package will be.
    assert result["file"] == "export/x/neck.3mf" and (tmp / "neck.3mf").is_file()
    assert result["contact_sheet"] == "export/x/plates/plates.png"
    assert all(p["image"].startswith("export/x/plates/") for p in result["plates"])
    objects = {o["id"]: o for p in result["plates"] for o in p["objects"]}
    assert set(objects) == {"left", "right", "key", "key-spare-1"}
    assert all(o["stl"] == f"export/x/stl/{i}.stl" and (tmp / "stl" / f"{i}.stl").is_file() for i, o in objects.items())
    assert [objects[i]["copy_role"] for i in ("left", "right", "key", "key-spare-1")] == ["use", "use", "use", "spare"]
    assert objects["key-spare-1"]["source_object_id"] == "key" and objects["key-spare-1"]["copy"] == 1
    assert objects["left"]["source_object_id"] == "left" and objects["left"]["copy"] == 0
    key_sha = hashlib.sha256((tmp_path / "key.stl").read_bytes()).hexdigest()
    assert objects["key"]["source_sha256"] == objects["key-spare-1"]["source_sha256"] == key_sha
    assert objects["key"]["rotate"] == objects["key-spare-1"]["rotate"] == [90, 0, 0]

    with zipfile.ZipFile(tmp / "neck.3mf") as package:
        model = ET.fromstring(package.read("3D/3dmodel.model"))
    ns = {"c": CORE_NS}
    meshes = {}
    for obj in model.findall("c:resources/c:object", ns):
        vertices = [tuple(v.get(a) for a in "xyz") for v in obj.findall("c:mesh/c:vertices/c:vertex", ns)]
        triangles = [tuple(t.get(i) for i in ("v1", "v2", "v3")) for t in obj.findall("c:mesh/c:triangles/c:triangle", ns)]
        meshes[int(obj.get("id"))] = (vertices, triangles)
    items = model.findall("c:build/c:item", ns)
    assert len(meshes) == len(items) == 4
    assert sorted(int(i.get("objectid")) for i in items) == sorted(o["object_id"] for o in objects.values())
    assert objects["key"]["object_id"] != objects["key-spare-1"]["object_id"]
    assert meshes[objects["key"]["object_id"]] == meshes[objects["key-spare-1"]["object_id"]]


def test_a_spec_listing_one_id_twice_is_refused_before_anything_is_written(tmp_path):
    trimesh.creation.box([10, 10, 10]).export(tmp_path / "a.stl")
    part = {"id": "a", "stl": str(tmp_path / "a.stl"), "rotate": [0, 0, 0]}
    out = tmp_path / "out"
    with pytest.raises(UserError, match="lists a more than once"):
        export3mf(_plain_spec(tmp_path, [part, part], file=str(out / "a.3mf")), out)
    assert not list(out.glob("**/*.stl")) and not (out / "a.3mf").exists()


def test_an_stl_that_changes_while_it_loads_refuses_the_export(tmp_path, monkeypatch):
    from clay_py import export3mf as module

    trimesh.creation.box([10, 10, 10]).export(tmp_path / "a.stl")
    load = module.pr.load

    def rendered_meanwhile(path):
        mesh = load(path)
        trimesh.creation.box([12, 10, 10]).export(path)
        return mesh

    monkeypatch.setattr(module.pr, "load", rendered_meanwhile)
    out = tmp_path / "out"
    part = {"id": "a", "stl": str(tmp_path / "a.stl"), "rotate": [0, 0, 0]}
    with pytest.raises(UserError, match="a: its STL changed while the export read it"):
        export3mf(_plain_spec(tmp_path, [part], file=str(out / "a.3mf")), out)
