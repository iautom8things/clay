"""Synthetic host snapshots for actual plugin entrypoint tests. No qualification data."""

import hashlib
import json
import shutil
from pathlib import Path

import numpy as np


def bind(req, *, copies=None, participants=(), joints=()):
    root = Path(req["out_dir"]).parent / "in"
    folder = root / "cut-context"
    folder.mkdir(parents=True, exist_ok=True)
    obj = req["inputs"]["object"]
    target = root / "source.stl"
    if Path(obj["stl"]).resolve() != target.resolve():
        shutil.copyfile(obj["stl"], target)
    obj["stl"] = str(target)
    obj["sha256"] = hashlib.sha256(target.read_bytes()).hexdigest()
    copies = copies or [np.eye(4).ravel().tolist()]
    obj["matrix"] = [round(n, 6) for n in copies[0]]
    req["run_id"] = "synthetic-context-run"
    objects, bodies = [], []
    for i, row in enumerate([{"id": obj["id"], "role": "part", "stl": str(target), "copies": copies,
                              "print": obj.get("print", {})}, *participants]):
        item = {"id": row["id"], "role": row["role"], "source": {"type": "mesh"}, "print": row.get("print", {})}
        objects.append(item)
        copy = folder / f"body-{i}.stl"
        shutil.copyfile(row["stl"], copy)
        bodies.append({"id": row["id"], "role": row["role"], "stl": str(copy),
                       "sha256": hashlib.sha256(copy.read_bytes()).hexdigest(), "accuracy": "exact",
                       "copies": row.get("copies", [np.eye(4).ravel().tolist()]), "status": "captured",
                       "object": item, "material": (row.get("print") or {}).get("material", "pla")})
    snapshot = {"schema_version": 1, "run_id": req["run_id"], "plugin_id": req["plugin"]["id"],
                "params": req["params"], "scene": {"objects": objects, "joints": list(joints)}, "anchors": {},
                "source": {"id": obj["id"], "input": dict(obj), "rendered_from": obj["id"], "stl": obj["stl"], "sha256": obj["sha256"],
                           "matrix": copies[0], "input_matrix": obj["matrix"], "copies": copies},
                "mechanics": {"bodies": bodies, "joints": list(joints)},
                "setup": {"printer": req["context"]["printer"], "fit": req["context"]["fit"]},
                "geometry_captured": True, "issues": [], "complete": False}
    save(req, snapshot)
    return snapshot


def save(req, snapshot):
    path = Path(req["out_dir"]).parent / "in/cut-context/context.json"
    path.write_text(json.dumps(snapshot))
    req["context"]["cut_connectors"] = {"path": str(path), "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}


def corrupt(req, case):
    snapshot = bind(req, participants=[{"id": "neighbor", "role": "context", "stl": req["inputs"]["object"]["stl"]}])
    body = snapshot["mechanics"]["bodies"][1]
    if case == "snapshot_bytes":
        with open(req["context"]["cut_connectors"]["path"], "a") as file:
            file.write(" ")
        return
    if case in ("source_bytes", "neighbor_bytes"):
        Path(snapshot["source"]["stl"] if case == "source_bytes" else body["stl"]).write_bytes(b"changed")
        return
    if case == "identity":
        snapshot["source"]["id"] = "another-part"
    elif case == "input_transform":
        req["inputs"]["object"]["matrix"][3] += .1
    elif case == "singular_copy":
        body["copies"][0][0] = 0
    elif case == "nonfinite_copy":
        body["copies"][0][3] = float("nan")
    elif case == "missing_copy":
        body["copies"] = []
    elif case == "participant_removed":
        snapshot["mechanics"]["bodies"].pop()
    elif case == "setup":
        snapshot["setup"]["fit"] = {"slop": .99}
    elif case in ("missing", "failed"):
        body.update(status="missing" if case == "missing" else "render_failed", stl=None, sha256=None, error="Synthetic missing geometry")
        snapshot["geometry_captured"] = False
        snapshot["issues"] = [{"id": "neighbor", "status": body["status"]}]
    save(req, snapshot)
