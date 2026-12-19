"""Bounded, deterministic checkpoints. Only regular files and directories survive."""
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path, PurePosixPath

# Rebuildable caches, and Codex's scratch under CODEX_HOME: a killed Codex
# leaves helper links in tmp/arg0, .tmp holds its plugin cache, and
# shell_snapshots dumps the exported environment, session capability included.
EXCLUDES = (".clay/frames", ".clay/codex/tmp",
            ".clay/codex/.tmp", ".clay/codex/shell_snapshots")
# A plugin run's outputs stay, since the scene points at them; its exported
# input and its scratch are read only while it runs.
RUNS = ".clay/plugins/runs/"
RUN_SCRATCH = ("in", "work")
# Of the render outputs only the view set travels, for control's mirror of the
# project: the manifest, the card, and the meshes the manifest names, but not
# the <id>.stl.<n>.tmp.stl a killed render leaves.
OUT = ".clay/out"
VIEW_SET = (".clay/out/scene.json", ".clay/out/card.png", ".clay/out/objects",
            ".clay/out/negative")
MAX_EXPANDED = 1_000_000_000
MAX_ENTRIES = 100_000


def under(name, prefixes):
    return any(name == prefix or name.startswith(prefix + "/") for prefix in prefixes)


def excluded(name):
    if name.startswith(OUT + "/"):
        return not under(name, VIEW_SET) or name.endswith(".tmp.stl")
    if name.startswith(RUNS):
        parts = name[len(RUNS):].split("/")
        return len(parts) > 1 and parts[1] in RUN_SCRATCH
    return under(name, EXCLUDES)


def pack(source, destination):
    source = Path(source)
    if source.is_symlink() or not source.is_dir():
        raise ValueError("checkpoint source must be a directory, not a link")
    source = source.resolve()
    destination = Path(destination).resolve()
    if destination == source or source in destination.parents:
        raise ValueError("checkpoint destination must be outside the project")
    with tempfile.TemporaryDirectory() as temporary:
        raw = Path(temporary) / "checkpoint.tar"
        with tarfile.open(raw, "w", format=tarfile.PAX_FORMAT) as archive:
            count, total = 0, 0
            for root, directories, files in os.walk(source, followlinks=False):
                directories[:] = sorted(d for d in directories if not excluded(
                    (Path(root) / d).relative_to(source).as_posix()))
                for name in sorted(directories + files):
                    path = Path(root) / name
                    relative = path.relative_to(source).as_posix()
                    if excluded(relative):
                        continue
                    info = archive.gettarinfo(str(path), arcname=relative)
                    if not (info.isfile() or info.isdir()):
                        raise ValueError("checkpoint contains a link or special file")
                    count += 1
                    total += info.size
                    if count > MAX_ENTRIES or total > MAX_EXPANDED:
                        raise ValueError("checkpoint exceeds expanded limits")
                    info.uid = info.gid = info.mtime = 0
                    info.uname = info.gname = ""
                    info.pax_headers = {}
                    info.mode = 0o755 if info.isdir() or info.mode & 0o111 else 0o644
                    if info.isfile():
                        with path.open("rb") as contents:
                            archive.addfile(info, contents)
                    else:
                        archive.addfile(info)
        subprocess.run(["zstd", "-q", "-f", "-3", str(raw), "-o", str(destination)], check=True)


def unpack(source, destination):
    destination = Path(destination)
    if destination.exists() and (destination.is_symlink() or any(destination.iterdir())):
        raise ValueError("checkpoint destination must be empty")
    with tempfile.TemporaryDirectory() as temporary:
        raw = Path(temporary) / "checkpoint.tar"
        with subprocess.Popen(["zstd", "-q", "-d", "-c", source], stdout=subprocess.PIPE) as process:
            try:
                with raw.open("wb") as output:
                    size = 0
                    while chunk := process.stdout.read(1024 * 1024):
                        size += len(chunk)
                        if size > MAX_EXPANDED + MAX_ENTRIES * 2048:
                            raise ValueError("checkpoint exceeds expanded limit")
                        output.write(chunk)
                if process.wait() != 0:
                    raise ValueError("invalid zstd checkpoint")
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
        with tarfile.open(raw, "r:") as archive:
            names, members, total = {}, [], 0
            for member in archive:
                path = PurePosixPath(member.name)
                if (path.is_absolute() or ".." in path.parts or "\\" in member.name or
                        ":" in member.name or not path.parts or
                        not (member.isfile() or member.isdir()) or str(path) in names):
                    raise ValueError("unsafe checkpoint entry")
                names[str(path)] = member.isdir()
                members.append(member)
                total += member.size
                if len(members) > MAX_ENTRIES or total > MAX_EXPANDED:
                    raise ValueError("checkpoint exceeds expanded limits")
            for member in members:
                path = PurePosixPath(member.name)
                if any(str(parent) in names and not names[str(parent)]
                        for parent in path.parents if str(parent) != "."):
                    raise ValueError("checkpoint has a file as a parent")
            destination.mkdir(parents=True, exist_ok=True)
            for member in members:
                target = destination.joinpath(*PurePosixPath(member.name).parts)
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with archive.extractfile(member) as source, target.open("xb") as output:
                        shutil.copyfileobj(source, output, length=1024 * 1024)
                    target.chmod(0o755 if member.mode & 0o111 else 0o644)


if __name__ == "__main__":
    try:
        {"pack": pack, "unpack": unpack}[sys.argv[1]](*sys.argv[2:])
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
