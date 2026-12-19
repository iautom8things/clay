"""curve_split: the pieces are closed and whole, the plug and its glue joint are placed, nothing
prints on its cut, plans draw, runs repeat exactly, and refusals reach the agent as UserErrors."""

import hashlib
import importlib.util
import json
import math
import os
import shutil
import subprocess
import sys
import time

import manifold3d as mf
import numpy as np
import pytest
import trimesh

import clay_plugin as cp
import figure
from clay_py import curve_split as cs
from clay_py import orient, parts

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))


def load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, "..", file))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# split has a picture.py too: main gets this plugin's, and split keeps its own.
saved = sys.modules.pop("picture", None)
sys.modules["picture"] = load("picture", "picture.py")
main = load("curve_split_main", "main.py")
sys.modules.pop("picture")
if saved is not None:
    sys.modules["picture"] = saved

PRINTER = {"id": "x1c", "title": "Bambu Lab X1C", "bed": [256, 256, 250], "usable": [244, 244, 250]}
FIT = {"press": 0.05, "slip": 0.2, "free": 0.4, "hole": 0.0, "slop": 0.15, "source": "default"}
HEAD = [0.0, -9.0, 88.0]
GROWTH = 0.5


@pytest.fixture(scope="module")
def fig():
    return figure.build()


@pytest.fixture(scope="module")
def stl(fig, tmp_path_factory):
    path = tmp_path_factory.mktemp("figure") / "figure.stl"
    fig.mesh.export(path)
    return str(path)


def run(tmp_path, stl, mode="run", print_=None, host_context=None, **params):
    out = tmp_path / "out"
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    req = {
        "api_version": 1,
        "plugin": {"id": "curve_split", "version": "1.0.0", "dir": os.path.join(REPO, "plugins", "curve_split")},
        "mode": mode,
        "inputs": {"object": {"id": "figure", "name": "Figure", "role": "part", "stl": stl, "print": print_ or {},
                              "material": "pla", "hardware": [], "joints": []}},
        "params": params,
        "out_dir": str(out),
        "work_dir": str(tmp_path),
        "context": {"printer": PRINTER, "fit": FIT},
    }
    if host_context:
        host_context(req)
    result = main.main(req)
    pieces = [trimesh.load(out / o["file"], force="mesh") for o in result["outputs"] if o["type"] == "mesh"]
    return result, pieces


def seed_at(stl, point):
    """The seed a tap in the viewer sends: the natural part's rule on this render."""
    tree = parts.prepare_stl(stl)
    face, at, _ = parts.closest(tree, point)
    return dict(parts.describe(tree, parts.natural(tree, face), face, at, tree.sha256), keep=False)


@pytest.fixture(scope="module")
def head_run(stl, tmp_path_factory):
    where = tmp_path_factory.mktemp("head")
    result, pieces = run(where, stl, seeds=[{"at": HEAD}])
    return where, result, pieces


@pytest.fixture(scope="module")
def head(head_run):
    _, result, pieces = head_run
    return result, pieces


def whole(mesh) -> bool:
    m = mf.Manifold(mf.Mesh(np.asarray(mesh.vertices, np.float32), np.asarray(mesh.faces, np.uint32)))
    return m.status() == mf.Error.NoError and len(m.decompose()) == 1


_TINY_PNG = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82"


def _stub_plan_png(monkeypatch):
    """Write a valid tiny PNG for tests that do not verify OpenSCAD plan rendering."""
    from pathlib import Path

    monkeypatch.setattr(main.cc, "draw_plan", lambda _o, _d, filename, _s: Path(filename).write_bytes(_TINY_PNG))
    monkeypatch.setattr(main.picture, "draw", lambda _f, _p, _r, _i, _w, out: Path(out).write_bytes(_TINY_PNG) and out)


def _in_process_cut_witness(development, context, outputs, out_dir, deadline):
    from clay_py.mechanics_world import pack_bodies, unpack_bodies

    final_spec, bodies, evidence = main.cc._world_inputs(development, context, outputs, out_dir)
    jobs = main.cc._world_jobs(final_spec, bodies)
    packed = pack_bodies(bodies)
    restored = unpack_bodies(packed)
    transport = [{"id": p["id"], "accuracy": p["accuracy"], "dtype": str(p["vertices"].dtype)} for p in packed]
    answer = {
        "evidence": evidence, "stages": len(jobs), "transport": transport,
        "checks": [main.cc.evaluate_world_stage(final_spec, restored, job, deadline) for job in jobs],
        "workers": 1, "worker_pids": [os.getpid()], "launcher_pid": os.getpid(),
        "lifetime_guard_pid": os.getpid(), "start_method": "forkserver", "initializer": "_work_init",
    }
    if development.assessment is not None:
        answer["assessment"] = main.cc.assess_final_bodies(final_spec, restored, development.assessment, deadline)
    return answer


