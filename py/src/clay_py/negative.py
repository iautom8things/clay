"""Negative space for clay_negative(): a fixture grown by its clearance and swept along its motion.

A part subtracts this solid from its body, so it must never miss space the
fixture passes through. Every approximation below errs toward cutting more;
`method` says which ones were used, and `warnings` names, in plain words, the
ones that change the pocket enough for a user to care.

- Where the fixture keeps its rotation (no motion, or the straight runs of any
  path): the exact Minkowski sum of the fixture with the clearance ball swept
  along each straight segment, so a hollow or a notch the fixture never passes
  through stays empty. Big meshes are simplified first, and the measured
  deviation is added to the growth.
- A convex fixture: hulls of consecutive poses with the ball baked in; rotations
  get extra poses until the arc bulges less than TOL.
- Where a non-convex fixture turns: split into convex pieces, each hulled pose to
  pose. A piece's hull fills its hollows, so splitting goes on until no hull
  reaches more than PIECE_TOL past its piece; a thin shell (a cup, a bowl, a ring)
  takes a hundred pieces or more. `method` gives the deepest fill left.

Hulls come from Qhull: Manifold's own hull (3.5) can leave a point it was given
0.15 mm outside, which made pockets tighter than asked. Afterwards the fixture is
measured inside the result, so a pocket that still came out tight is reported.

Poses are 4x4 row-major matrices (docs/SCENES.md), fixture-local to part frame.
"""

import heapq
import json
import math
from collections import defaultdict
from pathlib import Path

import numpy as np
import trimesh
from manifold3d import Error, Manifold, Mesh64, OpType
from scipy.spatial import ConvexHull, QhullError, cKDTree
from scipy.spatial.transform import Rotation

from clay_py import mesh_input
from clay_py.events import UserError, log, progress

TOL = 0.05  # mm; the slack each approximation may take, always added to the cut
MAX_MOVE = 0.5  # mm a simplified fixture may move before we pay for more triangles
PIECE_TOL = 0.25  # mm a convex piece's hull may reach past the piece
MAX_PIECES = 256  # a mug with 2 mm walls uses all of them and keeps hollows under 2 mm
BUDGET = 25_000  # triangles; the exact sum takes about 0.5 s per 1000 of them, and splitting slows down too
MAX_TRIANGLES = 150_000
SAMPLES = 20_000
MIN_INSIDE = 0.93  # a pocket whose measured gap is below this share of the clearance is reported
SHORT = 0.98  # a measured gap below this share of the clearance gets one more pass, grown by the shortfall
# Qhull options, tried in turn until the hull is a valid solid: scaling to the unit box (QbB) can
# leave a zero-area sliver in a triangulated flat facet that defeats the winding fix; a joggled
# hull (QJ) has no flat facets, and holds the points to about 1e-14 mm.
QHULL = ("QbB Pp Qt", "Pp Qt", "Pp QJ")
# Unit icosphere with 42 vertices, scaled out until its faces touch the unit sphere: growing
# by it covers the clearance in every direction, and overshoots by up to 7% toward its
# vertices (six of them on the axes).
_ICOSPHERE = trimesh.creation.icosphere(subdivisions=1)
BALL_INRADIUS = float(np.einsum("ij,ij->i", _ICOSPHERE.face_normals, _ICOSPHERE.triangles_center).min())
BALL_OVERSHOOT = 1 / BALL_INRADIUS  # the gap is between clearance and this times clearance
BALL = _ICOSPHERE.vertices * BALL_OVERSHOOT


# --- conversion and loading ------------------------------------------------


def to_manifold(mesh: trimesh.Trimesh) -> Manifold:
    return Manifold(Mesh64(np.asarray(mesh.vertices, np.float64), np.asarray(mesh.faces, np.uint64)))


def to_trimesh(solid: Manifold) -> trimesh.Trimesh:
    m = solid.to_mesh64()  # read-only views; copy so trimesh can edit them in place
    return trimesh.Trimesh(np.array(m.vert_properties[:, :3]), np.array(m.tri_verts, dtype=np.int64), process=False)


