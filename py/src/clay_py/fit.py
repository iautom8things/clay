"""Fit check: do the objects of a scene clear each other, at rest and all along their motion.

Contract in docs/SCENES.md. Everything is in mm. Each pair is a mover and a body, and the
check follows the mover's pose in the body's frame, so either of them may move, or both.
Between two given frames it adds poses until no point of the mover travels more than
STEP_MM from one to the next, so a thin fixture can't slip through a thin lip unseen.
"""

import hashlib
import json
import math
import re
from pathlib import Path

import numpy as np
import trimesh
from manifold3d import Manifold
from scipy.spatial import cKDTree
from scipy.spatial.transform import Rotation, Slerp

from clay_py.events import UserError, log, progress
from clay_py.negative import load_solid, matrix, to_trimesh

INTERFERENCE_MM3 = 1.0
DEFAULT_CLEARANCE = 0.4
STEP_MM = 0.5
MAX_STEPS = 2000  # poses per pair; a longer path is checked in longer steps, and the verdict says so
GAP_SEARCH_MM = (2.0, 10.0, 25.0)  # min_gap slows with its search radius, so widen in steps
FAR_MM = GAP_SEARCH_MM[-1]
ID = re.compile(r"^[a-z0-9_]+$")


def _box(solid: Manifold) -> np.ndarray:
    return np.array(solid.bounding_box()).reshape(2, 3)


def _box_gap(a: np.ndarray, b: np.ndarray) -> float:
    """Distance between two bounding boxes; zero when they overlap."""
    return float(np.linalg.norm(np.maximum(0, np.maximum(a[0] - b[1], b[0] - a[1]))))


def _corners(box: np.ndarray) -> np.ndarray:
    return np.array([[x, y, z] for x in box[:, 0] for y in box[:, 1] for z in box[:, 2]])


def _moved_box(box: np.ndarray, m: np.ndarray) -> np.ndarray:
    pts = _corners(box) @ m[:3, :3].T + m[:3, 3]
    return np.array([pts.min(axis=0), pts.max(axis=0)])


def _centroid(solid: Manifold) -> np.ndarray:
    """Centre of the biggest connected piece: an overlap often comes in several, and their
    combined centre can sit in the air between them."""
    mesh = to_trimesh(max(solid.decompose(), key=lambda piece: piece.volume()))
    return mesh.center_mass if mesh.volume > 1e-9 else mesh.vertices.mean(axis=0)


def nearest(a: Manifold, b: Manifold) -> tuple[float, np.ndarray]:
    """Distance between the closest pair of surface points and their midpoint: dense samples, then exact projection."""
    ma, mb = to_trimesh(a), to_trimesh(b)
    pa = np.vstack([ma.vertices, ma.triangles_center, ma.sample(20_000, seed=0)])
    pb = np.vstack([mb.vertices, mb.triangles_center, mb.sample(20_000, seed=1)])
    dist, _ = cKDTree(pb).query(pa)
    near = pa[np.argsort(dist)[:64]]
    on_b, d, _ = trimesh.proximity.closest_point(mb, near)
    i = int(np.argmin(d))
    on_a, _, _ = trimesh.proximity.closest_point(ma, on_b[i : i + 1])
    return float(np.linalg.norm(on_a[0] - on_b[i])), (on_a[0] + on_b[i]) / 2


def gap_and_point(a: Manifold, b: Manifold) -> tuple[float, np.ndarray]:
    """Surface gap and where it is. Exact up to FAR_MM; beyond that the sampled distance is close enough."""
    distance, where = nearest(a, b)
    if _box_gap(_box(a), _box(b)) < FAR_MM:
        for search in GAP_SEARCH_MM:
            gap = a.min_gap(b, search)
            if gap < search:
                return float(gap), where
    return max(distance, FAR_MM), where


# --- motion ------------------------------------------------------------------


