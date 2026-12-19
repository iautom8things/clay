"""Fixed solids, actual-cap registration and retained geometry failures, not physical qualification."""

import copy
import hashlib
import importlib.util
import json
import shutil
import subprocess
from pathlib import Path

import manifold3d as mf
import numpy as np
import pytest
import trimesh

from clay_py import cut_connectors as cc
from clay_py import curve_split as cs
from clay_py.negative import to_manifold, to_trimesh

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "test/fixtures/cut_connectors"
spec = importlib.util.spec_from_file_location("connector_figures", FIXTURES / "figures.py")
figures = importlib.util.module_from_spec(spec)
spec.loader.exec_module(figures)
FIT = {"press": .05, "slip": .2, "free": .4}


def test_context_keeps_local_source_and_every_actual_world_instance(tmp_path):
    fixture_spec = importlib.util.spec_from_file_location("context_fixture", FIXTURES / "context.py")
    context = importlib.util.module_from_spec(fixture_spec)
    fixture_spec.loader.exec_module(context)
    source = tmp_path / "source.stl"
    to_trimesh(mf.Manifold.cube([3, 4, 5])).export(source)
    transform = trimesh.transformations.rotation_matrix(.321, [1, 2, 3])
    transform[:3, 3] = [10.123456789, 20.987654321, 30]
    second = transform.copy()
    second[:3, 3] += [0, 100, 0]
    req = {"inputs": {"object": {"id": "source", "stl": str(source), "print": {"material": "pla_matte"}}},
           "plugin": {"id": "split"}, "params": {"joint": "press"}, "out_dir": str(tmp_path / "out"),
           "context": {"printer": {"id": "synthetic"}, "fit": FIT}}
    snapshot = context.bind(req, copies=[transform.ravel().tolist(), second.ravel().tolist()],
                            participants=[{"id": "tool", "role": "hardware", "stl": str(source)},
                                          {"id": "table", "role": "context", "stl": str(source)},
                                          {"id": "jig", "role": "fixture", "stl": str(source)}],
                            joints=[{"id": "jig_hold", "type": "glue", "a": "source", "b": "jig"}])
    bound = cc.load_context(req)
    assert set(bound.bodies) == {"source", "tool", "table", "jig"}
    assert bound.source.bounding_box() == pytest.approx([0, 0, 0, 3, 4, 5])
    assert bound.bodies["source"].material == "pla_matte"
    assert np.array_equal(bound.bodies["source"].copies[0], transform)
    assert np.array_equal(bound.bodies["source"].copies[1], second)
    assert bound.snapshot["scene"]["joints"] == snapshot["scene"]["joints"]
    assert bound.summary()["status"] == "bound" and not bound.summary()["complete"]
    assert bound.bodies["source"].solid.volume() == pytest.approx(120)
    # The copied bytes survive changes to the original source.
    source.write_text("original changed")
    assert cc.load_context(req).sha256 == bound.sha256
    req["context"].pop("cut_connectors")
    assert cc.load_context(req) is None


@pytest.mark.parametrize("part,filename", [("key", "key.stl"), ("compressed", "key-compressed.stl"), ("cavity", "cavity.stl")])
def test_runtime_matches_immutable_canonical_geometry(part, filename):
    mesh = trimesh.load(FIXTURES / "canonical" / filename, force="mesh")
    canonical = to_manifold(mesh)
    runtime = cc.h_key()[part]
    assert ((canonical - runtime) + (runtime - canonical)).volume() <= .001
    generated = to_trimesh(runtime)
    assert trimesh.proximity.closest_point(mesh, generated.vertices)[1].max() <= .02
    assert trimesh.proximity.closest_point(generated, mesh.vertices)[1].max() <= .02
    manifest = json.loads((FIXTURES / "manifest.json").read_text())["canonical_source"]
    key = {"key": "relaxed_mesh_sha256", "compressed": "compressed_sha256", "cavity": "cavity_sha256"}[part]
    assert hashlib.sha256((FIXTURES / "canonical" / filename).read_bytes()).hexdigest() == manifest[key]


@pytest.mark.parametrize("call,solid", [("cp_cut_h_key();", "key"), ("cp_cut_h_key(true);", "compressed"),
                                        ("cp_cut_h_pocket();", "cavity"), ("cp_cut_h_stock();", "stock"),
                                        ("cp_cut_press_plug();", "press_key"), ("cp_cut_press_bore();", "press_cavity")])
def test_scad_and_runtime_have_the_same_final_boundaries(tmp_path, call, solid):
    executable = shutil.which("openscad")
    assert executable, "OpenSCAD is required for the family parity gate"
    source = tmp_path / "family.scad"
    source.write_text(f'include <{ROOT}/plugins/compliant/lib/compliant/cut_key.scad>\n{call}\n')
    output = tmp_path / "family.stl"
    subprocess.run([executable, "--backend=Manifold", "-o", str(output), str(source)], check=True, capture_output=True, timeout=30)
    mesh = trimesh.load(output, force="mesh")
    actual = to_manifold(mesh)
    runtime = cc.press_plug()[solid.removeprefix("press_")] if solid.startswith("press_") else cc.h_key()[solid]
    assert ((actual - runtime) + (runtime - actual)).volume() <= .001
    other = to_trimesh(runtime)
    assert trimesh.proximity.closest_point(mesh, other.vertices)[1].max() <= .02
    assert trimesh.proximity.closest_point(other, mesh.vertices)[1].max() <= .02


def test_development_profiles_never_invent_a_released_or_measured_capacity():
    profile = cc.profile()
    assert profile["status"] == "development" and not profile["production_apply"]
    assert profile["snap"]["basic_analytical_hold_n"] is None
    assert profile["snap"]["physical_capacity"] is None
    assert profile["press"]["physical_hold_n"] is None
    assert profile["press"]["physical_extraction_n"] is None
    assert not profile["physical_evidence"] and not profile["qualified_processes"]
    for height in (.3, .4, .5):
        plug = cc.press_plug(height)
        # The smooth bore intentionally interferes with the sacrificial plug's ribs.
        assert (plug["key"] - plug["cavity"]).volume() > 0
        assert (plug["compressed"] - plug["cavity"]).volume() < 1e-8


@pytest.fixture(scope="module")
def shoulder_plan(tmp_path_factory):
    folder = tmp_path_factory.mktemp("frozen-shoulder22")
    source = figures.shoulder()
    path = folder / "source.stl"
    to_trimesh(source).export(path)
    plan = cs.Plan(str(path), cs.params(figures.shoulder_request(), FIT)).build()
    return source, plan


def test_frozen_full_shoulder_has_a_genuinely_nonplanar_actual_cap(shoulder_plan):
    source, plan = shoulder_plan
    assert to_trimesh(source).bounds[:, 2] == pytest.approx([0, 150])
    assert len(plan.caps.caps) == 1
    cap = plan.caps.primary
    residual = cc.best_fit_plane(cap.points[cap.triangles])
    assert residual["max_residual_mm"] > .5
    assert residual["rms_residual_mm"] > .1
    assert plan.caps.d[0] > .99


def test_automatic_shoulder_keeps_real_registration_stock_and_ordered_fragments(shoulder_plan):
    source, plan = shoulder_plan
    cap = plan.caps.primary
    surface = cc.CapSurface(cap.points[cap.triangles], plan.caps.d)
    result = cc.develop(source, [plan.pieces.rest.manifold, plan.pieces.piece.manifold], [surface], "snap", allow_exterior_changes=True)
    row = result.data["connections"][0]
    registration = row["registration"]
    weights = np.array(registration["barycentric"])
    assert min(weights) >= -1e-8 and sum(weights) == pytest.approx(1)
    assert weights @ np.array(registration["triangle_vertices"]) == pytest.approx(registration["point"])
    frame = np.array(registration["frame"])
    assert frame[:, 0] == pytest.approx(plan.caps.d)
    assert np.cross(frame[:, 2], frame[:, 0]) == pytest.approx(frame[:, 1])
    assert row["checks"]["stock_missing_mm3"] <= 1e-5
    assert row["checks"]["buried_exterior_mm3"] <= 1e-5
    assert row["witness"]["clearance_pass"]
    assert row["witness"]["overlaps"]["head_first_control_mm3"] > 2
    assert not row["witness"]["complete"]
    assert not result.data["ready"] and not result.data["production_apply"]
    assert all(len(host.decompose()) == 1 for host in result.hosts)
    assert len(result.data["relations"]) == 2
    assert all(relation["a"] == relation["flex"]["body"] == "key_1" for relation in result.data["relations"])
    for side, relation in enumerate(result.data["relations"]):
        assert relation["axis"] == pytest.approx(frame[:, 2])
        assert relation["flex"]["axis"] == pytest.approx(frame[:, 1])
        assert relation["flex"]["bend"] == pytest.approx((1 if side == 0 else -1) * frame[:, 0])
    assert row["center_count"] <= 64 and row["proposal_count"] <= 256
    assert result.data["search"]["exact_checks"] <= 12 and result.data["search"]["witnesses"] <= 3
    assert result.data["search"]["elapsed_seconds"] <= 120


def test_original_pool_miss_is_retained_without_moving_the_shoulder(shoulder_plan):
    source, plan = shoulder_plan
    cap = plan.caps.primary
    surface = cc.CapSurface(cap.points[cap.triangles], plan.caps.d)
    with pytest.raises(cc.caps.Refusal) as error:
        cc.develop(source, [plan.pieces.rest.manifold, plan.pieces.piece.manifold], [surface], "snap",
                   allow_exterior_changes=True, fractions=[j / 9 for j in range(1, 9)])
    data = error.value.data["assessment"]
    assert not data["geometry_complete"]
    assert data["connections"][0]["status"] in ("no_candidate_in_finite_pool", "exact_placement_failed")


def test_snap_requires_explicit_exterior_assessment_and_never_applies():
    with pytest.raises(cc.caps.Refusal, match="OFF"):
        cc.develop(mf.Manifold.cube([30] * 3), [], [], "snap")
    for kind in ("snap", "press"):
        with pytest.raises(cc.UserError, match="not a released profile"):
            cc.require_plan(kind, "run")


def test_choices_preserve_plane_none_and_press_clearance_legacy():
    assert cc.choice({}, plane=True) == "legacy"
    assert cc.choice({"connector": "none"}, plane=True) == "legacy"
    assert cc.choice({}) == "glue"
    for joint in cc.JOINTS:
        assert cc.choice({"joint": joint, "connector": "none"}, plane=True) == joint
    with pytest.raises(cc.UserError, match="conflicts"):
        cc.choice({"joint": "snap", "connector": "dowel"}, plane=True)


def test_correct_actual_cap_does_not_admit_a_buried_cylinder_mouth():
    source = mf.Manifold.cylinder(60, 12, 12, 96).rotate([0, 90, 0]).translate([-30, 0, 0])
    fixed = source ^ cc.box([-31, -13, -13], [0, 13, 13])
    moving = source ^ cc.box([0, -13, -13], [31, 13, 13])
    triangles = cc.caps.Solid.of(fixed).triangles
    triangles = triangles[np.all(abs(triangles[:, :, 0]) < 1e-8, axis=1)]
    cap = cc.CapSurface(triangles, [1, 0, 0])
    found = cap.register([0, 0])
    assert found is not None and found[2][0] == pytest.approx(0)
    transform, registration = cc._frame(cap, found, cap.u)
    result, checks = cc._exact(source, [fixed, moving], cap, "snap", ((), transform, registration))
    assert result is None and checks["buried_exterior_mm3"] > 1
    assert checks["stock_missing_mm3"] <= 1e-5
    # A requested height cannot move the actual triangle registration.
    assert np.asarray(registration["barycentric"]) @ triangles[registration["triangle"]] == pytest.approx(registration["point"])


def test_exhausted_shared_budget_leaves_every_connection_incomplete(shoulder_plan):
    source, plan = shoulder_plan
    cap = plan.caps.primary
    surface = cc.CapSurface(cap.points[cap.triangles], plan.caps.d)
    budget = cc.Budget(limits={**cc.profile()["placement"], "request_seconds": 0})
    with pytest.raises(cc.caps.Refusal) as error:
        cc.develop(source, [plan.pieces.rest.manifold, plan.pieces.piece.manifold], [surface, surface], "snap",
                   allow_exterior_changes=True, budget=budget)
    data = error.value.data["assessment"]
    assert not data["geometry_complete"]
    assert all(row["status"] == "budget_exhausted" for row in data["connections"])
    assert data["search"]["exact_checks"] == 0


def test_shared_proposal_timeout_stays_incomplete_with_a_live_request_budget():
    fixed = cc.box([-30, -20, -20], [0, 20, 20])
    moving = cc.box([0, -20, -20], [30, 20, 20])
    triangles = cc.caps.Solid.of(fixed).triangles
    triangles = triangles[np.all(abs(triangles[:, :, 0]) < 1e-8, axis=1)]
    surface = cc.CapSurface(triangles, [1, 0, 0])
    budget = cc.Budget(limits={**cc.profile()["placement"], "proposal_seconds": 0, "request_seconds": 120})
    with pytest.raises(cc.caps.Refusal) as error:
        cc.develop(fixed + moving, [fixed, moving], [surface, surface], "press", budget=budget)
    data = error.value.data["assessment"]
    assert not data["geometry_complete"]
    assert all(row["status"] == "budget_exhausted" and row["proposal_exhausted"] for row in data["connections"])
    assert data["search"]["elapsed_seconds"] < 120
    assert data["search"]["exact_checks"] == data["search"]["witnesses"] == 0