def vertices(solid: Manifold) -> np.ndarray:
    return np.asarray(solid.to_mesh64().vert_properties)[:, :3]


def _solid(mesh: trimesh.Trimesh) -> Manifold | None:
    """The mesh as a manifold solid, turned right side out if its winding was inverted; None if it isn't one."""
    solid = to_manifold(mesh)
    if solid.is_empty() or solid.status() != Error.NoError:
        return None
    if solid.volume() < 0:
        solid = to_manifold(trimesh.Trimesh(mesh.vertices, mesh.faces[:, ::-1], process=False))
    return solid if solid.volume() > 0 else None


def boundary_loops(mesh: trimesh.Trimesh) -> list[list[int]] | None:
    """Open edges chained into simple directed cycles; None when they don't close up."""
    edges = mesh.edges  # directed, in face winding order
    _, inverse, counts = np.unique(np.sort(edges, axis=1), axis=0, return_inverse=True, return_counts=True)
    boundary = edges[counts[inverse.ravel()] == 1]
    if not np.array_equal(np.sort(boundary[:, 0]), np.sort(boundary[:, 1])):
        return None  # some vertex has more open edges in than out
    following = defaultdict(list)
    for a, b in boundary.tolist():
        following[a].append(b)
    loops = []
    for start in list(following):
        while following[start]:
            # walk until a vertex repeats, cut that cycle off, carry on from there;
            # holes that touch at one vertex come out as separate loops
            path, seen = [start], {start: 0}
            while following[path[-1]]:
                v = following[path[-1]].pop()
                if v not in seen:
                    seen[v] = len(path)
                    path.append(v)
                    continue
                i = seen[v]
                loops.append(path[i:])
                for u in path[i + 1 :]:
                    del seen[u]
                del path[i + 1 :]
    return loops


def fill_holes(mesh: trimesh.Trimesh) -> int:
    """Close every boundary loop with a fan around its centroid. Returns the number of loops closed."""
    loops = boundary_loops(mesh)
    if not loops:
        return 0
    centers, fans = [], []
    for loop in loops:
        ring = np.array(loop)
        # each open edge a->b gets the triangle b->a->center, matching its neighbour's winding
        center = len(mesh.vertices) + len(centers)
        centers.append(mesh.vertices[ring].mean(axis=0))
        fans.append(np.column_stack([np.roll(ring, -1), ring, np.full(len(ring), center)]))
    mesh.vertices = np.vstack([mesh.vertices, centers])
    mesh.faces = np.vstack([mesh.faces, *fans])
    return len(loops)


def load_solid(path) -> tuple[Manifold, str | None]:
    """A manifold solid from a mesh file, plus a note when it had to be repaired or replaced."""
    if not Path(path).is_file():
        raise UserError(f"mesh not found: {path}")
    mesh = mesh_input.load(path, force="mesh")
    if not isinstance(mesh, trimesh.Trimesh) or len(mesh.faces) == 0:
        raise UserError(f"{path} contains no triangles")
    solid = _solid(mesh)
    if solid is not None:
        return solid, None

    name = Path(path).name
    mesh = mesh.copy()
    mesh.merge_vertices()
    mesh.update_faces(mesh.nondegenerate_faces())
    mesh.update_faces(mesh.unique_faces())
    mesh.remove_unreferenced_vertices()
    trimesh.repair.fix_winding(mesh)
    holes = fill_holes(mesh)
    trimesh.repair.fix_normals(mesh)
    solid = _solid(mesh)
    if solid is not None:
        return solid, f"{name} was not closed, filled {holes} hole{'s' * (holes != 1)}"
    log(f"{name}: not a closed solid after repair, using its convex hull")
    return hull(np.asarray(mesh.vertices)), f"{name} is not a closed solid, used its convex hull"


def load_poses(path) -> list[np.ndarray]:
    if not Path(path).is_file():
        raise UserError(f"poses file not found: {path}")
    data = json.loads(Path(path).read_text())
    rows = data.get("matrices") if isinstance(data, dict) else None
    if not rows:
        raise UserError(f'{path} needs {{"matrices": [[16 numbers], ...]}} with at least one pose')
    return [matrix(m, f"pose {i}") for i, m in enumerate(rows)]