def _between(m0: np.ndarray, m1: np.ndarray, f: float) -> np.ndarray:
    """A pose part way from m0 to m1: the translation straight, the rotation along the shortest arc."""
    if f >= 1 or np.allclose(m0, m1, atol=1e-12):
        return m1 if f >= 1 else m0
    out = np.eye(4)
    out[:3, :3] = Slerp([0, 1], Rotation.from_matrix([m0[:3, :3], m1[:3, :3]]))(f).as_matrix()
    out[:3, 3] = m0[:3, 3] + (m1[:3, 3] - m0[:3, 3]) * f
    return out


def _relative(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    """a's pose in b's frame."""
    return np.linalg.solve(b, a)


def samples(mover: dict, body: dict, times: list[float]) -> tuple[list[tuple], float]:
    """(t, mover's world matrix, body's world matrix) at every time, plus poses in between
    wherever the mover travels more than the step relative to the body. Returns the step used."""
    n = max(len(mover["frames"]), len(body["frames"]))
    frames_a = mover["frames"] if len(mover["frames"]) == n else mover["frames"] * n
    frames_b = body["frames"] if len(body["frames"]) == n else body["frames"] * n
    if n == 1:
        return [(times[0], frames_a[0], frames_b[0])], STEP_MM

    corners = _corners(mover["box"])
    rel = [_relative(a, b) for a, b in zip(frames_a, frames_b, strict=True)]
    travel = [float(np.linalg.norm(corners @ (r1 - r0)[:3, :3].T + (r1 - r0)[:3, 3], axis=1).max()) for r0, r1 in zip(rel, rel[1:])]
    step = STEP_MM
    if sum(math.ceil(d / step) for d in travel) > MAX_STEPS:
        step = sum(travel) / (MAX_STEPS - len(travel))
    out = [(times[0], frames_a[0], frames_b[0])]
    for k, d in enumerate(travel):
        m = max(1, math.ceil(d / step - 1e-9))
        for j in range(1, m + 1):
            f = j / m
            t = times[k] + (times[k + 1] - times[k]) * f
            out.append((t, _between(frames_a[k], frames_a[k + 1], f), _between(frames_b[k], frames_b[k + 1], f)))
    return out, step


def _motion_words(a: np.ndarray, b: np.ndarray, size: float) -> str | None:
    """Plain words for a move from pose a to pose b in the world, or None when it didn't move."""
    move = b[:3, 3] - a[:3, 3]
    turn = Rotation.from_matrix(b[:3, :3] @ a[:3, :3].T).magnitude()
    if np.linalg.norm(move) < 1e-9 and turn < 1e-9:
        return None
    if turn * size / 2 > np.linalg.norm(move):
        return "turning"
    axis = int(np.argmax(np.abs(move)))
    words = [("sliding right", "sliding left"), ("sliding back", "sliding forward"), ("lifting out", "going down")]
    return words[axis][0 if move[axis] > 0 else 1]


def phase(poses: list[tuple], i: int, mover: dict, body: dict) -> str:
    """What is moving as the check reaches pose i: the mover, else the body, named."""
    if i == 0:
        return "at rest"
    (_, a0, b0), (_, a1, b1) = poses[i - 1], poses[i]
    words = _motion_words(a0, a1, mover["size"])
    if words:
        return words
    words = _motion_words(b0, b1, body["size"])
    return f"{body['id']} {words}" if words else "at rest"


def _fmt(p) -> str:
    return "(" + ", ".join(f"{v:.1f}" for v in p) + ")"


# --- checking ------------------------------------------------------------------


def check(mover: dict, body: dict, times: list[float], out_dir: Path) -> dict:
    """Interference along the motion, and clearance at rest, between a mover and a body."""
    poses, step = samples(mover, body, times)
    solid, shape = mover["solid"], body["solid"]
    worst_v, worst_i, worst = 0.0, 0, None
    last = None
    for i, (_, a, b) in enumerate(poses):
        rel = _relative(a, b)
        if last is not None and np.allclose(rel, last, atol=1e-9):
            continue  # same relative pose as before, same answer
        last = rel
        if _box_gap(_moved_box(mover["box"], rel), body["box"]) > 0:
            continue
        overlap = solid.transform(rel[:3]) ^ shape
        v = overlap.volume()
        if v > worst_v * (1 + 1e-6) + 1e-6:  # on a plateau, report where it starts
            worst_v, worst_i, worst = v, i, overlap

    _, a0, b0 = poses[0]
    at_rest = solid.transform(_relative(a0, b0)[:3])
    resting = at_rest ^ shape if _box_gap(_box(at_rest), body["box"]) == 0 else None
    if resting is not None and resting.volume() > 0:
        gap, where = 0.0, _centroid(resting)
    else:
        gap, where = gap_and_point(at_rest, shape)
    where = b0[:3, :3] @ where + b0[:3, 3]  # into the world

    clearance = mover["clearance"]
    if worst_v > INTERFERENCE_MM3:
        status = "interferes"
    elif mover["role"] == "fixture" and body["role"] == "part" and gap < clearance / 2:
        status = "tight"
    else:
        status = "ok"

    collision_stl, collision_at = None, None
    if status == "interferes":
        placed = worst.transform(poses[worst_i][2][:3])
        collision_stl = str((out_dir / f"{mover['id']}__{body['id']}.stl").resolve())
        to_trimesh(placed).export(collision_stl)
        collision_at = _centroid(placed)

    moves = len(poses) > 1
    return {
        "other": mover["id"],
        "part": body["id"],
        "role": mover["role"],
        "part_role": body["role"],
        "max_interference_mm3": round(worst_v, 1),
        "worst_t": float(poses[worst_i][0]),
        "worst_frames": {
            mover["id"]: poses[worst_i][1].ravel().tolist(),
            body["id"]: poses[worst_i][2].ravel().tolist(),
        },
        "min_clearance_mm": round(gap, 3),
        "closest_point": [round(float(v), 2) for v in where],
        "status": status,
        "collision_stl": collision_stl,
        "steps": len(poses),
        # for the verdict only
        "_phase": phase(poses, worst_i, mover, body),
        "_collision_at": collision_at,
        "_clearance": clearance,
        "_note": f"{mover['id']} against {body['id']} was checked every {step:.1f} mm of its long path" if moves and step > STEP_MM else None,
    }


def _and(words: list[str]) -> str:
    return words[0] if len(words) == 1 else ", ".join(words[:-1]) + " and " + words[-1]


def _sentence(p: dict, several_parts: bool) -> str:
    body = p["part"]
    if p["status"] == "interferes":
        when = f"at t={p['worst_t']:.2f} ({p['_phase']})" if p["_phase"] != "at rest" else "at rest"
        return f"{p['other']}: hits {body}, {p['max_interference_mm3']:.0f} mm³ {when}, near {_fmt(p['_collision_at'])}"
    if p["status"] == "tight":
        return (
            f"{p['other']}: tight in {body}, {p['min_clearance_mm']:.2f} mm clearance near {_fmt(p['closest_point'])}"
            f" (wants {p['_clearance']:.2f})"
        )
    gap = p["min_clearance_mm"]
    to = f" to {body}" if several_parts else ""
    if gap >= FAR_MM:
        return f"{p['other']}: ok, but {gap:.0f} mm from {body}, not near it"
    if p["role"] == "fixture":
        return f"{p['other']}: ok, {gap:.2f} mm clearance{to}"
    return f"{p['other']}: ok, touching {body}" if gap < 0.05 else f"{p['other']}: ok, {gap:.1f} mm from {body}"


def verdict(pairs: list[dict], notes: list[str]) -> str:
    if not pairs:
        return "nothing to check: the scene needs a part and a fixture or context object, or a fixture and context."
    several_parts = len({p["part"] for p in pairs if p["part_role"] == "part"}) > 1
    sentences = []
    for other in dict.fromkeys(p["other"] for p in pairs):
        mine = [p for p in pairs if p["other"] == other]
        problems = [p for p in mine if p["status"] != "ok"]
        if problems:
            sentences += [_sentence(p, several_parts) for p in problems]
            continue
        held = [p for p in mine if p["part_role"] == "part"]
        clear = [p["part"] for p in mine if p["part_role"] != "part"]
        if held:
            sentence = _sentence(min(held, key=lambda p: p["min_clearance_mm"]), several_parts)
            sentences.append(sentence + (f"; clear of {_and(clear)}" if clear else ""))
        else:
            sentences.append(f"{other}: clear of {_and(clear)}")
    return " ".join(s + "." for s in sentences + notes)


def _load_spec(path) -> dict:
    if not Path(path).is_file():
        raise UserError(f"spec not found: {path}")
    spec = json.loads(Path(path).read_text())
    if not isinstance(spec.get("objects"), list) or not isinstance(spec.get("pairs"), list):
        raise UserError('spec needs "objects" and "pairs" lists (docs/SCENES.md, "Python CLIs")')
    times = spec.get("times") or [0.0]
    if not isinstance(times, list) or not all(isinstance(t, (int, float)) and math.isfinite(t) and 0 <= t <= 1 for t in times) or any(a >= b for a, b in zip(times, times[1:])):
        raise UserError("times must be finite, increasing and between zero and one")
    ids = set()
    for obj in spec["objects"]:
        oid = str(obj.get("id", ""))
        if not ID.match(oid):
            raise UserError(f"object id {obj.get('id')!r} must match [a-z0-9_]+")
        if not obj.get("stl"):
            raise UserError(f"object {oid} has no stl")
        if len(obj.get("frames") or []) not in (1, len(times)):
            raise UserError(f"object {oid}: give one frame per time ({len(times)}), or one frame when it doesn't move")
        for frame in obj["frames"]:
            m = matrix(frame, f"{oid} frame")
            if not np.allclose(m[3], [0, 0, 0, 1]) or not np.allclose(m[:3, :3].T @ m[:3, :3], np.eye(3), atol=1e-6) or not np.isclose(np.linalg.det(m[:3, :3]), 1, atol=1e-6):
                raise UserError(f"{oid} frame must be a rigid affine pose")
        if oid in ids:
            raise UserError(f"duplicate object id {oid}")
        ids.add(oid)
    for pair in spec["pairs"]:
        if not (isinstance(pair, list) and len(pair) == 2 and pair[0] != pair[1] and set(pair) <= ids):
            raise UserError(f"pair {pair!r} must name two different objects of the spec")
    return spec


def fit(spec_path, out_dir) -> dict:
    spec = _load_spec(spec_path)
    out = Path(out_dir).expanduser()
    out.mkdir(parents=True, exist_ok=True)
    times = [float(t) for t in spec.get("times") or [0.0]]

    loaded, notes = {}, []

    def solid(path):
        if path not in loaded:
            loaded[path], note = load_solid(path)
            if note:
                notes.append(note)
        return loaded[path]

    progress("loading")
    objects = {}
    for o in spec["objects"]:
        s = solid(o["stl"])
        box = _box(s)
        objects[o["id"]] = {
            "id": o["id"],
            "role": o.get("role", "fixture"),
            "clearance": DEFAULT_CLEARANCE if o.get("clearance") is None else float(o["clearance"]),
            "frames": [matrix(f, f"{o['id']} frame {i}") for i, f in enumerate(o["frames"])],
            "solid": s,
            "box": box,
            "size": float(np.linalg.norm(box[1] - box[0])),
        }

    pairs = []
    for i, (a, b) in enumerate(spec["pairs"]):
        progress(f"{a} vs {b}", i / len(spec["pairs"]))
        pairs.append(check(objects[a], objects[b], times, out))
        log(f"{a} vs {b}: {pairs[-1]['status']} ({pairs[-1]['steps']} poses)")

    notes += [p["_note"] for p in pairs if p["_note"]]
    text = verdict(pairs, notes)
    return {
        "pairs": [{k: v for k, v in p.items() if not k.startswith("_")} for p in pairs],
        "verdict": text,
        "checked": {
            "times": times,
            "objects": [{
                "id": o["id"],
                "h": hashlib.sha256(Path(o["stl"]).read_bytes()).hexdigest(),
                "frames": [f.ravel().tolist() for f in objects[o["id"]]["frames"]],
            } for o in spec["objects"]],
        },
    }
