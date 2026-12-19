import gzip
import hashlib
import importlib.util
import io
import json
import tarfile
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "build", Path(__file__).parents[1] / "build.py"
)
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)


class ArchiveTest(unittest.TestCase):
    def archive(
        self, path, media="application/vnd.oci.image.layer.v1.tar+gzip", corrupt=False
    ):
        layer = gzip.compress(b"fixture layer", mtime=0)
        digest = "sha256:" + hashlib.sha256(layer).hexdigest()
        manifest = json.dumps(
            {"layers": [{"mediaType": media, "digest": digest, "size": len(layer)}]}
        ).encode()
        manifest_digest = "sha256:" + hashlib.sha256(manifest).hexdigest()
        index = json.dumps({"manifests": [{"digest": manifest_digest}]}).encode()
        with tarfile.open(path, "w") as archive:
            for name, data in [
                ("index.json", index),
                ("blobs/" + manifest_digest.replace(":", "/"), manifest),
                (
                    "blobs/" + digest.replace(":", "/"),
                    layer[:-1] + b"X" if corrupt else layer,
                ),
            ]:
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
        return manifest_digest, len(layer)

    def test_manifest_digest_size_and_estimate_come_from_compressed_layers(self):
        with tempfile.TemporaryDirectory() as work:
            path = Path(work) / "image.tar"
            digest, size = self.archive(path)
            report = build.inspect_archive(path)
            self.assertEqual(report["digest"], digest)
            self.assertEqual(report["compressed_bytes"], size)
            self.assertEqual(report["layers"], 1)
            self.assertEqual(
                report["estimated_cold_start_seconds"],
                round(size * 8 / 100_000_000 + 20, 2),
            )

    def test_non_gzip_layers_fail_soci_acceptance(self):
        with tempfile.TemporaryDirectory() as work:
            path = Path(work) / "image.tar"
            self.archive(path, media="application/vnd.oci.image.layer.v1.tar+zstd")
            with self.assertRaises(AssertionError):
                build.inspect_archive(path)

    def test_corrupt_layer_fails_digest_verification(self):
        with tempfile.TemporaryDirectory() as work:
            path = Path(work) / "image.tar"
            self.archive(path, corrupt=True)
            with self.assertRaises(AssertionError):
                build.inspect_archive(path)


if __name__ == "__main__":
    unittest.main()
