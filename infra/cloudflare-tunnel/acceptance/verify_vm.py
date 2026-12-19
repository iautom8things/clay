#!/usr/bin/env python3
"""Check an existing test tunnel from a Linux VM console, without changing it."""

import argparse
import ipaddress
import json
from pathlib import Path
import subprocess
import urllib.parse
import urllib.request
import uuid


def command(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout


def check_listeners(output):
    for line in output.splitlines():
        address = line.split()[3].rsplit(":", 1)[0].strip("[]")
        if not ipaddress.ip_address(address.split("%", 1)[0]).is_loopback:
            raise ValueError("A TCP listener is reachable outside loopback")


def check_firewall(ruleset):
    entries = ruleset["nftables"]
    chains = [entry["chain"] for entry in entries if "chain" in entry]
    if len(chains) != 1:
        raise ValueError("The acceptance table must have exactly one input chain")
    chain = chains[0]
    if any(chain.get(key) != value for key, value in {
        "family": "inet", "table": "clay_tunnel_test", "name": "input",
        "type": "filter", "hook": "input", "prio": 0, "policy": "drop",
    }.items()):
        raise ValueError("Require an inet input chain with policy drop for IPv4 and IPv6")

    rules = [entry["rule"] for entry in entries if "rule" in entry]
    expected = [
        [{"match": {"op": "==", "left": {"meta": {"key": "iifname"}}, "right": "lo"}},
         {"accept": None}],
        [{"match": {"op": "in", "left": {"ct": {"key": "state"}},
                    "right": ["established", "related"]}}, {"accept": None}],
    ]
    if len(rules) != 2:
        raise ValueError("Only loopback and established/related traffic may be accepted")
    for rule, expressions in zip(rules, expected):
        if any(rule.get(key) != value for key, value in {
            "family": "inet", "table": "clay_tunnel_test", "chain": "input",
        }.items()) or rule.get("expr") != expressions:
            raise ValueError("Unexpected inbound firewall exception")


def check_unit(installed, properties):
    source = Path(__file__).resolve().parents[1] / "systemd/clay-cloudflared.service"
    if Path(installed).read_bytes() != source.read_bytes():
        raise ValueError("Installed unit differs from the repository unit")
    if properties.get("DropInPaths") or properties.get("ActiveState") != "active":
        raise ValueError("Tunnel unit must be active without overrides")
    if properties.get("NeedDaemonReload") != "no":
        raise ValueError("systemd has not loaded the current unit")


def probe(url, marker, port):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
        raise ValueError("Supply public HTTPS URLs without credentials")
    query = urllib.parse.parse_qsl(parsed.query) + [("tunnel_check", uuid.uuid4().hex)]
    path = urllib.parse.urlunsplit(("", "", parsed.path or "/", urllib.parse.urlencode(query), ""))
    requests = [
        urllib.request.Request(f"http://127.0.0.1:{port}{path}", headers={
            "Host": parsed.hostname, "X-Forwarded-Proto": "https", "Cache-Control": "no-cache",
        }),
        urllib.request.Request(f"https://{parsed.netloc}{path}", headers={"Cache-Control": "no-cache"}),
    ]
    for index, request in enumerate(requests):
        with urllib.request.urlopen(request, timeout=20) as response:
            if response.status != 200 or marker.encode() not in response.read(1024 * 1024):
                raise ValueError("Expected marker missing from local or tunneled response")
            if index == 1 and not response.headers.get("Cf-Ray"):
                raise ValueError("Public response did not pass through Cloudflare")
            if response.url != request.full_url:
                raise ValueError("Probe redirected away from the tested origin")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-url", required=True)
    parser.add_argument("--download-url", required=True)
    parser.add_argument("--app-marker", required=True)
    parser.add_argument("--download-marker", required=True)
    parser.add_argument("--app-port", type=int, default=4747)
    parser.add_argument("--download-port", type=int, default=4748)
    args = parser.parse_args()
    if (urllib.parse.urlsplit(args.app_url).hostname == urllib.parse.urlsplit(args.download_url).hostname
            or args.app_marker == args.download_marker or not args.app_marker or not args.download_marker):
        parser.error("Require distinct hosts and nonempty, distinct response markers")

    check_listeners(command("ss", "-H", "-ltn"))
    check_firewall(json.loads(command("nft", "-j", "list", "table", "inet", "clay_tunnel_test")))
    properties = dict(line.split("=", 1) for line in command(
        "systemctl", "show", "clay-cloudflared.service", "--property=FragmentPath",
        "--property=DropInPaths", "--property=ActiveState", "--property=NeedDaemonReload",
    ).splitlines())
    check_unit(properties["FragmentPath"], properties)
    with urllib.request.urlopen("http://127.0.0.1:20241/ready", timeout=5) as response:
        if response.status != 200:
            raise ValueError("cloudflared has no ready edge connection")
    probe(args.app_url, args.app_marker, args.app_port)
    probe(args.download_url, args.download_marker, args.download_port)
    print("PASS: repository unit active, IPv4/IPv6 inbound denied, app and download served through Cloudflare")


if __name__ == "__main__":
    main()
