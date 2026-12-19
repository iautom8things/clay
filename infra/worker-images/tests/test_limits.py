import json
import os
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path

IMAGE = os.environ.get("CLAY_WORKER_LIMITS_IMAGE")
FIXTURES = Path(__file__).resolve().parent
RUNTIME = json.loads((FIXTURES.parents[2] / "infra/environment/worker-runtime.json").read_text())


@unittest.skipUnless(IMAGE, "set CLAY_WORKER_LIMITS_IMAGE to run local container acceptance")
class EntrypointLimitsTest(unittest.TestCase):
    def docker(self, *args, **options):
        return subprocess.run(
            ["docker", *args],
            capture_output=True,
            text=True,
            timeout=options.pop("timeout", 60),
            **options,
        )

    def start(self, fixture, caps=True, policy=None):
        name = "clay-limits-" + uuid.uuid4().hex[:12]
        volume = name + "-work"
        self.addCleanup(self.docker, "volume", "rm", volume)
        self.addCleanup(self.docker, "rm", "--force", name)
        privileges = [
            item for cap in RUNTIME["linuxParameters"]["capabilities"]["drop"]
            for item in ["--cap-drop", cap]
        ] if caps else ["--cap-drop", "ALL"]
        self.assertTrue(RUNTIME["readonlyRootFilesystem"])
        self.assertFalse(RUNTIME["linuxParameters"]["initProcessEnabled"])
        result = self.docker(
            "run", "--detach", "--name", name,
            "--platform", "linux/amd64", "--network", "none", "--read-only",
            "--user", RUNTIME["user"], *privileges,
            "--security-opt", "no-new-privileges",
            "--pids-limit", "768", "--memory", "4g", "--memory-swap", "4g", "--cpus", "2",
            "--mount", f"type=volume,src={volume},dst=/work",
            "--mount", f"type=bind,src={FIXTURES},dst=/fixtures,readonly",
            *(["--mount", f"type=bind,src={policy},dst=/etc/clay-worker-address-space,readonly"]
              if policy else []),
            "-e", "ERL_FLAGS=+JMsingle true +S 2:2",
            IMAGE, "python3", "/fixtures/limits_fixture.py", fixture,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return name

    def exited(self, name, expected, timeout=30):
        started = time.monotonic()
        result = self.docker("wait", name, timeout=max(timeout, 60))
        logs = self.docker("logs", name)
        state = json.loads(self.docker("inspect", name).stdout)[0]["State"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["ExitCode"], expected, logs.stdout + logs.stderr)
        self.assertFalse(state["OOMKilled"], state)
        self.assertFalse(state["Running"], state)
        self.assertLess(time.monotonic() - started, timeout)
        return logs.stdout + logs.stderr

    def test_worker_inherits_hard_limits_and_cannot_disable_watchdog(self):
        logs = self.exited(self.start("probe"), 0)
        self.assertIn('"limits": "verified"', logs)

    def test_image_declares_work_volume_for_ecs_initialization(self):
        config = json.loads(self.docker("image", "inspect", IMAGE).stdout)[0]["Config"]
        self.assertIn("/work", config["Volumes"])

    def test_fork_bomb_stops_task_even_with_detached_signal_resistant_children(self):
        logs = self.exited(self.start("fork-bomb"), 1)
        self.assertIn("fork refused at NPROC", logs)
        self.assertIn("process limit reached", logs)

    def test_disk_fill_stops_task_above_real_five_gib_limit(self):
        logs = self.exited(self.start("disk-fill"), 1)
        self.assertIn("/work exceeds 5 GiB", logs)

    def test_deleted_open_files_still_count_toward_disk_limit(self):
        logs = self.exited(self.start("deleted-disk-fill"), 1)
        self.assertIn("/work exceeds 5 GiB", logs)

    def test_deleted_files_held_only_by_mappings_still_count_toward_disk_limit(self):
        logs = self.exited(self.start("mapped-disk-fill"), 1)
        self.assertIn("/work exceeds 5 GiB", logs)

    def test_closed_deleted_files_release_their_disk_budget(self):
        logs = self.exited(self.start("disk-churn"), 0)
        self.assertIn("released more than 5 GiB over time", logs)

    def test_single_file_cannot_exceed_two_gib(self):
        self.exited(self.start("file-limit"), 128 + 25)

    def test_address_space_cannot_exceed_image_policy(self):
        logs = self.exited(self.start("address-limit"), 0)
        self.assertIn("address space allocation refused", logs)

    def test_clay_commands_keep_their_own_address_space_under_the_release_limit(self):
        config = json.loads(self.docker("image", "inspect", IMAGE).stdout)[0]["Config"]
        env = dict(item.split("=", 1) for item in config["Env"])
        if "CLAY_CHROME" in env:
            self.assertNotIn("CLAY_COMMAND_ADDRESS_SPACE", env)
            self.skipTest("export commands keep the 2 TiB limit")
        self.assertEqual(env["CLAY_COMMAND_ADDRESS_SPACE"], "3758096384")
        logs = self.exited(self.start("command-limit"), 0, timeout=60)
        result = json.loads(next(line for line in logs.splitlines() if line.startswith("{")))
        self.assertEqual(result["command"], "3758096384")
        self.assertEqual(result["infinity"], str(2 * 1024**4))
        self.assertNotEqual(result["allocation"], 0)

    def test_invalid_address_space_policy_fails_closed(self):
        with tempfile.NamedTemporaryFile(mode="w") as policy:
            policy.write("0\n")
            policy.flush()
            logs = self.exited(self.start("probe", policy=policy.name), 1)
        self.assertIn("address-space policy must be a positive byte count", logs)

    def test_guide_and_bom_pdfs_use_packaged_chromium_under_production_limits(self):
        config = json.loads(self.docker("image", "inspect", IMAGE).stdout)[0]["Config"]
        if not any(value.startswith("CLAY_CHROME=") for value in config["Env"]):
            self.skipTest("PDF export belongs to the export image")
        logs = self.exited(self.start("pdf-exports"), 0, timeout=300)
        self.assertIn("guide and BOM PDFs verified", logs)

    def test_successful_command_cleans_up_detached_children(self):
        logs = self.exited(self.start("linger"), 0)
        self.assertIn("detached child started", logs)

    def test_watchdog_can_scan_worker_directories_with_restrictive_permissions(self):
        self.exited(self.start("unreadable"), 0)

    def test_missing_startup_capabilities_fails_closed(self):
        logs = self.exited(self.start("probe", caps=False), 127)
        self.assertIn("setpriv", logs)

    def test_packaged_worker_release_starts_under_production_limits(self):
        logs = self.exited(self.start("release"), 0)
        self.assertIn("worker release booted", logs)


if __name__ == "__main__":
    unittest.main()
