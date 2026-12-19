"""Regions: which faces of a mesh a plugin acts on (docs/PLUGINS.md 2.7).

    import clay_region
    mask = clay_region.select(vertices, faces, region)   # one bool per face

A region is `{"include": [rule, ...], "exclude": [rule, ...]}` in the input
object's own frame. A face is in it when it matches any include rule (or there
are none) and no exclude rule. The host has already resolved `inside`, `near`
and `selection` references to files. A `part` rule picks a part of the mesh's
part tree (clay_py.parts), its border snapped to the crease as Colors draws it;
pass the input's `sha256` so a rule made on this render resolves exactly:

    mask = clay_region.select(vertices, faces, region, sha256=obj["sha256"])

`faces` must be in the STL's own order (load with process=False).

A selection painted in the Texture panel also carries `strokes`, finer than
the mesh's faces (a brush dab covers part of a big CAD face). `select` reads
its `triangles`, every face a stroke touched; a plugin that subdivides first
(texture) asks `select(..., superset=True)` for the faces that may be in the
region, subdivides those, and `fine()` says which of the pieces are:

    coarse = clay_region.select(v, f, region, superset=True)
    ... subdivide, keeping each new face's original face in `parent` ...
    mask = clay_region.fine(v, f, region, sub_v, sub_f, parent)

numpy and trimesh only (scipy, which trimesh pulls in, for components and
`near`), so it runs in clay-py.
"""

from __future__ import annotations

import json

import numpy as np

SIDES = {
    "top": (0, 0, 1),
    "bottom": (0, 0, -1),
    "front": (0, -1, 0),
    "back": (0, 1, 0),
    "left": (-1, 0, 0),
    "right": (1, 0, 0),
}
DEFAULT_WITHIN_DEG = 30.0


class RegionError(ValueError):
    """A region the evaluator can't read. Its message names the rule."""


def select(vertices, faces, region, superset=False, sha256=None) -> np.ndarray:
    """One bool per face: whether the face is in `region`. With `superset`, a
    painted selection's strokes don't exclude the faces they only partly cover,
    so every face with any part in the region is in (see `fine`). `sha256` is
    the STL's, for part rules."""
    v = np.asarray(vertices, dtype=np.float64)
    f = np.asarray(faces, dtype=np.int64).reshape(-1, 3)
    include, exclude = _rules(region)
    ctx = _Context(v, f, sha256)
    return _combine(len(f), [_rule(ctx, r) for r in include],
                    [np.zeros(len(f), bool) if superset and _strokes(r) else _rule(ctx, r) for r in exclude])


def fine(vertices, faces, region, sub_vertices, sub_faces, parent, sha256=None) -> np.ndarray:
    """One bool per face of a subdivision of the mesh (`parent` is each new
    face's original face): whether it is in `region`. Rules other than painted
    strokes answer for the original face; strokes for the new face itself."""
    v = np.asarray(vertices, dtype=np.float64)
    f = np.asarray(faces, dtype=np.int64).reshape(-1, 3)
    parent = np.asarray(parent, dtype=np.int64)
    include, exclude = _rules(region)
    ctx = _Context(v, f, sha256)
    sub = None

    def match(rule):
        nonlocal sub
        strokes = _strokes(rule)
        if strokes is None:
            return _rule(ctx, rule)[parent]
        sub = sub or _Context(sub_vertices, sub_faces)
        return _painted(strokes, sub, parent, len(f))

    return _combine(len(parent), [match(r) for r in include], [match(r) for r in exclude])


def has_strokes(region) -> bool:
    """Whether a painted selection in the region needs `fine`."""
    include, exclude = _rules(region)
    return any(_strokes(r) is not None for r in include + exclude)


def _rules(region):
    region = region or {}
    if not isinstance(region, dict):
        raise RegionError(f"a region is an object with include and exclude, not {region!r}")
    unknown = set(region) - {"include", "exclude"}
    if unknown:
        raise RegionError(f"a region has only include and exclude, not {', '.join(sorted(unknown))}")
    return list(region.get("include") or []), list(region.get("exclude") or [])


