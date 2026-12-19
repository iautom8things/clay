import json
import os
import zipfile
from pathlib import Path

import pytest
import trimesh
from shapely.geometry import Polygon

from clay_py.events import UserError
from clay_py.export3mf import _paints, assign_slots, cover_layer, export3mf, filament_changes, nearest_colour
from clay_py.export3mf_bambu import Bambu, gcode_stats, pauses_xml, seconds
from clay_py.export3mf_plates import SPACING, TEST_PLATE, Bed, bed_from, outline, placed, plan

MAC_CLI = Path("/Applications/BambuStudio.app/Contents/MacOS/BambuStudio")
CLI = Path(os.environ.get("CLAY_BAMBU_CLI") or MAC_CLI)
BAMBU_CONFIG = {
    "bambu_cli": str(CLI),
    "bambu_profiles_root": os.environ.get("CLAY_BAMBU_PROFILES_ROOT"),
    "bambu_version": os.environ.get("CLAY_BAMBU_VERSION"),
}
needs_bambu = pytest.mark.skipif(not CLI.is_file(), reason="Bambu CLI isn't configured or installed")
X1C = {"printable_area": ["0x0", "256x0", "256x256", "0x256"], "printable_height": "250", "bed_exclude_area": ["0x0", "18x0", "18x28", "0x28"]}


def part(pid, w, d, h=10, **kw):
    return {"id": pid, "name": pid.title(), "size": [w, d, h], **kw}


def test_bed_from_the_x1c_profile():
    bed = bed_from(X1C)
    assert bed.size == (256, 256) and bed.height == 250
    assert bed.usable == (6, 6, 250, 250)
    assert bed.exclude == [[0, 0, 18, 28]]


def test_packed_parts_keep_their_spacing_stay_on_the_bed_and_off_the_excluded_corner():
    bed = bed_from(X1C)
    parts = [part(f"p{i}", 30 + i * 7, 20 + i * 3, pad=8.0 if i % 4 == 0 else 0.0) for i in range(14)]
    plates = plan(parts, bed)
    assert sorted(o["id"] for pl in plates for o in pl["objects"]) == sorted(p["id"] for p in parts)
    by_id = {p["id"]: p for p in parts}
    for pl in plates:
        shapes = [placed(outline(by_id[o["id"]]), o) for o in pl["objects"]]
        for k, s in enumerate(shapes):
            x0, y0, x1, y1 = s.bounds
            assert x0 >= 6 - 1e-6 and y0 >= 6 - 1e-6 and x1 <= 250 + 1e-6 and y1 <= 250 + 1e-6
            assert s.distance(Polygon([(0, 0), (18, 0), (18, 28), (0, 28)])) >= SPACING - 1e-6, "too near the excluded corner"
            assert all(s.distance(o) >= SPACING - 1e-6 for o in shapes[k + 1 :]), "pads included"


def test_plate_rules_test_prints_first_named_plates_large_parts_alone_small_parts_packed():
    bed = bed_from(X1C)
    parts = [
        part("coupon", 30, 20, test=True),
        part("frame", 200, 170, h=200),
        part("roof_l", 20, 30, plate="Roof"),
        part("roof_r", 20, 30, plate="Roof"),
        part("knob", 15, 15, color="#ec4899"),
        part("clip", 30, 10),
    ]
    plates = plan(parts, bed)
    assert plates[0]["name"] == TEST_PLATE and [o["id"] for o in plates[0]["objects"]] == ["coupon"]
    names = [p["name"] for p in plates]
    assert "Frame" in names and "Roof" in names
    frame = next(p for p in plates if p["name"] == "Frame")
    assert [o["id"] for o in frame["objects"]] == ["frame"]
    assert names.index("Frame") == 1, "after the test prints, largest first"
    knob = next(p for p in plates if any(o["id"] == "knob" for o in p["objects"]))
    assert sorted(o["id"] for o in knob["objects"]) == ["clip", "knob"], "tiny parts of one material share a plate, whatever their colour"


def test_colours_get_their_own_plates_and_a_tiny_part_rides_along():
    parts = [part("roof", 110, 90, color="#7c2d12"), part("tray", 100, 80, color="#a16207"),
             part("pin", 40, 3, color="#111827")]
    plates = plan(parts, bed_from(X1C))
    groups = sorted(sorted(o["id"] for o in p["objects"]) for p in plates)
    assert groups == [["pin", "roof"], ["tray"]], "no filament changes on a plate except a tiny part's few layers"


