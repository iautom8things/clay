"""Pure retention controls. These invented bytes are not geometry or qualification."""

import copy
import datetime
from concurrent.futures import ThreadPoolExecutor
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import stat
import shutil
import subprocess
import threading
import time
from types import SimpleNamespace

import pytest

from clay_py import cut_candidate as candidate


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


@pytest.fixture
def bundle_request(tmp_path):
    source = tmp_path / "producer"
    source.mkdir()
    files = {
        "source/model.scad": (b"captured raw source\0\xff", "source"),
        "inputs/model.stl": (b"captured rendered bytes\r\n", "render"),
        "outputs/piece_1.stl": (b"first final exported host\0\x80", "model-piece"),
        "outputs/piece_2.stl": (b"second final exported host\r\n", "model-piece"),
        "outputs/connector_1.stl": (b"final exported connector\x00", "connector"),
        "preview/plan.png": (b"final picture bytes\xff\x00", "plan-picture"),
        "preview/caps.bin": (b"display data\x00\x01", "preview"),
    }
    assets = []
    for filename, (raw, role) in files.items():
        path = source / filename
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(raw)
        item = {"file": filename, "source": str(path), "role": role, "sha256": sha(raw)}
        if role in ("model-piece", "connector"):
            item["ref"] = "@candidate/" + path.stem
        assets.append(item)
    matrix = [1, 0, 0, 10.123456789012345, 0, 1, 0, 20.987654321098765, 0, 0, 1, 0, 0, 0, 0, 1]
    return {
        "root": tmp_path / "retained",
        "source_roots": [source],
        "record": {
            "submitted": {"joint": "press", "plan": True},
            "effective": {"joint": "press", "plan": True},
            "outputs": [{"file": item["file"], "role": item["role"], "ref": item["ref"],
                         "print": {"rotation": [0.123456789012345, 180, 0], "copies": [matrix]}}
                        for item in assets if "ref" in item],
            "registration": {"matrix": matrix, "barycentric": [0.123456789012345, 0.2, 0.676543210987655]},
            "checks": [{"code": "stock", "status": "refused", "wall_mm": 0.017}],
            "admission": {"ready": False, "production_apply": False, "complete": False,
                          "require_plan": True, "physical_capacity": None,
                          "tool": {"status": "unavailable", "reasons": ["no physical tool witness"]}},
        },
        "capture": {"status": "unavailable", "required": ["scene", "world", "sources", "setup", "generations", "patches"],
                    "items": {"scene": {"status": "captured", "identity": {"sha256": sha(b"scene"), "anchors": [matrix]}},
                              "world": {"status": "captured", "identity": {"copies": [matrix]}}},
                    "reasons": ["fixture deliberately lacks source dependencies, trusted generations and actual patches"]},
        "dependencies": [{"name": group + "/authority", "group": group, "sha256": sha(group.encode()),
                          "identity": {"version": "test-only"}}
                         for group in ("producer", "geometry", "host", "profile", "parity", "runtime")],
        "assets": assets,
        "expires_at": time.time() + 3600,
    }


def publish(req, **changes):
    return candidate.publish(**{**req, **changes})


def manifest(descriptor):
    return json.loads((Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes())


def visible(root):
    return sorted(path.name for path in root.iterdir() if not path.name.startswith(".")) if root.exists() else []


def assert_code(code, call):
    with pytest.raises(candidate.CandidateError) as error:
        call()
    assert error.value.code == code, str(error.value)


def candidate_command(descriptor, root, metadata, operation="lookup", destination=None, allocation=None, **env):
    command = [shutil.which("clay-py"), "cut-candidate", operation, "--root", str(root),
               "--id", descriptor["id"], "--manifest-sha256", descriptor["manifest_sha256"],
               "--manifest-out", str(metadata), "--remaining-ms", "30000"]
    if destination is not None:
        command += ["--destination-root", str(destination)]
    if allocation is not None:
        for name, value in allocation.items():
            command += ["--manifest-" + name, str(value)]
    child_env = {**os.environ, "CLAY_HOSTED": "false", **env}
    started = datetime.datetime.now(datetime.timezone.utc).isoformat()
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=child_env, start_new_session=True)
    pgid = os.getpgid(process.pid)
    try:
        stdout, stderr = process.communicate(timeout=40)
    except subprocess.TimeoutExpired:
        process.kill()
        process.communicate()
        raise
    finally:
        if evidence := os.environ.get("CLAY_CUT_TRANSPORT_EVIDENCE"):
            folder = Path(evidence) / "command-custody"
            folder.mkdir(parents=True, exist_ok=True)
            (folder / f"{process.pid}.json").write_text(json.dumps({
                "command": command, "started": started, "finished": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "pid": process.pid, "pgid": pgid, "exit_code": process.returncode,
                "environment_overrides": {"CLAY_HOSTED": "false", **env},
                "environment_sha256": sha(json.dumps(child_env, sort_keys=True).encode()), "reaped": process.returncode is not None,
            }))
    if evidence := os.environ.get("CLAY_CUT_TRANSPORT_EVIDENCE"):
        (Path(evidence) / "command-custody" / f"{process.pid}.stdout").write_bytes(stdout)
        (Path(evidence) / "command-custody" / f"{process.pid}.stderr").write_bytes(stderr)
    assert process.returncode == 0, stderr.decode()
    lines = stdout.splitlines()
    assert len(lines) == 1 and len(lines[0]) < 2048
    return json.loads(lines[0])


def allocated_identity(fd):
    info = os.fstat(fd)
    return {"device": info.st_dev, "inode": info.st_ino, "owner": info.st_uid}


