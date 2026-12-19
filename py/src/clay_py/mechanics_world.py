"""Geometry for the mechanics check: bodies, groups, states, contacts and probe moves.

Contract in docs/ASSEMBLY.md, section 3. Millimetres, world frame, Z up. A probe pushes one
group a little at a time and watches its interference with everything else grow; a move that
gets 5 mm (at the group's farthest point) without growing it is free.
"""

import hashlib
import math
from dataclasses import dataclass, field
from pathlib import Path

import networkx as nx
import numpy as np
import trimesh
from manifold3d import Error, Manifold, Mesh64
from scipy.spatial import cKDTree

from clay_py import mesh_input
from clay_py.events import UserError
from clay_py.negative import load_solid, matrix, simplify, to_trimesh

MAX_TRIANGLES = 20_000
NEAR_MM = 6.0  # probes move a point at most 5 mm, so only geometry this close can stop them
PATCH_MM = 10.0
AXES = {"x": np.array([1.0, 0, 0]), "y": np.array([0, 1.0, 0]), "z": np.array([0, 0, 1.0])}
MAX_PIVOTS = 8
SAMPLE_SPACING = 0.35
MIN_TURN_DEG = 3.0


@dataclass
class Body:
    id: str
    role: str
    local: Manifold
    copies: list[np.ndarray]
    solid: Manifold  # every copy, in the world at rest
    mass_g: float
    material: str
    print_up: np.ndarray | None
    item: dict | None
    length: float | None
    note: str | None = None
    accuracy: str = "simplified"


@dataclass
class Group:
    index: int
    id: str
    objects: list[str]
    solid: Manifold
    ground: bool
    mass_g: float
    centroid: np.ndarray


@dataclass
class State:
    name: str
    kind: str  # rest | mid | end | removed
    joint: str | None = None
    moved: dict[int, np.ndarray] = field(default_factory=dict)  # group index -> world delta
    removed: set[int] = field(default_factory=set)
    position: dict[str, float] = field(default_factory=dict)  # joint id -> travel from rest


# --- matrices ------------------------------------------------------------------


def translation(v) -> np.ndarray:
    m = np.eye(4)
    m[:3, 3] = v
    return m


def rotation(axis, angle_deg: float, pivot=(0.0, 0.0, 0.0)) -> np.ndarray:
    axis = np.asarray(axis, float)
    return trimesh.transformations.rotation_matrix(np.radians(angle_deg), axis / np.linalg.norm(axis), np.asarray(pivot, float))


def place(solid: Manifold, m: np.ndarray) -> Manifold:
    return solid if np.allclose(m, np.eye(4), atol=1e-12) else solid.transform(m[:3])


def box(solid: Manifold) -> np.ndarray:
    return np.array(solid.bounding_box()).reshape(2, 3)


def box_gap(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.linalg.norm(np.maximum(0, np.maximum(a[0] - b[1], b[0] - a[1]))))


def grown(b: np.ndarray, by: float) -> np.ndarray:
    return np.array([b[0] - by, b[1] + by])


def box_solid(b: np.ndarray) -> Manifold:
    return Manifold.cube(list(b[1] - b[0])).translate(list(b[0]))


def clip(solid: Manifold, b: np.ndarray) -> Manifold:
    """The part of solid inside box b; probes only ever meet geometry there."""
    sb = box(solid)
    if solid.is_empty() or box_gap(sb, b) > 0:
        return Manifold()
    if np.all(sb[0] >= b[0]) and np.all(sb[1] <= b[1]):
        return solid
    return solid ^ box_solid(b)


def volume(a: Manifold, b: Manifold) -> float:
    if a.is_empty() or b.is_empty() or box_gap(box(a), box(b)) > 0:
        return 0.0
    return float((a ^ b).volume())


# --- loading -------------------------------------------------------------------


def load_exact_solid(path) -> Manifold:
    """Load original coordinates and faces. Never repair, hull or simplify them."""
    mesh = mesh_input.load(path, force="mesh", process=False)
    if not isinstance(mesh, trimesh.Trimesh) or not len(mesh.faces) or not np.isfinite(mesh.vertices).all():
        raise UserError(f"{path} has no finite exact mesh")
    # STL repeats vertices per triangle. Weld equal coordinates only, without
    # trimesh's decimal rounding or any changes to the boundary.
    vertices, inverse = np.unique(np.asarray(mesh.vertices, np.float64), axis=0, return_inverse=True)
    faces = inverse[np.asarray(mesh.faces)].astype(np.uint64)
    solid = Manifold(Mesh64(vertices, faces))
    if solid.status() != Error.NoError or solid.is_empty() or solid.volume() <= 0:
        raise UserError(f"{path} is not a closed positive exact solid; repair it first")
    return solid