@pytest.mark.parametrize("kind", [None, "none", "snap", "press"])
def test_actual_curve_planning_retains_final_bytes_and_actual_cap_data(connector_figure, tmp_path, monkeypatch, kind):
    from pathlib import Path
    from clay_py import cut_candidate

    _stub_plan_png(monkeypatch)
    figures, source = connector_figure
    params = figures.shoulder_request()
    if kind is not None:
        params["joint"] = kind
    params["allow_exterior_changes"] = True
    result, _ = run(tmp_path, source, mode="plan", **params)
    descriptor = result["candidate"]
    folder = Path(descriptor["dir"])
    saved = json.loads((folder / "bundle.json").read_bytes())
    assert descriptor["bundle_valid"] and descriptor["capture_status"] == "unavailable"
    assert set(saved["capture"]["required"]) == set(cut_candidate.REQUIRED_CAPTURE)
    assert set(cut_candidate.REQUIRED_CAPTURE) <= saved["capture"]["items"].keys()
    assert saved["record"]["effective"]["params"]["joint"] == (kind or "glue")
    assert ("joint" in saved["record"]["submitted"]["params"]) == (kind is not None)
    assert saved["record"]["geometry"]["caps"]
    assert saved["record"]["geometry"]["cap_frame"]["d"]
    for item in descriptor["assets"]:
        assert hashlib.sha256((folder / item["file"]).read_bytes()).hexdigest() == item["sha256"]
        if item["file"].startswith("outputs/"):
            assert (folder / item["file"]).read_bytes() == (tmp_path / "out" / Path(item["file"]).name).read_bytes()
    for item in saved["record"]["outputs"]:
        if item["output"]["type"] == "mesh":
            assert item["ref"].startswith("@cut/")
            assert item["role"] in ("model-piece", "connector")
            assert item["output"].get("print") == result["outputs"][item["index"]].get("print")
    if kind in ("snap", "press"):
        patches = saved["record"]["geometry"]["exterior_patches"]["connections"]
        assert patches and all(patch["host_construction"] == "subtraction_only" for patch in patches)
        assert all({"removed", "host_added", "connector_added"} <= patch.keys() for patch in patches)
        assert not saved["record"]["result"]["data"]["connector_development"]["ready"]
        for patch in patches:
            removed = patch["removed"]
            vertices = removed["vertices"]
            raw = (folder / "geometry" / vertices["file"]).read_bytes()
            assert np.frombuffer(raw, vertices["dtype"]).size == np.prod(vertices["shape"])
    assert_reference_relations(saved, kind)
    shutil.rmtree(tmp_path / "out")
    assert cut_candidate.lookup(folder.parent, descriptor["id"])["bundle_valid"]


def test_actual_cli_invokes_one_producer_plan_and_retains_before_overlay_pruning(stl, tmp_path, monkeypatch):
    from pathlib import Path
    from clay_py import cut_candidate

    attempt = tmp_path / "capture"
    for name in ("in", "out", "work"):
        (attempt / name).mkdir(parents=True)
    source = attempt / "in/source.stl"
    shutil.copyfile(stl, source)
    plugin = Path(REPO) / "plugins/curve_split"
    sdk = Path(REPO) / "plugins/sdk/clay_plugin.py"
    actual = {"api_version": 1, "plugin": {"id": "curve_split", "version": "1.0.0", "dir": str(plugin)},
              "mode": "plan", "inputs": {"object": {"id": "figure", "name": "Figure", "stl": str(source), "print": {}}},
              "params": {"joint": "none", "seeds": [{"at": HEAD}]}, "context": {"printer": PRINTER, "fit": FIT},
              "out_dir": str(attempt / "out"), "work_dir": str(attempt / "work")}
    actual["context"]["cut_candidate"] = {
        "store_root": str(tmp_path / "retained"), "expires_at": time.time() + 3600,
        "capture": {"status": "unavailable", "required": list(cut_candidate.REQUIRED_CAPTURE), "items": {},
                    "reasons": ["software test has no coherent host capture"]}, "assets": [], "dependencies": [],
        "source_roots": [str(attempt / "in")]}
    payload = {"out_dir": str(tmp_path / "overlay"), "producer": {"request": actual,
               "entry": str(plugin / "main.py"), "entry_sha256": hashlib.sha256((plugin / "main.py").read_bytes()).hexdigest(),
               "manifest_sha256": hashlib.sha256((plugin / "manifest.json").read_bytes()).hexdigest(),
               "sdk": str(sdk), "sdk_sha256": hashlib.sha256(sdk.read_bytes()).hexdigest()}}
    spec = tmp_path / "request.json"
    spec.write_text(json.dumps(payload))
    calls = {"build": 0, "cut": 0}
    lookups = []
    lookup = cut_candidate.lookup
    build, cut = cs.Plan.build, cs.cut

    def counted_build(*args, **kwargs):
        calls["build"] += 1
        return build(*args, **kwargs)

    def counted_cut(*args, **kwargs):
        calls["cut"] += 1
        return cut(*args, **kwargs)

    def pinned_lookup(*args, **kwargs):
        lookups.append(kwargs["manifest_sha256"])
        return lookup(*args, **kwargs)

    monkeypatch.setattr(cs.Plan, "build", counted_build)
    monkeypatch.setattr(cs, "cut", counted_cut)
    monkeypatch.setattr(cut_candidate, "lookup", pinned_lookup)
    result = cs.run_cli(str(spec))
    assert calls == {"build": 1, "cut": 1}
    descriptor = result["candidate"]
    assert lookups == [descriptor["manifest_sha256"]]
    folder = Path(descriptor["dir"])
    for name in ("piece.bin", "caps.bin", "field.bin"):
        assert (Path(result["dir"]) / name).read_bytes() == (folder / "preview" / name).read_bytes()
    shutil.rmtree(attempt)
    for i in range(3):
        newer = tmp_path / "overlay" / f"newer-{i}"
        newer.mkdir()
        (newer / "result.json").write_text("{}")
    cs._prune(tmp_path / "overlay")
    assert not Path(result["dir"]).exists()
    copied = cut_candidate.copy(folder.parent, descriptor["id"], tmp_path / "consumer",
                                manifest_sha256=descriptor["manifest_sha256"])
    assert copied["id"] == descriptor["id"]
    assert calls == {"build": 1, "cut": 1}
    for item in descriptor["assets"]:
        assert hashlib.sha256((Path(copied["dir"]) / item["file"]).read_bytes()).hexdigest() == item["sha256"]


