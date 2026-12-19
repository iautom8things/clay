"""The SDK as plugins use it: one request line in, JSON-line events out, the exit codes of
docs/PLUGINS.md 3.3, and the dev runner building a request the way the host does."""

import json
import os
import stat
import subprocess
import sys
import textwrap

import pytest

SDK = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, SDK)

import clay_plugin as cp  # noqa: E402

REQUEST = {"api_version": 1, "plugin": {"id": "demo"}, "params": {}, "out_dir": "/tmp", "inputs": {}}


def run_plugin(tmp_path, body, request=REQUEST):
    entry = tmp_path / "main.py"
    entry.write_text("import clay_plugin as cp\n" + textwrap.dedent(body) + "\nif __name__ == '__main__':\n    cp.run(main)\n")
    proc = subprocess.run(
        [sys.executable, str(entry)], input=json.dumps(request) + "\n", capture_output=True, text=True,
        env={**os.environ, "PYTHONPATH": SDK}, timeout=30,
    )
    return proc.returncode, [json.loads(line) for line in proc.stdout.splitlines()]


def test_a_returned_dict_is_the_result(tmp_path):
    code, events = run_plugin(tmp_path, """
        def main(req):
            cp.progress("Working", 0.5)
            return {"summary": "Done.", "outputs": [], "data": {"n": 1}}
    """)
    assert code == 0
    assert events[0] == {"event": "start", "pid": events[0]["pid"]}
    assert events[1] == {"event": "progress", "stage": "Working", "fraction": 0.5}
    assert events[-1] == {"event": "result", "summary": "Done.", "outputs": [], "warnings": [], "data": {"n": 1}}


def test_a_user_error_exits_1_with_its_message(tmp_path):
    code, events = run_plugin(tmp_path, """
        def main(req):
            raise cp.UserError("lid isn't closed: run repair first.")
    """)
    assert code == 1
    assert events[-1] == {"event": "error", "message": "lid isn't closed: run repair first."}


def test_a_crash_exits_3_with_the_traceback_as_detail(tmp_path):
    code, events = run_plugin(tmp_path, """
        def main(req):
            return 1 / 0
    """)
    assert code == 3
    assert events[-1]["message"] == "demo failed: ZeroDivisionError: division by zero"
    assert "Traceback" in events[-1]["detail"]


def test_a_wrong_api_version_exits_2(tmp_path):
    code, events = run_plugin(tmp_path, "def main(req):\n    return {'summary': 'x'}\n", {**REQUEST, "api_version": 9})
    assert code == 2
    assert events == [{"event": "error", "message": "The plugin speaks api_version 1, the request is 9."}]


def test_out_path_takes_plain_names_only():
    assert cp.out_path({"out_dir": "/o"}, "lid.stl") == "/o/lid.stl"
    with pytest.raises(ValueError):
        cp.out_path({"out_dir": "/o"}, "../lid.stl")


def test_the_dev_runner_fills_defaults_and_checks_outputs(tmp_path):
    plugin = tmp_path / "plugins" / "demo"
    plugin.mkdir(parents=True)
    (plugin / "manifest.json").write_text(json.dumps({
        "id": "demo", "version": "1.0.0", "kind": "transform",
        "runtime": {"env": "system", "entry": "main.py"},
        "params": {"type": "object", "properties": {"depth": {"type": "number", "default": 0.6}}},
    }))
    entry = plugin / "main.py"
    entry.write_text(f"#!{sys.executable}\n" + textwrap.dedent("""
        import clay_plugin as cp

        def main(req):
            with open(cp.out_path(req, "out.stl"), "w") as f:
                f.write("solid x\\nendsolid x\\n")
            return {"summary": f"depth {req['params']['depth']} on {req['context']['printer']['id']}",
                    "outputs": [{"name": "mesh", "type": "mesh", "file": "out.stl"}]}

        if __name__ == "__main__":
            cp.run(main)
    """))
    entry.chmod(entry.stat().st_mode | stat.S_IEXEC)
    stl = tmp_path / "knob.stl"
    stl.write_text("solid k\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid k\n")

    proc = subprocess.run(
        [sys.executable, os.path.join(SDK, "clay_plugin.py"), "run", str(plugin), "--object", f"object={stl}",
         "--printer", "a1mini", "--out", str(tmp_path / "run")],
        capture_output=True, text=True, timeout=60,
    )
    assert proc.returncode == 0, proc.stderr
    final = json.loads(proc.stdout)["final"]
    assert final["summary"] == "depth 0.6 on a1mini"
    request = json.loads((tmp_path / "run" / "request.json").read_text())
    assert request["context"]["fit"]["slop"] == 0.15
    assert request["inputs"]["object"]["triangles"] == 1
