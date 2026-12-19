import importlib.util
import json
import re
import sys
import zipfile
from pathlib import Path

import numpy as np
import pytest
import trimesh

from clay_py import export3mf_volumes as volumes
from clay_py.export3mf import export3mf
from clay_py.export3mf_bambu import item_xml, mesh_xml, model_xml, settings_xml
from test_export3mf import BAMBU_CONFIG, needs_bambu

PLUGINS = Path(__file__).resolve().parents[2] / "plugins"


def box(size, at):
    return trimesh.creation.box(size).apply_translation(at)


def two_boxes():
    # Faces 0-11 are the left box, 12-23 the right one.
    return trimesh.util.concatenate([box([10, 10, 5], [0, 0, 2.5]), box([10, 10, 5], [30, 0, 2.5])])


def package(tmp_path, parts, turn_z=0):
    """The model and settings export3mf writes on the Bambu path, object k for the kth part."""
    (tmp_path / "3D").mkdir()
    (tmp_path / "Metadata").mkdir()
    objects = [mesh_xml(k, mesh, name) for k, (name, mesh) in enumerate(parts.items(), 1)]
    items = [item_xml(k, turn_z, 128, 128) for k in range(1, len(parts) + 1)]
    (tmp_path / volumes.MODEL).write_text(model_xml(objects, items, []))
    (tmp_path / volumes.SETTINGS).write_text(settings_xml([{"oid": k, "name": n, "extruder": 1} for k, n in enumerate(parts, 1)], []))
    return tmp_path


def read(pkg):
    return (pkg / volumes.MODEL).read_text(), (pkg / volumes.SETTINGS).read_text()


def block(text, oid):
    return re.search(rf'<object id="{oid}"[^>]*>.*?</object>', text, re.S).group(0)


def components(model, oid):
    return [int(i) for i in re.findall(r'<component objectid="(\d+)"', block(model, oid))]


def mesh(model, oid):
    b = block(model, oid)
    v = np.array(re.findall(r'<vertex x="([^"]+)" y="([^"]+)" z="([^"]+)"', b), float)
    f = np.array(re.findall(r'<triangle v1="(\d+)" v2="(\d+)" v3="(\d+)"', b), int)
    return trimesh.Trimesh(v, f, process=False)


def parts_of(settings, oid):
    return [(int(i), s, n) for i, s, n in re.findall(r'<part id="(\d+)" subtype="(\w+)"><metadata key="name" value="([^"]*)"', block(settings, oid))]


@pytest.fixture
def print_extras(monkeypatch):
    for d in ("sdk", "print_extras"):
        monkeypatch.syspath_prepend(str(PLUGINS / d))
    spec = importlib.util.spec_from_file_location("print_extras_hook", PLUGINS / "print_extras/hook.py")
    hook = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(hook)
    return hook


def test_a_part_of_two_pieces_becomes_an_object_of_two_named_parts(tmp_path):
    lid, skeletons = box([20, 20, 2], [0, 0, 1]), two_boxes()
    pkg = package(tmp_path, {"Lid": lid, "Skeletons": skeletons})
    assert volumes.write(pkg, [{"id": "lid", "oid": 1, "name": "Lid"}, {"id": "sk", "oid": 2, "name": "Skeletons"}]) == {"lid": 1, "sk": 2}
    model, settings = read(pkg)
    # One piece stays as it was.
    assert mesh_xml(1, lid, "Lid") in model and parts_of(settings, 1) == []
    # Two pieces: components named after the part, the left box first, each object before the one
    # naming it. The mesh moved to object 3 on the way and is gone.
    assert components(model, 2) == [4, 5] and block(model, 2).startswith('<object id="2" name="Skeletons"')
    assert parts_of(settings, 2) == [(4, "normal_part", "Skeletons 1"), (5, "normal_part", "Skeletons 2")]
    left, right = mesh(model, 4), mesh(model, 5)
    assert (len(left.vertices), len(left.faces)) == (8, 12) and left.is_watertight
    assert left.bounds[:, 0].tolist() == [-5, 5] and right.bounds[:, 0].tolist() == [25, 35]
    assert '<object id="3"' not in model and model.index('<object id="5"') < model.index('<object id="2"')