@pytest.fixture(scope="module")
def connector_figure(tmp_path_factory):
    from clay_py.negative import to_trimesh

    source = load("connector_figures", os.path.join(REPO, "test/fixtures/cut_connectors/figures.py"))
    folder = tmp_path_factory.mktemp("curve-connector-figure")
    stl = folder / "shoulder22.stl"
    to_trimesh(source.shoulder()).export(stl)
    stl_sha = hashlib.sha256(stl.read_bytes()).hexdigest()

    # Cache cs.Plan.build ONLY for the frozen 76k-tri shoulder22.stl so repeated tests on the
    # identical mesh+curve do not rebuild the same seam/caps/field/stops 20+ times.
    orig_build = cs.Plan.build
    plan_cache = {}

    def cached_build(self, report=None):
        raw_sha = hashlib.sha256(open(self.stl, "rb").read()).hexdigest()
        if raw_sha == stl_sha:
            key = (raw_sha, self.name, json.dumps(self.p, sort_keys=True))
            cached = plan_cache.get(key)
            if cached is None:
                cached = orig_build(self, report)
                plan_cache[key] = cached
                return cached
            self.sha256 = cached.sha256
            self.surface = cached.surface
            self.seam = cached.seam
            self.caps = cached.caps
            self.pieces = cached.pieces
            self.field = cached.field
            self.stops = cached.stops
            self.auto = cached.auto
            self.seeds = list(cached.seeds)
            self.warnings = list(cached.warnings)
            self.seconds = dict(cached.seconds)
            return self
        return orig_build(self, report)

    cs.Plan.build = cached_build
    try:
        yield source, str(stl)
    finally:
        cs.Plan.build = orig_build


@pytest.fixture(scope="module")
def shoulder22_snap_plan(connector_figure, tmp_path_factory):
    figures, source = connector_figure
    orig_draw = main.cc.draw_plan
    main.cc.draw_plan = lambda _o, _d, filename, _s: open(filename, "wb").write(_TINY_PNG)
    try:
        plan, _ = run(tmp_path_factory.mktemp("shoulder22-snap-plan"), source, mode="plan",
                      joint="snap", allow_exterior_changes=True, **figures.shoulder_request())
        return plan
    finally:
        main.cc.draw_plan = orig_draw


@pytest.mark.parametrize("kind,bound", [("snap", False), ("snap", True), ("press", True)])
def test_real_plan_builds_final_useful_nonplanar_hosts_and_a_separate_wear_part(connector_figure, tmp_path, monkeypatch, kind, bound):
    from clay_py.negative import to_manifold

    if bound:
        _stub_plan_png(monkeypatch)
    figures, source = connector_figure
    context = load("curve_context_fixture", os.path.join(REPO, "test/fixtures/cut_connectors/context.py"))
    result, meshes = run(tmp_path, source, mode="plan", **figures.shoulder_request(), joint=kind, allow_exterior_changes=True,
                         host_context=context.bind if bound else None)
    assert len(meshes) == 3 and all(whole(mesh) and mesh.is_watertight for mesh in meshes)
    assert "place" not in result
    assessment = result["data"]["connector_development"]
    assert assessment["context"]["status"] == ("bound" if bound else "unbound")
    assert assessment["profile_load"]["status"] == "unavailable"
    assert assessment["profile_load"]["reasons"][0]["field"] == ("qualified_processes" if bound else "context")
    assert not assessment["context"]["complete"] and not assessment["complete"]
    assert assessment["source_sha256"] == hashlib.sha256(open(source, "rb").read()).hexdigest()
    assert assessment["geometry_complete"] and not assessment["ready"] and not assessment["production_apply"]
    row = assessment["connections"][0]
    assert row["actual_cap"]["max_residual_mm"] > .5
    assert row["registration"]["pull"][0] > .99
    assert row["checks"]["stock_missing_mm3"] <= 1e-5
    assert row["checks"]["residual_stock_missing_mm3"] <= 1e-5
    assert row["checks"]["removed_total_mm3"] > 0
    assert (tmp_path / "out/plan.png").is_file()
    assert result["outputs"][2]["name"] == "connector"
    frame = np.array(row["registration"]["frame"])
    print_rotation = orient.rotation(result["outputs"][2]["print"]["rotate"])
    assert print_rotation @ frame[:, 2] == pytest.approx([0, 0, 1], abs=2e-4)
    assert abs((print_rotation @ frame[:, 0])[2]) < 2e-4
    for artifact in row["artifacts"].values():
        target = tmp_path / "out" / artifact["file"]
        assert hashlib.sha256(target.read_bytes()).hexdigest() == artifact["sha256"]
    hosts = to_manifold(meshes[0]) + to_manifold(meshes[1])
    overlap = (hosts ^ to_manifold(meshes[2])).volume()
    if kind == "snap":
        assert overlap <= 1e-5 and row["witness"]["clearance_pass"]
        assert row["witness"]["overlaps"]["head_first_control_mm3"] > 2
    else:
        witness = row["witness"]
        assert overlap > 0 and witness["extraction_n"] is None
        assert witness["core_clearance_pass"] and not witness["complete"]
        assert [branch["retained_host"] for branch in witness["retained_host_branches"]] == row["hosts"]
        assert all(value <= 1e-5 for stage in witness["core_overlaps_mm3"].values() for value in stage.values())
        assert witness["undeformed_rib_controls_mm3"]["first_seat_with_second_host_open"]["0"] > 1
        assert witness["fracture_remnant_recovery"] is None


def test_real_curve_new_choices_refuse_unreleased_run_and_exterior_off(connector_figure, tmp_path):
    figures, source = connector_figure
    for kind in ("snap", "press"):
        with pytest.raises(cp.UserError, match="not a released profile"):
            run(tmp_path, source, joint=kind, **figures.shoulder_request(), allow_exterior_changes=True)
    with pytest.raises(cp.UserError, match="OFF"):
        run(tmp_path, source, mode="plan", joint="snap", **figures.shoulder_request())


