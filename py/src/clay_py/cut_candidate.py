"""Retain declared cut bytes without generating geometry or granting admission.

The producer supplies the final record, an explicit capture inventory, dependencies,
and hashed assets. A valid bundle says only that those declarations and bytes agree.
Capture completeness, coherent capture, freshness and mechanical admission have
separate authorities. This module does not infer any of them from file validity.
"""

from __future__ import annotations

from contextlib import contextmanager
import errno
import fcntl
import hashlib
import importlib.metadata
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import platform
import secrets
import shutil
import stat
import sys
import time

VERSION = 2
MANIFEST = "bundle.json"
CHUNK_BYTES = 1024 * 1024
MAX_METADATA_BYTES = 16 * 1024 * 1024
MAX_ASSET_BYTES = 1024 * 1024 * 1024
MAX_BUNDLE_BYTES = 4 * MAX_ASSET_BYTES
MAX_ASSETS = 4096
_SHA = re.compile(r"[0-9a-f]{64}\Z")
_KEY = re.compile(r"([0-9a-f]{64})\.([0-9a-f]{64})\Z")
_STAMP_FIELDS = ("device", "inode", "size", "mtime_ns", "ctime_ns", "owner", "mode", "links")
REQUIRED_CAPTURE = ("request", "canonical_scene", "instantiated_world", "parent_anchor_motion",
                    "participant_geometry", "contacts_relations_service", "source_bytes", "render_bytes",
                    "source_render_correspondence", "setup", "settings_generation", "request_generation",
                    "profile", "exterior_patches", "code_dependencies", "runtime_dependencies", "coherent_snapshot")
PYTHON_DEPENDENCIES = (
    "curve_split", "seams", "caps", "plug", "parts", "orient", "printability", "negative", "mesh_input",
    "upload_validation", "look", "fonts", "events", "__init__", "cut_candidate", "cut_connectors", "plugin_check",
    "mechanics", "mechanics_world", "mechanics_pool", "mechanics_common", "mechanics_states", "mechanics_catch",
    "mechanics_sequence", "mechanics_joints", "mechanics_flex", "mechanics_measure",
)


class CandidateError(ValueError):
    """A retained candidate is unavailable for the stated reason."""

    def __init__(self, code: str, reason: str):
        self.code = code
        self.reason = reason
        super().__init__(f"{code}: {reason}")


class _Budget:
    def __init__(self, deadline, cancelled):
        if deadline is not None and not _number(deadline):
            raise CandidateError("invalid_record", "deadline must be finite monotonic seconds")
        if cancelled is not None and not callable(cancelled):
            raise CandidateError("invalid_record", "cancelled must be a callable")
        self.deadline = deadline
        self.cancelled = cancelled
        self.check()

    def check(self):
        if self.cancelled is not None and self.cancelled():
            raise CandidateError("cancelled", "candidate operation was cancelled")
        if self.deadline is not None and time.monotonic() >= self.deadline:
            raise CandidateError("deadline", "candidate operation exhausted its request deadline")


def _number(value):
    return type(value) is int or (type(value) is float and math.isfinite(value))


def _need(condition, reason, code="invalid_record"):
    if not condition:
        raise CandidateError(code, reason)


def _text(value):
    return type(value) is str and bool(value) and len(value) <= 4096


def _sha(value):
    return type(value) is str and _SHA.fullmatch(value) is not None


def _key(value, *, stored=False):
    if not stored and _sha(value):
        raise CandidateError("unsupported_version", "version 1 candidate keys are unsupported")
    match = _KEY.fullmatch(value) if type(value) is str else None
    _need(match is not None, "candidate key must contain content and manifest-body SHA256 values",
          "mismatch" if stored else "unsafe_path")
    return match.groups()


def _json_bytes(value, budget):
    nodes = 0

    def visit(item, depth=0, location="$"):
        nonlocal nodes
        nodes += 1
        _need(nodes <= 200_000 and depth <= 64, "JSON exceeds structural bounds", "invalid_json")
        budget.check()
        kind = type(item)
        if kind is dict:
            for key, child in item.items():
                _need(type(key) is str, "JSON object keys must be strings", "invalid_json")
                visit(key, depth + 1)
                visit(child, depth + 1, location + "." + key)
        elif kind is list:
            for index, child in enumerate(item):
                visit(child, depth + 1, f"{location}[{index}]")
        elif kind is str:
            _need(len(item) <= MAX_METADATA_BYTES, "JSON string exceeds bounds", "invalid_json")
        elif kind is float:
            _need(math.isfinite(item), "JSON numbers must be finite", "invalid_json")
        elif kind is int:
            _need(item.bit_length() <= 4096, "JSON integer exceeds bounds", "invalid_json")
        else:
            _need(item is None or kind is bool, f"value at {location} is not a strict JSON type: {kind.__name__}", "invalid_json")

    visit(value)
    chunks, size = [], 0
    try:
        encoder = json.JSONEncoder(sort_keys=True, separators=(",", ":"), allow_nan=False)
        for chunk in encoder.iterencode(value):
            budget.check()
            encoded = chunk.encode("utf-8")
            size += len(encoded)
            _need(size <= MAX_METADATA_BYTES, "JSON exceeds byte bounds", "invalid_json")
            chunks.append(encoded)
    except (ValueError, UnicodeError) as exc:
        raise CandidateError("invalid_json", str(exc)) from exc
    return b"".join(chunks)


