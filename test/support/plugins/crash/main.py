#!/usr/bin/env python3
import os
import sys

import clay_plugin as cp

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixture_lib"))
import stl  # noqa: E402


def main(req):
    obj = req["inputs"]["object"]
    mode = req["params"]["mode"]
    if mode == "user":
        raise cp.UserError(f"{obj['id']} isn't closed: run repair first.")
    if mode == "crash":
        raise RuntimeError("boom")
    if mode == "exit":
        print("traceback-ish noise", file=sys.stderr)
        os._exit(7)
    lo, hi = obj["bbox"]["min"], obj["bbox"]["max"]
    tris = stl.box(lo, hi)
    if mode == "open":
        tris = tris[:-1]
    if mode == "far":
        tris = [[(v[0] + 100, v[1], v[2]) for v in t] for t in tris]
    stl.write(cp.out_path(req, "out.stl"), tris)
    return {"summary": "Made a broken mesh.", "outputs": [{"name": "mesh", "type": "mesh", "file": "out.stl"}]}


if __name__ == "__main__":
    cp.run(main)
