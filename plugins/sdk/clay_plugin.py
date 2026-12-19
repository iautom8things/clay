"""Clay plugin SDK (docs/PLUGINS.md, "The Python SDK").

Standard library only, so a plugin in any uv environment can import it: the
host puts this directory on PYTHONPATH.

    import clay_plugin as cp

    def main(req):
        stl = req["inputs"]["object"]["stl"]
        cp.progress("Subdividing", 0.2)
        out = cp.out_path(req, "lid.stl")
        ...
        return {"summary": "Knurled the lid, 0.6 mm deep.",
                "outputs": [{"name": "mesh", "type": "mesh", "file": "lid.stl"}]}

    if __name__ == "__main__":
        cp.run(main)

Run a plugin the way the host does, without Clay:

    python plugins/sdk/clay_plugin.py run plugins/texture \
        --object object=/path/lid.stl --params '{"pattern": "knurl"}' --out /tmp/out
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import traceback

API_VERSION = 1

EXIT_OK = 0
EXIT_USER_ERROR = 1
EXIT_BAD_REQUEST = 2
EXIT_CRASH = 3


class UserError(Exception):
    """A failure the user can act on. Its message goes to the agent verbatim."""


_request: dict | None = None
_finished = False


def _emit(event: str, **fields) -> None:
    sys.stdout.write(json.dumps({"event": event, **fields}, default=_default) + "\n")
    sys.stdout.flush()


def _default(o):
    if hasattr(o, "tolist"):
        return o.tolist()
    if hasattr(o, "item"):
        return o.item()
    return str(o)


def request() -> dict:
    """The run's request: one line of JSON on stdin, read once. Emits the `start` event.

    The host keeps stdin open (an Erlang port can't close it alone), so read one
    line, never to EOF.
    """
    global _request
    if _request is None:
        try:
            _request = json.loads(sys.stdin.readline())
        except json.JSONDecodeError as e:
            _emit("error", message=f"The plugin got a request it can't read: {e}.")
            sys.exit(EXIT_BAD_REQUEST)
        if _request.get("api_version") != API_VERSION:
            _emit(
                "error",
                message=f"The plugin speaks api_version {API_VERSION}, the request is {_request.get('api_version')}.",
            )
            sys.exit(EXIT_BAD_REQUEST)
        _emit("start", pid=os.getpid())
    return _request


def progress(stage: str, fraction: float | None = None) -> None:
    """A stage name the phone shows, and how far along the whole run is (0 to 1)."""
    fields = {"stage": stage}
    if fraction is not None:
        fields["fraction"] = round(max(0.0, min(1.0, float(fraction))), 3)
    _emit("progress", **fields)


def log(message: str) -> None:
    """A line for the run's log (kept in the run folder, never shown to the user)."""
    _emit("log", message=str(message))


def out_path(req: dict, filename: str) -> str:
    """Absolute path for an output file. Outputs name files relative to out_dir."""
    if os.sep in filename or filename.startswith("."):
        raise ValueError(f"output file names are plain names: {filename!r}")
    return os.path.join(req["out_dir"], filename)


def result(summary: str, outputs=(), warnings=(), **fields) -> None:
    """Emits the one result event. `fields` may carry data, place, extras, fit, preview."""
    global _finished
    if _finished:
        raise RuntimeError("result() or error() was already called")
    _finished = True
    _emit("result", summary=summary, outputs=list(outputs), warnings=list(warnings), **fields)


def error(message: str, detail: str | None = None) -> None:
    """Emits the one error event: `message` is a plain sentence for the user."""
    global _finished
    if _finished:
        raise RuntimeError("result() or error() was already called")
    _finished = True
    _emit("error", message=message, **({"detail": detail} if detail else {}))


def run(main) -> None:
    """Calls `main(request)`; a returned dict becomes the result. Exits with the contract's code."""
    req = request()
    try:
        out = main(req)
        if not _finished:
            if not isinstance(out, dict) or "summary" not in out:
                raise RuntimeError("main() must return a dict with a summary, or call result()")
            result(**out)
    except UserError as e:
        if not _finished:
            error(str(e))
        sys.exit(EXIT_USER_ERROR)
    except Exception as e:  # noqa: BLE001 - the host gets every crash as an error event
        if not _finished:
            name = req.get("plugin", {}).get("id", "plugin")
            error(f"{name} failed: {type(e).__name__}: {e}", detail=traceback.format_exc())
        sys.exit(EXIT_CRASH)
    sys.exit(EXIT_OK)


# --- Dev runner: builds a request like the host's and runs a plugin -----------------

_PRINTERS = {
    "x1c": {"id": "x1c", "title": "Bambu Lab X1C", "bed": [256, 256, 250], "usable": [244, 244, 250]},
    "a1mini": {"id": "a1mini", "title": "Bambu Lab A1 mini", "bed": [180, 180, 180], "usable": [168, 168, 180]},
}
_FIT = {"press": 0.05, "slip": 0.2, "free": 0.4, "hole": 0.0, "slop": 0.15, "source": "default"}


def _stl_bbox(path: str):
    with open(path, "rb") as f:
        data = f.read()
    pts = []
    if len(data) >= 84 and 84 + 50 * struct.unpack_from("<I", data, 80)[0] == len(data):
        n = struct.unpack_from("<I", data, 80)[0]
        for i in range(n):
            base = 84 + 50 * i + 12
            for k in range(3):
                pts.append(struct.unpack_from("<3f", data, base + 12 * k))
        tris = n
    else:
        for line in data.decode("ascii", "replace").splitlines():
            parts = line.split()
            if parts[:1] == ["vertex"]:
                pts.append(tuple(float(v) for v in parts[1:4]))
        tris = len(pts) // 3
    if not pts:
        return None, 0
    lo = [min(p[i] for p in pts) for i in range(3)]
    hi = [max(p[i] for p in pts) for i in range(3)]
    return {"min": lo, "max": hi, "size": [hi[i] - lo[i] for i in range(3)]}, tris


def _sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _defaults(schema: dict) -> dict:
    return {k: v["default"] for k, v in (schema or {}).get("properties", {}).items() if "default" in v}


def _command(plugin_dir: str, manifest: dict, repo: str) -> list[str]:
    rt = manifest.get("runtime", {})
    entry = os.path.join(plugin_dir, rt.get("entry", "main.py"))
    uv = shutil.which("uv") or os.path.expanduser("~/.local/bin/uv")
    env = rt.get("env", "clay-py")
    if env == "clay-py":
        return [uv, "run", "--quiet", "--frozen", "--project", os.path.join(repo, "py"), "python", entry]
    if env == "own":
        return [uv, "run", "--quiet", "--frozen", "--project", plugin_dir, "python", entry]
    return [entry]


def _dev_run(argv: list[str]) -> int:
    import argparse

    p = argparse.ArgumentParser(prog="clay_plugin.py run")
    p.add_argument("plugin_dir")
    p.add_argument("--object", action="append", default=[], help="slot=path.stl (an object input)")
    p.add_argument("--input", action="append", default=[], help="slot=path (an image or file input)")
    p.add_argument("--params", default="{}")
    p.add_argument("--out", help="output dir (default: a fresh temp dir)")
    p.add_argument("--mode", default="run", choices=["run", "plan"])
    p.add_argument("--printer", default="x1c", choices=sorted(_PRINTERS))
    a = p.parse_args(argv)

    plugin_dir = os.path.abspath(a.plugin_dir)
    repo = os.path.dirname(os.path.dirname(plugin_dir))
    with open(os.path.join(plugin_dir, "manifest.json")) as f:
        manifest = json.load(f)

    run_dir = os.path.abspath(a.out) if a.out else tempfile.mkdtemp(prefix=f"clay_{manifest['id']}_")
    out_dir, work_dir = os.path.join(run_dir, "out"), os.path.join(run_dir, "work")
    os.makedirs(out_dir, exist_ok=True)
    os.makedirs(work_dir, exist_ok=True)

    inputs = {}
    for spec in a.object:
        slot, path = spec.split("=", 1)
        path = os.path.abspath(path)
        bbox, tris = _stl_bbox(path)
        obj_id = os.path.splitext(os.path.basename(path))[0]
        inputs[slot] = {
            "id": obj_id, "name": obj_id, "role": "part", "stl": path, "sha256": _sha256(path),
            "bbox": bbox, "triangles": tris, "matrix": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
            "source": {"type": "mesh", "file": path}, "print": {}, "material": "pla",
            "hardware": [], "volumes": [], "joints": [],
        }
    for spec in a.input:
        slot, path = spec.split("=", 1)
        inputs[slot] = {"path": os.path.abspath(path), "sha256": _sha256(path)}

    lib_paths = []
    plugins_root = os.path.dirname(plugin_dir)
    for name in sorted(os.listdir(plugins_root)):
        mf = os.path.join(plugins_root, name, "manifest.json")
        if os.path.isfile(mf):
            with open(mf) as f:
                m = json.load(f)
            if m.get("kind") == "library":
                lib_paths += [os.path.join(plugins_root, name, d) for d in m.get("library", {}).get("paths", [])]

    params = {**_defaults(manifest.get("params")), **json.loads(a.params)}
    req = {
        "api_version": API_VERSION,
        "plugin": {"id": manifest["id"], "version": manifest.get("version"), "dir": plugin_dir},
        "run_id": time.strftime("%Y%m%d-%H%M%S") + f"-{manifest['id']}-dev",
        "mode": a.mode,
        "project": {"dir": run_dir, "slug": "dev", "title": "Dev run"},
        "inputs": inputs,
        "params": params,
        "out_dir": out_dir,
        "work_dir": work_dir,
        "context": {
            "printer": _PRINTERS[a.printer],
            "printers": _PRINTERS,
            "fit": dict(_FIT),
            "catalog": os.path.join(repo, "priv", "hardware", "index.json"),
            "openscad": shutil.which("openscad"),
            "openscadpath": os.pathsep.join(lib_paths),
            "clay_py": os.path.join(repo, "py"),
        },
        "limits": {
            "timeout_s": manifest.get("runtime", {}).get("timeout_s", 120),
            "max_triangles": manifest.get("limits", {}).get("max_triangles", 1_000_000),
        },
    }
    with open(os.path.join(run_dir, "request.json"), "w") as f:
        json.dump(req, f, indent=2)

    env = dict(os.environ)
    sdk = os.path.dirname(os.path.abspath(__file__))
    env["PYTHONPATH"] = os.pathsep.join(filter(None, [sdk, env.get("PYTHONPATH")]))
    env["OPENSCADPATH"] = req["context"]["openscadpath"]
    env["CLAY_PLUGIN_API"] = str(API_VERSION)

    started = time.time()
    proc = subprocess.Popen(
        _command(plugin_dir, manifest, repo), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        cwd=work_dir, env=env, text=True,
    )
    proc.stdin.write(json.dumps(req) + "\n")
    proc.stdin.flush()
    final = None
    for line in proc.stdout:
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            print(f"  (not JSON on stdout: {line.rstrip()})", file=sys.stderr)
            continue
        kind = event.get("event")
        if kind in ("result", "error"):
            final = event
        elif kind == "progress":
            print(f"  {event.get('stage')} {event.get('fraction', '')}", file=sys.stderr)
        elif kind == "log":
            print(f"  log: {event.get('message')}", file=sys.stderr)
    code = proc.wait(timeout=req["limits"]["timeout_s"])
    proc.stdin.close()
    print(json.dumps({"exit": code, "seconds": round(time.time() - started, 2), "run_dir": run_dir,
                      "final": final}, indent=2))

    if final and final.get("event") == "result":
        missing = [o["file"] for o in final.get("outputs", []) if "file" in o
                   and not os.path.isfile(os.path.join(out_dir, o["file"]))]
        if missing:
            print(f"missing outputs: {missing}", file=sys.stderr)
            return 1
        return 0 if code == EXIT_OK else 1
    return 1


if __name__ == "__main__":
    if sys.argv[1:2] == ["run"]:
        sys.exit(_dev_run(sys.argv[2:]))
    print(__doc__)