def test_actual_paired_footprint_preserves_triangles_and_rejects_another_contact():
    plus = np.array([[[-80, -20, 0], [80, -20, 0], [80, 20, 0]],
                     [[-80, -20, 0], [80, 20, 0], [-80, 20, 0]]], float)
    minus = np.array([[[-80, -20, 0], [-10, -20, 0], [-10, 20, 0]],
                      [[-80, -20, 0], [-10, 20, 0], [-80, 20, 0]]], float)
    cap = cc.CapSurface(plus, [0, 0, 1], paired_triangles=minus)
    assert np.array_equal(cap.triangles, plus)
    assert cap.register([20, 0]) is None
    triangle, weights, point = cap.register([-45, 0])
    assert point == pytest.approx(weights @ plus[triangle])
    assert cap.footprint.area == pytest.approx(70 * 40)
    empty = cc.CapSurface(plus, [0, 0, 1], paired_triangles=minus + [200, 0, 0])
    assert list(empty.centers(cc.profile()["placement"]["radial_fractions"])) == []


def test_full_source_stock_cannot_substitute_for_the_named_host_pair():
    upper = cc.box([-80, -20, 0], [80, 20, 25])
    left = cc.box([-80, -20, -25], [-10, 20, 0])
    right = cc.box([10, -20, -25], [80, 20, 0])
    triangles = cc.caps.Solid.of(upper).triangles
    triangles = triangles[np.all(abs(triangles[:, :, 2]) < 1e-8, axis=1)]
    cap = cc.CapSurface(triangles, [0, 0, 1], hosts=(0, 1))
    transform, registration = cc._frame(cap, cap.register([20, 0]), cap.u)
    result, checks = cc._exact(upper + left + right, [left, upper, right], cap, "press", ((), transform, registration))
    assert result is None and checks["stock_missing_mm3"] <= 1e-5
    assert checks["paired_stock_missing_mm3"] > 500


def test_press_cannot_waive_a_rigid_core_collision_with_an_unrelated_host():
    fixed = cc.box([-30, -20, -20], [0, 20, 20])
    moving = cc.box([0, -20, -20], [30, 20, 20])
    obstruction = cc.box([-2, -.5, -.5], [2, .5, .5])
    triangles = cc.caps.Solid.of(fixed).triangles
    triangles = triangles[np.all(abs(triangles[:, :, 0]) < 1e-8, axis=1)]
    cap = cc.CapSurface(triangles, [1, 0, 0])
    transform, registration = cc._frame(cap, cap.register([0, 0]), cap.u)
    result, checks = cc._exact(fixed + moving, [fixed, moving, obstruction], cap, "press", ((), transform, registration))
    assert result is None and checks["paired_stock_missing_mm3"] <= 1e-5
    assert checks["host_host_overlap_mm3"] <= 1e-5
    assert checks["rigid_core_host_overlap_mm3"] == pytest.approx(4)
    assert checks["unrelated_key_host_overlap_mm3"] == pytest.approx(4)
    assert checks["unauthorized_press_interference_mm3"] == pytest.approx(4)


def press_witness_scene(extra=()):
    fixed = cc.box([-14.5, -20, -20], [0, 20, 20])
    moving = cc.box([0, -20, -20], [14.5, 20, 20])
    triangles = cc.caps.Solid.of(fixed).triangles
    triangles = triangles[np.all(abs(triangles[:, :, 0]) < 1e-8, axis=1)]
    surface = cc.CapSurface(triangles, [1, 0, 0])
    frame, registration = cc._frame(surface, surface.register([0, 0]), surface.v)
    hosts = [fixed, moving, *extra]
    source = cc.union(*hosts)
    result, checks = cc._exact(source, hosts, surface, "press", ((), frame, registration))
    assert result is not None and checks["rigid_core_host_overlap_mm3"] <= cc.VOLUME_TOL
    return source, hosts, surface, ((), frame, registration), result


def test_press_core_witness_checks_both_retained_hosts_without_claiming_rib_motion():
    _, _, surface, _, (edited, world, registration) = press_witness_scene()
    witness = cc._witness(edited, world, surface, "press", registration)
    assert witness["status"] == "partial_core_clearance"
    assert witness["geometry_status"] == "rigid_core_paths_clear"
    assert witness["core_clearance_pass"] and not witness["complete"]
    assert witness["first_host"] == 0 and witness["second_host"] == 1
    assert [branch["retained_host"] for branch in witness["retained_host_branches"]] == [0, 1]
    stages = witness["core_overlaps_mm3"]
    assert set(stages) == {"seated", "first_seat_with_second_host_open", "second_host_closure_over_plug",
                           "complete_second_host_closure_and_separation", "first_host_retained_extraction",
                           "second_host_retained_separation", "second_host_retained_extraction"}
    assert all(value <= cc.VOLUME_TOL for stage in stages.values() for value in stage.values())
    assert set(stages["second_host_retained_extraction"]) == {"0", "1"}
    bounds = witness["path_bounds_mm"]
    assert bounds["plug_entry_and_extraction"] == pytest.approx(28)
    assert bounds["second_host_open_translation"] == pytest.approx(57)
    assert bounds["first_seat_gap_to_open_second_host"] >= 2
    assert bounds["second_retained_extraction_gap_to_stationary_hosts"] == pytest.approx(16)
    controls = witness["undeformed_rib_controls_mm3"]
    assert controls["seated"]["0"] == pytest.approx(6.3786666667)
    assert controls["first_seat_with_second_host_open"]["0"] > 30
    assert controls["second_host_retained_separation"]["0"] > 30
    assert controls["second_host_retained_extraction"]["1"] > 30
    for field in ("retention_n", "insertion_n", "extraction_n", "rib_deformation", "host_wear",
                  "full_actual_tool", "grip", "holding_reaction", "first_seat_positioning",
                  "actual_retained_host", "fracture_remnant_recovery"):
        assert witness[field] is None


def test_press_core_witness_rejects_a_seated_clear_returned_host_on_the_path():
    obstacle = cc.box([20, -1, -1], [21, 1, 1])
    _, _, surface, _, (edited, world, registration) = press_witness_scene([obstacle])
    witness = cc._witness(edited, world, surface, "press", registration)
    assert witness["core_overlaps_mm3"]["seated"] == pytest.approx({"0": 0, "1": 0, "2": 0})
    assert not witness["core_clearance_pass"] and not witness["complete"]
    assert witness["geometry_status"] == "rigid_core_collision"
    stages = witness["core_overlaps_mm3"]
    assert stages["first_seat_with_second_host_open"]["2"] == pytest.approx(4)
    assert stages["first_host_retained_extraction"]["2"] == pytest.approx(4)
    assert stages["second_host_retained_separation"]["2"] == pytest.approx(4)
    assert stages["complete_second_host_closure_and_separation"]["2"] == pytest.approx(4)
    assert set(stages["second_host_retained_extraction"]) == {"0", "1", "2"}


def test_press_core_failure_retries_the_bounded_pool_and_preserves_diagnostics(monkeypatch):
    obstacle = cc.box([20, -1, -1], [21, 1, 1])
    source, hosts, surface, candidate, _ = press_witness_scene([obstacle])
    # Two actual identical placements retain the same measured obstruction.
    # The witness gate must try the second and exhaust the pool, not accept one.
    monkeypatch.setattr(cc, "_proposals", lambda *args: ([candidate, candidate], 2, False))
    budget = cc.Budget()
    with pytest.raises(cc.caps.Refusal) as error:
        cc.develop(source, hosts, [surface], "press", budget=budget)
    data = error.value.data["assessment"]
    assert not data["geometry_complete"] and not data["ready"] and not data["production_apply"]
    assert budget.exact_checks == budget.witnesses == 2
    row = data["connections"][0]
    assert row["status"] == "exact_placement_failed" and len(row["failures"]) == 2
    for failure in row["failures"]:
        witness = failure["witness"]
        assert witness["status"] == "cad_core_collision"
        assert witness["core_overlaps_mm3"]["first_seat_with_second_host_open"]["2"] == pytest.approx(4)


@pytest.mark.parametrize("phase", ["before_exact", "after_exact", "after_witness"])
def test_late_candidate_retains_artifacts_and_stops_at_the_earliest_deadline(tmp_path, monkeypatch, phase):
    import time

    source, hosts, surface, candidate, _ = press_witness_scene()
    monkeypatch.setattr(cc, "_proposals", lambda *args: ([candidate, candidate], 2, False))
    budget = cc.Budget()
    development = cc.develop(source, hosts, [surface], "press", budget=budget)
    outputs = cc.write_development(development, tmp_path)
    files = {f.name: f.read_bytes() for f in tmp_path.iterdir() if f.is_file()}
    development.data["admission"] = {"retry_connections": [0], "status": "refused", "reasons": []}
    initial = (budget.started, budget.exact_checks, budget.witnesses, budget.centers)
    calls, deadlines = [], []
    exact, witness = cc._exact, cc._witness

    def expire():
        budget.witness_deadline = time.monotonic() - .01
        deadlines.append(budget.witness_deadline)

    def observed_exact(*args):
        calls.append("exact")
        result = exact(*args)
        if phase == "after_exact":
            expire()
        return result

    def observed_witness(*args):
        calls.append("witness")
        result = witness(*args)
        if phase == "after_witness":
            expire()
        return result

    monkeypatch.setattr(cc, "_exact", observed_exact)
    monkeypatch.setattr(cc, "_witness", observed_witness)
    if phase == "before_exact":
        expire()
    following = cc.advance_candidate(development, outputs, tmp_path)
    assert following is None and development.continuation is None
    assert not budget.expired() and budget.started == initial[0]
    assert budget.witness_deadline == deadlines[0] and len(deadlines) == 1
    assert calls == {"before_exact": [], "after_exact": ["exact"], "after_witness": ["exact", "witness"]}[phase]
    assert budget.exact_checks == initial[1] + (phase != "before_exact")
    assert budget.witnesses == initial[2] + (phase == "after_witness")
    assert budget.centers == initial[3]
    assert files == {f.name: f.read_bytes() for f in tmp_path.iterdir() if f.is_file()}
    assert development.data["admission"]["status"] == "refused"
    assert development.data["admission"]["search_status"] == "incomplete"
    assert all(row["status"] == "budget_exhausted" for row in development.data["admission"]["continuation"]["connections"])
    assert all(not development.data[flag] for flag in ("ready", "complete", "production_apply"))
    (tmp_path / "deadline-continuation.json").write_text(json.dumps({"phase": phase, "calls": calls,
        "initial": initial, "deadline": budget.witness_deadline, "data": development.data}, allow_nan=False, indent=2))


def test_multiple_contacts_share_the_64_center_and_12_exact_budgets(shoulder_plan):
    source, plan = shoulder_plan
    cap = plan.caps.primary
    surfaces = [cc.CapSurface(cap.points[cap.triangles], plan.caps.d, index=i) for i in range(2)]
    budget = cc.Budget(limits={**cc.profile()["placement"], "exact_checks": 0})
    with pytest.raises(cc.caps.Refusal) as error:
        cc.develop(source, [plan.pieces.rest.manifold, plan.pieces.piece.manifold], surfaces, "snap",
                   allow_exterior_changes=True, budget=budget)
    data = error.value.data["assessment"]
    assert [row["center_count"] for row in data["connections"]] == [32, 32]
    assert sum(row["proposal_count"] for row in data["connections"]) == 256
    assert data["search"]["centers"] == 64 and data["search"]["exact_checks"] == 0
    assert all(row["status"] == "budget_exhausted" for row in data["connections"])


def test_rotated_actual_cap_keeps_exported_relation_axes_and_closed_mesh(tmp_path):
    fixed = cc.box([-30, -20, -20], [0, 20, 20])
    moving = cc.box([0, -20, -20], [30, 20, 20])
    source = fixed + moving
    angle = np.deg2rad(37)
    rotation = np.array([[np.cos(angle), -np.sin(angle), 0], [np.sin(angle), np.cos(angle), 0], [0, 0, 1]])
    transform = np.column_stack([rotation, [10, 20, -13]])
    triangles = cc.caps.Solid.of(fixed).triangles
    triangles = triangles[np.all(abs(triangles[:, :, 0]) < 1e-8, axis=1)]
    triangles = triangles @ rotation.T + transform[:, 3]
    surface = cc.CapSurface(triangles, rotation @ [1, 0, 0])
    result = cc.develop(source.transform(transform), [h.transform(transform) for h in (fixed, moving)],
                        [surface], "snap", allow_exterior_changes=True)
    frame = np.asarray(result.data["connections"][0]["registration"]["frame"])
    assert frame[:, 0] == pytest.approx(rotation @ [1, 0, 0])
    for side, relation in enumerate(result.data["relations"]):
        assert relation["axis"] == pytest.approx(frame[:, 2])
        assert relation["flex"]["axis"] == pytest.approx(frame[:, 1])
        assert relation["flex"]["bend"] == pytest.approx((1 if side == 0 else -1) * frame[:, 0])
    target = tmp_path / "rotated-key.stl"
    cc.export_solid(result.connectors[0], target)
    exported = trimesh.load(target, force="mesh")
    assert exported.is_watertight
    assert ((to_manifold(exported) - result.connectors[0]) + (result.connectors[0] - to_manifold(exported))).volume() <= .001


