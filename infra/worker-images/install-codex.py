"""Install the checksum-pinned Linux CLI at image build time."""

import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request


def install(pin_path, destination, archive_path=None):
    pin = json.loads(Path(pin_path).read_text())
    with tempfile.TemporaryDirectory() as temporary:
        archive = Path(archive_path) if archive_path else Path(temporary) / "codex.tgz"
        if archive_path is None:
            with urllib.request.urlopen(pin["url"], timeout=60) as response, archive.open("wb") as output:
                shutil.copyfileobj(response, output)
        with archive.open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != pin["sha256"]:
                raise ValueError("Codex package checksum mismatch")
        with tarfile.open(archive) as package:
            package.extractall(temporary, filter="data")
        source = Path(temporary) / "package" / "vendor" / pin["target"]
        shutil.copytree(source, destination)
    executable = Path(destination) / "bin" / "codex"
    result = subprocess.run([str(executable), "--version"], check=True, capture_output=True, text=True)
    if result.stdout.strip() != "codex-cli " + pin["version"]:
        raise ValueError("Codex executable version mismatch")
    for path in [Path(destination), *Path(destination).rglob("*")]:
        if not path.is_symlink():
            path.chmod(path.stat().st_mode & ~0o222)


if __name__ == "__main__":
    install(*sys.argv[1:])
