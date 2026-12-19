"""Exact cut bodies keep their boundary through loading and worker initialization."""

import hashlib

import numpy as np
import pytest
import trimesh

from clay_py import mechanics_pool as pool
from clay_py import mechanics_world as world
from clay_py import cut_connectors as cc
from clay_py.events import UserError
from clay_py.negative import to_trimesh


def write(solid, path):
    path.write_text(to_trimesh(solid).export(file_type="stl_ascii"))
    return str(path)


@pytest.mark.parametrize("order", [("exact", "simplified"), ("simplified", "exact")])
def test_content_cache_keeps_each_accuracy_independent_of_load_order(tmp_path, order):
    dense = trimesh.creation.icosphere(subdivisions=5)
    path = tmp_path / "high-face.stl"
    dense.export(path)
    duplicate = tmp_path / "same-content.stl"
    duplicate.write_bytes(path.read_bytes())
    spec = {"bodies": [{"id": policy, "role": "context", "stl": str(file), "accuracy": policy}
                       for policy, file in zip(order, (path, duplicate))]}
    bodies = world.load_bodies(spec, {})
    assert bodies["exact"].local.num_tri() == len(dense.faces) > world.MAX_TRIANGLES
    assert bodies["exact"].note is None
    assert bodies["simplified"].local.num_tri() <= world.MAX_TRIANGLES
    assert "simplified" in bodies["simplified"].note
    default = world.load_bodies({"bodies": [{"id": "ordinary", "stl": str(path)}]}, {})
    assert default["ordinary"].accuracy == "simplified"
    assert default["ordinary"].local.num_tri() <= world.MAX_TRIANGLES


def test_float64_vertices_and_unrounded_instance_transforms_survive_worker_init(tmp_path):
    solid = world.Manifold.cube([.0123456789, .0234567891, .0345678912]).translate([1000000.123456789, 0, 0])
    path = write(solid, tmp_path / "precision.stl")
    copies = [np.eye(4), world.translation([.123456789123, 2.345678912345, 3.456789123456])]
    copies[0][0, 0] += 2e-7
    spec = {"bodies": [{"id": "precise", "role": "part", "stl": path, "accuracy": "exact",
                        "sha256": hashlib.sha256((tmp_path / "precision.stl").read_bytes()).hexdigest(),
                        "copies": [c.ravel().tolist() for c in copies]}]}
    body = world.load_bodies(spec, {})["precise"]
    packed = world.pack_bodies({body.id: body})
    assert packed[0]["vertices"].dtype == np.float64
    assert np.ptp(packed[0]["vertices"][:, 0]) == pytest.approx(.0123456789, abs=1e-9)
    pool._work_init(spec, packed)
    restored = pool._WORKER["bodies"]["precise"]
    assert restored.accuracy == "exact"
    assert np.array_equal(restored.local.to_mesh64().vert_properties, body.local.to_mesh64().vert_properties)
    assert restored.solid.bounding_box() == pytest.approx(body.solid.bounding_box(), abs=1e-12)
    for actual, expected in zip(restored.copies, copies, strict=True):
        assert np.array_equal(actual, expected)


def test_exact_loader_rejects_open_mesh_instead_of_repair_or_hull(tmp_path):
    mesh = trimesh.creation.box()
    mesh.update_faces(np.arange(len(mesh.faces) - 1))
    path = tmp_path / "open.stl"
    mesh.export(path)
    with pytest.raises(UserError, match="exact solid"):
        world.load_bodies({"bodies": [{"id": "open", "stl": str(path), "accuracy": "exact"}]}, {})
    with pytest.raises(UserError, match="hash changed"):
        world.load_bodies({"bodies": [{"id": "open", "stl": str(path), "sha256": "wrong"}]}, {})