def _in_process_cut_witness(development, context, outputs, out_dir, deadline):
    """Run the exact world/final-body math in-process for pure profile/load/admission unit tests."""
    import os
    from clay_py.mechanics_world import pack_bodies, unpack_bodies

    final_spec, bodies, evidence = cc._world_inputs(development, context, outputs, out_dir)
    jobs = cc._world_jobs(final_spec, bodies)
    packed = pack_bodies(bodies)
    restored = unpack_bodies(packed)
    transport = [{"id": p["id"], "accuracy": p["accuracy"], "dtype": str(p["vertices"].dtype)} for p in packed]
    answer = {
        "evidence": evidence, "stages": len(jobs), "transport": transport,
        "checks": [cc.evaluate_world_stage(final_spec, restored, job, deadline) for job in jobs],
        "workers": 1, "worker_pids": [os.getpid()], "launcher_pid": os.getpid(),
        "lifetime_guard_pid": os.getpid(), "start_method": "forkserver", "initializer": "_work_init",
    }
    if development.assessment is not None:
        answer["assessment"] = cc.assess_final_bodies(final_spec, restored, development.assessment, deadline)
    return answer


@pytest.fixture
def profile_fixture(tmp_path, monkeypatch):
    from clay_py import mechanics_pool

    module_spec = importlib.util.spec_from_file_location("analytic_profile_fixture", FIXTURES / "profile_load.py")
    module = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(module)
    monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", _in_process_cut_witness)

    def make(**opts):
        fixture = module.Fixture(tmp_path / "profile", **opts)
        monkeypatch.setattr(cc, "PROFILE_FILE", fixture.file)
        return fixture, module

    return make


@pytest.mark.parametrize("kind", ["snap", "press"])
@pytest.mark.parametrize("heavy", [False, True])
def test_profile_load_matches_independent_analytic_constants(profile_fixture, kind, heavy):
    fixture, oracle = profile_fixture(kind=kind, heavy=heavy)
    req = fixture.request()
    fixture.bind(req)
    result, development, _ = fixture.assess(req)
    assert result["status"] == ("refused" if heavy else "passed"), result
    expected = oracle.HEAVY if heavy else oracle.LIGHT
    assert len(result["load"]["instances"]) == 3
    assert all((d["force_n"], d["moment_nm"]) == pytest.approx(expected, abs=1e-10) for d in result["load"]["demands"])
    assert result["load"]["safety_factor"] == 3
    assert result["load"]["component"] == ["source"]
    assert all(not result[field] and not development.data[field] for field in ("complete", "ready", "production_apply"))
    assert "qualified stock containment" in result["unresolved"]
    json.dumps(result, allow_nan=False)


@pytest.fixture
def stock_fixture(tmp_path, monkeypatch):
    module_spec = importlib.util.spec_from_file_location("stock_membership_fixture", FIXTURES / "stock_membership.py")
    module = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(module)
    fixture = module.Fixture(tmp_path / "stock")
    monkeypatch.setattr(cc, "PROFILE_FILE", fixture.file)
    req = fixture.request()
    fixture.bind(req)
    return fixture, req


@pytest.mark.parametrize("transformed", [False, True])
def test_stock_keeps_distinct_per_host_original_and_final_envelopes(stock_fixture, transformed):
    fixture, req = stock_fixture
    if transformed:
        fixture.frame = np.array([[0, -1, 0, 11], [1, 0, 0, -7], [0, 0, 1, 3]])
    development = fixture.development()
    assert [s.volume() for s in development.original_hosts] == pytest.approx([180, 180])
    assert [s.volume() for s in development.hosts] == pytest.approx([176, 176])
    result = fixture.assess_development(req, development)
    assert result["status"] == "passed", result
    assert [(c["host"], c["original_missing_mm3"], c["final_missing_mm3"]) for c in result["checks"]] == [(0, 0, 0), (1, 0, 0)]
    assert all(set(c["bounds"]) == set(cc.STOCK_BOUNDS) for c in result["checks"])
    assert all(not result[field] and not development.data[field] for field in ("complete", "ready", "production_apply"))
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("case,expected", [("original", (1, 0)), ("final", (0, 1)), ("shell", (48, 0)), ("wrong_host", (48, 44))])
def test_stock_cavities_shells_and_wrong_hosts_never_borrow_the_union(stock_fixture, case, expected):
    fixture, req = stock_fixture
    development = fixture.development()
    if case == "original":
        development.original_hosts[0] -= cc.box([-3, 0, 3], [-2, 1, 4])
    elif case == "final":
        development.hosts[0] -= cc.box([-4, 0, 1], [-3, 1, 2])
    elif case == "shell":
        development.original_hosts[0] -= cc.box([-4.5, -2.5, .5], [-.5, 2.5, 5.5])
    else:
        development.data["connections"][0]["hosts"] = [1, 0]
    result = fixture.assess_development(req, development)
    assert result["status"] == "refused", result
    check = result["checks"][0]
    assert (check["original_missing_mm3"], check["final_missing_mm3"]) == pytest.approx(expected)
    assert result["reasons"][0]["connection"] == 0
    assert result["reasons"][0]["host"] == (1 if case == "wrong_host" else 0)


def test_stock_rechecks_earlier_connections_against_all_final_edits_and_connectivity(stock_fixture):
    fixture, req = stock_fixture
    development = fixture.development()
    development.data["connections"].append(copy.deepcopy(development.data["connections"][0]))
    development.connectors.append(development.connectors[0])
    development.solids.append(development.solids[0])
    development.hosts[0] -= cc.box([-4, 0, 1], [-3, 1, 2])
    result = fixture.assess_development(req, development)
    assert result["status"] == "refused", result
    assert {(c["connection"], c["host"]) for c in result["checks"] if c["final_missing_mm3"] == pytest.approx(1)} == {(0, 0), (1, 0)}
    development = fixture.development()
    development.hosts[0] -= cc.box([-4.75, -3, 0], [-4.5, 3, 6])
    result = fixture.assess_development(req, development)
    assert result["status"] == "refused", result
    assert all(c["final_missing_mm3"] == 0 for c in result["checks"])
    assert result["reasons"][0]["field"] == "final_connectivity"


def test_stock_checks_every_explicit_directional_corner(stock_fixture):
    fixture, req = stock_fixture
    fixture.add_directional_corner()
    assert fixture.assess_development(req, fixture.development())["status"] == "passed"
    development = fixture.development()
    trim = cc.box([-.875, -3, 0], [0, 3, 6])
    development.original_hosts[0] -= trim
    development.hosts[0] -= trim
    result = fixture.assess_development(req, development)
    assert result["status"] == "refused", result
    a = [c for c in result["checks"] if c["host"] == 0]
    assert np.asarray([(c["original_missing_mm3"], c["final_missing_mm3"]) for c in a]) == pytest.approx(np.array([[0, 0], [2, 2]]))


def test_stock_keeps_first_layer_corners_in_the_full_combination_set(stock_fixture):
    fixture, req = stock_fixture
    fixture.add_directional_corner()
    fixture.row["errors_mm"]["first_layer_z"] = [0., .125]
    for host in fixture.row["stock"]:
        extra = copy.deepcopy(host["membership"]["corners"])
        for corner in extra:
            corner["errors_mm"]["first_layer_z"] = .125
        host["membership"]["corners"] += extra
    fixture.save()
    result = fixture.assess_development(req, fixture.development())
    assert result["status"] == "passed" and len(result["checks"]) == 8, result
    fixture.row["stock"][0]["membership"]["corners"].pop()
    fixture.save()
    assert fixture.assess_development(req, fixture.development())["status"] == "unavailable"


def test_stock_free_edge_bound_has_its_own_retained_solid(stock_fixture):
    fixture, req = stock_fixture
    corner = fixture.row["stock"][0]["membership"]["corners"][0]
    # Synthetic 1 mm material reach from X=-1.5, independently of the RA box.
    margin = cc.box([-1.5, -.25, 2.75], [-.5, .25, 3.25])
    final = cc.load_exact_solid(fixture.folder / corner["final"]["file"]) + margin
    corner["final"] = fixture.mesh("synthetic-free-edge-final.stl", final)
    corner["bounds"]["free_edge_mm"]["solid"] = fixture.mesh("synthetic-free-edge-margin.stl", margin)
    fixture.save()
    assert fixture.assess_development(req, fixture.development())["status"] == "passed"
    development = fixture.development()
    development.hosts[0] -= cc.box([-.75, -3, 0], [0, 3, 6])
    result = fixture.assess_development(req, development)
    assert result["status"] == "refused", result
    assert result["checks"][0]["original_missing_mm3"] == 0
    assert result["checks"][0]["final_missing_mm3"] == pytest.approx(.0625)


@pytest.mark.parametrize("bound_name,side,transformed,epsilon", [
    (name, side % 2, False, 7.5e-6) for side, name in enumerate(cc.STOCK_BOUNDS)
] + [("free_edge_mm", 1, True, 7.5e-6), ("free_edge_mm", 0, False, 3e-6)])
def test_stock_checks_each_bound_directly_against_registered_final_host(stock_fixture, bound_name, side, transformed, epsilon):
    fixture, req = stock_fixture
    original = cc.box([-6, -2, -1], [0, 2, 1])
    final = original - cc.box([-5, -1, -.5], [-1, 1, 1])
    bound = cc.box([-.5, -.5, -.5], [epsilon, .5, .5])
    removal = cc.box([-epsilon, -.5, -.5], [0, .5, .5])
    control = np.column_stack([np.eye(3), np.zeros(3)])
    if transformed:
        fixture.frame = np.array([[0, -1, 0, 13], [1, 0, 0, -7], [0, 0, 1, 5]])
        control = np.array([[0, 0, 1, 2], [1, 0, 0, -3], [0, 1, 0, 4]])
    placement = np.column_stack([fixture.frame[:, :3] @ control[:, :3],
                                 fixture.frame[:, :3] @ control[:, 3] + fixture.frame[:, 3]])
    development = fixture.development()
    for index, host in enumerate(fixture.row["stock"]):
        before, retained = (original, final) if index == 0 else (original.mirror([1, 0, 0]), final.mirror([1, 0, 0]))
        original_file = fixture.mesh(f"composed-original-{index}.stl", before)
        final_file = fixture.mesh(f"composed-final-{index}.stl", retained)
        host.update(solid=original_file, origin_mm=control[:, 3].tolist(), axes=control[:, :3].tolist())
        host["membership"].update(origin_mm=host["origin_mm"], axes=host["axes"])
        section = next(s for s in fixture.row["capacities"]["sections"] if s["id"] == f"host_{index}")
        section.update(origin_mm=host["origin_mm"], axes=host["axes"])
        corner = host["membership"]["corners"][0]
        corner.update(original=original_file, final=final_file,
                      bounds={name: {"minimum_mm": host[name], "solid": final_file} for name in cc.STOCK_BOUNDS})
        actual = retained
        if index == side:
            required = bound if index == 0 else bound.mirror([1, 0, 0])
            loss = removal if index == 0 else removal.mirror([1, 0, 0])
            corner["bounds"][bound_name]["solid"] = fixture.mesh("composed-bound.stl", required)
            actual -= loss
        development.original_hosts[index] = before.transform(placement)
        development.hosts[index] = actual.transform(placement)
    fixture.save()
    result = fixture.assess_development(req, development)
    evidence = {"assessment": result, "profile_load": development.data["profile_load"]}
    (fixture.folder / "composed-bound-assessment.json").write_text(json.dumps(evidence, allow_nan=False, indent=2))
    assert cc.VOLUME_TOL == 1e-5
    expected = 2 * epsilon
    assert result["status"] == ("refused" if expected > 1e-5 else "passed"), evidence
    check = next(c for c in result["checks"] if c["host"] == side)
    observed = check["bounds"][bound_name]
    assert check["final_missing_mm3"] == pytest.approx(epsilon, abs=1e-11)
    assert observed["envelope_missing_mm3"] == pytest.approx(epsilon, abs=1e-11)
    assert observed["final_missing_mm3"] == pytest.approx(expected, abs=1e-11)
    assert observed["missing_volume_units"] == "mm3" and observed["tolerance_mm3"] == 1e-5
    assert observed["solid"] == fixture.row["stock"][side]["membership"]["corners"][0]["bounds"][bound_name]["solid"]
    assert all(c["bounds"][name]["final_missing_mm3"] <= 1e-5 for c in result["checks"]
               for name in cc.STOCK_BOUNDS if c["host"] != side or name != bound_name)
    if expected > 1e-5:
        reason, = result["reasons"]
        assert reason == {"stage": "stock", "connection": 0, "host": side,
                          "field": f"stock.{side}.membership.corners.0.bounds.{bound_name}.final_missing_mm3",
                          "value": observed["final_missing_mm3"], "bound": 1e-5}
    assert all(not result[field] for field in ("complete", "ready", "production_apply"))


@pytest.mark.parametrize("case", ["frame", "nonfinite_frame", "hosts", "missing_hosts", "empty"])
@pytest.mark.parametrize("after_valid_connection", [False, True])
def test_stock_connection_errors_do_not_inherit_a_previous_host(stock_fixture, case, after_valid_connection):
    fixture, _ = stock_fixture
    development = fixture.development()
    connections = development.data["connections"]
    connection_index = 0
    if after_valid_connection:
        if case == "empty":
            assert cc._assess_stock(fixture.row, development)["status"] == "passed"
        else:
            connections.append(copy.deepcopy(connections[0]))
            connection_index = 1
    if case == "empty":
        development.data["connections"] = []
        connection_index = None
    elif case == "frame":
        connections[connection_index]["registration"]["frame"] = [[1, 0, 0, 0], [0, 1, 0, 0]]
    elif case == "nonfinite_frame":
        connections[connection_index]["registration"]["frame"][0][0] = float("nan")
    elif case == "hosts":
        connections[connection_index]["hosts"] = [0, 0]
    else:
        del connections[connection_index]["hosts"]
    result = cc._assess_stock(fixture.row, development)
    (fixture.folder / "connection-error-assessment.json").write_text(json.dumps(result, allow_nan=False, indent=2))
    assert result["status"] == "unavailable", result
    reason, = result["reasons"]
    assert reason["connection"] == connection_index and reason["host"] is None, reason
    assert all(not result[field] for field in ("complete", "ready", "production_apply"))
    json.dumps(result, allow_nan=False)


