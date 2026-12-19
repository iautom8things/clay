import importlib.util
import json
import subprocess


spec = importlib.util.spec_from_file_location("verify_vm", "/work/acceptance/verify_vm.py")
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)
subprocess.run(["nft", "-f", "/work/acceptance/input.nft"], check=True)
ruleset = json.loads(subprocess.check_output(["nft", "-j", "list", "table", "inet", "clay_tunnel_test"]))
verify.check_firewall(ruleset)
print("PASS: real Linux nftables IPv4/IPv6 input policy and exceptions accepted")
subprocess.run(["nft", "add", "rule", "inet", "clay_tunnel_test", "input", "tcp", "dport", "4747", "accept"],
               check=True)
ruleset = json.loads(subprocess.check_output(["nft", "-j", "list", "table", "inet", "clay_tunnel_test"]))
try:
    verify.check_firewall(ruleset)
except ValueError:
    print("PASS: real Linux inbound HTTP exception rejected")
else:
    raise RuntimeError("The firewall guard accepted an inbound exception")
