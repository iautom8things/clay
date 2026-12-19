"""Regions (docs/PLUGINS.md 2.7): which faces of a mesh a rule set picks.

A face is in the region when it matches any include rule (or there are none)
and no exclude rule. References the host resolved arrive as dicts with a
placed STL (`inside`, `near`) or a selection file (`selection`). A `part` rule
is a part of the mesh's part tree (clay_py.parts) with its border snapped to the
crease, as Colors draws it, which `follow` also rewrites for the mesh at hand.
"""

import json
import math
import weakref
from pathlib import Path

import numpy as np
import trimesh

import clay_plugin as cp

SIDES = {"top": (0, 0, 1), "bottom": (0, 0, -1), "front": (0, -1, 0), "back": (0, 1, 0), "left": (-1, 0, 0), "right": (1, 0, 0)}


def references(region):
    """Keep IDs in saved regions; resolved files belong only to the host's current request."""
    return {
        key: [
            {kind: value["id"] if kind in ("inside", "near", "selection") and isinstance(value, dict) else value
             for kind, value in rule.items()}
            for rule in rules
        ]
        for key, rules in region.items()
    }


def select(mesh: trimesh.Trimesh, region: dict | None, project_dir: str | None = None, sha256: str | None = None) -> np.ndarray:
    """A bool per face of `mesh`: in the region or not."""
    region = region or {}
    n = len(mesh.faces)
    include = region.get("include") or []
    mask = np.zeros(n, dtype=bool) if include else np.ones(n, dtype=bool)
    for rule in include:
        mask |= _rule(mesh, rule, project_dir, sha256)
    for rule in region.get("exclude") or []:
        mask &= ~_rule(mesh, rule, project_dir, sha256)
    return mask


def _normals(mesh):
    # Zero-area faces have no direction and match no direction rule.
    raw = np.cross(mesh.triangles[:, 1] - mesh.triangles[:, 0], mesh.triangles[:, 2] - mesh.triangles[:, 0])
    length = np.linalg.norm(raw, axis=1)
    out = np.zeros_like(raw)
    ok = length > 1e-12
    out[ok] = raw[ok] / length[ok, None]
    return out, ok


def _within(mesh, direction, deg):
    normals, ok = _normals(mesh)
    d = np.asarray(direction, dtype=float)
    d = d / (np.linalg.norm(d) or 1.0)
    return ok & (normals @ d >= math.cos(math.radians(deg)) - 1e-9)


def _rule(mesh, rule, project_dir, sha256) -> np.ndarray:
    deg = float(rule.get("within_deg", 30))
    centroids = mesh.triangles_center
    if "side" in rule:
        side = rule["side"]
        if side == "sides":
            normals, ok = _normals(mesh)
            return ok & (np.abs(normals[:, 2]) <= math.sin(math.radians(deg)) + 1e-9)
        return _within(mesh, SIDES[side], deg)
    if "normal" in rule:
        return _within(mesh, rule["normal"], deg)
    if "box" in rule:
        a, b = np.asarray(rule["box"], dtype=float)
        lo, hi = np.minimum(a, b), np.maximum(a, b)
        return np.all((centroids >= lo - 1e-9) & (centroids <= hi + 1e-9), axis=1)
    if "z" in rule:
        z0, z1 = sorted(float(v) for v in rule["z"])
        return (centroids[:, 2] >= z0 - 1e-9) & (centroids[:, 2] <= z1 + 1e-9)
    if "inside" in rule:
        other = _placed(rule["inside"], "inside")
        return other.contains(centroids)
    if "near" in rule:
        other = _placed(rule["near"], "near")
        _, dist, _ = trimesh.proximity.closest_point(other, centroids)
        return dist <= float(rule.get("mm", 2))
    if "selection" in rule:
        return _selection(mesh, rule["selection"], project_dir, sha256)
    if "component" in rule:
        return _component(mesh, rule["component"])
    if "part" in rule:
        return _part(mesh, rule["part"], sha256)[0]
    raise cp.UserError(f"{json.dumps(rule)} isn't a region rule.")


def _placed(ref, kind):
    if not isinstance(ref, dict) or not ref.get("stl"):
        raise cp.UserError(f"The {kind} rule names {ref}, which Clay didn't place: rerun through Clay to resolve the region.")
    return trimesh.load(ref["stl"], force="mesh")


