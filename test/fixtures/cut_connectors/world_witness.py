"""Synthetic rows and obstacles for actual-main transport tests. No physical evidence."""

import importlib.util
import json
from pathlib import Path

import numpy as np
import trimesh

from clay_py import cut_connectors as cc

spec = importlib.util.spec_from_file_location("world_stock_fixture", Path(__file__).with_name("stock_membership.py"))
stock = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stock)


class Fixture(stock.ActualFixture):
    def __init__(self, folder, kind, plan):
        super().__init__(folder, kind, plan)
        # This fixed-world control keeps its original first-placement assertions.
        # Its independent weak load row can refuse without moving the world fixture.
        # Normal-budget late continuation has a separate actual-main control.
        search = plan["data"]["connector_development"]["search"]
        self.table["placement"] = {**self.table["placement"], "exact_checks": search["exact_checks"],
                                   "witnesses": search["witnesses"]}
        self.save()
        self.registration = np.asarray(plan["data"]["connector_development"]["connections"][0]["registration"]["frame"])
        self.copy = np.array([[0,-1,0,10],[1,0,0,20],[0,0,1,30],[0,0,0,1]], float)
        second = self.copy.copy()
        second[1,3] += 400
        self.copies = [self.copy.ravel().tolist(), second.ravel().tolist()]
        self.blocked = False
        far = self.folder / "far.stl"
        cc.export_solid(cc.box([10000,10000,10000],[10001,10001,10001]), far)
        self.far = far

    def bind(self, req):
        center = np.array([3,0,-3]) if self.kind == "snap" else np.array([14,0,0])
        if not self.blocked:
            center[1] += 1000
        blocker = trimesh.creation.box(extents=[.1,.1,.1])
        blocker.apply_translation(center)
        transform = np.eye(4)
        transform[:3] = self.registration
        blocker.apply_transform(transform)
        dense = trimesh.creation.icosphere(subdivisions=5)
        dense.apply_translation([2000,2000,2000])
        neighbor = self.folder / ("blocked.stl" if self.blocked else "clear.stl")
        trimesh.util.concatenate([blocker, dense]).export(neighbor)
        participants = [{"id": "neighbor", "role": "context", "stl": str(neighbor), "copies": [self.copies[0]]}]
        for bid, role in (("hardware", "hardware"), ("context", "context"), ("jig", "fixture")):
            participants.append({"id": bid, "role": role, "stl": str(self.far),
                                 "print": {"material": stock.profile_fixture.PRODUCT}})
        snapshot = super().bind(req, copies=self.copies, participants=participants,
                                joints=[{"id": "jig_hold", "type": "glue", "a": req["inputs"]["object"]["id"], "b": "jig"}])
        snapshot["mechanics"]["issues"] = [{"code": "synthetic_ordinary_finding", "severity": "warning"}]
        stock.profile_fixture.context_fixture.save(req, snapshot)
        (Path(req["out_dir"]).parent / "request.json").write_text(json.dumps(req, allow_nan=False, indent=2))
        return snapshot