def test_stock_cannot_pass_a_collapsed_finite_control_origin(stock_fixture):
    fixture, req = stock_fixture
    origin = [1e100, 0, 0]
    fixture.row["stock"][0]["origin_mm"] = origin
    fixture.row["stock"][0]["membership"]["origin_mm"] = origin
    next(s for s in fixture.row["capacities"]["sections"] if s["id"] == "host_0")["origin_mm"] = origin
    fixture.save()
    result = fixture.assess_development(req, fixture.development())
    assert result["status"] != "passed", result
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("case", ["missing", "unknown", "duplicate", "frame", "origin_bool", "axes_bool", "corner_bool",
                                   "bound", "bound_shape", "missing_bound", "tampered", "bytes", "file", "original_hosts"])
def test_stock_refuses_unknown_corner_frame_bound_or_artifact(stock_fixture, case):
    fixture, req = stock_fixture
    fixture.add_directional_corner()
    host = fixture.row["stock"][0]
    corner = host["membership"]["corners"][0]
    development = fixture.development()
    if case == "missing":
        host["membership"]["corners"].pop()
    elif case == "unknown":
        corner["errors_mm"]["x"] = .5
    elif case == "duplicate":
        host["membership"]["corners"][1] = copy.deepcopy(corner)
    elif case == "frame":
        host["membership"]["origin_mm"] = [10, 0, 0]
    elif case == "origin_bool":
        host["membership"]["origin_mm"] = [False, 0, 0]
    elif case == "axes_bool":
        host["membership"]["axes"] = [[True, 0, 0], [0, True, 0], [0, 0, True]]
    elif case == "corner_bool":
        corner["errors_mm"]["first_layer_z"] = False
    elif case == "bound":
        corner["bounds"]["root_mm"]["minimum_mm"] = 2.
    elif case == "bound_shape":
        corner["bounds"]["root_mm"]["solid"] = fixture.mesh("synthetic-wrong-bound.stl", cc.box([100, 100, 100], [101, 101, 101]))
    elif case == "missing_bound":
        corner["bounds"].pop("root_mm")
    elif case == "tampered":
        corner["final"]["sha256"] = "0" * 64
    elif case == "bytes":
        (fixture.folder / corner["final"]["file"]).write_bytes(b"changed after its recorded SHA256")
    elif case == "file":
        (fixture.folder / corner["final"]["file"]).unlink()
    else:
        development.original_hosts = []
    fixture.save()
    result = fixture.assess_development(req, development)
    assert result["status"] == "unavailable", result
    assert result["reasons"]
    assert all(not result[field] for field in ("complete", "ready", "production_apply"))
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("path,value", [
    (("schema",), 2), (("status",), "development"), (("revision",), None),
    (("generator_sha256",), "0" * 64), (("geometry_sha256", "key"), "0" * 64),
    (("host_materials",), ["pla", "pla"]), (("connector_material",), "pla"),
    (("materials", "synthetic_measured_product", "product"), "pla"),
    (("materials", "synthetic_measured_product", "density_upper_g_cm3"), None),
    (("materials", "synthetic_measured_product", "model_material"), "unknown"),
    (("process", "nozzle_mm"), .6), (("process", "layer_mm"), None),
    (("process", "slicer_sha256"), "unknown"), (("evidence", "date"), "unknown"),
    (("orientations", "hosts", 0, "rotations_deg"), [[17, 23, 31]]),
    (("orientations", "connector", "rotations_deg"), [[17, 23, 31]]),
    (("errors_mm", "x"), [.2, -.2]), (("errors_mm", "first_layer_x"), [float("nan"), .1]),
    (("tool", "mesh", "sha256"), "0" * 64), (("tool", "stroke_mm"), None),
    (("stock", 0, "solid", "sha256"), "0" * 64), (("stock", 0, "root_mm"), 0),
    (("environment", "temperature_c"), [30, 40]), (("environment", "dwell_hours"), None),
    (("repair", "evidence", "sha256"), "0" * 64), (("evidence", "package", "sha256"), "0" * 64),
    (("capacities", "basis"), "already_factored"), (("capacities", "sections", 0, "combined"), {}),
    (("capacities", "sections", 0, "hold_n"), None),
])
def test_profile_rejects_missing_malformed_and_mismatched_governing_values(profile_fixture, path, value):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    target = fixture.row
    for key in path[:-1]:
        target = target[key]
    target[path[-1]] = value
    fixture.save()
    result, _, _ = fixture.assess(req)
    assert result["status"] == "unavailable", result
    assert result["reasons"] and all(set(reason) == {"stage", "field", "value", "bound"} for reason in result["reasons"])
    json.dumps(result, allow_nan=False)
    assert "load" not in result


def test_profile_cannot_raise_existing_material_strain_limit(profile_fixture):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    fixture.row["capacities"].update(tight_strain=.04, material_strain_limit=.1)
    fixture.save()
    result, _, _ = fixture.assess(req)
    assert result["status"] == "unavailable"
    assert result["reasons"][0]["field"] == "capacities.material_strain_limit"
    assert result["reasons"][0]["bound"]["applicable_strain_once"] == .02


def test_load_uses_all_raw_sections_and_one_factor_with_a_separate_snap_floor(profile_fixture):
    fixture, oracle = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    for section in fixture.row["capacities"]["sections"]:
        section.update(force_n=3.6, hold_n=5.)
        section["combined"]["force_n"] = 3.6
    fixture.save()
    assert fixture.assess(req)[0]["status"] == "passed"
    fixture.row["capacities"]["sections"][-1]["hold_n"] = 4.999
    fixture.save()
    assert fixture.assess(req)[0]["status"] == "refused"
    fixture.row["capacities"]["sections"][-1]["hold_n"] = 5.
    fixture.row["capacities"]["sections"][0]["combined"]["moment_nm"] = oracle.LIGHT[1] - .000001
    fixture.save()
    result = fixture.assess(req)[0]
    assert result["status"] == "refused"
    assert {d["section"] for d in result["load"]["demands"] if not d["passed"]} == {"host_0"}


def test_load_preserves_complete_cycle_grounds_and_disconnected_neighbor(profile_fixture):
    fixture, _ = profile_fixture(kind="press")
    req = fixture.request()
    # Positive-volume attached hardware/context all need measured product density.
    path = fixture.folder / "attached.stl"
    cc.export_solid(cc.box([-1, -1, -1], [1, 1, 1]), path)
    product = {"material": "synthetic_measured_product"}
    participants = [{"id": name, "role": role, "stl": str(path), "print": product}
                    for name, role in (("a", "context"), ("b", "hardware"), ("neighbor", "part"))]
    joints = [{"id": name, "type": "glue", "a": a, "b": b}
              for name, a, b in (("sa", "source", "a"), ("ab", "a", "b"), ("bs", "b", "source"))]
    snapshot = fixture.bind(req, participants=participants, joints=joints)
    snapshot["mechanics"]["ground"] = ["a", "b"]
    fixture_module = importlib.util.spec_from_file_location("context_cycle", FIXTURES / "context.py")
    context = importlib.util.module_from_spec(fixture_module)
    fixture_module.loader.exec_module(context)
    context.save(req, snapshot)
    result = fixture.assess(req)[0]
    assert result["load"]["component"] == ["a", "b", "source"]
    assert {v["object"] for v in result["load"]["instances"]} == {"a", "b", "@host/0", "@host/1", "@connector/0"}
    expected_force = 3.530394 + 3 * 9.80665 * .000016
    assert result["load"]["demands"][0]["force_n"] == pytest.approx(expected_force)


@pytest.mark.parametrize("case", ["unknown", "missing", "moving", "density", "parent_motion", "broken"])
def test_component_refuses_unknown_connectivity_motion_or_installed_material(profile_fixture, case):
    fixture, _ = profile_fixture(kind="press")
    req = fixture.request()
    participant = {"id": "attached", "role": "part", "stl": req["inputs"]["object"]["stl"],
                   "print": {"material": "unknown" if case == "density" else "synthetic_measured_product"}}
    joint = {"id": "attachment", "type": {"unknown": "invented", "moving": "hinge"}.get(case, "glue"),
             "a": "source", "b": "missing" if case == "missing" else "attached"}
    snapshot = fixture.bind(req, participants=[participant], joints=[joint])
    if case == "parent_motion":
        snapshot["scene"]["objects"][1]["motion"] = {"path": [1]}
        snapshot["mechanics"]["bodies"][1]["object"] = snapshot["scene"]["objects"][1]
    elif case == "broken":
        snapshot["mechanics"]["issues"] = [{"code": "invalid_joint", "objects": ["source", "attached"]}]
    context_module = importlib.util.spec_from_file_location("context_invalid_component", FIXTURES / "context.py")
    context = importlib.util.module_from_spec(context_module)
    context_module.loader.exec_module(context)
    context.save(req, snapshot)
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable", result
    assert result["reasons"][0]["stage"] in ("component", "load")


def test_installed_copies_and_control_origins_ignore_print_rotation(profile_fixture):
    fixture, oracle = profile_fixture(kind="press")
    req = fixture.request()
    transform = trimesh.transformations.rotation_matrix(.321, [1, 2, 3])
    transform[:3, 3] = [20.123456789, -5, 17]
    fixture.bind(req, copies=[transform.ravel().tolist()])
    result, _, _ = fixture.assess(req)
    assert result["status"] == "passed", result
    assert all((d["force_n"], d["moment_nm"]) == pytest.approx(oracle.LIGHT, abs=1e-10) for d in result["load"]["demands"])
    fixture.bind(req, copies=[transform.ravel().tolist(), transform.ravel().tolist()])
    result, _, _ = fixture.assess(req)
    assert len(result["load"]["instances"]) == 6
    assert all((d["force_n"], d["moment_nm"]) == pytest.approx(np.asarray(oracle.LIGHT) * 2, abs=1e-10) for d in result["load"]["demands"])
    assert {d["copy"] for d in result["load"]["demands"]} == {0, 1}


def test_load_excludes_test_print_and_spare_counts_and_follows_hardware_grips(profile_fixture):
    fixture, oracle = profile_fixture(kind="press")
    req = fixture.request()
    req["inputs"]["object"]["print"]["spares"] = 100
    path = fixture.folder / "gripped.stl"
    cc.export_solid(cc.box([-1, -1, -1], [1, 1, 1]), path)
    product = {"material": "synthetic_measured_product"}
    snapshot = fixture.bind(req, participants=[
        {"id": "hardware", "role": "hardware", "stl": str(path), "print": product},
        {"id": "test", "role": "part", "stl": req["inputs"]["object"]["stl"], "print": {**product, "test": True}},
        {"id": "neighbor", "role": "part", "stl": req["inputs"]["object"]["stl"], "print": {"material": "unknown"}},
    ], joints=[{"id": "test_joint", "type": "glue", "a": "source", "b": "test"},
               {"id": "test_neighbor", "type": "glue", "a": "test", "b": "neighbor"}])
    snapshot["mechanics"]["bodies"] = [b for b in snapshot["mechanics"]["bodies"] if b["id"] != "test"]
    snapshot["mechanics"]["links"] = [{"a": "source", "b": "hardware", "joint": None}] * 2
    context_spec = importlib.util.spec_from_file_location("exclusion_context", FIXTURES / "context.py")
    context = importlib.util.module_from_spec(context_spec)
    context_spec.loader.exec_module(context)
    context.save(req, snapshot)
    result = fixture.assess(req)[0]
    assert result["load"]["component"] == ["hardware", "source"]
    assert len(result["load"]["instances"]) == 4
    demand = result["load"]["demands"][0]
    assert demand["force_n"] == pytest.approx(oracle.LIGHT[0] + .000008 * 3 * 9.80665)
    assert demand["moment_nm"] == pytest.approx(oracle.LIGHT[1])


def test_registration_origins_and_absolute_levers_use_millimetres(profile_fixture):
    fixture, oracle = profile_fixture(kind="press")
    req = fixture.request()
    fixture.bind(req)
    context = cc.load_context(req)
    development = fixture.development(context=context)
    development.hosts[1] = development.hosts[1].translate([-100, 0, 0])
    folder = fixture.folder / "out"
    folder.mkdir(exist_ok=True)
    outputs = []
    for i, host in enumerate(development.hosts):
        filename = f"piece_{i + 1}.stl"
        cc.export_solid(host, folder / filename)
        outputs.append({"type": "mesh", "name": "piece", "file": filename, "print": {"rotate": [0, 0, 0]}})
    outputs += cc.write_development(development, folder, context=context)
    cc.bind_artifacts(development, outputs, folder, req["inputs"]["object"]["stl"])
    result = cc.assess_profile_load(development, context, outputs, out_dir=folder,
                                    budget=cc.Budget(limits=dict(fixture.placement)))
    assert result["status"] == "passed", result
    assert result["load"]["demands"][0]["moment_nm"] == pytest.approx(oracle.LIGHT[1])
    for section in fixture.row["capacities"]["sections"]:
        section["origin_mm"] = [20, 0, 0]
    for stock in fixture.row["stock"]:
        stock["origin_mm"] = [20, 0, 0]
    fixture.save()
    result = fixture.assess(req)[0]
    assert result["load"]["demands"][0]["origin_mm"] == [20, 0, 0]
    assert result["load"]["demands"][0]["moment_nm"] == pytest.approx(.09414384)
    assert result["load"]["demands"][0]["force_n"] == pytest.approx(oracle.LIGHT[0])


