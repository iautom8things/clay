from copy import deepcopy
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("verify_vm", ROOT / "acceptance/verify_vm.py")
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)


def firewall():
    return {"nftables": [
        {"chain": {"family": "inet", "table": "clay_tunnel_test", "name": "input",
                   "type": "filter", "hook": "input", "prio": 0, "policy": "drop"}},
        {"rule": {"family": "inet", "table": "clay_tunnel_test", "chain": "input", "expr": [
            {"match": {"op": "==", "left": {"meta": {"key": "iifname"}}, "right": "lo"}},
            {"accept": None},
        ]}},
        {"rule": {"family": "inet", "table": "clay_tunnel_test", "chain": "input", "expr": [
            {"match": {"op": "in", "left": {"ct": {"key": "state"}},
                       "right": ["established", "related"]}},
            {"accept": None},
        ]}},
    ]}


class AcceptanceGuardsTest(unittest.TestCase):
    def test_only_loopback_listeners_pass(self):
        verify.check_listeners("LISTEN 0 4096 127.0.0.1:4747 0.0.0.0:*\nLISTEN 0 4096 [::1]:4748 [::]:*")
        for address in ("0.0.0.0", "*", "[::]", "192.168.1.5", "[2001:db8::1]"):
            with self.subTest(address=address), self.assertRaises(ValueError):
                verify.check_listeners(f"LISTEN 0 4096 {address}:4747 *:*")

    def test_firewall_blocks_unsolicited_ipv4_and_ipv6(self):
        verify.check_firewall(firewall())
        for key, value in (("policy", "accept"), ("family", "ip"), ("hook", "output")):
            invalid = firewall()
            invalid["nftables"][0]["chain"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                verify.check_firewall(invalid)

    def test_extra_accept_and_established_match_removal_fail(self):
        invalid = firewall()
        invalid["nftables"].append(deepcopy(invalid["nftables"][1]))
        with self.assertRaises(ValueError):
            verify.check_firewall(invalid)
        invalid = firewall()
        invalid["nftables"][2]["rule"]["expr"].pop(0)
        with self.assertRaises(ValueError):
            verify.check_firewall(invalid)

    def test_installed_unit_must_be_current_active_and_unmodified(self):
        with tempfile.TemporaryDirectory() as directory:
            installed = Path(directory) / "clay-cloudflared.service"
            installed.write_bytes((ROOT / "systemd/clay-cloudflared.service").read_bytes())
            properties = {"ActiveState": "active", "DropInPaths": "", "NeedDaemonReload": "no"}
            verify.check_unit(installed, properties)
            for key, value in (("ActiveState", "failed"), ("DropInPaths", "/override.conf"),
                               ("NeedDaemonReload", "yes")):
                with self.subTest(key=key), self.assertRaises(ValueError):
                    verify.check_unit(installed, dict(properties, **{key: value}))
            installed.write_text("[Service]\nExecStart=/bin/true\n")
            with self.assertRaises(ValueError):
                verify.check_unit(installed, properties)

    def test_probe_requires_both_local_and_cloudflare_responses(self):
        def response(request, timeout):
            result = unittest.mock.MagicMock()
            result.__enter__.return_value = result
            result.status = 200
            result.url = request.full_url
            result.read.return_value = b"fixture-artifact"
            result.headers = {"Cf-Ray": "test-ray"} if request.full_url.startswith("https:") else {}
            return result

        with patch.object(verify.urllib.request, "urlopen", side_effect=response) as opener:
            verify.probe("https://download.example.com/fixture", "fixture-artifact", 4748)
            self.assertEqual(opener.call_count, 2)
            local, public = [call.args[0] for call in opener.call_args_list]
            self.assertEqual(local.get_header("Host"), "download.example.com")
            self.assertIn("http://127.0.0.1:4748/fixture?", local.full_url)
            self.assertIn("https://download.example.com/fixture?", public.full_url)
        for failure in ("body", "edge", "redirect"):
            def bad_response(request, timeout):
                result = response(request, timeout)
                if failure == "body":
                    result.read.return_value = b"unrelated-app-response"
                elif failure == "edge":
                    result.headers = {}
                else:
                    result.url = "https://other.example.com/"
                return result
            with self.subTest(failure=failure), patch.object(verify.urllib.request, "urlopen", side_effect=bad_response):
                with self.assertRaises(ValueError):
                    verify.probe("https://download.example.com/fixture", "fixture-artifact", 4748)


if __name__ == "__main__":
    unittest.main()
