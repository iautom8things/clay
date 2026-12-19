"""split: pieces fit, are closed, keep the volume, and their dowel holes line up."""

import hashlib
import importlib.util
import json
import math
import os

import manifold3d as mf
import numpy as np
import pytest
import trimesh

import clay_plugin as cp
import splitter as sp

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
spec = importlib.util.spec_from_file_location("split_main", os.path.join(HERE, "..", "main.py"))
split_main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(split_main)

PRINTERS = {
    "x1c": {"id": "x1c", "title": "Bambu Lab X1C", "bed": [256, 256, 250], "usable": [244, 244, 250]},
    "a1mini": {"id": "a1mini", "title": "Bambu Lab A1 mini", "bed": [180, 180, 180], "usable": [168, 168, 180]},
}
DEFAULTS = {"printer": "x1c", "margin": 2, "cuts": [], "connector": "dowel", "dowel": "auto", "per_cut": 0, "fit": "press"}
FIT = {"press": 0.05, "slip": 0.2, "free": 0.4, "hole": 0.0, "slop": 0.15, "source": "default"}


def export(m: mf.Manifold, path) -> str:
    sp.to_trimesh(m).export(path)
    return str(path)


def shelf() -> mf.Manifold:
    """300 x 80 x 40 with a pocket near one end and two 3.5 mm screw holes."""
    bar = mf.Manifold.cube((300, 80, 40))
    pocket = mf.Manifold.cube((60, 40, 30)).translate((200, 20, 12))
    holes = [mf.Manifold.cylinder(50, 1.75, circular_segments=32).translate((x, 40, -5)) for x in (30, 270)]
    return bar - pocket - holes[0] - holes[1]


def screws():
    """Two M3 screws, heads on the top face, as Clay passes hardware to a plugin."""
    copies = []
    for x in (30, 270):
        m = np.eye(4)
        m[:3, 3] = (x, 40, 40)
        copies.append(m.ravel().tolist())
    return [{"id": "shelf_screws", "item": "m3_shcs", "length": 30, "feature": "clearance", "copies": copies}]


def run(tmp_path, stl, printer="x1c", hardware=(), joints=(), mode="run", print_=None, host_context=None, **params):
    out = tmp_path / "out"
    out.mkdir(parents=True, exist_ok=True)
    for f in out.iterdir():
        f.unlink()
    req = {
        "api_version": 1,
        "plugin": {"id": "split", "version": "1.0.0", "dir": os.path.join(REPO, "plugins", "split")},
        "mode": mode,
        "inputs": {"object": {"id": "shelf", "name": "Shelf", "role": "part", "stl": stl, "print": print_ or {},
                              "material": "pla", "hardware": list(hardware), "joints": list(joints)}},
        "params": {**DEFAULTS, "printer": printer, **params},
        "out_dir": str(out),
        "work_dir": str(tmp_path),
        "context": {"printer": PRINTERS[printer], "fit": FIT,
                    "catalog": os.path.join(REPO, "priv", "hardware", "index.json")},
    }
    if host_context:
        host_context(req)
    result = split_main.main(req)
    pieces = [trimesh.load(out / o["file"], force="mesh") for o in result["outputs"] if o["type"] == "mesh"]
    return result, pieces


def fits(mesh, printer, rotate):
    box = sp.room(PRINTERS[printer], 2)
    return bool(sp.fit_poses(np.asarray(mesh.vertices), box, [rotate]))


def check_solid(pieces):
    for p in pieces:
        assert p.is_watertight and p.volume > 0
        m = sp.to_manifold(p)
        assert m.status() == mf.Error.NoError


_TINY_PNG = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82"


def _stub_plan_png(monkeypatch):
    """Write a valid tiny PNG for tests that do not check OpenSCAD plan rendering."""
    from pathlib import Path

    monkeypatch.setattr(split_main.cc, "draw_plan", lambda _o, _d, filename, _s: Path(filename).write_bytes(_TINY_PNG))
    monkeypatch.setattr(split_main.picture, "draw", lambda _m, _f, _c, _p, _i, _w, out: Path(out).write_bytes(_TINY_PNG) and out)


@pytest.fixture(scope="module")
def shelf_stl(tmp_path_factory):
    return export(shelf(), tmp_path_factory.mktemp("shelf") / "shelf.stl")


@pytest.fixture(scope="module")
def neck24_plans(connector_figures, tmp_path_factory):
    """Shared baseline neck24 plans for snap and press (avoids re-running develop+orient per test)."""
    source = str(connector_figures / "neck24.stl")
    orig_draw = split_main.cc.draw_plan
    split_main.cc.draw_plan = lambda _o, _d, filename, _s: open(filename, "wb").write(_TINY_PNG)
    try:
        plans = {}
        for kind in ("snap", "press"):
            d = tmp_path_factory.mktemp(f"neck24-plan-{kind}")
            plans[kind], _ = run(d, source, mode="plan", cuts=[{"axis": "z", "at": 111}],
                                 joint=kind, connector="none", allow_exterior_changes=True)
        return plans
    finally:
        split_main.cc.draw_plan = orig_draw


@pytest.mark.parametrize("kind", [None, "glue", "none", "snap", "press"])
def test_actual_plane_planning_retains_final_bytes_and_legacy_request(connector_figures, tmp_path, monkeypatch, kind):
    from pathlib import Path
    from clay_py import cut_candidate

    _stub_plan_png(monkeypatch)
    params = {"cuts": [{"axis": "z", "at": 111}], "connector": "none", "allow_exterior_changes": True}
    if kind is not None:
        params["joint"] = kind
    result, _ = run(tmp_path, str(connector_figures / "neck24.stl"), mode="plan", **params)
    descriptor = result["candidate"]
    folder = Path(descriptor["dir"])
    saved = json.loads((folder / "bundle.json").read_bytes())
    assert descriptor["capture_status"] == "unavailable"
    assert set(saved["capture"]["required"]) == set(cut_candidate.REQUIRED_CAPTURE)
    assert set(cut_candidate.REQUIRED_CAPTURE) <= saved["capture"]["items"].keys()
    assert saved["record"]["effective"]["params"]["joint"] == (kind or "legacy")
    assert ("joint" in saved["record"]["submitted"]["params"]) == (kind is not None)
    assert saved["record"]["geometry"]["caps"]
    assert saved["record"]["geometry"]["planes"] == [{"normal": [0.0, 0.0, 1.0], "at": 111.0}]
    for item in descriptor["assets"]:
        assert hashlib.sha256((folder / item["file"]).read_bytes()).hexdigest() == item["sha256"]
        if item["file"].startswith("outputs/"):
            assert (folder / item["file"]).read_bytes() == (tmp_path / "out" / Path(item["file"]).name).read_bytes()
    if kind in ("snap", "press"):
        data = saved["record"]["result"]["data"]["connector_development"]
        assert not data["ready"] and not data["production_apply"] and not data["complete"]
        patches = saved["record"]["geometry"]["exterior_patches"]["connections"]
        assert patches and all(patch["host_construction"] == "subtraction_only" for patch in patches)
        if kind == "press":
            assert all(patch["removed"]["empty"] for patch in patches)
    assert_reference_relations(saved, kind)
    for path in (tmp_path / "out").iterdir():
        path.unlink()
    assert cut_candidate.lookup(folder.parent, descriptor["id"])["bundle_valid"]


