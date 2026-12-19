#!/usr/bin/env python3
"""Exercise the packaged worker channel on a disposable local Docker network."""

import argparse
import base64
import json
import os
import subprocess
import tempfile
import time
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DATABASE = "prod_p18_runner_channel_on_the_gateway"
RELEASE = "/opt/clay/release/bin/clay"


def run(*args, check=True):
    result = subprocess.run(args, capture_output=True, text=True)
    if check and result.returncode:
        # Commands can contain the disposable bootstrap token. Do not print arguments.
        raise RuntimeError(result.stdout + result.stderr)
    return result


def wait_for(callback, seconds=180):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if result := callback():
            return result
        time.sleep(0.25)
    raise TimeoutError("Runner Docker verification timed out")


def certificates(path):
    path.chmod(0o755)
    run("openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "1",
        "-subj", "/CN=Clay runner fixture CA", "-addext", "basicConstraints=critical,CA:TRUE",
        "-keyout", str(path / "ca.key"), "-out", str(path / "ca.pem"))
    for name, host in [("db", "db"), ("gateway", "gateway.clay.internal")]:
        run("openssl", "req", "-new", "-nodes", "-newkey", "rsa:2048", "-subj", f"/CN={host}",
            "-keyout", str(path / f"{name}.key"), "-out", str(path / f"{name}.csr"))
        ext = path / f"{name}.ext"
        ext.write_text(f"subjectAltName=DNS:{host}\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n")
        run("openssl", "x509", "-req", "-in", str(path / f"{name}.csr"), "-CA", str(path / "ca.pem"),
            "-CAkey", str(path / "ca.key"), "-CAcreateserial", "-days", "1", "-extfile", str(ext),
            "-out", str(path / f"{name}.pem"))
        (path / f"{name}.key").chmod(0o644)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-image", default="clay-release:local")
    parser.add_argument("--worker-image", default="clay-worker:local")
    args = parser.parse_args()
    prefix = "clay-runner-check-" + uuid.uuid4().hex[:8]
    containers = []
    token = None
    report = {"database": DATABASE, "transport": "wss:444", "cloud_resources": 0}
    with tempfile.TemporaryDirectory(prefix=prefix) as tmp:
        tmp = Path(tmp)
        certs = tmp / "certs"
        certs.mkdir()
        certificates(certs)
        work = tmp / "work"
        work.mkdir(mode=0o777)
        work.chmod(0o777)

        def marker(name):
            try:
                return (work / name).read_text()
            except FileNotFoundError:
                return ""

        control_work = tmp / "control"
        control_work.mkdir(mode=0o777)
        control_work.chmod(0o777)
        signing_key = base64.b64encode(os.urandom(32)).decode()
        run("docker", "network", "create", "--internal", prefix)
        try:
            database = prefix + "-db"
            containers.append(database)
            run("docker", "run", "-d", "--name", database, "--network", prefix, "--network-alias", "db",
                "-v", f"{certs}:/certs:ro", "-e", "POSTGRES_PASSWORD=runner-local-only",
                "-e", f"POSTGRES_DB={DATABASE}", "postgres:17", "sh", "-ec",
                "mkdir -p /var/lib/postgresql/tls; cp /certs/db.* /var/lib/postgresql/tls/; "
                "chown -R postgres:postgres /var/lib/postgresql/tls; chmod 600 /var/lib/postgresql/tls/db.key; "
                "exec docker-entrypoint.sh postgres -c ssl=on "
                "-c ssl_cert_file=/var/lib/postgresql/tls/db.pem -c ssl_key_file=/var/lib/postgresql/tls/db.key")
            wait_for(lambda: run("docker", "exec", database, "pg_isready", "-h", "127.0.0.1", "-U", "postgres", "-d", DATABASE,
                                 check=False).returncode == 0)

            def sql(statement):
                return run("docker", "exec", database, "psql", "-U", "postgres", "-d", DATABASE,
                           "-v", "ON_ERROR_STOP=1", "-Atc", statement).stdout.strip()

            sql("CREATE ROLE clay_gateway LOGIN PASSWORD 'gateway-local-only' "
                "NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION; REVOKE ALL ON SCHEMA public FROM PUBLIC;")
            control_env = {
                "RELEASE_COOKIE": uuid.uuid4().hex,
                "DATABASE_URL": f"ecto://postgres:runner-local-only@db/{DATABASE}",
                "DATABASE_CA_CERT_FILE": "/certs/ca.pem", "SECRET_KEY_BASE": "fixture-only-" * 8,
                "CLAY_MAIL_FROM": "runner@clay.example", "PHX_HOST": "clay.example",
                "CLAY_SESSION_SIGNING_KEY": signing_key,
            }
            gateway_env = {
                "GATEWAY_DATABASE_URL": f"ecto://clay_gateway:gateway-local-only@db/{DATABASE}",
                "GATEWAY_DATABASE_CA_CERT_FILE": "/certs/ca.pem", "GATEWAY_SECRET_KEY_BASE": "fixture-only-" * 8,
                "GATEWAY_TLS_KEY_FILE": "/certs/gateway.key", "GATEWAY_TLS_CERT_FILE": "/certs/gateway.pem",
                "CLAY_SESSION_SIGNING_KEY": signing_key,
            }

            def options(role, env):
                values = {"CLAY_ROLE": role, "RELEASE_DISTRIBUTION": "none",
                          "ERL_FLAGS": "+JMsingle true +S 2:2", **env}
                if role == "worker":
                    privileges = ["--user", "0:0", "--cap-drop", "ALL"]
                    for cap in ["SETUID", "SETGID", "SETPCAP", "KILL", "DAC_OVERRIDE"]:
                        privileges += ["--cap-add", cap]
                    mounts = ["-v", f"{work}:/work"]
                elif role == "control":
                    privileges = ["--cap-drop", "ALL"]
                    mounts = ["-v", f"{control_work}:/work"]
                else:
                    privileges = ["--cap-drop", "ALL"]
                    mounts = ["--tmpfs", "/work:rw,uid=10001,gid=10001"]
                files = ["ca.pem", "gateway.pem", "gateway.key"] if role == "gateway" else ["ca.pem"]
                return ["--platform", "linux/amd64", "--network", prefix, "--read-only",
                        "--security-opt", "no-new-privileges", *privileges, *mounts,
                        *[item for f in files for item in ["-v", f"{certs / f}:/certs/{f}:ro"]],
                        *[item for k, v in values.items() for item in ["-e", f"{k}={v}"]]]

            run("docker", "run", "--rm", *options("control", control_env), args.release_image,
                RELEASE, "eval", "Clay.Release.migrate()")
            sql((ROOT / "priv/repo/gateway_role.sql").read_text())
            control, gateway, worker = [prefix + "-" + role for role in ["control", "gateway", "worker"]]

            def start(name, role, env, image, extra=(), command=()):
                containers.append(name)
                run("docker", "run", "-d", "--name", name, *options(role, env), *extra, image,
                    RELEASE, *command if command else ["start"])

            start(control, "control", control_env, args.release_image,
                  ["-v", f"{ROOT / 'infra/runner/acceptance/control.exs'}:/acceptance/control.exs:ro"],
                  ["eval", 'Code.eval_file("/acceptance/control.exs")'])
            start(gateway, "gateway", gateway_env, args.release_image,
                  ["--network-alias", "gateway.clay.internal"])

            def health(name, role):
                curl = ["curl", "--fail", "--silent", "--max-time", "10"]
                url = "http://127.0.0.1:4747/health"
                if role == "gateway":
                    curl += ["--cacert", "/certs/ca.pem", "--resolve", "gateway.clay.internal:444:127.0.0.1"]
                    url = "https://gateway.clay.internal:444/health"
                return run("docker", "exec", name, *curl, url, check=False).stdout == "ok"

            wait_for(lambda: health(control, "control") and health(gateway, "gateway"))

            def control_request(request):
                request_id = uuid.uuid4().hex
                (control_work / "request.tmp").write_text(json.dumps({"id": request_id, **request}))
                (control_work / "request.tmp").replace(control_work / "request.json")

                def response():
                    path = control_work / "reply.json"
                    if path.exists():
                        value = json.loads(path.read_text())
                        if value["id"] == request_id:
                            return value
                    return None

                return wait_for(response)["result"]

            session = control_request({"op": "create", "attrs": {
                "tenant_id": str(uuid.uuid4()), "project_id": str(uuid.uuid4()),
                "reservation_id": str(uuid.uuid4()), "task_arn": "local-runner-acceptance",
                "image_digest": "sha256:" + "a" * 64,
                "tool_profile": "design", "lease_expires_at":
                    (datetime.now(timezone.utc) + timedelta(hours=1)).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
            }})
            session_id = session["session_id"]
            token = session["environment"]["CLAY_BOOTSTRAP_TOKEN"]
            start(worker, "worker", session["environment"], args.worker_image,
                  ["-v", f"{ROOT / 'infra/runner/acceptance/worker.exs'}:/acceptance/worker.exs:ro"],
                  ["eval", 'Code.eval_file("/acceptance/worker.exs")'])
            wait_for(lambda: int(marker("ready_count") or "0") >= 1)
            assert control_request({"op": "command", "session_id": session_id,
                                    "kind": "turn", "payload": {"text": "local turn"}}) == 1
            wait_for(lambda: (work / "progress_ack").exists())
            assert (work / "nul_rejections").read_text() == "3"
            report["nul_payloads_rejected_before_sequence"] = 3
            wait_for(lambda: (control_work / "observed.json").exists()
                     and len(json.loads((control_work / "observed.json").read_text())) == 1)
            report["progress_ack_before_restart"] = 1
            print("Docker worker received turn and persisted its first acknowledged event.", flush=True)

            run("docker", "stop", "--time", "3", control)
            run("docker", "stop", "--time", "3", gateway)
            (work / "finish").touch()

            def pending_outbox():
                result = run("docker", "exec", worker, "cat", "/work/outbox.json", check=False)
                return (result.returncode == 0
                        and [event["seq"] for event in json.loads(result.stdout)["pending"]] == [2, 3, 4])

            wait_for(pending_outbox)
            report["offline_events_replayed"] = 3
            run("docker", "start", gateway)
            wait_for(lambda: int(marker("ready_count") or "0") >= 2)
            wait_for(lambda: marker("event_ack") == "4")
            report["turn_finished_while_control_stopped"] = True
            report["gateway_reconnects"] = int(marker("ready_count")) - 1
            run("docker", "start", control)
            wait_for(lambda: health(control, "control"))
            recovered = control_request({"op": "events", "session_id": session_id})
            assert [event["seq"] for event in recovered] == [1, 2, 3, 4], recovered
            assert [event["kind"] for event in recovered] == ["progress", "chat", "turn_completed", "command_ack"], recovered
            boundary_bytes = len(json.dumps(recovered[0]["payload"], separators=(",", ":")).encode())
            assert boundary_bytes == 65_536
            report["boundary_payload_bytes"] = boundary_bytes
            assert recovered[1]["payload"]["text"] == "local turn"
            report["acknowledged_events_recovered"] = len(recovered)
            print("Control restart recovered every acknowledged event. Gateway reconnect resumed the turn.", flush=True)

            for seq, kind, payload in [(2, "checkpoint", {"reason": "local-fixture"}), (3, "stop", {})]:
                assert control_request({"op": "command", "session_id": session_id,
                                        "kind": kind, "payload": payload}) == seq
            wait_for(lambda: marker("event_ack") == "8")
            final = control_request({"op": "events", "session_id": session_id})
            assert [event["seq"] for event in final] == list(range(1, 9)), final
            assert [event["kind"] for event in final[4:]] == ["checkpoint", "command_ack", "stopped", "command_ack"]
            assert sql(f"SELECT worker_command_ack FROM sessions WHERE id = '{session_id}'") == "3"
            for table in ["sessions", "users", "worker_events"]:
                result = run("docker", "exec", database, "psql", "-U", "postgres", "-d", DATABASE,
                             "-v", "ON_ERROR_STOP=1", "-c", f"SET ROLE clay_gateway; SELECT * FROM {table} LIMIT 0;", check=False)
                assert result.returncode != 0 and "permission denied" in result.stderr
            report.update({"events": len(final), "commands_acknowledged": 3, "restricted_gateway": True,
                           "result": "pass", "release_image": args.release_image, "worker_image": args.worker_image,
                           "verified_at": datetime.now(timezone.utc).isoformat(), "platform": "linux/amd64",
                           "image_ids": {image: run("docker", "image", "inspect", "-f", "{{.Id}}", image).stdout.strip()
                                         for image in [args.release_image, args.worker_image]}})
            output = ROOT / "tmp/runner"
            output.mkdir(parents=True, exist_ok=True)
            (output / "verification.json").write_text(json.dumps(report, indent=2) + "\n")
            print(json.dumps(report, indent=2))
        except Exception:
            for name in containers:
                logs = run("docker", "logs", "--tail", "40", name, check=False)
                # Redact fixture credentials even when application logs filter them.
                output = (logs.stdout + logs.stderr).replace(signing_key, "[redacted]")
                if token:
                    output = output.replace(token, "[redacted]")
                print(output)
            raise
        finally:
            for name in reversed(containers):
                run("docker", "rm", "-f", "-v", name, check=False)
            run("docker", "network", "rm", prefix, check=False)


if __name__ == "__main__":
    main()