def test_small_parts_of_another_material_get_their_own_plate():
    plates = plan([part("lid", 60, 60), part("pin", 40, 3), part("gasket", 30, 30, material="petg")], bed_from(X1C))
    groups = sorted(sorted(o["id"] for o in p["objects"]) for p in plates)
    assert groups == [["gasket"], ["lid", "pin"]]


def test_too_big_warns_and_centres_instead_of_blocking():
    warnings = []
    [plate] = plan([part("roof", 350, 40)], bed_from(X1C), warnings=warnings)
    assert plate["objects"][0]["at"] == [128.0, 128.0]
    assert any("roof is 350 x 40 mm" in w["message"] for w in warnings)

    warnings = []
    [plate] = plan([part("roof", 280, 120)], bed_from(X1C), warnings=warnings)
    assert plate["objects"][0]["at"] == [128.0, 128.0]
    assert any("roof is 280 x 120 mm" in w["message"] for w in warnings)

    warnings = []
    [plate] = plan([part("slab", 244, 244)], bed_from(X1C), warnings=warnings)
    assert plate["objects"][0]["at"] == [128.0, 128.0]
    assert any("no-go corner" in w["message"] for w in warnings)

    warnings = []
    [plate] = plan([part("roof", 280, 40)], bed_from(X1C), warnings=warnings)
    assert plate["objects"][0]["turn_z"] % 90, "it fits across the bed's diagonal"
    assert warnings == []

    warnings = []
    [plate] = plan([part("tower", 20, 20, h=260)], Bed(), warnings=warnings)
    assert plate["objects"][0]["at"] == [128.0, 128.0]
    assert any("tower is 260 mm tall" in w["message"] for w in warnings)


def test_support_clearance_overflow_drops_pad_with_warning():
    bed = bed_from(X1C)
    lid = part("lid", 213.7, 235.7)
    entry = plan([lid], bed)[0]["objects"][0]
    assert entry["id"] == "lid"
    assert placed(outline(lid), entry).bounds[0] >= 18 + SPACING

    warnings = []
    padded = {**lid, "pad": 8.0}
    [plate] = plan([padded], bed, warnings=warnings)
    assert plate["objects"][0]["id"] == "lid"
    assert padded["pad"] == 0.0
    assert any("Dropped support clearance" in w["message"] for w in warnings)

    warnings = []
    [plate] = plan([part("slab", 244, 244, pad=8.0)], bed, warnings=warnings)
    assert plate["objects"][0]["at"] == [128.0, 128.0]
    assert any("no-go corner" in w["message"] for w in warnings)


def test_cover_layer_is_the_first_layer_over_the_pocket():
    assert cover_layer(29.4, 0.2, 0.2) == pytest.approx(29.6)
    assert cover_layer(6.0, 0.2, 0.2) == pytest.approx(6.2)
    assert cover_layer(0.1, 0.2, 0.2) == pytest.approx(0.4)


def test_every_colour_keeps_its_own_slot_named_after_bambus_nearest():
    colors = ["#ff0000", "#fe0101", "#00ff00", "#0000ff", "#ffff00"]
    parts = [{"id": f"p{i}", "material": "pla", "color": c, "size": [10 + i, 10, 5]} for i, c in enumerate(colors)]
    palette = {"pla": [("Red", "#C12E1F"), ("Bambu Green", "#00AE42"), ("Blue", "#0A2989"), ("Yellow", "#F4EE2A")]}
    slots = assign_slots(parts, palette)
    assert len(slots) == 5 and len({p["slot"] for p in parts}) == 5
    assert slots[0]["color"] == "#ffff00", "the colour covering the most bed comes first"
    assert {s["color"]: s["name"] for s in slots}["#fe0101"] == "Red"
    assert nearest_colour("#10b981", palette["pla"]) == "Bambu Green"
    assert nearest_colour("#10b981", []) is None
    many = [{"id": f"q{i}", "material": "pla", "color": f"#0000{i:02x}", "size": [10, 10, 5]} for i in range(17)]
    issues = []
    clamped = assign_slots(many, issues=issues)
    assert len(clamped) == 16
    assert all(1 <= p["slot"] <= 16 for p in many)
    assert [i["code"] for i in issues] == ["ams_slots_clamped"]
    assert issues[0]["severity"] == "warning" and "17 filaments" in issues[0]["message"]


