"""Test fixtures for Curve split in the viewer (curve-split-check.js), beside make_fixtures.py's.

Split scene (?scene=split): py/tests/figure.py's capsule figure, whose right arm joins the torso at
the shoulder, touches it at the elbow and rests its fist on the leg, so a loop round the shoulder
leaves it attached. Written as fixtures/split.json with:

- fixtures/split/figure.stl, the part, and fixtures/split/labels.bin, each face's part (uint8, its
  index in figure.PARTS), so a check can tell arm faces from torso faces;
- fixtures/split/preview/<key>/, `clay-py curve-split`'s files for a tap on the right forearm, and
  fixtures/split-surface.json, the viewer:curve_split payload that opens step 2 on them;
- fixtures/split-facts.json: the parts, the forearm point and the shoulder curve's points.

Run: uv run --project py python assets/viewer-test/make_split_fixtures.py
"""
import json
import struct
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "py" / "tests"))

import figure  # noqa: E402
from clay_py import curve_split  # noqa: E402

OUT = Path(__file__).parent / "fixtures"
DIR = OUT / "split"
FIT = {"press": 0.05, "slip": 0.2, "free": 0.4, "source": "default"}


def write_stl(path, tri):
    tri = np.asarray(tri, np.float32).reshape(-1, 3, 3)
    n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    n /= np.linalg.norm(n, axis=1, keepdims=True) + 1e-12
    rec = np.zeros(len(tri), dtype=np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]))
    rec["n"], rec["v"] = n, tri
    path.write_bytes(b"\0" * 80 + struct.pack("<I", len(tri)) + rec.tobytes())


def main():
    DIR.mkdir(parents=True, exist_ok=True)
    fig = figure.build()
    stl = DIR / "figure.stl"
    write_stl(stl, fig.triangles)
    labels = np.array([figure.PARTS.index(x) for x in fig.labels], np.uint8)
    (DIR / "labels.bin").write_bytes(labels.tobytes())
    tri = fig.triangles
    lo, hi = tri.reshape(-1, 3).min(axis=0), tri.reshape(-1, 3).max(axis=0)
    manifest = {
        "version": 1,
        "objects": [{"id": "figure", "name": "Figure", "role": "part", "color": "#e8e8e8", "visible": True, "parent": None,
                     "url": "fixtures/split/figure.stl?v=1", "matrix": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
                     "bbox": {"min": lo.round(3).tolist(), "max": hi.round(3).tolist(), "size": (hi - lo).round(3).tolist()}}],
        "collisions": [],
    }
    (OUT / "split.json").write_text(json.dumps(manifest, indent=1))

    # Step 2: the preview of a tap on the right forearm, as the server would hand it over.
    seeds = [{"at": figure.FOREARM.tolist(), "keep": False}]
    spec = DIR / "request.json"
    spec.write_text(json.dumps({"stl": str(stl), "out_dir": str(DIR / "preview"), "name": "Figure", "params": {"seeds": seeds}, "fit": FIT,
                                "printer": {"id": "x1c", "room": [244, 244, 244]}}))
    result = curve_split.run_cli(str(spec))
    spec.unlink()
    assert result["ok"], result
    folder = Path(result.pop("dir"))
    result.pop("reused", None)
    base = f"fixtures/split/preview/{folder.name}/"
    auto = result["auto"]
    params = {"fill": auto["fill"], "height": 0, "taper": auto["taper"], "area": 0, "tolerance": 0, "plug_on": "auto"}
    payload = {"on": True, "object": "figure", "step": "surface", "method": "tap", "sign": "take", "seeds": result["seeds"], "curve": [],
               "preview": {"base": base, "result": result}, "params": params, "busy": False, "command": None}
    (OUT / "split-surface.json").write_text(json.dumps(payload, indent=1))

    facts = {"parts": figure.PARTS, "forearm": figure.FOREARM.tolist(), "shoulder": figure.shoulder_curve(fig, 4).round(4).tolist(),
             "faces": len(tri), "auto": auto, "piece": result["piece"]}
    (OUT / "split-facts.json").write_text(json.dumps(facts, indent=1))
    return len(tri), result["piece"]


if __name__ == "__main__":
    print("ok split, tris and piece:", main())
