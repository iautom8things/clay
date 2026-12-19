"""Remove development artifacts and share identical, immutable runtime files."""

import hashlib
import os
import shutil
import stat
from pathlib import Path


def prepare(root):
    for directory in sorted(root.rglob("include")):
        if (
            directory.is_dir()
            and not directory.is_symlink()
            and ".venv" in directory.parts
        ):
            shutil.rmtree(directory)
    for path in root.rglob("*.a"):
        if not path.is_symlink() and ".venv" in path.parts:
            path.unlink()

    files = {}
    saved = 0
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or not info.st_size:
            continue
        with path.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").digest()
        key = (info.st_size, info.st_mode, info.st_uid, info.st_gid, digest)
        previous = files.get(key)
        if previous is None:
            files[key] = path
        elif not path.samefile(previous):
            path.unlink()
            os.link(previous, path)
            saved += info.st_size
    return saved


if __name__ == "__main__":
    print(f"Runtime duplicate bytes removed: {prepare(Path('/opt/clay'))}")
