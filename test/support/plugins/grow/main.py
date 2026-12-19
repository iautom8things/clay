#!/usr/bin/env python3
import os
import sys

import clay_plugin as cp

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixture_lib"))
import stl  # noqa: E402


def main(req):
    obj = req["inputs"]["object"]
    tris = stl.read(obj["stl"])
    lo, hi = stl.bbox(tris)
    mid = [(a + b) / 2 for a, b in zip(lo, hi)]
    f = req["params"]["factor"]
    if f == 1:
        return {"summary": f"{obj['id']} is that size already: nothing to grow.", "outputs": []}
    cp.progress("Growing", 0.5)
    grown = [[tuple(mid[i] + (v[i] - mid[i]) * f for i in range(3)) for v in t] for t in tris]
    stl.write(cp.out_path(req, obj["id"] + ".stl"), grown)
    out = {"name": "mesh", "type": "mesh", "file": obj["id"] + ".stl"}
    color = req["params"]["paint"]
    if color:
        out["extras"] = {"print_extras": {
            "settings": {"wall_loops": "5"},
            "paint": [{"color": color, "material": "pla", "volume": "paint.stl"}],
            "filaments": [{"color": color, "material": "pla"}]}}
    return {"summary": f"Grew {obj['id']} by a factor of {f}. Nothing else changed.",
            "outputs": [out],
            "data": {"region": req["params"]["region"]}}


if __name__ == "__main__":
    cp.run(main)