def test_filament_changes_count_the_layers_colours_share():
    parts = {"tall": {"slot": 1, "size": [10, 10, 10]}, "short": {"slot": 2, "size": [10, 10, 2]}, "twin": {"slot": 1, "size": [10, 10, 4]}}
    plate = {"objects": [{"id": "tall"}, {"id": "short"}, {"id": "twin"}]}
    assert filament_changes(plate, parts, 0.2, 0.2) == 10, "two colours share the first 2 mm: 10 layers, one change each"
    assert filament_changes({"objects": [{"id": "tall"}, {"id": "twin"}]}, parts, 0.2, 0.2) == 0


def test_pauses_xml_and_gcode_reading(tmp_path):
    xml = pauses_xml([{"n": 2, "filaments": [2, 3], "pauses": [{"z": 29.6, "message": "Insert 4 × 6x3 magnets into box, N up"}]}, {"n": 1, "filaments": [1], "pauses": []}])
    assert '<plate_info id="2"/>' in xml and 'top_z="29.60" type="1" extruder="2"' in xml and 'gcode="M400 U1"' in xml
    assert pauses_xml([{"n": 1, "filaments": [1], "pauses": []}]) is None

    g = tmp_path / "plate_1.gcode"
    g.write_text("; HEADER_BLOCK_START\n; model printing time: 1h 0m 20s; total estimated time: 1h 7m 35s\n; total filament weight [g] : 40.07,2.5\n; machine_pause_gcode = M400 U1\nM620 S0A   ; switch material if AMS exist\n; FEATURE: Support\nM400 U1\nM620 S1A\nM620 S0A\nM620.1 E F523\n")
    assert gcode_stats(g) == {"time_s": 4055, "grams": 42.57, "pause_count": 1, "filament_changes": 2, "support": True}
    assert seconds("1d 2h 3m 4s") == 93784


@needs_bambu
def test_project_settings_have_one_resolved_filament_per_slot(tmp_path):
    stl = tmp_path / "probe.stl"
    trimesh.creation.box([10, 10, 10]).export(stl)
    bambu = Bambu(CLI, BAMBU_CONFIG["bambu_profiles_root"], BAMBU_CONFIG["bambu_version"])
    settings = {"wall_generator": "arachne", "wall_loops": "4"}
    cfg = bambu.project_settings("Bambu Lab X1 Carbon 0.4 nozzle", "0.20mm Standard @BBL X1C", ["Bambu PLA Basic @BBL X1C", "Bambu PETG HF @BBL X1C"], ["#10B981", "#F59E0B"], "Textured PEI Plate", stl, settings)
    assert cfg["filament_type"] == ["PLA", "PETG"]
    assert cfg["filament_colour"] == ["#10B981", "#F59E0B"]
    assert len(cfg["flush_volumes_matrix"]) == 4 and len(cfg["flush_volumes_vector"]) == 4
    assert cfg["curr_bed_type"] == "Textured PEI Plate"
    assert cfg["wall_generator"] == "arachne" and cfg["wall_loops"] == "4"
    assert cfg["different_settings_to_system"][0] == "wall_generator;wall_loops", "Bambu Studio shows the process as edited"
    warnings = []
    cfg2 = bambu.project_settings("Bambu Lab X1 Carbon 0.4 nozzle", "0.20mm Standard @BBL X1C", ["Bambu PLA Basic @BBL X1C"], ["#10B981"], None, stl, {"wall_lops": "4", "wall_loops": "5"}, warnings=warnings)
    assert cfg2["wall_loops"] == "5"
    assert len(warnings) == 1 and "no setting wall_lops" in warnings[0]
    assert ("Jade White", "#FFFFFF") in bambu.colours("PLA Basic")