def _load_json(raw, budget):
    def pairs(rows):
        out = {}
        for key, value in rows:
            _need(key not in out, "duplicate JSON object key", "invalid_json")
            out[key] = value
        return out

    def constant(value):
        raise CandidateError("invalid_json", f"non-finite JSON constant {value}")

    try:
        value = json.loads(raw, object_pairs_hook=pairs, parse_constant=constant)
    except (ValueError, UnicodeError, RecursionError) as exc:
        if isinstance(exc, CandidateError):
            raise
        raise CandidateError("invalid_json", str(exc)) from exc
    _json_bytes(value, budget)
    return value


def _relative(value):
    _need(_text(value) and "\\" not in value and "\0" not in value,
          "asset file must be a relative POSIX path", "unsafe_path")
    path = PurePosixPath(value)
    _need(not path.is_absolute() and 0 < len(path.parts) <= 64 and str(path) == value and
          all(part not in (".", "..") for part in path.parts),
          f"unsafe asset path {value!r}", "unsafe_path")
    return path.parts


def _owned(info, what):
    _need(info.st_uid == os.geteuid(), f"{what} has a different owner", "ownership")


def _open_directory(parent, name):
    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        _owned(os.fstat(fd), "directory")
    except BaseException:
        os.close(fd)
        raise
    return fd


@contextmanager
def _root(root, create=False):
    path = _path(root)
    _need(path.is_absolute() and ".." not in path.parts,
          "owned root must be an absolute path without traversal", "unsafe_path")
    fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for name in path.parts[1:]:
            if create:
                try:
                    os.mkdir(name, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
            child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
        _owned(os.fstat(fd), "owned root")
        yield fd, path
    finally:
        os.close(fd)


def _path(value):
    _need(isinstance(value, (str, os.PathLike)), "owned path must be a filesystem path", "unsafe_path")
    try:
        raw = os.fspath(value)
    except TypeError as error:
        raise CandidateError("unsafe_path", "owned path must provide a text filesystem path") from error
    _need(type(raw) is str and "\0" not in raw, "owned path must be text without NUL bytes", "unsafe_path")
    return Path(raw)


@contextmanager
def _file(root_fd, filename, create=False, write=False):
    parts = _relative(filename)
    parent = os.dup(root_fd)
    fd = None
    try:
        for name in parts[:-1]:
            if create:
                try:
                    os.mkdir(name, 0o700, dir_fd=parent)
                except FileExistsError:
                    pass
            child = _open_directory(parent, name)
            os.close(parent)
            parent = child
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL if create else os.O_WRONLY if write else os.O_RDONLY
        fd = os.open(parts[-1], flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=parent)
        info = os.fstat(fd)
        _owned(info, filename)
        _need(stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
              f"{filename} must be an owned regular file without hard links", "unsafe_path")
        yield fd
    finally:
        if fd is not None:
            os.close(fd)
        os.close(parent)


def _stamp(fd):
    info = os.fstat(fd)
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns,
            info.st_uid, info.st_mode, info.st_nlink)


def _transfer_security(stamp, label):
    _need(stamp[5] == os.geteuid(), f"{label} has a different owner", "ownership")
    _need(stat.S_ISREG(stamp[6]) and stamp[7] == 1,
          f"{label} must be an owned regular file without hard links", "unsafe_path")


def _changed(before, after, label):
    fields = {name: (old, new) for name, old, new in zip(_STAMP_FIELDS, before, after) if old != new}
    detail = ", ".join(f"{name}={old}->{new}" for name, (old, new) in fields.items())
    return fields, f"{label} changed during transfer ({detail})"


def _write(fd, raw, budget):
    view = memoryview(raw)
    while view:
        budget.check()
        count = os.write(fd, view[:CHUNK_BYTES])
        _need(count > 0, "candidate write made no progress", "io_error")
        view = view[count:]
    budget.check()


def _read_transfer(fd, budget, target, limit):
    digest, size = hashlib.sha256(), 0
    while True:
        budget.check()
        raw = os.read(fd, CHUNK_BYTES)
        if not raw:
            break
        size += len(raw)
        _need(size <= limit, "asset exceeds byte bounds")
        digest.update(raw)
        if target is not None:
            _write(target, raw, budget)
    budget.check()
    return digest.hexdigest(), size


def _transfer(fd, budget, target=None, limit=None, label="asset"):
    limit = MAX_ASSET_BYTES if limit is None else limit
    before = _stamp(fd)
    _transfer_security(before, label)
    _need(before[2] <= limit, "asset exceeds byte bounds")
    result = _read_transfer(fd, budget, target, limit)
    after = _stamp(fd)
    fields, reason = _changed(before, after, label)
    if not fields:
        return result
    _need(set(fields) <= {"mtime_ns", "ctime_ns"}, reason, "changed")
    _transfer_security(after, label)
    budget.check()
    os.lseek(fd, 0, os.SEEK_SET)
    second_before = _stamp(fd)
    second_fields, second_reason = _changed(before, second_before, label)
    _need(set(second_fields) <= {"mtime_ns", "ctime_ns"}, second_reason, "changed")
    _transfer_security(second_before, label)
    verified = _read_transfer(fd, budget, None, limit)
    second_after = _stamp(fd)
    second_fields, second_reason = _changed(second_before, second_after, label)
    _need(not second_fields, second_reason, "changed")
    _transfer_security(second_after, label)
    _need(verified == result,
          f"{reason}; revalidation bytes differ: sha256,size={result!r}->{verified!r}", "changed")
    return result