def test_parent_anchor_placement_does_not_add_supported_mass(profile_fixture):
    fixture, oracle = profile_fixture(kind="press")
    req = fixture.request()
    transform = trimesh.transformations.rotation_matrix(.41, [0, 1, 0])
    transform[:3, 3] = [20, 30, 40]
    snapshot = fixture.bind(req, copies=[transform.ravel().tolist()], participants=[
        {"id": "parent", "role": "context", "stl": req["inputs"]["object"]["stl"], "print": {"material": "unknown"}},
    ])
    snapshot["anchors"] = {"parent": {"mount": transform.ravel().tolist()}}
    snapshot["scene"]["objects"][0].update(parent="parent", anchor="mount")
    snapshot["mechanics"]["bodies"][0]["object"] = snapshot["scene"]["objects"][0]
    context_spec = importlib.util.spec_from_file_location("parent_context", FIXTURES / "context.py")
    context = importlib.util.module_from_spec(context_spec)
    context_spec.loader.exec_module(context)
    context.save(req, snapshot)
    result = fixture.assess(req)[0]
    assert result["status"] == "passed", result
    assert result["load"]["component"] == ["source"]
    assert (result["load"]["demands"][0]["force_n"], result["load"]["demands"][0]["moment_nm"]) == pytest.approx(oracle.LIGHT)


def test_finite_ramp_hold_stays_governing_and_press_needs_its_own_wear(profile_fixture):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    fixture.row["capacities"].update(catch_mode="finite_ramp", analytical_hold_n=4.9)
    fixture.save()
    assert fixture.assess(req)[0]["status"] == "refused"
    fixture.row["capacities"]["analytical_hold_n"] = 5.
    fixture.save()
    assert fixture.assess(req)[0]["status"] == "passed"
    fixture.kind = "press"
    req["params"]["joint"] = "press"
    fixture.row = fixture.make_row()
    fixture.row["capacities"].pop("host_wear")
    fixture.save()
    fixture.bind(req)
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and result["reasons"][0]["field"] == "capacities.host_wear"


def test_profile_cannot_resolve_generic_pla_from_the_printer_preset(profile_fixture):
    fixture, _ = profile_fixture(kind="press")
    req = fixture.request()
    snapshot = fixture.bind(req)
    req["inputs"]["object"]["print"]["material"] = "pla"
    req["inputs"]["object"]["material"] = "pla"
    snapshot["source"]["input"]["material"] = "pla"
    snapshot["mechanics"]["bodies"][0]["material"] = "pla"
    context_spec = importlib.util.spec_from_file_location("generic_product_context", FIXTURES / "context.py")
    context = importlib.util.module_from_spec(context_spec)
    context_spec.loader.exec_module(context)
    context.save(req, snapshot)
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable", result
    assert result["reasons"][0]["field"] == "host_materials"


def test_registered_control_frame_moves_with_the_complete_assembly(profile_fixture):
    fixture, oracle = profile_fixture(kind="press")
    req = fixture.request()
    fixture.bind(req)
    context = cc.load_context(req)
    development = fixture.development(context=context)
    transform = trimesh.transformations.rotation_matrix(np.pi / 2, [0, 0, 1])
    transform[:3, 3] = [200, 300, 10]
    development.hosts = [solid.transform(transform[:3]) for solid in development.hosts]
    development.connectors = [solid.transform(transform[:3]) for solid in development.connectors]
    development.solids = [{name: solid.transform(transform[:3]) for name, solid in solids.items()} for solids in development.solids]
    development.data["connections"][0]["registration"]["frame"] = transform[:3].tolist()
    folder = fixture.folder / "out"
    folder.mkdir(exist_ok=True)
    outputs = []
    for i, host in enumerate(development.hosts):
        filename = f"piece_{i + 1}.stl"
        cc.export_solid(host, folder / filename)
        outputs.append({"type": "mesh", "name": "piece", "file": filename, "print": {"rotate": [0, 0, 0]}})
    for mesh in development.original_meshes:
        mesh["vertices"] = (np.asarray(mesh["vertices"]) @ transform[:3, :3].T + transform[:3, 3]).tolist()
    outputs += cc.write_development(development, folder, context=context)
    cc.bind_artifacts(development, outputs, folder, req["inputs"]["object"]["stl"])
    result = cc.assess_profile_load(development, context, outputs, out_dir=folder,
                                    budget=cc.Budget(limits=dict(fixture.placement)))
    assert result["status"] == "passed", result
    demand = result["load"]["demands"][0]
    assert demand["origin_mm"] == pytest.approx([200, 300, 10])
    assert (demand["force_n"], demand["moment_nm"]) == pytest.approx(oracle.LIGHT)


def test_load_uses_volume_com_instead_of_the_vertex_mean(profile_fixture):
    fixture, _ = profile_fixture(kind="press")
    req = fixture.request()
    asymmetric = cc.union(cc.box([0, 0, 0], [10, 10, 10]), cc.box([20, 0, 0], [30, 20, 20]))
    path = fixture.folder / "asymmetric.stl"
    cc.export_solid(asymmetric, path)
    fixture.bind(req, participants=[{"id": "asymmetric", "role": "hardware", "stl": str(path),
                                   "print": {"material": "synthetic_measured_product"}}],
                 joints=[{"id": "attachment", "type": "glue", "a": "source", "b": "asymmetric"}])
    result = fixture.assess(req)[0]
    record = next(item for item in result["load"]["instances"] if item["object"] == "asymmetric")
    assert record["volume_mm3"] == pytest.approx(5000)
    assert record["mass_kg"] == pytest.approx(.005)
    assert record["com_mm"] == pytest.approx([21, 9, 9])


def test_profile_cannot_borrow_a_different_products_known_material_limit(profile_fixture):
    fixture, _ = profile_fixture()
    req = fixture.request()
    snapshot = fixture.bind(req)
    snapshot["mechanics"]["materials"]["other_product"] = {"strain_once": .1}
    fixture.row["materials"]["synthetic_measured_product"]["model_material"] = "other_product"
    fixture.row["capacities"].update(tight_strain=.04, material_strain_limit=.1)
    fixture.save()
    context_spec = importlib.util.spec_from_file_location("other_material_context", FIXTURES / "context.py")
    context = importlib.util.module_from_spec(context_spec)
    context_spec.loader.exec_module(context)
    context.save(req, snapshot)
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and result["reasons"][0]["field"] == "capacities.material_strain_limit"


@pytest.mark.parametrize("table", [None, {}, "unknown", float("nan")])
def test_profile_table_malformed_values_stay_unavailable(profile_fixture, table):
    fixture, _ = profile_fixture(kind="press")
    req = fixture.request()
    fixture.bind(req)
    fixture.file.write_text(json.dumps({"qualified_processes": table}))
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and result["reasons"][0]["field"] == "qualified_processes"
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("kind", ["glue", "invented", "hinge"])
@pytest.mark.parametrize("missing", ["a", "b"])
@pytest.mark.parametrize("absent", [False, True])
def test_component_keeps_relevant_raw_relations_with_missing_endpoints(profile_fixture, kind, missing, absent):
    fixture, oracle = profile_fixture(kind="press")
    req = fixture.request()
    joint = {"id": "broken", "type": kind, "a": "source", "b": "source"}
    if absent:
        joint.pop(missing)
    else:
        joint[missing] = None
    fixture.bind(req, joints=[joint])
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable", result
    reason = result["reasons"][0]
    assert reason["stage"] == "component"
    assert reason["field"] == "relation.broken." + ("endpoints" if kind == "glue" else "type")
    assert reason["value"] == ({"a": joint.get("a"), "b": joint.get("b")} if kind == "glue" else kind)
    assert reason["bound"]
    json.dumps(result, allow_nan=False)
    # The same raw defect outside the original source component is irrelevant.
    fixture.bind(req, joints=[{**joint, "a" if missing == "b" else "b": "disconnected"}])
    passed = fixture.assess(req)[0]
    assert passed["status"] == "passed", passed
    assert (passed["load"]["demands"][0]["force_n"], passed["load"]["demands"][0]["moment_nm"]) == pytest.approx(oracle.LIGHT)


@pytest.mark.parametrize("relation", [
    {"a": "source", "b": "source"},
    {"a": "source", "b": "attached", "hardware": "invented"},
])
def test_component_refuses_malformed_relevant_relation_endpoints(profile_fixture, relation):
    fixture, _ = profile_fixture(kind="press")
    req = fixture.request()
    fixture.bind(req, participants=[{"id": "attached", "role": "part", "stl": req["inputs"]["object"]["stl"],
                                    "print": {"material": "synthetic_measured_product"}}],
                 joints=[{"id": "broken", "type": "glue", **relation}])
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and result["reasons"][0]["stage"] == "component", result
    assert result["reasons"][0]["field"] == "relation.broken." + ("hardware" if "hardware" in relation else "endpoints")
    json.dumps(result, allow_nan=False)


def test_component_keeps_relevant_grips_with_missing_endpoints(profile_fixture):
    fixture, oracle = profile_fixture(kind="press")
    req = fixture.request()
    snapshot = fixture.bind(req)
    snapshot["mechanics"]["links"] = [{"a": "source", "b": None, "joint": None}]
    oracle.context_fixture.save(req, snapshot)
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and result["reasons"][0]["field"] == "link.endpoints", result
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("keys", [
    ("capacities",), ("capacities", "sections", 0), ("capacities", "sections", 0, "combined"),
    ("capacities", "sections", 0, "combined", "evidence"), ("capacities", "host_wear"),
    ("capacities", "evidence"),
])
@pytest.mark.parametrize("value", [1., {"nested": [float("nan")]}, {"nested": [float("inf")]}], ids=["unsupported", "nested-nan", "nested-inf"])
def test_profile_refuses_unsupported_and_nonfinite_nested_capacity_data(profile_fixture, keys, value):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    target = fixture.row
    for key in keys:
        target = target[key]
    target["unexpected_capacity_n"] = value
    fixture.save()
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and "load" not in result, result
    reason = result["reasons"][0]
    assert reason["stage"] == "profile" and "unexpected_capacity_n" in reason["field"]
    assert reason["bound"]
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("keys", [
    ("materials", "synthetic_measured_product", "density_upper_g_cm3"),
    ("stock", 0, "root_mm"), ("tool", "required_stroke_mm"), ("capacities", "insertion_n_max"),
    ("capacities", "sections", 0, "force_n"), ("stock", 0, "axes", 0, 0),
    ("tool", "window_axes", 0, 0), ("capacities", "sections", 0, "axes", 0, 0),
])
def test_profile_refuses_unrepresentable_integers_at_the_observed_field(profile_fixture, keys):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    target = fixture.row
    for key in keys[:-1]:
        target = target[key]
    target[keys[-1]] = 10**1000
    fixture.save()
    result = fixture.assess(req)[0]
    reason = result["reasons"][0]
    assert result["status"] == "unavailable" and reason["stage"] == "profile", result
    assert reason["field"] == ".".join(map(str, keys))
    assert "finite" in reason["bound"] and "3322 bits" in reason["value"]
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("keys,field", [
    (("stock", 0, "axes"), "stock.0.axes"), (("tool", "window_axes"), "tool.window_axes"),
    (("capacities", "sections", 0, "axes"), "sections.host_0.axes"),
])
@pytest.mark.parametrize("axes", [
    [["1", "0", "0"], ["0", "1", "0"], ["0", "0", "1"]],
    [[True, False, False], [False, True, False], [False, False, True]],
    [[1, 0, 0], [0, 1, 0]], [[2, 0, 0], [0, 1, 0], [0, 0, 1]],
], ids=["strings", "booleans", "shape", "nonorthonormal"])
def test_profile_requires_typed_numeric_frames_before_conversion(profile_fixture, keys, field, axes):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    target = fixture.row
    for key in keys[:-1]:
        target = target[key]
    target[keys[-1]] = axes
    fixture.save()
    result = fixture.assess(req)[0]
    reason = result["reasons"][0]
    assert result["status"] == "unavailable" and reason["stage"] == "profile", result
    assert reason["field"] == field and reason["value"] == axes and reason["bound"]
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("keys,field", [
    (("materials", "synthetic_measured_product", "density_upper_g_cm3"), "materials.synthetic_measured_product.density_upper_g_cm3"),
    (("stock", 0, "root_mm"), "stock.0.root_mm"), (("tool", "reaction_n_max"), "tool.reaction_n_max"),
    (("capacities", "sections", 0, "force_n"), "sections.host_0.force_n"),
    (("capacities", "host_wear", "maximum_mm"), "capacities.host_wear"),
    (("tool", "window_origin_mm", 0), "tool.window_origin_mm"),
])
@pytest.mark.parametrize("value", [True, "1"], ids=["boolean", "string"])
def test_profile_requires_typed_governing_numbers(profile_fixture, keys, field, value):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    target = fixture.row
    for key in keys[:-1]:
        target = target[key]
    target[keys[-1]] = value
    fixture.save()
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and result["reasons"][0]["stage"] == "profile", result
    assert result["reasons"][0]["field"] == field
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("copies,field", [(1, "demand"), (40, "mass_kg")])
def test_load_refuses_finite_inputs_whose_demand_exceeds_supported_arithmetic(profile_fixture, copies, field):
    fixture, _ = profile_fixture(kind="press")
    req = fixture.request()
    fixture.bind(req, copies=[np.eye(4).ravel().tolist()] * copies)
    fixture.row["materials"]["synthetic_measured_product"]["density_upper_g_cm3"] = 1e308
    fixture.save()
    result = fixture.assess(req)[0]
    assert result["status"] == "unavailable" and result["reasons"][0]["stage"] == "load", result
    assert result["reasons"][0]["field"] == field
    json.dumps(result, allow_nan=False)