@pytest.mark.parametrize("configuration", ["mac-defaults", "configured"])
def test_export_slices_in_bambu_studio(tmp_path, configuration):
    if configuration == "mac-defaults":
        if not MAC_CLI.is_file():
            pytest.skip("Mac Bambu Studio isn't installed")
        config = {"bambu_cli": str(MAC_CLI)}
    else:
        if not CLI.is_file():
            pytest.skip("Bambu CLI isn't configured or installed")
        config = BAMBU_CONFIG
    base = trimesh.creation.box([40, 30, 10])
    cap = trimesh.creation.box([40, 30, 2])
    cap.apply_translation([0, 0, 3])
    lip = trimesh.creation.box([36, 26, 2])
    lip.apply_translation([0, 0, 1])
    paths = {}
    for name, mesh in (("base", base), ("cap", trimesh.boolean.union([cap, lip], engine="manifold"))):
        paths[name] = tmp_path / f"{name}.stl"
        mesh.export(paths[name])
    guide = tmp_path / "probe_assembly.pdf"
    guide.write_bytes(b"%PDF-1.4\n%%EOF\n")
    spec = {
        "root": str(tmp_path),
        "title": "Probe",
        **config,
        "file": str(tmp_path / "export/probe.3mf"),
        "process_settings": {"wall_generator": "arachne", "wall_sequence": "inner-outer-inner wall", "wall_loops": "4", "sparse_infill_pattern": "crosshatch"},
        "attachments": [{"kind": "guide", "path": str(guide)}, {"kind": "bom", "path": str(tmp_path / "missing.pdf")}],
        "parts": [
            {"id": "base", "name": "Base", "stl": str(paths["base"]), "color": "#10b981", "rotate": [0, 0, 0], "captive": [{"object": "mags", "point": [0, 0, 4.4], "axis": [0, 0, 1], "depth": 3.2, "label": "6x3 magnets", "note": "N up"}]},
            {"id": "cap", "name": "Cap", "stl": str(paths["cap"]), "color": "#ec4899"},
        ],
    }
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    out = export3mf(tmp_path / "spec.json", tmp_path / "export")
    assert out["sliced"], out["issues"]
    [plate] = out["plates"]
    assert plate["pauses"] == [{"z": 9.6, "message": "Insert 1 × 6x3 magnets into base, N up", "objects": ["mags"]}]
    assert plate["time_s"] > 0 and plate["grams"] > 0
    # Two colours on one plate: each part keeps its own filament, and the G-code changes between them.
    assert plate["filaments"] == [1, 2] and plate["filament_changes"] > 0
    assert [(f["slot"], f["color"], f["objects"]) for f in out["filaments"]] == [(1, "#10b981", ["base"]), (2, "#ec4899", ["cap"])]
    assert all(f["name"] for f in out["filaments"])
    assert out["attachments"] == ["Auxiliaries/Assembly Guide/probe_assembly.pdf"]
    cap = next(o for o in plate["objects"] if o["id"] == "cap")
    assert cap["auto"] and cap["rotate"] == [180.0, 0.0, 0.0]
    with zipfile.ZipFile(tmp_path / "export/probe.3mf") as z:
        names = set(z.namelist())
        assert {"3D/3dmodel.model", "Metadata/model_settings.config", "Metadata/project_settings.config", "Metadata/custom_gcode_per_layer.xml", "Metadata/plate_1.png", "Metadata/plate_1_small.png"} <= names
        assert '<metadata name="Title">Probe</metadata>' in z.read("3D/3dmodel.model").decode()[:2000]
        assert "Auxiliaries/Assembly Guide/probe_assembly.pdf" in names
        settings = z.read("Metadata/model_settings.config").decode()
        assert settings.count('<metadata key="extruder" value="1"/>') == 1 and settings.count('<metadata key="extruder" value="2"/>') == 1
        cfg = json.loads(z.read("Metadata/project_settings.config"))
        assert (cfg["wall_generator"], cfg["wall_sequence"], cfg["wall_loops"], cfg["sparse_infill_pattern"]) == ("arachne", "inner-outer-inner wall", "4", "crosshatch")