def _capture(value):
    _need(type(value) is dict and set(value) == {"status", "required", "items", "reasons"},
          "capture needs explicit status, required names, items and reasons")
    required, items, reasons = value["required"], value["items"], value["reasons"]
    _need(type(required) is list and required and all(_text(name) for name in required) and
          len(required) == len(set(required)), "capture required names must be explicit and unique")
    _need(type(items) is dict and all(_text(name) for name in items), "capture items must be named")
    for name, item in items.items():
        _need(type(item) is dict and item.get("status") in ("captured", "unavailable"),
              f"capture item {name} needs an explicit status")
        if item["status"] == "captured":
            _need("identity" in item and item["identity"] is not None,
                  f"captured item {name} needs its declared identity")
    _need(type(reasons) is list and all(_text(reason) for reason in reasons),
          "capture reasons must be a list of text")
    _need(value["status"] in ("complete", "unavailable"), "unknown capture status")
    if value["status"] == "complete":
        _need(not reasons and all(name in items and items[name]["status"] == "captured" for name in required),
              "complete capture requires every declared required item")
    else:
        _need(bool(reasons), "unavailable capture needs an explicit reason")


def _dependencies(value):
    _need(type(value) is list and value and len(value) <= MAX_ASSETS,
          "dependencies must be an explicit finite inventory")
    names = set()
    for item in value:
        unavailable = type(item) is dict and item.get("status") == "unavailable"
        required = {"name", "group", "status", "reason"} if unavailable else {"name", "group", "sha256"}
        _need(type(item) is dict and required <= set(item) <= required | {"identity"}, "invalid dependency record")
        _need(_text(item["name"]) and _text(item["group"]) and
              (_text(item["reason"]) if unavailable else _sha(item["sha256"])),
              "dependency needs a name, governing group and SHA256")
        _need(item["name"] not in names, "duplicate dependency name")
        names.add(item["name"])


def _assets(value, sources=False):
    _need(type(value) is list and 0 < len(value) <= MAX_ASSETS, "assets must be an explicit finite inventory")
    files, refs, total = set(), set(), 0
    for item in value:
        required = {"file", "role", "sha256", "source"} if sources else {"file", "role", "sha256", "size"}
        _need(type(item) is dict and required <= set(item) <= required | {"ref"}, "invalid asset record")
        parts = _relative(item["file"])
        _need(parts[0] != MANIFEST and item["file"] not in files, "duplicate or reserved asset file")
        _need(_text(item["role"]) and _sha(item["sha256"]), "asset needs a role and SHA256")
        if "ref" in item:
            _need(_text(item["ref"]) and item["ref"] not in refs, "asset result refs must be unique text")
            refs.add(item["ref"])
        if sources:
            _need(type(item["source"]) is str and "\0" not in item["source"] and Path(item["source"]).is_absolute(),
                  "asset source must be an absolute path", "unsafe_path")
        else:
            _need(type(item["size"]) is int and 0 <= item["size"] <= MAX_ASSET_BYTES, "invalid asset size")
            total += item["size"]
        files.add(item["file"])
    _need(total <= MAX_BUNDLE_BYTES, "bundle exceeds byte bounds")
    for filename in files:
        _need(not any(str(parent) in files for parent in PurePosixPath(filename).parents),
              "asset files conflict with asset directories")


def _identity(manifest, budget):
    body = {name: manifest[name] for name in ("version", "record", "capture", "dependencies", "assets")}
    return hashlib.sha256(_json_bytes(body, budget)).hexdigest()


def _candidate_key(manifest, budget):
    body = {name: value for name, value in manifest.items() if name != "id"}
    return _identity(manifest, budget) + "." + hashlib.sha256(_json_bytes(body, budget)).hexdigest()


def _manifest(value, candidate_id, budget):
    _need(type(value) is dict and set(value) == {"version", "id", "created_at", "expires_at", "record", "capture", "dependencies", "assets"},
          "invalid bundle manifest")
    _need(type(value["version"]) is int, "bundle version must be an integer")
    _need(value["version"] == VERSION, "unsupported bundle version", "unsupported_version")
    _key(value["id"], stored=True)
    _need(candidate_id is None or value["id"] == candidate_id, "candidate identity differs", "mismatch")
    _need(type(value["record"]) is dict and value["record"], "final producer record must be explicit")
    _capture(value["capture"])
    _dependencies(value["dependencies"])
    _assets(value["assets"])
    created, expires = value["created_at"], value["expires_at"]
    _need(_number(created) and _number(expires) and 0 <= created < expires, "invalid candidate lifetime")
    _need(_candidate_key(value, budget) == value["id"], "candidate content or lifetime identity differs", "mismatch")
    _need(time.time() < expires, "retained candidate has expired", "expired")


def _read_manifest(fd, budget):
    with _file(fd, MANIFEST) as source:
        before = _stamp(source)
        _need(os.fstat(source).st_size <= MAX_METADATA_BYTES, "manifest exceeds byte bounds", "invalid_json")
        chunks, size = [], 0
        while True:
            budget.check()
            raw = os.read(source, CHUNK_BYTES)
            if not raw:
                break
            size += len(raw)
            _need(size <= MAX_METADATA_BYTES, "manifest exceeds byte bounds", "invalid_json")
            chunks.append(raw)
        _need(before == _stamp(source), "manifest changed during validation", "changed")
    raw = b"".join(chunks)
    return _load_json(raw, budget), raw