@pytest.mark.parametrize("case", ["snapshot_bytes", "source_bytes", "neighbor_bytes", "identity", "input_transform",
                                  "singular_copy", "nonfinite_copy", "missing_copy", "participant_removed", "setup", "missing", "failed"])
def test_real_curve_refuses_invalid_context_before_outputs(connector_figure, tmp_path, case):
    context = load("curve_invalid_context", os.path.join(REPO, "test/fixtures/cut_connectors/context.py"))
    figures, source = connector_figure
    with pytest.raises(cp.UserError, match="[Cc]ut context"):
        run(tmp_path, source, mode="plan", joint="press", **figures.shoulder_request(),
            host_context=lambda req: context.corrupt(req, case))
    assert list((tmp_path / "out").iterdir()) == []


def test_real_curve_explicit_none_has_no_connector_or_retention(connector_figure, tmp_path):
    figures, source = connector_figure
    result, meshes = run(tmp_path, source, joint="none", **figures.shoulder_request())
    assert len(meshes) == 2 and all(whole(mesh) for mesh in meshes)
    assert result["place"]["joints"] == []
    assert result["data"]["joint"] == "none" and result["data"]["plug"] is None
    assert "No connector or retention" in result["summary"]


@pytest.mark.parametrize("kind", ["snap", "press"])
def test_real_curve_fixed_narrow_arm_retains_its_scale_and_refuses(tmp_path, kind):
    from clay_py.negative import to_trimesh

    figures = load("narrow_connector_figures", os.path.join(REPO, "test/fixtures/cut_connectors/figures.py"))
    source = tmp_path / "arm5p5.stl"
    to_trimesh(figures.shoulder(5.5)).export(source)
    with pytest.raises(cp.UserError, match="finite pool"):
        run(tmp_path, str(source), mode="plan", joint=kind, allow_exterior_changes=True, **figures.shoulder_request(5.5))


def test_a_tap_on_the_head_cuts_it_off_at_the_neck_with_a_plug(head, fig):
    result, (rest, piece) = head
    for p in (rest, piece):
        assert p.is_watertight and whole(p)
        assert np.all(p.bounds[0] >= fig.mesh.bounds[0] - GROWTH) and np.all(p.bounds[1] <= fig.mesh.bounds[1] + GROWTH)
    # The head is above the neck; the rest keeps the id and comes first.
    assert piece.bounds[0][2] > 70 and rest.bounds[1][2] < 85
    first, second = result["outputs"]
    assert first["file"] == "piece_1.stl" and "id" not in first
    assert second["file"] == "piece_2.stl" and second["id"] == "figure_2"
    data = result["data"]
    assert data["fill"] == "bulge" and data["plug"]["on"] == "piece" and data["plug"]["gap"] == 0.2
    assert len(data["seams"]) == 1 and data["seams"][0]["primary"]
    v = data["volumes"]
    assert v["rest"] + v["piece"] == pytest.approx(v["part"] - v["gap"], rel=0.005)
    assert abs(rest.volume + piece.volume - (fig.mesh.volume - v["gap"])) < 0.005 * fig.mesh.volume
    [joint] = result["place"]["joints"]
    assert {k: joint[k] for k in ("id", "type", "a", "b")} == {"id": "figure_cut1", "type": "glue", "a": "@piece_2", "b": "@piece_1"}
    assert joint["purpose"].startswith(f"A {data['plug']['height']:.1f} mm tapered plug on @piece_2 fits a socket in @piece_1 with 0.20 mm")
    assert result["place"]["hardware"] == [] and result["place"]["repoint"] == {}
    assert result["summary"].startswith("Cut a ") and "tapered plug on the piece" in result["summary"]
    assert result["preview"] == {"explode": 0.6}


def test_neither_piece_prints_standing_on_its_cut(head):
    result, _ = head
    d = np.asarray(result["data"]["pull"])
    # The rest's cut faces look along +d, the piece's along -d.
    for out, cut_out in zip(result["outputs"], (d, -d)):
        down = orient.rotation(out["print"]["rotate"]).T @ [0, 0, -1]
        assert float(down @ cut_out) <= math.cos(math.radians(60))


@pytest.mark.skipif(not shutil.which("openscad"), reason="the plan picture renders with OpenSCAD")
def test_a_plan_draws_the_pieces_apart_and_places_nothing(stl, tmp_path):
    result, pieces = run(tmp_path, stl, mode="plan", seeds=[{"at": HEAD}])
    assert "place" not in result and len(pieces) == 2
    assert result["outputs"][-1] == {"name": "plan", "type": "image", "file": "plan.png"}
    assert os.path.getsize(tmp_path / "out" / "plan.png") > 10_000


def test_two_runs_are_identical(stl, head_run, tmp_path):
    def digest(where, result):
        files = [hashlib.sha256((where / "out" / o["file"]).read_bytes()).hexdigest() for o in result["outputs"]]
        return files, json.dumps(result, sort_keys=True)

    where_a, result_a, _ = head_run
    result_b, _ = run(tmp_path / "b", stl, seeds=[{"at": HEAD}])
    assert digest(where_a, result_a) == digest(tmp_path / "b", result_b)


def test_the_arm_has_no_room_for_a_plug_and_glues_flat(stl, tmp_path):
    seed = seed_at(stl, figure.FOREARM)
    with pytest.raises(cp.UserError, match=r"^No room for a plug: the cut is .* Planar fill glues flat\. \(no_plug_room\)$"):
        run(tmp_path, stl, seeds=[seed])
    result, pieces = run(tmp_path, stl, seeds=[seed], fill="planar")
    assert all(p.is_watertight and whole(p) for p in pieces)
    # The shoulder, plus the elbow on the torso and the fist on the leg.
    assert len(result["data"]["seams"]) == 3 and result["data"]["plug"] is None
    assert "two small contacts were cut too" in result["summary"]
    assert result["place"]["joints"][0]["purpose"] == "@piece_2 is glued to @piece_1 across the curved cut, plus two small glued contacts."