def test_pieces_are_numbered_as_the_part_sits_on_its_plate(tmp_path):
    # Turned 90° on the plate, the right box is the back row: piece 1.
    pkg = package(tmp_path, {"Skeletons": two_boxes()}, turn_z=90)
    volumes.write(pkg, [{"id": "sk", "oid": 1, "name": "Skeletons"}])
    model, settings = read(pkg)
    first = parts_of(settings, 1)[0]
    assert first[2] == "Skeletons 1" and mesh(model, first[0]).bounds[:, 0].tolist() == [25, 35]


def test_each_triangle_keeps_its_attributes(tmp_path):
    pkg = package(tmp_path, {"Skeletons": two_boxes()})
    model = (pkg / volumes.MODEL).read_text()
    tri = iter(range(24))
    (pkg / volumes.MODEL).write_text(re.sub(r"(<triangle [^>]*?)/>", lambda m: m.group(1) + (' paint_color="8"/>' if next(tri) == 12 else "/>"), model))
    volumes.write(pkg, [{"id": "sk", "oid": 1, "name": "Skeletons"}])
    model, _ = read(pkg)
    left, right = components(model, 1)
    assert "paint_color" not in block(model, left)
    assert re.findall(r"<triangle [^>]*/>", block(model, right))[0].endswith(' paint_color="8"/>')
    assert block(model, right).count("paint_color") == 1


def test_pieces_replace_the_body_print_extras_wrapped_before_its_colour_modifiers(tmp_path, print_extras):
    pkg = package(tmp_path, {"Skeletons": two_boxes()})
    model, settings = read(pkg)
    # What print_extras leaves when it paints a colour volume on the part.
    inlay = box([4, 4, 1], [0, 0, 5.5])
    wrapped, ids = print_extras.with_volumes(block(model, 1), 1, 2, [(inlay.vertices, inlay.faces)])
    (pkg / volumes.MODEL).write_text(model.replace(block(model, 1), wrapped))
    (pkg / volumes.SETTINGS).write_text(print_extras.add_parts(settings, 1, print_extras.part_settings("Skeletons", ids, [(2, "Black")])))
    assert ids == [2, 3]

    assert volumes.write(pkg, [{"id": "sk", "oid": 1, "name": "Skeletons"}]) == {"sk": 2}
    model, settings = read(pkg)
    assert components(model, 1) == [4, 5, 3] and '<object id="2"' not in model
    assert parts_of(settings, 1) == [(4, "normal_part", "Skeletons 1"), (5, "normal_part", "Skeletons 2"), (3, "modifier_part", "Black")]
    assert '<metadata key="extruder" value="2"/>' in block(settings, 1)


def test_other_volumes_follow_the_pieces_in_bambu_studios_order(tmp_path):
    lid = box([20, 20, 2], [0, 0, 1])
    pkg = package(tmp_path, {"Lid": lid})

    def volume(subtype, name, size, **metadata):
        b = box(size, [0, 0, 1])
        return {"subtype": subtype, "name": name, "vertices": b.vertices, "faces": b.faces, "metadata": metadata, "volume_mm3": b.volume}

    vols = [volume("support_enforcer", "Under the lip", [2, 2, 2]), volume("modifier_part", "Rim", [4, 4, 2]), volume("modifier_part", "Core", [8, 8, 2], wall_loops=6)]
    assert [v["name"] for v in volumes.order(vols)] == ["Core", "Rim", "Under the lip"]
    volumes.write(pkg, [{"id": "lid", "oid": 1, "name": "Lid", "volumes": vols}])
    model, settings = read(pkg)
    # One piece with volumes: its mesh moves to an object of its own, first.
    assert components(model, 1) == [2, 3, 4, 5] and len(mesh(model, 2).faces) == 12
    assert parts_of(settings, 1) == [(2, "normal_part", "Lid"), (3, "modifier_part", "Core"), (4, "modifier_part", "Rim"), (5, "support_enforcer", "Under the lip")]
    assert '<metadata key="wall_loops" value="6"/>' in block(settings, 1)
    assert 'key="extruder"' not in block(settings, 1).split("<part ", 1)[1]