def assert_reference_relations(saved, kind):
    """Each Snap key latches into each of its hosts by record reference; nothing else relates."""
    refs = {item["ref"] for item in saved["record"]["outputs"] if item["ref"]}
    for connection in saved["record"]["connections"]:
        relations = connection["relations"]
        if kind != "snap":
            assert relations == []
            continue
        assert [relation["b"] for relation in relations] == connection["hosts"]
        for relation in relations:
            assert relation["type"] == "snap"
            assert relation["a"] == relation["flex"]["body"] == connection["connector"]
            assert relation["flex"]["repeat"] is False and relation["purpose"]
            assert {relation["a"], relation["b"]} <= refs


def solid_at(mesh: trimesh.Trimesh, point, half=0.15) -> bool:
    cube = mf.Manifold.cube((2 * half,) * 3, True).translate(tuple(point))
    return (sp.to_manifold(mesh) ^ cube).volume() > 1e-6


@pytest.fixture(scope="module")
def connector_figures(tmp_path_factory):
    spec = importlib.util.spec_from_file_location("plane_connector_figures", os.path.join(REPO, "test/fixtures/cut_connectors/figures.py"))
    figures = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(figures)
    folder = tmp_path_factory.mktemp("plane-connector-figure")
    for diameter in (24, 8):
        export(figures.neck(diameter), folder / f"neck{diameter}.stl")
    return folder


@pytest.mark.parametrize("kind,bound", [("snap", False), ("snap", True), ("press", True)])
def test_real_plane_plan_builds_useful_full_hosts_and_separate_connector(connector_figures, tmp_path, kind, bound):
    from clay_py import orient
    source = str(connector_figures / "neck24.stl")
    ctx_spec = importlib.util.spec_from_file_location("plane_context_fixture", os.path.join(REPO, "test/fixtures/cut_connectors/context.py"))
    context = importlib.util.module_from_spec(ctx_spec)
    ctx_spec.loader.exec_module(context)
    result, meshes = run(tmp_path, source, mode="plan", cuts=[{"axis": "z", "at": 111}],
                         joint=kind, connector="none", allow_exterior_changes=True, host_context=context.bind if bound else None)
    check_solid(meshes)
    assert len(meshes) == 3 and "place" not in result
    assert result["outputs"][2]["name"] == "connector"
    data = result["data"]["connector_development"]
    assert data["context"]["status"] == ("bound" if bound else "unbound")
    assert data["profile_load"]["status"] == "unavailable"
    assert data["profile_load"]["reasons"][0]["field"] == ("qualified_processes" if bound else "context")
    assert not data["context"]["complete"] and not data["complete"]
    with open(source, "rb") as source_file:
        assert data["source_sha256"] == hashlib.sha256(source_file.read()).hexdigest()
    assert data["geometry_complete"] and not data["ready"] and not data["production_apply"]
    row = data["connections"][0]
    assert row["registration"]["point"][2] == pytest.approx(111)
    assert row["actual_cap"]["max_residual_mm"] <= 1e-5
    assert row["checks"]["stock_missing_mm3"] <= 1e-5
    assert row["checks"]["residual_stock_missing_mm3"] <= 1e-5
    frame = np.array(row["registration"]["frame"])
    assert orient.rotation(result["outputs"][2]["print"]["rotate"]) @ frame[:, 2] == pytest.approx([0, 0, 1], abs=2e-4)
    assert row["checks"]["removed_total_mm3"] > 0
    if kind == "snap":
        assert row["checks"]["buried_exterior_mm3"] <= 1e-5
        assert row["witness"]["clearance_pass"] and not row["witness"]["complete"]
    else:
        assert row["checks"]["seated_key_host_overlap_mm3"] > 0
        witness = row["witness"]
        assert witness["core_clearance_pass"] and not witness["complete"]
        assert [branch["retained_host"] for branch in witness["retained_host_branches"]] == row["hosts"]
        assert witness["undeformed_rib_controls_mm3"]["seated"][str(row["hosts"][0])] > 1
        assert witness["extraction_n"] is None and witness["fracture_remnant_recovery"] is None
    assert (tmp_path / "out/plan.png").is_file()
    for artifact in row["artifacts"].values():
        assert hashlib.sha256((tmp_path / "out" / artifact["file"]).read_bytes()).hexdigest() == artifact["sha256"]


@pytest.mark.parametrize("case", ["snapshot_bytes", "source_bytes", "neighbor_bytes", "identity", "input_transform",
                                  "singular_copy", "nonfinite_copy", "missing_copy", "participant_removed", "setup", "missing", "failed"])
def test_real_plane_refuses_invalid_context_before_outputs(connector_figures, tmp_path, case):
    ctx_spec = importlib.util.spec_from_file_location("plane_invalid_context", os.path.join(REPO, "test/fixtures/cut_connectors/context.py"))
    context = importlib.util.module_from_spec(ctx_spec)
    ctx_spec.loader.exec_module(context)
    with pytest.raises(cp.UserError, match="[Cc]ut context"):
        run(tmp_path, str(connector_figures / "neck24.stl"), mode="plan", cuts=[{"axis": "z", "at": 111}],
            joint="press", connector="none", host_context=lambda req: context.corrupt(req, case))
    assert list((tmp_path / "out").iterdir()) == []


def test_real_plane_none_is_distinct_from_legacy_connector_none(connector_figures, tmp_path):
    source = str(connector_figures / "neck24.stl")
    cuts = [{"axis": "z", "at": 111}]
    legacy, _ = run(tmp_path, source, cuts=cuts, connector="none")
    assert legacy["place"]["joints"] and legacy["place"]["joints"][0]["type"] == "glue"
    explicit, meshes = run(tmp_path, source, cuts=cuts, connector="none", joint="none")
    assert explicit["place"]["joints"] == [] and len(meshes) == 2
    assert "No connector or retention" in explicit["summary"]
    glue, _ = run(tmp_path, source, cuts=cuts, connector="none", joint="glue")
    assert glue["place"]["joints"][0]["type"] == "glue"


