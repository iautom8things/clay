#!/usr/bin/env python3
"""Exercise the same scanner and Git hook used by contributors and CI."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class SecretScanningTest(unittest.TestCase):
    def setUp(self):
        scratch = ROOT / "tmp"
        scratch.mkdir(exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix="secret scanning ", dir=scratch)
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / "repo"
        self.repo.mkdir()
        self.env = os.environ.copy()
        self.env.update({"GIT_AUTHOR_NAME": "Scanner test", "GIT_COMMITTER_NAME": "Scanner test",
                         "GIT_AUTHOR_EMAIL": "scanner@example.invalid",
                         "GIT_COMMITTER_EMAIL": "scanner@example.invalid"})
        for name in ("bin/secret-scan", ".githooks/pre-commit",
                     ".gitleaks.toml", ".gitleaks-worktree.toml", "scripts/scan_worktree.py"):
            destination = self.repo / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / name, destination)
        self.git("init", "--quiet", "--initial-branch=main")
        self.write("README.md", "Clean fixture\n")
        self.commit("Initial clean files")
        self.fake_key = "gh" + "p_" + "7bYw9Jm4Qx8Lp2Zr6Vc3Nt5Hs1Fd0Ka9We8R"
        self.report = Path(self.temp.name) / "scan report.json"

    def run_command(self, args, cwd=None):
        return subprocess.run(args, cwd=cwd or self.repo, env=self.env,
                              capture_output=True, text=True, check=False)

    def git(self, *args):
        result = self.run_command(["git", "-c", "commit.gpgsign=false",
                                   "-c", "core.hooksPath=/dev/null", *args])
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def write(self, name, content):
        destination = self.repo / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(content)

    def commit(self, message):
        self.git("add", "--all")
        self.git("commit", "--quiet", "-m", message)

    def scan(self, mode, expected, target=None):
        result = self.run_command([str(self.repo / "bin/secret-scan"), mode,
                                   str(target or self.repo), str(self.report)])
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def assert_redacted_finding(self):
        report = self.report.read_text()
        findings = json.loads(report)
        self.assertTrue(findings)
        self.assertNotIn(self.fake_key, report)
        self.assertTrue(all(row["Secret"] == "REDACTED" for row in findings))

    def test_clean_full_history_saves_empty_report(self):
        self.scan("history", 0)
        self.assertEqual(json.loads(self.report.read_text()), [])

    def test_ci_worktree_rejects_untracked_ignored_fake_key(self):
        self.write(".gitignore", ".env\n")
        self.write(".env", "GITHUB_TOKEN=" + self.fake_key + "\n")
        result = self.scan("worktree", 1)
        self.assertNotIn(self.fake_key, result.stdout + result.stderr)
        self.assert_redacted_finding()

    def test_missing_worktree_target_is_refused(self):
        result = self.scan("worktree", 2, target=Path(self.temp.name) / "does-not-exist")
        self.assertIn("readable directory", result.stderr)
        self.assertFalse(self.report.exists())

    def test_unreadable_credential_file_is_refused(self):
        self.write("credential.txt", self.fake_key + "\n")
        self.scan("worktree", 1)
        credential = self.repo / "credential.txt"
        credential.chmod(0)
        self.addCleanup(credential.chmod, 0o600)
        if os.access(credential, os.R_OK):
            self.skipTest("Current user can read files with mode 000")
        result = self.scan("worktree", 2)
        self.assertIn("scan incomplete", result.stderr)
        self.assertNotIn(self.fake_key, result.stdout + result.stderr)
        self.assertFalse(self.report.exists())

    def test_unreadable_subdirectory_is_refused(self):
        self.write("nested/credential.txt", self.fake_key + "\n")
        nested = self.repo / "nested"
        nested.chmod(0)
        self.addCleanup(nested.chmod, 0o700)
        if os.access(nested, os.R_OK | os.X_OK):
            self.skipTest("Current user can traverse directories with mode 000")
        self.scan("worktree", 2)
        self.assertFalse(self.report.exists())

    def test_ci_history_rejects_deleted_fake_key(self):
        self.write("credential.txt", self.fake_key + "\n")
        self.commit("Plant synthetic credential")
        (self.repo / "credential.txt").unlink()
        self.commit("Remove synthetic credential")
        self.scan("worktree", 0)
        self.scan("history", 1)
        self.assert_redacted_finding()

    def test_ci_history_scans_other_branches(self):
        self.git("checkout", "--quiet", "-b", "unmerged")
        self.write("credential.txt", self.fake_key + "\n")
        self.commit("Plant on another branch")
        self.git("checkout", "--quiet", "main")
        self.scan("history", 1)
        self.assert_redacted_finding()

    def test_pr_range_scan_catches_new_commit_secret_without_scanning_base(self):
        base = self.git("rev-parse", "HEAD").stdout.strip()
        self.write("credential.txt", self.fake_key + "\n")
        self.commit("Plant in PR commit")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        result = self.run_command([str(self.repo / "bin/secret-scan"), "range",
                                   f"{base}..{head}", str(self.repo), str(self.report)])
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assert_redacted_finding()

    def test_hook_rejects_staged_key_even_with_clean_unstaged_content(self):
        self.write("credential.txt", self.fake_key + "\n")
        self.git("add", "credential.txt")
        self.write("credential.txt", "Removed from working tree only\n")
        before = self.git("rev-parse", "HEAD").stdout
        result = self.run_command(["git", "-c", "commit.gpgsign=false", "-c",
                                   "core.hooksPath=.githooks", "commit", "-m", "Must fail"])
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(self.fake_key, result.stdout + result.stderr)
        self.assertEqual(self.git("rev-parse", "HEAD").stdout, before)

    def test_hook_accepts_clean_staged_files(self):
        self.write("clean.txt", "No credentials\n")
        self.git("add", "clean.txt")
        result = self.run_command(["git", "-c", "commit.gpgsign=false", "-c",
                                   "core.hooksPath=.githooks", "commit", "-m", "Clean change"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_generated_directory_is_still_checked_in_history(self):
        self.write("deps/credential.txt", self.fake_key + "\n")
        self.commit("Accidentally track dependency credential")
        self.scan("history", 1)
        self.assert_redacted_finding()

    @unittest.skipUnless((ROOT / "config/dev.exs").is_file(), "Clay-only config policy")
    def test_only_known_phoenix_values_are_allowed_in_dev_and_test(self):
        for environment in ("dev", "test"):
            self.write("config/" + environment + ".exs",
                       (ROOT / "config" / (environment + ".exs")).read_text())
        self.scan("worktree", 0)
        self.write("config/dev.exs", 'secret_key_base: "' + self.fake_key + '"\n')
        self.scan("worktree", 1)
        self.assert_redacted_finding()

    @unittest.skipUnless((ROOT / "config/dev.exs").is_file(), "Clay-only config policy")
    def test_development_signing_value_is_rejected_in_production(self):
        self.write("config/prod.exs", (ROOT / "config/dev.exs").read_text())
        self.scan("worktree", 1)

    def test_cache_hash_exception_still_rejects_credentials(self):
        digest = "abcdef0123456789" * 4
        self.write("part/.clay/out/objects/main.json", json.dumps({"key": digest},
                                                               separators=(",", ":")))
        self.scan("worktree", 0)
        generic_key = "7bYw9Jm4" + "Qx8Lp2Zr6Vc3Nt5Hs1Fd0Ka9We8R"
        self.write("part/.clay/out/objects/main.json", json.dumps({"key": generic_key}))
        self.scan("worktree", 1)
        self.assert_redacted_finding()
        self.assertNotIn(generic_key, self.report.read_text())
        self.assertIn("generic-api-key", {row["RuleID"] for row in
                                         json.loads(self.report.read_text())})
        self.write("part/.clay/out/objects/main.json", json.dumps({"key": self.fake_key}))
        self.scan("worktree", 1)
        self.assert_redacted_finding()

    def test_inline_allow_comments_do_not_bypass_scanning(self):
        self.write("credential.txt", self.fake_key + " # gitleaks:allow\n")
        self.scan("worktree", 1)
        self.assert_redacted_finding()

    def test_fingerprint_ignore_file_does_not_bypass_scanning(self):
        self.write("credential.txt", self.fake_key + "\n")
        self.scan("worktree", 1)
        fingerprint = json.loads(self.report.read_text())[0]["Fingerprint"]
        self.write(".gitleaksignore", fingerprint + "\n")
        result = self.scan("worktree", 2)
        self.assertIn("Fingerprint ignore files are forbidden", result.stderr)

    def test_websocket_nonce_exception_is_exact_and_path_bound(self):
        path = "test/clay_gateway/runner_limits_test.exs"
        header = '"Sec-WebSocket-Version: 13\\r\\nSec-WebSocket-Key: {}\\r\\n\\r\\n"\n'
        self.write(path, header.format("dGhlIHNhbXBsZSBub25jZQ=="))
        self.scan("worktree", 0)
        self.write(path, header.format("7bYw9Jm4" + "Qx8Lp2Zr6Vc3Nt5Hs1Fd0Ka9We8R"))
        self.scan("worktree", 1)
        self.assert_redacted_finding()
        self.write(path, "Clean now\n")
        self.write("test/other_test.exs", header.format("dGhlIHNhbXBsZSBub25jZQ=="))
        self.scan("worktree", 1)

    def test_shallow_history_is_refused(self):
        shallow = Path(self.temp.name) / "shallow"
        self.git("clone", "--quiet", "--depth=1", self.repo.as_uri(), str(shallow))
        result = self.scan("history", 2, target=shallow)
        self.assertIn("non-shallow checkout", result.stderr)

    def test_missing_scanner_blocks_commit(self):
        tools = Path(self.temp.name) / "tools"
        tools.mkdir()
        for tool in ("git", "dirname"):
            (tools / tool).symlink_to(shutil.which(tool))
        self.env["PATH"] = str(tools)
        result = self.scan("staged", 2)
        self.assertIn("Install Gitleaks 8.30.1", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