def test_a_part_of_too_many_pieces_stays_one_part(tmp_path):
    grid = trimesh.util.concatenate([box([2, 2, 2], [x * 5, y * 5, 1]) for x in range(9) for y in range(8)])
    pkg = package(tmp_path, {"Grid": grid})
    before = read(pkg)
    assert volumes.write(pkg, [{"id": "g", "oid": 1, "name": "Grid"}]) == {"g": 72} and 72 > volumes.MAX_PIECES
    assert read(pkg) == before


PAINT = """
import json, re, sys
req = json.loads(sys.stdin.readline())
print(json.dumps({"event": "start", "pid": 1}))
path = req["package_dir"] + "/3D/3dmodel.model"
model, o = open(path).read(), req["objects"][0]
block = re.search(rf'<object id="{o["object_id"]}"[^>]*>.*?</object>', model, re.S).group(0)
tri = iter(range(10**6))
painted = re.sub(r"(<triangle [^>]*?)/>", lambda m: m.group(1) + (' paint_color="8"/>' if next(tri) >= 12 else "/>"), block)
open(path, "w").write(model.replace(block, painted))
print(json.dumps({"event": "result", "summary": "painted", "warnings": []}))
"""


@needs_bambu
def test_pieces_slice_as_parts_of_one_object_and_keep_their_paint(tmp_path):
    # Two boxes in one STL; the hook paints the right one filament 2.
    two_boxes().export(tmp_path / "pair.stl")
    (tmp_path / "paint.py").write_text(PAINT)
    spec = {
        "root": str(tmp_path), "title": "Pair", **BAMBU_CONFIG, "file": str(tmp_path / "export/pair.3mf"),
        "parts": [{"id": "pair", "name": "Pair", "stl": str(tmp_path / "pair.stl"), "color": "#f97316", "rotate": [0, 0, 0]}],
        "hooks": [{"plugin": "probe", "version": "1.0.0", "dir": str(tmp_path), "command": [sys.executable, str(tmp_path / "paint.py")], "env": {},
                   "objects": {"pair": {"filaments": [{"color": "#000000", "material": "pla"}]}}}],
    }  # fmt: skip
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    out = export3mf(tmp_path / "spec.json", tmp_path / "export")
    assert out["sliced"], out["issues"]
    [plate] = out["plates"]
    assert plate["objects"][0]["pieces"] == 2
    # Filament 2 is only in the paint on the second piece: the G-code changes to it.
    assert plate["filaments"] == [1, 2] and plate["filament_changes"] > 0
    with zipfile.ZipFile(tmp_path / "export/pair.3mf") as z:
        model, settings = z.read(volumes.MODEL).decode(), z.read(volumes.SETTINGS).decode()
    named = {n: i for i, _, n in parts_of(settings, 1)}
    assert sorted(named) == ["Pair 1", "Pair 2"]
    assert "paint_color" not in block(model, named["Pair 1"]) and block(model, named["Pair 2"]).count('paint_color="8"') == 12