@pytest.fixture
def emitted_world(stock_fixture):
    fixture, req = stock_fixture
    context = cc.load_context(req)
    development = fixture.development(context=context)
    folder = Path(req["out_dir"])
    folder.mkdir(parents=True, exist_ok=True)
    outputs = []
    for i, host in enumerate(development.hosts):
        filename = f"piece_{i + 1}.stl"
        cc.export_solid(host, folder / filename)
        outputs.append({"type": "mesh", "name": "piece", "file": filename, "print": {"rotate": [90,0,0]}})
    outputs += cc.write_development(development, folder, context=context)
    cc.bind_artifacts(development, outputs, folder, req["inputs"]["object"]["stl"])
    development.original_meshes = [{"vertices": np.asarray(s.to_mesh64().vert_properties)[:, :3].tolist(),
                                   "faces": np.asarray(s.to_mesh64().tri_verts).tolist()} for s in development.original_hosts]
    return fixture, development, context, outputs, folder


@pytest.fixture
def admission_inputs(emitted_world, monkeypatch):
    from clay_py import mechanics_pool

    fixture, development, context, outputs, folder = emitted_world
    monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", _in_process_cut_witness)
    cc.assess_profile_load(development, context, outputs, out_dir=folder, budget=cc.Budget())
    assert development.data["profile_load"]["status"] == "passed", development.data["profile_load"]
    assert development.data["stock_membership"]["status"] == "passed", development.data["stock_membership"]
    return fixture, development, context, outputs, folder


def test_admission_uses_emitted_stock_and_mass_instead_of_preexport_solids(emitted_world):
    fixture, development, context, outputs, folder = emitted_world
    assert development.hosts[0].volume() == 176
    # A 36 mm3 emitted host cannot borrow the retained 176 mm3 in-memory body.
    cc.export_solid(cc.box([-5, -3, 0], [-4, 3, 6]), folder / "piece_1.stl")
    cc.bind_artifacts(development, outputs, folder, context.snapshot["source"]["stl"])
    cc.assess_profile_load(development, context, outputs, out_dir=folder, budget=cc.Budget())
    data = development.data
    load, stock, world, play = data["profile_load"]["load"], data["stock_membership"], data["exact_world"], data["coupled_play"]
    assert [i["volume_mm3"] for i in load["instances"]] == [36., 176., 2.]
    assert load["demands"][0]["mass_kg"] == pytest.approx(214 / 1_000_000)
    first = next(c for c in stock["checks"] if c["host"] == 0)
    assert first["original_missing_mm3"] == 0 and first["final_missing_mm3"] == 44
    assert stock["status"] == data["admission"]["status"] == "refused"
    assert first["final_host_sha256"] == load["final_bodies"][0]["local_geometry_sha256"]
    assert load["final_bodies"] == stock["final_bodies"]
    assert load["final_bodies"][0]["sha256"] == world["bodies"][0]["sha256"]
    identity = data["admission"]["assessment_identity"]
    assert all(data[key]["assessment_identity"] == identity for key in ("profile_load", "stock_membership", "exact_world", "coupled_play"))
    assert play["status"] == "unavailable" and not data["admission"]["scoped_software_passed"]
    assert development.hosts[0].volume() == 176
    json.dumps(data, allow_nan=False)


@pytest.mark.xdist_group("world_lifecycle_a")
@pytest.mark.parametrize("failure", ["runtime", "timeout", "hang"])
@pytest.mark.parametrize("refusal", ["load_stock", "world"])
def test_completed_worker_refusals_survive_later_incomplete_world(emitted_world, monkeypatch, tmp_path, failure, refusal):
    import os
    import time

    fixture, development, context, outputs, folder = emitted_world
    if refusal == "load_stock":
        cc.export_solid(cc.box([-5, -3, 0], [-4, 3, 6]), folder / "piece_1.stl")
        cc.bind_artifacts(development, outputs, folder, context.snapshot["source"]["stl"])
        for section in fixture.row["capacities"]["sections"]:
            section["combined"]["force_n"] = .000001
        fixture.save()
    markers = tmp_path / "late-markers"
    markers.mkdir()
    monkeypatch.setenv("CLAY_WORLD_TEST_MARKERS", str(markers))
    monkeypatch.setenv("CLAY_WORLD_TEST_LATE_FAILURE", failure)
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "2" if refusal == "world" and failure == "hang" else "1")
    original, launchers = subprocess.Popen, []

    def launch(command, *args, **kwargs):
        command = list(command)
        entry = "from clay_py.mechanics_pool import _cut_prepare_main"
        command[-1] = command[-1].replace(entry, f"import sys; sys.path.insert(0, {str(FIXTURES)!r}); import world_witness; "
                                        "import clay_py.mechanics_pool as p; p._work_cut_witness = world_witness.late_failing_world_witness; " + entry)
        process = original(command, *args, **kwargs)
        launchers.append(process)
        return process

    monkeypatch.setattr(subprocess, "Popen", launch)
    budget = cc.Budget()
    budget.witness_deadline = time.monotonic() + (8 if failure == "hang" else 20)
    cc.assess_profile_load(development, context, outputs, out_dir=folder, budget=budget)
    data = development.data
    (tmp_path / "before-retention-assertions.json").write_text(json.dumps(data, allow_nan=False, indent=2))
    load, stock, world = data["profile_load"]["load"], data["stock_membership"], data["exact_world"]
    first = json.loads((markers / "completed-0.json").read_text())
    failed = json.loads((markers / "failure.json").read_text())
    assert first["result"] in world["checks"]
    assert world["status"] == "incomplete" and not world["geometric_subset_passed"]
    assert any(r["field"] == ("worker" if failure == "runtime" else "deadline") for r in world["reasons"])
    assert load["assessment_identity"] == stock["assessment_identity"] == world["assessment_identity"]
    assert load["final_bodies"] == stock["final_bodies"]
    if refusal == "load_stock":
        assert load["passed"] is False and data["profile_load"]["status"] == stock["status"] == "refused"
        assert [i["volume_mm3"] for i in load["instances"]] == [36., 176., 2.]
        assert stock["checks"][0]["original_missing_mm3"] == 0 and stock["checks"][0]["final_missing_mm3"] == 44
        assert all(d["force_n"] > d["raw_capacity"]["combined"]["force_n"] == .000001 for d in load["demands"])
    else:
        assert load["passed"] is True and stock["status"] == "passed"
        collision = next(c for c in first["result"]["checks"] if c["obstacle"] == "@cut-world/key/0")
        assert collision["overlap_mm3"] == .5 and collision["bound_mm3"] == 1e-5 and collision["passed"] is False
        assert any(r.get("overlap_mm3") == .5 and r.get("copy") == 0 and r.get("field") == "seated"
                   for r in data["admission"]["reasons"])
    assert data["admission"]["status"] == "refused" and not data["admission"]["scoped_software_passed"]
    assert len(launchers) == 1 and launchers[0].returncode is not None
    with pytest.raises(ProcessLookupError):
        os.kill(failed["pid"], 0)
    assert all(not data["admission"][flag] for flag in ("ready", "complete", "production_apply"))
    (tmp_path / "completed-before-failure.json").write_text(json.dumps({"failure": failure, "refusal": refusal,
        "worker": failed, "launcher": launchers[0].pid, "data": data}, allow_nan=False, indent=2))


@pytest.mark.parametrize("case", ["load", "section", "load_decision", "stock", "stock_host", "world", "stage", "play", "play_proof", "identity", "nonfinite", "huge", "contradiction", "connection"])
def test_admission_refuses_missing_stale_or_malformed_subresults(admission_inputs, case):
    _, development, context, outputs, _ = admission_inputs
    data = development.data
    identity = data["admission"]["assessment_identity"]
    if case == "load":
        data["profile_load"].pop("load")
    elif case == "section":
        data["profile_load"]["load"]["demands"].pop()
    elif case == "load_decision":
        data["profile_load"]["load"]["passed"] = False
    elif case == "stock":
        data.pop("stock_membership")
    elif case == "stock_host":
        data["stock_membership"]["checks"].pop()
    elif case == "world":
        data.pop("exact_world")
    elif case == "stage":
        data["exact_world"]["checks"].pop()
    elif case == "play":
        data.pop("coupled_play")
    elif case == "play_proof":
        data["coupled_play"]["status"] = "passed"
    elif case == "identity":
        data["stock_membership"]["assessment_identity"] = {**identity, "row_sha256": "0" * 64}
    elif case in ("nonfinite", "huge"):
        data["profile_load"]["load"]["demands"][0]["force_n"] = float("inf") if case == "nonfinite" else 10 ** 400
    elif case == "contradiction":
        data["exact_world"]["checks"][0]["passed"] = not data["exact_world"]["checks"][0]["passed"]
    else:
        data["connections"].append(copy.deepcopy(data["connections"][0]))
    result = cc._compose_admission(development, context, outputs, identity)
    assert result["status"] in ("unavailable", "refused")
    assert not result["scoped_software_passed"] and not result["retry_connections"]
    assert result["reasons"][-1]["stage"] == "admission", result
    assert all(result[flag] is False for flag in ("ready", "production_apply", "complete"))
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("case", ["row", "context", "registration", "print", "bytes", "omitted_stock"])
def test_admission_invalidates_changed_attempt_after_real_worker(emitted_world, monkeypatch, case):
    from clay_py import mechanics_pool

    fixture, development, context, outputs, folder = emitted_world
    # Run the real subprocess forkserver pool on the primary case and the identical in-process
    # evaluator on the remaining post-worker mutation cases.
    runner = mechanics_pool.prepare_cut_witness if case == "row" else _in_process_cut_witness

    def changed(*args):
        answer = runner(*args)
        if case == "row":
            fixture.row["revision"] = "changed-after-assessment"
            fixture.save()
        elif case == "context":
            context.snapshot["setup"]["environment"]["temperature_c"] += 1
        elif case == "registration":
            development.data["connections"][0]["registration"]["frame"][0][3] += 1
        elif case == "print":
            outputs[0]["print"]["rotate"] = [17, 23, 31]
        elif case == "bytes":
            (folder / "piece_1.stl").write_bytes(b"changed-after-worker")
        else:
            answer["assessment"].pop("stock")
        return answer

    monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", changed)
    result = cc.assess_profile_load(development, context, outputs, out_dir=folder, budget=cc.Budget())
    assert result["status"] == "unavailable", result
    assert result["reasons"] and not development.data["admission"]["scoped_software_passed"]
    assert not development.data["admission"]["retry_connections"]
    json.dumps(development.data, allow_nan=False)


def test_admission_keeps_scoped_failures_and_ordinary_findings(admission_inputs):
    _, development, context, outputs, _ = admission_inputs
    identity = development.data["admission"]["assessment_identity"]
    result = cc._compose_admission(development, context, outputs, identity)
    assert development.data["profile_load"]["status"] == development.data["stock_membership"]["status"] == "passed"
    assert development.data["exact_world"]["status"] == "refused"
    assert development.data["coupled_play"]["status"] == "unavailable"
    assert {reason["stage"] for reason in result["reasons"]} >= {"world", "play"}
    assert result["status"] == "refused" and result["retry_connections"] == [0]
    assert result["ordinary_issues"] == context.snapshot["mechanics"].get("issues", [])