def test_a_drawn_shoulder_curve_reports_the_seams_it_added(stl, fig, tmp_path):
    result, pieces = run(tmp_path, stl, curve=[figure.shoulder_curve(fig).tolist()], fill="planar")
    seams_ = result["data"]["seams"]
    assert [s["added"] for s in seams_] == [False, True, True]
    assert "two seams were added where it still touched" in result["summary"]
    assert all(p.is_watertight for p in pieces)


def test_a_seed_on_a_rescaled_render_follows_it(fig, stl, tmp_path):
    """A rerun after the source changed: the tap was made on the old render, and its rule
    follows the new one by its point and the part's size."""
    seed = seed_at(stl, HEAD)
    bigger = fig.mesh.copy()
    bigger.apply_scale(1.04)
    path = tmp_path / "bigger.stl"
    bigger.export(path)
    result, (rest, piece) = run(tmp_path, str(path), seeds=[seed])
    plug = result["data"]["plug"]
    assert plug["on"] == "piece" and piece.bounds[0][2] > 70 * 1.04 - plug["height"] and rest.bounds[1][2] < 85 * 1.04
    assert result["data"]["seeds"][0]["stl_sha256"] != seed["stl_sha256"]


def test_refusals_are_user_errors_with_the_panel_text_its_code_and_marks(stl, tmp_path):
    with pytest.raises(cp.UserError, match="^Mark the piece to cut off"):
        run(tmp_path, stl)
    with pytest.raises(cp.UserError, match=r"^A seed is \d+\.\d mm off Figure: put it on the part\. \(far_point, marked at \[0\.0, -40\.0, 88\.0\] in the part's own frame\)$"):
        run(tmp_path, stl, seeds=[{"at": [0, -40, 88]}])
    with pytest.raises(cp.UserError, match=r"^A gap under 0\.10 mm won't let the plug seat\. \(loose_seat\)$"):
        run(tmp_path, stl, seeds=[{"at": HEAD}], tolerance=0.05)
    with pytest.raises(cp.UserError, match=r"^A curve needs at least 3 points\. \(too_few_points, marked at \[0\.0, 4\.0, 75\.0\], \[4\.0, 0\.0, 75\.0\], \[0\.0, 4\.0, 75\.0\] in"):
        run(tmp_path, stl, curve=[[[0, 4, 75], [4, 0, 75], [0, 4, 75]]])


@pytest.mark.parametrize("params", [{}, {"taper": 15, "tolerance": 0.2}], ids=["auto", "steep taper"])
def test_start_cut_cuts_the_plug_generating_showed(stl, tmp_path, params):
    """Generating, then the plugin with the params Start cut sends (Clay.CurveSplit.to_args):
    the seeds as Generating resolved them, and auto's area, height and side. At taper 15 the
    room clamps the height, which once rounded up past it and shrank the plug."""
    (tmp_path / "request.json").write_text(json.dumps({
        "stl": stl, "out_dir": str(tmp_path / "preview"), "name": "Figure", "fit": FIT, "printer": PRINTER,
        "params": {"seeds": [{"at": HEAD}], "fill": "bulge", "plug_on": "auto", **params},
    }))  # fmt: skip
    shown = cs.run_cli(str(tmp_path / "request.json"))
    auto = shown["auto"]
    assert shown["ok"] and auto["fill"] == "bulge"
    result, _ = run(tmp_path, stl, seeds=shown["seeds"], fill="bulge", area=auto["area_pct"], height=auto["height"], plug_on=auto["plug_on"], **params)
    plug = result["data"]["plug"]
    assert (plug["stop"], plug["height"], plug["on"]) == (auto["stop"], auto["height"], auto["plug_on"])
    assert len(result["data"]["seams"]) == len(shown["seams"])
    assert not [w for w in result["warnings"] if "shrank" in w or "moved" in w]


def test_a_painted_part_with_missing_face_files_warns_clearly(stl, tmp_path):
    paint = {"extras": {"print_extras": {"paint": [{"color": "#ff0000", "material": "pla", "region": {}}]}}}
    result, _ = run(tmp_path, stl, print_=paint, seeds=[{"at": HEAD}], fill="planar")
    assert any("couldn't be read" in w for w in result["warnings"])