def test_object_metadata_replaces_print_extras_enable_support_without_touching_part_metadata(tmp_path):
    lid = box([20, 20, 2], [0, 0, 1])
    pkg = package(tmp_path, {"Lid": lid})
    settings_path = pkg / volumes.SETTINGS
    # Simulate print_extras having written enable_support=0 on object 1.
    settings_path.write_text(
        settings_path.read_text().replace(
            '<metadata key="extruder" value="1"/>',
            '<metadata key="extruder" value="1"/><metadata key="enable_support" value="0"/>',
            1,
        )
    )
    enforcer = box([6, 6, 4], [0, 0, 2])
    volumes.write(
        pkg,
        [
            {
                "id": "lid",
                "oid": 1,
                "name": "Lid",
                "volumes": [
                    {
                        "id": "lid_supports",
                        "subtype": "support_enforcer",
                        "name": "Supports here",
                        "vertices": enforcer.vertices,
                        "faces": enforcer.faces,
                        "metadata": {},
                        "volume_mm3": enforcer.volume,
                    }
                ],
                "object_metadata": {"enable_support": "1", "support_type": "tree(manual)"},
            }
        ],
    )
    _model, settings = read(pkg)
    obj = block(settings, 1)
    head = obj.split("<part ", 1)[0]
    assert '<metadata key="enable_support" value="1"/>' in head
    assert '<metadata key="enable_support" value="0"/>' not in head
    assert '<metadata key="support_type" value="tree(manual)"/>' in head
    assert parts_of(settings, 1) == [(2, "normal_part", "Lid"), (3, "support_enforcer", "Supports here")]


def test_order_breaks_same_volume_ties_by_id_deterministically():
    a = {"id": "zone_a", "subtype": "modifier_part", "name": "Stronger here", "volume_mm3": 100.0}
    b = {"id": "zone_b", "subtype": "modifier_part", "name": "Stronger here", "volume_mm3": 100.0}
    big = {"id": "zone_big", "subtype": "modifier_part", "name": "Stronger here", "volume_mm3": 500.0}
    sup = {"id": "zone_sup", "subtype": "support_enforcer", "name": "Supports here", "volume_mm3": 900.0}
    blk = {"id": "zone_blk", "subtype": "support_blocker", "name": "No supports here", "volume_mm3": 900.0}
    assert [v["id"] for v in volumes.order([sup, b, a, blk, big])] == ["zone_big", "zone_a", "zone_b", "zone_blk", "zone_sup"]
    assert [v["id"] for v in volumes.order([blk, a, big, b, sup])] == ["zone_big", "zone_a", "zone_b", "zone_blk", "zone_sup"]


def test_plain_3mf_skips_zones_with_warning_and_writes_no_components(tmp_path):
    cube = box([30, 30, 20], [0, 0, 10])
    zone = box([12, 12, 10], [0, 0, 5])
    cube.export(tmp_path / "stand.stl")
    zone.export(tmp_path / "stand_stronger.stl")
    spec = {
        "root": str(tmp_path),
        "title": "Stand",
        "file": str(tmp_path / "export/stand.3mf"),
        "parts": [
            {
                "id": "stand",
                "name": "Stand",
                "stl": str(tmp_path / "stand.stl"),
                "color": "#f59e0b",
                "rotate": [0, 0, 0],
                "zones": [
                    {
                        "id": "stand_stronger",
                        "name": "Stronger here",
                        "kind": "settings",
                        "stl": str(tmp_path / "stand_stronger.stl"),
                        "matrix": np.eye(4).ravel().tolist(),
                        "volume_mm3": float(zone.volume),
                        "settings": {"sparse_infill_density": "100%"},
                    }
                ],
            }
        ],
    }
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    out = export3mf(tmp_path / "spec.json", tmp_path / "export")
    assert any(i["code"] == "zones_skipped" and i["objects"] == ["stand"] for i in out["issues"])
    with zipfile.ZipFile(tmp_path / "export/stand.3mf") as z:
        model = z.read(volumes.MODEL).decode()
    assert "<components>" not in model