@pytest.mark.parametrize("blocked", [True, False])
def test_high_face_thin_obstruction_agrees_in_parent_and_forkserver_worker(tmp_path, monkeypatch, blocked):
    dense = trimesh.creation.icosphere(subdivisions=5)
    wall = trimesh.creation.box(extents=[.002, 2, 2])
    wall.apply_translation([4, 0, 0] if blocked else [4, 5, 0])
    path = tmp_path / "neighbor.stl"
    trimesh.util.concatenate([dense, wall]).export(path)
    probe = world.Manifold.cube([1, .2, .2]).translate([4.002, -.1, -.1])
    spec = {"bodies": [{"id": "neighbor", "role": "context", "stl": str(path), "accuracy": "exact"},
                       {"id": "probe", "role": "part", "stl": write(probe, tmp_path / "probe.stl"), "accuracy": "exact"}],
            "ground": ["neighbor"], "joints": [], "links": [], "sequence": False,
            "limits": {"contact_mm3": 1e-6, "step_mm": .0005, "free_mm": .005}}
    bodies = world.load_bodies(spec, {})
    assert bodies["neighbor"].local.num_tri() > world.MAX_TRIANGLES
    pool._work_init(spec, world.pack_bodies(bodies))
    expected = pool._work_probe(((), "rest", 1))
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "2")
    workers = pool.make_pool(spec, bodies, 2)
    try:
        actual = workers.apply(pool._work_probe, (((), "rest", 1),))
    finally:
        workers.close()
        workers.join()
    summarize = lambda result: [(r.move.label, r.free, r.play_mm, r.blocker) for r in result[1]["results"]]
    assert summarize(actual) == summarize(expected)
    negative_x = next(r for r in actual[1]["results"] if r.move.label == "-x")
    assert negative_x.free is not blocked


@pytest.mark.parametrize("rotated", [False, True])
@pytest.mark.parametrize("blocked", [False, True])
def test_fixed_continuous_script_has_independent_half_mm3_oracle_in_real_workers(tmp_path, monkeypatch, rotated, blocked):
    import json
    import time

    moving = world.Manifold.cube([2, 2, 2])
    blocker = trimesh.creation.box(extents=[.5, 1, 1])
    blocker.apply_translation([2.75, 1 if blocked else 4, 1])
    dense = trimesh.creation.icosphere(subdivisions=5)
    dense.apply_translation([100, 100, 100])
    neighbor = tmp_path / "high-face-neighbor.stl"
    trimesh.util.concatenate([blocker, dense]).export(neighbor)
    transform = np.array([[0,-1,0,10], [1,0,0,20], [0,0,1,30], [0,0,0,1]], float) if rotated else np.eye(4)
    spec = {"joint": "snap", "bodies": [
        {"id": "moving", "stl": write(moving, tmp_path / "moving.stl"), "accuracy": "exact", "copies": [transform.ravel().tolist()]},
        {"id": "neighbor", "stl": str(neighbor), "accuracy": "exact", "copies": [transform.ravel().tolist()]}]}
    bodies = world.load_bodies(spec, {})
    assert bodies["neighbor"].local.num_tri() > 20000
    base = {"stage": "independent_translation", "connection": 0, "moving": ("moving", 0), "start": [0,0,0],
            "delta": [4,0,0], "obstacles": [("neighbor", 0)], "offsets": {}, "variants": {}, "contacts": False}
    endpoint = {**base, "stage": "endpoint", "start": [4,0,0], "delta": [0,0,0]}
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "1")
    serial, count, _ = pool.cut_witness(spec, bodies, [base, endpoint], time.monotonic() + 30)
    assert count == 1
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "2")
    parallel, count, pids = pool.cut_witness(spec, bodies, [base, endpoint], time.monotonic() + 30)
    assert count == 2 and pids
    assert serial == parallel
    check = parallel[0]["checks"][0]
    assert check["overlap_mm3"] == pytest.approx(.5 if blocked else 0, abs=1e-9)
    assert check["passed"] is not blocked
    assert parallel[1]["checks"][0]["overlap_mm3"] == 0
    json.dumps(parallel, allow_nan=False)