@pytest.mark.parametrize("operation", ["lookup", "copy"])
def test_allocated_regular_export_preserves_the_held_fd_and_exact_large_bytes(operation, bundle_request, tmp_path):
    bundle_request["record"]["padding"] = "x" * (1024 * 1024 + 73)
    descriptor = publish(bundle_request)
    raw = (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes()
    destination = tmp_path / "copy" if operation == "copy" else None
    metadata = tmp_path / "allocated.json"
    with metadata.open("x+b") as held:
        identity = allocated_identity(held.fileno())
        done = candidate_command(descriptor, bundle_request["root"], metadata, operation, destination, allocation=identity)
        assert done["ok"] and held.tell() == 0
        assert stat.S_IMODE(os.fstat(held.fileno()).st_mode) == 0o600
        assert held.read() == raw and allocated_identity(held.fileno()) == identity
        assert done["manifest_sha256"] == sha(raw) and done["manifest_bytes"] == len(raw)
    assert held.closed


@pytest.mark.parametrize("change,code", [
    ({"device": -1}, "invalid_record"), ({"inode": 0}, "invalid_record"),
    ({"device": 0}, "mismatch"), ({"inode": 1}, "mismatch"), ({"owner": -1}, "invalid_record"),
])
def test_allocated_export_identity_refuses_without_writing(change, code, bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    out = tmp_path / "allocated.json"
    with out.open("x+b") as held:
        identity = {**allocated_identity(held.fileno()), **change}
        done = candidate_command(descriptor, bundle_request["root"], out, allocation=identity)
        assert not done["ok"] and done["code"] == code
        assert held.read() == b"" and out.read_bytes() == b""


@pytest.mark.parametrize("damage", ["incomplete", "nonempty", "owner", "symlink", "hardlink", "parent-link"])
def test_allocated_export_preserves_foreign_entries(damage, bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    raw = (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes()
    out = tmp_path / "allocated.json"
    with out.open("x+b") as held:
        identity = allocated_identity(held.fileno())
        foreign = tmp_path / "foreign"
        foreign.write_bytes(b"foreign sentinel")
        if damage == "incomplete":
            identity.pop("device")
        elif damage == "nonempty":
            held.write(b"already present")
            held.flush()
        elif damage == "owner":
            identity["owner"] += 1
        elif damage == "symlink":
            out.unlink()
            out.symlink_to(foreign)
        elif damage == "hardlink":
            os.link(out, tmp_path / "second-link")
        else:
            directory = tmp_path / "parent"
            directory.mkdir()
            (tmp_path / "linked-parent").symlink_to(directory, target_is_directory=True)
            out = tmp_path / "linked-parent/allocated.json"
        before = out.read_bytes() if out.is_file() else None
        before_mode = out.stat().st_mode if out.is_file() else None
        done = candidate_command(descriptor, bundle_request["root"], out, allocation=identity)
        assert not done["ok"] and done["reason"]
        if before is not None:
            assert out.read_bytes() == before
            assert out.stat().st_mode == before_mode
        assert foreign.read_bytes() == b"foreign sentinel"
    assert (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes() == raw


def test_allocated_export_rejects_malformed_direct_identity_before_copy(bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    for identity in ({"device": True, "inode": 1, "owner": 1}, {}, [], {"device": 1, "inode": 1, "owner": 1, "extra": 1}):
        assert_code("invalid_record", lambda: candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "copy",
            manifest_export=tmp_path / "out.json", manifest_export_identity=identity))
        assert not (tmp_path / "copy").exists() and not (tmp_path / "out.json").exists()


@pytest.mark.parametrize("operation", ["lookup", "copy"])
def test_local_command_hands_off_large_exact_semantics_without_producer(operation, bundle_request, tmp_path):
    bundle_request["record"]["large_transport_fixture"] = "x" * (1024 * 1024 + 73)
    descriptor = publish(bundle_request)
    source = Path(descriptor["dir"])
    raw = (source / candidate.MANIFEST).read_bytes()
    assert 1024 * 1024 < len(raw) <= candidate.MAX_METADATA_BYTES
    retained = {item["file"]: (source / item["file"]).read_bytes() for item in descriptor["assets"]}
    shutil.rmtree(bundle_request["source_roots"][0])
    metadata = tmp_path / "exact.json"
    destination = tmp_path / "copied" if operation == "copy" else None
    done = candidate_command(descriptor, bundle_request["root"], metadata, operation, destination)
    assert done["ok"] and done["bundle_valid"]
    assert done["id"] == descriptor["id"] and done["manifest_sha256"] == sha(raw)
    assert done["manifest_bytes"] == len(raw) and metadata.read_bytes() == raw
    assert not {"assets", "record", "capture", "dependencies"} & done.keys()
    assert json.loads(metadata.read_bytes())["record"] == bundle_request["record"]
    if destination:
        assert Path(done["dir"]).parent == destination
        assert (Path(done["dir"]) / candidate.MANIFEST).read_bytes() == raw
        for filename, original in retained.items():
            assert (Path(done["dir"]) / filename).read_bytes() == original


def test_export_uses_the_validation_pass_raw_bytes_not_a_reopen(bundle_request, tmp_path, monkeypatch):
    descriptor = publish(bundle_request)
    stored = Path(descriptor["dir"]) / candidate.MANIFEST
    raw = stored.read_bytes()
    validate = candidate._validate

    def change_after_validation(*args, **kwargs):
        result = validate(*args, **kwargs)
        stored.write_bytes(b"changed after validation")
        return result

    monkeypatch.setattr(candidate, "_validate", change_after_validation)
    out = tmp_path / "semantic.json"
    result = candidate.lookup(bundle_request["root"], descriptor["id"],
                              manifest_sha256=descriptor["manifest_sha256"], manifest_export=out)
    assert out.read_bytes() == raw and result["manifest_sha256"] == sha(raw)
    assert stored.read_bytes() == b"changed after validation"


@pytest.mark.parametrize("role", ["control", "worker"])
def test_command_refuses_hosted_before_preflight_or_files(role, tmp_path):
    descriptor = {"id": "0" * 64 + "." + "1" * 64, "manifest_sha256": "2" * 64}
    done = candidate_command(descriptor, tmp_path / "missing", tmp_path / "out.json",
                             CLAY_HOSTED="true", CLAY_ROLE=role)
    assert done["ok"] is False and done["code"] == "hosted"
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("change,code", [
    ({"id": "0" * 64 + "." + "1" * 64}, "missing"),
    ({"manifest_sha256": "0" * 64}, "mismatch"),
    ({"id": "0" * 64}, "unsupported_version"),
    ({"manifest_sha256": "bad"}, "invalid_record"),
])
def test_command_preserves_domain_refusal_and_original_source(change, code, bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    original = (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes()
    out = tmp_path / "out.json"
    done = candidate_command({**descriptor, **change}, bundle_request["root"], out)
    assert done["ok"] is False and done["code"] == code and done["reason"]
    assert not out.exists()
    assert (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes() == original


def test_export_refuses_inventory_paths_links_and_conflicts_without_overwrite(bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    stored = Path(descriptor["dir"])
    raw = (stored / candidate.MANIFEST).read_bytes()
    options = {"manifest_sha256": descriptor["manifest_sha256"]}
    assert_code("unsafe_path", lambda: candidate.lookup(bundle_request["root"], descriptor["id"],
                manifest_export=stored / "extra.json", **options))
    assert not (stored / "extra.json").exists()
    existing = tmp_path / "existing"
    existing.write_bytes(b"pre-existing")
    linked = tmp_path / "linked"
    linked.symlink_to(existing)
    for destination in (existing, linked):
        done = candidate_command(descriptor, bundle_request["root"], destination)
        assert done["ok"] is False
        assert existing.read_bytes() == b"pre-existing"
    assert linked.is_symlink() and (stored / candidate.MANIFEST).read_bytes() == raw


def test_export_cancellation_removes_only_its_new_file(bundle_request, tmp_path, monkeypatch):
    descriptor = publish(bundle_request)
    raw = (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes()
    cancelled = threading.Event()
    write = candidate._write

    def cancel_export(fd, data, budget):
        os.write(fd, data[:17])
        cancelled.set()
        return write(fd, data[17:], budget)

    monkeypatch.setattr(candidate, "_write", cancel_export)
    out = tmp_path / "out.json"
    assert_code("cancelled", lambda: candidate.lookup(bundle_request["root"], descriptor["id"],
                manifest_sha256=descriptor["manifest_sha256"], manifest_export=out, cancelled=cancelled.is_set))
    assert not out.exists()
    assert (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes() == raw


@pytest.mark.parametrize("stop", ["deadline", "expired"])
@pytest.mark.parametrize("allocated", [False, True])
def test_manifest_export_obeys_the_original_budget_and_expiry(bundle_request, tmp_path, monkeypatch, stop, allocated):
    descriptor = publish(bundle_request)
    raw = (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes()
    monkeypatch.setattr(candidate.time, "monotonic", lambda: 10.0)
    write = candidate._write

    def stop_export(fd, data, budget):
        if stop == "deadline":
            monkeypatch.setattr(candidate.time, "monotonic", lambda: 16.0)
        else:
            monkeypatch.setattr(candidate.time, "time", lambda: bundle_request["expires_at"])
        return write(fd, data, budget)

    monkeypatch.setattr(candidate, "_write", stop_export)
    out = tmp_path / "out.json"
    held = out.open("x+b") if allocated else None
    try:
        identity = allocated_identity(held.fileno()) if held else None
        assert_code(stop, lambda: candidate.lookup(bundle_request["root"], descriptor["id"],
                    manifest_sha256=descriptor["manifest_sha256"], manifest_export=out,
                    manifest_export_identity=identity, deadline=15.0))
        assert out.exists() == allocated
        if held:
            assert allocated_identity(held.fileno()) == identity
    finally:
        if held:
            held.close()
            assert held.closed
    assert (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes() == raw


def test_publication_keeps_exact_bytes_precision_roles_and_unavailable_admission(bundle_request):
    descriptor = publish(bundle_request)
    retained = manifest(descriptor)
    assert descriptor["bundle_valid"] is True
    assert descriptor["capture_status"] == "unavailable"
    assert not ({"fresh", "ready", "production_apply", "complete"} & descriptor.keys())
    assert retained["record"] == bundle_request["record"]
    assert retained["capture"] == bundle_request["capture"]
    assert retained["dependencies"] == bundle_request["dependencies"]
    assert retained["record"]["admission"]["physical_capacity"] is None
    assert retained["record"]["admission"]["ready"] is False
    for item in bundle_request["assets"]:
        assert (Path(descriptor["dir"]) / item["file"]).read_bytes() == Path(item["source"]).read_bytes()
    assert candidate.lookup(bundle_request["root"], descriptor["id"], expected={"record": bundle_request["record"]})["id"] == descriptor["id"]
    assert visible(bundle_request["root"]) == [Path(descriptor["dir"]).name]
    content, lifetime = descriptor["id"].split(".")
    assert Path(descriptor["dir"]).name == content
    assert len(content) == len(lifetime) == 64 and retained["version"] == 2


def test_copy_survives_producer_asset_deletion_and_preserves_manifest_bytes(bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    retained = Path(descriptor["dir"])
    expected = {item["file"]: (retained / item["file"]).read_bytes() for item in descriptor["assets"]}
    raw_manifest = (retained / candidate.MANIFEST).read_bytes()
    for item in bundle_request["assets"]:
        Path(item["source"]).unlink()
    copied = candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "consumer")
    assert copied["id"] == descriptor["id"]
    assert copied["reused"] is False
    assert copied["manifest_sha256"] == sha(raw_manifest)
    assert (Path(copied["dir"]) / candidate.MANIFEST).read_bytes() == raw_manifest
    for filename, raw in expected.items():
        assert (Path(copied["dir"]) / filename).read_bytes() == raw
    assert candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "consumer")["reused"] is True


def test_reuse_validates_existing_bundle_and_keeps_first_lifetime(bundle_request):
    first = publish(bundle_request)
    original = (Path(first["dir"]) / candidate.MANIFEST).read_bytes()
    second = publish(bundle_request, expires_at=bundle_request["expires_at"] + 3600)
    assert second["id"] == first["id"]
    assert second["reused"] is True
    assert second["expires_at"] == first["expires_at"]
    assert (Path(first["dir"]) / candidate.MANIFEST).read_bytes() == original
    (Path(first["dir"]) / first["assets"][0]["file"]).write_bytes(b"tampered")
    assert_code("hash_mismatch", lambda: publish(bundle_request))
    assert (Path(first["dir"]) / first["assets"][0]["file"]).read_bytes() == b"tampered"


def test_identical_concurrent_publications_expose_one_complete_directory(bundle_request, monkeypatch):
    finish = candidate._finish
    barrier = threading.Barrier(6)

    def simultaneous(*args):
        barrier.wait(timeout=10)
        return finish(*args)

    monkeypatch.setattr(candidate, "_finish", simultaneous)
    with ThreadPoolExecutor(max_workers=6) as pool:
        results = list(pool.map(lambda _: publish(bundle_request), range(6)))
    assert len({item["id"] for item in results}) == 1
    assert sum(not item["reused"] for item in results) == 1
    assert visible(bundle_request["root"]) == [Path(results[0]["dir"]).name]
    assert not list(bundle_request["root"].glob(".stage-*"))
    assert candidate.lookup(bundle_request["root"], results[0]["id"])["bundle_valid"] is True


def test_staging_is_not_a_discoverable_candidate(bundle_request, monkeypatch):
    original = candidate._transfer
    entered, resume = threading.Event(), threading.Event()

    def paused(fd, budget, target=None, **kwargs):
        if target is not None and not entered.is_set():
            entered.set()
            assert resume.wait(timeout=10)
        return original(fd, budget, target, **kwargs)

    monkeypatch.setattr(candidate, "_transfer", paused)
    with ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(publish, bundle_request)
        try:
            assert entered.wait(timeout=10)
            assert visible(bundle_request["root"]) == []
            assert len(list(bundle_request["root"].glob(".stage-*"))) == 1
            assert_code("missing", lambda: candidate.lookup(bundle_request["root"], "0" * 64 + "." + "0" * 64))
        finally:
            resume.set()
        descriptor = future.result(timeout=10)
    assert visible(bundle_request["root"]) == [Path(descriptor["dir"]).name]


@pytest.mark.parametrize("interruption", [KeyboardInterrupt, RuntimeError])
def test_interrupted_attempt_cleans_only_its_own_stage(bundle_request, monkeypatch, interruption):
    bundle_request["root"].mkdir()
    unrelated = bundle_request["root"] / ".stage-another-owner"
    unrelated.mkdir()
    (unrelated / "keep").write_text("other attempt")
    original = candidate._write

    def interrupted(fd, raw, budget):
        original(fd, raw, budget)
        raise interruption("injected after an owned partial write")

    monkeypatch.setattr(candidate, "_write", interrupted)
    with pytest.raises(interruption):
        publish(bundle_request)
    assert visible(bundle_request["root"]) == []
    assert list(bundle_request["root"].glob(".stage-*")) == [unrelated]
    assert (unrelated / "keep").read_text() == "other attempt"


@pytest.mark.parametrize("operation", ["publish", "copy"])
@pytest.mark.parametrize("stop", ["cancelled", "deadline"])
def test_chunked_transfer_obeys_request_cancellation_and_deadline(bundle_request, tmp_path, monkeypatch, operation, stop):
    descriptor = publish(bundle_request) if operation == "copy" else None
    cancelled = threading.Event()
    clock = [10.0]
    original = candidate._write
    monkeypatch.setattr(candidate.time, "monotonic", lambda: clock[0])
    monkeypatch.setattr(candidate, "CHUNK_BYTES", 8)

    def stop_after_chunk(fd, raw, budget):
        original(fd, raw, budget)
        cancelled.set()
        clock[0] = 20.0

    monkeypatch.setattr(candidate, "_write", stop_after_chunk)
    destination = tmp_path / "cancelled-copy"
    options = {"cancelled": cancelled.is_set} if stop == "cancelled" else {"deadline": 15.0}
    action = lambda: publish(bundle_request, **options) if operation == "publish" else candidate.copy(
        bundle_request["root"], descriptor["id"], destination, **options)
    assert_code(stop, action)
    root = bundle_request["root"] if operation == "publish" else destination
    assert visible(root) == []
    assert not list(root.glob(".stage-*"))


def test_lock_wait_has_the_request_deadline(bundle_request, monkeypatch):
    bundle_request["root"].mkdir()
    clock = [10.0]
    monkeypatch.setattr(candidate.time, "monotonic", lambda: clock[0])
    monkeypatch.setattr(candidate.time, "sleep", lambda _: clock.__setitem__(0, 20.0))
    with (bundle_request["root"] / ".publish.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        assert_code("deadline", lambda: publish(bundle_request, deadline=15.0))
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


@pytest.mark.parametrize("damage,code", [("missing", "mismatch"), ("tampered", "hash_mismatch"),
                                         ("extra", "mismatch"), ("empty-directory", "mismatch"),
                                         ("symlink-file", "unsafe_path"), ("symlink-directory", "unsafe_path"),
                                         ("hardlink", "unsafe_path")])
def test_lookup_and_copy_refuse_damaged_inventory(bundle_request, tmp_path, damage, code):
    descriptor = publish(bundle_request)
    folder = Path(descriptor["dir"])
    asset = folder / descriptor["assets"][0]["file"]
    if damage == "missing":
        asset.unlink()
    elif damage == "tampered":
        asset.write_bytes(b"same bytes are no longer present")
    elif damage == "extra":
        (folder / "undeclared").write_bytes(b"extra")
    elif damage == "empty-directory":
        (folder / "undeclared").mkdir()
    elif damage == "symlink-file":
        asset.unlink()
        asset.symlink_to(bundle_request["assets"][0]["source"])
    elif damage == "symlink-directory":
        asset.unlink()
        asset.parent.rmdir()
        asset.parent.symlink_to(Path(bundle_request["assets"][0]["source"]).parent, target_is_directory=True)
    else:
        os.link(asset, tmp_path / "other-hardlink")
    assert_code(code, lambda: candidate.lookup(bundle_request["root"], descriptor["id"]))
    assert_code(code, lambda: candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "consumer"))
    assert not (tmp_path / "consumer").exists()


def test_expired_bundle_is_refused_instead_of_recreated(bundle_request, monkeypatch, tmp_path):
    descriptor = publish(bundle_request)
    original = (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes()
    monkeypatch.setattr(candidate.time, "time", lambda: bundle_request["expires_at"] + 1)
    assert_code("expired", lambda: candidate.lookup(bundle_request["root"], descriptor["id"]))
    assert_code("expired", lambda: candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "consumer"))
    assert_code("expired", lambda: publish(bundle_request, expires_at=bundle_request["expires_at"] + 3600))
    assert (Path(descriptor["dir"]) / candidate.MANIFEST).read_bytes() == original


@pytest.mark.parametrize("group", ["producer", "geometry", "host", "profile", "parity", "runtime"])
def test_changed_governing_dependency_changes_identity_and_refuses_old_lookup(bundle_request, group):
    first = publish(bundle_request)
    dependencies = copy.deepcopy(bundle_request["dependencies"])
    next(item for item in dependencies if item["group"] == group)["sha256"] = sha(b"changed authority")
    assert_code("mismatch", lambda: candidate.lookup(bundle_request["root"], first["id"], expected={"dependencies": dependencies}))
    second = publish(bundle_request, dependencies=dependencies)
    assert first["id"] != second["id"]


@pytest.mark.parametrize("name", ["scene", "neighbor", "anchor", "setup", "request-generation", "profile", "patches"])
def test_changed_capture_identity_refuses_old_lookup_without_inventing_completeness(bundle_request, name):
    first = publish(bundle_request)
    capture = copy.deepcopy(bundle_request["capture"])
    capture["items"][name] = {"status": "captured", "identity": {"sha256": sha(name.encode())}}
    assert_code("mismatch", lambda: candidate.lookup(bundle_request["root"], first["id"], expected={"capture": capture}))
    second = publish(bundle_request, capture=capture)
    assert second["id"] != first["id"]
    assert second["capture_status"] == "unavailable"


@pytest.mark.parametrize("value", [float("nan"), float("inf"), float("-inf"), (1, 2), {1: "wrong key"}, b"not JSON"])
def test_publish_refuses_non_finite_or_non_json_records_before_staging(bundle_request, value):
    record = {**bundle_request["record"], "invalid": value}
    assert_code("invalid_json", lambda: publish(bundle_request, record=record))
    assert not bundle_request["root"].exists()


@pytest.mark.parametrize("change", ["missing-status", "false-complete", "empty-required", "missing-reason", "missing-item-identity"])
def test_missing_capture_is_never_defaulted_to_complete(bundle_request, change):
    capture = copy.deepcopy(bundle_request["capture"])
    if change == "missing-status":
        del capture["status"]
    elif change == "false-complete":
        capture.update(status="complete", reasons=[])
    elif change == "empty-required":
        capture["required"] = []
    elif change == "missing-reason":
        capture["reasons"] = []
    else:
        del capture["items"]["scene"]["identity"]
    assert_code("invalid_record", lambda: publish(bundle_request, capture=capture))
    assert not bundle_request["root"].exists()


def test_declared_capture_completeness_does_not_promote_admission(bundle_request):
    capture = {"status": "complete", "required": bundle_request["capture"]["required"], "reasons": [],
               "items": {name: {"status": "captured", "identity": {"fixture": "test-only"}}
                         for name in bundle_request["capture"]["required"]}}
    descriptor = publish(bundle_request, capture=capture)
    assert descriptor["capture_status"] == "complete"
    assert manifest(descriptor)["record"]["admission"] == bundle_request["record"]["admission"]
    assert not ({"fresh", "ready", "production_apply", "complete"} & descriptor.keys())


@pytest.mark.parametrize("path", ["../escaped", "/absolute", "a/../../escaped", "a//b", "./b", "a\\b", "bundle.json", "bundle.json/x"])
def test_asset_paths_cannot_escape_or_replace_the_manifest(bundle_request, path):
    assets = copy.deepcopy(bundle_request["assets"])
    assets[0]["file"] = path
    assert_code("unsafe_path" if path not in ("bundle.json", "bundle.json/x") else "invalid_record",
                lambda: publish(bundle_request, assets=assets))
    assert not bundle_request["root"].exists()


@pytest.mark.parametrize("escape", ["outside", "source-link", "source-directory-link", "root-link", "candidate-link", "lock-link"])
def test_owned_path_boundaries_refuse_symlink_and_outside_sources(bundle_request, tmp_path, escape):
    assets = copy.deepcopy(bundle_request["assets"])
    root = bundle_request["root"]
    if escape == "outside":
        outside = tmp_path / "outside"
        outside.write_bytes(Path(assets[0]["source"]).read_bytes())
        assets[0]["source"] = str(outside)
    elif escape == "source-link":
        path = Path(assets[0]["source"])
        original = path.with_suffix(".original")
        path.rename(original)
        path.symlink_to(original)
    elif escape == "source-directory-link":
        path = Path(assets[0]["source"]).parent
        original = path.with_name("real-source")
        path.rename(original)
        path.symlink_to(original, target_is_directory=True)
    elif escape == "root-link":
        actual = tmp_path / "real-retained"
        actual.mkdir()
        root.symlink_to(actual, target_is_directory=True)
    elif escape == "candidate-link":
        descriptor = publish(bundle_request)
        actual = tmp_path / "moved-candidate"
        Path(descriptor["dir"]).rename(actual)
        Path(descriptor["dir"]).symlink_to(actual, target_is_directory=True)
        assert_code("unsafe_path", lambda: candidate.lookup(root, descriptor["id"]))
        return
    else:
        root.mkdir()
        (root / ".publish.lock").symlink_to(tmp_path / "outside-lock")
    assert_code("unsafe_path", lambda: publish(bundle_request, assets=assets))
    assert visible(root) == []
    assert not list(root.glob(".stage-*"))


@pytest.mark.parametrize("damage,code", [("duplicate-key", "invalid_json"), ("nan", "invalid_json"),
                                         ("overflow", "invalid_json"), ("bad-id", "mismatch"),
                                         ("changed-record", "mismatch"), ("boolean-size", "invalid_record"),
                                         ("boolean-version", "invalid_record"), ("boolean-expiry", "invalid_record")])
def test_lookup_refuses_malformed_manifest(bundle_request, damage, code):
    descriptor = publish(bundle_request)
    path = Path(descriptor["dir"]) / candidate.MANIFEST
    value = manifest(descriptor)
    if damage == "duplicate-key":
        raw = b'{"version":1,"version":1}'
    elif damage == "nan":
        raw = b'{"value":NaN}'
    elif damage == "overflow":
        raw = b'{"value":1e999}'
    else:
        if damage == "bad-id":
            value["id"] = "f" * 64
        elif damage == "changed-record":
            value["record"]["admission"]["ready"] = True
        elif damage == "boolean-size":
            value["assets"][0]["size"] = True
        elif damage == "boolean-version":
            value["version"] = True
        else:
            value["expires_at"] = True
        raw = json.dumps(value).encode()
    path.write_bytes(raw)
    assert_code(code, lambda: candidate.lookup(bundle_request["root"], descriptor["id"]))


def test_source_hash_mismatch_cannot_publish_or_repair_input(bundle_request):
    source = Path(bundle_request["assets"][0]["source"])
    source.write_bytes(b"source changed after capture")
    assert_code("hash_mismatch", lambda: publish(bundle_request))
    assert source.read_bytes() == b"source changed after capture"
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


def test_source_mutation_during_copy_is_refused(bundle_request, monkeypatch):
    original = candidate._write
    source = Path(bundle_request["assets"][0]["source"])
    changed = False

    def mutate(fd, raw, budget):
        nonlocal changed
        original(fd, raw, budget)
        if not changed:
            changed = True
            source.write_bytes(source.read_bytes() + b"changed during copy")

    monkeypatch.setattr(candidate, "_write", mutate)
    assert_code("changed", lambda: publish(bundle_request))
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


def test_existing_empty_directory_is_refused_without_replacement(bundle_request):
    descriptor = publish(bundle_request)
    folder = Path(descriptor["dir"])
    for path in sorted(folder.rglob("*"), key=lambda path: len(path.parts), reverse=True):
        path.rmdir() if path.is_dir() else path.unlink()
    inode = folder.stat().st_ino
    assert_code("missing", lambda: publish(bundle_request))
    assert folder.stat().st_ino == inode
    assert list(folder.iterdir()) == []


def test_byte_bounds_are_checked_before_copy(bundle_request, monkeypatch):
    monkeypatch.setattr(candidate, "MAX_ASSET_BYTES", 2)
    writes = []
    monkeypatch.setattr(candidate, "_write", lambda *args: writes.append(args))
    assert_code("invalid_record", lambda: publish(bundle_request))
    assert writes == []
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


def test_copy_refuses_a_different_manifest_already_published_for_the_same_content(bundle_request, tmp_path):
    first = publish(bundle_request)
    destination = tmp_path / "independent-retention"
    second = publish(bundle_request, root=destination, expires_at=bundle_request["expires_at"] + 1)
    assert first["id"] != second["id"]
    assert Path(first["dir"]).name == Path(second["dir"]).name
    original = (Path(second["dir"]) / candidate.MANIFEST).read_bytes()
    assert_code("mismatch", lambda: candidate.copy(bundle_request["root"], first["id"], destination))
    out = tmp_path / "exact.json"
    done = candidate_command(first, bundle_request["root"], out, "copy", destination)
    assert done["ok"] is False and done["code"] == "mismatch" and not out.exists()
    assert (Path(second["dir"]) / candidate.MANIFEST).read_bytes() == original
    assert not list(destination.glob(".stage-*"))


def test_interruption_opening_new_stage_removes_that_owned_directory(bundle_request, monkeypatch):
    original = candidate._open_directory

    def interrupted(parent, name):
        if name.startswith(".stage-"):
            raise KeyboardInterrupt("interrupted while opening the newly created stage")
        return original(parent, name)

    monkeypatch.setattr(candidate, "_open_directory", interrupted)
    with pytest.raises(KeyboardInterrupt):
        publish(bundle_request)
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


@pytest.mark.parametrize("invalid", [None, {}, [{"name": "missing-group", "sha256": "f" * 64}],
                                   [{"name": "bad-hash", "group": "producer", "sha256": "x" * 64}]])
def test_governing_dependencies_must_be_explicit_and_well_typed(bundle_request, invalid):
    assert_code("invalid_record", lambda: publish(bundle_request, dependencies=invalid))
    assert not bundle_request["root"].exists()


@pytest.mark.parametrize("damage", ["duplicate-file", "duplicate-ref", "file-directory-conflict", "invalid-sha"])
def test_asset_inventory_conflicts_are_refused_before_staging(bundle_request, damage):
    assets = copy.deepcopy(bundle_request["assets"])
    if damage == "duplicate-file":
        assets[1]["file"] = assets[0]["file"]
    elif damage == "duplicate-ref":
        refs = [item for item in assets if "ref" in item]
        refs[1]["ref"] = refs[0]["ref"]
    elif damage == "file-directory-conflict":
        assets[1]["file"] = assets[0]["file"] + "/nested"
    else:
        assets[0]["sha256"] = "wrong"
    assert_code("invalid_record", lambda: publish(bundle_request, assets=assets))
    assert not bundle_request["root"].exists()


def test_missing_manifest_is_not_a_complete_candidate(bundle_request):
    descriptor = publish(bundle_request)
    (Path(descriptor["dir"]) / candidate.MANIFEST).unlink()
    assert_code("missing", lambda: candidate.lookup(bundle_request["root"], descriptor["id"]))
    assert_code("missing", lambda: publish(bundle_request))


def test_expiry_during_copy_cannot_publish_a_complete_candidate(bundle_request, tmp_path, monkeypatch):
    descriptor = publish(bundle_request)
    clock = [bundle_request["expires_at"] - 1]
    monkeypatch.setattr(candidate.time, "time", lambda: clock[0])
    original = candidate._write

    def expire(fd, raw, budget):
        original(fd, raw, budget)
        clock[0] = bundle_request["expires_at"] + 1

    monkeypatch.setattr(candidate, "_write", expire)
    destination = tmp_path / "expired-copy"
    assert_code("expired", lambda: candidate.copy(bundle_request["root"], descriptor["id"], destination))
    assert visible(destination) == []
    assert not list(destination.glob(".stage-*"))


def test_deadline_and_cancellation_are_checked_before_creating_owned_roots(bundle_request):
    assert_code("deadline", lambda: publish(bundle_request, deadline=time.monotonic() - 1))
    assert_code("cancelled", lambda: publish(bundle_request, cancelled=lambda: True))
    assert not bundle_request["root"].exists()


def test_metadata_bounds_refuse_excessive_nesting_before_staging(bundle_request):
    value = "leaf"
    for _ in range(65):
        value = [value]
    assert_code("invalid_json", lambda: publish(bundle_request, record={"nested": value}))
    assert not bundle_request["root"].exists()


def test_named_unavailable_dependencies_keep_their_unknown_state_and_identity(bundle_request):
    dependencies = [*bundle_request["dependencies"], {"name": "runtime/content", "group": "runtime",
                    "status": "unavailable", "reason": "version metadata is not a content receipt"}]
    first = publish(bundle_request, dependencies=dependencies)
    saved = manifest(first)
    assert saved["dependencies"][-1] == dependencies[-1]
    assert "sha256" not in saved["dependencies"][-1]
    assert candidate.lookup(bundle_request["root"], first["id"], expected={"dependencies": dependencies})["bundle_valid"]
    changed = copy.deepcopy(dependencies)
    changed[-1]["reason"] = "effective runtime content still unavailable after tool change"
    assert_code("mismatch", lambda: candidate.lookup(bundle_request["root"], first["id"], expected={"dependencies": changed}))
    assert publish(bundle_request, dependencies=changed)["id"] != first["id"]


@pytest.mark.parametrize("boundary", ["root", "source", "source_root", "copy_root"])
def test_nul_paths_refuse_explicitly_without_leaking_owned_staging(bundle_request, tmp_path, boundary):
    if boundary == "root":
        assert_code("unsafe_path", lambda: publish(bundle_request, root=str(bundle_request["root"]) + "\0"))
    elif boundary == "source":
        assets = copy.deepcopy(bundle_request["assets"])
        assets[0]["source"] += "\0"
        assert_code("unsafe_path", lambda: publish(bundle_request, assets=assets))
    elif boundary == "source_root":
        assert_code("unsafe_path", lambda: publish(bundle_request, source_roots=[str(bundle_request["source_roots"][0]) + "\0"]))
    else:
        first = publish(bundle_request)
        assert_code("unsafe_path", lambda: candidate.copy(bundle_request["root"], first["id"], str(tmp_path / "copy") + "\0"))
    assert not list(bundle_request["root"].glob(".stage-*"))


@pytest.mark.parametrize("field", ["created_at", "expires_at"])
@pytest.mark.parametrize("expired", [False, True])
def test_lifetime_edits_refuse_original_key_without_repair(bundle_request, monkeypatch, tmp_path, field, expired):
    descriptor = publish(bundle_request)
    path = Path(descriptor["dir"]) / candidate.MANIFEST
    value = manifest(descriptor)
    value[field] += 1
    raw = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    path.write_bytes(raw)
    if expired:
        monkeypatch.setattr(candidate.time, "time", lambda: bundle_request["expires_at"] + 1)
    assert_code("mismatch", lambda: candidate.lookup(bundle_request["root"], descriptor["id"]))
    assert_code("mismatch", lambda: candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "consumer"))
    assert_code("mismatch", lambda: publish(bundle_request, expires_at=bundle_request["expires_at"] + 3600))
    assert path.read_bytes() == raw
    assert not (tmp_path / "consumer").exists()


def test_recomputed_stored_lifetime_key_cannot_satisfy_original_descriptor(bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    path = Path(descriptor["dir"]) / candidate.MANIFEST
    value = manifest(descriptor)
    value["expires_at"] += 3600
    value["id"] = candidate._candidate_key(value, candidate._Budget(None, None))
    raw = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    path.write_bytes(raw)
    for key, digest in ((descriptor["id"], None), (value["id"], descriptor["manifest_sha256"])):
        assert_code("mismatch", lambda: candidate.lookup(bundle_request["root"], key, manifest_sha256=digest))
        assert_code("mismatch", lambda: candidate.copy(bundle_request["root"], key, tmp_path / "consumer", manifest_sha256=digest))
    assert path.read_bytes() == raw


def test_noncanonical_manifest_is_not_reused_or_copied(bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    path = Path(descriptor["dir"]) / candidate.MANIFEST
    raw = json.dumps(manifest(descriptor), indent=2).encode()
    path.write_bytes(raw)
    assert_code("mismatch", lambda: candidate.lookup(bundle_request["root"], descriptor["id"]))
    assert_code("mismatch", lambda: candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "consumer"))
    assert_code("mismatch", lambda: publish(bundle_request))
    assert path.read_bytes() == raw


def test_original_manifest_sha_is_checked_before_destination_creation(bundle_request, tmp_path):
    descriptor = publish(bundle_request)
    assert candidate.lookup(bundle_request["root"], descriptor["id"], manifest_sha256=descriptor["manifest_sha256"])["bundle_valid"]
    assert_code("mismatch", lambda: candidate.lookup(bundle_request["root"], descriptor["id"], manifest_sha256="0" * 64))
    assert_code("mismatch", lambda: candidate.copy(bundle_request["root"], descriptor["id"], tmp_path / "consumer", manifest_sha256="0" * 64))
    assert not (tmp_path / "consumer").exists()


@pytest.mark.parametrize("key,code", [("f" * 64, "unsupported_version"), ("../escape", "unsafe_path"),
                                      ("f" * 64 + "." + "a" * 63, "unsafe_path"),
                                      ("f" * 64 + "." + "A" * 64, "unsafe_path"),
                                      ("f" * 64 + "." + "a" * 64 + ".", "unsafe_path")])
def test_legacy_and_malformed_keys_refuse_before_filesystem_access(tmp_path, key, code):
    assert_code(code, lambda: candidate.lookup(tmp_path / "absent", key))
    assert_code(code, lambda: candidate.copy(tmp_path / "absent", key, tmp_path / "consumer"))
    assert not (tmp_path / "consumer").exists()


def test_version_one_manifest_is_explicitly_unsupported(bundle_request):
    descriptor = publish(bundle_request)
    path = Path(descriptor["dir"]) / candidate.MANIFEST
    value = manifest(descriptor)
    value["version"] = 1
    raw = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    path.write_bytes(raw)
    assert_code("unsupported_version", lambda: candidate.lookup(bundle_request["root"], descriptor["id"]))
    assert_code("unsupported_version", lambda: publish(bundle_request))
    assert path.read_bytes() == raw


def drift_timestamp(source):
    info = source.stat()
    os.utime(source, ns=(info.st_atime_ns, info.st_mtime_ns + 1_000_000_000))


@pytest.fixture
def transfer_bytes(tmp_path):
    source, target = tmp_path / "source", tmp_path / "target"
    raw = b"unchanged exact transfer bytes across chunks"
    source.write_bytes(raw)
    return source, target, raw


def test_timestamp_drift_revalidates_once_without_rewriting_target(transfer_bytes, monkeypatch):
    source, target, raw = transfer_bytes
    original_write, original_read = candidate._write, os.read
    written, read = [], []
    monkeypatch.setattr(candidate, "CHUNK_BYTES", 8)

    def write(fd, chunk, budget):
        original_write(fd, chunk, budget)
        written.append(bytes(chunk))
        if len(written) == 1:
            drift_timestamp(source)

    def observe(fd, count):
        chunk = original_read(fd, count)
        read.append(chunk)
        return chunk

    monkeypatch.setattr(candidate, "_write", write)
    monkeypatch.setattr(candidate.os, "read", observe)
    with source.open("rb") as incoming, target.open("wb") as outgoing:
        assert candidate._transfer(incoming.fileno(), candidate._Budget(None, None), outgoing.fileno(), label="preview/caps.bin") == (sha(raw), len(raw))
    assert target.read_bytes() == b"".join(written) == raw
    assert b"".join(read) == raw + raw and read.count(b"") == 2


@pytest.mark.parametrize("change", ["same-size", "append", "truncate", "hardlink"])
def test_transfer_mutations_refuse_with_asset_and_changed_fields(transfer_bytes, monkeypatch, tmp_path, change):
    source, target, raw = transfer_bytes
    original = candidate._write
    changed = False
    monkeypatch.setattr(candidate, "CHUNK_BYTES", 8)

    def mutate(fd, chunk, budget):
        nonlocal changed
        original(fd, chunk, budget)
        if not changed:
            changed = True
            if change == "hardlink":
                os.link(source, tmp_path / "other-link")
            else:
                replacement = b"X" + raw[1:] if change == "same-size" else raw + b"append" if change == "append" else raw[:8]
                source.write_bytes(replacement)
                drift_timestamp(source)

    monkeypatch.setattr(candidate, "_write", mutate)
    with source.open("rb") as incoming, target.open("wb") as outgoing:
        with pytest.raises(candidate.CandidateError) as error:
            candidate._transfer(incoming.fileno(), candidate._Budget(None, None), outgoing.fileno(), label="outputs/host.stl")
    assert error.value.code == "changed"
    assert "outputs/host.stl" in error.value.reason
    assert {"same-size": "revalidation bytes differ", "append": "size=", "truncate": "size=", "hardlink": "links="}[change] in error.value.reason


@pytest.mark.parametrize("index", [0, 1, 5, 6])
def test_identity_and_security_stamp_changes_never_retry(transfer_bytes, monkeypatch, index):
    source, target, _ = transfer_bytes
    original = candidate._stamp
    calls = []

    def stamp(fd):
        value = list(original(fd))
        calls.append(fd)
        if len(calls) == 2:
            value[index] += 1
        return tuple(value)

    monkeypatch.setattr(candidate, "_stamp", stamp)
    with source.open("rb") as incoming, target.open("wb") as outgoing:
        assert_code("changed", lambda: candidate._transfer(incoming.fileno(), candidate._Budget(None, None), outgoing.fileno()))
    assert len(calls) == 2


def test_second_timestamp_change_refuses_without_a_third_read(transfer_bytes, monkeypatch):
    source, target, _ = transfer_bytes
    original = os.read
    completed = []

    def read(fd, count):
        chunk = original(fd, count)
        if not chunk:
            completed.append(fd)
            drift_timestamp(source)
        return chunk

    monkeypatch.setattr(candidate.os, "read", read)
    with source.open("rb") as incoming, target.open("wb") as outgoing:
        assert_code("changed", lambda: candidate._transfer(incoming.fileno(), candidate._Budget(None, None), outgoing.fileno()))
    assert len(completed) == 2


@pytest.mark.parametrize("stop", ["deadline", "cancelled"])
def test_revalidation_keeps_original_budget_and_cleans_staging(bundle_request, monkeypatch, stop):
    source = Path(bundle_request["assets"][0]["source"])
    inode = source.stat().st_ino
    original_write, original_read = candidate._write, os.read
    clock, cancelled, passes, writes = [10.0], threading.Event(), [0], []
    monkeypatch.setattr(candidate.time, "monotonic", lambda: clock[0])
    monkeypatch.setattr(candidate, "CHUNK_BYTES", 8)

    def write(fd, chunk, budget):
        original_write(fd, chunk, budget)
        writes.append(fd)
        if len(writes) == 1:
            drift_timestamp(source)

    def read(fd, count):
        chunk = original_read(fd, count)
        if os.fstat(fd).st_ino == inode:
            if not chunk:
                passes[0] += 1
            elif passes[0] == 1:
                clock[0] = 20.0
                cancelled.set()
        return chunk

    monkeypatch.setattr(candidate, "_write", write)
    monkeypatch.setattr(candidate.os, "read", read)
    options = {"deadline": 15.0} if stop == "deadline" else {"cancelled": cancelled.is_set}
    assert_code(stop, lambda: publish(bundle_request, **options))
    assert passes[0] == 1
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


def test_revalidation_never_refreshes_declared_sha(bundle_request, monkeypatch):
    source = Path(bundle_request["assets"][0]["source"])
    assets = copy.deepcopy(bundle_request["assets"])
    assets[0]["sha256"] = "f" * 64
    original, writes = candidate._write, []

    def write(fd, chunk, budget):
        original(fd, chunk, budget)
        writes.append(fd)
        if len(writes) == 1:
            drift_timestamp(source)

    monkeypatch.setattr(candidate, "_write", write)
    assert_code("hash_mismatch", lambda: publish(bundle_request, assets=assets))
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


def test_publication_lock_retries_one_enoent_on_same_live_root(tmp_path, monkeypatch):
    original_open = os.open
    attempts, opened = [], []
    with candidate._root(tmp_path) as (root_fd, _):
        def open_lock(name, flags, mode=0o777, *, dir_fd=None):
            if name == ".publish.lock":
                attempts.append((dir_fd, flags, mode))
                if len(attempts) == 1:
                    (tmp_path / "other-owned-stage").mkdir()
                    raise FileNotFoundError(errno.ENOENT, "injected first lock open", name)
            fd = original_open(name, flags, mode, dir_fd=dir_fd)
            if name == ".publish.lock":
                opened.append(fd)
            return fd

        monkeypatch.setattr(candidate.os, "open", open_lock)
        with candidate._publication_lock(root_fd, candidate._Budget(None, None)):
            assert (tmp_path / ".publish.lock").is_file()
        expected = (root_fd, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        assert attempts == [expected, expected]
        assert (tmp_path / "other-owned-stage").is_dir()
        assert os.fstat(root_fd).st_ino == tmp_path.stat().st_ino
        with pytest.raises(OSError) as closed:
            os.fstat(opened[0])
        assert closed.value.errno == errno.EBADF
        assert (tmp_path / ".publish.lock").exists()


def test_permanent_lock_enoent_has_two_attempt_ceiling_and_owned_cleanup(bundle_request, monkeypatch):
    root = bundle_request["root"]
    foreign = root / ".stage-foreign"
    foreign.mkdir(parents=True)
    sentinel = foreign / "sentinel"
    sentinel.write_bytes(b"foreign stage remains")
    original_open, attempts = os.open, []

    def open_lock(name, flags, mode=0o777, *, dir_fd=None):
        if name == ".publish.lock":
            attempts.append((dir_fd, flags, mode))
            raise FileNotFoundError(errno.ENOENT, "injected permanent lock failure", name)
        return original_open(name, flags, mode, dir_fd=dir_fd)

    monkeypatch.setattr(candidate.os, "open", open_lock)
    with pytest.raises(candidate.CandidateError) as error:
        publish(bundle_request)
    assert error.value.code == "missing"
    assert "ENOENT after 2 attempts" in error.value.reason and "device,inode=" in error.value.reason
    assert len(attempts) == 2 and attempts[0] == attempts[1]
    assert visible(root) == [] and list(root.glob(".stage-*")) == [foreign]
    assert sentinel.read_bytes() == b"foreign stage remains"
    assert not (root / ".publish.lock").exists()
    for item in bundle_request["assets"]:
        assert sha(Path(item["source"]).read_bytes()) == item["sha256"]


@pytest.mark.parametrize("field,phase,code", [("device", 2, "changed"), ("inode", 2, "changed"),
    ("owner", 1, "ownership"), ("owner", 2, "ownership"), ("links", 1, "unsafe_path"),
    ("links", 2, "unsafe_path"), ("mode", 1, "unsafe_path"), ("mode", 2, "unsafe_path")])
def test_publication_root_identity_and_security_refuse_before_retry(tmp_path, monkeypatch, field, phase, code):
    original_open, original_stat = os.open, os.fstat
    attempts, observations = [], []
    with candidate._root(tmp_path) as (root_fd, _):
        before = original_stat(root_fd)

        def observed_stat(fd):
            info = original_stat(fd)
            if fd != root_fd:
                return info
            observations.append(fd)
            if len(observations) != phase:
                return info
            value = {name: getattr(info, name) for name in ("st_dev", "st_ino", "st_uid", "st_mode", "st_nlink")}
            attr = {"device": "st_dev", "inode": "st_ino", "owner": "st_uid", "mode": "st_mode", "links": "st_nlink"}[field]
            value[attr] = stat.S_IFREG | 0o600 if field == "mode" else 0 if field == "links" else value[attr] + 1
            return SimpleNamespace(**value)

        def open_lock(name, flags, mode=0o777, *, dir_fd=None):
            if name == ".publish.lock":
                attempts.append(dir_fd)
                raise FileNotFoundError(errno.ENOENT, "injected first lock failure", name)
            return original_open(name, flags, mode, dir_fd=dir_fd)

        monkeypatch.setattr(candidate.os, "fstat", observed_stat)
        monkeypatch.setattr(candidate.os, "open", open_lock)
        with pytest.raises(candidate.CandidateError) as error:
            with candidate._publication_lock(root_fd, candidate._Budget(None, None)):
                pytest.fail("invalid root acquired publication lock")
        assert error.value.code == code
        assert len(attempts) == phase - 1
        if code == "changed":
            assert "ENOENT attempt=1" in error.value.reason and "device,inode=" in error.value.reason
        after = original_stat(root_fd)
        assert (after.st_dev, after.st_ino, after.st_uid, after.st_mode, after.st_nlink) == (before.st_dev, before.st_ino, before.st_uid, before.st_mode, before.st_nlink)
        assert not (tmp_path / ".publish.lock").exists()


@pytest.mark.parametrize("failure,code", [(errno.ELOOP, "unsafe_path"), (errno.ENOTDIR, "unsafe_path"),
                                         (errno.EACCES, "io_error"), (errno.EBADF, "io_error")])
@pytest.mark.parametrize("attempt", [1, 2])
def test_non_enoent_lock_errors_never_receive_another_attempt(bundle_request, monkeypatch, failure, code, attempt):
    original_open, attempts = os.open, []

    def open_lock(name, flags, mode=0o777, *, dir_fd=None):
        if name == ".publish.lock":
            attempts.append(dir_fd)
            number = errno.ENOENT if len(attempts) < attempt else failure
            raise OSError(number, "injected lock error", name)
        return original_open(name, flags, mode, dir_fd=dir_fd)

    monkeypatch.setattr(candidate.os, "open", open_lock)
    assert_code(code, lambda: publish(bundle_request))
    assert len(attempts) == attempt
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))


@pytest.mark.parametrize("kind,code", [("fifo", "unsafe_path"), ("hardlink", "unsafe_path"), ("owner", "ownership")])
def test_returned_unsafe_lock_fd_is_closed_without_another_open(tmp_path, monkeypatch, kind, code):
    original_open, original_stat = os.open, os.fstat
    sentinel = tmp_path / "sentinel"
    sentinel.write_bytes(b"sentinel bytes remain")
    lock = tmp_path / ".publish.lock"
    if kind == "fifo":
        os.mkfifo(lock, 0o600)
    elif kind == "hardlink":
        os.link(sentinel, lock)
    else:
        lock.write_bytes(b"lock remains")
    opened = []
    with candidate._root(tmp_path) as (root_fd, _):
        def open_lock(name, flags, mode=0o777, *, dir_fd=None):
            fd = original_open(name, flags, mode, dir_fd=dir_fd)
            if name == ".publish.lock":
                opened.append(fd)
            return fd

        def owned_stat(fd):
            info = original_stat(fd)
            if kind == "owner" and fd in opened:
                return SimpleNamespace(st_uid=info.st_uid + 1, st_mode=info.st_mode, st_nlink=info.st_nlink)
            return info

        monkeypatch.setattr(candidate.os, "open", open_lock)
        monkeypatch.setattr(candidate.os, "fstat", owned_stat)
        with pytest.raises(candidate.CandidateError) as error:
            with candidate._publication_lock(root_fd, candidate._Budget(None, None)):
                pytest.fail("unsafe lock acquired")
        assert error.value.code == code and len(opened) == 1
        with pytest.raises(OSError) as closed:
            original_stat(opened[0])
        assert closed.value.errno == errno.EBADF
        assert original_stat(root_fd).st_ino == tmp_path.stat().st_ino
    assert sentinel.read_bytes() == b"sentinel bytes remain" and lock.exists()


@pytest.mark.parametrize("stop", ["cancelled", "deadline"])
def test_original_lock_budget_refuses_between_open_attempts(bundle_request, monkeypatch, stop):
    original_open, attempts = os.open, []
    clock, cancelled = [10.0], threading.Event()
    monkeypatch.setattr(candidate.time, "monotonic", lambda: clock[0])

    def open_lock(name, flags, mode=0o777, *, dir_fd=None):
        if name == ".publish.lock":
            attempts.append(dir_fd)
            clock[0] = 15.0
            cancelled.set()
            raise FileNotFoundError(errno.ENOENT, "injected first lock failure", name)
        return original_open(name, flags, mode, dir_fd=dir_fd)

    monkeypatch.setattr(candidate.os, "open", open_lock)
    options = {"deadline": 15.0} if stop == "deadline" else {"cancelled": cancelled.is_set}
    assert_code(stop, lambda: publish(bundle_request, **options))
    assert len(attempts) == 1
    assert visible(bundle_request["root"]) == []
    assert not list(bundle_request["root"].glob(".stage-*"))
