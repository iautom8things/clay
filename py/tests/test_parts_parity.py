"""The viewer's part engine (assets/js/viewer/parts.js) and clay_py.parts give bit-identical
trees, refined parts and stroke sessions: assets/viewer-test/parts-parity.mjs runs the JS half
under node."""

import hashlib
import json
import shutil
import subprocess
from pathlib import Path

import numpy as np
import pytest

from clay_py import parts
from test_parts import figure, mid_arm, plate, subdivide, top_of_head, write_stl

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "assets" / "viewer-test" / "parts-parity.mjs"
NODE = shutil.which("node")
SHA = "parity"  # the render name parts-parity.mjs gives its rules

pytestmark = pytest.mark.skipif(NODE is None, reason="node isn't installed: the JS half of the part engine can't run")


def digest(array, dtype) -> str:
    return hashlib.sha256(np.ascontiguousarray(array, dtype=dtype).tobytes()).hexdigest()


def summary(tree) -> dict:
    return {
        "F": tree.F, "n": tree.n, "N": tree.N, "root": tree.root, "passes": tree.passes, "total": tree.total,
        "leaf": digest(tree.leaf, "<i4"), "parent": digest(tree.parent, "<i4"), "height": digest(tree.height, "<f8"),
        "area": digest(tree.area, "<f8"), "faceOrder": digest(tree.face_order, "<i4"),
        "band": tree.band, "hrank": digest(tree.hrank, "<i4"), "rh": digest(tree.rh, "<i4"),
        "rimOrder": digest(tree.rim_order, "<i4"), "refined": digest(refined_spread(tree), "<i4"),
    }  # fmt: skip