@pytest.mark.parametrize("connector", ["dowel", "pin", "dovetail", "puzzle", "none"])
def test_manifest_glue_default_keeps_omitted_joint_geometry_and_relations(shelf_stl, tmp_path, connector):
    legacy, pieces = run(tmp_path, shelf_stl, cuts=[{"axis": "x", "at": 150}], connector=connector)
    explicit, default_pieces = run(tmp_path, shelf_stl, cuts=[{"axis": "x", "at": 150}], connector=connector, joint="glue")
    assert legacy["place"] == explicit["place"]
    assert any(j["type"] == "glue" for j in legacy["place"]["joints"])
    assert legacy["outputs"] == explicit["outputs"]
    for before, after in zip(pieces, default_pieces, strict=True):
        assert before.vertices == pytest.approx(after.vertices)
        assert np.array_equal(before.faces, after.faces)


def test_real_plane_refuses_unreleased_apply_conflicts_and_exterior_off(connector_figures, tmp_path):
    source = str(connector_figures / "neck24.stl")
    cuts = [{"axis": "z", "at": 111}]
    for kind in ("snap", "press"):
        with pytest.raises(cp.UserError, match="not a released profile"):
            run(tmp_path, source, cuts=cuts, connector="none", joint=kind)
    with pytest.raises(cp.UserError, match="conflicts"):
        run(tmp_path, source, mode="plan", cuts=cuts, joint="snap")
    with pytest.raises(cp.UserError, match="OFF"):
        run(tmp_path, source, mode="plan", cuts=cuts, connector="none", joint="snap")


@pytest.mark.parametrize("kind", ["snap", "press"])
def test_real_plane_fixed_neck8_refuses_without_relocation(connector_figures, tmp_path, kind):
    with pytest.raises(cp.UserError, match="finite pool"):
        run(tmp_path, str(connector_figures / "neck8.stl"), mode="plan", cuts=[{"axis": "z", "at": 111}],
            joint=kind, connector="none", allow_exterior_changes=True)


def u_shaped(right_width=70):
    from clay_py import cut_connectors as cc

    hosts = [cc.box([-80, -20, -25], [-10, 20, 0]), cc.box([-80, -20, 0], [80, 20, 25]),
             cc.box([10, -20, -25], [10 + right_width, 20, 0])]
    return hosts


def test_real_plane_two_contacts_bore_the_named_pairs_and_clear_every_rigid_core(tmp_path):
    from clay_py import cut_connectors as cc

    original = u_shaped()
    source = export(cc.union(*original), tmp_path / "two-contact.stl")
    result, meshes = run(tmp_path, source, mode="plan", cuts=[{"axis": "z", "at": 0}], joint="press", connector="none")
    check_solid(meshes)
    data = result["data"]["connector_development"]
    assert data["geometry_complete"] and not data["ready"] and not data["production_apply"]
    assert len(data["connections"]) == 2 and len(meshes) == 5
    hosts = [sp.to_manifold(mesh) for mesh in meshes[:3]]
    assert [sorted(row["hosts"]) for row in data["connections"]] == [[0, 1], [1, 2]]
    for i, row in enumerate(data["connections"]):
        point = row["registration"]["point"]
        assert (-80 < point[0] < -10) if i == 0 else (10 < point[0] < 80)
        frame = np.asarray(row["registration"]["frame"])
        rigid_core = cc.box([-12, -2.2, -1.2], [12, 2.2, 1.2]).transform(frame)
        assert all((rigid_core ^ host).volume() <= 1e-5 for host in hosts)
        stock = cc.box([-14.5, -3.6, -2.6], [14.5, 3.6, 2.6]).transform(frame)
        original_pair = cc.union(*(original[h] for h in row["hosts"]))
        assert (stock - original_pair).volume() <= 1e-5
        key = sp.to_manifold(meshes[3 + i])
        for h, host in enumerate(hosts):
            overlap = (key ^ host).volume()
            if h in row["hosts"]:
                assert overlap > 1
                assert original[h].volume() - host.volume() > 100
            else:
                assert overlap <= 1e-5
        assert row["checks"]["paired_stock_missing_mm3"] <= 1e-5
        assert row["checks"]["rigid_core_host_overlap_mm3"] <= 1e-5
        assert row["checks"]["unrelated_key_host_overlap_mm3"] <= 1e-5
        assert row["checks"]["unauthorized_press_interference_mm3"] <= 1e-5
        assert all(volume > 100 for volume in row["checks"]["bore_removed_by_host_mm3"].values())
        assert row["paired_footprint_area_mm2"] == pytest.approx(70 * 40)
    assert data["search"]["centers"] <= 64 and data["search"]["exact_checks"] <= 12
    assert "place" not in result


def test_real_plane_mixed_contacts_refuse_whole_result_before_any_output(tmp_path):
    from clay_py import cut_connectors as cc

    source = export(cc.union(*u_shaped(right_width=4)), tmp_path / "mixed-contact.stl")
    with pytest.raises(cp.UserError) as error:
        run(tmp_path, source, mode="plan", cuts=[{"axis": "z", "at": 0}], joint="press", connector="none")
    cause = error.value.__cause__
    data = cause.data["assessment"]
    assert not data["geometry_complete"] and not data["ready"] and not data["production_apply"]
    assert data["connections"][0]["status"] == "geometry_generated"
    assert data["connections"][1]["status"] in ("no_candidate_in_finite_pool", "exact_placement_failed", "budget_exhausted")
    assert list((tmp_path / "out").iterdir()) == []


def test_real_plane_returned_host_blocks_press_motion_before_any_output(tmp_path):
    from clay_py import cut_connectors as cc

    # This separate returned host clears every seated core and the closed
    # hosts. It obstructs the upper host's required +pull separation path.
    obstacle = cc.box([-42, -1, 35], [-40, 1, 36])
    source = export(cc.union(*u_shaped(), obstacle), tmp_path / "blocked-press-path.stl")
    with pytest.raises(cp.UserError) as error:
        run(tmp_path, source, mode="plan", cuts=[{"axis": "z", "at": 0}], joint="press", connector="none")
    data = error.value.__cause__.data["assessment"]
    assert not data["geometry_complete"] and not data["ready"] and not data["production_apply"]
    failures = [failure for row in data["connections"] for failure in row["failures"]]
    assert failures and data["search"]["witnesses"] <= 3 and data["search"]["exact_checks"] <= 12
    for failure in failures:
        assert failure["checks"]["rigid_core_host_overlap_mm3"] <= cc.VOLUME_TOL
        assert failure["checks"]["host_host_overlap_mm3"] <= cc.VOLUME_TOL
        witness = failure["witness"]
        assert not witness["core_clearance_pass"] and not witness["complete"]
        overlaps = witness["core_overlaps_mm3"]["complete_second_host_closure_and_separation"]
        assert max(overlaps.values()) == pytest.approx(4)
        assert any(int(host) not in data["connections"][0]["hosts"] for host, value in overlaps.items() if value > 1)
    assert list((tmp_path / "out").iterdir()) == []


