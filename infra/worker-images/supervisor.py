"""Protect the task watchdog from the unprivileged worker process tree."""

import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

NPROC = 512
FSIZE = 2 * 1024**3
WORK_BYTES = 5 * 1024**3
POLL_SECONDS = 1
STOP_SECONDS = 5


def visible_work_bytes():
    result = subprocess.run(
        ["du", "--summarize", "--block-size=1", "--one-file-system", "/work"],
        check=True,
        capture_output=True,
        text=True,
        timeout=5,
    )
    return int(result.stdout.split()[0])


def filesystem_bytes():
    filesystem = os.statvfs("/work")
    return (filesystem.f_blocks - filesystem.f_bfree) * filesystem.f_frsize


def work_bytes(baseline):
    return max(0, filesystem_bytes() - baseline)


def worker_threads():
    count = 0
    for directory in Path("/proc").iterdir():
        if not directory.name.isdecimal():
            continue
        try:
            fields = dict(
                line.split(":", 1)
                for line in (directory / "status").read_text().splitlines()
                if ":" in line
            )
            if int(fields["Uid"].split()[0]) == 10001:
                count += int(fields["Threads"])
        except FileNotFoundError:
            continue
        except ProcessLookupError:
            continue
    return count


def reap():
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
            if pid == 0:
                return False
        except ChildProcessError:
            return True


def stop_children():
    if reap():
        return
    # PID 1 is excluded from kill(-1); detached grandchildren are included.
    try:
        os.kill(-1, signal.SIGTERM)
    except ProcessLookupError:
        pass
    deadline = time.monotonic() + STOP_SECONDS
    while not reap() and time.monotonic() < deadline:
        time.sleep(0.05)
    try:
        os.kill(-1, signal.SIGKILL)
    except ProcessLookupError:
        pass
    while True:
        try:
            os.waitpid(-1, 0)
        except ChildProcessError:
            return


def main(command):
    if os.getpid() != 1 or os.getuid() != 0:
        print("clay-worker: requires root PID 1 in a private PID namespace", file=sys.stderr)
        return 1
    if not command:
        print("clay-worker: missing worker command", file=sys.stderr)
        return 1

    stopped = threading.Event()
    for number in (signal.SIGTERM, signal.SIGINT):
        signal.signal(number, lambda *_: stopped.set())

    worker = None
    try:
        address_space = int(Path("/etc/clay-worker-address-space").read_text())
        if address_space <= 0:
            raise ValueError("address-space policy must be a positive byte count")
        initial_work_bytes = visible_work_bytes()
        baseline = filesystem_bytes() - initial_work_bytes
        if initial_work_bytes > WORK_BYTES:
            print("clay-worker: /work exceeds 5 GiB", file=sys.stderr)
            return 1
        worker = subprocess.Popen(
            [
                "prlimit",
                f"--nproc={NPROC}:{NPROC}",
                f"--fsize={FSIZE}:{FSIZE}",
                f"--as={address_space}:{address_space}",
                "--core=0:0",
                "--",
                "setpriv",
                "--reuid=10001",
                "--regid=10001",
                "--clear-groups",
                "--bounding-set=-all",
                "--inh-caps=-all",
                "--ambient-caps=-all",
                "--no-new-privs",
                "/usr/local/bin/clay-worker-session",
                *command,
            ],
            start_new_session=True,
        )
        while worker.poll() is None:
            if stopped.is_set():
                return 0
            if work_bytes(baseline) > WORK_BYTES:
                print("clay-worker: /work exceeds 5 GiB", file=sys.stderr)
                return 1
            if worker_threads() >= NPROC:
                print("clay-worker: process limit reached", file=sys.stderr)
                return 1
            stopped.wait(POLL_SECONDS)
        return worker.returncode if worker.returncode >= 0 else 128 - worker.returncode
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"clay-worker: watchdog failed: {error}", file=sys.stderr)
        return 1
    finally:
        if worker is not None:
            stop_children()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
