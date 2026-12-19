import configparser
import json
import os
from pathlib import Path
import shlex
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[1]


class TunnelRoutesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.binary = os.environ.get("CLOUDFLARED_BIN", str(ROOT / ".terraform/tools/cloudflared"))
        if not Path(cls.binary).is_file():
            raise RuntimeError("Set CLOUDFLARED_BIN to a cloudflared binary; routing checks must not be skipped")
        events = [json.loads(line) for line in (ROOT / ".terraform/offline-tests.jsonl").read_text().splitlines()]
        plan = next(event["test_plan"] for event in events
                    if event["type"] == "test_plan" and event["@testrun"] == "outbound_origin")
        resources = plan["planned_values"]["root_module"]["resources"]
        config = next(resource["values"]["config"] for resource in resources
                      if resource["type"] == "cloudflare_zero_trust_tunnel_cloudflared_config")
        ingress = [{key: value for key, value in rule.items() if value is not None}
                   for rule in config["ingress"]]
        cls.config = ROOT / ".terraform/ingress.json"
        cls.config.write_text(json.dumps({"ingress": ingress}))

    def cloudflared(self, *args):
        return subprocess.run([self.binary, "tunnel", "--config", str(self.config), "ingress", *args],
                              check=True, capture_output=True, text=True).stdout

    def test_real_cloudflared_accepts_terraform_ingress(self):
        self.assertIn("OK", self.cloudflared("validate"))

    def test_app_download_and_unrecognized_hosts(self):
        for url, rule, service in [
            ("https://app.example.com/", 0, "http://127.0.0.1:4747"),
            ("https://app.example.com/live/websocket", 0, "http://127.0.0.1:4747"),
            ("https://download.example.com/artifact.svg", 1, "http://127.0.0.1:4748"),
            ("https://other.example.com/", 2, "http_status:404"),
            ("https://app.example.com.attacker.invalid/", 2, "http_status:404"),
        ]:
            with self.subTest(url=url):
                result = self.cloudflared("rule", url)
                self.assertIn(f"Matched rule #{rule}", result)
                self.assertIn(f"service: {service}", result)

    def test_service_uses_file_credential_and_loopback_metrics(self):
        unit = configparser.ConfigParser(interpolation=None)
        unit.read(ROOT / "systemd/clay-cloudflared.service")
        service = unit["Service"]
        argv = shlex.split(service["ExecStart"])
        self.assertEqual(argv[0], "/usr/bin/cloudflared")
        self.assertEqual(argv[argv.index("--token-file") + 1], "%d/tunnel-token")
        self.assertNotIn("--token", argv)
        self.assertEqual(service["LoadCredential"], "tunnel-token:/etc/clay/cloudflared.token")
        self.assertEqual(argv[argv.index("--metrics") + 1], "127.0.0.1:20241")
        self.assertIn("--no-autoupdate", argv)
        self.assertEqual(service["DynamicUser"], "yes")
        self.assertEqual(service["Restart"], "always")
        self.assertEqual(service["NoNewPrivileges"], "yes")


if __name__ == "__main__":
    unittest.main()
