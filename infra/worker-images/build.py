#!/usr/bin/env python3
"""Build local OCI archives, verify digests/gzip, and optionally repeat uncached."""

import argparse
import hashlib
import json
import subprocess
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EPOCH = "1790812800"


def inspect_archive(path):
    with tarfile.open(path) as archive:
        index = json.load(archive.extractfile("index.json"))
        descriptor = index["manifests"][0]
        archive_digest = descriptor["digest"]

        def blob(digest):
            return archive.extractfile("blobs/" + digest.replace(":", "/")).read()

        data = blob(descriptor["digest"])
        assert "sha256:" + hashlib.sha256(data).hexdigest() == descriptor["digest"]
        manifest = json.loads(data)
        if "manifests" in manifest:
            descriptor = manifest["manifests"][0]
            data = blob(descriptor["digest"])
            assert "sha256:" + hashlib.sha256(data).hexdigest() == descriptor["digest"]
            manifest = json.loads(data)
        layers = manifest["layers"]
        for layer in layers:
            assert layer["mediaType"].endswith("+gzip"), layer["mediaType"]
            contents = blob(layer["digest"])
            assert contents[:2] == b"\x1f\x8b"
            assert len(contents) == layer["size"]
            assert "sha256:" + hashlib.sha256(contents).hexdigest() == layer["digest"]
        size = sum(layer["size"] for layer in layers)
        return {
            "digest": descriptor["digest"],
            "archive_digest": archive_digest,
            "config_digest": manifest.get("config", {}).get("digest"),
            "compressed_bytes": size,
            "layers": len(layers),
            "layer_digests": [layer["digest"] for layer in layers],
            "estimated_pull_seconds_at_100_mbps": round(size * 8 / 100_000_000, 2),
            "estimated_cold_start_seconds": round(size * 8 / 100_000_000 + 20, 2),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-rebuild", action="store_true")
    parser.add_argument("--release-image", default="clay-release:local")
    parser.add_argument("--tag-prefix", default="clay-worker")
    parser.add_argument("--image", choices=["design", "export", "both"], default="both")
    args = parser.parse_args()
    out = ROOT / "tmp/worker-images"
    out.mkdir(parents=True, exist_ok=True)
    report = out / "build-results.json"
    results = json.loads(report.read_text()) if report.exists() else {}
    images = ["design", "export"] if args.image == "both" else [args.image]
    for image in images:
        for attempt in range(2 if args.verify_rebuild else 1):
            path = out / f"{image}-{attempt}.tar"
            subprocess.run(
                [
                    "docker",
                    "buildx",
                    "build",
                    "--platform",
                    "linux/amd64",
                    "--target",
                    image,
                    "--file",
                    str(ROOT / "infra/worker-images/Dockerfile"),
                    "--provenance=false",
                    "--sbom=false",
                    "--build-arg",
                    f"SOURCE_DATE_EPOCH={EPOCH}",
                    "--build-arg",
                    f"CLAY_RELEASE_IMAGE={args.release_image}",
                    *(["--no-cache"] if args.verify_rebuild else []),
                    "--tag",
                    f"{args.tag_prefix}-{image}:local",
                    "--output",
                    f"type=oci,dest={path},compression=gzip,force-compression=true,rewrite-timestamp=true",
                    str(ROOT),
                ],
                check=True,
            )
            result = inspect_archive(path)
            if attempt:
                assert result == results[image], (
                    f"{image} rebuild differs: {result} != {results[image]}"
                )
            results[image] = result
        results[image]["uncached_builds"] = 2 if args.verify_rebuild else 0
        subprocess.run(
            ["docker", "load", "--input", str(out / f"{image}-0.tar")], check=True
        )
    current = json.loads(report.read_text()) if report.exists() else {}
    current.update({image: results[image] for image in images})
    report.write_text(json.dumps(current, indent=2) + "\n")
    print(json.dumps(current, indent=2))


if __name__ == "__main__":
    main()