def _body_world(local, copies, accuracy):
    placed = [local.transform(c[:3]) if accuracy == "exact" else place(local, c) for c in copies]
    return Manifold.batch_boolean(placed, _union()) if len(placed) > 1 else placed[0]


def load_bodies(spec: dict, densities: dict, *, accuracy="simplified") -> dict[str, Body]:
    loaded: dict[tuple[str, str], tuple] = {}
    bodies = {}
    for b in spec["bodies"]:
        path = b["stl"]
        policy = b.get("accuracy", accuracy)
        if policy not in ("simplified", "exact"):
            raise UserError(f"{b['id']} has unknown body accuracy: {policy}")
        sha = hashlib.sha256(Path(path).read_bytes()).hexdigest()
        if b.get("sha256") is not None and b["sha256"] != sha:
            raise UserError(f"{b['id']} geometry hash changed")
        key = (sha, policy)
        if key not in loaded:
            solid, note = (load_exact_solid(path), None) if policy == "exact" else load_solid(path)
            if policy != "exact" and solid.num_tri() > MAX_TRIANGLES:
                solid, moved = simplify(solid, MAX_TRIANGLES)
                note = f"{b['id']} simplified to {solid.num_tri()} triangles (surface moved up to {moved:.2f} mm)"
            loaded[key] = (solid, note)
        local, note = loaded[key]
        copies = [matrix(c, f"{b['id']} copy {i}") for i, c in enumerate(b.get("copies") or [np.eye(4).ravel().tolist()])]
        world = _body_world(local, copies, policy)
        material = b.get("material") or "pla"
        mass = b.get("mass_g")
        if mass is None:
            mass = world.volume() / 1000 * densities.get(material, 1.24) if b.get("role") == "part" else 0.0
        up = b.get("print_up")
        bodies[b["id"]] = Body(
            id=b["id"],
            role=b.get("role", "part"),
            local=local,
            copies=copies,
            solid=world,
            mass_g=float(mass),
            material=material,
            print_up=None if up is None else np.asarray(up, float),
            item=b.get("item"),
            length=b.get("length"),
            note=note,
            accuracy=policy,
        )
    return bodies


def pack_bodies(bodies: dict[str, Body]) -> list[dict]:
    """Bodies as plain arrays, for worker processes."""
    out = []
    for b in bodies.values():
        m = b.local.to_mesh64()
        out.append(
            {
                **{k: getattr(b, k) for k in ("id", "role", "copies", "mass_g", "material", "print_up", "item", "length", "note", "accuracy")},
                "vertices": np.array(m.vert_properties[:, :3], dtype=np.float64),
                "faces": np.array(m.tri_verts),
            }
        )
    return out


def unpack_bodies(packed: list[dict]) -> dict[str, Body]:
    from manifold3d import Mesh64

    bodies = {}
    for p in packed:
        local = Manifold(Mesh64(p["vertices"], p["faces"].astype(np.uint64)))
        copies = p["copies"]
        policy = p.get("accuracy", "simplified")
        world = _body_world(local, copies, policy)
        fields = {k: p[k] for k in ("id", "role", "copies", "mass_g", "material", "print_up", "item", "length", "note")}
        bodies[p["id"]] = Body(local=local, solid=world, accuracy=policy, **fields)
    return bodies


def _union():
    from manifold3d import OpType

    return OpType.Add


def build_groups(bodies: dict[str, Body], links: list[tuple[str, str]], ground: list[str]) -> list[Group]:
    """Connected components of the fixed links. Group order: ground first, then scene order."""
    graph = nx.Graph()
    graph.add_nodes_from(bodies)
    graph.add_edges_from((a, b) for a, b in links if a in bodies and b in bodies)
    order = {bid: i for i, bid in enumerate(bodies)}
    comps = [sorted(c, key=order.get) for c in nx.connected_components(graph)]
    comps.sort(key=lambda c: (not any(o in ground for o in c), order[c[0]]))
    groups = []
    for i, objs in enumerate(comps):
        solids = [bodies[o].solid for o in objs]
        solid = Manifold.batch_boolean(solids, _union()) if len(solids) > 1 else solids[0]
        mass = sum(bodies[o].mass_g for o in objs)
        centroid = _centroid([bodies[o] for o in objs])
        groups.append(Group(i, f"g{i + 1}", objs, solid, any(o in ground for o in objs), mass, centroid))
    return groups