def assert_unavailable_play(result, kind, errors):
    """Independent input/frame expectations for actual-main refusal evidence."""
    data = result["data"]["connector_development"]
    play, world = data["coupled_play"], data["exact_world"]
    assert play["status"] == "unavailable" and play["exact_inputs_bound"], play
    assert all(not play[field] for field in ("ready", "production_apply", "complete"))
    assert play["required_instances"] == play["input_instances"] == 2 * len(data["connections"])
    assert len(play["connections"]) == play["required_instances"]
    assert play["bounds"] == {"yaw": {"value": None, "limit": 2., "units": "degrees"},
                              "pitch": {"value": None, "limit": 2., "units": "degrees"},
                              "roll": {"value": None, "limit": 2., "units": "degrees"},
                              "seam_lateral": {"value": None, "limit": .3, "units": "mm"}}
    assert play["normal_key_float_mm"] is play["retained_contact_spans_mm"] is None
    assert play["axis_convention"]["seam_center_mm"] is None
    assert play["axis_convention"]["lateral_axes"] == ["Y", "Z"]
    assert not play["proof_assumptions"] and not play["limiting_poses"]
    assert all(state["status"] == "unavailable" for state in play["states"])
    fields = {reason["field"] for reason in play["reasons"]}
    assert {"seam_center", "loaded_displacement", "repaired_contacts"} <= fields
    assert ({"coupled_enclosure", "normal_key_float_mm", "retained_contacts", "directional_error_contacts"}
            if kind == "snap" else {"press_certificate"}) <= fields
    assert play["inputs"]["errors_mm"] == errors
    assert play["inputs"]["context_sha256"] == world["context_sha256"]
    assert play["inputs"]["profile_revision"] == data["profile_load"]["profile_revision"]
    bodies = {body["id"]: body for body in world["bodies"]}
    for item in play["connections"]:
        ci, copy = item["connection"], item["copy"]
        connection = data["connections"][ci]
        key = bodies[f"@cut-world/key/{ci}"]
        frame = np.eye(4)
        frame[:3] = np.asarray(connection["registration"]["frame"])
        expected = np.asarray(key["copies"][copy]).reshape(4, 4) @ frame
        assert np.array_equal(item["installed_key_frame"], expected)
        assert item["registration"] == connection["registration"]
        assert item["actual_cap_sha256"] == connection["actual_cap_sha256"]
        assert item["paired_footprint_sha256"] == connection["paired_footprint_sha256"]
        assert [body["id"] for body in item["bodies"]] == [f"@cut-world/host/{h}" for h in connection["hosts"]] + [key["id"]]
        for body in item["bodies"]:
            evidence = bodies[body["id"]]
            assert body["sha256"] == evidence["sha256"] and body["accuracy"] == "exact"
            assert body["world_matrix"] == evidence["copies"][copy]
            assert body["triangles"] == evidence["triangles"] and body["volume_mm3"] > 0
    if not world["geometric_subset_passed"]:
        assert "world_geometry" in fields
    identity = data["admission"]["assessment_identity"]
    assert all(data[key]["assessment_identity"] == identity for key in ("profile_load", "stock_membership", "exact_world", "coupled_play"))
    load, stock = data["profile_load"]["load"], data["stock_membership"]
    assert load["final_bodies"] == stock["final_bodies"]
    loaded = {b["id"]: b for b in load["final_bodies"]}
    for connection in play["connections"]:
        for body in connection["bodies"]:
            assert body["local_geometry_sha256"] == loaded[body["id"]]["local_geometry_sha256"]
            assert body["sha256"] == loaded[body["id"]]["sha256"]
    for check in stock["checks"]:
        assert check["final_host_sha256"] == loaded[f"@cut-world/host/{check['host']}"]["local_geometry_sha256"]
    assert not data["admission"]["scoped_software_passed"]
    assert data["admission"]["ordinary_issues"] == world["ordinary_issues"]
    json.dumps(result, allow_nan=False)


def _write_json_atomic(path, payload):
    import os

    path = Path(path)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(payload, allow_nan=False))
    os.replace(tmp, path)


def faulted_world_init(spec, packed):
    """Inject a failure inside the real owned initializer, only for cancellation tests."""
    import os
    import signal
    from clay_py import mechanics_pool

    phase, mode = os.environ["CLAY_WORLD_TEST_FAULT"].split(":")

    def fault(*args, **kwargs):
        marker = Path(os.environ["CLAY_WORLD_TEST_MARKERS"]) / f"{os.getpid()}.json"
        _write_json_atomic(marker, {"pid": os.getpid(), "phase": phase, "mode": mode})
        if mode == "fail":
            raise RuntimeError("synthetic " + phase + " failure")
        while True:
            signal.pause()

    if phase == "initialization":
        fault()
    elif phase == "preparation":
        cc._world_inputs = fault
    elif phase == "assessment":
        cc._assess_stock = fault
    else:
        mechanics_pool.pack_bodies = fault
    mechanics_pool._work_init(spec, packed)


def one_hanging_world_witness(job):
    """Hold one stage while a second real worker evaluates and becomes idle."""
    import os
    import signal
    from clay_py import mechanics_pool

    marker = Path(os.environ["CLAY_WORLD_TEST_MARKERS"])
    identity = {"pid": os.getpid(), "ppid": os.getppid(), "pgid": os.getpgrp(), "job": job}
    if job == 0:
        _write_json_atomic(marker / "held.json", identity)
        while True:
            signal.pause()
    result = mechanics_pool._work_cut_witness(job)
    _write_json_atomic(marker / f"completed-{job}.json", {**identity, "answer": result})
    return result