def _combine(n, include, exclude):
    mask = np.zeros(n, bool) if include else np.ones(n, bool)
    for m in include:
        mask |= m
    for m in exclude:
        mask &= ~m
    return mask


def face_normals(vertices, faces) -> tuple[np.ndarray, np.ndarray]:
    """Unit face normals (zero for degenerate faces) and face areas."""
    v = np.asarray(vertices, dtype=np.float64)
    f = np.asarray(faces, dtype=np.int64).reshape(-1, 3)
    cross = np.cross(v[f[:, 1]] - v[f[:, 0]], v[f[:, 2]] - v[f[:, 0]])
    norm = np.linalg.norm(cross, axis=1)
    n = np.zeros_like(cross)
    ok = norm > 1e-12
    n[ok] = cross[ok] / norm[ok, None]
    return n, norm / 2


class _Context:
    """Per-mesh values the rules share, computed once and on demand."""

    def __init__(self, v, f, sha256=None):
        self.v, self.f, self.sha256 = v, f, sha256
        self.normals, self.areas = face_normals(v, f)
        self.degenerate = self.areas <= 1e-12
        self.centroids = v[f].mean(axis=1) if len(f) else np.zeros((0, 3))
        self._components = None
        self._tree = None

    def tree(self):
        """The mesh's part tree (clay_py.parts), built on first use."""
        if self._tree is None:
            from clay_py import parts

            self._tree = parts.prepare(self.v[self.f])
            self._tree.sha256 = self.sha256 or None
        return self._tree

    def components(self) -> np.ndarray:
        """Each face's body, numbered by area, largest first."""
        if self._components is None:
            self._components = _components(self.v, self.f, self.areas)
        return self._components


def _rule(ctx: _Context, rule) -> np.ndarray:
    if not isinstance(rule, dict) or not rule:
        raise RegionError(f"a region rule is an object such as {{\"side\": \"top\"}}, not {rule!r}")
    if "side" in rule:
        side = rule["side"]
        within = _within(rule)
        if side == "sides":
            # within `within` degrees of horizontal: |n.z| <= sin(within)
            hit = np.abs(ctx.normals[:, 2]) <= np.sin(np.radians(within)) + 1e-9
            return hit & ~ctx.degenerate
        if side not in SIDES:
            raise RegionError(f"side must be top, bottom, front, back, left, right or sides, not {side!r}")
        return _facing(ctx, SIDES[side], within)
    if "normal" in rule:
        d = np.asarray(rule["normal"], dtype=float)
        if d.shape != (3,) or not np.linalg.norm(d) > 0:
            raise RegionError(f"normal must be a direction [x, y, z], not {rule['normal']!r}")
        return _facing(ctx, d, _within(rule))
    if "box" in rule:
        box = np.asarray(rule["box"], dtype=float)
        if box.shape != (2, 3):
            raise RegionError(f"box must be [[x0, y0, z0], [x1, y1, z1]], not {rule['box']!r}")
        lo, hi = box.min(axis=0), box.max(axis=0)
        c = ctx.centroids
        return np.all((c >= lo) & (c <= hi), axis=1)
    if "z" in rule:
        band = np.asarray(rule["z"], dtype=float)
        if band.shape != (2,):
            raise RegionError(f"z must be [z0, z1], not {rule['z']!r}")
        z = ctx.centroids[:, 2]
        return (z >= band.min()) & (z <= band.max())
    if "inside" in rule:
        other = _load(rule["inside"], "inside")
        return _contains(other, ctx.centroids)
    if "near" in rule:
        other = _load(rule["near"], "near")
        mm = float(rule.get("mm", 2))
        return _near(other, ctx.centroids, mm)
    if "selection" in rule:
        return _selection(rule["selection"], len(ctx.f))
    if "component" in rule:
        which = rule["component"]
        comp = ctx.components()
        if which == "largest":
            return comp == 0
        if isinstance(which, int) and not isinstance(which, bool) and which >= 0:
            return comp == which
        raise RegionError(f"component must be \"largest\" or a number from 0, not {which!r}")
    if "part" in rule:
        return _part(ctx, rule["part"])
    raise RegionError(f"unknown region rule {json.dumps(rule)}: use side, normal, box, z, inside, near, selection, component or part")


