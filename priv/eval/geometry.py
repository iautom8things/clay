"""The eval's geometry checks that Clay's MCP tools don't answer (docs/EVAL.md).

    uv run --project py python priv/eval/geometry.py SPEC.json

SPEC is {"held": [...], "traced": [...], "truth": [...]}, and one JSON object comes out:

- held: for each fixture a part carves, how much of the fixture's volume lies inside the part's
  convex hull and inside its box, and how far its top stands above the part's top, at rest.
  Each pair is {"part", "part_stl", "part_matrix", "fixture", "fixture_stl", "fixture_matrix"},
  the matrices the manifest's world matrices at t = 0 (16 numbers, row-major).
- truth: for each tool of a synthetic mat photo, {"name", "polygon": [outer, hole, ...],
  "thickness"} in the mat's scene frame, the traced fixture whose footprint overlaps it most
  ("traced" rows are {"fixture", "stl", "centroid", "clearance"}: the fixture's own STL and where
  its outline lay on the mat), and how the true footprint sits in that fixture's pocket, the
  footprint grown by its clearance: `tight`, how far the tool still sticks out after sliding to
  its best place, and `play`, the widest gap left round it (clay_py.synth3d.pocket_fit).
"""

import json
import sys

import numpy as np
import shapely
import trimesh
from manifold3d import Manifold
from shapely import affinity
from shapely.geometry import Polygon

from clay_py.negative import hull, load_solid
from clay_py.synth3d import pocket_fit


def world_points(stl, matrix):
    mesh = trimesh.load(stl, force="mesh")
    m = np.asarray(matrix, float).reshape(4, 4)
    return mesh.vertices @ m[:3, :3].T + m[:3, 3]


def world_solid(stl, matrix):
    solid, _note = load_solid(stl)
    return solid.transform(np.asarray(matrix, float).reshape(4, 4)[:3])


def held(pairs):
    rows = []
    for p in pairs:
        row = {"part": p["part"], "fixture": p["fixture"]}
        try:
            points = world_points(p["part_stl"], p["part_matrix"])
            lo, hi = points.min(axis=0), points.max(axis=0)
            box = Manifold.cube((hi - lo).tolist()).translate(lo.tolist())
            tool = world_solid(p["fixture_stl"], p["fixture_matrix"])
            volume = tool.volume()
            row |= {
                "in_hull": (tool ^ hull(points)).volume() / volume,
                "in_box": (tool ^ box).volume() / volume,
                "proud_mm": tool.bounding_box()[5] - float(hi[2]),
            }
        except Exception as e:  # one bad mesh shouldn't hide the others' numbers
            row["error"] = str(e)
        rows.append(row)
    return rows


def footprint(stl):
    """A mesh projected straight down: what a pocket cut around it has to hold."""
    mesh = trimesh.load(stl, force="mesh")
    tris = [Polygon(t) for t in mesh.triangles[:, :, :2]]
    shape = shapely.union_all([t for t in tris if t.area > 1e-6]).buffer(0)
    return shape, float(np.ptp(mesh.vertices[:, 2]))


def truth(tools, traced):
    pockets = []
    for t in traced:
        shape, height = footprint(t["stl"])
        pockets.append({**t, "shape": affinity.translate(shape, *t["centroid"]), "height": height})
    rows = []
    for tool in tools:
        rings = tool["polygon"]
        want = Polygon(rings[0], rings[1:])
        row = {"name": tool["name"], "thickness": tool.get("thickness")}
        best = max(pockets, key=lambda p: p["shape"].intersection(want).area, default=None)
        if best is None or best["shape"].intersection(want).area < 0.5 * want.area:
            rows.append(row | {"fixture": None})
            continue
        pocket = best["shape"].buffer(best["clearance"], join_style="round", quad_segs=16)
        fit = pocket_fit(want, pocket)
        rows.append(row | {
            "fixture": best["fixture"], "fixture_thickness": best["height"], "clearance": best["clearance"],
            "tight": fit["tight"], "play": fit["loose"], "slide": fit["slide"],
        })
    return rows


def main(path):
    spec = json.loads(open(path).read())
    out = {}
    if spec.get("held"):
        out["held"] = held(spec["held"])
    if spec.get("truth") is not None:
        out["truth"] = truth(spec["truth"], spec.get("traced") or [])
    print(json.dumps(out))


if __name__ == "__main__":
    main(sys.argv[1])