def test_support_enforcer_pads_part_and_picks_manual_or_auto_support():
    from clay_py import export3mf as exp

    part_no_overhang = {
        "id": "stand",
        "name": "Stand",
        "candidate": {"overhang_area_mm2": 0.0},
        "zones": [{"id": "s1", "name": "Supports here", "kind": "supports"}],
    }
    assert exp._support(part_no_overhang, []) is True
    assert exp._enforcer_support_mode(part_no_overhang, []) == ("tree(manual)", None)

    part_overhang = {
        "id": "stand",
        "name": "Stand",
        "candidate": {"overhang_area_mm2": 42.0},
        "zones": [{"id": "s1", "name": "Supports here", "kind": "supports"}],
    }
    assert exp._support(part_overhang, []) is True
    assert exp._enforcer_support_mode(part_overhang, []) == ("tree(auto)", None)

    hooks_off = [{"plugin": "print_extras", "objects": {"stand": {"settings": {"enable_support": "0"}}}}]
    assert exp._support(part_overhang, hooks_off) is True
    assert exp._enforcer_support_mode(part_overhang, hooks_off) == ("tree(manual)", "Supports here")

    part_blocker = {
        "id": "stand",
        "name": "Stand",
        "candidate": {"overhang_area_mm2": 0.0},
        "zones": [{"id": "b1", "name": "No supports here", "kind": "no_supports"}],
    }
    assert exp._support(part_blocker, []) is False
    assert exp._enforcer_support_mode(part_blocker, []) == (None, None)


@needs_bambu
def test_modifier_and_support_zones_export_and_slice_in_bambu_3mf(tmp_path):
    cube = box([40, 40, 20], [0, 0, 10])
    stronger = box([20, 20, 16], [0, 0, 8])
    enforcer = box([8, 8, 6], [14, 0, 3])
    blocker = box([8, 8, 6], [-14, 0, 3])
    cube.export(tmp_path / "stand.stl")
    stronger.export(tmp_path / "stronger.stl")
    enforcer.export(tmp_path / "enforcer.stl")
    blocker.export(tmp_path / "blocker.stl")

    spec = {
        "root": str(tmp_path),
        "title": "Zoned",
        **BAMBU_CONFIG,
        "file": str(tmp_path / "export/zoned.3mf"),
        "parts": [
            {
                "id": "stand",
                "name": "Stand",
                "stl": str(tmp_path / "stand.stl"),
                "color": "#f59e0b",
                "rotate": [0, 0, 0],
                "zones": [
                    {
                        "id": "stand_enforcer",
                        "name": "Supports here",
                        "kind": "supports",
                        "stl": str(tmp_path / "enforcer.stl"),
                        "matrix": np.eye(4).ravel().tolist(),
                        "volume_mm3": float(enforcer.volume),
                    },
                    {
                        "id": "stand_stronger",
                        "name": "Stronger here",
                        "kind": "settings",
                        "stl": str(tmp_path / "stronger.stl"),
                        "matrix": np.eye(4).ravel().tolist(),
                        "volume_mm3": float(stronger.volume),
                        "settings": {"wall_loops": "6", "sparse_infill_density": "100%"},
                    },
                    {
                        "id": "stand_blocker",
                        "name": "No supports here",
                        "kind": "no_supports",
                        "stl": str(tmp_path / "blocker.stl"),
                        "matrix": np.eye(4).ravel().tolist(),
                        "volume_mm3": float(blocker.volume),
                    },
                ],
            }
        ],
    }
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    out = export3mf(tmp_path / "spec.json", tmp_path / "export")
    assert out["sliced"], out["issues"]
    [plate] = out["plates"]
    assert [z["id"] for z in plate["objects"][0]["zones"]] == ["stand_enforcer", "stand_stronger", "stand_blocker"]

    with zipfile.ZipFile(tmp_path / "export/zoned.3mf") as z:
        settings = z.read(volumes.SETTINGS).decode()
    assert [(s, n) for _, s, n in parts_of(settings, 1)] == [
        ("normal_part", "Stand"),
        ("modifier_part", "Stronger here"),
        ("support_blocker", "No supports here"),
        ("support_enforcer", "Supports here"),
    ]
    obj = block(settings, 1)
    assert '<metadata key="enable_support" value="1"/>' in obj.split("<part ", 1)[0]
    assert '<metadata key="support_type" value="tree(manual)"/>' in obj.split("<part ", 1)[0]
    assert '<metadata key="sparse_infill_density" value="100%"/>' in obj
    assert '<metadata key="wall_loops" value="6"/>' in obj