@pytest.mark.parametrize("severity", ["warning", "error"])
def test_admission_keeps_ordinary_severity_even_with_malformed_later_data(profile_fixture, severity):
    fixture, module = profile_fixture()
    req = fixture.request()
    snapshot = fixture.bind(req)
    issue = {"code": "synthetic_ordinary_finding", "severity": severity}
    snapshot["mechanics"]["issues"] = [issue]
    module.context_fixture.save(req, snapshot)
    _, development, outputs = fixture.assess(req)
    context = cc.load_context(req)
    identity = development.data["admission"]["assessment_identity"]
    development.data["profile_load"]["load"]["demands"][0]["force_n"] = float("inf")
    result = cc._compose_admission(development, context, outputs, identity)
    assert result["ordinary_issues"] == [issue]
    assert any(r["stage"] == "ordinary" for r in result["reasons"]) is (severity == "error")
    assert not result["scoped_software_passed"]
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("phase", ["identity", "request"])
def test_admission_original_array_transport_obeys_the_remaining_deadline(emitted_world, monkeypatch, tmp_path, phase):
    import time

    fixture, development, context, outputs, folder = emitted_world
    originals = []
    for original in development.original_meshes:
        vertices, faces = np.asarray(original["vertices"]), np.asarray(original["faces"])
        for _ in range(6):
            vertices, faces = trimesh.remesh.subdivide(vertices, faces)
        originals.append({"vertices": vertices.tolist(), "faces": faces.tolist()})
    development.original_meshes = originals
    assert all(len(mesh["faces"]) == 49152 for mesh in originals)
    cc._validate_profile(fixture.row, development, context, outputs, load_geometry=False)
    if phase == "request":
        identity = cc._assessment_identity(fixture.row, development, context, outputs)
        development.assessment = {"row": json.dumps(fixture.row), "identity": identity,
                                  "originals": originals, "snapshot": context.snapshot}

    def parent_geometry(*args):
        pytest.fail("final exact geometry must remain in the owned worker")

    monkeypatch.setattr(cc, "_world_inputs", parent_geometry)
    monkeypatch.setattr(cc, "assess_final_bodies", parent_geometry)
    budget = cc.Budget()
    budget.started = time.monotonic() - budget.limits["request_seconds"] + .01
    started = time.monotonic()
    if phase == "identity":
        cc.assess_profile_load(development, context, outputs, out_dir=folder, budget=budget)
        result = development.data["admission"]
    else:
        result = cc.assess_world(fixture.row, development, context, outputs, folder, budget)
    elapsed = time.monotonic() - started
    assert result["status"] == "incomplete" and any(r["field"] == "deadline" for r in result["reasons"]), result
    assert elapsed < .2
    (tmp_path / "original-transport.json").write_text(json.dumps({"phase": phase, "elapsed_seconds": elapsed,
        "original_vertices": [len(mesh["vertices"]) for mesh in originals],
        "original_faces": [len(mesh["faces"]) for mesh in originals], "result": result}, allow_nan=False, indent=2))


@pytest.fixture
def play_inputs(emitted_world):
    """Synthetic solids exercise input binding, never a positive play certificate."""
    import time

    fixture, development, context, outputs, folder = emitted_world
    spec, bodies, evidence = cc._world_inputs(development, context, outputs, folder)
    seated = [cc.evaluate_world_stage(spec, bodies, job, time.monotonic() + 30)
              for job in cc._world_jobs(spec, bodies) if job["stage"] == "seated" and job["moving"][0] in spec["keys"]]
    world = {**cc._world_result("unavailable"), "context_sha256": context.sha256,
             "source_sha256": context.snapshot["source"]["sha256"], "bodies": evidence, "checks": seated,
             "geometric_subset_passed": all(stage["passed"] for stage in seated)}
    return fixture, development, context, outputs, world


@pytest.mark.parametrize("directional", [False, True])
@pytest.mark.parametrize("support", ["collinear", "noncollinear"])
def test_play_binds_complete_solids_without_inventing_bounds_or_proof(play_inputs, directional, support):
    fixture, development, context, outputs, world = play_inputs
    errors = {axis: ([-.1, .2] if directional else [0., 0.])
              for axis in ("x", "y", "z", "first_layer_x", "first_layer_y", "first_layer_z")}
    fixture.row["errors_mm"] = errors
    fixture.row["coupled_play"] = {"status": "passed", "normal_key_float_mm": [-100, 100],
        "contact_points_mm": [[0, 0, 0], [1, 0, 0], [2, 0, 0] if support == "collinear" else [0, 1, 0]],
        "non_collinear_span_mm": 10, "yaw_deg": 0, "seam_lateral_mm": 0}
    result = cc.assess_coupled_play(fixture.row, development, context, world, {"status": "passed"}, {"passed": True}, outputs)
    assert result["status"] == "unavailable" and result["exact_inputs_bound"]
    assert result["required_instances"] == result["input_instances"] == 1
    assert all(bound["value"] is None for bound in result["bounds"].values())
    assert result["normal_key_float_mm"] is result["retained_contact_spans_mm"] is None
    assert not result["proof_assumptions"] and not result["limiting_poses"]
    assert {r["field"] for r in result["reasons"]} >= {"coupled_enclosure", "normal_key_float_mm", "retained_contacts",
        "directional_error_contacts", "seam_center", "loaded_displacement", "repaired_contacts"}
    assert result["inputs"]["errors_mm"] == errors
    assert {(s["load"], s["repair"], s["status"]) for s in result["states"]} == {
        (load, repair, "unavailable") for load in ("unloaded", "admitted_static") for repair in ("before", "after")}
    assert [b["id"] for b in result["connections"][0]["bodies"]] == ["@cut-world/host/0", "@cut-world/host/1", "@cut-world/key/0"]
    assert all(not result[field] for field in ("ready", "production_apply", "complete"))
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("case,field", [
    ("missing", "instances"), ("duplicate", "instance"), ("copy", "instance"), ("key", "seated_key"),
    ("pair", "host_key_pair"), ("host_check", "seated_host_checks"), ("hash", "solid_identity"),
    ("frame", "installed_key_frame"), ("nonfinite", "play_inputs.installed_key_frame.0.0"),
    ("nonfinite_check", "checks.0.overlap_mm3"), ("cap", "actual_cap"), ("context", "exact_world"),
    ("other_connection", "instances"),
])
def test_play_refuses_missing_duplicate_or_contradictory_exact_inputs(play_inputs, case, field):
    fixture, development, context, outputs, world = play_inputs
    stage = world["checks"][0]
    metadata = stage["play_inputs"]
    if case == "missing":
        world["checks"] = []
    elif case == "duplicate":
        world["checks"].append(copy.deepcopy(stage))
    elif case == "copy":
        metadata["copy"] = 1
    elif case == "key":
        stage["moving"] = "@cut-world/host/0"
    elif case == "pair":
        metadata["bodies"].pop(0)
    elif case == "host_check":
        stage["checks"] = [c for c in stage["checks"] if c["obstacle"] != "@cut-world/host/0"]
    elif case == "hash":
        metadata["bodies"][0]["sha256"] = "0" * 64
    elif case in ("frame", "nonfinite"):
        metadata["installed_key_frame"][0][0] = float("nan") if case == "nonfinite" else 2.
    elif case == "nonfinite_check":
        stage["checks"][0]["overlap_mm3"] = float("inf")
    elif case == "cap":
        metadata["actual_cap_sha256"] = "f" * 64
    elif case == "context":
        world["context_sha256"] = "0" * 64
    else:
        development.data["connections"].append(copy.deepcopy(development.data["connections"][0]))
    result = cc.assess_coupled_play(fixture.row, development, context, world, {"status": "passed"}, {"passed": True}, outputs)
    assert result["status"] == "unavailable" and not result["exact_inputs_bound"]
    assert result["reasons"][-1]["field"] == field, result
    assert all(bound["value"] is None for bound in result["bounds"].values())
    json.dumps(result, allow_nan=False)


def test_play_keeps_stock_load_and_world_failures_without_inheriting_h_proof_for_press(play_inputs):
    fixture, development, context, outputs, world = play_inputs
    development.data["joint"] = "press"
    result = cc.assess_coupled_play(fixture.row, development, context, world, {"status": "refused"}, {"passed": False}, outputs)
    assert result["status"] == "unavailable" and result["exact_inputs_bound"]
    assert {r["field"] for r in result["reasons"]} >= {"press_certificate", "seam_center", "loaded_displacement", "repaired_contacts", "stock", "load", "world_geometry"}
    world["status"] = "incomplete"
    world["checks"] = []
    result = cc.assess_coupled_play(fixture.row, development, context, world, {"status": "passed"}, {"passed": True}, outputs)
    assert result["status"] == "incomplete" and not result["exact_inputs_bound"]
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("gate", ["context", "empty_table", "invalid_row"])
def test_play_is_explicitly_unavailable_before_earlier_gates_can_run_world(profile_fixture, gate):
    fixture, _ = profile_fixture()
    req = fixture.request()
    fixture.bind(req)
    if gate == "context":
        development = fixture.development()
        cc.assess_profile_load(development, None, [])
    else:
        if gate == "empty_table":
            fixture.file.write_text(json.dumps({"qualified_processes": []}))
        else:
            fixture.row["errors_mm"]["first_layer_y"] = [float("nan"), 0]
            fixture.save()
        _, development, _ = fixture.assess(req)
    play = development.data["coupled_play"]
    assert play["status"] == "unavailable" and not play["exact_inputs_bound"] and not play["connections"]
    assert play["reasons"][-1]["field"] == "validated_profile"
    json.dumps(development.data, allow_nan=False)


@pytest.mark.parametrize("case", ["hash", "outside", "role", "missing", "source"])
def test_world_refuses_changed_emitted_identity_without_rebuilding_it(emitted_world, case):
    fixture, development, context, outputs, folder = emitted_world
    if case == "hash":
        (folder / "piece_1.stl").write_bytes(b"changed")
    elif case == "outside":
        record = development.data["outputs"][0]
        outputs[0]["file"] = record["file"] = "../original.stl"
    elif case == "role":
        development.data["outputs"][0]["role"] = "connector"
    elif case == "missing":
        (folder / "piece_1.stl").unlink()
    else:
        development.data["source_sha256"] = "0" * 64
    result = cc.assess_world(fixture.row, development, context, outputs, folder, cc.Budget())
    assert result["status"] == "unavailable" and result["reasons"]
    assert not result["geometric_subset_passed"]
    json.dumps(result, allow_nan=False)


@pytest.mark.parametrize("case", ["request", "individual", "worker", "unassessed", "late"])
def test_world_budget_and_worker_failures_remain_incomplete(emitted_world, monkeypatch, case):
    import time
    from clay_py import mechanics_pool

    fixture, development, context, outputs, folder = emitted_world
    budget = cc.Budget()
    if case == "request":
        budget.started = time.monotonic() - budget.limits["request_seconds"] - 1
    elif case == "individual":
        budget.witness_deadline = time.monotonic() - 1
    elif case == "worker":
        def fail(*args):
            raise RuntimeError("synthetic worker transport failure")
        monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", fail)
    elif case == "unassessed":
        monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", lambda *args: {
            "evidence": [], "stages": 1, "transport": [], "checks": [], "workers": 2, "worker_pids": [],
            "launcher_pid": 123, "start_method": "forkserver", "initializer": "_work_init"})
    else:
        def late(development, context, outputs, folder, deadline):
            budget.started -= budget.limits["request_seconds"] + 1
            # A completed worker is still not a pass after the shared absolute deadline.
            monkeypatch.setattr(cc.time, "monotonic", lambda: deadline + 1)
            return {"evidence": [], "stages": 1, "transport": [], "checks": [{"passed": True}],
                    "workers": 2, "worker_pids": [123], "launcher_pid": 123,
                    "start_method": "forkserver", "initializer": "_work_init"}
        monkeypatch.setattr(mechanics_pool, "prepare_cut_witness", late)
    result = cc.assess_world(fixture.row, development, context, outputs, folder, budget)
    assert result["status"] == "incomplete" and not result["geometric_subset_passed"], result
    assert result["reasons"][0]["field"] == ("deadline" if case in ("request","individual","late") else "worker")
    assert all(not result[field] for field in ("complete","ready","production_apply"))
    json.dumps(result, allow_nan=False)


def test_world_replaces_source_and_keeps_earlier_keys_in_later_connection_stages(emitted_world):
    fixture, development, context, outputs, folder = emitted_world
    import copy

    # A second installed identity, never a print spare. Both connections must be assessed.
    development.connectors.append(development.connectors[0])
    development.solids.append(development.solids[0])
    development.data["connections"].append(copy.deepcopy(development.data["connections"][0]))
    outputs = outputs[:len(development.hosts)] + cc.write_development(development, folder, context=context)
    cc.bind_artifacts(development, outputs, folder, context.snapshot["source"]["stl"])
    spec, bodies, evidence = cc._world_inputs(development, context, outputs, folder)
    assert context.snapshot["source"]["id"] not in spec["physical"]
    assert len(spec["hosts"]) == 2 and len(spec["keys"]) == 2
    assert all(e["accuracy"] == "exact" for e in evidence)
    jobs = cc._world_jobs(spec, bodies)
    later = next(j for j in jobs if j["stage"] == "compressed_key_entry" and j["connection"] == 1)
    assert (spec["keys"][0],0) in later["obstacles"]
    assert all((h,0) in later["obstacles"] for h in spec["hosts"])
    assert all(j["moving"][0] != context.snapshot["source"]["id"] for j in jobs)
    import time

    checked = cc.evaluate_world_stage(spec, bodies, later, time.monotonic() + 30)
    earlier = next(c for c in checked["checks"] if c["obstacle"] == spec["keys"][0])
    assert earlier["overlap_mm3"] == pytest.approx(2., abs=1e-9) and not checked["passed"]
    assert all(next(c for c in checked["checks"] if c["obstacle"] == h)["overlap_mm3"] == pytest.approx(.5)
               for h in spec["hosts"])