def test_paint_colours_get_slots_after_the_parts_and_share_a_parts_colour():
    parts = [{"id": "lid", "material": "pla", "color": "#F97316", "size": [60, 40, 5]}, {"id": "base", "material": "pla", "color": "#ffffff", "size": [20, 20, 5]}]
    extra = [("pla", "#FFFFFF", "lid"), ("pla", "#000000", "lid"), ("pla", "#000000", "base")]
    slots = assign_slots(parts, None, extra)
    assert [(s["color"], [p["id"] for p in s["parts"]], s["painted"]) for s in slots] == [
        ("#f97316", ["lid"], []),
        ("#ffffff", ["base"], ["lid"]),
        ("#000000", [], ["base", "lid"]),
    ]
    issues = []
    clamped = assign_slots(parts, None, [*extra, ("pla", "#ff0000", "lid"), ("pla", "#00ff00", "lid")], 4, "the A1 mini's AMS", issues=issues)
    assert len(clamped) == 4
    assert [i["code"] for i in issues] == ["ams_slots_clamped"]
    assert issues[0]["severity"] == "warning" and "5 filaments" in issues[0]["message"]


def test_excess_paint_or_base_colours_clamp_with_warning():
    colors = ["#000000", "#ff0000", "#00ff00", "#0000ff", "#ffffff"]
    parts = [{"id": "lid", "material": "pla", "color": colors[0], "size": [10, 10, 5]}]
    extra = [("pla", color, "lid") for color in colors[1:]]
    issues = []
    slots = assign_slots(parts, extra=extra, limit=4, issues=issues)
    assert len(slots) == 4
    assert [i["code"] for i in issues] == ["ams_slots_clamped"]
    assert issues[0]["severity"] == "warning"

    base_parts = [{**parts[0], "id": f"p{i}", "color": color} for i, color in enumerate(colors)]
    issues = []
    slots = assign_slots(base_parts, extra=extra, limit=4, issues=issues)
    assert len(slots) == 4 and all(1 <= p["slot"] <= 4 for p in base_parts)
    assert [i["code"] for i in issues] == ["ams_slots_clamped"]


def test_unsupported_saved_paint_material_falls_back_to_pla_with_warning():
    hooks = [{"objects": {"lid": {"filaments": [{"material": "abs", "color": "#ffffff"}]}}}]
    issues = []
    parts = {"lid": {}}
    resolved = _paints(hooks, parts, {"pla": "PLA"}, "A1 mini", issues=issues)
    assert resolved == [("pla", "#ffffff", "lid")]
    assert parts["lid"]["paint"] == ["#ffffff"]
    assert len(issues) == 1
    assert issues[0]["code"] == "material_fallback" and issues[0]["severity"] == "warning"


def test_the_a1_mini_bed_has_no_excluded_corner_and_names_itself():
    a1m = {"printable_area": ["0x0", "180x0", "180x180", "0x180"], "printable_height": "180", "bed_exclude_area": []}
    bed = bed_from(a1m, "A1 mini")
    assert bed.size == (180.0, 180.0) and bed.height == 180.0 and bed.exclude == []
    warnings = []
    [plate] = plan([part("roof", 200, 40)], bed, warnings=warnings)
    assert plate["objects"][0]["at"] == [90.0, 90.0]
    assert any("A1 mini" in w["message"] for w in warnings)
    [plate] = plan([part("lid", 160, 160)], bed)
    assert plate["objects"][0]["at"] == [90.0, 90.0]


HOOK = '''
import json, re, sys
req = json.loads(sys.stdin.readline())
print(json.dumps({"event": "start", "pid": 1}))
if req["objects"][0]["extras"].get("fail"):
    print(json.dumps({"event": "error", "message": "lid's face set is gone."}))
    sys.exit(1)
path = req["package_dir"] + "/Metadata/model_settings.config"
cfg = open(path).read()
o = req["objects"][0]
cfg = cfg.replace(f'<object id="{o["object_id"]}">', f'<object id="{o["object_id"]}"><metadata key="wall_loops" value="{o["extras"]["walls"]}"/>')
open(path, "w").write(cfg)
json.dump(req, open(sys.argv[1], "w"))
print(json.dumps({"event": "result", "summary": "lid: wall_loops 6.", "warnings": ["a warning"]}))
'''