def test_shelf_for_the_a1_mini_fits_and_keeps_its_volume(tmp_path):
    part = shelf()
    stl = export(part, tmp_path / "shelf.stl")
    result, pieces = run(tmp_path, stl, "a1mini", hardware=screws())
    assert len(pieces) == 2
    check_solid(pieces)
    for p, o in zip(pieces, result["outputs"]):
        assert fits(p, "a1mini", o["print"]["rotate"])
        assert max(p.extents) <= 168

    hw = result["place"]["hardware"]
    assert {h["item"] for h in hw} == {"dowel_6"} and len(hw) >= 2
    r = (6.05 / 2)
    depth = 30 / 2 + 0.5
    lo, hi = math.pi * r * r * 2 * depth * 0.97, (math.pi + 1) * r * r * 2 * depth
    lost = part.volume() - sum(p.volume for p in pieces)
    assert len(hw) * lo <= lost <= len(hw) * hi

    # The screw copies decide piece 1, and the dowels stay clear of the pocket and the screws.
    assert result["outputs"][0]["file"] == "piece_1.stl"
    for h in hw:
        x, y, z = h["transform"]["translate"]
        assert not (200 - 5 < x < 260 + 5 and 20 - 5 < y < 60 + 5 and z > 12 - 5)
        assert all(math.dist((x, y), (sx, 40)) > 8 for sx in (30, 270))
    glue = [j for j in result["place"]["joints"] if j["type"] == "glue"]
    assert len(glue) == 1 and glue[0]["a"] == "@piece_2" and glue[0]["b"] == "@piece_1"
    assert glue[0]["purpose"].startswith("Two 6 x 30 mm dowels, glued, join shelf_2 to shelf across the cut at x = ")
    # each dowel is pressed into piece b, so the check sees what holds it
    seats = [j for j in result["place"]["joints"] if j["type"] == "press"]
    assert sorted(j["a"] for j in seats) == sorted(f"@{h['id']}" for h in hw)
    assert all(j["b"] == "@piece_1" and j["axis"] == [0, 0, 1] for j in seats)