def _centroid(bodies: list[Body]) -> np.ndarray:
    weights, points = [], []
    for b in bodies:
        mesh = to_trimesh(b.solid)
        if len(mesh.faces) == 0:
            continue
        c = mesh.center_mass if abs(mesh.volume) > 1e-6 else mesh.vertices.mean(axis=0)
        weights.append(max(b.mass_g, 1e-6))
        points.append(c)
    if not points:
        return np.zeros(3)
    return np.average(np.array(points), axis=0, weights=weights)


# --- a group in a state, and what is near it -----------------------------------


@dataclass
class Neighbour:
    body: str
    group: int
    solid: Manifold  # clipped to the region the probed group can reach


@dataclass
class Scene:
    """Group g as it sits in a state, clipped to what it can touch, and the bodies near it."""

    group: Group
    solid: Manifold  # whole group, placed
    near: Manifold  # the part of the group within reach of its neighbours
    neighbours: list[Neighbour]
    base: list[float]  # interference with each neighbour at the start
    verts: np.ndarray  # the probed group's own vertices, placed (not what it carries)


def body_pose(bodies: dict[str, Body], groups: list[Group], state: State) -> dict[str, np.ndarray | None]:
    """Each body's world delta in a state, or None when it is removed."""
    out = {}
    for g in groups:
        for o in g.objects:
            out[o] = None if g.index in state.removed else state.moved.get(g.index, np.eye(4))
    return out


def scene_for(g: Group, groups: list[Group], bodies: dict[str, Body], state: State, carried: set[int] = frozenset()) -> Scene:
    """Group g, with the groups it carries (riding on it), against everything else in a state."""
    poses = body_pose(bodies, groups, state)
    members = [g] + [groups[i] for i in sorted(carried) if i != g.index and i not in state.removed]
    placed = [place(m.solid, state.moved.get(m.index, np.eye(4))) for m in members]
    me = Manifold.batch_boolean(placed, _union()) if len(placed) > 1 else placed[0]
    skip = {m.index for m in members}
    reach_box = grown(box(me), NEAR_MM)
    neighbours = []
    for h in groups:
        if h.index in skip or h.index in state.removed:
            continue
        for o in h.objects:
            near = clip(place(bodies[o].solid, poses[o]), reach_box)
            if not near.is_empty() and near.volume() > 1e-9:
                neighbours.append(Neighbour(o, h.index, near))
    if neighbours:
        hull_box = np.array([np.min([box(n.solid)[0] for n in neighbours], axis=0), np.max([box(n.solid)[1] for n in neighbours], axis=0)])
        near_me = clip(me, grown(hull_box, NEAR_MM))
    else:
        near_me = Manifold()
    base = [volume(near_me, n.solid) for n in neighbours]
    return Scene(g, me, near_me, neighbours, base, np.asarray(to_trimesh(placed[0]).vertices))


# --- contacts ------------------------------------------------------------------


@dataclass
class Contact:
    points: np.ndarray  # (n, 3) on the probed group, within CONTACT_MM of a neighbour
    normals: np.ndarray  # (n, 3) the group's outward normals there
    bodies: list[str]  # the neighbour body each point touches
    area: float


def contacts(sc: Scene, within: float = 0.5, density: float = 1.0) -> Contact:
    """Surface samples of the group (density per mm²) within `within` of a neighbour.

    Distances come from dense samples of the neighbour, which only ever overestimate them;
    the few that land just past `within` are measured exactly."""
    empty = Contact(np.zeros((0, 3)), np.zeros((0, 3)), [], 0.0)
    if sc.near.is_empty() or not sc.neighbours:
        return empty
    mesh = to_trimesh(sc.near)
    if len(mesh.faces) == 0:
        return empty
    n = int(min(40_000, max(2_000, mesh.area * density)))
    pts, faces = trimesh.sample.sample_surface(mesh, n, seed=0)
    normals = mesh.face_normals[faces]
    best = np.full(len(pts), np.inf)
    owner = np.full(len(pts), -1)
    for k, nb in enumerate(sc.neighbours):
        other = to_trimesh(nb.solid)
        if len(other.faces) == 0:
            continue
        count = int(min(400_000, max(4_000, 2 * other.area / SAMPLE_SPACING**2)))
        spacing = max(SAMPLE_SPACING, float(np.sqrt(2 * other.area / count)))
        dense = np.vstack([other.vertices, trimesh.sample.sample_surface(other, count, seed=1)[0]])
        approx, _ = cKDTree(dense).query(pts, distance_upper_bound=within + 2 * spacing)
        better = approx < best
        best[better], owner[better] = approx[better], k
        unsure = np.flatnonzero((approx > within) & (approx < within + 2 * spacing))
        if len(unsure):
            _, dist, _ = trimesh.proximity.ProximityQuery(other).on_surface(pts[unsure])
            closer = dist < best[unsure]
            best[unsure[closer]], owner[unsure[closer]] = dist[closer], k
    hit = best <= within
    area_each = mesh.area / len(pts)
    return Contact(pts[hit], normals[hit], [sc.neighbours[k].body for k in owner[hit]], float(hit.sum() * area_each))


