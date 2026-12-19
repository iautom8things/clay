import errno
import json
import mmap
import os
import resource
import signal
import sys
from pathlib import Path


def address_space():
    return 2 * 1024**4


def probe():
    assert os.getuid() == os.getgid() == 10001
    assert os.getgroups() == []
    assert os.stat("/work").st_uid == os.stat("/work").st_gid == 10001
    expected = {
        resource.RLIMIT_NPROC: 512,
        resource.RLIMIT_FSIZE: 2 * 1024**3,
        resource.RLIMIT_AS: address_space(),
        resource.RLIMIT_CORE: 0,
    }
    for number, value in expected.items():
        assert resource.getrlimit(number) == (value, value)
        try:
            resource.setrlimit(number, (value + 1, value + 1))
        except ValueError:
            pass
        else:
            raise AssertionError("worker raised a hard limit")
    status = dict(
        line.split(":", 1)
        for line in open("/proc/self/status")
        if ":" in line
    )
    for field in ["CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"]:
        assert int(status[field], 16) == 0, field
    assert int(status["NoNewPrivs"]) == 1
    supervisor = dict(
        line.split(":", 1)
        for line in open("/proc/1/status")
        if ":" in line
    )
    for field in ["CapPrm", "CapEff", "CapBnd"]:
        assert int(supervisor[field], 16) == 0x1E2, field
    try:
        os.kill(1, signal.SIGTERM)
    except PermissionError:
        pass
    else:
        raise AssertionError("worker signaled the supervisor")
    assert Path("/sys/fs/cgroup/memory.max").read_text().strip() == str(4 * 1024**3)
    for path in [
        "/usr/local/lib/clay-worker-supervisor.py", "/opt/clay/release",
        "/etc/clay-worker-address-space",
    ]:
        assert not os.access(path, os.W_OK), path
    print(json.dumps({"uid": os.getuid(), "limits": "verified", "caps": 0}), flush=True)


def fork_bomb():
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    for _ in range(600):
        try:
            pid = os.fork()
        except OSError as error:
            assert error.errno == errno.EAGAIN, error
            print("fork refused at NPROC", flush=True)
            signal.pause()
            return
        if pid == 0:
            os.setsid()
            signal.pause()
            os._exit(0)
    raise AssertionError("fork limit did not stop the fixture")


def disk_fill():
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    os.mkdir("/work/hidden", 0o700)
    for number in range(3):
        with open(f"/work/hidden/fill-{number}", "wb") as output:
            os.posix_fallocate(output.fileno(), 0, 1800 * 1024**2)
    os.chmod("/work/hidden", 0)
    print("allocated more than 5 GiB", flush=True)
    signal.pause()


def file_limit():
    signal.signal(signal.SIGXFSZ, signal.SIG_DFL)
    with open("/work/oversize", "wb") as output:
        os.ftruncate(output.fileno(), 2 * 1024**3 + 1)
    raise AssertionError("file size limit did not stop the fixture")


def deleted_disk_fill(mapped=False):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    held = []
    for number in range(3):
        path = f"/work/deleted-{number}"
        output = open(path, "wb+")
        os.unlink(path)
        os.posix_fallocate(output.fileno(), 0, 1800 * 1024**2)
        if mapped:
            held.append(mmap.mmap(output.fileno(), 4096))
            output.close()
        else:
            held.append(output)
    print("allocated more than 5 GiB in deleted files", flush=True)
    signal.pause()


def disk_churn():
    for number in range(12):
        path = f"/work/released-{number}"
        with open(path, "wb") as output:
            os.unlink(path)
            os.posix_fallocate(output.fileno(), 0, 512 * 1024**2)
    print("released more than 5 GiB over time", flush=True)


def address_limit():
    try:
        mmap.mmap(-1, address_space() + 1)
    except OSError as error:
        assert error.errno == errno.ENOMEM
        print("address space allocation refused", flush=True)
    else:
        raise AssertionError("address space limit did not stop the allocation")


def command_limit():
    """Clay's commands keep 3.5 GiB in design; the release keeps the image's 2 TiB."""
    os.execv(
        "/opt/clay/release/bin/clay",
        [
            "clay",
            "eval",
            'code = "import resource; print(resource.getrlimit(resource.RLIMIT_AS)[0])"; '
            '{own, 0} = Clay.Process.cmd("python3", ["-c", code]); '
            '{codex, 0} = Clay.Process.cmd("python3", ["-c", code], address_space: :infinity); '
            '{_, status} = Clay.Process.cmd("python3", ["-c", "bytearray(4 * 1024 ** 3)"]); '
            'IO.puts(Jason.encode!(%{command: String.trim(own), infinity: String.trim(codex), '
            'allocation: status}))',
        ],
    )


def linger():
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if os.fork() == 0:
        os.setsid()
        signal.pause()
        os._exit(0)
    print("detached child started", flush=True)


def unreadable():
    os.mkdir("/work/hidden", 0)
    print("unreadable directory created", flush=True)


def release():
    os.execv(
        "/opt/clay/release/bin/clay",
        [
            "clay",
            "eval",
            '{:ok, _} = Application.ensure_all_started(:clay); '
            'unless Process.whereis(Clay.AgentSup), do: raise("worker did not start"); '
            'IO.puts("worker release booted"); '
            'if Process.whereis(Clay.Repo), do: raise("worker started Repo")',
        ],
    )


def pdf_exports():
    probe()
    os.execv(
        "/opt/clay/release/bin/clay",
        ["clay", "eval", 'Code.eval_file("/fixtures/pdf_fixture.exs")'],
    )


if __name__ == "__main__":
    {
        "probe": probe,
        "fork-bomb": fork_bomb,
        "disk-fill": disk_fill,
        "deleted-disk-fill": deleted_disk_fill,
        "mapped-disk-fill": lambda: deleted_disk_fill(mapped=True),
        "disk-churn": disk_churn,
        "file-limit": file_limit,
        "address-limit": address_limit,
        "command-limit": command_limit,
        "linger": linger,
        "unreadable": unreadable,
        "release": release,
        "pdf-exports": pdf_exports,
    }[sys.argv[1]]()