def _selection(mesh, ref, project_dir, sha256):
    """A viewer selection (4.13): its file, as the host resolved it, or found by id in the project."""
    if isinstance(ref, dict):
        path, sel_id = Path(ref["file"]), ref.get("id")
    else:
        sel_id = str(ref)
        path = Path(project_dir or ".") / ".clay" / "selections" / f"{sel_id}.json"
    if not path.is_file():
        raise cp.UserError(f"There is no selection {sel_id}: select the surface in the viewer and send it.")
    sel = json.loads(path.read_text())
    if sha256 and sel.get("stl_sha256") and sel["stl_sha256"] != sha256:
        raise cp.UserError(f"The selection was made on an older {sel.get('object', 'object')}: select it again.")
    mask = np.zeros(len(mesh.faces), dtype=bool)
    idx = np.asarray(sel.get("triangles") or [], dtype=np.int64)
    mask[idx[(idx >= 0) & (idx < len(mask))]] = True
    return mask


def _component(mesh, which):
    """Faces of one connected body, largest (by area) first."""
    groups = trimesh.graph.connected_components(mesh.face_adjacency, nodes=np.arange(len(mesh.faces)))
    groups = sorted(groups, key=lambda g: -float(mesh.area_faces[g].sum()))
    k = 0 if which == "largest" else int(which)
    mask = np.zeros(len(mesh.faces), dtype=bool)
    if k < len(groups):
        mask[groups[k]] = True
    return mask


# One part tree per mesh: every paint entry of a run resolves against the same mesh.
_trees = weakref.WeakKeyDictionary()
_stl = weakref.WeakKeyDictionary()


def keep_stl(mesh, triangles):
    """Remembers the mesh's triangles as its STL holds them, before welding moves any vertex:
    the part tree is built from those, as the viewer builds it."""
    _stl[mesh] = np.asarray(triangles, dtype=np.float32)


def _tree(mesh, sha256):
    from clay_py import parts

    tree = _trees.get(mesh)
    if tree is None:
        if mesh not in _stl:
            raise RuntimeError("keep_stl(mesh, triangles) must come before a part rule: the part tree is built from the STL's own triangles.")
        tree = _trees[mesh] = parts.prepare(_stl[mesh])
    tree.sha256 = sha256 or None
    return tree


def place(mesh, rule, sha256=None):
    """A part rule's node in the mesh's part tree and the rule rewritten for this mesh
    (clay_py.parts.follow), or None when it doesn't resolve."""
    from clay_py import parts

    try:
        return parts.follow(_tree(mesh, sha256), rule) if isinstance(rule, dict) else None
    except (ValueError, TypeError, KeyError):
        return None


def _part(mesh, rule, sha256, same=(), placed=None):
    """A part rule's faces, refined (clay_py.parts.refine, keeping its own face and joined to
    the nodes `same` painted alike), and the rule rewritten for this mesh (clay_py.parts.follow,
    or `placed` when the caller already has it)."""
    from clay_py import parts

    if not isinstance(rule, dict):
        raise cp.UserError(f"A part rule is {{\"at\": [x, y, z], ...}}, not {json.dumps(rule)}.")
    tree = _tree(mesh, sha256)
    try:
        node, moved = placed or parts.follow(tree, rule)
    except ValueError as e:
        raise cp.UserError(str(e)) from None
    mask = np.zeros(len(mesh.faces), dtype=bool)
    mask[parts.refine(tree, node, keep=[moved["face"]], same=same)] = True
    return mask, moved


def follow(mesh, region, project_dir=None, sha256=None, same=(), placed=None):
    """`select`, the region with each part rule rewritten for this mesh, and whether a part
    rule was made on another render of it (its colours followed by part size). Its part rules
    are joined to the nodes `same` painted alike (`_part`). `placed` is `place()` of the
    region's one part rule, when the caller resolved it already."""
    region = region or {}
    n = len(mesh.faces)
    moved = False
    out, masks = {}, {"include": [], "exclude": []}
    for key in ("include", "exclude"):
        if key not in region:
            continue
        out[key] = []
        for rule in region[key] or []:
            if isinstance(rule, dict) and "part" in rule:
                mask, rewritten = _part(mesh, rule["part"], sha256, same, placed)
                old = rule["part"].get("stl_sha256") if isinstance(rule["part"], dict) else None
                moved |= bool(old and sha256 and old != sha256)
                rule = {**rule, "part": rewritten}
            else:
                mask = _rule(mesh, rule, project_dir, sha256)
            masks[key].append(mask)
            out[key].append(rule)
    mask = np.zeros(n, dtype=bool) if masks["include"] else np.ones(n, dtype=bool)
    for m in masks["include"]:
        mask |= m
    for m in masks["exclude"]:
        mask &= ~m
    return mask, out, moved