@pytest.mark.parametrize("fill", ["planar", "bulge"])
def test_painted_part_preserves_paint_across_both_halves(stl, tmp_path, fill):
    parent = trimesh.load(stl, force="mesh", process=False)
    centers = parent.triangles_center
    # Paint the head (z >= 75) red and the lower body (z <= 35) blue.
    head_idx = np.flatnonzero(centers[:, 2] >= 75.0).astype(np.int32)
    body_idx = np.flatnonzero(centers[:, 2] <= 35.0).astype(np.int32)
    assert len(head_idx) > 20 and len(body_idx) > 20

    npz_path = tmp_path / "figure.faces.npz"
    np.savez_compressed(
        npz_path,
        paint_0=head_idx,
        paint_0_c=centers[head_idx].astype(np.float32),
        paint_1=body_idx,
        paint_1_c=centers[body_idx].astype(np.float32),
    )
    labels = np.zeros(len(parent.faces), dtype=np.uint8)
    labels[head_idx] = 1
    labels[body_idx] = 2
    bin_path = tmp_path / "figure.paint.bin"
    bin_path.write_bytes(labels.tobytes())

    paint_extras = {
        "extras": {
            "print_extras": {
                "paint": [
                    {"color": "#dc2626", "material": "pla", "region": {}, "faces": "figure.faces.npz", "key": "paint_0", "count": int(len(head_idx))},
                    {"color": "#2563eb", "material": "pla", "region": {}, "faces": "figure.faces.npz", "key": "paint_1", "count": int(len(body_idx))},
                ],
                "filaments": [
                    {"color": "#2563eb", "material": "pla"},
                    {"color": "#dc2626", "material": "pla"},
                ],
                "view": {"file": "figure.paint.bin", "colors": ["#dc2626", "#2563eb"]},
                "mesh_sha256": hashlib.sha256(open(stl, "rb").read()).hexdigest(),
                "triangles": int(len(parent.faces)),
            }
        }
    }

    def bind_project(req):
        req["project"] = {"dir": str(tmp_path)}

    result, pieces = run(tmp_path, stl, print_=paint_extras, host_context=bind_project, seeds=[{"at": HEAD}], fill=fill)
    assert not any("doesn't follow" in w or "couldn't be read" in w for w in result["warnings"])

    out_rest, out_piece = result["outputs"][0], result["outputs"][1]
    pe_rest = out_rest["extras"]["print_extras"]
    pe_piece = out_piece["extras"]["print_extras"]
    assert pe_rest["replace_paint"] is True and pe_piece["replace_paint"] is True

    # Piece 1 (rest/body) keeps blue; Piece 2 (head) keeps red!
    assert {f["color"] for f in pe_rest["filaments"]} >= {"#2563eb"}
    assert {f["color"] for f in pe_piece["filaments"]} >= {"#dc2626"}

    # SHA-256 and view/face archives are exact and match the exported piece STLs.
    for out_item, piece_mesh in zip((out_rest, out_piece), pieces):
        pe = out_item["extras"]["print_extras"]
        stl_path = tmp_path / "out" / out_item["file"]
        assert pe["mesh_sha256"] == hashlib.sha256(stl_path.read_bytes()).hexdigest()
        assert pe["triangles"] == len(piece_mesh.faces)
        view_bytes = (tmp_path / pe["view"]["file"]).read_bytes()
        assert len(view_bytes) == len(piece_mesh.faces)
        for p_entry in pe["paint"]:
            with np.load(tmp_path / p_entry["faces"]) as z:
                assert len(z[p_entry["key"]]) == p_entry["count"] > 0
                assert z[p_entry["key"] + "_c"].shape == (p_entry["count"], 3)


def test_curve_split_magnet_pockets_and_keyed_pentagonal_peg(stl, tmp_path):
    # Narrow 7.6 mm neck refuses a 6x2 magnet that would break through the outer wall.
    with pytest.raises(cp.UserError, match="no_magnet_room"):
        run(tmp_path / "mag_narrow", stl, seeds=[{"at": HEAD}], fill="magnet", magnet="magnet_6x2")

    # Scale the figure 2x (15 mm neck) so 6x2 mm magnet pockets and a 6 mm keyed pentagonal peg fit with full walls.
    scaled = trimesh.load(stl, force="mesh", process=False).copy()
    scaled.apply_scale(2.0)
    big_stl = str(tmp_path / "big_figure.stl")
    scaled.export(big_stl)
    big_head = [c * 2.0 for c in HEAD]

    _, planar_pieces = run(tmp_path / "planar", big_stl, seeds=[{"at": big_head}], fill="planar")
    planar_vols = [p.volume for p in planar_pieces]

    mag_res, mag_pieces = run(tmp_path / "mag", big_stl, seeds=[{"at": big_head}], fill="magnet", magnet="magnet_6x2")
    assert all(whole(p) for p in mag_pieces)
    assert mag_res["data"]["fill"] == "magnet"
    assert mag_res["data"]["magnet"]["item"] == "magnet_6x2"
    # Mirrored pockets remove material from BOTH halves.
    assert mag_pieces[0].volume < planar_vols[0] - 40.0
    assert mag_pieces[1].volume < planar_vols[1] - 40.0
    assert len(mag_res["place"]["hardware"]) == 2
    assert {h["item"] for h in mag_res["place"]["hardware"]} == {"magnet_6x2"}
    assert mag_res["place"]["joints"][0]["type"] == "magnet"

    pent_res, pent_pieces = run(tmp_path / "pent", big_stl, seeds=[{"at": big_head}], fill="pentagon", peg_size=6.0, height=4.0)
    assert all(whole(p) for p in pent_pieces)
    assert pent_res["data"]["fill"] == "pentagon"
    assert pent_res["data"]["pentagon"]["size"] == 6.0
    assert pent_res["data"]["overlap_mm3"] < 0.05
    assert "keyed pentagonal peg" in pent_res["summary"]
    assert "keyed pentagonal peg" in pent_res["place"]["joints"][0]["purpose"]


def test_a_press_fit_seats_at_the_least_gap_and_needs_no_glue(stl, tmp_path):
    result, _ = run(tmp_path, stl, seeds=[{"at": HEAD}], fit="press")
    assert result["data"]["plug"]["gap"] == 0.1 and result["data"]["plug"]["fit"] == "press"
    assert "A press fit uses a 0.10 mm gap, the least a tapered plug seats at." in result["warnings"]
    assert result["place"]["joints"][0]["purpose"].endswith("; push it in, glue optional.")


TESTMESH = os.environ.get("CLAY_TESTMESH")


