"""Can this part print as it sits? Overhangs, thin walls, islands, bed contact, tall thin features.

The mesh is in print orientation: the bed is its lowest z. The summary is written for an LLM and
numbers each issue; the same numbers mark the issues in printability.png.
"""

import hashlib
import json
import math
import tempfile
from pathlib import Path

import numpy as np
import trimesh
from scipy import sparse
from scipy.spatial import cKDTree
from shapely.geometry import Polygon

from clay_py import mesh_input
from clay_py.events import UserError, log
from clay_py.files import replace
from clay_py.look import Obj, render
from clay_py.negative import to_manifold

BED_TOL = 0.3  # faces this close to the bed are supported by it
MIN_REGION_MM2 = 2.0  # smaller overhang patches are tessellation noise
# At the limit is fine: a 45.0° chamfer (a gridfinity foot) or a 1.2 mm wall measured as
# 1.19 mm prints like one exactly on it, and flagging it only sends agents to "fix" it.
ANGLE_TOL_DEG = 0.5
WALL_TOL_MM = 0.02
THIN_SAMPLES = (4000, 20000)  # surface samples for wall thickness, ~1 per mm² in between
THIN_CLUSTER_MM = 2.5
FLEX_GROW_MM = 1.0  # a thin region this close to a measured compliant feature is part of it
WALL_PARALLEL = math.cos(math.radians(30))
HANG_TOL = 0.5  # a feature must hang this far below where it joins the body to be an island
HOLD_DROP = 0.5  # a face this far below a ceiling's edge is a wall holding it up
HOLD_REACH = 1.0  # mm across from the edge that wall may start: past a negative's rounded edge
BRIDGE_OK = 30.0  # mm a flat ceiling held on both sides can span without support
LEDGE_OK = 2.0  # mm a flat ceiling held on one side can stick out without support
TALL_RATIO = 8.0
# Separate pieces of one part closer than this print as one: the slicer closes the gap (Slant 3D
# puts it at about 0.05 mm, Clay's XY tolerance is 0.1). A print-in-place hinge's leaves, a
# captive ring: docs/COMPLIANCE.md 2.
FUSE_MM = 0.1
FUSE_MAX_PIECES = 24  # more separate pieces than this is a plate of parts, not a mechanism
SLIVER_MM = 0.01  # a piece thinner than this on average (a flat sheet, a needle) has nothing to print
MAX_LISTED = 5  # per kind, so the summary stays readable
COLORS = {"part": "#cbd5e1", "overhang": "#ef4444", "thin_wall": "#a855f7", "island": "#f97316", "tall_thin": "#0284c7", "bed_contact": "#0f766e", "fused": "#db2777"}


def _pt(p):
    return [round(float(v), 1) for v in p]


def closed(mesh) -> bool:
    """Watertight, or closed with pinch edges: an edge shared by 4 or 6 faces where two
    sheets of the surface touch. Parts cut with a swept negative have a few; they are
    still solid, and ray parity (thickness) and slicers handle them."""
    if mesh.is_watertight:
        return True
    _, counts = np.unique(mesh.edges_sorted, axis=0, return_counts=True)
    return bool(np.all(counts % 2 == 0))


def load(path) -> trimesh.Trimesh:
    if not Path(path).is_file():
        raise UserError(f"mesh not found: {path}")
    mesh = mesh_input.load(path, force="mesh")
    if len(mesh.faces) == 0:
        raise UserError(f"{path} contains no triangles")
    return mesh


def face_labels(mesh) -> np.ndarray:
    """Each face's separate piece, by label. Faces sharing any vertex are one piece, so a surface
    with pinch edges (two sheets meeting along an edge, as swept negatives leave) isn't split up."""
    edges = mesh.edges_unique
    graph = sparse.coo_matrix((np.ones(len(edges)), (edges[:, 0], edges[:, 1])), shape=(len(mesh.vertices),) * 2)
    _, vertex_labels = sparse.csgraph.connected_components(graph, directed=False)
    return vertex_labels[mesh.faces[:, 0]]


def pieces(mesh) -> list[np.ndarray]:
    """The faces of each separate piece (`face_labels`)."""
    labels = face_labels(mesh)
    return [np.nonzero(labels == label)[0] for label in np.unique(labels)]


def _sliver(piece) -> bool:
    """No volume to print: a closed piece thinner than SLIVER_MM on average (2 V / A), or an open
    one that flat (across its least spread axis), since an open sheet's volume means nothing."""
    if piece.area <= 0:
        return True
    if closed(piece):
        t = piece.triangles  # signed volume; trimesh's own warns on a zero one
        volume = np.einsum("ij,ij->i", t[:, 0], np.cross(t[:, 1], t[:, 2])).sum() / 6
        return 2 * abs(volume) < SLIVER_MM * piece.area
    points = piece.vertices - piece.vertices.mean(axis=0)
    thinnest = np.linalg.svd(points, full_matrices=False)[2][-1]
    return bool(np.ptp(points @ thinnest) < SLIVER_MM)