def test_dowel_holes_line_up_across_the_cut(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    result, pieces = run(tmp_path, stl, "a1mini")
    for h in result["place"]["hardware"]:
        frame = np.eye(4)
        frame[:3, :3] = __import__("clay_py.orient", fromlist=["rotation"]).rotation(h["transform"]["rotate"])
        frame[:3, 3] = h["transform"]["translate"]
        axis, x_dir = frame[:3, 2], frame[:3, 0]
        origin = frame[:3, 3]
        a, b = (int(k.split("_")[1]) - 1 for k in h["holes"])
        for z in (-12, -4, 4, 12):
            p = origin + z * axis
            # the hole is empty in both pieces along the whole dowel, and plastic surrounds it
            assert not solid_at(pieces[a], p) and not solid_at(pieces[b], p)
            ring = p + (6.05 / 2 + 1.0) * x_dir
            assert solid_at(pieces[a], ring) or solid_at(pieces[b], ring)


def test_determinism(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    first, _ = run(tmp_path, stl, "a1mini", hardware=screws())
    one = [hashlib.sha256((tmp_path / "out" / o["file"]).read_bytes()).hexdigest() for o in first["outputs"]]
    second, _ = run(tmp_path, stl, "a1mini", hardware=screws())
    two = [hashlib.sha256((tmp_path / "out" / o["file"]).read_bytes()).hexdigest() for o in second["outputs"]]
    assert one == two
    assert json.dumps(first, sort_keys=True) == json.dumps(second, sort_keys=True)


def test_explicit_cuts_are_honoured_and_dovetails_interlock(tmp_path):
    part = mf.Manifold.cube((200, 60, 30))
    stl = export(part, tmp_path / "beam.stl")
    result, pieces = run(tmp_path, stl, "x1c", cuts=[{"axis": "x", "at": 120, "point": [], "normal": []}], connector="dovetail")
    assert len(pieces) == 2
    check_solid(pieces)
    xs = sorted((p.bounds[0][0], p.bounds[1][0]) for p in pieces)
    # one piece carries the keys past x = 120, the other has the sockets
    assert xs[0][0] == pytest.approx(0) and xs[1][1] == pytest.approx(200)
    assert xs[0][1] > 120 or xs[1][0] < 120
    assert sum(p.volume for p in pieces) <= part.volume() + 1e-3
    assert sum(p.volume for p in pieces) >= 0.99 * part.volume()
    joint = result["place"]["joints"][0]
    assert joint["type"] == "glue" and "dovetail key" in joint["purpose"] and "x = 120" in joint["purpose"]
    assert result["place"]["hardware"] == []


def test_a_dovetail_too_wide_for_a_narrow_bar_is_glued_instead_of_cutting_slivers_off(tmp_path):
    stl = export(mf.Manifold.cube((300, 8, 8)), tmp_path / "rod.stl")
    result, pieces = run(tmp_path, stl, "a1mini", connector="dovetail")
    check_solid(pieces)
    assert [len(p.split(only_watertight=False)) for p in pieces] == [1, 1]
    assert any("No dovetail key fits" in w for w in result["warnings"])


def test_a_plate_becomes_tiles_with_jigsaw_tabs(tmp_path):
    part = mf.Manifold.cube((400, 300, 5))
    stl = export(part, tmp_path / "plate.stl")
    result, pieces = run(tmp_path, stl, "a1mini", connector="puzzle")
    assert len(pieces) == 6
    check_solid(pieces)
    for p, o in zip(pieces, result["outputs"]):
        assert fits(p, "a1mini", o["print"]["rotate"])
        assert p.extents[2] == pytest.approx(5)  # tabs stay in the plate's thickness
    assert sum(p.volume for p in pieces) >= 0.98 * part.volume()
    assert all(j["type"] == "glue" for j in result["place"]["joints"])
    # every tile is joined: five joints at least make a tree over six tiles
    joined = {j["a"] for j in result["place"]["joints"]}
    assert joined == {f"@piece_{k}" for k in range(2, 7)}


def test_thin_plate_with_dowels_falls_back_to_filament_pins(tmp_path):
    part = mf.Manifold.cube((300, 60, 8))
    stl = export(part, tmp_path / "strip.stl")
    result, pieces = run(tmp_path, stl, "a1mini")
    items = {h["item"] for h in result["place"]["hardware"]}
    assert items == {"filament_pin"}
    assert any("filament pins" in w for w in result["warnings"])


def test_plan_places_nothing_and_draws_the_cut(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    result, pieces = run(tmp_path, stl, "a1mini", mode="plan")
    assert "place" not in result and len(pieces) == 2
    assert result["outputs"][-1] == {"name": "plan", "type": "image", "file": "plan.png"}
    assert (tmp_path / "out" / "plan.png").stat().st_size > 10_000


def test_open_mesh_and_a_part_that_fits_are_refused(tmp_path):
    box = trimesh.creation.box((300, 20, 20))
    box.update_faces(np.arange(len(box.faces)) != 0)
    stl = str(tmp_path / "open.stl")
    box.export(stl)
    with pytest.raises(cp.UserError, match="isn't closed: run repair first"):
        run(tmp_path, stl, "a1mini")
    small = export(mf.Manifold.cube((100, 50, 20)), tmp_path / "small.stl")
    with pytest.raises(cp.UserError, match="already fits the A1 mini"):
        run(tmp_path, small, "a1mini")


def test_joints_follow_their_hardware_to_its_piece(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    hw = [{"id": "left", "item": "m3_shcs", "length": 30, "feature": "clearance", "copies": [screws()[0]["copies"][0]]},
          {"id": "right", "item": "m3_shcs", "length": 30, "feature": "clearance", "copies": [screws()[0]["copies"][1]]},
          {"id": "right2", "item": "m3_shcs", "length": 30, "feature": "clearance", "copies": [screws()[0]["copies"][1]]}]
    joints = [{"id": "wall_fix", "type": "screw", "a": "shelf", "b": "wall", "hardware": ["left"]},
              {"id": "lamp_fix", "type": "screw", "a": "lamp", "b": "shelf", "hardware": ["right"]}]
    result, _ = run(tmp_path, stl, "a1mini", hardware=hw, joints=joints)
    # right and right2 sit in the far piece, so it holds most copies and is piece 1
    assert result["place"]["repoint"] == {"wall_fix": {"a": "@piece_2"}}


def test_a_rerun_ignores_the_dowels_it_replaces_and_pieces_lie_flat(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    first, _ = run(tmp_path, stl, "a1mini")
    old = [{"id": h["id"], "item": h["item"], "length": h["length"], "feature": "press",
            "copies": [_frame(h["transform"]["translate"], h["transform"]["rotate"])]} for h in first["place"]["hardware"]]
    again, pieces = run(tmp_path, stl, "a1mini", hardware=old)
    assert again["data"]["cuts"] == first["data"]["cuts"]
    # 300 mm makes two pieces either way, so both lie flat: neither is longer than the bed
    assert all(max(p.extents) <= 164 for p in pieces)


def _frame(t, r):
    from clay_py import orient

    m = np.eye(4)
    m[:3, :3] = orient.rotation(r)
    m[:3, 3] = t
    return m.ravel().tolist()


def test_pieces_keep_the_orientation_their_teardrop_holes_were_cut_for(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    # printed as modelled the screw holes are vertical, round: the pieces are free to turn
    flat, _ = run(tmp_path, stl, "a1mini", hardware=screws())
    assert [o["print"]["rotate"] for o in flat["outputs"]] == [[0.0, 0.0, 0.0]] * 2
    # stood on its end the holes were cut as teardrops for that: both pieces stand
    stood, _ = run(tmp_path, stl, "a1mini", hardware=screws(), print_={"rotate": [0, 90, 0]})
    from clay_py import orient

    downs = [orient.rotation(o["print"]["rotate"]).T @ [0, 0, -1] for o in stood["outputs"]]
    assert all(abs(d @ [1, 0, 0]) > 0.99 for d in downs)


def _in_process_cut_witness(development, context, outputs, out_dir, deadline):
    from clay_py.mechanics_world import pack_bodies, unpack_bodies

    final_spec, bodies, evidence = split_main.cc._world_inputs(development, context, outputs, out_dir)
    jobs = split_main.cc._world_jobs(final_spec, bodies)
    packed = pack_bodies(bodies)
    restored = unpack_bodies(packed)
    transport = [{"id": p["id"], "accuracy": p["accuracy"], "dtype": str(p["vertices"].dtype)} for p in packed]
    answer = {
        "evidence": evidence, "stages": len(jobs), "transport": transport,
        "checks": [split_main.cc.evaluate_world_stage(final_spec, restored, job, deadline) for job in jobs],
        "workers": 1, "worker_pids": [os.getpid()], "launcher_pid": os.getpid(),
        "lifetime_guard_pid": os.getpid(), "start_method": "forkserver", "initializer": "_work_init",
    }
    if development.assessment is not None:
        answer["assessment"] = split_main.cc.assess_final_bodies(final_spec, restored, development.assessment, deadline)
    return answer


@pytest.mark.parametrize("kind,heavy", [("snap", False), ("press", True)])
def test_real_plane_main_reports_analytic_profile_load_after_final_rotations(connector_figures, tmp_path, monkeypatch, kind, heavy):
    """Only development generation is synthetic. Matcher, load and orientations are real."""
    from clay_py import mechanics_pool

    _stub_plan_png(monkeypatch)
    monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", _in_process_cut_witness)
    module_spec = importlib.util.spec_from_file_location("plane_analytic_load", os.path.join(REPO, "test/fixtures/cut_connectors/profile_load.py"))
    analytic = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(analytic)
    fixture = analytic.Fixture(tmp_path / "profile", kind=kind, heavy=heavy)
    monkeypatch.setattr(split_main.cc, "PROFILE_FILE", fixture.file)
    monkeypatch.setattr(split_main.cc, "develop", fixture.development)
    source = str(connector_figures / "neck24.stl")
    result, _ = run(tmp_path, source, mode="plan", joint=kind, connector="none", cuts=[{"axis": "z", "at": 111}],
                    allow_exterior_changes=True, host_context=fixture.bind)
    assessment = result["data"]["connector_development"]["profile_load"]
    assert assessment["status"] == ("refused" if heavy else "passed"), assessment
    expected = analytic.HEAVY if heavy else analytic.LIGHT
    assert all((d["force_n"], d["moment_nm"]) == pytest.approx(expected, abs=1e-10) for d in assessment["load"]["demands"])
    assert assessment["print_rotations"]["hosts"] == [o["print"]["rotate"] for o in result["outputs"][:2]]
    assert assessment["print_rotations"]["connectors"] == [result["outputs"][2]["print"]["rotate"]]
    assert result["outputs"][2]["print"]["material"] == analytic.PRODUCT
    assert not assessment["complete"] and not assessment["ready"] and not assessment["production_apply"]
    json.dumps(result, allow_nan=False)
    (tmp_path / "analytic-profile-load.json").write_text(json.dumps({"plugin": "split", "synthetic_generation_fixture": True,
        "assessment": assessment, "final_print_records": [o["print"] for o in result["outputs"][:3]]}, indent=2))
    fixture.row["orientations"]["hosts"][0]["rotations_deg"] = [[17, 23, 31]]
    fixture.save()
    result, _ = run(tmp_path, source, mode="plan", joint=kind, connector="none", cuts=[{"axis": "z", "at": 111}],
                    allow_exterior_changes=True, host_context=fixture.bind)
    failed = result["data"]["connector_development"]["profile_load"]
    assert failed["status"] == "unavailable" and failed["reasons"][0]["field"] == "hosts.0.rotate"


def test_real_plane_main_refuses_nonfinite_nested_capacity_data(connector_figures, tmp_path, monkeypatch):
    """Development generation is synthetic; matcher, final rotations and transport are real."""
    _stub_plan_png(monkeypatch)
    module_spec = importlib.util.spec_from_file_location("plane_nonfinite_capacity", os.path.join(REPO, "test/fixtures/cut_connectors/profile_load.py"))
    analytic = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(analytic)
    fixture = analytic.Fixture(tmp_path / "profile", kind="press")
    monkeypatch.setattr(split_main.cc, "PROFILE_FILE", fixture.file)
    monkeypatch.setattr(split_main.cc, "develop", fixture.development)
    fixture.row["capacities"]["sections"][0]["unexpected_capacity_n"] = {"nested": [float("nan")]}
    fixture.save()
    result, _ = run(tmp_path, str(connector_figures / "neck24.stl"), mode="plan", joint="press", connector="none",
                    cuts=[{"axis": "z", "at": 111}], allow_exterior_changes=True, host_context=fixture.bind)
    assessment = result["data"]["connector_development"]["profile_load"]
    assert assessment["status"] == "unavailable" and "load" not in assessment, assessment
    assert assessment["reasons"][0] == {"stage": "profile", "field": "capacities.sections.0.unexpected_capacity_n.nested.0",
                                        "value": "nan", "bound": "supported finite numeric value"}
    assert assessment["print_rotations"]["hosts"] == [o["print"]["rotate"] for o in result["outputs"][:2]]
    assert not assessment["complete"] and not assessment["ready"] and not assessment["production_apply"]
    json.dumps(result, allow_nan=False)
    (tmp_path / "nonfinite-capacity-refusal.json").write_text(json.dumps(result, allow_nan=False, indent=2))


@pytest.mark.xdist_group("split_world_workers")
def test_real_plane_stock_uses_generated_originals_and_final_hosts(connector_figures, neck24_plans, tmp_path, monkeypatch):
    """Only the finite row is synthetic. Generation, frames, poses and membership run normally."""
    _stub_plan_png(monkeypatch)
    module_spec = importlib.util.spec_from_file_location("plane_stock_fixture", os.path.join(REPO, "test/fixtures/cut_connectors/stock_membership.py"))
    stock = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(stock)
    source = str(connector_figures / "neck24.stl")
    params = {"joint": "press", "connector": "none", "allow_exterior_changes": True, "cuts": [{"axis": "z", "at": 111}]}
    plan = neck24_plans["press"]
    fixture = stock.ActualFixture(tmp_path / "stock-profile", "press", plan)
    search = plan["data"]["connector_development"]["search"]
    fixture.table["placement"] = {
        **fixture.table["placement"],
        "exact_checks": search["exact_checks"],
        "witnesses": search["witnesses"],
        "individual_seconds": 45,
    }
    fixture.save()
    monkeypatch.setattr(split_main.cc, "PROFILE_FILE", fixture.file)
    result, _ = run(tmp_path, source, mode="plan", host_context=fixture.bind, **params)
    data = result["data"]["connector_development"]
    assessment = data["stock_membership"]
    (tmp_path / "actual-plane-stock.json").write_text(json.dumps({"synthetic_finite_row": True, "assessment": assessment,
        "profile_load": data["profile_load"]}, allow_nan=False, indent=2))
    assert assessment["status"] == "passed", assessment
    assert [c["host"] for c in assessment["checks"]] == data["connections"][0]["hosts"]
    assert all(c["original_missing_mm3"] == c["final_missing_mm3"] == 0 for c in assessment["checks"])
    assert all(b["envelope_missing_mm3"] == b["final_missing_mm3"] == 0 and
               b["missing_volume_units"] == "mm3" and b["tolerance_mm3"] == 1e-5
               for c in assessment["checks"] for b in c["bounds"].values())
    assert all(c["original_host_sha256"] != c["final_host_sha256"] for c in assessment["checks"])
    assert all(not data[field] and not assessment[field] for field in ("ready", "production_apply", "complete"))


def test_real_plane_late_load_refusal_resumes_the_same_ranked_pool(tmp_path, monkeypatch):
    """Two controlled ranked inputs, real geometry/export/worker/load/stock/world/play."""
    import itertools
    from clay_py import cut_connectors as cc

    _stub_plan_png(monkeypatch)

    module_spec = importlib.util.spec_from_file_location("late_plane_profile", os.path.join(REPO, "test/fixtures/cut_connectors/stock_membership.py"))
    stock = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(stock)
    source = export(cc.box([-14.5, -20, -20], [14.5, 20, 20]), tmp_path / "late-source.stl")
    calls = []
    deadlines = []
    assess = cc.assess_profile_load

    def observed(development, context, outputs, **options):
        deadlines.append(options["budget"].witness_deadline)
        return assess(development, context, outputs, **options)

    def ranked(source, surface, family, budget, centers):
        calls.append((budget, budget.started, len(centers)))
        candidates = []
        for index, point in enumerate((np.array([0., 8., 0.]), np.zeros(3))):
            found = surface.register([point @ surface.u, point @ surface.v])
            assert found is not None
            frame, registration = cc._frame(surface, found, surface.v)
            candidates.append(((index,), frame, registration))
        return candidates, len(centers), False

    monkeypatch.setattr(cc, "_proposals", ranked)
    monkeypatch.setattr(cc, "assess_profile_load", observed)
    params = {"joint": "press", "connector": "none", "cuts": [{"axis": "x", "at": 0}], "allow_exterior_changes": True}
    plan, _ = run(tmp_path, source, mode="plan", **params)
    fixture = stock.ActualFixture(tmp_path / "late-profile", "press", plan)
    # The complete cuboid masses put the first moment near 0.0147 Nm and the
    # centered moment near 0.0099 Nm. Pocket/key corrections are below 0.001 Nm.
    for section in fixture.row["capacities"]["sections"]:
        section["moment_nm"] = section["combined"]["moment_nm"] = .012
    for setting in fixture.row["orientations"]["hosts"]:
        setting["rotations_deg"] = [list(r) for r in itertools.product((0, 90, 180, 270), repeat=3)]
    fixture.save()
    monkeypatch.setattr(cc, "PROFILE_FILE", fixture.file)
    result, _ = run(tmp_path, source, mode="plan", host_context=fixture.bind, **params)
    data = result["data"]["connector_development"]
    assert len(calls) == 2  # One pool construction for each of the two requests.
    budget, started, _ = calls[-1]
    assert budget.started == started and budget.limits == fixture.table["placement"]
    assert budget.exact_checks == budget.witnesses == 2 and budget.centers == 64
    assert deadlines[-2] == deadlines[-1] == budget.witness_deadline
    assert budget.witness_deadline < started + budget.limits["request_seconds"]
    assert data["search"]["exact_checks"] == data["search"]["witnesses"] == 2
    assert data["connections"][0]["registration"]["point"] == pytest.approx([0, 0, 0])
    assert len(data["rejected_attempts"]) == 1
    rejected = data["rejected_attempts"][0]
    demands = [r["value"]["moment_nm"] for r in rejected["reasons"] if r["stage"] == "load" and isinstance(r.get("value"), dict)]
    assert demands and all(.0135 < value < .0155 for value in demands)
    assert all(.009 < d["moment_nm"] < .0105 for d in data["profile_load"]["load"]["demands"])
    assert data["profile_load"]["status"] == data["stock_membership"]["status"] == "passed"
    assert data["exact_world"]["geometric_subset_passed"]
    assert data["coupled_play"]["status"] == data["admission"]["status"] == "unavailable"
    identity = data["admission"]["assessment_identity"]
    assert rejected["assessment_identity"]["sha256"] != identity["sha256"]
    assert rejected["assessment_identity"]["row_sha256"] == identity["row_sha256"]
    assert all(data[key]["assessment_identity"] == identity for key in ("profile_load", "stock_membership", "exact_world", "coupled_play"))
    assert all(not data[flag] and not data["admission"][flag] for flag in ("ready", "production_apply", "complete"))
    for output in data["outputs"]:
        assert hashlib.sha256((tmp_path / "out" / output["file"]).read_bytes()).hexdigest() == output["sha256"]
    # Check the old bore's interior, away from float32 boundary slivers.
    previous_frame = np.asarray(plan["data"]["connector_development"]["connections"][0]["registration"]["frame"])
    restored = cc.box([-10, -1, -.5], [10, 1, .5]).transform(previous_frame)
    frame = np.asarray(data["connections"][0]["registration"]["frame"])
    cavity = cc.press_plug()["cavity"].transform(frame)
    final_hosts = [cc.load_exact_solid(tmp_path / "out" / f"piece_{i + 1}.stl") for i in range(2)]
    assert (restored ^ cavity).volume() == 0
    assert (restored - cc.union(*final_hosts)).volume() <= 1e-5
    (tmp_path / "late-admission.json").write_text(json.dumps(result, allow_nan=False, indent=2))


@pytest.mark.xdist_group("split_world_workers")
def test_real_plane_admission_measures_the_emitted_body_after_export(connector_figures, neck24_plans, tmp_path, monkeypatch):
    from clay_py import cut_connectors as cc

    _stub_plan_png(monkeypatch)
    module_spec = importlib.util.spec_from_file_location("emitted_plane_profile", os.path.join(REPO, "test/fixtures/cut_connectors/stock_membership.py"))
    stock = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(stock)
    source = str(connector_figures / "neck24.stl")
    params = {"joint": "press", "connector": "none", "cuts": [{"axis": "z", "at": 111}], "allow_exterior_changes": True}
    plan = neck24_plans["press"]
    fixture = stock.ActualFixture(tmp_path / "emitted-profile", "press", plan)
    search = plan["data"]["connector_development"]["search"]
    fixture.table["placement"] = {
        **fixture.table["placement"],
        "exact_checks": search["exact_checks"],
        "witnesses": search["witnesses"],
        "individual_seconds": 45,
    }
    fixture.save()
    monkeypatch.setattr(cc, "PROFILE_FILE", fixture.file)
    connection = plan["data"]["connector_development"]["connections"][0]
    side = connection["hosts"].index(0)
    removal = cc.box([-9.875, -.375, 2.0625], [-9.125, .375, 2.1875])
    removal = (removal if side == 0 else removal.mirror([1, 0, 0])).transform(connection["registration"]["frame"])
    real_export = cc.export_solid

    def changed(solid, filename):
        if os.path.basename(filename) == "piece_1.stl":
            solid = solid - removal
        real_export(solid, filename)

    monkeypatch.setattr(cc, "export_solid", changed)
    result, meshes = run(tmp_path, source, mode="plan", host_context=fixture.bind, **params)
    data = result["data"]["connector_development"]
    check = next(c for c in data["stock_membership"]["checks"] if c["host"] == 0)
    assert check["original_missing_mm3"] == 0
    assert check["final_missing_mm3"] == pytest.approx(.0703125, abs=1e-6)
    assert data["stock_membership"]["status"] == data["admission"]["status"] == "refused"
    load = data["profile_load"]["load"]
    assert load["instances"][0]["volume_mm3"] == pytest.approx(meshes[0].volume, abs=1e-8)
    assert load["final_bodies"] == data["stock_membership"]["final_bodies"]
    assert load["final_bodies"][0]["local_geometry_sha256"] == check["final_host_sha256"]
    assert all(not data["admission"][flag] for flag in ("ready", "production_apply", "complete"))
    (tmp_path / "emitted-admission.json").write_text(json.dumps(result, allow_nan=False, indent=2))


@pytest.mark.xdist_group("split_world_workers")
@pytest.mark.parametrize("kind", ["snap", "press"])
def test_real_plane_final_world_uses_emitted_bytes_and_real_workers(connector_figures, neck24_plans, tmp_path, monkeypatch, kind):
    _stub_plan_png(monkeypatch)
    module_spec = importlib.util.spec_from_file_location("plane_world_fixture", os.path.join(REPO, "test/fixtures/cut_connectors/world_witness.py"))
    fixture_module = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(fixture_module)
    source = str(connector_figures / "neck24.stl")
    params = {"joint": kind, "connector": "none", "allow_exterior_changes": True, "cuts": [{"axis":"z", "at":111}]}
    plan = neck24_plans[kind]
    fixture = fixture_module.Fixture(tmp_path / "world-profile", kind, plan)
    monkeypatch.setattr(split_main.cc, "PROFILE_FILE", fixture.file)
    def parent_capture(*args):
        pytest.fail("final exact preparation must stay inside the owned launcher")
    monkeypatch.setattr(split_main.cc, "_world_inputs", parent_capture)
    runs = ((1, False), (2, False), (2, True)) if kind == "snap" else ((2, False), (2, True))
    evidence = []
    for workers, blocked in runs:
        monkeypatch.setenv("CLAY_MECHANICS_WORKERS", str(workers))
        fixture.blocked = blocked
        case_dir = tmp_path / f"world-{workers}-{blocked}"
        case_dir.mkdir()
        result, _ = run(case_dir, source, mode="plan", host_context=fixture.bind, **params)
        (case_dir / "result.json").write_text(json.dumps(result, allow_nan=False, indent=2))
        world = result["data"]["connector_development"]["exact_world"]
        fixture_module.assert_unavailable_play(result, kind, fixture.row["errors_mm"])
        evidence.append(world)
        assert world["workers"] == workers, world
        assert world["start_method"] == "forkserver" and world["initializer"] == "_work_init"
        assert world["lifetime_guard_pid"] > 0
        assert all(b["dtype"] == "float64" and b["accuracy"] == "exact" for b in world["transport"])
        assert world["geometric_subset_passed"] is not blocked, world
        assert world["status"] == ("refused" if blocked else "unavailable")
        assert world["ordinary_issues"][0]["code"] == "synthetic_ordinary_finding"
        bodies = {b["id"]: b for b in world["bodies"]}
        assert world["replaced_source"] not in bodies
        assert {"neighbor", "hardware", "context", "jig"} <= bodies.keys()
        assert bodies["neighbor"]["triangles"] > 20000
        assert len(bodies["@cut-world/host/0"]["copies"]) == 2
        for body in bodies.values():
            assert hashlib.sha256(open(body["file"], "rb").read()).hexdigest() == body["sha256"]
        assert ("latch_deformation_and_release" if kind == "snap" else "press_rib_deformation") in world["unavailable_stages"]
        assert all(not world[field] for field in ("ready","production_apply","complete"))
        json.dumps(result, allow_nan=False)
    if kind == "snap":
        assert evidence[0]["checks"] == evidence[1]["checks"]
        assert [{k: v for k, v in b.items() if k != "file"} for b in evidence[0]["bodies"]] == [
            {k: v for k, v in b.items() if k != "file"} for b in evidence[1]["bodies"]]
        assert evidence[0]["context_sha256"] != evidence[1]["context_sha256"]
        assert evidence[1]["worker_pids"]
    else:
        assert evidence[0]["worker_pids"]
    assert any(c["obstacle"] == "neighbor" and not c["passed"] for s in evidence[-1]["checks"] for c in s["checks"])
    assert all(hashlib.sha256(open(b["file"], "rb").read()).hexdigest() == b["sha256"]
               for case in evidence for b in case["bodies"])
    (tmp_path / "plane-final-world.json").write_text(json.dumps(evidence, allow_nan=False, indent=2))


def test_magnet_pockets_carved_mirrored_and_placed_as_hardware(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    _, bare_pieces = run(tmp_path / "bare", stl, "x1c", cuts=[{"axis": "x", "at": 150, "point": [], "normal": []}], connector="none")
    result, pieces = run(
        tmp_path / "mag6",
        stl,
        "x1c",
        cuts=[{"axis": "x", "at": 150, "point": [], "normal": []}],
        connector="magnet",
        magnet="magnet_6x2",
    )
    check_solid(pieces)
    assert len(pieces) == 2
    # Mirrored cylindrical pockets subtract volume from BOTH halves.
    assert pieces[0].volume < bare_pieces[0].volume - 50.0
    assert pieces[1].volume < bare_pieces[1].volume - 50.0
    # Each pocket pair places 2 disc magnets in hardware and a magnet joint.
    hw = result["place"]["hardware"]
    assert len(hw) >= 4 and len(hw) % 2 == 0
    assert all(h["item"] == "magnet_6x2" for h in hw)
    assert any(j["type"] == "magnet" and len(j["hardware"]) == len(hw) for j in result["place"]["joints"])
    assert any(b["item"] == "magnet_6x2" and b["count"] == len(hw) for b in result["data"]["buy"])

    # Also test 8x3 preset and custom diameter/depth/clearance.
    res8, p8 = run(
        tmp_path / "mag8",
        stl,
        "x1c",
        cuts=[{"axis": "x", "at": 150, "point": [], "normal": []}],
        connector="magnet",
        magnet="magnet_8x3",
    )
    check_solid(p8)
    assert all(h["item"] == "magnet_8x3" for h in res8["place"]["hardware"])

    res_custom, p_custom = run(
        tmp_path / "mag_custom",
        stl,
        "x1c",
        cuts=[{"axis": "x", "at": 150, "point": [], "normal": []}],
        connector="magnet",
        magnet_diameter=7.0,
        magnet_depth=2.5,
        clearance=0.25,
    )
    check_solid(p_custom)
    assert res_custom["place"]["hardware"] == []
    assert "7 x 2.5 mm magnet" in res_custom["place"]["joints"][0]["purpose"]


def test_keyed_pentagonal_pegs_interlock_without_overlap(tmp_path):
    stl = export(shelf(), tmp_path / "shelf.stl")
    result, pieces = run(
        tmp_path / "pent",
        stl,
        "x1c",
        cuts=[{"axis": "x", "at": 150, "point": [], "normal": []}],
        connector="pentagon",
        peg_size=8.0,
        peg_height=5.0,
        clearance=0.2,
    )
    check_solid(pieces)
    assert len(pieces) == 2
    m0, m1 = sp.to_manifold(pieces[0]), sp.to_manifold(pieces[1])
    # Peg fits inside its clearance socket with zero boolean overlap.
    assert (m0 ^ m1).volume() < 1e-3
    # One piece's bounding box extends past x = 150 (the protruding keyed peg).
    assert max(pieces[0].bounds[1][0], pieces[1].bounds[1][0]) > 150.0 or min(pieces[0].bounds[0][0], pieces[1].bounds[0][0]) < 150.0
    assert "keyed pentagonal peg" in result["summary"]
    assert "keyed pentagonal peg" in result["place"]["joints"][0]["purpose"]


def test_magnet_and_pentagon_refuse_when_part_too_thin_for_surface_clearance(tmp_path):
    thin = mf.Manifold.cube((200, 100, 4))
    stl = export(thin, tmp_path / "thin.stl")
    with pytest.raises(cp.UserError, match="no room for magnet pockets"):
        run(tmp_path / "thin_mag", stl, "a1mini", connector="magnet", magnet="magnet_8x3")
    with pytest.raises(cp.UserError, match="no room for a keyed pentagonal peg"):
        run(tmp_path / "thin_pent", stl, "a1mini", connector="pentagon", peg_size=10.0, peg_height=6.0)
