#!/usr/bin/env python3
"""Boot a release image as the gateway role and print its settled idle memory.

These are the idle numbers behind the gateway's body memory headroom.
The gateway gets two schedulers, as on the
t3a.nano's two vCPUs, and the database and TLS setup of verify.py. The image's
architecture is the one measured: build it with `--platform linux/amd64` for the
instance's.
"""

import argparse
import json
import tempfile
import uuid
from pathlib import Path

from verify import RELEASE, run, wait_for

# Records erlang:memory() once settled, as the memory ceiling sees it, and again
# after collecting every process.
PROBE = (
    "-eval 'spawn(fun F() -> "
    "case lists:keymember(clay, 1, application:which_applications()) of "
    "true -> timer:sleep({settle}), Settled = maps:from_list(erlang:memory()), "
    "[erlang:garbage_collect(P) || P <- erlang:processes()], timer:sleep(1000), "
    'file:write_file("/work/memory.json", json:encode(#{{settled => Settled, '
    "collected => maps:from_list(erlang:memory())}})); "
    "false -> receive after 50 -> F() end end end).'"
)

OS_MEMORY = (
    "for p in /proc/[0-9]*; do "
    '[ "$(cat $p/comm 2>/dev/null)" = beam.smp ] && grep -E "^(VmRSS|RssAnon|RssFile|RssShmem):" $p/status; '
    "done; echo cgroup_current: $(cat /sys/fs/cgroup/memory.current); "
    "grep -E '^(anon|file|shmem) ' /sys/fs/cgroup/memory.stat | sed 's/ /_cgroup: /'"
)


def certificates(certs):
    run("openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "1",
        "-subj", "/CN=Clay idle memory CA", "-addext", "basicConstraints=critical,CA:TRUE",
        "-keyout", str(certs / "ca.key"), "-out", str(certs / "ca.pem"))
    for name, host in [("db", "db"), ("gateway", "gateway.clay.internal")]:
        run("openssl", "req", "-new", "-nodes", "-newkey", "rsa:2048", "-subj", f"/CN={host}",
            "-keyout", str(certs / f"{name}.key"), "-out", str(certs / f"{name}.csr"))
        (certs / f"{name}.ext").write_text(f"subjectAltName=DNS:{host}\nextendedKeyUsage=serverAuth\n")
        run("openssl", "x509", "-req", "-in", str(certs / f"{name}.csr"), "-CA", str(certs / "ca.pem"),
            "-CAkey", str(certs / "ca.key"), "-CAcreateserial", "-days", "1",
            "-extfile", str(certs / f"{name}.ext"), "-out", str(certs / f"{name}.pem"))
        (certs / f"{name}.key").chmod(0o644)