def late_failing_world_witness(job):
    """Keep real completed stages, then fail a later task in the owned worker."""
    import os
    import signal
    from clay_py import mechanics_pool

    markers = Path(os.environ["CLAY_WORLD_TEST_MARKERS"])
    if job == 1:
        mode = os.environ["CLAY_WORLD_TEST_LATE_FAILURE"]
        _write_json_atomic(markers / "failure.json", {"pid": os.getpid(), "mode": mode})
        if mode == "runtime":
            raise RuntimeError("synthetic later world stage failure")
        if mode == "timeout":
            original = cc.evaluate_world_stage
            def expired(*args):
                raise TimeoutError("synthetic later world stage deadline")
            cc.evaluate_world_stage = expired
            try:
                return mechanics_pool._work_cut_witness(job)
            finally:
                cc.evaluate_world_stage = original
        while True:
            signal.pause()
    answer = mechanics_pool._work_cut_witness(job)
    _write_json_atomic(markers / f"completed-{job}.json", answer)
    return answer


def lifetime_caller(payload_file, case, phase):
    """Owned subprocess caller for hard-cancellation tests. No signal/finally cleanup."""
    import os
    import signal
    import subprocess
    import time
    from types import SimpleNamespace

    case = Path(case)
    payload = json.loads(Path(payload_file).read_text())
    development = SimpleNamespace(data=payload["data"], hosts=range(payload["hosts"]), connectors=range(payload["keys"]))
    context = SimpleNamespace(snapshot=payload["snapshot"], bodies=payload["body_ids"], sha256=payload["context_sha256"])
    original = subprocess.Popen
    original_killpg = os.killpg
    launchers = []
    markers = case / "markers"
    markers.mkdir()
    os.environ.update(CLAY_MECHANICS_WORKERS="2", CLAY_WORLD_TEST_FAULT=phase + ":hang", CLAY_WORLD_TEST_MARKERS=str(markers))

    def launch(command, *args, **kwargs):
        command = list(command)
        entry = "from clay_py.mechanics_pool import _cut_prepare_main"
        receipt = case / "launcher.json"
        receipt_tmp = case / ".launcher.json.tmp"
        shutdown_file = markers / "shutdown.json"
        shutdown_tmp = markers / ".shutdown.json.tmp"
        prefix = [
            "import json, time",
            "from pathlib import Path",
            f"_rtmp = Path({str(receipt_tmp)!r}); _rtmp.write_text(json.dumps(dict(pid=os.getpid(), pgid=os.getpgrp(), guard=guard))); os.replace(_rtmp, {str(receipt)!r})",
        ]
        if phase in ("startup", "hold"):
            prefix += [f"while not Path({str(case / 'release')!r}).exists():", "    time.sleep(.01)"]
        elif phase == "shutdown":
            prefix += [
                "import atexit",
                "def shutdown_barrier():",
                f"    _stmp = Path({str(shutdown_tmp)!r}); _stmp.write_text(json.dumps(dict(pid=os.getpid(), pgid=os.getpgrp(), guard=guard))); os.replace(_stmp, {str(shutdown_file)!r})",
                "    while True:",
                "        time.sleep(.01)",
                "atexit.register(shutdown_barrier)",
            ]
        elif phase in ("deadline-transition", "deadline"):
            prefix += [f"import sys; sys.path.insert(0, {str(Path(__file__).parent)!r})",
                       "import world_witness; import clay_py.mechanics_pool as p; p._work_cut_witness=world_witness.one_hanging_world_witness"]
        else:
            prefix += [f"import sys; sys.path.insert(0, {str(Path(__file__).parent)!r})",
                       "import world_witness; import clay_py.mechanics_pool as p; p._work_init=world_witness.faulted_world_init"]
        command[-1] = command[-1].replace(entry, "\n    ".join([*prefix, entry]))
        process = original(command, *args, **kwargs)
        launchers.append(process.pid)
        return process

    def signal_group(pgid, sig):
        original_killpg(pgid, sig)
        if phase == "deadline-transition" and sig == signal.SIGTERM and pgid in launchers:
            _write_json_atomic(case / "timeout-term.json", {"caller": os.getpid(), "launcher": pgid, "signal": int(sig)})
            while True:
                signal.pause()

    subprocess.Popen = launch
    os.killpg = signal_group
    budget = cc.Budget()
    budget.witness_deadline = time.monotonic() + (8 if phase in ("deadline-transition", "deadline") else 25)
    result = cc.assess_world({"revision": "synthetic-lifetime-control"}, development, context,
                             payload["outputs"], payload["out_dir"], budget)
    _write_json_atomic(case / "result.json", result)


if __name__ == "__main__":
    import sys
    lifetime_caller(*sys.argv[1:])