def _inventory(fd, budget, directories, prefix=""):
    out = set()
    with os.scandir(fd) as entries:
        for entry in entries:
            budget.check()
            name = prefix + entry.name
            info = entry.stat(follow_symlinks=False)
            _owned(info, name)
            if stat.S_ISDIR(info.st_mode):
                _need(name in directories, f"undeclared bundle directory {name}", "mismatch")
                child = _open_directory(fd, entry.name)
                try:
                    out |= _inventory(child, budget, directories, name + "/")
                finally:
                    os.close(child)
            else:
                _need(stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
                      f"{name} is not an owned regular file", "unsafe_path")
                out.add(name)
            _need(len(out) <= MAX_ASSETS + 1, "bundle inventory exceeds bounds")
    return out


def _validate(fd, candidate_id, budget, expected=None, manifest_sha256=None):
    manifest, raw = _read_manifest(fd, budget)
    _manifest(manifest, candidate_id, budget)
    _need(raw == _json_bytes(manifest, budget), "manifest bytes are not canonical", "mismatch")
    if manifest_sha256 is not None:
        _need(_sha(manifest_sha256), "expected manifest SHA256 must be a SHA256")
        _need(hashlib.sha256(raw).hexdigest() == manifest_sha256,
              "manifest differs from the original descriptor SHA256", "mismatch")
    directories = {str(parent) for item in manifest["assets"] for parent in PurePosixPath(item["file"]).parents
                   if str(parent) != "."}
    _need(_inventory(fd, budget, directories) == {MANIFEST, *(item["file"] for item in manifest["assets"])},
          "bundle files differ from the declared inventory", "mismatch")
    if expected is not None:
        _need(type(expected) is dict and set(expected) <= {"record", "capture", "dependencies"},
              "expected identities must name record, capture or dependencies")
        for name, value in expected.items():
            _need(_json_bytes(manifest[name], budget) == _json_bytes(value, budget),
                  f"candidate {name} differs from the expected identity", "mismatch")
    for item in manifest["assets"]:
        with _file(fd, item["file"]) as source:
            sha, size = _transfer(source, budget, label=item["file"])
        _need(sha == item["sha256"] and size == item["size"],
              f"retained bytes differ for {item['file']}", "hash_mismatch")
    _need(time.time() < manifest["expires_at"], "retained candidate has expired", "expired")
    budget.check()
    return manifest, raw


def _descriptor(root, manifest, raw, reused):
    content, _ = _key(manifest["id"], stored=True)
    return {"id": manifest["id"], "dir": str(root / content), "bundle_valid": True,
            "manifest_sha256": hashlib.sha256(raw).hexdigest(), "expires_at": manifest["expires_at"],
            "capture_status": manifest["capture"]["status"], "reused": reused,
            "assets": manifest["assets"]}


@contextmanager
def _stage(fd):
    name = ".stage-" + secrets.token_hex(16)
    stage, identity, created = None, None, False
    try:
        os.mkdir(name, 0o700, dir_fd=fd)
        created = True
        identity = os.stat(name, dir_fd=fd, follow_symlinks=False)
        stage = _open_directory(fd, name)
        yield name, stage
    finally:
        if stage is not None:
            os.close(stage)
        try:
            current = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            current = None
        if created and current is not None and (identity is None or
                (current.st_dev, current.st_ino) == (identity.st_dev, identity.st_ino)):
            shutil.rmtree(name, dir_fd=fd)


@contextmanager
def _publication_lock(fd, budget):
    identity = _publication_root(fd)
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    budget.check()
    try:
        lock = os.open(".publish.lock", flags, 0o600, dir_fd=fd)
    except OSError as error:
        if error.errno != errno.ENOENT:
            raise
        current = _publication_root(fd)
        _need(current == identity,
              f"publication root changed after lock-open ENOENT attempt=1 fd={fd}: device,inode={identity}->{current}",
              "changed")
        budget.check()
        try:
            lock = os.open(".publish.lock", flags, 0o600, dir_fd=fd)
        except OSError as retry_error:
            if retry_error.errno == errno.ENOENT:
                raise CandidateError("missing", f".publish.lock open failed with ENOENT after 2 attempts on root fd={fd} device,inode={identity}") from retry_error
            raise
    try:
        info = os.fstat(lock)
        _owned(info, "publication lock")
        _need(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "invalid publication lock", "unsafe_path")
        while True:
            budget.check()
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(0.01)
        yield
    finally:
        os.close(lock)


def _publication_root(fd):
    info = os.fstat(fd)
    _owned(info, f"publication root fd={fd}")
    _need(stat.S_ISDIR(info.st_mode) and info.st_nlink > 0,
          f"publication root fd={fd} must be a live directory", "unsafe_path")
    return info.st_dev, info.st_ino


def _finish(root_fd, stage_name, stage_fd, candidate_id, budget, exact_manifest=None):
    manifest, raw = _validate(stage_fd, candidate_id, budget)
    content, _ = _key(candidate_id)
    with _publication_lock(root_fd, budget):
        try:
            existing = _open_directory(root_fd, content)
        except FileNotFoundError:
            budget.check()
            _need(time.time() < manifest["expires_at"], "retained candidate has expired", "expired")
            os.rename(stage_name, content, src_dir_fd=root_fd, dst_dir_fd=root_fd)
            return manifest, raw, False
        try:
            manifest, raw = _validate(existing, None, budget)
            _need(_key(manifest["id"], stored=True)[0] == content,
                  "stored candidate differs from the content directory", "mismatch")
            _need(exact_manifest is None or raw == exact_manifest,
                  "destination manifest differs from the exact retained bundle", "mismatch")
        finally:
            os.close(existing)
        return manifest, raw, True


