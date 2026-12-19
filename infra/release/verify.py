#!/usr/bin/env python3
"""Verify one release in control, gateway, design-worker and export-worker containers."""

import argparse
import hashlib
import json
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKER_RUNTIME = json.loads((ROOT / "infra/environment/worker-runtime.json").read_text())
DATABASE = "prod_p16_release_roles"
RELEASE = "/opt/clay/release/bin/clay"


def run(*args, check=True):
    result = subprocess.run(args, text=True, capture_output=True)
    if check and result.returncode:
        raise RuntimeError(result.stdout + result.stderr)
    return result


def wait_for(callback, seconds=120):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if result := callback():
            return result
        time.sleep(0.25)
    raise TimeoutError("Container readiness timed out")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-image", default="clay-release:local")
    parser.add_argument("--design-image", default="clay-worker-design:local")
    parser.add_argument("--export-image", default="clay-worker-export:local")
    parser.add_argument("--database", default=DATABASE)
    args = parser.parse_args()
    database_name = args.database
    runtime_cookie = "local_canary_" + uuid.uuid4().hex
    prefix = "clay-release-check-" + uuid.uuid4().hex[:8]
    containers = []
    report = {}
    baked_cookie = run("docker", "run", "--rm", "--network", "none", "--entrypoint", "cat",
                       args.release_image, "/opt/clay/release/releases/COOKIE").stdout.strip()
    assert baked_cookie != runtime_cookie
    for env in [[], ["-e", f"RELEASE_COOKIE={baked_cookie}"]]:
        result = run("docker", "run", "--rm", "--network", "none", *env,
                     args.release_image, RELEASE, "version", check=False)
        assert result.returncode != 0, "Control accepted a missing or baked cookie"
        assert "Control" in result.stderr
    with tempfile.TemporaryDirectory(prefix=prefix) as tmp:
        certs = Path(tmp)
        certs.chmod(0o755)
        run("openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048",
            "-days", "1", "-subj", "/CN=Clay release test CA", "-addext",
            "basicConstraints=critical,CA:TRUE", "-keyout", str(certs / "ca.key"),
            "-out", str(certs / "ca.pem"))
        for name, host in [("db", "db"), ("gateway", "gateway.clay.internal")]:
            run("openssl", "req", "-new", "-nodes", "-newkey", "rsa:2048",
                "-subj", f"/CN={host}", "-keyout", str(certs / f"{name}.key"),
                "-out", str(certs / f"{name}.csr"))
            extensions = certs / f"{name}.ext"
            extensions.write_text(f"subjectAltName=DNS:{host}\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n")
            run("openssl", "x509", "-req", "-in", str(certs / f"{name}.csr"),
                "-CA", str(certs / "ca.pem"), "-CAkey", str(certs / "ca.key"),
                "-CAcreateserial", "-days", "1", "-extfile", str(extensions),
                "-out", str(certs / f"{name}.pem"))
            # Disposable fixture keys must be readable by both container users.
            (certs / f"{name}.key").chmod(0o644)

        run("docker", "network", "create", "--internal", prefix)
        try:
            database = prefix + "-db"
            containers.append(database)
            run("docker", "run", "-d", "--name", database, "--network", prefix,
                "--network-alias", "db", "-v", f"{certs}:/certs:ro",
                "-e", "POSTGRES_PASSWORD=control-local-only", "-e", f"POSTGRES_DB={database_name}",
                "postgres:17", "sh", "-ec",
                "mkdir -p /var/lib/postgresql/tls; cp /certs/db.* /var/lib/postgresql/tls/; "
                "chown -R postgres:postgres /var/lib/postgresql/tls; "
                "chmod 600 /var/lib/postgresql/tls/db.key; "
                "exec docker-entrypoint.sh postgres -c ssl=on "
                "-c ssl_cert_file=/var/lib/postgresql/tls/db.pem "
                "-c ssl_key_file=/var/lib/postgresql/tls/db.key")
            wait_for(lambda: run("docker", "exec", database, "pg_isready", "-U", "postgres",
                                 "-h", "127.0.0.1", "-d", database_name, check=False).returncode == 0)
            run("docker", "exec", database, "psql", "-U", "postgres", "-d", database_name,
                "-v", "ON_ERROR_STOP=1", "-c",
                "CREATE ROLE clay_gateway LOGIN PASSWORD 'gateway-local-only' "
                "NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION; "
                "REVOKE ALL ON SCHEMA public FROM PUBLIC; "
                "GRANT USAGE ON SCHEMA public TO clay_gateway;")

            control_env = {
                "DATABASE_URL": f"ecto://postgres:control-local-only@db/{database_name}",
                "RELEASE_COOKIE": runtime_cookie,
                "DATABASE_CA_CERT_FILE": "/certs/ca.pem",
                "SECRET_KEY_BASE": "local-only-" * 8,
                "CLAY_MAIL_FROM": "test@clay.example",
                "PHX_HOST": "clay.example",
            }
            gateway_env = {
                "GATEWAY_DATABASE_URL": f"ecto://clay_gateway:gateway-local-only@db/{database_name}",
                "GATEWAY_DATABASE_CA_CERT_FILE": "/certs/ca.pem",
                "GATEWAY_SECRET_KEY_BASE": "gateway-local-only-" * 4,
                "GATEWAY_TLS_KEY_FILE": "/certs/gateway.key",
                "GATEWAY_TLS_CERT_FILE": "/certs/gateway.pem",
                "GATEWAY_TLS_CA_CERT_FILE": "/certs/ca.pem",
                "GATEWAY_ORG_TPM_LIMIT": "1000000",
                "GATEWAY_TPM_BUDGET": "500000",
            }

            def options(role, env):
                values = {"CLAY_ROLE": role, "ERL_FLAGS": "+JMsingle true +S 2:2", **env}
                if role != "control":
                    values.update(RELEASE_DISTRIBUTION="name", RELEASE_COOKIE=runtime_cookie)
                files = ["ca.pem"] if role == "control" else ["ca.pem", "gateway.pem", "gateway.key"] if role == "gateway" else []
                privileges = (
                    ["--user", WORKER_RUNTIME["user"],
                     *[item for cap in WORKER_RUNTIME["linuxParameters"]["capabilities"]["drop"]
                       for item in ["--cap-drop", cap]]]
                    if role == "worker" else ["--cap-drop", "ALL"]
                )
                return ["--platform", "linux/amd64", "--network", prefix,
                        "--read-only", *privileges, "--security-opt", "no-new-privileges",
                        "--tmpfs", "/work:rw,uid=10001,gid=10001",
                        *[item for name in files for item in ["-v", f"{certs / name}:/certs/{name}:ro"]],
                        "-v", f"{ROOT / 'infra/release/acceptance/boot.exs'}:/acceptance/boot.exs:ro",
                        *[item for key, value in values.items() for item in ["-e", f"{key}={value}"]]]

            run("docker", "run", "--rm", *options("control", control_env),
                args.release_image, RELEASE, "eval", "Clay.Release.migrate()")

            run("docker", "run", "--rm", *options("control", control_env),
                args.release_image, RELEASE, "eval", "Clay.Release.install_gateway_role()")

            for label, role, image, env in [
                ("control", "control", args.release_image, control_env),
                ("gateway", "gateway", args.release_image, gateway_env),
                ("design", "worker", args.design_image, {}),
                ("export", "worker", args.export_image, {}),
            ]:
                name = prefix + "-" + label
                containers.append(name)
                boot = (
                    "-eval 'spawn(fun F() -> "
                    "case lists:keymember(clay, 1, application:which_applications()) of "
                    'true -> apply(list_to_atom("Elixir.Code"), eval_file, [<<"/acceptance/boot.exs">>]); '
                    "false -> receive after 50 -> F() end end end).'"
                )
                run("docker", "run", "-d", "--name", name, *options(role, env),
                    "-e", f"ERL_AFLAGS={boot}", image, RELEASE, "start")

                def boot_report():
                    state = run("docker", "inspect", "-f", "{{.State.Running}}", name).stdout.strip()
                    if state != "true":
                        raise RuntimeError(run("docker", "logs", name).stdout + run("docker", "logs", name).stderr)
                    result = run("docker", "exec", name, "cat", "/work/boot.json", check=False)
                    return json.loads(result.stdout) if result.returncode == 0 else None

                report[label] = wait_for(boot_report)
                sockets = run("docker", "exec", name, "cat", "/proc/net/tcp", "/proc/net/tcp6").stdout
                listeners = []
                for line in sockets.splitlines():
                    fields = line.split()
                    if len(fields) > 3 and fields[3] == "0A":
                        address, port = fields[1].split(":")
                        # Docker's embedded DNS belongs to the network, not the release.
                        if address != "0B00007F":
                            listeners.append({"address": address, "port": int(port, 16)})
                report[label]["listeners"] = listeners
                if role == "control":
                    assert report[label]["distributed"]
                    assert report[label]["runtime_cookie_sha256"] == hashlib.sha256(runtime_cookie.encode()).hexdigest()
                    assert any(item["port"] == 4369 for item in listeners)
                    assert all(item["address"] in ["0100007F", "00000000000000000000000001000000"] for item in listeners), listeners
                    rpc = run("docker", "exec", name, RELEASE, "rpc", 'IO.puts("CONTROL_RPC_OK")')
                    assert "CONTROL_RPC_OK" in rpc.stdout
                    report[label]["local_rpc"] = True
                else:
                    assert not report[label]["distributed"]
                    assert report[label]["distribution"] == "none"
                    assert report[label]["runtime_cookie_sha256"] != hashlib.sha256(runtime_cookie.encode()).hexdigest()
                    if role == "gateway":
                        assert [item["port"] for item in listeners] == [444], listeners
                    else:
                        assert not listeners, listeners
                assert report[label]["baked_cookie_sha256"] != hashlib.sha256(runtime_cookie.encode()).hexdigest()
                if role in ["control", "gateway"]:
                    url = "http://127.0.0.1:4747/health" if role == "control" else "https://gateway.clay.internal:444/health"
                    curl = ["curl", "--fail", "--silent", "--max-time", "3"]
                    if role == "gateway":
                        curl += ["--cacert", "/certs/ca.pem", "--resolve", "gateway.clay.internal:444:127.0.0.1"]
                    wait_for(lambda: run("docker", "exec", name, *curl, url, check=False).stdout == "ok")
                    report[label]["health"] = 200
                    run("docker", "exec", name, "/usr/local/bin/clay-healthcheck")
                    if role == "control":
                        status = run("docker", "exec", name, "curl", "--silent", "-o", "/dev/null",
                                     "-w", "%{http_code}", "-H", "Host: clay.example", "http://127.0.0.1:4747/").stdout
                        assert status == "301", status
                    else:
                        status = run("docker", "exec", name, "curl", "--silent", "--max-time", "3", "--cacert", "/certs/ca.pem",
                                     "--resolve", "gateway.clay.internal:444:127.0.0.1",
                                     "-o", "/dev/null", "-w", "%{http_code}",
                                     "https://gateway.clay.internal:444/users/log-in", check=False).stdout
                        assert status == "404", status
                print(f"{label}: release boot verified", flush=True)

            assert len({value["application_sha256"] for value in report.values()}) == 1
            assert len({value["release_sha256"] for value in report.values()}) == 1
            output = ROOT / "tmp/release-roles"
            output.mkdir(parents=True, exist_ok=True)
            (output / "verification.json").write_text(json.dumps(report, indent=2) + "\n")
            print("All roles use the same release. Distribution, cookies, TLS, health and gateway denial checks passed.")
        finally:
            for name in reversed(containers):
                run("docker", "rm", "-f", name, check=False)
            run("docker", "network", "rm", prefix, check=False)


if __name__ == "__main__":
    main()