@needs_bambu
def test_export_hooks_edit_the_package_before_it_is_zipped(tmp_path):
    import sys

    lid = trimesh.creation.box([60, 40, 4])
    lid.apply_translation([100, 0, 2])  # off centre in its own frame: the hook's matrix moves it
    lid.export(tmp_path / "lid.stl")
    (tmp_path / "hook.py").write_text(HOOK)
    seen = tmp_path / "seen.json"

    def spec(extras):
        return {
            "root": str(tmp_path), "title": "Hooked", **BAMBU_CONFIG, "file": str(tmp_path / "export/hooked.3mf"), "slice": False,
            "parts": [{"id": "lid", "name": "Lid", "stl": str(tmp_path / "lid.stl"), "color": "#f97316", "rotate": [0, 0, 0]}],
            "hooks": [{"plugin": "probe", "version": "1.0.0", "dir": str(tmp_path), "command": [sys.executable, str(tmp_path / "hook.py"), str(seen)], "env": {"PROBE": "1"},
                       "objects": {"lid": {**extras, "filaments": [{"color": "#ffffff", "material": "pla"}]}, "gone": {"walls": "9"}}}],
        }  # fmt: skip

    (tmp_path / "spec.json").write_text(json.dumps(spec({"walls": "6"})))
    out = export3mf(tmp_path / "spec.json", tmp_path / "export")
    req = json.loads(seen.read_text())
    [o] = req["objects"]
    assert (o["id"], o["object_id"], o["extruder"], o["extras"]["walls"]) == ("lid", 1, 1, "6")
    # The matrix takes the part's own frame to the 3MF's mesh: centred on the bed origin.
    m = [o["matrix"][i : i + 4] for i in range(0, 16, 4)]
    assert m[0][3] == pytest.approx(-100) and m[2][3] == pytest.approx(0)
    assert req["filaments"] == [{"slot": 1, "material": "pla", "color": "#f97316"}, {"slot": 2, "material": "pla", "color": "#ffffff"}]
    assert req["project"]["dir"] == str(tmp_path) and req["stage"] == "export3mf"
    assert out["extras"] == [{"plugin": "probe", "summary": "lid: wall_loops 6.", "warnings": ["a warning"], "error": None}]
    assert [i["message"] for i in out["issues"] if i["code"] == "extras"] == ["probe: a warning"]
    assert out["filaments"][1]["painted"] == ["lid"] and out["plates"][0]["filaments"] == [1, 2]
    with zipfile.ZipFile(tmp_path / "export/hooked.3mf") as z:
        assert '<metadata key="wall_loops" value="6"/>' in z.read("Metadata/model_settings.config").decode()
        assert len(json.loads(z.read("Metadata/project_settings.config"))["filament_colour"]) == 2

    (tmp_path / "spec.json").write_text(json.dumps(spec({"fail": True})))
    out = export3mf(tmp_path / "spec.json", tmp_path / "export")
    [failed] = [i for i in out["issues"] if i["code"] == "extras_failed"]
    assert failed["severity"] == "warning"
    assert failed["message"] == "probe couldn't write its print extras into the 3MF: lid's face set is gone."
    assert out["file"] == "export/hooked.3mf" and (tmp_path / "export/hooked.3mf").is_file()
    with zipfile.ZipFile(tmp_path / "export/hooked.3mf") as z:
        assert '<metadata key="wall_loops"' not in z.read("Metadata/model_settings.config").decode()


def test_the_prime_tower_goes_in_a_free_corner_of_the_bed():
    from clay_py.export3mf_plates import TOWER, prime_tower

    a1m = bed_from({"printable_area": ["0x0", "180x0", "180x180", "0x180"], "printable_height": "180"}, "A1 mini")
    parts = {"lid": {"size": [70, 40, 5]}, "wide": {"size": [160, 60, 5]}}
    x, y = prime_tower({"objects": [{"id": "lid", "at": [90, 90], "turn_z": 0}]}, parts, a1m)
    assert (x, y) == (9.0, 174 - TOWER + 3), "back left, on the 180 mm bed (Bambu's default y = 220 is off it)"
    # A part across the back: the tower goes to the front, clear of it.
    x, y = prime_tower({"objects": [{"id": "wide", "at": [90, 140], "turn_z": 0}]}, parts, a1m)
    assert y == 9.0
    # The X1C's front-left corner is excluded (the filament cutter), so a front tower goes right.
    x1c = bed_from(X1C)
    x, y = prime_tower({"objects": [{"id": "wide", "at": [128, 200], "turn_z": 0}]}, parts, x1c)
    assert (x, y) == (250 - TOWER + 3, 9.0)