@contextmanager
def _errors():
    try:
        yield
    except OSError as exc:
        code = "missing" if exc.errno == errno.ENOENT else "unsafe_path" if exc.errno in (errno.ELOOP, errno.ENOTDIR) else "io_error"
        raise CandidateError(code, str(exc)) from exc


def publish(root, *, record, capture, assets, dependencies, source_roots, expires_at,
            deadline=None, cancelled=None):
    """Atomically retain final, explicitly hashed files from the supplied owned roots.

    Asset rows contain source (absolute), file (relative), role and sha256, plus an
    optional reserved result ref. Capture contains status, required names, items and
    reasons. The caller owns the governing inventory and coherent capture proof.
    Expiry is an absolute Unix time; deadline uses the caller's monotonic clock.
    """
    budget = _Budget(deadline, cancelled)
    data = _load_json(_json_bytes({"record": record, "capture": capture, "assets": assets, "dependencies": dependencies}, budget), budget)
    record, capture, assets, dependencies = (data[name] for name in ("record", "capture", "assets", "dependencies"))
    _need(type(record) is dict and record, "final producer record must be explicit")
    _capture(capture)
    _dependencies(dependencies)
    _assets(assets, sources=True)
    created = time.time()
    _need(_number(expires_at) and created < expires_at, "candidate expiry must be in the future", "expired")
    _need(type(source_roots) in (list, tuple) and source_roots, "owned source roots must be explicit")
    _need(all(isinstance(owned, (str, os.PathLike)) for owned in source_roots), "source roots must be filesystem paths", "unsafe_path")
    source_roots = [_path(owned) for owned in source_roots]
    _need(all(owned.is_absolute() and ".." not in owned.parts for owned in source_roots),
          "source roots must be absolute paths without traversal", "unsafe_path")
    with _errors(), _root(root, create=True) as (root_fd, root_path), _stage(root_fd) as (stage_name, stage_fd):
        retained, total = [], 0
        for item in assets:
            budget.check()
            source = Path(item["source"])
            matches = [Path(owned) for owned in source_roots if source.is_relative_to(Path(owned))]
            _need(matches and ".." not in source.parts, "asset source is outside owned roots", "unsafe_path")
            owned = max(matches, key=lambda path: len(path.parts))
            with _root(owned) as (source_fd, _), _file(source_fd, source.relative_to(owned).as_posix()) as input_fd:
                with _file(stage_fd, item["file"], create=True) as target:
                    sha, size = _transfer(input_fd, budget, target, label=item["file"])
            _need(sha == item["sha256"], f"source hash differs for {item['file']}", "hash_mismatch")
            total += size
            _need(total <= MAX_BUNDLE_BYTES, "bundle exceeds byte bounds")
            retained.append({**{key: value for key, value in item.items() if key != "source"}, "size": size})
        manifest = {"version": VERSION, "record": record, "capture": capture,
                    "dependencies": dependencies, "assets": retained, "created_at": created, "expires_at": expires_at}
        manifest["id"] = _candidate_key(manifest, budget)
        raw = _json_bytes(manifest, budget)
        with _file(stage_fd, MANIFEST, create=True) as target:
            _write(target, raw, budget)
        manifest, raw, reused = _finish(root_fd, stage_name, stage_fd, manifest["id"], budget)
        return _descriptor(root_path, manifest, raw, reused)


def _export_identity(destination, expected):
    if expected is not None:
        _need(destination is not None and type(expected) is dict and
              set(expected) == {"device", "inode", "owner"} and
              all(type(value) is int and value >= 0 for value in expected.values()) and expected["inode"] > 0,
              "allocated manifest needs a complete device/inode/owner identity")
    return expected


def _export_manifest(destination, raw, budget, roots, expires_at, expected):
    if destination is None:
        return
    destination = _path(destination)
    _need(not any(destination.is_relative_to(_path(root)) for root in roots),
          "manifest export must stay outside bundle stores", "unsafe_path")
    _need(len(raw) <= MAX_METADATA_BYTES, "manifest exceeds byte bounds", "invalid_json")
    with _root(destination.parent) as (parent, _):
        identity = None
        try:
            with _file(parent, destination.name, create=expected is None, write=expected is not None) as target:
                info = os.fstat(target)
                identity = (info.st_dev, info.st_ino)
                if expected is not None:
                    _need((info.st_dev, info.st_ino, info.st_uid) ==
                          (expected["device"], expected["inode"], expected["owner"]) and info.st_size == 0,
                          "allocated manifest identity or empty size differs", "mismatch")
                    os.fchmod(target, 0o600)
                _write(target, raw, budget)
                after = os.fstat(target)
                _owned(after, "exported manifest")
                _need(stat.S_ISREG(after.st_mode) and after.st_nlink == 1 and
                      (after.st_dev, after.st_ino, after.st_uid) == (info.st_dev, info.st_ino, info.st_uid) and
                      after.st_size == len(raw), "manifest changed during export", "changed")
                _need(time.time() < expires_at, "retained candidate expired during manifest export", "expired")
        except BaseException:
            if identity is not None and expected is None:
                try:
                    current = os.stat(destination.name, dir_fd=parent, follow_symlinks=False)
                    if (current.st_dev, current.st_ino) == identity:
                        os.unlink(destination.name, dir_fd=parent)
                except FileNotFoundError:
                    pass
            raise