def without_slivers(mesh, with_indices=False):
    """The mesh without its zero-volume sliver pieces, which booleans can leave behind and a
    slicer ignores, and how many there were. A mesh that is all slivers is kept as it is."""
    def result(mesh, count, indices):
        return (mesh, count, indices) if with_indices else (mesh, count)

    original = np.arange(len(mesh.faces))
    groups = pieces(mesh)
    if len(groups) < 2:
        return result(mesh, 0, original)
    slivers = [_sliver(mesh.submesh([g], append=True)) for g in groups]
    if not any(slivers) or all(slivers):
        return result(mesh, 0, original)
    kept = np.concatenate([g for g, s in zip(groups, slivers, strict=True) if not s])
    kept = np.sort(kept)
    return result(mesh.submesh([kept], append=True), sum(slivers), kept)


# --- overhangs ---------------------------------------------------------------


def overhang_faces(mesh, bed, max_overhang) -> np.ndarray:
    """Faces leaning out past `max_overhang` degrees from vertical, not resting on the bed."""
    steep = mesh.face_normals[:, 2] < -math.sin(math.radians(max_overhang + ANGLE_TOL_DEG))
    on_bed = mesh.vertices[mesh.faces][:, :, 2].max(axis=1) <= bed + BED_TOL
    return steep & ~on_bed


def regions(mesh, mask) -> list[np.ndarray]:
    """Edge-connected groups of the masked faces."""
    adj = mesh.face_adjacency
    both = adj[mask[adj[:, 0]] & mask[adj[:, 1]]]
    return trimesh.graph.connected_components(both, nodes=np.nonzero(mask)[0], min_len=1)


def overhangs(mesh, bed, max_overhang, skip=None) -> tuple[np.ndarray, list[dict]]:
    """Overhang regions, largest first. `skip` masks faces already reported another way."""
    mask = overhang_faces(mesh, bed, max_overhang)
    if skip is not None:
        mask &= ~skip
    out = []
    for faces in regions(mesh, mask):
        area = float(mesh.area_faces[faces].sum())
        if area < MIN_REGION_MM2:
            continue
        angles = np.degrees(np.arcsin(np.clip(-mesh.face_normals[faces, 2], -1, 1)))
        centers = mesh.triangles_center[faces]
        mean = (centers * mesh.area_faces[faces, None]).sum(axis=0) / area
        at = centers[np.argmin(np.linalg.norm(centers - mean, axis=1))]  # on the region, even for a ring
        size = np.ptp(mesh.vertices[mesh.faces[faces]].reshape(-1, 3), axis=0)
        flat = float(mesh.area_faces[faces][angles > 80].sum()) / area > 0.8
        r = {"faces": faces, "area": area, "worst": float(angles.max()), "at": at, "size": size, "flat": flat}
        if flat:
            r.update(ceiling(mesh, faces))
        out.append(r)
    out.sort(key=lambda r: -r["area"])
    return mask, out


def ceiling(mesh, faces) -> dict:
    """How a flat ceiling is held: by walls below its edges on opposite sides (a bridge), on one
    side (a cantilever), or not at all. `reach` is how far its farthest point is from a wall."""
    inside = np.zeros(len(mesh.faces), bool)
    inside[faces] = True
    adj, shared = mesh.face_adjacency, mesh.face_adjacency_edges
    cross = inside[adj[:, 0]] != inside[adj[:, 1]]
    edges = shared[cross]
    held = _held(mesh, inside, mesh.vertices[edges])
    if not held.any():
        return {"held": "none", "reach": float(max(mesh.extents[:2]))}
    seg = mesh.vertices[edges[held]][:, :, :2]
    step = max(0.5, float(np.linalg.norm(seg[:, 1] - seg[:, 0], axis=1).sum()) / 3000)
    anchors = np.vstack([a + (b - a) * np.linspace(0, 1, int(np.linalg.norm(b - a) / step) + 2)[:, None] for a, b in seg])
    rng = np.random.default_rng(0)
    anchors = anchors[rng.choice(len(anchors), min(len(anchors), 3000), replace=False)]
    pts = trimesh.sample.sample_surface(mesh.submesh([faces], append=True), 300, seed=0)[0][:, :2]
    d = anchors[None, :, :] - pts[:, None, :]
    dist = np.linalg.norm(d, axis=2)
    near = d[np.arange(len(pts)), dist.argmin(axis=1)]
    u = near / np.maximum(np.linalg.norm(near, axis=1, keepdims=True), 1e-9)
    # Held from both sides when some wall lies across from the point, within 60° of straight
    # opposite its nearest wall. An end wall off to the side doesn't make a cantilever a bridge.
    both = (np.einsum("pad,pd->pa", d, u) < -0.5 * dist).any(axis=1)
    return {"held": "both" if both.mean() > 0.8 else "one", "reach": float(dist.min(axis=1).max())}