def matrix(values, what: str) -> np.ndarray:
    a = np.asarray(values, dtype=np.float64)
    if a.shape not in ((16,), (4, 4)) or not np.isfinite(a).all():
        raise UserError(f"{what} must be 16 finite numbers (a row-major 4x4 matrix)")
    return a.reshape(4, 4)


# --- hulls -------------------------------------------------------------------


def hull(points: np.ndarray) -> Manifold:
    """The convex hull of points as a solid, from Qhull."""
    points = np.asarray(points, np.float64)
    for options in QHULL:
        try:
            h = ConvexHull(points, qhull_options=options)
        except QhullError:
            continue  # flat or degenerate input
        tris = h.simplices.copy()
        a, b, c = points[tris[:, 0]], points[tris[:, 1]], points[tris[:, 2]]
        # Qhull's winding is arbitrary; its facet normals point out.
        inward = np.einsum("ij,ij->i", np.cross(b - a, c - a), h.equations[:, :3]) < 0
        tris[inward] = tris[inward][:, ::-1]
        used, index = np.unique(tris, return_inverse=True)
        solid = Manifold(Mesh64(points[used], index.reshape(-1, 3).astype(np.uint64)))
        if solid.status() == Error.NoError and solid.volume() > 0:
            return solid
    raise UserError(f"couldn't build a convex hull of {len(points)} points (flat or degenerate)")


def hull_volume(points: np.ndarray) -> float:
    """The volume of the points' convex hull; zero when they're flat. (Qhull's QbB would report it
    in its scaled coordinates.)"""
    try:
        return float(ConvexHull(points).volume)
    except QhullError:
        return 0.0


def hull_points(points: np.ndarray) -> np.ndarray:
    """Just the points on the convex hull, which is all a later hull needs."""
    try:
        return points[ConvexHull(points, qhull_options="QbB Pp").vertices]
    except QhullError:
        return points


def is_convex(solid: Manifold) -> bool:
    return hull(vertices(solid)).volume() - solid.volume() <= 1e-7 * solid.volume() + 1e-4


def _apply(m: np.ndarray, points: np.ndarray) -> np.ndarray:
    return points @ m[:3, :3].T + m[:3, 3]


# --- motion ----------------------------------------------------------------


def _same_rotation(a, b) -> bool:
    return np.allclose(a[:3, :3], b[:3, :3], atol=1e-7)


def merge_path(poses: list[np.ndarray]) -> list[np.ndarray]:
    """Drop repeated poses and the middle of straight, non-rotating stretches; the sweep is unchanged."""
    out = [poses[0]]
    for p in poses[1:]:
        if np.allclose(p, out[-1], atol=1e-7):
            continue
        if len(out) >= 2 and _same_rotation(out[-2], out[-1]) and _same_rotation(out[-1], p):
            u, v = out[-1][:3, 3] - out[-2][:3, 3], p[:3, 3] - out[-1][:3, 3]
            # the middle pose may go if it sits within 0.1 um of the line through its neighbours
            if u @ v > 0 and np.linalg.norm(np.cross(u, v)) <= 1e-4 * np.linalg.norm(u + v):
                out[-1] = p
                continue
        out.append(p)
    return out