def lookup(root, candidate_id, *, expected=None, manifest_sha256=None, deadline=None, cancelled=None,
           manifest_export=None, manifest_export_identity=None):
    """Validate the complete retained inventory. Never regenerate or infer freshness."""
    budget = _Budget(deadline, cancelled)
    export_identity = _export_identity(manifest_export, manifest_export_identity)
    content, _ = _key(candidate_id)
    with _errors(), _root(root) as (root_fd, root_path):
        fd = _open_directory(root_fd, content)
        try:
            manifest, raw = _validate(fd, candidate_id, budget, expected, manifest_sha256)
        finally:
            os.close(fd)
        _export_manifest(manifest_export, raw, budget, [root], manifest["expires_at"], export_identity)
        return _descriptor(root_path, manifest, raw, True)


def copy(root, candidate_id, destination_root, *, expected=None, manifest_sha256=None, deadline=None, cancelled=None,
         manifest_export=None, manifest_export_identity=None):
    """Atomically copy the validated bundle, including its exact manifest bytes."""
    budget = _Budget(deadline, cancelled)
    export_identity = _export_identity(manifest_export, manifest_export_identity)
    content, _ = _key(candidate_id)
    with _errors(), _root(root) as (root_fd, _):
        source_fd = _open_directory(root_fd, content)
        try:
            manifest, raw = _validate(source_fd, candidate_id, budget, expected, manifest_sha256)
            with _root(destination_root, create=True) as (target_fd, target_path), _stage(target_fd) as (stage_name, stage_fd):
                for item in manifest["assets"]:
                    with _file(source_fd, item["file"]) as source, _file(stage_fd, item["file"], create=True) as target:
                        sha, size = _transfer(source, budget, target, label=item["file"])
                    _need((sha, size) == (item["sha256"], item["size"]),
                          f"retained bytes differ for {item['file']}", "hash_mismatch")
                with _file(stage_fd, MANIFEST, create=True) as target:
                    _write(target, raw, budget)
                manifest, raw, reused = _finish(target_fd, stage_name, stage_fd, candidate_id, budget, exact_manifest=raw)
                _export_manifest(manifest_export, raw, budget, [root, destination_root], manifest["expires_at"], export_identity)
                return _descriptor(target_path, manifest, raw, reused)
        finally:
            os.close(source_fd)


def run_cli(args):
    """Compact Local transport. The semantic bytes leave through an owned file."""
    try:
        _need(os.environ.get("CLAY_HOSTED") != "true", "not available in hosted Clay", "hosted")
        _need(_sha(args.manifest_sha256), "original manifest SHA256 is required")
        _need(_number(args.remaining_ms) and args.remaining_ms >= 0,
              "remaining duration must be finite nonnegative milliseconds")
        deadline = time.monotonic() + args.remaining_ms / 1000
        fields = {name: getattr(args, "manifest_" + name, None) for name in ("device", "inode", "owner")}
        export_identity = _export_identity(args.manifest_out, fields if any(value is not None for value in fields.values()) else None)
        options = {"manifest_sha256": args.manifest_sha256, "deadline": deadline,
                   "manifest_export": args.manifest_out, "manifest_export_identity": export_identity}
        if args.operation == "copy":
            _need(args.destination_root is not None, "copy destination root is required", "unsafe_path")
            result = copy(args.root, args.id, args.destination_root, **options)
        else:
            _need(args.operation == "lookup" and args.destination_root is None,
                  "lookup does not accept a copy destination", "invalid_record")
            result = lookup(args.root, args.id, **options)
        return {"ok": True, **{name: result[name] for name in
                ("id", "dir", "bundle_valid", "manifest_sha256", "expires_at", "capture_status", "reused")},
                "manifest_bytes": os.stat(args.manifest_out, follow_symlinks=False).st_size}
    except CandidateError as error:
        return {"ok": False, "code": error.code, "reason": error.reason}


def asset(path, filename, role, *, sha256=None, ref=None, deadline=None):
    """Describe actual owned bytes, keeping any already-declared hash authoritative."""
    path = _path(path).absolute()
    budget = _Budget(deadline, None)
    with _errors(), _root(path.parent) as (fd, _), _file(fd, path.name) as source:
        actual, _ = _transfer(source, budget, label=filename)
    _need(sha256 is None or sha256 == actual, f"declared asset hash differs for {filename}", "hash_mismatch")
    return {"source": str(path), "file": filename, "role": role, "sha256": actual,
            **({"ref": ref} if ref is not None else {})}