def patches(c: Contact) -> list[np.ndarray]:
    """Contact points clustered so points under PATCH_MM apart share a patch; largest first."""
    if len(c.points) == 0:
        return []
    cells = np.unique(np.floor(c.points / 2.0).astype(np.int64), axis=0, return_index=True)[1]
    pts = c.points[np.sort(cells)]
    pairs = cKDTree(pts).query_pairs(PATCH_MM, output_type="ndarray")
    graph = nx.Graph()
    graph.add_nodes_from(range(len(pts)))
    graph.add_edges_from(pairs.tolist())
    found = [pts[sorted(comp)] for comp in nx.connected_components(graph)]
    return sorted(found, key=len, reverse=True)


def pivots(sc: Scene, c: Contact) -> list[tuple[str, np.ndarray]]:
    """The centroid, each contact patch's centroid, and each patch's two ends along the group's
    long axis: a piece held at one end turns about the edge of what holds it."""
    out = [("centroid", sc.group.centroid)]
    found = patches(c)
    if not found:
        return out
    verts = sc.verts
    _, _, vt = np.linalg.svd(verts - verts.mean(axis=0), full_matrices=False)
    long_axis = vt[0]
    for i, p in enumerate(found):
        name = f"p{i + 1}"
        out.append((name, p.mean(axis=0)))
        if len(p) > 1:
            s = p @ long_axis
            out.append((f"{name}a", p[int(np.argmin(s))]))
            out.append((f"{name}b", p[int(np.argmax(s))]))
    return _spread(out, MAX_PIVOTS)


def _spread(points: list[tuple[str, np.ndarray]], k: int) -> list[tuple[str, np.ndarray]]:
    """Farthest-point selection keeping the first."""
    if len(points) <= k:
        return points
    chosen = [points[0]]
    rest = points[1:]
    while len(chosen) < k and rest:
        d = [min(np.linalg.norm(p - q) for _, q in chosen) for _, p in rest]
        chosen.append(rest.pop(int(np.argmax(d))))
    return chosen


# --- probe moves ---------------------------------------------------------------


@dataclass
class Move:
    label: str
    kind: str  # translate | rotate
    axis: np.ndarray
    pivot: np.ndarray | None = None
    pivot_name: str | None = None

    def matrix(self, amount: float) -> np.ndarray:
        if self.kind == "translate":
            return translation(self.axis * amount)
        return rotation(self.axis, amount, self.pivot)

    def direction(self) -> dict:
        if self.kind == "translate":
            return {"type": "translate", "axis": [round(float(v), 4) for v in self.axis]}
        return {"type": "rotate", "axis": [round(float(v), 4) for v in self.axis], "pivot": [round(float(v), 2) for v in self.pivot]}


@dataclass
class Result:
    move: Move
    free: bool
    play_mm: float
    blocker: str | None
    tip: np.ndarray  # the point that travels farthest


def axis_label(v: np.ndarray, names: dict[str, np.ndarray] | None = None) -> str:
    for name, a in AXES.items():
        if np.allclose(v, a, atol=1e-6):
            return "+" + name
        if np.allclose(v, -a, atol=1e-6):
            return "-" + name
    for name, a in (names or {}).items():
        if np.allclose(v, a, atol=1e-6):
            return "+" + name
        if np.allclose(v, -a, atol=1e-6):
            return "-" + name
    return "[" + ",".join(f"{x:.2f}" for x in v) + "]"


def unit(v) -> np.ndarray:
    v = np.asarray(v, float)
    n = np.linalg.norm(v)
    return v / n if n > 1e-12 else v