def _part(ctx: _Context, rule) -> np.ndarray:
    from clay_py import parts

    if not isinstance(rule, dict):
        raise RegionError(f"part must be {{\"at\": [x, y, z], ...}}, not {rule!r}")
    tree = ctx.tree()
    try:
        node, placed = parts.follow(tree, rule)
    except ValueError as e:
        raise RegionError(str(e)) from None
    out = np.zeros(len(ctx.f), bool)
    out[parts.refine(tree, node, keep=[placed["face"]])] = True
    return out


def _within(rule) -> float:
    within = rule.get("within_deg", DEFAULT_WITHIN_DEG)
    if not isinstance(within, (int, float)) or not 0 <= within <= 180:
        raise RegionError(f"within_deg must be between 0 and 180, not {within!r}")
    return float(within)


def _facing(ctx: _Context, direction, within: float) -> np.ndarray:
    d = np.asarray(direction, dtype=float)
    d = d / np.linalg.norm(d)
    return (ctx.normals @ d >= np.cos(np.radians(within)) - 1e-9) & ~ctx.degenerate


def _load(ref, key):
    import trimesh

    if not isinstance(ref, dict) or "stl" not in ref:
        raise RegionError(f"{key} names {ref!r}, which the host hasn't resolved to an STL")
    mesh = trimesh.load(ref["stl"], force="mesh", process=False)
    mesh.merge_vertices()
    return mesh