def mib(value):
    return round(int(value) / 1_048_576, 1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-image", default="clay-release:local")
    parser.add_argument("--settle", type=int, default=60, help="seconds to idle before measuring")
    # The instance runs the release with no ERL_FLAGS on two vCPUs. Emulating
    # another architecture needs "+JMsingle true" as well.
    parser.add_argument("--erl-flags", default="+S 2:2")
    args = parser.parse_args()
    prefix = "clay-idle-" + uuid.uuid4().hex[:8]
    database = "clay_idle_memory"
    containers = []

    with tempfile.TemporaryDirectory(prefix=prefix) as tmp:
        certs = Path(tmp)
        certs.chmod(0o755)
        certificates(certs)
        run("docker", "network", "create", "--internal", prefix)
        try:
            db = prefix + "-db"
            containers.append(db)
            run("docker", "run", "-d", "--name", db, "--network", prefix, "--network-alias", "db",
                "-v", f"{certs}:/certs:ro", "-e", "POSTGRES_PASSWORD=idle-local-only",
                "-e", f"POSTGRES_DB={database}", "postgres:17", "sh", "-ec",
                "mkdir -p /var/lib/postgresql/tls; cp /certs/db.* /var/lib/postgresql/tls/; "
                "chown -R postgres:postgres /var/lib/postgresql/tls; "
                "chmod 600 /var/lib/postgresql/tls/db.key; "
                "exec docker-entrypoint.sh postgres -c ssl=on "
                "-c ssl_cert_file=/var/lib/postgresql/tls/db.pem "
                "-c ssl_key_file=/var/lib/postgresql/tls/db.key")
            wait_for(lambda: run("docker", "exec", db, "pg_isready", "-U", "postgres", "-h", "127.0.0.1",
                                 "-d", database, check=False).returncode == 0)
            run("docker", "exec", db, "psql", "-U", "postgres", "-d", database, "-v", "ON_ERROR_STOP=1",
                "-c", "CREATE ROLE clay_gateway LOGIN PASSWORD 'gateway-local-only' "
                "NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION; "
                "REVOKE ALL ON SCHEMA public FROM PUBLIC; GRANT USAGE ON SCHEMA public TO clay_gateway;")

            common = ["--network", prefix, "--read-only", "--cap-drop", "ALL",
                      "--security-opt", "no-new-privileges", "--tmpfs", "/work:rw,uid=10001,gid=10001",
                      "-v", f"{certs}:/certs:ro", "-e", "ERL_FLAGS=" + args.erl_flags]
            control = ["-e", "CLAY_ROLE=control",
                       "-e", f"DATABASE_URL=ecto://postgres:idle-local-only@db/{database}",
                       "-e", "DATABASE_CA_CERT_FILE=/certs/ca.pem", "-e", "SECRET_KEY_BASE=" + "local-only-" * 8,
                       "-e", "CLAY_MAIL_FROM=test@clay.example", "-e", "PHX_HOST=clay.example",
                       "-e", "RELEASE_COOKIE=idle_" + uuid.uuid4().hex]
            for step in ["Clay.Release.migrate()", "Clay.Release.install_gateway_role()"]:
                run("docker", "run", "--rm", *common, *control, args.release_image, RELEASE, "eval", step)

            gateway = prefix + "-gateway"
            containers.append(gateway)
            run("docker", "run", "-d", "--name", gateway, *common,
                "-e", "CLAY_ROLE=gateway",
                "-e", "ERL_AFLAGS=" + PROBE.format(settle=args.settle * 1000),
                "-e", f"GATEWAY_DATABASE_URL=ecto://clay_gateway:gateway-local-only@db/{database}",
                "-e", "GATEWAY_DATABASE_CA_CERT_FILE=/certs/ca.pem",
                "-e", "GATEWAY_SECRET_KEY_BASE=" + "gateway-local-only-" * 4,
                "-e", "GATEWAY_TLS_KEY_FILE=/certs/gateway.key", "-e", "GATEWAY_TLS_CERT_FILE=/certs/gateway.pem",
                "-e", "GATEWAY_TLS_CA_CERT_FILE=/certs/ca.pem",
                "-e", "GATEWAY_ORG_TPM_LIMIT=1000000", "-e", "GATEWAY_TPM_BUDGET=500000",
                args.release_image, RELEASE, "start")

            def probe():
                if run("docker", "inspect", "-f", "{{.State.Running}}", gateway).stdout.strip() != "true":
                    raise RuntimeError(run("docker", "logs", gateway).stderr)
                result = run("docker", "exec", gateway, "cat", "/work/memory.json", check=False)
                return json.loads(result.stdout) if result.returncode == 0 else None

            beam = wait_for(probe, seconds=args.settle + 120)
            os_lines = run("docker", "exec", gateway, "sh", "-c", OS_MEMORY).stdout.splitlines()
            os_values = dict(line.split(":", 1) for line in os_lines)
            kib = {key: int(value.split()[0]) * 1024 for key, value in os_values.items() if "kB" in value}
            raw = {key: int(value) for key, value in os_values.items() if "kB" not in value}
            architecture = run("docker", "image", "inspect", "-f", "{{.Architecture}}", args.release_image)

            print(json.dumps({
                "image": args.release_image,
                "architecture": architecture.stdout.strip(),
                "erl_flags": args.erl_flags,
                "settle_s": args.settle,
                "beam_mib": {
                    state: {key: mib(beam[state][key]) for key in ["total", "processes", "binary", "ets", "code"]}
                    for state in ["settled", "collected"]
                },
                "rss_mib": mib(kib["VmRSS"]),
                "anonymous_mib": mib(kib["RssAnon"]),
                "file_mib": mib(kib["RssFile"]),
                "shared_mib": mib(kib["RssShmem"]),
                "cgroup_mib": {key: mib(value) for key, value in raw.items()},
            }, indent=2))
        finally:
            for name in reversed(containers):
                run("docker", "rm", "-f", name, check=False)
            run("docker", "network", "rm", prefix, check=False)


if __name__ == "__main__":
    main()