def producer_dependencies(producer_file, profile_file, *, plugin_id, deadline=None):
    """Finite actual cut dependency inventory. Missing authorities stay named."""
    budget = _Budget(deadline, None)
    repo = Path(__file__).absolute().parents[3]
    plugin = Path(producer_file).resolve().parent
    rows = []

    def file(path, name, group):
        try:
            record = asset(path, name, "dependency", deadline=deadline)
            rows.append({"name": name, "group": group, "sha256": record["sha256"]})
        except CandidateError as error:
            if error.code in ("deadline", "cancelled"):
                raise
            rows.append({"name": name, "group": group, "status": "unavailable", "reason": str(error)})

    for name in PYTHON_DEPENDENCIES:
        file(repo / f"py/src/clay_py/{name}.py", f"python/{name}.py", "python-code")
    for name in ("main.py", "picture.py", "manifest.json") + (("splitter.py", "connectors.py") if plugin_id == "split" else ()):
        file(plugin / name, f"plugin/{plugin_id}/{name}", "plugin")
    for name, group in (("plugins/sdk/clay_plugin.py", "sdk"), ("py/pyproject.toml", "runtime-lock"),
                        ("py/uv.lock", "runtime-lock"), ("priv/hardware/index.json", "catalog"),
                        ("plugins/compliant/lib/compliant/cut_key.scad", "parity"),
                        ("plugins/compliant/lib/compliant/compliant.scad", "parity"),
                        ("plugins/compliant/manifest.json", "parity"),
                        ("test/fixtures/cut_connectors/manifest.json", "parity"),
                        ("py/tests/test_cut_connectors.py", "parity")):
        file(repo / name, name, group)
    for name in ("key.stl", "key-compressed.stl", "cavity.stl"):
        file(repo / "test/fixtures/cut_connectors/canonical" / name, "canonical/" + name, "parity")
    file(profile_file, "selected-profile", "profile")
    runtime = {"executable": sys.executable, "version": sys.version, "platform": platform.platform(),
               "implementation": platform.python_implementation(), "machine": platform.machine(), "cpu_count": os.cpu_count(),
               "environment": {name: os.environ.get(name) for name in ("OPENSCADPATH", "CLAY_FONT", "CLAY_MECHANICS_WORKERS", "CLAY_HOSTED", "CLAY_ROLE")}}
    rows.append({"name": "python-runtime", "group": "runtime", "sha256": hashlib.sha256(_json_bytes(runtime, budget)).hexdigest(),
                 "identity": runtime})
    for name in ("numpy", "scipy", "shapely", "trimesh", "manifold3d", "networkx", "fast-simplification",
                 "pillow", "matplotlib", "rtree"):
        try:
            version = importlib.metadata.version(name)
            rows.append({"name": "package/" + name, "group": "runtime", "sha256": hashlib.sha256(version.encode()).hexdigest(),
                         "identity": {"version": version, "basis": "observed version metadata, not a content receipt"}})
        except importlib.metadata.PackageNotFoundError:
            rows.append({"name": "package/" + name, "group": "runtime", "status": "unavailable", "reason": "package metadata unavailable"})
    file(Path(sys.executable).resolve(), "python-executable", "runtime")
    matplotlib = sys.modules.get("matplotlib")
    if os.environ.get("CLAY_FONT"):
        file(Path(os.environ["CLAY_FONT"]), "selected-font", "font")
    elif matplotlib is not None:
        file(Path(matplotlib.get_data_path()) / "fonts/ttf/DejaVuSans.ttf", "selected-font", "font")
    else:
        rows.append({"name": "selected-font", "group": "font", "status": "unavailable", "reason": "effective font bytes not captured"})
    rows.append({"name": "openscad-runtime", "group": "runtime", "status": "unavailable",
                 "reason": "producer has no content-bound executable/backend/version receipt"})
    rows.append({"name": "installed-package-content", "group": "runtime", "status": "unavailable",
                 "reason": "observed installed package versions are not a content receipt or complete runtime closure"})
    return rows


def request_deadline(req):
    envelope = req.get("context", {}).get("cut_candidate", {})
    if "deadline" not in envelope and "remaining_ms" in envelope:
        envelope["deadline"] = time.monotonic() + max(0, envelope["remaining_ms"] / 1000)
    _Budget(envelope.get("deadline"), None)
    return envelope.get("deadline")


_RELATION_PURPOSE = {"snap": "Development Snap H-key: its cantilever latches into this host. Not physically qualified."}
_HOST = re.compile(r"host_([1-9][0-9]*)\Z")


def _relation(relation, cap, connector, model_refs):
    """A development relation in the record's reference form, checked against its cap."""
    key = relation["a"]
    host = _HOST.match(relation.get("b", "")) if type(relation.get("b")) is str else None
    flex = relation.get("flex")
    _need(connector is not None and relation.get("type") in _RELATION_PURPOSE and host is not None and
          type(flex) is dict and flex.get("body") == key and int(host[1]) - 1 in cap["hosts"] and
          int(host[1]) <= len(model_refs),
          "development relation names an unknown key or host")
    return {"type": relation["type"], "a": connector, "b": model_refs[int(host[1]) - 1], "axis": relation["axis"],
            "flex": {**flex, "body": connector}, "purpose": _RELATION_PURPOSE[relation["type"]]}


