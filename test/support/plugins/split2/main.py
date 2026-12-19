#!/usr/bin/env python3
import os
import sys

import clay_plugin as cp

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixture_lib"))
import stl  # noqa: E402


def main(req):
    obj = req["inputs"]["object"]
    lo, hi = obj["bbox"]["min"], obj["bbox"]["max"]
    if req["params"]["pieces"] == 1:
        stl.write(cp.out_path(req, "whole.stl"), stl.box(lo, hi))
        return {"summary": f"Left {obj['id']} in one piece.",
                "outputs": [{"name": "piece", "type": "mesh", "file": "whole.stl"}]}
    mid = (lo[2] + hi[2]) / 2
    stl.write(cp.out_path(req, "bottom.stl"), stl.box(lo, [hi[0], hi[1], mid]))
    stl.write(cp.out_path(req, "top.stl"), stl.box([lo[0], lo[1], mid], hi))
    cx, cy = (lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2
    pieces = [{"name": "piece", "type": "mesh", "file": "bottom.stl"},
              {"name": "piece", "type": "mesh", "file": "top.stl", "print": {"rotate": [180, 0, 0]}}]
    place = {
        "hardware": [{"id": f"{obj['id']}_dowel", "item": "dowel_3", "length": 10, "parent": "@piece_1",
                      "transform": {"translate": [cx, cy, mid], "rotate": [0, 0, 0]},
                      "holes": {"@piece_1": "press", "@piece_2": "press"}, "name": "Dowel"}],
        "joints": [{"id": f"{obj['id']}_cut", "type": "press", "a": "@piece_2", "b": "@piece_1",
                    "hardware": [f"{obj['id']}_dowel"], "axis": [0, 0, 1],
                    "purpose": "A 3 x 10 mm dowel joins the two halves across the cut."}],
        # A rerun sees the cut the run before made, which this run replaces rather than moves.
        "repoint": {j["id"]: {"b": "@piece_2"} for j in obj["joints"]
                    if j.get("b") == obj["id"] and j["id"] != f"{obj['id']}_cut"},
    }
    return {"summary": f"Cut {obj['id']} in two at z = {mid:g} mm.", "outputs": pieces, "place": place}


if __name__ == "__main__":
    cp.run(main)