def test_fixed_stage_preserves_each_coincident_copy_and_does_not_use_print_rotation(tmp_path):
    import time

    transform = np.array([[0,-1,0,10], [1,0,0,20], [0,0,1,30], [0,0,0,1]], float)
    separate = transform.copy()
    separate[1, 3] += 20
    spec = {"joint": "snap", "bodies": [
        {"id": "moving", "stl": write(world.Manifold.cube([2,2,2]), tmp_path / "moving.stl"), "accuracy": "exact",
         "copies": [m.ravel().tolist() for m in (transform, separate, transform)], "print_up": [0,1,0]},
        {"id": "neighbor", "stl": write(cc.box([8.5,22.5,30.5], [9.5,23,31.5]), tmp_path / "neighbor.stl"), "accuracy": "exact"}]}
    bodies = world.load_bodies(spec, {})
    values = []
    for copy in range(3):
        job = {"stage": "copies", "connection": 0, "moving": ("moving", copy), "start": [0,0,0], "delta": [4,0,0],
               "obstacles": [("neighbor",0)], "offsets": {}, "variants": {}, "contacts": False}
        result = cc.evaluate_world_stage(spec, bodies, job, time.monotonic() + 30)
        values.append((result["copy"], result["checks"][0]["overlap_mm3"]))
    assert [i for i, _ in values] == [0,1,2]
    assert [v for _, v in values] == pytest.approx([.5,0,.5], abs=1e-12)


def test_seated_press_mask_allows_only_declared_ribs_in_the_named_host(tmp_path):
    import time

    spec = {"joint": "press", "keys": ["key"], "hosts": ["host", "other"],
            "connections": [{"hosts": [0,1]}], "variants": [{"compressed": "core", "cavity": "cavity"}],
            "bodies": [{"id": bid, "accuracy": "exact", "stl": write(solid, tmp_path / (bid + ".stl"))}
                       for bid, solid in [("key", cc.box([0,0,0],[2,2,2])), ("core", cc.box([0,0,0],[1,2,2])),
                                          ("cavity", cc.box([20,20,20],[21,21,21])), ("host", cc.box([1.5,0,0],[3,2,2])),
                                          ("other", cc.box([.5,0,0],[1.5,2,2])), ("neighbor", cc.box([1.5,0,0],[3,2,2]))]]}
    bodies = world.load_bodies(spec, {})
    job = {"stage": "seated", "connection": 0, "moving": ("key",0), "start": [0,0,0], "delta": [0,0,0],
           "obstacles": [(bid,0) for bid in ("host","other","neighbor")], "offsets": {}, "variants": {}, "contacts": True}
    result = cc.evaluate_world_stage(spec, bodies, job, time.monotonic() + 30)
    assert [c["overlap_mm3"] for c in result["checks"]] == [0,2,2]
    assert [c["declared_rib_overlap_mm3"] for c in result["checks"]] == [2,2,0]
    assert not result["passed"]


def test_fixed_single_worker_deadline_joins_only_its_own_pool(tmp_path, monkeypatch):
    import time

    spec = {"joint": "snap", "bodies": [{"id": "moving", "accuracy": "exact",
             "stl": write(world.Manifold.cube([2,2,2]), tmp_path / "moving.stl")}]}
    bodies = world.load_bodies(spec, {})
    job = {"stage": "expired", "connection": 0, "moving": ("moving",0), "start": [0,0,0], "delta": [4,0,0],
           "obstacles": [], "offsets": {}, "variants": {}, "contacts": False}
    original = pool.make_pool
    owned = []

    def capture(*args, **kwargs):
        workers = original(*args, **kwargs)
        owned.append(workers)
        return workers

    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "1")
    monkeypatch.setattr(pool, "make_pool", capture)
    with pytest.raises(TimeoutError, match="deadline"):
        pool.cut_witness(spec, bodies, [job], time.monotonic() - 1)
    assert len(owned) == 1 and owned[0]._processes == 1
    assert all(child.exitcode is not None for child in owned[0]._pool)


