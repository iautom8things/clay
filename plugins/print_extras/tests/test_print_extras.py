"""print_extras: settings Bambu takes, regions, and the hook finding faces again in the export's 3MF."""

import importlib.util
import json
import os
import shutil
import sys

import numpy as np
import pytest
import trimesh

HERE = os.path.join(os.path.dirname(__file__), "..")
sys.path.insert(0, HERE)


def _load(name):
    spec = importlib.util.spec_from_file_location(f"print_extras_{name}", os.path.join(HERE, f"{name}.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


main, hook, region = _load("main"), _load("hook"), _load("region")
import clay_plugin as cp  # noqa: E402

needs_openscad = pytest.mark.skipif(not shutil.which("openscad"), reason="OpenSCAD isn't installed")


def lid():
    """A 60 x 40 x 4 plate with a 40 x 8 x 1.2 bar on top, subdivided so faces are small."""
    plate = trimesh.creation.box((60, 40, 4), trimesh.transformations.translation_matrix((0, 0, 2)))
    bar = trimesh.creation.box((40, 8, 1.2), trimesh.transformations.translation_matrix((0, 0, 4.6)))
    mesh = trimesh.boolean.union([plate, bar], engine="manifold")
    return mesh.subdivide().subdivide()


def test_paint_codes_are_bambus_whole_triangle_states():
    # Slicing proved 4 paints extruder 1; the rest follow TriangleSelector's bit layout.
    assert [hook.paint_code(n) for n in (1, 2, 3, 4, 5, 16)] == ["4", "8", "0C", "1C", "2C", "DC"]
    with pytest.raises(ValueError):
        hook.paint_code(0)


def test_settings_take_bambus_values_and_refuse_the_rest():
    assert main.setting_value("sparse_infill_density", 40) == "40%"
    assert main.setting_value("sparse_infill_density", "25%") == "25%"
    assert main.setting_value("wall_loops", "6") == "6"
    assert main.setting_value("brim_width", 8.0) == "8"
    with pytest.raises(cp.UserError, match="wall_loops: 4.5 isn't a whole number"):
        main.setting_value("wall_loops", 4.5)
    with pytest.raises(cp.UserError, match="isn't one of"):
        main.setting_value("sparse_infill_pattern", "rectilinear")
    with pytest.raises(cp.UserError, match="layer_height isn't a per-part setting"):
        main.setting_value("layer_height", 0.12)
    merged = main.merged_settings({"ironing_type": "top", "wall_loops": "5"}, "strong", {"wall_loops": 8, "ironing_type": None})
    assert merged == {**main.STRENGTH["strong"], "wall_loops": "8"}


def test_regions_pick_faces_by_side_band_box_and_body():
    mesh = lid()
    centroids = mesh.triangles_center
    top = region.select(mesh, {"include": [{"side": "top"}]})
    assert np.all(centroids[top][:, 2] > 3.99)
    sides = region.select(mesh, {"include": [{"side": "sides"}]})
    assert not (top & sides).any() and sides.any()
    band = region.select(mesh, {"include": [{"z": [4.1, 6]}]})
    assert np.all(np.abs(centroids[band][:, 1]) <= 4 + 1e-6), "only the bar stands above z = 4"
    bar_top = region.select(mesh, {"include": [{"z": [4.1, 6]}], "exclude": [{"side": "sides"}]})
    assert np.allclose(centroids[bar_top][:, 2], 5.2)
    assert mesh.area_faces[bar_top].sum() == pytest.approx(40 * 8)
    boxed = region.select(mesh, {"include": [{"box": [[0, -30, -1], [40, 30, 10]]}]})
    assert np.all(centroids[boxed][:, 0] >= 0)
    assert region.select(mesh, {"include": [{"component": "largest"}]}).all()
    assert region.select(mesh, {}).all()


def test_a_selection_must_be_of_the_same_mesh(tmp_path):
    mesh = lid()
    sel = tmp_path / ".clay" / "selections"
    sel.mkdir(parents=True)
    (sel / "sel_1.json").write_text(json.dumps({"id": "sel_1", "object": "lid", "stl_sha256": "abc", "triangles": [0, 2, 99999]}))
    mask = region.select(mesh, {"include": [{"selection": "sel_1"}]}, str(tmp_path), "abc")
    assert np.flatnonzero(mask).tolist() == [0, 2]
    with pytest.raises(cp.UserError, match="made on an older lid"):
        region.select(mesh, {"include": [{"selection": "sel_1"}]}, str(tmp_path), "def")


def run(tmp_path, params, mesh=None, print_=None):
    mesh = mesh if mesh is not None else lid()
    (tmp_path / "out").mkdir(exist_ok=True)
    (tmp_path / "work").mkdir(exist_ok=True)
    stl = tmp_path / "lid.stl"
    mesh.export(stl)
    req = {
        "plugin": {"id": "print_extras", "dir": HERE},
        "project": {"dir": str(tmp_path)},
        "out_dir": str(tmp_path / "out"),
        "work_dir": str(tmp_path / "work"),
        "inputs": {"object": {"id": "lid", "role": "part", "stl": str(stl), "sha256": "s1", "material": "pla", "color": "#f97316", "print": print_ or {}, "hardware": [], "joints": []}},
        "params": {"strength": "keep", "settings": {}, "fuzzy_skin": {}, "paint": [], "clear": False, **params},
    }
    return req, main.main(req)


def test_seam_keeps_the_paint_file_only_while_the_actual_labels_match(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    _, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": {"include": [{"side": "top"}]}}]})
    entry = first["extras"]["lid"]
    original = tmp_path / entry["view"]["file"]
    saved = tmp_path / "first" / original.name
    saved.parent.mkdir()
    original.rename(saved)
    entry["view"]["file"] = str(saved.relative_to(tmp_path))
    labels = saved.read_bytes()

    def apply_seam():
        _, result = run(tmp_path, {"seam": {"position": "aligned", "note": "Back of the lid."}},
                        print_={"extras": {"print_extras": entry}})
        return result["extras"]["lid"]["view"]

    assert apply_seam() == entry["view"]
    saved.write_bytes(bytes(len(labels)))
    replaced = apply_seam()
    assert replaced["file"] != entry["view"]["file"]
    assert (tmp_path / replaced["file"]).read_bytes() == labels


def test_runs_merge_and_a_paint_for_the_same_region_replaces_the_old(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    band = {"include": [{"z": [4.1, 6]}]}
    _, first = run(tmp_path, {"paint": [{"color": "#FFFFFF", "region": band}], "strength": "strong"})
    entry = first["extras"]["lid"]
    assert entry["filaments"] == [{"color": "#ffffff", "material": "pla"}]
    assert entry["settings"]["wall_loops"] == "6"
    _, second = run(tmp_path, {"fuzzy_skin": {"on": True, "region": {"include": [{"side": "sides"}]}, "thickness": 0.3, "point_distance": 0.8}, "paint": [{"color": "#000000", "region": band}]}, print_={"extras": {"print_extras": entry}})
    merged = second["extras"]["lid"]
    assert merged["fuzzy_skin"]["mode"] == "object", "every side is Bambu's per-object fuzzy skin"
    assert [p["color"] for p in merged["paint"]] == ["#000000"]
    assert merged["settings"] == entry["settings"]
    _, own = run(tmp_path, {"paint": [{"color": "#f97316", "region": band}]})
    assert own["extras"]["lid"] == {} and "own colour" in own["warnings"][0]
    _, cleared = run(tmp_path, {"clear": True}, print_={"extras": {"print_extras": merged}})
    assert cleared["extras"] == {"lid": {}} and cleared["summary"].startswith("Cleared")
    with pytest.raises(cp.UserError, match="picks no faces"):
        run(tmp_path, {"paint": [{"color": "#000000", "region": {"include": [{"z": [50, 60]}]}}]})


def test_each_face_shows_one_colour_and_covered_paint_goes(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    band = {"include": [{"z": [4.1, 6]}]}
    bar_top = {"include": [{"z": [4.1, 6]}], "exclude": [{"side": "sides"}]}
    req, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": band}, {"color": "#000000", "region": bar_top}]})
    entry = first["extras"]["lid"]
    white, black = entry["paint"]
    loaded = main.load(req["inputs"]["object"]["stl"])
    assert white["count"] + black["count"] == int(region.select(loaded, band).sum()), "the black faces left the white set"
    labels = np.frombuffer((tmp_path / entry["view"]["file"]).read_bytes(), dtype=np.uint8)
    assert entry["view"]["colors"] == ["#ffffff", "#000000"]
    assert (labels == 2).sum() == black["count"] and (labels == 1).sum() == white["count"]

    # Black over all of the white leaves no white face, so its filament slot goes too.
    _, covered = run(tmp_path, {"paint": [{"color": "#000000", "region": {"include": [{"z": [3.9, 6]}]}}]}, print_={"extras": {"print_extras": entry}})
    assert [p["color"] for p in covered["extras"]["lid"]["paint"]] == ["#000000"]
    assert covered["extras"]["lid"]["filaments"] == [{"color": "#000000", "material": "pla"}]


def test_the_parts_own_colour_takes_paint_off(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    band = {"include": [{"z": [4.1, 6]}]}
    _, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": band}]})
    _, erased = run(tmp_path, {"paint": [{"color": "#F97316", "region": {"include": [{"z": [5.1, 6]}]}}]}, print_={"extras": {"print_extras": first["extras"]["lid"]}})
    entry = erased["extras"]["lid"]
    assert 0 < entry["paint"][0]["count"] < first["extras"]["lid"]["paint"][0]["count"]
    assert erased["warnings"] == []
    _, gone = run(tmp_path, {"paint": [{"color": "#f97316", "region": band}]}, print_={"extras": {"print_extras": entry}})
    assert gone["extras"]["lid"] == {}


def test_paint_on_a_matte_part_stays_matte(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    req, _ = run(tmp_path, {})
    req["inputs"]["object"]["material"] = "pla_matte"
    req["params"]["paint"] = [{"color": "#000000", "region": {"include": [{"z": [4.1, 6]}]}}, {"color": "#ffffff", "material": "pla", "region": {"include": [{"side": "top"}]}}]
    res = main.main(req)
    assert [f["material"] for f in res["extras"]["lid"]["filaments"]] == ["pla_matte", "pla"]
    assert res["warnings"] == [], "PLA Basic paint bonds to a PLA Matte part"


def test_the_hook_finds_painted_faces_in_a_turned_reordered_export(tmp_path, monkeypatch):
    from clay_py.export3mf_bambu import mesh_xml, settings_xml, write_package

    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = lid()
    band = {"include": [{"z": [4.1, 6]}], "exclude": [{"side": "sides"}]}
    req, res = run(tmp_path, {"paint": [{"color": "#ffffff", "region": band}], "fuzzy_skin": {"on": True, "region": {"include": [{"side": "front"}]}, "thickness": 0.4, "point_distance": 0.6}, "settings": {"wall_loops": 6}}, mesh=mesh)
    entry = res["extras"]["lid"]

    # The export turns the lid over, moves it and shuffles its faces.
    matrix = trimesh.transformations.rotation_matrix(np.pi, (1, 0, 0))
    matrix[:3, 3] = (5, -3, 5.2)
    placed = mesh.copy()
    placed.apply_transform(matrix)
    order = np.random.default_rng(1).permutation(len(placed.faces))
    shuffled = trimesh.Trimesh(placed.vertices, placed.faces[order], process=False)
    pkg = tmp_path / "pkg"
    model = f'<model><resources>{mesh_xml(1, shuffled, "Lid")}</resources></model>'
    write_package(pkg, model, settings_xml([{"oid": 1, "name": "Lid", "extruder": 1}], []), {}, None, {})
    hreq = {
        "package_dir": str(pkg),
        "project": {"dir": str(tmp_path)},
        "objects": [{"id": "lid", "object_id": 1, "extruder": 1, "extras": entry, "matrix": matrix.ravel().tolist(), "source_sha256": "s1"}],
        "filaments": [{"slot": 1, "material": "pla", "color": "#f97316"}, {"slot": 2, "material": "pla", "color": "#ffffff"}],
    }
    done = hook.main(hreq)
    assert done["warnings"] == []
    tris = hook.Mesh((pkg / hook.MODEL).read_text())
    painted = {i for i, a in enumerate(tris.attrs) if a.get("paint_color") == "8"}
    want = {int(np.flatnonzero(order == k)[0]) for k in np.flatnonzero(region.select(mesh, band))}
    assert painted == want and len(painted) == entry["paint"][0]["count"]
    fuzzy = {i for i, a in enumerate(tris.attrs) if a.get("paint_fuzzy_skin") == "4"}
    assert len(fuzzy) == entry["fuzzy_skin"]["count"]
    config = (pkg / hook.SETTINGS).read_text()
    for kv in ('"wall_loops" value="6"', '"fuzzy_skin_thickness" value="0.4"', '"fuzzy_skin_point_distance" value="0.6"', '"extruder" value="1"'):
        assert kv in config
    assert '"fuzzy_skin" value=' not in config, "painted fuzzy skin leaves the object's own setting alone"

    hreq["objects"][0]["source_sha256"] = "s2"
    hreq["filaments"] = hreq["filaments"][:1]
    with pytest.raises(cp.UserError, match="no filament slot for #ffffff"):
        hook.main(hreq)


CLI = "/Applications/BambuStudio.app/Contents/MacOS/BambuStudio"


@needs_openscad
@pytest.mark.skipif(not os.path.isfile(CLI), reason="Bambu Studio isn't installed")
def test_an_export_with_the_hook_slices_in_two_colours(tmp_path, monkeypatch):
    """Paint, a colour volume, fuzzy skin and a setting through clay-py export3mf and Bambu's CLI."""
    from clay_py.export3mf import export3mf

    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = lid()
    req, res = run(tmp_path, {"paint": [{"color": "#ffffff", "region": {"include": [{"z": [4.1, 6]}]}}], "fuzzy_skin": {"on": True}, "settings": {"wall_loops": 6}, "seam": {"note": "Rear edge away from the label.", "enforce": {"include": [{"side": "back"}]}}}, mesh=mesh)
    entry = res["extras"]["lid"]
    import hashlib

    entry["mesh_sha256"] = hashlib.sha256((tmp_path / "lid.stl").read_bytes()).hexdigest()
    # A second part with a colour volume, as emboss leaves it: a black block inside its top.
    block = trimesh.creation.box((20, 10, 1.0), trimesh.transformations.translation_matrix((0, 0, 3.5)))
    block.export(tmp_path / "out" / "block.stl")
    base = trimesh.creation.box((40, 30, 4), trimesh.transformations.translation_matrix((0, 0, 2)))
    base.export(tmp_path / "base.stl")
    inlay = {"paint": [{"color": "#000000", "material": "pla", "volume": "out/block.stl"}], "filaments": [{"color": "#000000", "material": "pla"}]}
    sdk = os.path.join(HERE, "..", "sdk")
    spec = {
        "root": str(tmp_path), "title": "Extras", "bambu_cli": CLI, "file": str(tmp_path / "export/extras.3mf"),
        "parts": [
            {"id": "lid", "name": "Lid", "stl": str(tmp_path / "lid.stl"), "color": "#f97316", "rotate": [0, 0, 0], "plate": "One"},
            {"id": "base", "name": "Base", "stl": str(tmp_path / "base.stl"), "color": "#f97316", "rotate": [0, 0, 0], "plate": "One"},
        ],
        "hooks": [{"plugin": "print_extras", "version": "1.0.0", "dir": HERE, "command": [sys.executable, os.path.join(HERE, "hook.py")],
                   "env": {"PYTHONPATH": os.pathsep.join([sdk, os.environ.get("PYTHONPATH", "")])}, "objects": {"lid": entry, "base": inlay}}],
    }  # fmt: skip
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    out = export3mf(tmp_path / "spec.json", tmp_path / "export")
    assert out["sliced"], out["issues"]
    assert [(f["color"], f["painted"]) for f in out["filaments"]] == [("#f97316", []), ("#000000", ["base"]), ("#ffffff", ["lid"])]
    [plate] = out["plates"]
    assert plate["filaments"] == [1, 2, 3] and plate["filament_changes"] > 0
    import zipfile

    with zipfile.ZipFile(tmp_path / "export/extras.3mf") as z:
        model = z.read("3D/3dmodel.model").decode()
        config = z.read("Metadata/model_settings.config").decode()
    assert out["seams"][0]["note"] == entry["seam"]["note"]
    assert model.count('paint_seam="4"') == entry["seam"]["enforce"]["count"]
    assert 'key="seam_position" value="aligned"' in config
    assert model.count('paint_color="') == entry["paint"][0]["count"]
    assert "<components>" in model and 'subtype="modifier_part"' in config
    assert '<metadata key="fuzzy_skin" value="external"/>' in config and '<metadata key="wall_loops" value="6"/>' in config


@needs_openscad
@pytest.mark.parametrize("position", ["nearest", "aligned", "back", "random"])
def test_seam_modes_are_per_object_settings(position, tmp_path, monkeypatch):
    if position != "aligned":
        monkeypatch.setattr(main, "picture", lambda _req, *_a: open(cp.out_path(_req, "extras.png"), "wb").write(b"png") and "extras.png")
    _, res = run(tmp_path, {"seam": {"position": position, "note": "Rear edge is hidden by the stand."}})
    seam = res["extras"]["lid"]["seam"]
    assert seam == {"position": position, "note": "Rear edge is hidden by the stand."}
    assert res["outputs"] == [{"name": "preview", "type": "image", "file": "extras.png"}]
    assert (tmp_path / "out/extras.png").is_file()


def test_seam_plan_requires_a_valid_mode_reason_and_separate_regions(tmp_path):
    with pytest.raises(cp.UserError, match="isn't one of"):
        run(tmp_path, {"seam": {"position": "rear", "note": "Behind the stand."}})
    with pytest.raises(cp.UserError, match="seam.note"):
        run(tmp_path, {"seam": {"position": "aligned"}})
    with pytest.raises(cp.UserError, match="picks no faces"):
        run(tmp_path, {"seam": {"note": "Behind.", "enforce": {"include": [{"z": [100, 200]}]}}})
    with pytest.raises(cp.UserError, match="overlap"):
        run(tmp_path, {"seam": {"note": "Behind.", "enforce": main.SIDES, "avoid": main.SIDES}})


def test_seams_merge_clear_and_follow_a_remade_mesh(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    req, first = run(tmp_path, {"strength": "strong", "seam": {"note": "Rear line away from the label.", "enforce": {"include": [{"side": "back"}]}}})
    entry = first["extras"]["lid"]
    _, merged = run(tmp_path, {"settings": {"brim_width": 3}}, print_={"extras": {"print_extras": entry}})
    assert merged["extras"]["lid"]["seam"] == entry["seam"]
    req["params"] = {**req["params"], "seam": {}}
    req["inputs"]["object"].update({"sha256": "s2", "print": {"extras": {"print_extras": entry}}})
    changed = lid()
    changed.apply_translation((0, 5, 0))
    changed.export(req["inputs"]["object"]["stl"])
    refreshed = main.main(req)["extras"]["lid"]
    ref = refreshed["seam"]["enforce"]
    new_mesh = main.load(req["inputs"]["object"]["stl"])
    expected = np.flatnonzero(region.select(new_mesh, ref["region"]))
    with np.load(tmp_path / ref["faces"]) as data:
        np.testing.assert_array_equal(data[ref["key"]], expected)
        np.testing.assert_allclose(data[ref["key"] + "_c"], new_mesh.triangles_center[expected])
    assert refreshed["mesh_sha256"] == "s2"
    _, cleared = run(tmp_path, {"seam": {"on": False}}, print_={"extras": {"print_extras": entry}})
    assert "seam" not in cleared["extras"]["lid"]
    assert cleared["extras"]["lid"]["settings"]["wall_loops"] == "6"



def test_geometry_refresh_rejects_new_enforce_avoid_overlap(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = trimesh.creation.box((10, 10, 10))
    mesh.apply_translation((0, 0, 5))
    req, result = run(tmp_path, {"seam": {
        "note": "Top edge preferred; protect the lower band.",
        "enforce": {"include": [{"side": "top"}]},
        "avoid": {"include": [{"z": [0, 1]}]},
    }}, mesh=mesh)
    entry = result["extras"]["lid"]
    archive = tmp_path / entry["seam"]["enforce"]["faces"]
    before = archive.read_bytes()
    with np.load(archive) as sets:
        assert not np.intersect1d(sets["seam_enforce"], sets["seam_avoid"]).size
    req["inputs"]["object"].update({"sha256": "s2", "print": {"extras": {"print_extras": entry}}})
    req["params"]["seam"] = {}
    mesh.apply_scale((1, 1, 0.05))
    mesh.export(req["inputs"]["object"]["stl"])
    changed = main.load(req["inputs"]["object"]["stl"])
    assert (region.select(changed, entry["seam"]["enforce"]["region"]) &
            region.select(changed, entry["seam"]["avoid"]["region"])).any()
    with pytest.raises(cp.UserError, match="seam.enforce and seam.avoid overlap"):
        main.main(req)
    assert archive.read_bytes() == before
    assert entry["mesh_sha256"] == "s1"


@pytest.mark.parametrize("kind", ["inside", "near", "selection"])
def test_seam_persists_reference_ids_instead_of_host_paths(kind, tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    if kind == "selection":
        path = tmp_path / "selected.json"
        path.write_text(json.dumps({"object": "lid", "stl_sha256": "s1", "triangles": [0, 2]}))
        ref = {"id": "selected", "file": str(path)}
    else:
        path = tmp_path / "reference.stl"
        trimesh.creation.box((200, 200, 200)).export(path)
        ref = {"id": "zone", "stl": str(path)}
    rule = {kind: ref, **({"mm": 200} if kind == "near" else {})}
    _, result = run(tmp_path, {"seam": {"note": "Host-resolved hidden region.", "enforce": {"include": [rule]}}})
    saved = result["extras"]["lid"]["seam"]["enforce"]
    assert saved["region"] == {"include": [{kind: ref["id"], **({"mm": 200} if kind == "near" else {})}]}
    assert saved["count"] > 0
    assert str(path) not in json.dumps(saved)

def test_stale_viewer_seam_selection_must_be_reselected_on_rerun(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    selections = tmp_path / ".clay/selections"
    selections.mkdir(parents=True)
    (selections / "s.json").write_text(json.dumps({"stl_sha256": "s1", "triangles": [0, 2]}))
    req, first = run(tmp_path, {"seam": {"note": "Selected rear line.", "enforce": {"include": [{"selection": "s"}]}}})
    req["params"]["seam"] = {}
    req["inputs"]["object"].update({"sha256": "s2", "print": {"extras": {"print_extras": first["extras"]["lid"]}}})
    with pytest.raises(cp.UserError, match="older"):
        main.main(req)


def test_faces_sharing_a_centroid_each_find_their_own_triangle():
    from clay_py.export3mf_bambu import mesh_xml

    # Sliver pairs at a rounded corner sit this close; one nearest lookup gave both the same triangle.
    vertices = [[0, 0, 0], [3, 0, 0], [0, 3, 0], [0.5, 0.5, 0], [1.5, 0.5, 0], [1, 2, 0]]
    pair = trimesh.Trimesh(vertices, [[0, 1, 2], [3, 4, 5]], process=False)
    mesh = hook.Mesh(mesh_xml(1, pair, "Pair"))
    centroid = [1.0, 1.0, 0.0]
    assert sorted(mesh.find(np.array([centroid, centroid]))) == [0, 1]
    assert sorted(mesh.find(np.array([centroid, centroid, centroid]))) == [-1, 0, 1]


def test_seam_paint_survives_reordering_rotation_and_other_paint(tmp_path, monkeypatch):
    from clay_py.export3mf_bambu import mesh_xml, settings_xml, item_xml, write_package

    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = lid()
    preferred = {"include": [{"side": "back"}]}
    avoided = {"include": [{"side": "front"}]}
    req, res = run(tmp_path, {"seam": {"note": "Rear edge away from the label.", "enforce": preferred, "avoid": avoided},
                           "paint": [{"color": "#ffffff", "region": preferred}],
                           "fuzzy_skin": {"on": True, "region": preferred}}, mesh=mesh)
    entry = res["extras"]["lid"]
    matrix = trimesh.transformations.rotation_matrix(np.pi / 2, (1, 0, 0))
    matrix[:3, 3] = (5, -3, 20)
    placed = mesh.copy()
    placed.apply_transform(matrix)
    order = np.random.default_rng(4).permutation(len(placed.faces))
    shuffled = trimesh.Trimesh(placed.vertices, placed.faces[order], process=False)
    pkg = tmp_path / "pkg"
    build = item_xml(1, 90, 100, 150)
    model = f'<model><resources>{mesh_xml(1, shuffled, "Lid")}</resources><build>{build}</build></model>'
    write_package(pkg, model, settings_xml([{"oid": 1, "name": "Lid", "extruder": 1}], []), {}, None, {})
    hreq = {"package_dir": str(pkg), "project": {"dir": str(tmp_path)},
            "objects": [{"id": "lid", "name": "Lid", "object_id": 1, "extras": entry, "matrix": matrix.ravel().tolist(), "source_sha256": "s1"}],
            "filaments": [{"slot": 2, "material": "pla", "color": "#ffffff"}]}
    done = hook.main(hreq)
    assert done["warnings"] == []
    assert done["seams"][0]["note"] == entry["seam"]["note"]
    after = (pkg / hook.MODEL).read_text()
    assert build in after, "plate yaw belongs to the build item, not centroid mapping"
    tris = hook.Mesh(after)
    for rule, code in ((preferred, "4"), (avoided, "8")):
        want = {int(np.flatnonzero(order == k)[0]) for k in np.flatnonzero(region.select(mesh, rule))}
        assert {i for i, a in enumerate(tris.attrs) if a.get("paint_seam") == code} == want
    assert sum(a.get("paint_color") == "8" for a in tris.attrs) == entry["paint"][0]["count"]
    assert sum(a.get("paint_fuzzy_skin") == "4" for a in tris.attrs) == entry["fuzzy_skin"]["count"]
    assert 'key="seam_position" value="aligned"' in (pkg / hook.SETTINGS).read_text()
    hreq["objects"][0]["source_sha256"] = "s2"
    with pytest.raises(cp.UserError, match="changed since its seam plan"):
        hook.main(hreq)
    hreq["objects"][0]["source_sha256"] = "s1"
    data = np.load(tmp_path / entry["seam"]["enforce"]["faces"])
    sets = {k: data[k].copy() for k in data.files}
    data.close()
    sets["seam_enforce_c"][0] += 100
    np.savez_compressed(tmp_path / entry["seam"]["enforce"]["faces"], **sets)
    with pytest.raises(cp.UserError, match="face set is incomplete"):
        hook.main(hreq)
    sets["seam_enforce_c"][0] -= 100
    original = sets["seam_enforce_c"].copy()
    sets["seam_enforce_c"] = original[:-1]
    np.savez_compressed(tmp_path / entry["seam"]["enforce"]["faces"], **sets)
    with pytest.raises(cp.UserError, match="face set is incomplete"):
        hook.main(hreq)
    sets["seam_enforce_c"] = original.copy()
    sets["seam_enforce_c"][0] = original[1]
    np.savez_compressed(tmp_path / entry["seam"]["enforce"]["faces"], **sets)
    with pytest.raises(cp.UserError, match="face set is incomplete"):
        hook.main(hreq)
    (tmp_path / entry["seam"]["enforce"]["faces"]).unlink()
    with pytest.raises(cp.UserError, match="gone: run print_extras"):
        hook.main(hreq)


@needs_openscad
@pytest.mark.parametrize("seam_first", [False, True])
def test_sequential_seam_and_surface_edits_keep_the_other_runs_faces(tmp_path, monkeypatch, seam_first):
    from clay_py.export3mf_bambu import mesh_xml, settings_xml, write_package

    mesh = lid()
    seam = {"seam": {"note": "Rear line away from the label.", "enforce": {"include": [{"side": "back"}]}}}
    surface = {"paint": [{"color": "#ffffff", "region": {"include": [{"side": "front"}]}}],
               "fuzzy_skin": {"on": True, "region": {"include": [{"side": "front"}]}}}
    orig_picture = main.picture
    monkeypatch.setattr(main, "picture", lambda *a: None)
    req, first = run(tmp_path, seam if seam_first else surface, mesh=mesh)
    monkeypatch.setattr(main, "picture", orig_picture)
    entry = first["extras"]["lid"]
    req["out_dir"] = str(tmp_path / "next-run/out")
    req["work_dir"] = str(tmp_path / "next-run/work")
    (tmp_path / "next-run/out").mkdir(parents=True)
    (tmp_path / "next-run/work").mkdir(parents=True)
    req["inputs"]["object"]["print"] = {"extras": {"print_extras": entry}}
    req["params"] = {"strength": "keep", "settings": {}, "fuzzy_skin": {}, "paint": [], "clear": False,
                     **(surface if seam_first else seam)}
    result = main.main(req)
    assert (tmp_path / "next-run/out/extras.png").is_file()
    merged = result["extras"]["lid"]
    pkg = tmp_path / "pkg"
    write_package(pkg, f'<model><resources>{mesh_xml(1, mesh, "Lid")}</resources></model>',
                  settings_xml([{"oid": 1, "name": "Lid", "extruder": 1}], []), {}, None, {})
    hook.main({"package_dir": str(pkg), "project": {"dir": str(tmp_path)},
               "objects": [{"id": "lid", "object_id": 1, "extras": merged,
                            "matrix": np.eye(4).ravel().tolist(), "source_sha256": "s1"}],
               "filaments": [{"slot": 2, "material": "pla", "color": "#ffffff"}]})
    triangles = hook.Mesh((pkg / hook.MODEL).read_text()).attrs
    assert sum(a.get("paint_seam") == "4" for a in triangles) == merged["seam"]["enforce"]["count"]
    assert sum(a.get("paint_color") == "8" for a in triangles) == merged["paint"][0]["count"]
    assert sum(a.get("paint_fuzzy_skin") == "4" for a in triangles) == merged["fuzzy_skin"]["count"]


@pytest.mark.parametrize("reader", ["export", "preview"])
@pytest.mark.parametrize("path_kind", ["file_link", "directory_link", "internal_link", "root_link", "dangling_link", "absolute", "traversal", "directory"])
def test_saved_face_readers_reject_unsafe_paths_before_loading(reader, path_kind, tmp_path, monkeypatch):
    own, foreign = tmp_path / "own", tmp_path / "foreign"
    own.mkdir()
    foreign.mkdir()
    data = {"seam_enforce": np.array([0, 2]), "seam_enforce_c": np.array([[0, 0, 0], [1, 0, 0]])}
    np.savez_compressed(own / "faces.npz", **data)
    np.savez_compressed(foreign / "faces.npz", **data)
    project, relative = own, "faces.npz"
    if path_kind == "directory_link":
        (own / "linked").symlink_to(foreign, target_is_directory=True)
        relative = "linked/faces.npz"
    elif path_kind == "root_link":
        project = tmp_path / "linked-root"
        project.symlink_to(own, target_is_directory=True)
    elif path_kind in ("file_link", "internal_link", "dangling_link"):
        target = {"file_link": foreign / "faces.npz", "internal_link": own / "faces.npz", "dangling_link": foreign / "missing.npz"}[path_kind]
        (own / "linked.npz").symlink_to(target)
        relative = "linked.npz"
    elif path_kind == "absolute":
        relative = str(foreign / "faces.npz")
    elif path_kind == "traversal":
        relative = "../foreign/faces.npz"
    else:
        (own / "directory.npz").mkdir()
        relative = "directory.npz"
    monkeypatch.setattr(np, "load", lambda *a, **kw: pytest.fail("unsafe archive reached numpy.load"))
    ref = {"faces": relative, "key": "seam_enforce"}
    with pytest.raises(cp.UserError, match="without symlinks"):
        if reader == "export":
            hook.face_set(str(project), ref)
        else:
            main._stored({"project": {"dir": str(project)}}, ref)


def test_regular_saved_face_archives_are_read_for_export_and_preview(tmp_path):
    (tmp_path / "nested").mkdir()
    indices = np.array([0, 2])
    centroids = np.array([[0, 0, 0], [1, 0, 0]])
    np.savez_compressed(tmp_path / "nested/faces.npz", seam_enforce=indices, seam_enforce_c=centroids)
    ref = {"faces": "nested/faces.npz", "key": "seam_enforce"}
    np.testing.assert_array_equal(hook.face_set(str(tmp_path), ref), centroids)
    np.testing.assert_array_equal(main._stored({"project": {"dir": str(tmp_path)}}, ref), indices)


def test_rerun_preview_rejects_a_linked_saved_seam_archive(tmp_path):
    own = tmp_path / "own"
    own.mkdir()
    np.savez_compressed(tmp_path / "foreign.npz", seam_enforce=np.array([0, 2]))
    (own / "linked.npz").symlink_to(tmp_path / "foreign.npz")
    entry = {"mesh_sha256": "s1", "seam": {"position": "aligned", "note": "Rearward line.",
             "enforce": {"region": {"include": [{"side": "back"}]}, "faces": "linked.npz", "key": "seam_enforce", "count": 2, "area_mm2": 10}}}
    with pytest.raises(cp.UserError, match="without symlinks"):
        run(own, {}, print_={"extras": {"print_extras": entry}})


# --- part rules, repaint and erasers (1.3.0) -----------------------------------------------

BAR_TOP = {"include": [{"z": [4.1, 6]}], "exclude": [{"side": "sides"}]}


def part(at, sha=None, **more):
    return {"include": [{"part": {"at": list(at), **({"stl_sha256": sha} if sha else {}), **more}}]}


def labels(tmp_path, entry):
    return np.frombuffer((tmp_path / entry["view"]["file"]).read_bytes(), dtype=np.uint8)


def test_a_part_rule_paints_the_natural_part_and_is_stored_for_this_render(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    req, res = run(tmp_path, {"paint": [{"color": "#000000", "region": part((5, 1, 5.2))}]})
    [black] = res["extras"]["lid"]["paint"]
    mesh = main.load(req["inputs"]["object"]["stl"])
    with np.load(tmp_path / black["faces"]) as z:
        assert sorted(z[black["key"]].tolist()) == np.flatnonzero(region.select(mesh, BAR_TOP)).tolist()
    rule = black["region"]["include"][0]["part"]
    assert rule["stl_sha256"] == "s1" and rule["area_mm2"] == pytest.approx(40 * 8) and rule["part_mm2"] == pytest.approx(mesh.area)
    assert res["warnings"] == [], "an agent's rule is made concrete without a warning"
    with pytest.raises(cp.UserError, match="mm from the surface"):
        run(tmp_path, {"paint": [{"color": "#000000", "region": part((5, 1, 30))}]})


def test_repaint_replaces_part_rule_paint_and_keeps_the_rest(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    band = {"include": [{"z": [3.9, 4.6]}]}
    _, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": band}, {"color": "#000000", "region": part((5, 1, 5.2))}]})
    entry = first["extras"]["lid"]
    assert [x["color"] for x in entry["paint"]] == ["#ffffff", "#000000"]
    _, second = run(tmp_path, {"repaint": True, "paint": [{"color": "#dc2626", "region": part((20, 10, 4))}]}, print_={"extras": {"print_extras": entry}})
    after = second["extras"]["lid"]
    assert [x["color"] for x in after["paint"]] == ["#ffffff", "#dc2626"], "the band stays under, the old part paint goes"
    assert after["paint"][0]["region"] == band
    assert {f["color"] for f in after["filaments"]} == {"#ffffff", "#dc2626"}
    _, cleared = run(tmp_path, {"repaint": True, "paint": []}, print_={"extras": {"print_extras": after}})
    assert [x["color"] for x in cleared["extras"]["lid"]["paint"]] == ["#ffffff"]


def test_paint_under_a_stroke_shows_again_when_the_stroke_goes(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    _, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": {"include": [{"z": [4.1, 6]}]}}]})
    whole = first["extras"]["lid"]["paint"][0]["count"]
    _, stroked = run(tmp_path, {"repaint": True, "paint": [{"color": "#000000", "region": part((5, 1, 5.2))}]}, print_={"extras": {"print_extras": first["extras"]["lid"]}})
    assert 0 < stroked["extras"]["lid"]["paint"][0]["count"] < whole
    _, cleared = run(tmp_path, {"repaint": True, "paint": []}, print_={"extras": {"print_extras": stroked["extras"]["lid"]}})
    assert cleared["extras"]["lid"]["paint"][0]["count"] == whole


def test_paint_wholly_under_a_stroke_stays_with_no_faces(tmp_path, monkeypatch):
    from clay_py.export3mf_bambu import mesh_xml, settings_xml, write_package

    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = lid()
    _, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": BAR_TOP}]}, mesh=mesh)
    whole = first["extras"]["lid"]["paint"][0]["count"]
    _, stroked = run(tmp_path, {"repaint": True, "paint": [{"color": "#000000", "region": part((5, 1, 5.2))}]}, mesh=mesh, print_={"extras": {"print_extras": first["extras"]["lid"]}})
    entry = stroked["extras"]["lid"]
    white, black = entry["paint"]
    assert (white["color"], white["region"], white["count"]) == ("#ffffff", BAR_TOP, 0)
    assert entry["filaments"] == [{"color": "#000000", "material": "pla"}]
    assert (labels(tmp_path, entry) == 2).sum() == black["count"] and not (labels(tmp_path, entry) == 1).any()
    # The export has no slot for paint no face shows.
    pkg = tmp_path / "pkg"
    write_package(pkg, f'<model><resources>{mesh_xml(1, mesh, "Lid")}</resources></model>', settings_xml([{"oid": 1, "name": "Lid", "extruder": 1}], []), {}, None, {})
    hook.main({"package_dir": str(pkg), "project": {"dir": str(tmp_path)},
               "objects": [{"id": "lid", "object_id": 1, "extras": entry, "matrix": np.eye(4).ravel().tolist(), "source_sha256": "s1"}],
               "filaments": [{"slot": 2, "material": "pla", "color": "#000000"}]})  # fmt: skip
    # An agent's run on the part keeps it under; Clear in Colors brings it back.
    _, agent = run(tmp_path, {"settings": {"wall_loops": 6}}, mesh=mesh, print_={"extras": {"print_extras": entry}})
    assert agent["extras"]["lid"]["paint"][0]["count"] == 0
    _, cleared = run(tmp_path, {"repaint": True, "paint": []}, mesh=mesh, print_={"extras": {"print_extras": agent["extras"]["lid"]}})
    assert [(x["color"], x["count"]) for x in cleared["extras"]["lid"]["paint"]] == [("#ffffff", whole)]


def test_an_eraser_that_cant_be_rebuilt_keeps_the_paint_under_it_as_stored(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    zone = tmp_path / "zone.stl"
    trimesh.creation.box((10, 10, 10), trimesh.transformations.translation_matrix((25, 15, 4))).export(zone)
    erase = {"color": "#f97316", "region": {"include": [{"inside": {"id": "zone", "stl": str(zone)}}]}}
    req, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": {"include": [{"z": [3.9, 6]}]}}, erase]})
    # Saved, the inside rule names the zone by id, which this run can't place again.
    _, stroked = run(tmp_path, {"repaint": True, "paint": [{"color": "#000000", "region": part((5, 1, 5.2))}]}, print_={"extras": {"print_extras": first["extras"]["lid"]}})
    c = main.load(req["inputs"]["object"]["stl"]).triangles_center
    corner = (np.abs(c[:, 0] - 25) < 5) & (np.abs(c[:, 1] - 15) < 5) & (c[:, 2] > 3.9)
    assert corner.any() and (labels(tmp_path, stroked["extras"]["lid"])[corner] == 0).all(), "the eraser's corner stays the part's colour"
    assert any(w.startswith("The #ffffff paint on lid lost") for w in stroked["warnings"])


def test_new_paint_under_later_paint_warns_and_the_summary_counts_what_shows(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    _, res = run(tmp_path, {"paint": [
        {"color": "#000000", "region": part((5, 1, 5.2))},
        {"color": "#ffffff", "region": {"include": [{"z": [3.9, 6]}]}},
        {"color": "#dc2626", "region": part((20, 10, 4))},
    ]})  # fmt: skip
    white, red = res["extras"]["lid"]["paint"]
    assert (white["color"], red["color"]) == ("#ffffff", "#dc2626")
    assert "The #000000 paint on lid is under later paint, so no face shows it: list bigger parts first." in res["warnings"]
    assert "#000000" not in res["summary"] and f"#ffffff PLA paint on {white['count']} faces" in res["summary"]


def test_an_eraser_is_stored_and_the_view_names_each_faces_entry(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    everything = {"include": [{"z": [-1, 10]}]}
    req, res = run(tmp_path, {"paint": [
        {"color": "#ffffff", "region": everything},
        {"color": "#f97316", "region": part((5, 1, 5.2))},
        {"color": "#000000", "region": part((20, 10, 4))},
    ]})  # fmt: skip
    entry = res["extras"]["lid"]
    white, eraser, black = entry["paint"]
    assert eraser == {"erase": True, "color": "#f97316", "material": "pla", "region": eraser["region"]}
    assert entry["filaments"] == [{"color": "#000000", "material": "pla"}, {"color": "#ffffff", "material": "pla"}]
    assert entry["view"]["colors"] == ["#ffffff", None, "#000000"]
    owners = labels(tmp_path, entry)
    mesh = main.load(req["inputs"]["object"]["stl"])
    bar_top = region.select(mesh, BAR_TOP)
    assert (owners[bar_top] == 0).all(), "erased back to the part's own colour"
    assert (owners == 1).sum() == white["count"] and (owners == 3).sum() == black["count"] and (owners == 2).sum() == 0
    assert "faces back to lid's own colour" in res["summary"]


def test_an_eraser_survives_a_remade_mesh(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    everything = {"include": [{"z": [-1, 10]}]}
    req, first = run(tmp_path, {"paint": [{"color": "#ffffff", "region": everything}, {"color": "#f97316", "region": part((5, 1, 5.2), "s1")}]})
    entry = first["extras"]["lid"]
    # The lid is made again, finer: other faces, another hash.
    finer = lid().subdivide()
    finer.export(req["inputs"]["object"]["stl"])
    req["inputs"]["object"].update({"sha256": "s2", "print": {"extras": {"print_extras": entry}}})
    req["params"]["paint"] = []
    res = main.main(req)
    after = res["extras"]["lid"]
    white, eraser = after["paint"]
    mesh = main.load(req["inputs"]["object"]["stl"])
    owners = labels(tmp_path, after)
    assert len(owners) == len(mesh.faces)
    assert (owners[region.select(mesh, BAR_TOP)] == 0).all(), "the bar top stays unpainted"
    assert (owners[~region.select(mesh, BAR_TOP)] == 1).all()
    rule = eraser["region"]["include"][0]["part"]
    assert rule["stl_sha256"] == "s2" and rule["face"] < len(mesh.faces), "the rule now names this render"
    assert "lid changed since it was painted: its colours followed by part size. Check them in Colors." in res["warnings"]


def test_the_hook_skips_erasers(tmp_path, monkeypatch):
    from clay_py.export3mf_bambu import mesh_xml, settings_xml, write_package

    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = lid()
    _, res = run(tmp_path, {"paint": [{"color": "#ffffff", "region": {"include": [{"z": [3.9, 6]}]}}, {"color": "#f97316", "region": part((5, 1, 5.2))}]}, mesh=mesh)
    entry = res["extras"]["lid"]
    assert entry["paint"][1]["erase"]
    pkg = tmp_path / "pkg"
    write_package(pkg, f'<model><resources>{mesh_xml(1, mesh, "Lid")}</resources></model>', settings_xml([{"oid": 1, "name": "Lid", "extruder": 1}], []), {}, None, {})
    done = hook.main({"package_dir": str(pkg), "project": {"dir": str(tmp_path)},
                      "objects": [{"id": "lid", "object_id": 1, "extras": entry, "matrix": np.eye(4).ravel().tolist(), "source_sha256": "s1"}],
                      "filaments": [{"slot": 2, "material": "pla", "color": "#ffffff"}]})  # fmt: skip
    assert done["warnings"] == []
    painted = sum(a.get("paint_color") == "8" for a in hook.Mesh((pkg / hook.MODEL).read_text()).attrs)
    assert painted == entry["paint"][0]["count"]


def test_too_many_strokes_on_a_part_are_refused(tmp_path, monkeypatch):
    monkeypatch.setattr(main, "picture", lambda *a: None)
    monkeypatch.setattr(main, "MAX_STROKES", 1)
    with pytest.raises(cp.UserError, match="Too many strokes on lid: merge some colours"):
        run(tmp_path, {"paint": [{"color": "#000000", "region": part((5, 1, 5.2))}, {"color": "#ffffff", "region": part((20, 10, 4))}]})


def snowman():
    """Two spheres and a hat: curved, so a part below the natural level ends off its creases."""
    from manifold3d import Manifold

    body = Manifold.sphere(14, 64).translate((0, 0, 14)) + Manifold.sphere(9, 64).translate((0, 0, 34)) + Manifold.cylinder(8, 3, 3, 32).translate((0, 0, 41))
    m = body.to_mesh()
    return trimesh.Trimesh(np.asarray(m.vert_properties)[:, :3], np.asarray(m.tri_verts), process=False)


def test_colors_strokes_paint_what_the_viewer_draws(tmp_path, monkeypatch):
    from clay_py import parts

    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = snowman()
    mesh.export(tmp_path / "snowman.stl")
    tree = parts.prepare_stl(tmp_path / "snowman.stl")
    tree.sha256 = "s1"
    belly = int(np.argmin(np.where(np.abs(tree.cen[:, 2] - 14) < 2, tree.cen[:, 1], np.inf)))
    node = parts.stops(tree, belly)[4]
    small = min(np.flatnonzero(tree.parent == node), key=lambda c: tree.area[c])
    inside = parts.faces(tree, small)
    cut = int(inside[len(inside) // 2])
    # A Remove at the black part's size takes its child under the cursor.
    hole = parts.region(tree, [{"node": node, "face": belly, "key": "pla:#000000"}], cut, "erase", float(tree.height[node]))
    assert hole == small
    black = parts.describe(tree, node, belly, tree.cen[belly], "s1")
    erase = parts.describe(tree, hole, cut, tree.cen[cut], "s1")
    # Clicked the Remove first: the smaller part still sits on top.
    items = [{"rule": erase, "key": "erase"}, {"rule": black, "key": "pla:#000000"}]
    want = parts.replay(tree, items, refine=True) == 1
    assert (want != (parts.replay(tree, items) == 1)).any(), "refining moves the borders here"
    # Clay.Coloring sends the biggest part first, and print_extras paints later over earlier.
    paint = [{"color": "#000000", "region": {"include": [{"part": black}]}}, {"color": "#f97316", "region": {"include": [{"part": erase}]}}]
    _, res = run(tmp_path, {"repaint": True, "paint": paint}, mesh=mesh)
    np.testing.assert_array_equal(labels(tmp_path, res["extras"]["lid"]) == 1, want)
    assert want.any() and not want[cut]


def test_strokes_of_one_colour_paint_as_one(tmp_path, monkeypatch):
    from clay_py import parts

    monkeypatch.setattr(main, "picture", lambda *a: None)
    mesh = snowman()
    mesh.export(tmp_path / "snowman.stl")
    tree = parts.prepare_stl(tmp_path / "snowman.stl")
    tree.sha256 = "s1"
    belly = int(np.argmin(np.where(np.abs(tree.cen[:, 2] - 14) < 2, tree.cen[:, 1], np.inf)))
    halves = []
    for v in np.flatnonzero(tree.parent == parts.stops(tree, belly)[4]):
        own = parts.faces(tree, v)
        halves.append((int(v), int(own[len(own) // 2])))
    rules = [parts.describe(tree, v, f, tree.cen[f], "s1") for v, f in halves]
    want = parts.replay(tree, [{"rule": r, "key": "pla:#000000"} for r in rules], refine=True) >= 0
    apart = np.zeros(tree.F, bool)
    for v, f in halves:
        apart[parts.refine(tree, v, keep=[f])] = True
    assert (want & ~apart).any(), "refined apart, the two halves leave a strip between them"
    follow, resolved = parts.follow, []
    monkeypatch.setattr(parts, "follow", lambda *a: resolved.append(a) or follow(*a))
    _, res = run(tmp_path, {"repaint": True, "paint": [{"color": "#000000", "region": {"include": [{"part": r}]}} for r in rules]}, mesh=mesh)
    np.testing.assert_array_equal(labels(tmp_path, res["extras"]["lid"]) > 0, want)
    assert len(resolved) == len(rules), "each stroke's part rule resolves once"


def test_the_picture_draws_each_colour_once(tmp_path, monkeypatch):
    from clay_py import look

    drawn = []
    monkeypatch.setattr(look, "render", lambda objs, *a, **kw: drawn.extend(o.label for o in objs))
    run(tmp_path, {"paint": [{"color": "#000000", "region": part((5, 1, 5.2))}, {"color": "#000000", "region": part((20, 10, 4))}, {"color": "#ffffff", "region": {"include": [{"side": "front"}]}}]})
    assert sorted(drawn) == ["#000000 paint", "#ffffff paint", "lid"]


def test_the_sdk_evaluator_resolves_part_rules_too(tmp_path):
    import clay_region

    mesh = lid()
    rule = part((5, 1, 5.2))
    with pytest.raises(RuntimeError, match="keep_stl"):
        region.select(mesh, rule)
    region.keep_stl(mesh, mesh.triangles)
    got = clay_region.select(mesh.vertices, mesh.faces, rule, sha256="s1")
    np.testing.assert_array_equal(got, region.select(mesh, rule, None, "s1"))
    np.testing.assert_array_equal(got, region.select(mesh, BAR_TOP))
    with pytest.raises(clay_region.RegionError, match="mm from the surface"):
        clay_region.select(mesh.vertices, mesh.faces, part((5, 1, 30)))
    with pytest.raises(clay_region.RegionError, match="part must be"):
        clay_region.select(mesh.vertices, mesh.faces, {"include": [{"part": "bar"}]})