def test_a_plate_with_no_corner_clear_for_its_tower_says_so():
    from clay_py.export3mf import _tower
    from clay_py.export3mf_plates import TOWER, prime_tower

    a1m = bed_from({"printable_area": ["0x0", "180x0", "180x180", "0x180"], "printable_height": "180"}, "A1 mini")
    parts = {"slab": {"size": [160, 160, 5]}}
    plate = {"n": 2, "name": "Slab", "objects": [{"id": "slab", "at": [90, 90], "turn_z": 0}]}
    assert prime_tower(plate, parts, a1m) is None
    issues = []
    assert _tower(plate, parts, a1m, issues) is None, "no corner, even a small one: the file is made with the tower off"
    [issue] = issues
    assert (issue["code"], issue["severity"], issue["objects"]) == ("tower_blocked", "warning", ["slab"])
    assert "without one" in issue["message"] and "Bambu Studio" in issue["message"]
    x, y, side = _tower(plate, parts, a1m)
    assert (x, y, side) == (9.0, 174 - TOWER + 3, TOWER) and len(issues) == 1, "a plate of one colour prints no tower, so nothing to say"


# Hand-made X1C plates of two colours (id, footprint, bed point, colour): on "smaller" only a
# 21 mm tower clears a corner, on "none" no tower does.
CROWDED = {
    "smaller": [("base", [200, 180], [140, 125], "#10b981"), ("cap", [10, 10], [140, 235], "#ec4899")],
    "none": [("left", [100, 205], [85, 145], "#10b981"), ("right", [100, 220], [198, 139], "#ec4899")],
}
# What Bambu Studio's project settings hold before the export changes them.
BAMBU_PROJECT = {"enable_prime_tower": "1", "prime_tower_width": "35", "different_settings_to_system": ["wall_loops", "", ""]}


def _crowded_plate(case):
    parts = {pid: {"id": pid, "name": pid.title(), "size": [w, d, 2], "material": "pla", "color": c} for pid, (w, d), _at, c in CROWDED[case]}
    layout = {"plates": [{"objects": [{"id": pid, "at": at, "turn_z": 0} for pid, _size, at, _c in CROWDED[case]]}]}
    [plate] = plan(list(parts.values()), bed_from(X1C), layout)
    return {**plate, "n": 1, "filaments": [1, 2]}, parts


# @tag spec: "clay.print_flow.errors"
def test_a_crowded_plate_of_two_colours_gets_a_smaller_tower_and_a_warning():
    from clay_py.export3mf import _tower, _write_towers

    plate, parts = _crowded_plate("smaller")
    issues = []
    spot = _tower(plate, parts, bed_from(X1C), issues)
    assert spot == (9.0, 222.0, 31.0), "back left, a 21 mm tower and its 10 mm of brim and depth"
    [issue] = issues
    assert (issue["code"], issue["severity"]) == ("tower_blocked", "warning")
    assert "smaller one" in issue["message"] and "Bambu Studio" in issue["message"]
    project = json.loads(json.dumps(BAMBU_PROJECT))
    _write_towers(project, [plate], [spot], bed_from(X1C))
    assert (project["wipe_tower_x"], project["wipe_tower_y"]) == (["9"], ["222"])
    assert (project["enable_prime_tower"], project["prime_tower_width"]) == ("1", "21")
    assert project["different_settings_to_system"][0] == "prime_tower_width;wall_loops", "Bambu Studio shows the width as edited"


# @tag spec: "clay.print_flow.errors"
def test_a_plate_of_two_colours_with_no_corner_clear_turns_the_tower_off_and_warns():
    from clay_py.export3mf import _tower, _write_towers

    plate, parts = _crowded_plate("none")
    issues = []
    assert _tower(plate, parts, bed_from(X1C), issues) is None
    [issue] = issues
    assert (issue["code"], issue["severity"], issue["objects"]) == ("tower_blocked", "warning", ["left", "right"])
    assert "without one" in issue["message"]
    project = json.loads(json.dumps(BAMBU_PROJECT))
    _write_towers(project, [plate], [None], bed_from(X1C))
    assert (project["enable_prime_tower"], project["prime_tower_width"]) == ("0", "35")
    assert project["different_settings_to_system"][0] == "enable_prime_tower;wall_loops"