def _contains(mesh, points: np.ndarray) -> np.ndarray:
    """Points inside a closed mesh, by the generalised winding number (robust to
    small gaps and needing no ray library). Chunked so memory stays bounded."""
    if len(points) == 0 or len(mesh.faces) == 0:
        return np.zeros(len(points), bool)
    tri = mesh.vertices[mesh.faces]
    lo, hi = mesh.bounds
    out = np.zeros(len(points), bool)
    cand = np.flatnonzero(np.all((points >= lo - 1e-9) & (points <= hi + 1e-9), axis=1))
    if len(cand) == 0:
        return out
    chunk = max(1, 4_000_000 // max(1, len(tri)))
    wn = np.empty(len(cand))
    for s in range(0, len(cand), chunk):
        p = points[cand[s : s + chunk]]
        a = tri[None, :, 0, :] - p[:, None, :]
        b = tri[None, :, 1, :] - p[:, None, :]
        c = tri[None, :, 2, :] - p[:, None, :]
        la, lb, lc = (np.linalg.norm(x, axis=2) for x in (a, b, c))
        det = np.einsum("ijk,ijk->ij", a, np.cross(b, c))
        den = (la * lb * lc + np.einsum("ijk,ijk->ij", a, b) * lc
               + np.einsum("ijk,ijk->ij", b, c) * la + np.einsum("ijk,ijk->ij", c, a) * lb)
        wn[s : s + chunk] = np.arctan2(det, den).sum(axis=1) / (2 * np.pi)
    out[cand] = np.abs(wn) > 0.5
    return out


def _near(mesh, points: np.ndarray, mm: float) -> np.ndarray:
    """Points within `mm` of the mesh's surface. The mesh is subdivided until no
    edge is longer than `spacing`, so every surface point lies within `spacing`
    of a vertex: a KD-tree over those settles all but a thin shell of points,
    which get an exact closest-point query."""
    from scipy.spatial import cKDTree
    import trimesh

    if len(points) == 0:
        return np.zeros(0, bool)
    spacing = max(mm / 4, float(np.sqrt(mesh.area / 1_000_000)), 0.02)
    dense, _ = trimesh.remesh.subdivide_to_size(mesh.vertices, mesh.faces, max_edge=spacing)
    dist, _ = cKDTree(dense).query(points, distance_upper_bound=mm + spacing)
    out = dist <= mm
    unsure = np.flatnonzero(~out & (dist <= mm + spacing))
    if len(unsure):
        _, d, _ = trimesh.proximity.closest_point(mesh, points[unsure])
        out[unsure] = d <= mm
    return out


def _selection(ref, n_faces: int) -> np.ndarray:
    tris = np.asarray(_selection_file(ref).get("triangles", []), dtype=np.int64)
    out = np.zeros(n_faces, bool)
    tris = tris[(tris >= 0) & (tris < n_faces)]
    out[tris] = True
    return out


def _selection_file(ref) -> dict:
    if not isinstance(ref, dict) or "file" not in ref:
        raise RegionError(f"selection names {ref!r}, which the host hasn't resolved to a file")
    if "_data" not in ref:
        with open(ref["file"]) as fh:
            ref["_data"] = json.load(fh)
    return ref["_data"]


def _strokes(rule):
    """A selection rule's painted strokes, or None."""
    if not isinstance(rule, dict) or "selection" not in rule:
        return None
    strokes = _selection_file(rule["selection"]).get("strokes")
    return strokes if isinstance(strokes, list) and strokes else None


# A dab paints the faces whose centre lies within its radius and whose normal
# is within about 84 degrees of the dab's, so it never reaches through a wall.
DAB_FACING = 0.1


def _painted(strokes, sub: _Context, parent, n_faces) -> np.ndarray:
    """Replays the Texture panel's strokes, in order, on the faces of `sub`:
    `{"add": bool, "all": true}`, `{"add": bool, "faces": [original faces]}`
    or `{"add": bool, "dabs": [[x, y, z, r, nx, ny, nz], ...]}`."""
    from scipy.spatial import cKDTree

    state = np.zeros(len(parent), bool)
    tree = None
    for op in strokes:
        if not isinstance(op, dict):
            raise RegionError(f"a stroke is an object, not {op!r}")
        add = bool(op.get("add", True))
        if op.get("all"):
            state[:] = add
        elif "faces" in op:
            picked = np.zeros(n_faces, bool)
            ids = np.asarray(op["faces"], dtype=np.int64)
            picked[ids[(ids >= 0) & (ids < n_faces)]] = True
            state[picked[parent]] = add
        elif "dabs" in op:
            dabs = np.asarray(op["dabs"], dtype=np.float64).reshape(-1, 7)
            if not len(dabs):
                continue
            tree = tree or cKDTree(sub.centroids)
            hit = np.zeros(len(parent), bool)
            for d, near in zip(dabs, tree.query_ball_point(dabs[:, :3], dabs[:, 3])):
                if near:
                    near = np.asarray(near)
                    hit[near[sub.normals[near] @ d[4:7] > DAB_FACING]] = True
            state[hit] = add
        else:
            raise RegionError(f"a stroke has all, faces or dabs, not {json.dumps(op)}")
    return state


def _components(v, f, areas) -> np.ndarray:
    """Connected bodies by shared (welded) vertices, numbered largest area first."""
    from scipy.sparse import bmat, coo_matrix
    from scipy.sparse.csgraph import connected_components

    if len(f) == 0:
        return np.zeros(0, np.int64)
    _, weld = np.unique(np.round(v / 1e-5).astype(np.int64), axis=0, return_inverse=True)
    fw = weld.reshape(-1)[f]
    n_v = int(fw.max()) + 1
    rows = np.repeat(np.arange(len(f)), 3)
    inc = coo_matrix((np.ones(len(rows)), (rows, fw.ravel())), shape=(len(f), n_v)).tocsr()
    # faces and vertices as one bipartite graph: face i is node i, vertex j is node n_f + j
    graph = bmat([[None, inc], [inc.T, None]])
    _, labels = connected_components(graph, directed=False)
    face_labels = labels[: len(f)]
    uniq, inv = np.unique(face_labels, return_inverse=True)
    area = np.bincount(inv, weights=areas, minlength=len(uniq))
    rank = np.empty(len(uniq), np.int64)
    rank[np.argsort(-area, kind="stable")] = np.arange(len(uniq))
    return rank[inv]
