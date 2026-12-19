"""Own a command's session until its entire process group has stopped."""
import ctypes
import functools
import os
import resource
import select
import selectors
import signal
import subprocess
import sys
import time


IMAGE_MAGIC = (b"iVBORw0KGgo", b"/9j/", b"UklGR")
MAX_IMAGE_BYTES = 16 * 1024 * 1024
MIN_RAW_CAP = 2 * 1024 * 1024 * 1024


class AgentOutputGuard:
    """Count runaway stdout bytes while letting inline base64 images pass."""

    def __init__(self, limit, max_image_bytes=MAX_IMAGE_BYTES):
        self.limit = limit
        self.max_image_bytes = max_image_bytes
        self.raw_cap = max(limit * 32, MIN_RAW_CAP)
        self.counted = 0
        self.raw = 0
        self.in_image = False
        self.image_bytes = 0
        self.tail = b""
        self.buf = b""

    def _add_counted(self, chunk):
        n = len(chunk)
        if not n:
            return
        self.counted += n
        if n >= 256:
            self.tail = chunk[-256:]
        else:
            combined = self.tail + chunk
            self.tail = combined[-256:]

    def _add_image_span(self, span):
        if span <= 0:
            return
        before = self.image_bytes
        self.image_bytes += span
        if self.image_bytes > self.max_image_bytes:
            overflow = self.image_bytes - max(before, self.max_image_bytes)
            if overflow > 0:
                self.counted += overflow

    def feed(self, data):
        self.raw += len(data)
        view = data
        pos = 0
        while pos < len(view) or (not self.in_image and self.buf):
            if self.in_image:
                q = view.find(b'"', pos)
                nl = view.find(b"\n", pos)
                if nl != -1 and (q == -1 or nl < q):
                    self._add_counted(view[pos : nl + 1])
                    self.in_image = False
                    self.image_bytes = 0
                    pos = nl + 1
                elif q != -1:
                    self._add_image_span(q - pos)
                    self._add_counted(b'"')
                    self.in_image = False
                    self.image_bytes = 0
                    pos = q + 1
                else:
                    self._add_image_span(len(view) - pos)
                    pos = len(view)
                continue

            if self.buf:
                view = self.buf + view[pos:]
                self.buf = b""
                pos = 0

            if pos >= len(view):
                break

            i1 = view.find(b'"data":', pos)
            i2 = view.find(b"data:image/", pos)
            if i1 == -1 and i2 == -1:
                keep = min(32, len(view) - pos)
                flush_end = len(view) - keep
                self._add_counted(view[pos:flush_end])
                self.buf = view[flush_end:]
                break

            if i2 != -1 and (i1 == -1 or i2 < i1):
                self._add_counted(view[pos:i2])
                b64 = view.find(b";base64,", i2, i2 + 48)
                if b64 != -1:
                    self._add_counted(view[i2 : b64 + 8])
                    self.in_image = True
                    self.image_bytes = 0
                    pos = b64 + 8
                elif len(view) - i2 < 48:
                    self.buf = view[i2:]
                    break
                else:
                    self._add_counted(view[i2 : i2 + 11])
                    pos = i2 + 11
            else:
                self._add_counted(view[pos:i1])
                after = i1 + 7
                ws_limit = min(len(view), after + 8)
                while after < ws_limit and view[after : after + 1] in (b" ", b"\t"):
                    after += 1
                # Wait for up to 16 bytes after the opening quote so magic headers
                # work across chunk boundaries too.
                if after >= len(view) or (
                    view[after : after + 1] == b'"' and len(view) - (after + 1) < 16
                ):
                    self.buf = view[i1:]
                    break
                if view[after : after + 1] == b'"':
                    ctx = self.tail.rsplit(b"\n", 1)[-1]
                    prefix = view[after + 1 : after + 17]
                    is_img = (b'"image' in ctx) or any(prefix.startswith(m) for m in IMAGE_MAGIC)
                    if is_img:
                        self._add_counted(view[i1 : after + 1])
                        self.in_image = True
                        self.image_bytes = 0
                        pos = after + 1
                    else:
                        self._add_counted(view[i1 : after + 1])
                        pos = after + 1
                else:
                    self._add_counted(view[i1:after])
                    pos = after

        return self.exceeded()

    def exceeded(self):
        return (self.counted + len(self.buf)) > self.limit or self.raw > self.raw_cap