def _held(mesh, inside, edges) -> np.ndarray:
    """Which of a ceiling's edges have a wall going down from them: a face beside the edge,
    not part of the ceiling, that drops more than HOLD_DROP below it. Beside means within
    HOLD_REACH across, not only the face sharing the edge, because a pocket cut with a
    clay_negative has its edges rounded by the clearance ball, and the rounding's first
    facets barely drop."""
    mid, top = edges.mean(axis=1), edges[:, :, 2].max(axis=1)
    box = np.array([HOLD_REACH, HOLD_REACH, HOLD_REACH + HOLD_DROP])
    ids, counts = mesh.triangles_tree.intersection_v(mid - box, mid + [HOLD_REACH, HOLD_REACH, 0])
    ei = np.repeat(np.arange(len(edges)), np.asarray(counts, dtype=np.int64))
    ti = np.asarray(ids, dtype=np.int64)
    near = trimesh.triangles.closest_point(mesh.triangles[ti], mid[ei])
    beside = np.linalg.norm((near - mid[ei])[:, :2], axis=1) <= HOLD_REACH
    drops = mesh.triangles[ti][:, :, 2].min(axis=1) < top[ei] - HOLD_DROP
    held = np.zeros(len(edges), bool)
    held[ei[~inside[ti] & beside & drops]] = True
    return held


# --- thin walls ---------------------------------------------------------------


