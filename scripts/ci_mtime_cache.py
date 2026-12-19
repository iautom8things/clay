#!/usr/bin/env python3
"""Save and restore file mtimes keyed by SHA-256 for incremental CI Mix builds.

GitHub Actions `actions/checkout` stamps every checked-out file with `now()`,
which forces `mix compile` to recompile all modules even when `_build/test` was
restored from cache. This script records `{rel_path: [sha256, mtime_ns]}` right
after a successful compile, and after a cache restore resets `mtime` ONLY for
files whose current SHA-256 matches the cached digest. Modified or new files
keep their checkout timestamp so Mix recompiles them and their dependents.
"""

from __future__ import annotations

import hashlib
import json
import os
import sys
from pathlib import Path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def iter_files(roots: list[str]) -> list[Path]:
    files: list[Path] = []
    for raw in roots:
        p = Path(raw)
        if not p.exists():
            continue
        if p.is_file():
            files.append(p)
        elif p.is_dir():
            for root, dirs, names in os.walk(p):
                dirs[:] = sorted(d for d in dirs if not d.startswith("."))
                for name in sorted(names):
                    if name.startswith("."):
                        continue
                    candidate = Path(root) / name
                    if candidate.is_file() and not candidate.is_symlink():
                        files.append(candidate)
    return files


def cmd_save(manifest_path: Path, roots: list[str]) -> int:
    entries: dict[str, list[object]] = {}
    for p in iter_files(roots):
        st = p.stat()
        entries[p.as_posix()] = [sha256_file(p), st.st_mtime_ns]

    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = manifest_path.with_suffix(manifest_path.suffix + ".tmp")
    tmp.write_text(json.dumps(entries, sort_keys=True), encoding="utf-8")
    tmp.replace(manifest_path)
    print(f"ci_mtime_cache: saved {len(entries)} entries to {manifest_path}")
    return 0


def cmd_restore(manifest_path: Path) -> int:
    if not manifest_path.is_file():
        print(f"ci_mtime_cache: no manifest at {manifest_path}, skipping restore")
        return 0
    try:
        entries = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"ci_mtime_cache: unreadable manifest ({exc}), skipping restore")
        return 0

    restored = 0
    changed = 0
    for rel, pair in entries.items():
        if not isinstance(pair, list) or len(pair) != 2:
            continue
        digest, mtime_ns = pair
        p = Path(rel)
        if not p.is_file() or p.is_symlink():
            continue
        if sha256_file(p) == digest:
            os.utime(p, ns=(int(mtime_ns), int(mtime_ns)))
            restored += 1
        else:
            changed += 1

    print(
        f"ci_mtime_cache: restored mtime on {restored} unchanged files "
        f"({changed} modified files kept fresh)"
    )
    return 0


def main(argv: list[str]) -> int:
    if len(argv) < 3 or argv[1] not in ("save", "restore"):
        print("usage: ci_mtime_cache.py save <manifest> <paths...> | restore <manifest>", file=sys.stderr)
        return 2
    manifest = Path(argv[2])
    if argv[1] == "save":
        return cmd_save(manifest, argv[3:])
    return cmd_restore(manifest)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