def main():
    timeout_ms, grace_ms, limit, stderr_path, address_space, *argv = sys.argv[1:]
    stdin_control = False
    agent_stream = False
    while argv and argv[0] in ("--stdin-eof", "--agent-stream"):
        flag = argv.pop(0)
        if flag == "--stdin-eof":
            stdin_control = True
        elif flag == "--agent-stream":
            agent_stream = True
    deadline = time.monotonic() + int(timeout_ms) / 1000
    grace = int(grace_ms) / 1000
    limit = int(limit)
    guard = AgentOutputGuard(limit) if agent_stream else None
    stopped = None

    def stop(_signal, _frame):
        nonlocal stopped
        stopped = _signal

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    stderr = open(stderr_path, "ab", buffering=0) if stderr_path else subprocess.STDOUT
    if sys.platform.startswith("linux"):
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.prctl(36, 1, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "cannot become a child subreaper")
    # The command's own virtual-memory cap; this supervisor keeps the larger one.
    cap = functools.partial(resource.setrlimit, resource.RLIMIT_AS,
                            (int(address_space), int(address_space))) if address_space else None
    child = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=stderr, start_new_session=True, preexec_fn=cap)
    selector = selectors.DefaultSelector()
    for fd, label in [(0, "input"), (child.stdout.fileno(), "output")]:
        os.set_blocking(fd, False)
        selector.register(fd, selectors.EVENT_READ, label)
    os.set_blocking(1, False)
    os.set_blocking(child.stdin.fileno(), False)
    pending_input = bytearray()
    input_eof = False
    child_input_closed = False
    pending_output = bytearray()
    total = 0
    result = None
    cleanup_at = None
    interrupting = False
    output_open = True

    def signal_group(sig):
        try:
            os.killpg(child.pid, sig)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            # Darwin also returns EPERM for a group containing only zombies.
            if sys.platform == "darwin":
                return False
            raise

    def begin_cleanup(status):
        nonlocal cleanup_at, result
        if status == 125:
            result = status
        if cleanup_at is None:
            result = status
            cleanup_at = time.monotonic() + grace
            signal_group(signal.SIGTERM)

    try:
        while True:
            now = time.monotonic()
            if stopped == signal.SIGINT and cleanup_at is None:
                result = 143
                interrupting = True
                cleanup_at = now + grace
                signal_group(signal.SIGINT)
            elif stopped == signal.SIGTERM:
                begin_cleanup(143)
            if now >= deadline:
                begin_cleanup(124)
            status = child.poll()
            if status is not None:
                begin_cleanup(status if status >= 0 else 128 - status)
            if cleanup_at is not None:
                group_exists = signal_group(0)
                if now >= cleanup_at and interrupting and group_exists:
                    signal_group(signal.SIGTERM)
                    interrupting = False
                    cleanup_at = now + grace
                elif now >= cleanup_at:
                    if group_exists:
                        signal_group(signal.SIGKILL)
                    child.wait()
                    # Drain only bounded output after the group has been killed.
                    while output_open:
                        try:
                            data = os.read(child.stdout.fileno(), 65536)
                        except BlockingIOError:
                            break
                        if not data:
                            output_open = False
                            break
                        if guard is not None:
                            over = guard.feed(data)
                        else:
                            total += len(data)
                            over = total > limit
                        if over:
                            result = 125
                            break
                        if result != 125:
                            pending_output.extend(data)
                    break
                if not group_exists and not output_open and not pending_output:
                    break
            if pending_input and cleanup_at is None:
                try:
                    count = os.write(child.stdin.fileno(), pending_input)
                    del pending_input[:count]
                except BlockingIOError:
                    pass
                except BrokenPipeError:
                    pending_input.clear()
            if input_eof and not pending_input and not child_input_closed:
                child.stdin.close()
                child_input_closed = True
            if pending_output:
                try:
                    count = os.write(1, pending_output)
                    del pending_output[:count]
                except BlockingIOError:
                    pass
                except BrokenPipeError:
                    pending_output.clear()
                    begin_cleanup(143)
            for key, _ in selector.select(0.01):
                try:
                    data = os.read(key.fd, 65536)
                except BlockingIOError:
                    continue
                if not data:
                    selector.unregister(key.fd)
                    if key.data == "input":
                        begin_cleanup(143)
                    else:
                        output_open = False
                elif key.data == "input":
                    if stdin_control and b"\0" in data:
                        data = data.split(b"\0", 1)[0]
                        input_eof = True
                    if not child_input_closed:
                        pending_input.extend(data)
                    if len(pending_input) > 1048576:
                        begin_cleanup(125)
                else:
                    if guard is not None:
                        over = guard.feed(data)
                    else:
                        total += len(data)
                        over = total > limit
                    if over:
                        begin_cleanup(125)
                    elif result != 125:
                        pending_output.extend(data)
        # The group is gone, so the flush postpones nothing. It keeps up with an
        # owner that is still reading, however slowly, and gives up on one that
        # has read nothing for the grace.
        flush_deadline = time.monotonic() + grace
        while pending_output:
            try:
                count = os.write(1, pending_output)
                del pending_output[:count]
                flush_deadline = time.monotonic() + grace
            except BlockingIOError:
                left = flush_deadline - time.monotonic()
                if left <= 0 or not select.select([], [1], [], left)[1]:
                    if result == 0:
                        result = 125
                    break
            except BrokenPipeError:
                break
        return result or 0
    finally:
        if cleanup_at is None:
            signal_group(signal.SIGTERM)
            time.sleep(grace)
        signal_group(signal.SIGKILL)
        child.wait()
        if sys.platform.startswith("linux"):
            reap_deadline = time.monotonic() + 1
            while time.monotonic() < reap_deadline:
                try:
                    pid, _ = os.waitpid(-1, os.WNOHANG)
                except ChildProcessError:
                    break
                if pid == 0:
                    time.sleep(0.01)
        selector.close()
        if stderr_path:
            stderr.close()


if __name__ == "__main__":
    sys.exit(main())