def moves(extra_axes: dict[str, np.ndarray], pivot_list: list[tuple[str, np.ndarray]]) -> list[Move]:
    """Translations along ±X, ±Y, ±Z and the extra axes; rotations about the same axes through each pivot."""
    axes: list[np.ndarray] = [AXES["x"], AXES["y"], AXES["z"]]
    for a in extra_axes.values():
        a = unit(a)
        if not any(abs(abs(float(a @ b)) - 1) < 1e-6 for b in axes):
            axes.append(a)
    out = []
    for a in axes:
        for s in (1, -1):
            out.append(Move(axis_label(s * a, extra_axes), "translate", s * a))
    for a in axes:
        for name, p in pivot_list:
            for s in (1, -1):
                lab = axis_label(s * a, extra_axes)
                out.append(Move(f"{lab[0]}r{lab[1:]}@{name}", "rotate", s * a, p, name))
    return out


def farthest(sc: Scene, mv: Move) -> tuple[float, np.ndarray]:
    """How far the group's farthest point is from the move's axis (rotations), and that point."""
    verts = sc.verts
    if mv.kind == "translate":
        i = int(np.argmax(verts @ mv.axis))
        return 1.0, verts[i]
    rel = verts - mv.pivot
    radial = rel - np.outer(rel @ mv.axis, mv.axis)
    d = np.linalg.norm(radial, axis=1)
    i = int(np.argmax(d))
    return max(float(d[i]), 1e-6), verts[i]


def interference(sc: Scene, m: np.ndarray) -> list[float]:
    moved = place(sc.near, m)
    return [volume(moved, nb.solid) for nb in sc.neighbours]


def probe(sc: Scene, mv: Move, limits: dict) -> Result:
    """Step the move until interference with some other group grows past the threshold:
    doubling, then bisecting. Rotations go to 5 mm at the farthest point and at least
    MIN_TURN_DEG, so the play of an ordinary fit on a long part isn't mistaken for freedom."""
    step_mm, free_mm, contact = limits["step_mm"], limits["free_mm"], limits["contact_mm3"]
    radius, tip = farthest(sc, mv)
    n_max = int(round(free_mm / step_mm))
    if mv.kind == "translate":
        unit_amount = step_mm
    else:
        unit_amount = np.degrees(step_mm / radius)
        n_max = max(n_max, int(math.ceil(limits.get("min_turn_deg", MIN_TURN_DEG) / unit_amount)))

    if sc.near.is_empty():
        return Result(mv, True, n_max * step_mm, None, tip)
    groups = sorted({nb.group for nb in sc.neighbours})

    def blocked(k: int) -> str | None:
        vols = interference(sc, mv.matrix(k * unit_amount))
        growth = {g: 0.0 for g in groups}
        worst = {}
        for nb, v, b in zip(sc.neighbours, vols, sc.base, strict=True):
            growth[nb.group] += v - b
            if v - b > worst.get(nb.group, (-math.inf, None))[0]:
                worst[nb.group] = (v - b, nb.body)
        g = max(growth, key=growth.get)
        return worst[g][1] if growth[g] > contact else None

    clear, hit, who = 0, None, None
    k = 1
    while k <= n_max:
        who = blocked(k)
        if who:
            hit = k
            break
        clear = k
        if k == n_max:
            break
        k = min(2 * k, n_max)
    if hit is None:
        return Result(mv, True, n_max * step_mm, None, tip)
    while hit - clear > 1:
        mid = (hit + clear) // 2
        w = blocked(mid)
        if w:
            hit, who = mid, w
        else:
            clear = mid
    return Result(mv, False, clear * step_mm, who, tip)


def clear_distance(boxes: list[np.ndarray], obstacles: list[np.ndarray], d: np.ndarray) -> float:
    """The least s >= 0 at which every box moved by s*d is clear of every obstacle box."""
    need = 0.0
    for a in boxes:
        spans = []
        for b in obstacles:
            lo, hi = -math.inf, math.inf
            for k in range(3):
                if abs(d[k]) < 1e-12:
                    if a[0][k] > b[1][k] or a[1][k] < b[0][k]:
                        lo, hi = math.inf, -math.inf
                        break
                    continue
                s0, s1 = (b[0][k] - a[1][k]) / d[k], (b[1][k] - a[0][k]) / d[k]
                lo, hi = max(lo, min(s0, s1)), min(hi, max(s0, s1))
            if lo <= hi and hi >= 0:
                spans.append((lo, hi))
        cur = 0.0
        for lo, hi in sorted(spans):
            if lo <= cur + 1e-9:
                cur = max(cur, hi + 1e-6)
        need = max(need, cur)
    return need


def require(cond: bool, msg: str) -> None:
    if not cond:
        raise UserError(msg)
