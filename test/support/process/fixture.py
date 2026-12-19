import json
import os
import signal
import sys
import time

mode = sys.argv[1]
if "-o" in sys.argv:
    out = sys.argv[sys.argv.index("-o") + 1]
    if out != "-":
        with open(out, "wb") as output:
            output.write(b"partial STL")

def record(child=None):
    if path := os.environ.get("CLAY_TEST_PIDFILE"):
        with open(path, "w") as output:
            json.dump({"parent": os.getpid(), "child": child}, output)


if mode in ("fork", "parent_exit"):
    ready_read, ready_write = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(ready_read)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        os.write(ready_write, b"ready")
        os.close(ready_write)
        while True:
            time.sleep(1)
    os.close(ready_write)
    os.read(ready_read, 5)
    os.close(ready_read)
    record(pid)
    print(json.dumps({"event": "progress", "parent": os.getpid(), "child": pid}), flush=True)
    if mode == "parent_exit":
        sys.exit(0)
else:
    record()
    print(json.dumps({"event": "progress", "parent": os.getpid()}), flush=True)

if mode == "done":
    print(json.dumps({"event": "done", "value": "ok"}), flush=True)
elif mode == "error":
    print(json.dumps({"event": "error", "message": "bad input"}), flush=True)
    sys.exit(1)
elif mode == "long_line":
    while True:
        os.write(1, b"x" * 16384)
        time.sleep(0.005)
elif mode in ("flood", "lines"):
    while True:
        os.write(1, b"x" * 65535 + (b"\n" if mode == "lines" else b"x"))
elif mode == "chatty":
    while True:
        print('{"event":"progress"}', flush=True)
        time.sleep(0.01)
else:
    time.sleep(60)