def densify(poses: list[np.ndarray], corners: np.ndarray) -> tuple[list[np.ndarray], float]:
    """Add poses between rotating neighbours until no corner strays more than TOL from its chord.

    The hull of two poses covers the straight chord each point travels, but a
    rotating point follows an arc. Returns the poses and the largest remaining
    bulge (sagitta), which the caller adds to the growth radius.
    """
    out, bulge = [poses[0]], 0.0
    for a, b in zip(poses, poses[1:]):
        rel = np.linalg.inv(a) @ b
        rotvec = Rotation.from_matrix(rel[:3, :3]).as_rotvec()
        angle = float(np.linalg.norm(rotvec))
        if angle < 1e-9:
            out.append(b)
            continue
        radius = float(np.linalg.norm(np.cross(corners, rotvec / angle), axis=1).max())
        n = max(1, math.ceil(math.sqrt(radius * (1 - math.cos(angle / 2)) / TOL)))
        for k in range(1, n + 1):
            step = np.eye(4)
            step[:3, :3] = Rotation.from_rotvec(rotvec * k / n).as_matrix()
            step[:3, 3] = rel[:3, 3] * k / n
            out.append(a @ step)
        bulge = max(bulge, radius * (1 - math.cos(angle / n / 2)))
    return out, bulge


# --- geometry --------------------------------------------------------------


def grow_points(points: np.ndarray, radius: float) -> np.ndarray:
    """Every point offset by every ball vertex: the hull of these is the points' hull grown by the ball."""
    if radius <= 0:
        return points
    return (points[:, None, :] + BALL[None, :, :] * radius).reshape(-1, 3)


def fill_depth(solid: Manifold) -> tuple[float, np.ndarray]:
    """How far the solid's convex hull reaches past it (the deepest hollow a hull fills), and
    the point of the solid nearest that spot, the bottom of the hollow.

    Hull surface samples are measured to the solid's surface: first to dense samples of it,
    which only ever overstate a distance, then exactly for the farthest few.
    """
    mesh = to_trimesh(solid)
    try:
        shell = to_trimesh(hull(mesh.vertices))
    except UserError:
        return 0.0, mesh.vertices[0]  # flat: nothing for a hull to fill
    probes = np.vstack([shell.triangles_center, shell.sample(min(SAMPLES, 20 * len(shell.faces) + 2000), seed=0)])
    surface = np.vstack([mesh.vertices, mesh.triangles_center, mesh.sample(min(SAMPLES, 2 * len(mesh.faces) + 500), seed=0)])
    near, _ = cKDTree(surface).query(probes)
    top = np.argsort(near)[-128:]
    closest, exact, _ = trimesh.proximity.closest_point(mesh, probes[top])
    worst = int(np.argmax(exact))
    return float(exact[worst]), closest[worst]