def test_original_source_would_falsely_block_the_actual_final_channel(tmp_path):
    import time

    original = cc.box([0,0,0], [4,4,4])
    final = original - cc.box([1,1,0], [3,3,4])
    key = cc.box([1.25,1.25,-1], [1.75,1.75,-.5])
    spec = {"joint": "snap", "bodies": [{"id": bid, "accuracy": "exact", "stl": write(solid, tmp_path / (bid + ".stl"))}
                                          for bid, solid in (("original",original),("final",final),("key",key))]}
    bodies = world.load_bodies(spec, {})
    job = {"stage": "replacement", "connection": 0, "moving": ("key",0), "start": [0,0,0], "delta": [0,0,5],
           "obstacles": [("final",0)], "offsets": {}, "variants": {}, "contacts": False}
    checked = cc.evaluate_world_stage(spec, bodies, job, time.monotonic() + 30)
    assert checked["passed"] and checked["checks"][0]["overlap_mm3"] == 0
    job["obstacles"] = [("original",0)]
    checked = cc.evaluate_world_stage(spec, bodies, job, time.monotonic() + 30)
    assert not checked["passed"] and checked["checks"][0]["overlap_mm3"] == pytest.approx(1., abs=1e-12)


@pytest.mark.parametrize("copies", [1, 2, 3])
@pytest.mark.parametrize("blocked", [False, True])
def test_snap_separation_keeps_completed_host_and_copy_poses(tmp_path, copies, blocked):
    import time

    matrices = [np.eye(4), world.translation([0,20,0]), np.eye(4)][:copies]
    shapes = [("A",[-3,0,0],[-1,2,2]), ("B",[-1,0,0],[1,2,2]), ("C",[1,0,0],[3,2,2]),
              ("K0",[100,100,100],[101,101,101]), ("K1",[110,100,100],[111,101,101]),
              ("K2",[120,100,100],[121,101,101]),
              ("neighbor",[5,0 if blocked else 10,0],[7,2 if blocked else 12,2])]
    spec = {"joint": "snap", "hosts": ["A","B","C"], "keys": ["K0","K1","K2"],
            "physical": [s[0] for s in shapes],
            "variants": [{"compressed": k, "cavity": k} for k in ("K0","K1","K2")],
            "connections": [{"hosts": pair, "registration": {"frame": np.column_stack([np.eye(3),np.zeros(3)]).tolist()}}
                            for pair in ([1,2],[0,1],[0,2])],
            "bodies": [{"id": bid, "accuracy": "exact", "stl": write(cc.box(lo,hi), tmp_path / (bid + ".stl")),
                        "copies": [m.ravel().tolist() for m in matrices]} for bid, lo, hi in shapes]}
    bodies = world.load_bodies(spec,{})
    jobs = [j for j in cc._world_jobs(spec,bodies) if j["stage"] == "host_separation_if_all_keys_removed"]
    for copy in range(copies):
        first, later, repeated = jobs[3*copy:3*copy+3]
        assert later["offsets"][("C",copy)] == [8,0,0]
        checked = cc.evaluate_world_stage(spec,bodies,later,time.monotonic()+30)
        assert next(c for c in checked["checks"] if c["obstacle"]=="C" and c["obstacle_copy"]==copy)["overlap_mm3"] == 0
        assert next(c for c in checked["checks"] if c["obstacle"]=="neighbor" and c["obstacle_copy"]==copy)["overlap_mm3"] == pytest.approx(8 if blocked else 0, abs=1e-9)
        assert checked["passed"] is (not blocked and not (copies == 3 and copy in (0,2)))
        assert repeated["start"] == [8,0,0] and repeated["delta"] == [0,0,0]
        assert repeated["offsets"][("B",copy)] == [8,0,0]
        if copy:
            assert first["offsets"][("C",0)] == first["offsets"][("B",0)] == [8,0,0]
        if copy == 2:
            cross_copy = cc.evaluate_world_stage(spec,bodies,first,time.monotonic()+30)
            assert next(c for c in cross_copy["checks"] if c["obstacle"]=="C" and c["obstacle_copy"]==0)["overlap_mm3"] == pytest.approx(8)
        assert all(bid not in spec["keys"] for bid, _ in later["obstacles"])