@pytest.mark.skipif(not TESTMESH, reason="set CLAY_TESTMESH to the folder holding boy.stl")
def test_boy_arm_cut_within_budget(tmp_path):
    """The whole run as the host starts it, Python's start included, on what the panel's Start
    cut sends: the seeds as full part rules, and the area, height and side Generating showed. At
    most 5 s at 184k faces."""
    stl = tmp_path / "boy.stl"
    shutil.copy(os.path.join(TESTMESH, "boy.stl"), stl)
    seeds = [{"at": [-15.6, -3.6, 34.5]}, {"at": [-12.6, -1.6, 47.6], "area_mm2": 259.2}]
    shown = cs.Plan(str(stl), cs.params({"seeds": seeds}, FIT), "boy").build()
    auto = shown.auto
    params = {"seeds": shown.seeds, "area": auto["area_pct"], "height": auto["height"], "plug_on": auto["plug_on"]}
    runner = os.path.join(REPO, "plugins", "sdk", "clay_plugin.py")
    t = time.perf_counter()
    out = subprocess.run([sys.executable, runner, "run", os.path.join(REPO, "plugins", "curve_split"), "--object", f"object={stl}",
                          "--params", json.dumps(params), "--out", str(tmp_path / "run")],
                         capture_output=True, text=True, check=True)
    seconds = time.perf_counter() - t
    final = json.loads(out.stdout)["final"]
    print(f"curve_split on boy.stl: {seconds:.2f} s")
    assert final["event"] == "result" and final["data"]["plug"]["on"] == "piece"
    assert seconds <= 5.0


@pytest.mark.parametrize("kind,heavy", [("snap", False), ("press", True)])
def test_real_curve_main_reports_analytic_profile_load_after_final_rotations(connector_figure, tmp_path, monkeypatch, kind, heavy):
    """Only development generation is synthetic. Matcher, load and orientations are real."""
    from clay_py import mechanics_pool

    _stub_plan_png(monkeypatch)
    monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", _in_process_cut_witness)
    analytic = load("curve_analytic_load", os.path.join(REPO, "test/fixtures/cut_connectors/profile_load.py"))
    fixture = analytic.Fixture(tmp_path / "profile", kind=kind, heavy=heavy)
    monkeypatch.setattr(main.cc, "PROFILE_FILE", fixture.file)
    monkeypatch.setattr(main.cc, "develop", fixture.development)
    figures, source = connector_figure
    result, _ = run(tmp_path, source, mode="plan", joint=kind, allow_exterior_changes=True,
                    host_context=fixture.bind, **figures.shoulder_request())
    assessment = result["data"]["connector_development"]["profile_load"]
    assert assessment["status"] == ("refused" if heavy else "passed"), assessment
    expected = analytic.HEAVY if heavy else analytic.LIGHT
    assert all((d["force_n"], d["moment_nm"]) == pytest.approx(expected, abs=1e-10) for d in assessment["load"]["demands"])
    assert assessment["print_rotations"]["hosts"] == [o["print"]["rotate"] for o in result["outputs"][:2]]
    assert assessment["print_rotations"]["connectors"] == [result["outputs"][2]["print"]["rotate"]]
    assert result["outputs"][2]["print"]["material"] == analytic.PRODUCT
    assert not assessment["complete"] and not assessment["ready"] and not assessment["production_apply"]
    json.dumps(result, allow_nan=False)
    (tmp_path / "analytic-profile-load.json").write_text(json.dumps({"plugin": "curve_split", "synthetic_generation_fixture": True,
        "assessment": assessment, "final_print_records": [o["print"] for o in result["outputs"][:3]]}, indent=2))
    # Change the finite row only. Actual final pose must now refuse membership.
    fixture.row["orientations"]["hosts"][0]["rotations_deg"] = [[17, 23, 31]]
    fixture.save()
    result, _ = run(tmp_path, source, mode="plan", joint=kind, allow_exterior_changes=True,
                    host_context=fixture.bind, **figures.shoulder_request())
    failed = result["data"]["connector_development"]["profile_load"]
    assert failed["status"] == "unavailable" and failed["reasons"][0]["field"] == "hosts.0.rotate"


def test_real_curve_main_refuses_a_raw_relation_with_a_missing_endpoint(connector_figure, tmp_path, monkeypatch):
    """Development generation is synthetic; context, graph refusal and transport are real."""
    _stub_plan_png(monkeypatch)
    analytic = load("curve_broken_relation", os.path.join(REPO, "test/fixtures/cut_connectors/profile_load.py"))
    fixture = analytic.Fixture(tmp_path / "profile", kind="press")
    monkeypatch.setattr(main.cc, "PROFILE_FILE", fixture.file)
    monkeypatch.setattr(main.cc, "develop", fixture.development)

    def bind(req):
        snapshot = fixture.bind(req)
        snapshot["scene"]["joints"].append({"id": "broken", "type": "invented", "a": req["inputs"]["object"]["id"]})
        analytic.context_fixture.save(req, snapshot)

    figures, source = connector_figure
    result, _ = run(tmp_path, source, mode="plan", joint="press", allow_exterior_changes=True,
                    host_context=bind, **figures.shoulder_request())
    assessment = result["data"]["connector_development"]["profile_load"]
    assert assessment["status"] == "unavailable" and "load" not in assessment, assessment
    assert assessment["reasons"][0] == {"stage": "component", "field": "relation.broken.type", "value": "invented",
                                        "bound": "known static installed relation"}
    assert assessment["print_rotations"]["hosts"] == [o["print"]["rotate"] for o in result["outputs"][:2]]
    assert not assessment["complete"] and not assessment["ready"] and not assessment["production_apply"]
    json.dumps(result, allow_nan=False)
    (tmp_path / "raw-relation-refusal.json").write_text(json.dumps(result, allow_nan=False, indent=2))