def _crowded_spec(tmp_path, case):
    parts = []
    for pid, (w, d), _at, color in CROWDED[case]:
        stl = tmp_path / f"{pid}.stl"
        trimesh.creation.box([w, d, 2]).export(stl)
        parts.append({"id": pid, "name": pid.title(), "stl": str(stl), "color": color, "rotate": [0, 0, 0]})
    spec = {
        "root": str(tmp_path),
        "title": "Crowded",
        **BAMBU_CONFIG,
        "file": str(tmp_path / "export/crowded.3mf"),
        "parts": parts,
        "layout": {"plates": [{"objects": [{"id": pid, "at": at, "turn_z": 0} for pid, _size, at, _c in CROWDED[case]]}]},
    }
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    return tmp_path / "spec.json"


def _project_settings(file):
    with zipfile.ZipFile(file) as z:
        return json.loads(z.read("Metadata/project_settings.config"))


def _sliced_with_a_tower_warning(out, said):
    assert out["sliced"], out["issues"]
    [issue] = [i for i in out["issues"] if i["code"] == "tower_blocked"]
    assert issue["severity"] == "warning" and said in issue["message"]
    assert [i for i in out["issues"] if i["severity"] == "error"] == [], "a prime tower never blocks printing"


# @tag spec: "clay.print_flow.errors"
@needs_bambu
def test_a_crowded_plate_of_two_colours_exports_and_slices_with_a_smaller_tower(tmp_path):
    out = export3mf(_crowded_spec(tmp_path, "smaller"), tmp_path / "export")
    _sliced_with_a_tower_warning(out, "smaller one")
    project = _project_settings(tmp_path / "export/crowded.3mf")
    assert project["enable_prime_tower"] == "1"
    assert 15 <= int(project["prime_tower_width"]) < 35, "the mesh's own outline decides the exact width"


# @tag spec: "clay.print_flow.errors"
@needs_bambu
def test_a_plate_of_two_colours_with_no_corner_clear_exports_and_slices_without_a_tower(tmp_path):
    out = export3mf(_crowded_spec(tmp_path, "none"), tmp_path / "export")
    _sliced_with_a_tower_warning(out, "without one")
    assert _project_settings(tmp_path / "export/crowded.3mf")["enable_prime_tower"] == "0"


# @tag spec: "clay.print_flow.errors"
@needs_bambu
def test_a_tower_bambu_still_finds_on_a_part_is_turned_off_and_the_plate_sliced_again(tmp_path, monkeypatch):
    import clay_py.export3mf as export

    real, seen = export.slice_all, []

    # Bambu's refusal is stubbed once: Clay's smaller tower clears the part, so the real CLI slices it.
    def slice_all(bambu, file, plates):
        seen.append(_project_settings(file)["enable_prime_tower"])
        if len(seen) == 1:
            return {"ok": False, "plates": {}, "log": "WipeTower: the prime tower overlaps an object", "code": 1}
        return real(bambu, file, plates)

    monkeypatch.setattr(export, "slice_all", slice_all)
    out = export3mf(_crowded_spec(tmp_path, "smaller"), tmp_path / "export")
    assert seen == ["1", "0"], "the second slice reads the rewritten file, tower off"
    _sliced_with_a_tower_warning(out, "without one")
    assert _project_settings(tmp_path / "export/crowded.3mf")["enable_prime_tower"] == "0"


def test_print_extras_settings_turn_supports_on_or_off():
    from clay_py.export3mf import _support

    over = {"id": "adapter", "candidate": {"overhang_area_mm2": 40.0}}
    flat = {"id": "plate", "candidate": {"overhang_area_mm2": 0.0}}
    hooks = [{"plugin": "print_extras", "objects": {"adapter": {"settings": {"enable_support": "0"}}, "plate": {"settings": {"enable_support": "1"}}}}]

    assert _support(over, []) and not _support(flat, [])
    assert not _support(over, hooks) and _support(flat, hooks)
    assert _support(over, [{"plugin": "other", "objects": {"adapter": {"settings": {"enable_support": "0"}}}}])