@pytest.mark.xdist_group("world_lifecycle_b")
@pytest.mark.parametrize("fault", ["preparation:hang", "packing:fail", "initialization:hang", "assessment:hang", "assessment:fail"])
def test_world_owns_preparation_packing_and_initialization_until_cleanup(emitted_world, monkeypatch, tmp_path, fault):
    import os
    import subprocess
    import time

    fixture, development, context, outputs, folder = emitted_world
    markers = tmp_path / "markers"
    markers.mkdir()
    monkeypatch.setenv("CLAY_WORLD_TEST_FAULT", fault)
    monkeypatch.setenv("CLAY_WORLD_TEST_MARKERS", str(markers))
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "2")
    original = subprocess.Popen
    owned = []
    fixtures = Path(__file__).resolve().parents[2] / "test/fixtures/cut_connectors"

    def launch(command, *args, **kwargs):
        command = list(command)
        entry = "from clay_py.mechanics_pool import _cut_prepare_main"
        command[-1] = command[-1].replace(entry, f"import sys; sys.path.insert(0, {str(fixtures)!r}); import world_witness; "
                                        "import clay_py.mechanics_pool as p; p._work_init = world_witness.faulted_world_init; " + entry)
        process = original(command, *args, **kwargs)
        owned.append(process)
        return process

    monkeypatch.setattr(subprocess, "Popen", launch)
    is_hang = fault.endswith(":hang")
    budget = cc.Budget()
    budget.witness_deadline = time.monotonic() + (8 if is_hang else 20)
    started = time.monotonic()
    if fault.startswith("assessment:"):
        cc.assess_profile_load(development, context, outputs, out_dir=folder, budget=budget)
        result = development.data["exact_world"]
        assert development.data["admission"]["status"] == "incomplete"
    else:
        result = cc.assess_world(fixture.row, development, context, outputs, folder, budget)
    elapsed = time.monotonic() - started
    observed = [json.loads(f.read_text()) for f in markers.glob("*.json")]
    (tmp_path / "cancellation.json").write_text(json.dumps({"elapsed_seconds": elapsed, "children": observed,
                                                          "launcher": owned[0].pid, "result": result}, allow_nan=False, indent=2))
    assert observed and all(r["phase"] == fault.split(":")[0] for r in observed)
    assert result["status"] == "incomplete" and not result["geometric_subset_passed"], json.dumps(result)
    assert len(owned) == 1 and owned[0].returncode is not None
    for child in observed:
        with pytest.raises(ProcessLookupError):
            os.kill(child["pid"], 0)
    assert elapsed < (10.0 if is_hang else 20)


@pytest.mark.xdist_group("world_lifecycle_b")
@pytest.mark.parametrize("zombie_group", [False, True])
def test_world_remaining_ten_ms_cancels_without_parent_exact_preparation(emitted_world, monkeypatch, tmp_path, zombie_group):
    import os
    import signal
    import subprocess
    import sys
    import time

    if zombie_group and sys.platform != "darwin":
        pytest.skip("Darwin reports EPERM for a zombie-only process group")
    fixture, development, context, outputs, folder = emitted_world
    def parent_preparation(*args):
        pytest.fail("exact preparation must run only inside the owned deadline boundary")
    monkeypatch.setattr(cc, "_world_inputs", parent_preparation)
    original = subprocess.Popen
    owned = []
    def launch(*args, **kwargs):
        process = original(*args, **kwargs)
        owned.append(process)
        return process
    monkeypatch.setattr(subprocess, "Popen", launch)
    if zombie_group:
        original_killpg = os.killpg
        def stopped_group(pid, sig):
            try:
                original_killpg(pid, sig)
            except ProcessLookupError:
                pass
            if sig == signal.SIGKILL:
                raise PermissionError(1, "synthetic Darwin zombie-only group")
        monkeypatch.setattr(os, "killpg", stopped_group)
    budget = cc.Budget()
    budget.started = time.monotonic() - budget.limits["request_seconds"] + .01
    started = time.monotonic()
    result = cc.assess_world(fixture.row, development, context, outputs, folder, budget)
    elapsed = time.monotonic() - started
    assert result["status"] == "incomplete" and result["reasons"][0]["field"] == "deadline", result
    assert len(owned) == 1 and owned[0].returncode is not None
    assert elapsed < .2
    (tmp_path / "ten-ms.json").write_text(json.dumps({"elapsed_seconds": elapsed, "launcher": owned[0].pid,
                                                    "synthetic_zombie_group": zombie_group,
                                                    "result": result}, allow_nan=False, indent=2))


@pytest.mark.parametrize("fault", ["start", "response", "exit"])
def test_world_launcher_failure_is_incomplete(emitted_world, monkeypatch, tmp_path, fault):
    import subprocess

    fixture, development, context, outputs, folder = emitted_world
    original = subprocess.Popen
    owned = []
    def launch(command, *args, **kwargs):
        if fault == "start":
            raise OSError("synthetic launcher failure")
        command = list(command)
        command[-1] = (command[-1].replace("from clay_py.mechanics_pool import _cut_prepare_main", "os._exit(23)")
                       if fault == "exit" else "print('not JSON')")
        process = original(command, *args, **kwargs)
        owned.append(process)
        return process
    monkeypatch.setattr(subprocess, "Popen", launch)
    result = cc.assess_world(fixture.row, development, context, outputs, folder, cc.Budget())
    monkeypatch.setattr(subprocess, "Popen", original)
    assert result["status"] == "incomplete" and result["reasons"][0]["field"] == "worker", result
    assert all(process.returncode is not None for process in owned)
    rows = subprocess.run(["ps", "-axo", "pid=,pgid=,stat="], capture_output=True, text=True, check=True).stdout.splitlines()
    groups = {str(process.pid) for process in owned}
    remaining = [r.strip() for r in rows if len(r.split()) == 3 and r.split()[1] in groups and not r.split()[2].startswith("Z")]
    (tmp_path / "launcher-failure.json").write_text(json.dumps({"fault": fault, "launchers": [p.pid for p in owned],
                                                               "remaining": remaining, "result": result}, allow_nan=False))
    assert not remaining
    json.dumps(result, allow_nan=False)


@pytest.mark.xdist_group("world_lifecycle_a")
@pytest.mark.parametrize("phase,termination", [
    ("startup", "SIGKILL"),
    ("preparation", "SIGKILL"),
    ("initialization", "SIGKILL"),
    ("initialization", "SIGTERM"),
    ("shutdown", "SIGKILL"),
    ("deadline-transition", "SIGKILL"),
    ("deadline-transition", "SIGTERM"),
])
def test_world_lifetime_ends_with_caller_and_keeps_another_request_working(emitted_world, tmp_path, phase, termination):
    import os
    import signal
    import subprocess
    import sys
    import time

    _, development, context, outputs, folder = emitted_world
    payload = tmp_path / "payload.json"
    payload.write_text(json.dumps({"data": development.data, "hosts": len(development.hosts), "keys": len(development.connectors),
                                   "snapshot": context.snapshot, "body_ids": list(context.bodies), "context_sha256": context.sha256,
                                   "outputs": outputs, "out_dir": str(folder)}, allow_nan=False))
    runner = Path(__file__).resolve().parents[2] / "test/fixtures/cut_connectors/world_witness.py"
    cases = [tmp_path / "cancelled", tmp_path / "survivor"]
    owned, logs, launches = [], [], []

    def live_group(pgid):
        rows = subprocess.run(["ps", "-axo", "pid=,pgid=,stat="], capture_output=True, text=True, check=True).stdout.splitlines()
        return [r.strip() for r in rows if len(r.split()) == 3 and r.split()[1] == str(pgid) and not r.split()[2].startswith("Z")]

    def wait_for(predicate, seconds=25):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            value = predicate()
            if value:
                return value
            time.sleep(.01)
        pytest.fail("owned lifetime barrier did not settle")

    try:
        for case, state in zip(cases, (phase, "hold"), strict=True):
            case.mkdir()
            log = (case / "caller.log").open("w")
            logs.append(log)
            owned.append(subprocess.Popen([sys.executable, str(runner), str(payload), str(case), state],
                                          stdout=log, stderr=subprocess.STDOUT, start_new_session=True))
            wait_for(lambda: (case / "launcher.json").exists())
            launches.append(json.loads((case / "launcher.json").read_text()))
        if phase == "deadline-transition":
            wait_for(lambda: (cases[0] / "timeout-term.json").exists())
            completed = list((cases[0] / "markers").glob("completed-*.json"))
            assert completed and all("result" in json.loads(f.read_text())["answer"] for f in completed)
        elif phase != "startup":
            wait_for(lambda: list((cases[0] / "markers").glob("*.json")))
        before = live_group(launches[0]["pgid"])
        os.killpg(owned[0].pid, getattr(signal, termination))
        owned[0].wait(timeout=2)
        started = time.monotonic()
        after = live_group(launches[0]["pgid"])
        while after and time.monotonic() - started < 2:
            time.sleep(.01)
            after = live_group(launches[0]["pgid"])
        elapsed = time.monotonic() - started
        (tmp_path / "lifetime-cancellation.json").write_text(json.dumps({"phase": phase, "termination": termination,
            "caller_pids": [p.pid for p in owned], "launchers": launches, "before": before,
            "cancelled_group_after": after, "cleanup_seconds": elapsed}, allow_nan=False, indent=2))
        assert not after, after
        assert owned[1].poll() is None and live_group(launches[1]["pgid"])
        (cases[1] / "release").touch()
        assert owned[1].wait(timeout=25) == 0
        survivor = json.loads((cases[1] / "result.json").read_text())
        assert survivor["checks"] and survivor["start_method"] == "forkserver" and survivor["initializer"] == "_work_init"
        assert all(not survivor[k] for k in ("ready", "production_apply", "complete"))
        wait_for(lambda: not live_group(launches[1]["pgid"]), seconds=2)
        (tmp_path / "lifetime.json").write_text(json.dumps({"phase": phase, "termination": termination,
            "caller_pids": [p.pid for p in owned], "launchers": launches, "before": before,
            "cancelled_group_after": live_group(launches[0]["pgid"]), "cleanup_seconds": elapsed,
            "survivor_result": survivor}, allow_nan=False, indent=2))
    finally:
        for process in owned:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        for launch in launches:
            try:
                os.killpg(launch["pgid"], signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        for log in logs:
            log.close()


def test_world_normal_completion_closes_both_lifetime_pipe_ends(emitted_world, monkeypatch):
    import os

    fixture, development, context, outputs, folder = emitted_world
    original = os.pipe
    pipes = []
    def capture():
        pair = original()
        pipes.append(pair)
        assert all(not os.get_inheritable(fd) for fd in pair)
        return pair
    monkeypatch.setattr(os, "pipe", capture)
    result = cc.assess_world(fixture.row, development, context, outputs, folder, cc.Budget())
    assert result["checks"] and result["lifetime_guard_pid"] > 0, result
    for fd in pipes[0]:
        with pytest.raises(OSError):
            os.fstat(fd)


def test_world_guard_ignores_term_from_its_first_child_instruction(tmp_path):
    import os
    import signal
    import subprocess
    import sys
    import time
    from clay_py import mechanics_pool

    child_receipt, launcher_receipt = tmp_path / "guard.txt", tmp_path / "launcher.txt"
    reader, lifetime = os.pipe()
    command = mechanics_pool._CUT_BOOTSTRAP.format(reader=reader)
    command = command.replace("if guard == 0:", "if guard == 0:\n"
                              "    os.kill(os.getpid(), signal.SIGTERM)\n"
                              f"    with open({str(child_receipt)!r}, 'w') as report:\n"
                              "        report.write(str(os.getpid()) + ':' + str(int(signal.getsignal(signal.SIGTERM))))")
    command = command.replace("def compute():", f"with open({str(launcher_receipt)!r}, 'w') as report:\n"
                              "    report.write(str(int(signal.getsignal(signal.SIGTERM))))\n"
                              "while True:\n    signal.pause()\ndef compute():")
    process = subprocess.Popen([sys.executable, "-c", command], start_new_session=True, pass_fds=(reader,))
    os.close(reader)
    try:
        end = time.monotonic() + 3
        while not (child_receipt.exists() and child_receipt.read_text() and
                   launcher_receipt.exists() and launcher_receipt.read_text()) and time.monotonic() < end:
            time.sleep(.01)
        assert child_receipt.exists() and launcher_receipt.exists()
        guard, policy = map(int, child_receipt.read_text().split(":"))
        assert guard != process.pid and policy == signal.SIG_IGN
        assert int(launcher_receipt.read_text()) == signal.SIG_DFL
        os.close(lifetime)
        lifetime = None
        assert process.wait(timeout=2) == -signal.SIGKILL
    finally:
        if lifetime is not None:
            os.close(lifetime)
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
        process.wait()


@pytest.mark.xdist_group("world_lifecycle_b")
def test_world_deadline_term_escalates_with_caller_alive(emitted_world, tmp_path):
    import os
    import signal
    import subprocess
    import sys

    _, development, context, outputs, folder = emitted_world
    payload = tmp_path / "payload.json"
    payload.write_text(json.dumps({"data": development.data, "hosts": len(development.hosts), "keys": len(development.connectors),
                                   "snapshot": context.snapshot, "body_ids": list(context.bodies), "context_sha256": context.sha256,
                                   "outputs": outputs, "out_dir": str(folder)}, allow_nan=False))
    runner = Path(__file__).resolve().parents[2] / "test/fixtures/cut_connectors/world_witness.py"
    case = tmp_path / "deadline"
    case.mkdir()
    with (case / "caller.log").open("w") as log:
        process = subprocess.Popen([sys.executable, str(runner), str(payload), str(case), "deadline"],
                                   stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            assert process.wait(timeout=25) == 0
            result = json.loads((case / "result.json").read_text())
            assert result["status"] == "incomplete" and result["reasons"][0]["field"] == "deadline"
            assert list((case / "markers").glob("completed-*.json"))
            launch = json.loads((case / "launcher.json").read_text())
            rows = subprocess.run(["ps", "-axo", "pgid=,stat="], capture_output=True, text=True, check=True).stdout.splitlines()
            assert not [r for r in rows if len(r.split()) == 2 and r.split()[0] == str(launch["pgid"]) and not r.split()[1].startswith("Z")]
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            if (case / "launcher.json").exists():
                launch = json.loads((case / "launcher.json").read_text())
                try:
                    os.killpg(launch["pgid"], signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
