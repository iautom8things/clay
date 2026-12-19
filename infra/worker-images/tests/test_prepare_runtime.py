import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "prepare_runtime", Path(__file__).parents[1] / "prepare-runtime.py"
)
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


class RuntimeTest(unittest.TestCase):
    def test_shares_identical_wheels_without_changing_content_or_permissions(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            a, b, c = (root / name for name in ("a.so", "b.so", "c.so"))
            for path in (a, b, c):
                path.write_bytes(b"native wheel")
            c.chmod(0o555)
            link = root / "symlink.so"
            link.symlink_to(a.name)
            self.assertEqual(runtime.prepare(root), len(b"native wheel"))
            self.assertTrue(a.samefile(b))
            self.assertFalse(a.samefile(c))
            self.assertEqual(b.read_bytes(), b"native wheel")
            self.assertEqual(c.stat().st_mode & 0o777, 0o555)
            self.assertTrue(link.is_symlink())
            self.assertEqual(runtime.prepare(root), 0)

    def test_same_size_different_files_and_executable_modes_remain_separate(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            a, b = root / "a", root / "b"
            a.write_bytes(b"first")
            b.write_bytes(b"other")
            self.assertEqual(runtime.prepare(root), 0)
            self.assertFalse(a.samefile(b))
            self.assertEqual(a.read_bytes(), b"first")
            self.assertEqual(b.read_bytes(), b"other")

    def test_removes_only_venv_development_artifacts(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            headers = root / "py/.venv/include/python3.12"
            headers.mkdir(parents=True)
            (headers / "dev.h").write_text("header")
            static = root / "py/.venv/lib/build.a"
            static.parent.mkdir()
            static.write_bytes(b"archive")
            native = static.with_suffix(".so")
            native.write_bytes(b"runtime library")
            data = root / "plugin/include/library.scad"
            data.parent.mkdir(parents=True)
            data.write_text("SCAD library")
            runtime.prepare(root)
            self.assertFalse(headers.exists())
            self.assertFalse(static.exists())
            self.assertEqual(native.read_bytes(), b"runtime library")
            self.assertEqual(data.read_text(), "SCAD library")

    @unittest.skipUnless(
        os.environ.get("CLAY_WORKER_LIMITS_IMAGE"),
        "set CLAY_WORKER_LIMITS_IMAGE for runtime acceptance",
    )
    def test_packaged_runtime_excludes_build_tools_and_keeps_shared_files_immutable(
        self,
    ):
        result = subprocess.run(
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
                "--security-opt",
                "no-new-privileges",
                os.environ["CLAY_WORKER_LIMITS_IMAGE"],
                "python",
                "-c",
                (
                    "import pathlib, shutil, os; "
                    "assert not any(shutil.which(t) for t in ['gcc','g++','make','git','curl','unsquashfs','pip','pip3']); "
                    "assert not pathlib.Path('/usr/local/include').exists(); "
                    "assert not pathlib.Path('/opt/openscad/usr/include').exists(); "
                    "assert not list(pathlib.Path('/opt/clay').glob('**/.venv/**/*.a')); "
                    "a=pathlib.Path('/opt/clay/py/.venv/lib/python3.12/site-packages/numpy/__init__.py'); "
                    "b=pathlib.Path('/opt/clay/plugins/repair/.venv/lib/python3.12/site-packages/numpy/__init__.py'); "
                    "assert a.samefile(b); assert not os.access(a,os.W_OK); print('runtime verified')"
                ),
            ],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.strip(), "runtime verified")


if __name__ == "__main__":
    unittest.main()