def thickness(mesh, points, normals, max_len) -> np.ndarray:
    """Distance from each surface point inward (along -normal) to where it leaves the solid.

    Rays are clipped to `max_len`, so candidate triangles come from a small box per ray: far
    faster than trimesh's unbounded ray casting when embree isn't installed. inf means thicker."""
    out = np.full(len(points), np.inf)
    surface = mesh.triangles_tree, mesh.triangles, mesh.face_normals
    ray_batch = max(1, min(256, 8_000_000 // max(1, len(mesh.faces))))
    for start in range(0, len(points), ray_batch):
        stop = start + ray_batch
        _thickness_batch(
            surface, points[start:stop], normals[start:stop], max_len, out[start:stop]
        )
    return out


def _thickness_batch(surface, points, normals, max_len, out):
    tree, faces, face_normals = surface
    eps = 1e-3
    a = points - normals * eps
    b = points - normals * max_len
    ids, counts = tree.intersection_v(np.minimum(a, b), np.maximum(a, b))
    rays = np.repeat(np.arange(len(points)), np.asarray(counts, dtype=np.int64))
    triangles = np.asarray(ids, dtype=np.int64)
    # Bound both the tree query and intersection arrays under the worker's AS limit.
    for start in range(0, len(triangles), 65_536):
        ri, ti = rays[start : start + 65_536], triangles[start : start + 65_536]
        d = -normals[ri]
        tri = faces[ti]
        e1, e2 = tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0]
        p = np.cross(d, e2)
        det = np.einsum("ij,ij->i", e1, p)
        ok = np.abs(det) > 1e-12
        inv = np.where(ok, 1 / np.where(ok, det, 1), 0)
        s = a[ri] - tri[:, 0]
        u = np.einsum("ij,ij->i", s, p) * inv
        q = np.cross(s, e1)
        v = np.einsum("ij,ij->i", d, q) * inv
        t = np.einsum("ij,ij->i", e2, q) * inv
        # Reject inward-facing hits and far faces more than 30 degrees from parallel.
        facing = np.einsum("ij,ij->i", face_normals[ti], d) > WALL_PARALLEL
        hit = (
            ok
            & facing
            & (u >= -1e-9)
            & (v >= -1e-9)
            & (u + v <= 1 + 1e-9)
            & (t > 0)
            & (t <= max_len)
        )
        np.minimum.at(out, ri[hit], t[hit] + eps)


def _clusters(points, radius) -> list[np.ndarray]:
    if len(points) == 0:
        return []
    pairs = cKDTree(points).query_pairs(radius, output_type="ndarray")
    g = sparse.coo_matrix((np.ones(len(pairs)), (pairs[:, 0], pairs[:, 1])), shape=(len(points),) * 2)
    n, labels = sparse.csgraph.connected_components(g, directed=False)
    return [np.nonzero(labels == i)[0] for i in range(n)]


def thin_walls(mesh, min_wall) -> tuple[np.ndarray, list[dict]]:
    n = int(np.clip(mesh.area, *THIN_SAMPLES))
    pts, fi = trimesh.sample.sample_surface(mesh, n, seed=7)
    t = thickness(mesh, pts, mesh.face_normals[fi], min_wall - WALL_TOL_MM)
    thin = np.isfinite(t)
    per_sample = mesh.area / n
    out = []
    for idx in _clusters(pts[thin], THIN_CLUSTER_MM):
        if len(idx) < 3:  # a lone sample is usually a sharp edge, not a wall
            continue
        cp, ct = pts[thin][idx], t[thin][idx]
        out.append({"area": len(idx) * per_sample, "min": float(ct.min()), "median": float(np.median(ct)), "at": cp[ct.argmin()], "size": np.ptp(cp, axis=0), "samples": len(idx)})
    out.sort(key=lambda r: -r["area"])
    # colour faces where most samples are thin, so one thin corner doesn't paint a big face
    faces = np.zeros(len(mesh.faces), bool)
    total = np.bincount(fi, minlength=len(mesh.faces))
    bad = np.bincount(fi[thin], minlength=len(mesh.faces))
    faces[(bad > 0) & (bad >= 0.3 * total)] = True
    return faces, out


# --- islands ---------------------------------------------------------------


def floating_bodies(mesh, bed) -> list[dict]:
    """Solid pieces that neither touch the bed nor touch (or overlap) a piece that does.

    Shells with negative volume are cavities inside another piece, not pieces."""
    groups = pieces(mesh)
    if len(groups) < 2:
        return []
    bodies = [(g, mesh.submesh([g], append=True)) for g in groups]
    bodies = [(g, b) for g, b in bodies if b.volume > 1e-6 or not b.is_watertight]
    n = len(bodies)
    links = []
    for i in range(n):
        for j in range(i + 1, n):
            (_, a), (_, b) = bodies[i], bodies[j]
            if np.any(np.maximum(a.bounds[0], b.bounds[0]) > np.minimum(a.bounds[1], b.bounds[1]) + 0.1):
                continue
            # Probe with the smaller piece: a sparse sample of the big one can miss a small neighbour.
            if len(a.vertices) > len(b.vertices):
                a, b = b, a
            probe = a.vertices[:: max(1, len(a.vertices) // 200)]
            _, dist, _ = trimesh.proximity.closest_point(b, probe)
            if dist.min() <= 0.1 or b.contains(probe[:20]).any():
                links.append((i, j))
    g = sparse.coo_matrix((np.ones(len(links)), ([i for i, _ in links], [j for _, j in links])), shape=(n, n))
    _, labels = sparse.csgraph.connected_components(g, directed=False)
    out = []
    for c in np.unique(labels):
        members = [bodies[i] for i in np.nonzero(labels == c)[0]]
        if any(b.bounds[0][2] <= bed + BED_TOL for _, b in members):
            continue
        verts = np.vstack([b.vertices for _, b in members])
        out.append(
            {
                "gap": float(verts[:, 2].min() - bed),
                "volume": float(sum(abs(b.volume) for _, b in members)),
                "at": verts[verts[:, 2].argmin()],
                "size": np.ptp(verts, axis=0),
                "faces": np.concatenate([f for f, _ in members]),
            }
        )
    return out


def fused_pieces(mesh) -> list[dict]:
    """Pairs of separate solid pieces that come within FUSE_MM of each other, with the gap and
    the spot: meant to move apart (a print-in-place hinge), they print stuck together."""
    groups = pieces(mesh)
    if not 2 <= len(groups) <= FUSE_MAX_PIECES:
        return []
    solids = []
    for g in groups:
        sub = mesh.submesh([g], append=True)
        try:
            m = to_manifold(sub)
        except Exception:
            continue
        if m.is_empty() or m.volume() < 1.0:  # a cavity's inner shell has negative volume
            continue
        solids.append((sub, m))
    out = []
    for i in range(len(solids)):
        for j in range(i + 1, len(solids)):
            (a, ma), (b, mb) = solids[i], solids[j]
            if np.any(np.maximum(a.bounds[0], b.bounds[0]) > np.minimum(a.bounds[1], b.bounds[1]) + FUSE_MM):
                continue
            gap = float(ma.min_gap(mb, 2 * FUSE_MM))
            if gap >= FUSE_MM:
                continue
            d, k = cKDTree(b.vertices).query(a.vertices)
            n = int(np.argmin(d))
            out.append({"gap": gap, "at": (a.vertices[n] + b.vertices[k[n]]) / 2})
    return out


def midair_starts(mesh, bed) -> list[dict]:
    """Lowest points of downward-hanging features: the slicer has to start them on nothing.

    A vertex (or a flat plateau of vertices) with no lower neighbour is a local minimum. Where
    the surface there faces down, solid material begins above empty space."""
    z = mesh.vertices[:, 2]
    zq = np.round(z / 1e-3)
    e = mesh.edges_unique
    dz = zq[e[:, 0]] - zq[e[:, 1]]
    has_lower = np.zeros(len(z), bool)
    has_lower[e[dz > 0, 0]] = True
    has_lower[e[dz < 0, 1]] = True
    flat = e[dz == 0]
    g = sparse.coo_matrix((np.ones(len(flat)), (flat[:, 0], flat[:, 1])), shape=(len(z), len(z)))
    _, labels = sparse.csgraph.connected_components(g, directed=False)
    plateau_lower = np.bincount(labels, weights=has_lower, minlength=labels.max() + 1) > 0
    down = mesh.vertex_normals[:, 2] < -0.3
    cand = ~plateau_lower[labels] & down & (z > bed + BED_TOL)
    out = []
    lowest_first = np.unique(labels[cand][np.argsort(z[cand])], return_index=True)
    for lab in lowest_first[0][np.argsort(lowest_first[1])][:40]:  # each check walks every edge
        v = np.nonzero((labels == lab) & cand)[0]
        if _shallow(z, e, v, HANG_TOL):
            continue
        mean = mesh.vertices[v].mean(axis=0)
        at = mesh.vertices[v[np.argmin(np.linalg.norm(mesh.vertices[v] - mean, axis=1))]]
        out.append({"at": at, "height": float(at[2] - bed), "vertices": v})
    out.sort(key=lambda r: r["height"])
    return out


def _shallow(z, edges, v, tol) -> bool:
    """True when the minimum at vertices `v` reaches lower surface without climbing more than
    `tol`: a tessellation dip where a feature joins the body, not a feature hanging in the air."""
    z0 = z[v].min()
    inside = z <= z0 + tol
    ee = edges[inside[edges[:, 0]] & inside[edges[:, 1]]]
    g = sparse.coo_matrix((np.ones(len(ee)), (ee[:, 0], ee[:, 1])), shape=(len(z), len(z)))
    _, lab = sparse.csgraph.connected_components(g, directed=False)
    return bool((z[lab == lab[v[0]]] < z0 - 1e-6).any())


# --- bed contact and tall thin features ------------------------------------


def bed_contact(mesh, bed) -> tuple[float, float, np.ndarray]:
    """Area resting on the bed, and the footprint (convex hull of the part seen from above)."""
    on_bed = (mesh.vertices[mesh.faces][:, :, 2].max(axis=1) <= bed + BED_TOL) & (mesh.face_normals[:, 2] < -0.9)
    area = float((mesh.area_faces[on_bed] * -mesh.face_normals[on_bed, 2]).sum())
    try:
        footprint = float(Polygon(mesh.vertices[:, :2]).convex_hull.area)
    except ValueError:
        footprint = 0.0
    return area, footprint, on_bed


def tall_thin(mesh, bed) -> list[dict]:
    """Columns traced up through horizontal slices whose height is more than TALL_RATIO widths.

    Width is the geometric mean of the column's footprint sides: a long thin wall is braced
    along its length, a pin isn't."""
    top = mesh.bounds[1][2]
    height = top - bed
    if height < 5:
        return []
    n = int(np.clip(height, 12, 60))
    dz = height / n
    levels = bed + dz * (np.arange(n) + 0.5)
    sections = mesh.section_multiplane(plane_origin=[0, 0, 0], plane_normal=[0, 0, 1], heights=levels)
    columns, prev = [], []
    for k, sec in enumerate(sections):
        polys = []
        if sec is not None:
            for p in sec.polygons_full:
                if p.area < 0.05:
                    continue
                with np.errstate(divide="ignore", invalid="ignore"):  # shapely warns on collinear runs
                    rect = np.asarray(p.minimum_rotated_rectangle.exterior.coords)[:4]
                sides = sorted([np.linalg.norm(rect[1] - rect[0]), np.linalg.norm(rect[2] - rect[1])])
                polys.append({"poly": p, "sides": sides, "col": None})
        for p in polys:
            parents = [q for q in prev if q["poly"].intersects(p["poly"])]
            q = parents[0] if len(parents) == 1 else None
            only_child = q is not None and sum(1 for o in polys if o["poly"].intersects(q["poly"])) == 1
            if only_child and math.sqrt(q["sides"][0] * q["sides"][1]) <= 1.5 * math.sqrt(p["sides"][0] * p["sides"][1]) + 0.5:
                p["col"] = q["col"]
            else:
                p["col"] = len(columns)
                columns.append([])
            c = p["poly"].centroid
            columns[p["col"]].append((levels[k], p["sides"], (c.x, c.y)))
        prev = polys
    out = []
    for col in columns:
        h = len(col) * dz
        short = float(np.median([s[0] for _, s, _ in col]))
        long = float(np.median([s[1] for _, s, _ in col]))
        width = math.sqrt(short * long)
        if h >= 10 and width > 0 and h / width > TALL_RATIO:
            z, _, (x, y) = col[len(col) // 2]
            out.append({"height": h, "short": short, "long": long, "ratio": h / width, "at": np.array([x, y, z]), "z0": col[0][0] - dz / 2})
    out.sort(key=lambda r: -r["ratio"])
    return out


# --- report ---------------------------------------------------------------


def _in_boxes(p, boxes, grow=FLEX_GROW_MM) -> bool:
    return any(all(lo[k] - grow <= p[k] <= hi[k] + grow for k in range(3)) for lo, hi in boxes)


def analyze_part(mesh, min_wall=1.2, max_overhang=45.0, on_bed=False, flex_boxes=None) -> dict:
    """Everything is measured on the mesh without its slivers, returned as `mesh`. With `on_bed`,
    that mesh first moves down (or up) so its lowest point is z = 0, which makes every z in the
    report a height above the bed; a part turned for printing needs that. `placed` is the move."""
    mesh, slivers, facet_indices = without_slivers(mesh, with_indices=True)
    placed = None
    if on_bed:
        placed = np.eye(4)
        placed[2, 3] = -float(mesh.bounds[0][2])
        mesh = mesh.copy()
        mesh.apply_transform(placed)
    bed = float(mesh.bounds[0][2])
    # A floating piece is one problem, not also an overhang and a mid-air start.
    floating = floating_bodies(mesh, bed)
    float_faces = np.zeros(len(mesh.faces), bool)
    for b in floating:
        float_faces[b["faces"]] = True
    float_verts = np.zeros(len(mesh.vertices), bool)
    float_verts[mesh.faces[float_faces]] = True
    starts = [s for s in midair_starts(mesh, bed) if not float_verts[s["vertices"]].any()]
    over_mask, over = overhangs(mesh, bed, max_overhang, skip=float_faces)
    thin_mask, thin = thin_walls(mesh, min_wall)
    # Thin on purpose: hinge webs, fins and prongs the mechanics check measured and checks
    # for strain (docs/COMPLIANCE.md 10.5). Their boxes are in the mesh's frame before
    # `placed`, which moves them with the mesh.
    boxes = [(np.asarray(lo, float), np.asarray(hi, float)) for lo, hi in (flex_boxes or [])]
    if placed is not None:
        boxes = [(lo + placed[:3, 3], hi + placed[:3, 3]) for lo, hi in boxes]
    flexing = [r for r in thin if _in_boxes(r["at"], boxes)]
    thin = [r for r in thin if not _in_boxes(r["at"], boxes)]
    contact, footprint, _ = bed_contact(mesh, bed)
    towers = tall_thin(mesh, bed)
    fused = fused_pieces(mesh)

    issues = []

    def add(kind, detail, where):
        issues.append({"kind": kind, "detail": detail, "where": _pt(where)})

    for b in floating:
        add("island", f"separate piece floating {b['gap']:.1f} mm above the bed ({b['volume']:.0f} mm³, {_dims(b['size'])}); nothing holds it up", b["at"])
    start_of = {}
    for s in starts[:MAX_LISTED]:
        start_of.update((int(v), len(issues) + 1) for v in s["vertices"])
        add("island", f"a feature hangs down to z = {s['at'][2]:.1f} ({s['height']:.1f} mm above the bed) and starts printing on nothing; it needs support", s["at"])
    for r in over[:MAX_LISTED]:
        shape = _ceiling_words(r) if r["flat"] else f"slope up to {r['worst']:.0f}° from vertical"
        linked = sorted({start_of[int(v)] for v in np.unique(mesh.faces[r["faces"]]) if int(v) in start_of})
        also = f"; its lowest point is island {', '.join(map(str, linked))}" if linked else ""
        add("overhang", f"{r['area']:.0f} mm² {shape} at z = {r['at'][2]:.1f}{also}", r["at"])
    for r in thin[:MAX_LISTED]:
        add("thin_wall", f"wall {r['min']:.2f} mm thin (median {r['median']:.2f} mm) over about {r['area']:.0f} mm², under the {min_wall:g} mm minimum", r["at"])
    for t in towers[:MAX_LISTED]:
        add("tall_thin", f"column {t['height']:.0f} mm tall and {t['short']:.1f} x {t['long']:.1f} mm across (ratio {t['ratio']:.0f}:1) from z = {t['z0']:.0f}; it may wobble or snap while printing", t["at"])
    for f in fused[:MAX_LISTED]:
        add(
            "fused",
            f"two separate pieces come {f['gap']:.2f} mm apart, under the {FUSE_MM:g} mm a slicer keeps open, so they print stuck together; "
            "if they must move (a print-in-place hinge), open the gap to 0.3 mm",
            f["at"],
        )
    if contact < 30 or (footprint > 0 and contact < 0.02 * footprint):
        where = mesh.vertices[mesh.vertices[:, 2].argmin()]
        add("bed_contact", f"only {contact:.0f} mm² rests on the bed (footprint {footprint:.0f} mm²); it may tip or detach, so add a brim or a flat base", where)

    return {
        "mesh": mesh,
        "facet_indices": facet_indices,
        "placed": placed,
        "bed": bed,
        "issues": issues,
        "masks": {"overhang": over_mask, "thin_wall": thin_mask},
        "floating": floating,
        "starts": starts,
        "stats": {
            "size_mm": _pt(mesh.extents),
            "bed_z": round(bed, 2),
            "overhang_mm2": round(float(sum(r["area"] for r in over)), 1),
            "overhang_regions": len(over),
            "thin_wall_mm2": round(float(sum(r["area"] for r in thin)), 1),
            "thin_by_design": len(flexing),
            "thinnest_mm": round(min(r["min"] for r in thin), 2) if thin else None,
            "bodies": int(mesh.body_count),
            "slivers": slivers,
            "floating_bodies": len(floating),
            "midair_starts": len(starts),
            "bed_contact_mm2": round(contact, 1),
            "footprint_mm2": round(footprint, 1),
            "tall_thin": len(towers),
            "fused_pairs": len(fused),
            "watertight": closed(mesh),
        },
        "over": over,
        "thin": thin,
        "towers": towers,
    }


def _dims(v) -> str:
    return " x ".join(f"{x:.0f}" for x in v) + " mm"


def _needs_support(r) -> bool:
    if not r["flat"]:
        return r["worst"] > 60
    if r["held"] == "both":
        return 2 * r["reach"] > BRIDGE_OK
    return r["held"] == "none" or r["reach"] > LEDGE_OK


def _ceiling_words(r) -> str:
    dims = _dims(r["size"][:2])
    if r["held"] == "none":
        return f"flat ceiling {dims} with no wall under any edge; it needs support"
    if r["held"] == "one":
        verdict = "it needs support" if _needs_support(r) else "short enough to print"
        return f"flat ceiling {dims} sticking out {r['reach']:.0f} mm from the wall it hangs off (a cantilever); {verdict}"
    verdict = "too long to bridge reliably" if _needs_support(r) else f"bridges up to {BRIDGE_OK:g} mm usually print fine"
    return f"flat ceiling {dims} bridging about {2 * r['reach']:.0f} mm between walls; {verdict}"


def summary(name, a, min_wall, max_overhang) -> str:
    s, issues = a["stats"], a["issues"]
    lines = [f"Printability of {name}: {_dims(s['size_mm'])} (X x Y x Z), printed as it sits with the bed at z = {s['bed_z']:g}."]
    if s["slivers"]:
        lines.append(f"Ignored {s['slivers']} zero-volume sliver piece(s): flat or thin to nothing, they print nothing.")
    if not s["watertight"]:
        lines.append("The mesh is not watertight, so thickness and island checks may be off.")
    lines.append(
        f"Overhangs steeper than {max_overhang:g}° from vertical: {s['overhang_mm2']:.0f} mm² in {s['overhang_regions']} region(s)."
        + (" The biggest ones are listed below; the rest are small." if s["overhang_regions"] > MAX_LISTED else "")
    )
    lines.append(
        f"Walls thinner than {min_wall:g} mm: " + (f"about {s['thin_wall_mm2']:.0f} mm², thinnest {s['thinnest_mm']} mm." if s["thinnest_mm"] is not None else "none found.")
    )
    if s.get("thin_by_design"):
        lines.append(f"Left out {s['thin_by_design']} thin region(s) inside compliant features the mechanics check measured (hinge webs, fins, prongs): thin by design, checked for strain there.")
    isl = s["floating_bodies"] + s["midair_starts"]
    lines.append(f"Islands: {isl} ({s['floating_bodies']} floating piece(s), {s['midair_starts']} feature(s) starting in mid-air)." if isl else "Islands: none; every feature grows up from the bed.")
    lines.append(f"Bed contact: {s['bed_contact_mm2']:.0f} mm² of a {s['footprint_mm2']:.0f} mm² footprint.")
    lines.append(f"Tall thin features (height over {TALL_RATIO:g}x width): {s['tall_thin'] or 'none'}.")
    if issues:
        lines.append("Issues, numbered as in the image (where = [x, y, z] mm):")
        lines += [f"{i}. {it['kind']}: {it['detail']} at {it['where']}" for i, it in enumerate(issues, 1)]
    needs_support = any(it["kind"] == "island" for it in issues) or any(_needs_support(r) for r in a["over"])
    if not issues:
        lines.append("Verdict: prints as is, no supports needed.")
    elif needs_support:
        lines.append("Verdict: needs supports (or a new orientation or design change) where marked.")
    else:
        lines.append("Verdict: printable, but check the marked spots.")
    return "\n".join(lines)


def _offset_faces(mesh, faces, by) -> trimesh.Trimesh:
    """The given faces as their own mesh, nudged out along their normals so they draw on top."""
    tris = mesh.triangles[faces] + mesh.face_normals[faces][:, None, :] * by
    return trimesh.Trimesh(tris.reshape(-1, 3), np.arange(len(faces) * 3).reshape(-1, 3), process=False)


def picture(mesh, part_path, a, out, min_wall, max_overhang, placed=None) -> str:
    """The part from above and below with problem faces coloured. When there are problems the
    part is a ghost, so faces hidden behind it (a ceiling under a shelf) still show.
    `placed` moves the file at part_path to where `mesh` is (default: it already is)."""
    diag = float(np.linalg.norm(mesh.extents))
    nudge = max(0.05, 0.002 * diag)
    eye = np.eye(4)
    layers = [
        ("overhang", f"Overhang > {max_overhang:g}°", np.nonzero(a["masks"]["overhang"])[0]),
        ("thin_wall", f"Thinner than {min_wall:g} mm", np.nonzero(a["masks"]["thin_wall"])[0]),
        ("island", "Island (floating or starts in mid-air)", np.concatenate([f["faces"] for f in a["floating"]] or [np.zeros(0, int)])),
    ]
    with tempfile.TemporaryDirectory(prefix="clay-print-") as tmp:
        objs = []
        for kind, label, faces in layers:
            parts = [_offset_faces(mesh, faces, nudge)] if len(faces) else []
            if kind == "island":
                r = max(0.8, 0.012 * diag)
                parts += [trimesh.creation.icosphere(subdivisions=2, radius=r).apply_translation(s["at"]) for s in a["starts"][:MAX_LISTED]]
            if parts:
                p = Path(tmp) / f"{kind}.stl"
                trimesh.util.concatenate(parts).export(p)
                objs.append(Obj(kind, label, p, eye, _rgb(kind), 1.0, False, mesh.vertices[:1]))
        part = Obj("part", "Part", Path(part_path).resolve(), eye if placed is None else placed, _rgb("part"), 0.45 if objs else 1.0, False, mesh.vertices)
        kinds = {it["kind"] for it in a["issues"]}
        dots = [(label, _rgb(k)) for k, label in (("tall_thin", "Tall thin feature"), ("bed_contact", "Bed contact")) if k in kinds]
        markers = [{"at": it["where"], "label": str(i), "color": COLORS[it["kind"]]} for i, it in enumerate(a["issues"], 1)]
        views = [
            {"title": "From above", "azimuth": -60, "elevation": 35, "fit": ["part"], "zoom": 1.0, "ortho": False},
            {"title": "From below", "azimuth": 120, "elevation": -65, "fit": ["part"], "zoom": 1.0, "ortho": False},
        ]
        notes = [f"Printed as it sits: the bed is z = {a['bed']:g}. Numbered dots are the issues in the summary, drawn on top even where the spot is hidden."]
        render([part, *objs], views, out, size=(1200, 760), markers=markers, notes=notes, dots=dots)
    return str(out)


def _rgb(kind):
    h = COLORS[kind].lstrip("#")
    return tuple(int(h[i : i + 2], 16) for i in (0, 2, 4))


def facet_mask(mesh_path, source, analysis, transform, rotate, max_overhang):
    """Measured faces in original STL order, including the exact print-space normals."""
    mesh = analysis["mesh"]
    selected = np.nonzero(analysis["masks"]["overhang"])[0]
    normals = mesh.face_normals[selected]
    return {
        "version": 1,
        "mesh_h": hashlib.sha256(Path(mesh_path).read_bytes()).hexdigest(),
        "facet_count": len(source.faces),
        "rotate": list(rotate),
        "print_transform": transform.ravel().tolist(),
        "max_overhang_deg": max_overhang,
        "facets": analysis["facet_indices"][selected].tolist(),
        "normals": normals.tolist(),
        "angles_deg": np.degrees(np.arcsin(np.clip(-normals[:, 2], -1, 1))).tolist(),
    }


def printability(mesh_path, out_dir, min_wall=1.2, max_overhang=45.0, on_bed=False, flex_boxes=None, rotate=None) -> dict:
    """`on_bed` and `flex_boxes` as in analyze_part."""
    rotate = [0.0, 0.0, 0.0] if rotate is None else rotate
    if not isinstance(rotate, (list, tuple)) or len(rotate) != 3 or not all(isinstance(v, (int, float)) and math.isfinite(v) for v in rotate):
        raise UserError("rotate must contain three finite degrees")
    # process=False keeps STL facet order. Vertex merging supports adjacency without
    # removing or reordering faces, unlike a fresh OpenSCAD render of a turned STL.
    source = mesh_input.load(mesh_path, force="mesh", process=False)
    if not len(source.faces) or not np.isfinite(source.vertices).all():
        raise UserError("mesh must contain finite triangles")
    transform = trimesh.transformations.euler_matrix(*np.radians(rotate), axes="sxyz")
    mesh = source.copy()
    mesh.apply_transform(transform)
    mesh.merge_vertices()
    log(f"checking {mesh_path}: {len(mesh.faces)} triangles")
    a = analyze_part(mesh, min_wall, max_overhang, on_bed, flex_boxes)
    if a["placed"] is not None:
        transform = a["placed"] @ transform
    out_dir = Path(out_dir).expanduser()
    out_dir.mkdir(parents=True, exist_ok=True)
    image = replace(out_dir / "printability.png", lambda tmp: picture(a["mesh"], mesh_path, a, tmp, min_wall, max_overhang, transform))
    mask = facet_mask(mesh_path, source, a, transform, rotate, max_overhang)
    mask_bytes = json.dumps(mask, allow_nan=False).encode()
    mask_h = hashlib.sha256(mask_bytes).hexdigest()
    mask_path = replace(out_dir / f"mask-{mask_h}.json", lambda tmp: tmp.write_bytes(mask_bytes))
    mask_ref = {k: v for k, v in mask.items() if k not in ("facets", "normals", "angles_deg")}
    mask_ref.update(path=str(mask_path.resolve()), h=mask_h)
    return {
        "facet_mask": mask_ref,
        "summary": summary(Path(mesh_path).name, a, min_wall, max_overhang),
        "issues": a["issues"],
        "stats": a["stats"],
        "image": str(Path(image).resolve()),
    }