@pytest.mark.xdist_group("curve_world_workers")
def test_real_curve_stock_uses_generated_originals_and_final_hosts(connector_figure, shoulder22_snap_plan, tmp_path, monkeypatch):
    """Only the finite row is synthetic. Generation, frames, poses and membership run normally."""
    _stub_plan_png(monkeypatch)
    stock = load("curve_stock_fixture", os.path.join(REPO, "test/fixtures/cut_connectors/stock_membership.py"))
    figures, source = connector_figure
    params = {"joint": "snap", "allow_exterior_changes": True, **figures.shoulder_request()}
    plan = shoulder22_snap_plan
    fixture = stock.ActualFixture(tmp_path / "stock-profile", "snap", plan)
    search = plan["data"]["connector_development"]["search"]
    fixture.table["placement"] = {
        **fixture.table["placement"],
        "exact_checks": search["exact_checks"],
        "witnesses": search["witnesses"],
        "individual_seconds": 45,
    }
    fixture.save()
    monkeypatch.setattr(main.cc, "PROFILE_FILE", fixture.file)
    result, _ = run(tmp_path, source, mode="plan", host_context=fixture.bind, **params)
    data = result["data"]["connector_development"]
    assessment = data["stock_membership"]
    (tmp_path / "actual-curve-stock.json").write_text(json.dumps({"synthetic_finite_row": True, "assessment": assessment,
        "profile_load": data["profile_load"]}, allow_nan=False, indent=2))
    assert assessment["status"] == "passed", json.dumps({"stock": assessment, "profile_load": data["profile_load"]}, indent=2)
    assert [c["host"] for c in assessment["checks"]] == data["connections"][0]["hosts"]
    assert all(c["original_missing_mm3"] == c["final_missing_mm3"] == 0 for c in assessment["checks"])
    assert all(b["envelope_missing_mm3"] == b["final_missing_mm3"] == 0 and
               b["missing_volume_units"] == "mm3" and b["tolerance_mm3"] == 1e-5
               for c in assessment["checks"] for b in c["bounds"].values())
    assert all(c["original_host_sha256"] != c["final_host_sha256"] for c in assessment["checks"])
    assert all(not data[field] and not assessment[field] for field in ("ready", "production_apply", "complete"))


@pytest.mark.xdist_group("curve_world_workers")
def test_real_curve_final_world_uses_emitted_bytes_and_real_workers(connector_figure, shoulder22_snap_plan, tmp_path, monkeypatch):
    _stub_plan_png(monkeypatch)
    fixture_module = load("curve_world_fixture", os.path.join(REPO, "test/fixtures/cut_connectors/world_witness.py"))
    figures, source = connector_figure
    params = {"joint": "snap", "allow_exterior_changes": True, **figures.shoulder_request()}
    plan = shoulder22_snap_plan
    fixture = fixture_module.Fixture(tmp_path / "world-profile", "snap", plan)
    # This fixed-world control includes cold worker startup in its own execution budget.
    fixture.table["placement"]["individual_seconds"] = 45
    fixture.save()
    monkeypatch.setattr(main.cc, "PROFILE_FILE", fixture.file)
    def parent_capture(*args):
        pytest.fail("final exact preparation must stay inside the owned launcher")
    monkeypatch.setattr(main.cc, "_world_inputs", parent_capture)
    evidence = []
    for workers, blocked in ((1,False), (2,False), (2,True)):
        monkeypatch.setenv("CLAY_MECHANICS_WORKERS", str(workers))
        fixture.blocked = blocked
        case_dir = tmp_path / f"world-{workers}-{blocked}"
        case_dir.mkdir()
        result, _ = run(case_dir, source, mode="plan", host_context=fixture.bind, **params)
        (case_dir / "result.json").write_text(json.dumps(result, allow_nan=False, indent=2))
        world = result["data"]["connector_development"]["exact_world"]
        assert world["status"] == ("refused" if blocked else "unavailable"), world
        fixture_module.assert_unavailable_play(result, "snap", fixture.row["errors_mm"])
        evidence.append(world)
        assert world["workers"] == workers, world
        assert world["start_method"] == "forkserver" and world["initializer"] == "_work_init"
        assert world["lifetime_guard_pid"] > 0
        assert all(b["dtype"] == "float64" and b["accuracy"] == "exact" for b in world["transport"])
        assert world["geometric_subset_passed"] is not blocked, world
        assert world["ordinary_issues"][0]["code"] == "synthetic_ordinary_finding"
        bodies = {b["id"]: b for b in world["bodies"]}
        assert world["replaced_source"] not in bodies
        assert {"neighbor", "hardware", "context", "jig"} <= bodies.keys()
        assert bodies["neighbor"]["triangles"] > 20000
        assert len(bodies["@cut-world/host/0"]["copies"]) == 2
        for body in bodies.values():
            assert hashlib.sha256(open(body["file"], "rb").read()).hexdigest() == body["sha256"]
        assert "runtime_fragment_removal" in world["unavailable_stages"]
        assert all(not world[field] for field in ("ready","production_apply","complete"))
        json.dumps(result, allow_nan=False)
    assert evidence[0]["checks"] == evidence[1]["checks"]
    assert [{k: v for k, v in b.items() if k != "file"} for b in evidence[0]["bodies"]] == [
        {k: v for k, v in b.items() if k != "file"} for b in evidence[1]["bodies"]]
    assert evidence[0]["context_sha256"] != evidence[1]["context_sha256"]
    assert evidence[1]["worker_pids"]
    assert any(c["obstacle"] == "neighbor" and not c["passed"] for s in evidence[2]["checks"] for c in s["checks"])
    assert all(hashlib.sha256(open(b["file"], "rb").read()).hexdigest() == b["sha256"]
               for case in evidence for b in case["bodies"])
    (tmp_path / "curve-final-world.json").write_text(json.dumps(evidence, allow_nan=False, indent=2))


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