def publish_plan(req, result, *, producer_file, profile_file, geometry, effective, overlays=None, deadline=None):
    """The two actual producers call this once, after final outputs and pictures."""
    out = Path(req["out_dir"]).absolute()
    envelope = req.get("context", {}).get("cut_candidate")
    envelope = envelope if type(envelope) is dict else {}
    deadline = envelope.get("deadline", deadline)
    budget = _Budget(deadline, None)
    dependencies = producer_dependencies(producer_file, profile_file, plugin_id=req["plugin"]["id"], deadline=deadline)
    dependencies += envelope.get("dependencies", [])
    capture = _load_json(_json_bytes(envelope.get("capture", {"status": "unavailable", "required": list(REQUIRED_CAPTURE),
                         "items": {}, "reasons": ["standalone producer has no trusted host capture"]}), budget), budget)
    _need(set(REQUIRED_CAPTURE) <= set(capture["required"]), "host capture omits prescribed governing groups")
    _need(type(capture["items"]) is dict, "capture items must be explicitly named")
    for name in REQUIRED_CAPTURE:
        if name not in capture["items"]:
            _need(capture["status"] == "unavailable", f"complete capture omits {name}")
            capture["items"][name] = {"status": "unavailable", "reason": f"producer has no host capture for {name}"}
    assets = list(envelope.get("assets", []))
    source = Path(req["inputs"]["object"]["stl"]).absolute()
    assets.append(asset(source, "inputs/source.stl", "rendered-source", sha256=req["inputs"]["object"].get("sha256"), deadline=deadline))
    records, model_refs, connector_refs = [], [], []
    for i, output in enumerate(result["outputs"]):
        role = "model-piece" if output["name"] == "piece" else "connector" if output["name"] == "connector" else output["name"]
        ref = None
        if role == "model-piece":
            ref = f"@cut/0/model-piece/{len(model_refs)}"
            model_refs.append(ref)
        elif role == "connector":
            ref = f"@cut/{len(connector_refs)}/connector/0"
            connector_refs.append(ref)
        assets.append(asset(out / output["file"], "outputs/" + output["file"], role, ref=ref, deadline=deadline))
        records.append({"index": i, "role": role, "ref": ref, "output": output})
    for item in geometry["files"]:
        assets.append(asset(out / item["file"], "geometry/" + item["file"], item["role"], deadline=deadline))
    development = result.get("data", {}).get("connector_development", {})
    for i, connection in enumerate(development.get("connections", [])):
        for name, item in connection.get("artifacts", {}).items():
            assets.append(asset(out / item["file"], "evidence/" + item["file"], name,
                                sha256=item["sha256"], deadline=deadline))
    assets.append(asset(profile_file, "profile/selected.json", "profile", deadline=deadline))
    evidence = {}

    def profile_evidence(value):
        if type(value) is dict:
            if {"file", "sha256"} <= value.keys():
                _relative(value["file"])
                evidence[value["file"]] = value["sha256"]
            for child in value.values():
                profile_evidence(child)
        elif type(value) is list:
            for child in value:
                profile_evidence(child)

    profile_evidence(geometry["record"].get("profile_row"))
    for filename, sha in evidence.items():
        item = asset(Path(profile_file).parent / filename, "profile/evidence/" + filename,
                     "selected-profile-evidence", sha256=sha, deadline=deadline)
        assets.append(item)
        dependencies.append({"name": "profile-evidence/" + filename, "group": "profile-evidence", "sha256": sha})
    if overlays is not None:
        for name in ("piece.bin", "caps.bin", "field.bin"):
            assets.append(asset(out / name, "preview/" + name, "preview", deadline=deadline))
    capture["items"]["request"] = {"status": "captured", "identity": effective}
    render = capture["items"].setdefault("render_bytes", {"status": "unavailable", "reason": "only the producer source render is known"})
    render["producer_source_sha256"] = next(item["sha256"] for item in assets if item["file"] == "inputs/source.stl")
    capture["items"]["profile"] = {"status": "captured", "identity": {"sha256": next(item["sha256"] for item in assets if item["file"] == "profile/selected.json")}}
    capture["items"]["exterior_patches"] = {"status": "captured", "identity": geometry["record"]["exterior_patches"]} if (
        geometry["record"]["exterior_patches"]["status"] == "captured") else {"status": "unavailable", "reason": "actual exterior patches unavailable"}
    for name, runtime in (("code_dependencies", False), ("runtime_dependencies", True)):
        rows = [item for item in dependencies if (item["group"] in ("runtime", "font")) == runtime]
        missing = [item["name"] for item in rows if item.get("status") == "unavailable"]
        capture["items"][name] = ({"status": "unavailable", "reason": ", ".join(missing), "observed": rows}
                                  if missing else {"status": "captured", "identity": rows})
    unavailable = [item["name"] for item in dependencies if item.get("status") == "unavailable"]
    if unavailable:
        capture["status"] = "unavailable"
        capture["reasons"] = list(dict.fromkeys(capture["reasons"] + ["governing dependencies unavailable: " + ", ".join(unavailable)]))
    relations = development.get("relations", [])
    connections = []
    for i, cap in enumerate(geometry["record"]["caps"]):
        connector = connector_refs[i] if i < len(connector_refs) else None
        rows = [_relation(relation, cap, connector, model_refs) for relation in relations
                if relation.get("a") == f"key_{i + 1}"]
        connections.append({"index": i, "hosts": [model_refs[host] for host in cap["hosts"]],
                            "connector": connector, "cap": cap["index"], "relations": rows})
    _need(sum(len(row["relations"]) for row in connections) == len(relations),
          "development relations name a connector outside the caps")
    record = {"producer": req.get("plugin"), "submitted": envelope.get("submitted", {"params": req["params"], "mode": req.get("mode")}),
              "effective": effective, "inputs": req["inputs"], "setup": {key: value for key, value in req["context"].items()
                                                                         if key != "cut_candidate"},
              "outputs": records, "connections": connections, "result": result, "geometry": geometry["record"], "overlays": overlays,
              "selected_half": {"status": "captured", "ref": model_refs[1]} if req["plugin"]["id"] == "curve_split" else
                               {"status": "not_applicable", "reason": "plane planning does not select one half"},
              "counts": {"installed": {"status": "unavailable", "reason": "installed scene references are not resolved by bundle publication"},
                         "print": {"status": "unavailable", "reason": "no retained print/spare transaction exists yet"}}}
    roots = [*envelope.get("source_roots", []), str(out), str(source.parent), str(Path(profile_file).absolute().parent)]
    descriptor = publish(envelope.get("store_root", out.parent / "cut_candidates"), record=record, capture=capture,
                         assets=assets, dependencies=dependencies, source_roots=roots,
                         expires_at=envelope.get("expires_at", time.time() + 24 * 3600), deadline=deadline)
    return descriptor
