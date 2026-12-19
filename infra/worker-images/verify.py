#!/usr/bin/env python3
"""Run image acceptance offline with a read-only root and one writable /work."""

import argparse
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = json.loads((ROOT / "infra/environment/worker-runtime.json").read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--design-image", default="clay-worker-design:local")
    parser.add_argument("--export-image", default="clay-worker-export:local")
    args = parser.parse_args()
    results = {}
    for image in ("design", "export"):
        work = ROOT / "tmp/worker-images" / f"{image}-work"
        work.mkdir(parents=True, exist_ok=True)
        work.chmod(0o777)
        subprocess.run(
            [
                "docker",
                "run",
                "--rm",
                "--pull=never",
                "--platform",
                "linux/amd64",
                "--network",
                "none",
                "--read-only",
                "--user",
                RUNTIME["user"],
                *[
                    item
                    for cap in RUNTIME["linuxParameters"]["capabilities"]["drop"]
                    for item in ["--cap-drop", cap]
                ],
                "--security-opt",
                "no-new-privileges",
                "--memory",
                "4g",
                "--memory-swap",
                "4g",
                "--cpus",
                "2",
                "--pids-limit",
                "768",
                "--mount",
                f"type=bind,src={work},dst=/work",
                getattr(args, image + "_image"),
                "uv",
                "run",
                "--frozen",
                "--no-sync",
                "--project",
                "/opt/clay/py",
                "python",
                "/opt/clay/benchmark.py",
                image,
            ],
            check=True,
        )
        results[image] = json.loads((work / "benchmark/results.json").read_text())
    (ROOT / "tmp/worker-images/benchmark-results.json").write_text(
        json.dumps(results, indent=2) + "\n"
    )


if __name__ == "__main__":
    main()
