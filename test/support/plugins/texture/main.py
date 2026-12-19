#!/usr/bin/env python3
import os
import sys

import clay_plugin as cp

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixture_lib"))
import stl  # noqa: E402


def main(req):
    obj = req["inputs"]["object"]
    stl.write(cp.out_path(req, obj["id"] + ".stl"), stl.read(obj["stl"]))
    return {"summary": f"Gave {obj['id']} a {req['params']['pattern']} texture.",
            "outputs": [{"name": "mesh", "type": "mesh", "file": obj["id"] + ".stl"}],
            "data": {"region": req["params"]["region"]}}


if __name__ == "__main__":
    cp.run(main)