def refined_spread(tree):
    """parts-parity.mjs's refinedSpread: 24 nodes spread over the tree and the root, each
    keeping the face just past its range in face_order too, alone and then with its sibling
    and its parent painted alike."""
    out = []
    for v in [i * tree.N // 24 for i in range(24)] + [tree.root]:
        a, b = parts.face_range(tree, v)
        keep = [int(tree.face_order[a])] + ([int(tree.face_order[b])] if b < tree.F else [])
        p = int(tree.parent[v])
        same = [] if p < 0 else [int(next(j for j in np.flatnonzero(tree.parent == p) if j != v)), p]
        for got in (parts.refine(tree, v, keep=keep), parts.refine(tree, v, keep=keep, same=same)):
            out += [len(got), *got.tolist()]
    return np.array(out)


def session(tree, actions) -> dict:
    """parts-parity.mjs's session, step for step."""
    tree.sha256 = SHA
    strokes, items, plane = [], [], None
    for a in actions:
        if a.get("mirror"):
            plane = parts.mirror(tree)
            if not plane:
                continue
            for item in list(items):
                rule = parts.twin(tree, item["rule"], plane)
                if rule:
                    strokes.append({"node": parts.resolve(tree, rule), "face": rule["face"], "key": item["key"]})
                    items.append({"rule": rule, "key": item["key"]})
            continue
        cap = parts.NATURAL
        if "stop" in a:
            ladder = parts.stops(tree, a["face"], strokes, a["key"])
            cap = float(tree.height[ladder[max(-len(ladder), min(len(ladder) - 1, a["stop"]))]])
        node = parts.region(tree, strokes, a["face"], a["key"], cap)
        strokes.append({"node": node, "face": a["face"], "key": a["key"]})
        items.append({"rule": parts.describe(tree, node, a["face"], tree.cen[a["face"]], SHA), "key": a["key"]})
    owner = parts.replay(tree, items)
    refined = parts.replay(tree, items, refine=True)
    return {
        "owner": digest(owner, "<i4"), "painted": int((owner >= 0).sum()),
        "refined": digest(refined, "<i4"), "refined_painted": int((refined >= 0).sum()),
        "nodes": [int(s["node"]) for s in strokes], "faces": [int(s["face"]) for s in strokes],
        "plane": plane and {"axis": plane["axis"], "offset": plane["offset"]},
        "slow": [parts.resolve(tree, {k: v for k, v in item["rule"].items() if k != "stl_sha256"}) for item in items],
    }  # fmt: skip


def run_js(stl, actions=None, tmp_path=None) -> dict:
    argv = [NODE, "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", str(SCRIPT), str(stl)]
    if actions is not None:
        path = tmp_path / "session.json"
        path.write_text(json.dumps(actions))
        argv.append(str(path))
    out = subprocess.run(argv, capture_output=True, text=True, timeout=120, check=True)
    return json.loads(out.stdout.strip().splitlines()[-1])


def noisy():
    """The figure subdivided, every welded vertex nudged by up to 0.02 mm, 2 % of faces
    flipped: float paths a clean mesh never takes."""
    fine, _ = subdivide(figure())
    rng = np.random.default_rng(7)
    _, inverse = np.unique(fine.reshape(-1, 3), axis=0, return_inverse=True)
    nudge = rng.uniform(-0.02, 0.02, (inverse.max() + 1, 3)).astype(np.float32)
    fine = (fine.reshape(-1, 3) + nudge[inverse.ravel()]).reshape(-1, 3, 3)
    pick = rng.choice(len(fine), len(fine) // 50, replace=False)
    fine[pick] = fine[pick][:, [0, 2, 1]]
    return fine



# @tag spec: "clay.stage.worker_facet_order"
@pytest.mark.parametrize("make", [figure, plate, noisy], ids=["figure", "plate", "noisy"])
def test_js_and_python_build_the_same_tree(make, tmp_path):
    stl = tmp_path / "mesh.stl"
    write_stl(stl, make())
    js = run_js(stl)
    py = summary(parts.prepare_stl(stl))
    assert {k: js[k] for k in py} == py


# @tag spec: "clay.stage.worker_facet_order"
def test_js_and_python_paint_the_same_session(tmp_path):
    stl = tmp_path / "figure.stl"
    write_stl(stl, figure())
    tree = parts.prepare_stl(stl)
    head, arm = top_of_head(tree), mid_arm(tree)
    leg = int(np.flatnonzero((tree.cen[:, 2] > 8) & (tree.cen[:, 2] < 20) & (tree.cen[:, 0] > 7))[0])
    face = int(np.flatnonzero((np.abs(tree.cen[:, 2] - 82) < 2) & (tree.cen[:, 1] < -14))[0])
    belly = int(np.argmin(np.where((tree.cen[:, 2] > 35) & (tree.cen[:, 2] < 55), tree.cen[:, 1], np.inf)))
    actions = [
        {"face": head, "key": "skin", "stop": -1},
        {"face": face, "key": "erase"},
        {"face": arm, "key": "skin"},
        {"face": leg, "key": "red", "stop": 1},
        {"mirror": True},
        {"face": belly, "key": "blue"},
        {"face": head, "key": "erase", "stop": 0},
    ]
    js = run_js(stl, actions, tmp_path)
    py = session(tree, actions)
    assert js["session"] == py
    assert py["slow"] == py["nodes"], "found again by their points, the same parts"
    # The viewer's picking: a ray down the middle hits the topmost face there, and outlines
    # run along every paired edge between faces of different owners.
    ray = js["probe"]["ray"]
    x, y = ray["point"][:2]
    assert ray["face"] == topmost(tree.triangles, x, y)
    owner = parts.replay(tree, [{"rule": parts.describe(tree, n, f, tree.cen[f], SHA)} for n, f in zip(py["nodes"], py["faces"])])
    h = np.arange(3 * tree.F)
    pairs = (tree.tw > h) & (owner[h // 3] != owner[np.maximum(tree.tw, 0) // 3])
    assert js["probe"]["outlines"] == int(pairs.sum()) > 0
    assert py["plane"]["axis"] == 0 and len(py["nodes"]) > len(actions) - 1, "the mirror twinned strokes"
    assert 0 < py["painted"] < tree.F


@pytest.mark.parametrize("other", ["subdivided", "rescaled"])
def test_js_and_python_follow_rules_onto_another_render(other, tmp_path):
    """A stroke or seed made on one render and read on the next, after the part changed: JS
    place() and Python follow() take the same part and face, through the subdivided render's
    nearest face and the rescaled render's scaled point."""
    fig = figure()
    tree = parts.prepare(fig)
    faces = (top_of_head(tree), mid_arm(tree), int(np.argmin(tree.cen[:, 2])))
    rules = [parts.describe(tree, node, f, tree.cen[f], "first") for f in faces for node in parts.stops(tree, f)[::2]]
    stl = tmp_path / "other.stl"
    write_stl(stl, subdivide(fig)[0] if other == "subdivided" else fig * 1.04)
    again = parts.prepare_stl(stl)
    again.sha256 = SHA
    py = []
    for rule in rules:
        node, moved = parts.follow(again, rule)
        py.append({"node": int(node), "face": moved["face"]})
    assert run_js(stl, [{"resolve": rules}], tmp_path)["resolved"] == py


def topmost(tri, x, y):
    """The face a ray straight down through (x, y) hits first."""
    a, b, c = (tri[:, k, :2].astype(np.float64) for k in range(3))
    p = np.array([x, y])

    def side(u, v):
        return (v[:, 0] - u[:, 0]) * (p[1] - u[:, 1]) - (v[:, 1] - u[:, 1]) * (p[0] - u[:, 0])

    s1, s2, s3 = side(a, b), side(b, c), side(c, a)
    inside = ((s1 >= 0) & (s2 >= 0) & (s3 >= 0)) | ((s1 <= 0) & (s2 <= 0) & (s3 <= 0))
    area = s1 + s2 + s3
    with np.errstate(divide="ignore", invalid="ignore"):
        z = (s2 * tri[:, 0, 2] + s3 * tri[:, 1, 2] + s1 * tri[:, 2, 2]) / area
    z = np.where(inside & (area != 0), z, -np.inf)
    return int(np.argmax(z))