def _best_split(solid: Manifold, at: np.ndarray) -> list[Manifold]:
    """Cut through the bottom of the deepest hollow, along whichever plane leaves the least hull volume."""
    verts = vertices(solid)
    _, _, principal = np.linalg.svd(verts[:: max(1, len(verts) // 5000)] - verts.mean(axis=0), full_matrices=False)
    best, best_score = None, math.inf
    for normal in [*np.eye(3), *principal]:
        a, b = solid.split_by_plane(tuple(normal), float(normal @ at))
        if min(abs(a.volume()), abs(b.volume())) <= 1e-6:
            continue  # nothing on one side, or only a face cut off flat
        score = hull_volume(vertices(a)) + hull_volume(vertices(b))
        if score < best_score:
            best, best_score = (a, b), score
    if best is None:  # no plane through that point cuts anything; halve the longest side instead
        lo, hi = np.array(solid.bounding_box()).reshape(2, 3)
        axis = int(np.argmax(hi - lo))
        best = solid.split_by_plane(tuple(np.eye(3)[axis]), float((lo[axis] + hi[axis]) / 2))
    return [p for half in best for p in half.decompose() if p.volume() > 1e-6]


def convex_pieces(solid: Manifold, tol: float = PIECE_TOL, max_pieces: int = MAX_PIECES) -> tuple[list[np.ndarray], float]:
    """Split the solid by planes until each piece's hull reaches at most tol past it.

    Returns each piece's hull vertices (together a superset of the solid) and the
    deepest fill left, which exceeds tol only when max_pieces ran out or a piece
    wouldn't split.
    """
    heap, order = [], 0
    for piece in solid.decompose():
        depth, at = fill_depth(piece)
        heapq.heappush(heap, (-depth, order, piece, at))
        order += 1
    done, filled = [], 0.0
    while heap:
        neg_depth, _, piece, at = heapq.heappop(heap)
        parts = [] if -neg_depth <= tol or len(done) + len(heap) + 2 > max_pieces else _best_split(piece, at)
        if len(parts) == 1 and abs(parts[0].volume() - piece.volume()) <= 1e-6:
            parts = []  # the cut only trimmed a flat face off: keep the piece rather than cut it forever
        if not parts:
            done.append(hull_points(vertices(piece)))
            filled = max(filled, -neg_depth)
            continue
        for part in parts:
            depth, deepest = fill_depth(part)
            heapq.heappush(heap, (-depth, order, part, deepest))
            order += 1
    return done, filled


def _decimate(solid: Manifold, mesh: trimesh.Trimesh, target: int) -> Manifold:
    """Quadric decimation keeps shapes about 3x closer than Manifold.simplify at the
    same triangle count, but can pinch the surface; then Manifold's own is used."""
    simpler = _solid(mesh.simplify_quadric_decimation(face_count=target))
    if simpler is not None:
        return simpler
    for tol in (0.02, 0.05, 0.1, 0.2, 0.4, 0.8, 1.6):
        simpler = solid.simplify(tol)
        if simpler.num_tri() <= target:
            break
    return simpler


def simplify(solid: Manifold, budget: int) -> tuple[Manifold, float]:
    """About `budget` triangles, plus how far the surface moved, measured rather than trusted.

    Scans can hide one spot that decimates badly and would inflate the whole
    negative, so a big move buys one retry at three times the budget.
    """
    original = to_trimesh(solid)
    points = np.vstack([original.vertices, original.triangles_center])
    if len(points) > SAMPLES:
        points = points[np.random.default_rng(0).choice(len(points), SAMPLES, replace=False)]
    best = (solid, 0.0)
    for target in (budget, 3 * budget):
        if solid.num_tri() <= target:
            return solid, 0.0
        simpler = _decimate(solid, original, target)
        _, dist, _ = trimesh.proximity.closest_point(to_trimesh(simpler), points)
        if best[0] is solid or dist.max() < best[1]:
            best = (simpler, float(dist.max()))
        if best[1] <= MAX_MOVE:
            break
    return best


def hull_sweep(pieces: list[np.ndarray], poses: list[np.ndarray], radius: float) -> Manifold:
    """Union over convex pieces of the hull of each consecutive pair of poses, grown by radius."""
    grown = [hull_points(grow_points(p, radius)) for p in pieces]
    if len(poses) == 1:
        shapes = [hull(_apply(poses[0], g)) for g in grown]
    else:
        shapes = [hull(np.vstack([_apply(a, g), _apply(b, g)])) for g in grown for a, b in zip(poses, poses[1:])]
    return Manifold.batch_boolean(shapes, OpType.Add)


def minkowski(solid: Manifold, kernel: np.ndarray) -> Manifold:
    """solid ⊕ hull(kernel), for a kernel around the origin: the solid, plus each of its triangles
    swept over the kernel as its own Qhull hull. Manifold's minkowski_sum works the same way with
    its own hulls, and took about 5 times as long."""
    k = hull_points(kernel)
    m = solid.to_mesh64()
    tris = np.asarray(m.vert_properties)[:, :3][np.asarray(m.tri_verts)]
    return Manifold.batch_boolean([solid, *(hull((t[:, None, :] + k[None, :, :]).reshape(-1, 3)) for t in tris)], OpType.Add)


def minkowski_sweep(solid: Manifold, offsets: list[np.ndarray], radius: float) -> Manifold:
    """The solid grown by the ball and moved along a polyline of offsets, exactly: its Minkowski
    sum with the ball swept along each straight segment, unioned. Each segment's kernel starts
    at the origin and the sum moves to where the segment starts, since a solid plus the sweep of
    its surface only fills the whole sum when the kernel holds the origin."""
    ball = BALL * max(radius, 1e-3)
    segments = list(zip(offsets, offsets[1:])) or [(offsets[0], offsets[0])]
    return Manifold.batch_boolean([minkowski(solid, np.vstack([ball, ball + (b - a)])).translate(tuple(a)) for a, b in segments], OpType.Add)


def inside_gap(fixture: Manifold, negative: Manifold, poses: list[np.ndarray], clearance: float) -> float:
    """How deep the fixture sits inside the negative: the smallest gap between it, at up to 8
    of the path's poses, and anything outside the negative."""
    lo, hi = np.array(negative.bounding_box()).reshape(2, 3)
    outside = Manifold.cube(tuple(hi - lo + 2)).translate(tuple(lo - 1)) - negative
    picks = poses if len(poses) <= 8 else [poses[round(i * (len(poses) - 1) / 7)] for i in range(8)]
    search = 2 * clearance + 1
    return min(float(fixture.transform(p[:3]).min_gap(outside, search)) for p in picks)


def _plural(n: int, word: str) -> str:
    return f"{n} {word}{'s' * (n != 1)}"


def runs(poses: list[np.ndarray]) -> list[tuple[bool, list[np.ndarray]]]:
    """The path as (turns, poses) runs: poses that keep one rotation make a straight run, and
    consecutive pairs that turn make a turning one. A single pose is a straight run."""
    out = []
    for a, b in zip(poses, poses[1:]):
        turns = not _same_rotation(a, b)
        if out and out[-1][0] == turns:
            out[-1][1].append(b)
        else:
            out.append((turns, [a, b]))
    return out or [(False, list(poses))]


def sweep(solid: Manifold, poses: list[np.ndarray], clearance: float, extra: float = 0.0) -> tuple[Manifold, list[str], list[str]]:
    """The swept volume grown by clearance plus `extra`, how it was made, and warnings worth a user's attention."""
    notes, warnings = [], []
    lo, hi = np.array(solid.bounding_box()).reshape(2, 3)
    corners = np.array([[x, y, z] for x in (lo[0], hi[0]) for y in (lo[1], hi[1]) for z in (lo[2], hi[2])])
    if is_convex(solid):
        dense, bulge = densify(poses, corners)
        if bulge > 0:
            notes.append(f"rotation sampled at {len(dense)} poses (+{bulge:.2f} mm)")
        how = "convex fixture" + (", single pose" if len(dense) == 1 else f", hull of {_plural(len(dense) - 1, 'pose pair')}")
        radius = clearance + bulge + extra
        progress("sweeping", 0.6)
        return hull_sweep([hull_points(vertices(solid))], dense, radius), [f"{how}, grown {radius:.2f} mm", *notes], warnings

    simpler, moved = simplify(solid, BUDGET)
    if moved > 0:
        notes.append(f"simplified {solid.num_tri()} -> {simpler.num_tri()} triangles (+{moved:.2f} mm)")
    if moved > TOL:
        warnings.append(f"its mesh was simplified from {solid.num_tri()} to {simpler.num_tri()} triangles, which loosens the pocket by up to {moved:.2f} mm")
    radius = clearance + moved + extra
    path = runs(poses)
    shapes, hows = [], []
    straight = [run for turns, run in path if not turns]
    if straight:
        # Each run keeps one rotation (from Clay, the identity); turn the fixture by it first.
        progress("sweeping", 0.3)
        for run in straight:
            turn = np.eye(4)
            turn[:3, :3] = run[0][:3, :3]
            shapes.append(minkowski_sweep(simpler.transform(turn[:3]), [p[:3, 3] for p in run], radius))
        segments = sum(len(run) - 1 for run in straight)
        hows.append("exact Minkowski sum" + (f" along {_plural(segments, 'straight segment')}" if segments else "") + f", grown {radius:.2f} mm")
    turning = [densify(run, corners) for turns, run in path if turns]
    if turning:
        # A turning fixture's sum has no such shortcut: hull its convex pieces pose to pose.
        progress("decomposing", 0.4)
        pieces, filled = convex_pieces(simpler)
        progress("sweeping", 0.6)
        bulge = max(b for _, b in turning)
        shapes += [hull_sweep(pieces, dense, radius + b) for dense, b in turning]
        pairs = sum(len(dense) - 1 for dense, _ in turning)
        hows.append(f"{_plural(len(pieces), 'convex piece')} (hollows up to {filled:.2f} mm filled) where it turns, hull of {_plural(pairs, 'pose pair')}, grown {radius + bulge:.2f} mm")
        if bulge > 0:
            notes.append(f"rotation sampled at {pairs + len(turning)} poses (+{bulge:.2f} mm)")
        if filled > PIECE_TOL:
            warnings.append(f"it turns on its way out and isn't convex, so its pocket also fills hollows up to {filled:.1f} mm deep")
    return Manifold.batch_boolean(shapes, OpType.Add), [*hows, *notes], warnings


def _reduce(solid: Manifold) -> tuple[Manifold, str | None]:
    if solid.num_tri() <= MAX_TRIANGLES:
        return solid, None
    before = solid.num_tri()
    for tol in (0.01, 0.02, 0.05, 0.1, 0.2):
        smaller = solid.simplify(tol)
        if smaller.num_tri() <= MAX_TRIANGLES:
            break
    return smaller, f"decimated {before} -> {smaller.num_tri()} triangles (about ±{tol} mm)"


def _fill_voids(solid: Manifold) -> tuple[Manifold, str | None]:
    """The solid without its enclosed voids. A void in a negative prints as a loose lump inside the
    pocket: the exact sum leaves one in any hollow it seals, and where a patched scan's patches fold
    inside out."""
    shells = solid.decompose()
    kept = [s for s in shells if s.volume() > 0]
    if len(kept) == len(shells):
        return solid, None
    return Manifold.batch_boolean(kept, OpType.Add), f"filled {_plural(len(shells) - len(kept), 'enclosed void')}"


def _finish(solid: Manifold) -> tuple[Manifold, list[str]]:
    solid, void_note = _fill_voids(solid)
    solid, reduce_note = _reduce(solid)
    return solid, [n for n in (void_note, reduce_note) if n]


def negative(mesh_path, poses_path, clearance, out) -> dict:
    if clearance < 0:
        raise UserError(f"clearance must be zero or more, got {clearance}")
    progress("loading")
    solid, repair_note = load_solid(mesh_path)
    poses = merge_path(load_poses(poses_path))
    clearance = float(clearance)
    log(f"fixture: {solid.num_tri()} triangles, {len(poses)} poses, clearance {clearance} mm")

    result, notes, warnings = sweep(solid, poses, clearance)
    progress("finishing", 0.9)
    result, finish_notes = _finish(result)
    if result.is_empty():
        raise UserError(f"negative came out empty ({result.status().name}); is the fixture mesh a solid?")
    inside = inside_gap(solid, result, poses, clearance)
    # A simplified scan can hide a spot that moved more than its samples showed; one more pass,
    # grown by what's missing, covers it. A far bigger shortfall is a broken mesh, not a small miss.
    if clearance / 2 <= inside < SHORT * clearance:
        first, extra = inside, clearance - inside + 0.01
        result, notes, warnings = sweep(solid, poses, clearance, extra)
        result, finish_notes = _finish(result)
        inside = inside_gap(solid, result, poses, clearance)
        notes.append(f"grown {extra:.2f} mm more after a first pass left {first:.2f} mm")
    if inside < MIN_INSIDE * clearance:
        warnings.append(f"its pocket leaves only {inside:.2f} mm around it, less than its {clearance:g} mm clearance")
    if repair_note:
        warnings.append(repair_note)
    method = "; ".join([*notes, *finish_notes, *(n for n in (repair_note,) if n), f"fixture sits {inside:.2f} mm inside"])
    log(method)

    Path(out).expanduser().parent.mkdir(parents=True, exist_ok=True)
    to_trimesh(result).export(out)
    return {
        "output": str(Path(out).expanduser().resolve()),
        "volume_mm3": round(float(result.volume()), 1),
        "triangles": int(result.num_tri()),
        "method": method,
        "clearance_mm": round(inside, 3),
        "warnings": warnings,
    }
