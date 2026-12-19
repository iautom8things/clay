"""Catches: how a compliant joint goes on, measured from the meshes (docs/COMPLIANCE.md 4.1).

`engage` sweeps a joint's `a` off its `b` with only those two (and the parts fixed to
either) present, and records every catch it pushes past: where it is, how far the flexing
side has to bend to let it by, which way, and the slope of its entry and return faces.
`passable` is the same per-piece test for one overlap piece met while taking the assembly
apart: a piece on a measured catch, needing no more bend than that catch, lets the part by.
"""

import math
from dataclasses import dataclass

import numpy as np
import trimesh
from manifold3d import Manifold
from scipy.spatial import cKDTree

from clay_py.mechanics_world import AXES, box, clear_distance, clip, grown, place, translation, unit, volume
from clay_py.negative import to_trimesh

STEP_MM = 0.25
FINE_MM = 0.05
NEAR_MM = 1.0  # fine steps this close to a catch
CLEAR_MM = 1.0  # sweep until a's box is this far from b's
CAP_MM = 3.0  # a bend past this is a collision, not a catch
DIRECTIONS = 16
BISECT_MM = 0.01
SLOPE_MM = 0.2  # the shortest run a face's slope is read over
TOUCH_MM3 = 1e-5  # any overlap at all, to find where a catch starts touching
TRACK_MM = 2.0  # an overlap piece this close to a catch's track is that catch
RING_BINS = 36
RING_COVER = 27  # more than 270° round the axis: a ring
AXIS_COS = math.cos(math.radians(30))  # a catch passes only along its own axis
CLEAR_MM3 = 2e-3
COMPLIANT = ("snap", "detent", "press")
ROOTING = ("glue", "screw", "press")
DEFAULT_SLIP_MM = 0.15
DEFAULT_MU_HIGH = 0.5


# --- pieces and bends ---------------------------------------------------------------


def pieces(both, min_mm3: float, join_mm: float = 0.5) -> list[trimesh.Trimesh]:
    """The connected pieces of an overlap, noise under `min_mm3` dropped. Pieces within
    `join_mm` of each other are one catch (a prong's bulb cut in two by a corner of its hole)."""
    mesh = both if isinstance(both, trimesh.Trimesh) else to_trimesh(both)
    if len(mesh.faces) == 0:
        return []
    with np.errstate(divide="ignore", invalid="ignore"):  # a zero-volume sliver has no centre
        found = [p for p in mesh.split(only_watertight=False) if abs(p.volume) >= min_mm3 / 4]
    groups: list[list[trimesh.Trimesh]] = []
    for p in found:
        near = [g for g in groups if any(_box_gap(p.bounds, q.bounds) <= join_mm for q in g)]
        merged = [p] + [q for g in near for q in g]
        groups = [g for g in groups if g not in near] + [merged]
    out = []
    for g in groups:
        if sum(abs(q.mass_properties["volume"]) for q in g) >= min_mm3:
            out.append(g[0] if len(g) == 1 else trimesh.util.concatenate(g))
    return out


def middle(piece: trimesh.Trimesh) -> np.ndarray:
    """Where a piece is: its centre of volume. An intersection can carry zero-thickness sheets
    where two faces lie flat on each other (a tray floor on a slab), joined to a real catch;
    they have no volume, so they don't move this, though they stretch the piece's box."""
    v = abs(piece.volume)
    if v > 1e-9:
        tris = piece.triangles
        vol = np.einsum("ij,ij->i", tris[:, 0], np.cross(tris[:, 1], tris[:, 2])) / 6
        if abs(vol.sum()) > 1e-9:
            return (tris.sum(axis=1) / 4 * vol[:, None]).sum(axis=0) / vol.sum()
    return piece.bounds.mean(axis=0)


def _box_gap(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.linalg.norm(np.maximum(0, np.maximum(a[0] - b[1], b[0] - a[1]))))


def _basis(axis: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    helper = np.array([1.0, 0, 0]) if abs(axis[0]) < 0.9 else np.array([0, 1.0, 0])
    e1 = unit(np.cross(axis, helper))
    return e1, np.cross(axis, e1)


def _directions(axis: np.ndarray) -> list[np.ndarray]:
    e1, e2 = _basis(axis)
    return [math.cos(2 * math.pi * k / DIRECTIONS) * e1 + math.sin(2 * math.pi * k / DIRECTIONS) * e2 for k in range(DIRECTIONS)]


def _ring(verts: np.ndarray, center: np.ndarray, axis: np.ndarray) -> tuple[bool, float]:
    """Whether a piece wraps more than 270° round the axis line through `center`, and its
    radial extent there."""
    rel = verts - center
    rel = rel - np.outer(rel @ axis, axis)
    r = np.linalg.norm(rel, axis=1)
    if len(r) == 0 or r.max() < 1e-6:
        return False, 0.0
    e1, e2 = _basis(axis)
    ang = np.arctan2(rel @ e2, rel @ e1)
    bins = np.unique(np.floor((ang + math.pi) / (2 * math.pi) * RING_BINS).astype(int) % RING_BINS)
    return len(bins) > RING_COVER, float(r.max() - r.min())


def spread_bend(verts: np.ndarray, axis: np.ndarray) -> tuple[float, np.ndarray]:
    """The least spread of a piece across the move, over 16 directions: a quick bound on the
    shift that clears it."""
    best = (math.inf, None)
    for d in _directions(axis)[: DIRECTIONS // 2]:
        s = verts @ d
        ext = float(s.max() - s.min())
        if ext < best[0]:
            best = (ext, d)
    return best


def shift_bend(piece: trimesh.Trimesh, mover: Manifold, other: Manifold, axis: np.ndarray) -> tuple[float, np.ndarray]:
    """The least shift of the moving side across the move (16 directions, bisected to 0.01 mm)
    that clears one overlap piece, and its direction. CAP_MM when nothing under it does."""
    lo, hi = piece.bounds
    near = np.array([lo, hi])
    spread, _ = spread_bend(piece.vertices, axis)
    mine = clip(mover, grown(near, 0.5))
    if mine.is_empty():
        return 0.0, _basis(axis)[0]
    theirs = clip(other, grown(near, CAP_MM + 0.5))
    if theirs.is_empty():
        return 0.0, _basis(axis)[0]

    def clear(d, t):
        return volume(place(mine, translation(d * t)), theirs) <= CLEAR_MM3

    dirs = _directions(axis)
    ranked = sorted(dirs, key=lambda d: float(np.ptp(piece.vertices @ d)))
    guess = min(CAP_MM, 1.5 * spread + 0.05)
    tried = [(d, guess) for d in ranked[:4]] + [(d, CAP_MM) for d in ranked[4:]]
    best = (CAP_MM, ranked[0])
    for i, (d, top) in enumerate(tried):
        if i >= 4 and best[0] < CAP_MM:
            break
        top = min(top, best[0])
        if not clear(d, top):
            continue
        a, b = 0.0, top
        while b - a > BISECT_MM:
            m = (a + b) / 2
            if clear(d, m):
                b = m
            else:
                a = m
        if b < best[0]:
            best = (b, d)
    return best


def shift_along(mover: Manifold, other: Manifold, point_w, frame, half, direction) -> float | None:
    """The least shift of `mover` along `direction`, either sign, that clears its overlap
    with `other` inside a box round `point_w` (its axes the rows of `frame`, `half` its half
    sizes along them), bisected to 0.01 mm. None when neither sign clears within CAP_MM."""
    m = np.eye(4)
    m[:3, :3] = np.asarray(frame, float).T
    m[:3, 3] = np.asarray(point_w, float)
    cell = Manifold.cube([2 * float(h) for h in half], center=True).transform(m[:3])
    mine, theirs = mover ^ cell, other ^ cell
    if mine.is_empty() or theirs.is_empty() or volume(mine, theirs) <= CLEAR_MM3:
        return 0.0
    d = unit(direction)
    best = None
    for sign in (1.0, -1.0):
        if volume(place(mine, translation(sign * d * CAP_MM)), theirs) > CLEAR_MM3:
            continue
        a, b = 0.0, CAP_MM if best is None else best
        while b - a > BISECT_MM:
            mid = (a + b) / 2
            if volume(place(mine, translation(sign * d * mid)), theirs) <= CLEAR_MM3:
                b = mid
            else:
                a = mid
        best = b if best is None else min(best, b)
    return best


def ring_bend(piece: trimesh.Trimesh, mover: Manifold, other: Manifold, center: np.ndarray, axis=None) -> float:
    """A ring catch's radial bend: the least that the moving side, grown or shrunk about the
    ring's axis (local Z through `center`), clears it by at the ring's radius (bisected to
    0.01 mm). Its radial spread is no measure: two matching 27° flanks touch along their whole
    width at once. `axis`, when given, is the ring's axis in the world (else local Z)."""
    if axis is not None:
        e1, e2 = _basis(unit(axis))
        frame = np.eye(4)
        frame[:3, :3] = np.vstack([e1, e2, unit(axis)])
        piece = piece.copy().apply_transform(frame)
        mover, other, center = place(mover, frame), place(other, frame), frame[:3, :3] @ center
    rel = piece.vertices[:, :2] - center[:2]
    r = float(np.linalg.norm(rel, axis=1).mean())
    if r < 1e-6:
        return 0.0
    near = grown(np.array(piece.bounds), 0.5)
    mine = clip(mover, near)
    theirs = clip(other, grown(near, CAP_MM))
    if mine.is_empty() or theirs.is_empty():
        return 0.0
    to = translation(-np.array([center[0], center[1], 0.0]))
    back = translation(np.array([center[0], center[1], 0.0]))

    def clear(t):
        k = 1 + t / r
        m = np.diag([k, k, 1.0, 1.0])
        return volume(place(mine, back @ m @ to), theirs) <= CLEAR_MM3

    best = CAP_MM
    for sign in (1.0, -1.0):
        if not clear(sign * min(best, CAP_MM)):
            continue
        a, b = 0.0, min(best, CAP_MM)
        while b - a > BISECT_MM:
            m = (a + b) / 2
            a, b = (a, m) if clear(sign * m) else (m, b)
        best = min(best, b)
    return best


# --- the engagement sweep -------------------------------------------------------------


def _side(ids: list[str], bodies: dict) -> Manifold:
    solids = [bodies[i].solid for i in ids]
    out = solids[0]
    for s in solids[1:]:
        out = out + s
    return out


def sides(joint: dict, joints) -> tuple[list[str], list[str]]:
    """The bodies on each side of a compliant joint: its ends, and a flex body fixed to one of
    them by glue, a screw or a press fit."""
    a, b = [joint["a"]], [joint["b"]]
    body = (joint.get("flex") or {}).get("body")
    if body and body not in (joint["a"], joint["b"]):
        for k in joints or []:
            if k["type"] in ROOTING and not (k.get("flex")) and {k["a"], k.get("b")} in ({body, joint["a"]}, {body, joint["b"]}):
                (a if joint["a"] in (k["a"], k.get("b")) else b).append(body)
                break
    return a, b


def _candidates(joint: dict, bodies: dict, joints, flex_body: str) -> list[tuple[str, np.ndarray]]:
    """Insertion axes to try, as the way a goes on b, first that applies (COMPLIANCE 4.1)."""
    if joint.get("axis_w"):
        return [("joint.axis", unit(joint["axis_w"]))]
    f = joint.get("flex") or {}
    out = []
    if f.get("axis_w"):
        a = unit(f["axis_w"])
        out += [("flex.axis", a), ("flex.axis", -a)]
    if joint["type"] == "detent":
        for k in joints or []:
            if k["type"] == "slide" and k.get("axis_w") and (k.get("retained_by") == joint["id"] or k["a"] == joint["a"]):
                lo, hi = k["travel"]
                out_sign = 1.0 if hi > 0 or lo == 0 else -1.0
                out.append(("moving joint", -unit(k["axis_w"]) * out_sign))
                break
        else:
            # a detent that holds a hinge clicks as it turns (a bayonet lid's lock): swept by
            # turning about the hinge, not along a line
            for k in joints or []:
                if k["type"] == "hinge" and k.get("axis_w") and (k.get("retained_by") == joint["id"] or k["a"] == joint["a"]):
                    lo, hi = k["travel"]
                    out_sign = 1.0 if hi > 0 or lo == 0 else -1.0
                    origin = np.asarray(k.get("origin_w") or [0.0, 0.0, 0.0], float)
                    out.append(("moving joint", Turn(-unit(k["axis_w"]) * out_sign, origin, max(abs(lo), abs(hi)))))
                    break
    return out


def _searched(bodies: dict, flex_body: str) -> list[tuple[str, np.ndarray]]:
    verts = to_trimesh(bodies[flex_body].solid).vertices
    _, _, vt = np.linalg.svd(verts - verts.mean(axis=0), full_matrices=False)
    # world axes first: a principal axis a hair off one (a lid with one hook) is that axis
    axes = [AXES["z"], AXES["x"], AXES["y"]] + [unit(v) for v in vt]
    out: list[np.ndarray] = []
    for a in axes:
        if not any(abs(float(a @ b)) > 0.995 for b in out):
            out.append(a)
    return [("searched", s * a) for a in out for s in (1.0, -1.0)]


def _sweep(mover: Manifold, other: Manifold, off: np.ndarray, center: np.ndarray, limits: dict, quick: bool) -> dict:
    """Sweep the moving side off along `off`: every overlap piece at every step, with its
    bend (the least shift across the move that clears it), tracked from step to step. Steps are
    0.25 mm, and 0.05 mm where a catch starts, ends or changes. `quick` stops at the first collision."""
    catch = float(limits.get("catch_mm3", 0.02))
    # Work in a frame whose +Z is the move, so the boxes that clip each side hug the sweep.
    e1, e2 = _basis(off)
    rot = np.vstack([e1, e2, off])
    frame = np.eye(4)
    frame[:3, :3] = rot
    mover, other = place(mover, frame), place(other, frame)
    center = rot @ center
    off = np.array([0.0, 0.0, 1.0])
    dist = clear_distance([box(mover)], [grown(box(other), CLEAR_MM)], off)
    if not math.isfinite(dist):
        return {"collides": True, "tracks": [], "travel": 0.0, "steps": []}
    dist = max(dist, STEP_MM)
    mine = clip(mover, grown(_span(box(other), box(other) - off * dist), 0.5))
    theirs = clip(other, grown(_span(box(mover), box(mover) + off * dist), 0.5))
    if mine.is_empty() or theirs.is_empty():
        return {"collides": False, "tracks": [], "travel": dist, "steps": []}
    samples: dict[float, list] = {}

    def at(s: float) -> list:
        key = round(round(s / FINE_MM) * FINE_MM, 4)
        if key not in samples:
            found = []
            moved = place(mine, translation(off * s))
            for p in pieces(moved ^ theirs, catch):
                ring, _ = _ring(p.vertices, center, off)
                bend, d = (ring_bend(p, moved, theirs, center), _basis(off)[0]) if ring else shift_bend(p, moved, theirs, off)
                local = middle(p)
                found.append({"s": key, "c": rot.T @ local, "box": p.bounds, "bend": bend, "dir": rot.T @ d, "ring": ring})
            samples[key] = found
        return samples[key]

    def collided(got):
        return quick and any(p["bend"] >= CAP_MM for p in got)

    n = max(1, math.ceil(dist / STEP_MM))
    coarse = [k * STEP_MM for k in range(n + 1)]
    for s in coarse:
        if collided(at(s)):
            return {"collides": True, "tracks": [], "travel": dist, "steps": []}
    for s0, s1 in zip(coarse, coarse[1:]):
        p0, p1 = at(s0), at(s1)
        b0, b1 = max((p["bend"] for p in p0), default=0.0), max((p["bend"] for p in p1), default=0.0)
        if len(p0) != len(p1) or abs(b0 - b1) > 0.02:
            k0, k1 = round(max(0.0, s0 - STEP_MM) / FINE_MM), round((s1 + STEP_MM) / FINE_MM)
            for k in range(k0, k1 + 1):
                if collided(at(k * FINE_MM)):
                    return {"collides": True, "tracks": [], "travel": dist, "steps": []}
    steps = sorted(samples)
    tracks: list[list[dict]] = []
    for i, s in enumerate(steps):
        for p in samples[s]:
            best, gap = None, math.inf
            for t in tracks:
                last = t[-1]
                d = float(np.linalg.norm(last["c"] - p["c"]))
                # a track continues only from the step before: a catch that vanished is done
                if i > 0 and last["s"] == steps[i - 1] and d <= TRACK_MM + (s - last["s"]) and d < gap:
                    best, gap = t, d
            if best is not None:
                best.append(p)
            else:
                tracks.append([p])
    # Where each catch starts and ends touching, between the step it shows and the one before
    # (after) it: a piece shows only past catch_mm3, so a small catch on a ramp appears already
    # bent, and only the travel from first touch tells a ramp from a wall.
    def touching(s, near):
        return volume(place(mine, translation(off * s)), near) > TOUCH_MM3

    for t in tracks:
        near = clip(theirs, grown(t[0]["box"], 1.0))
        i = steps.index(t[0]["s"])
        if i > 0 and not near.is_empty():
            lo, hi = steps[i - 1], t[0]["s"]
            for _ in range(6):
                mid = (lo + hi) / 2
                lo, hi = (lo, mid) if touching(mid, near) else (mid, hi)
            t[0]["from"] = hi
        near = clip(theirs, grown(t[-1]["box"], 1.0))
        i = steps.index(t[-1]["s"])
        if i + 1 < len(steps) and not near.is_empty():
            lo, hi = t[-1]["s"], steps[i + 1]
            for _ in range(6):
                mid = (lo + hi) / 2
                lo, hi = (mid, hi) if touching(mid, near) else (lo, mid)
            t[-1]["to"] = lo
    collides = any(p["bend"] >= CAP_MM for t in tracks for p in t)
    return {"collides": collides, "tracks": tracks, "travel": dist, "steps": steps}


@dataclass
class Turn:
    """A turn about `axis` (right-handed) through `origin`, up to `deg` degrees: the way a
    hinge's detent goes on, in place of a line."""

    axis: np.ndarray
    origin: np.ndarray
    deg: float

    def __neg__(self) -> "Turn":
        return Turn(-self.axis, self.origin, self.deg)

    def matrix(self, deg: float) -> np.ndarray:
        a = unit(self.axis)
        k = np.array([[0, -a[2], a[1]], [a[2], 0, -a[0]], [-a[1], a[0], 0]])
        t = math.radians(deg)
        r = np.eye(3) + math.sin(t) * k + (1 - math.cos(t)) * (k @ k)
        m = np.eye(4)
        m[:3, :3] = r
        m[:3, 3] = self.origin - r @ self.origin
        return m

    def heading(self, p) -> np.ndarray:
        """The way a point at p moves as the turn goes on."""
        return unit(np.cross(unit(self.axis), np.asarray(p, float) - self.origin))

    def radius(self, p) -> float:
        rel = np.asarray(p, float) - self.origin
        a = unit(self.axis)
        return float(np.linalg.norm(rel - (rel @ a) * a))


def _sweep_turn(mover: Manifold, other: Manifold, turn: Turn, limits: dict, quick: bool) -> dict:
    """`_sweep` for a turn: the moving side turned off through the hinge's travel in steps of
    0.25 mm at its rim (0.05 mm where a catch starts, ends or changes), every overlap piece's
    bend the least shift across its own heading that clears it. `s` is arc length at the rim;
    each piece also carries `c_rest`, where it sits on the moving side at rest, and `r`, its
    radius about the axis."""
    catch = float(limits.get("catch_mm3", 0.02))
    rim = max(float(max(turn.radius(v) for v in to_trimesh(mover).vertices)), 1e-6)
    per_mm = math.degrees(1.0 / rim)
    dist = turn.deg / per_mm
    samples: dict[float, list] = {}

    def at(s: float) -> list:
        key = round(round(s / FINE_MM) * FINE_MM, 4)
        if key not in samples:
            m = turn.matrix(key * per_mm)
            moved = place(mover, m)
            back = np.linalg.inv(m)
            found = []
            for p in pieces(moved ^ other, catch):
                mid = middle(p)
                bend, d = shift_bend(p, moved, other, turn.heading(mid))
                found.append({"s": key, "c": mid, "c_rest": (back @ np.append(mid, 1.0))[:3], "dir_rest": back[:3, :3] @ d, "r": turn.radius(mid),
                              "box": p.bounds, "bend": bend, "dir": d, "ring": False})
            samples[key] = found
        return samples[key]

    def collided(got):
        return quick and any(p["bend"] >= CAP_MM for p in got)

    n = max(1, math.ceil(dist / STEP_MM))
    coarse = [min(k * STEP_MM, dist) for k in range(n + 1)]
    for s in coarse:
        if collided(at(s)):
            return {"collides": True, "tracks": [], "travel": dist, "steps": [], "rim": rim}
    for s0, s1 in zip(coarse, coarse[1:]):
        p0, p1 = at(s0), at(s1)
        b0, b1 = max((p["bend"] for p in p0), default=0.0), max((p["bend"] for p in p1), default=0.0)
        if len(p0) != len(p1) or abs(b0 - b1) > 0.02:
            k0, k1 = round(max(0.0, s0 - STEP_MM) / FINE_MM), round(min(s1 + STEP_MM, dist) / FINE_MM)
            for k in range(k0, k1 + 1):
                if collided(at(k * FINE_MM)):
                    return {"collides": True, "tracks": [], "travel": dist, "steps": [], "rim": rim}
    steps = sorted(samples)
    tracks: list[list[dict]] = []
    for i, s in enumerate(steps):
        for p in samples[s]:
            best, gap = None, math.inf
            for t in tracks:
                last = t[-1]
                d = float(np.linalg.norm(last["c"] - p["c"]))
                if i > 0 and last["s"] == steps[i - 1] and d <= TRACK_MM + (s - last["s"]) and d < gap:
                    best, gap = t, d
            if best is not None:
                best.append(p)
            else:
                tracks.append([p])

    def touching(s, near):
        return volume(place(mover, turn.matrix(s * per_mm)), near) > TOUCH_MM3

    for t in tracks:
        near = clip(other, grown(t[0]["box"], 1.0))
        i = steps.index(t[0]["s"])
        if i > 0 and not near.is_empty():
            lo, hi = steps[i - 1], t[0]["s"]
            for _ in range(6):
                mid = (lo + hi) / 2
                lo, hi = (lo, mid) if touching(mid, near) else (mid, hi)
            t[0]["from"] = hi
        near = clip(other, grown(t[-1]["box"], 1.0))
        i = steps.index(t[-1]["s"])
        if i + 1 < len(steps) and not near.is_empty():
            lo, hi = t[-1]["s"], steps[i + 1]
            for _ in range(6):
                mid = (lo + hi) / 2
                lo, hi = (mid, hi) if touching(mid, near) else (lo, mid)
            t[-1]["to"] = lo
    collides = any(p["bend"] >= CAP_MM for t in tracks for p in t)
    return {"collides": collides, "tracks": tracks, "travel": dist, "steps": steps, "rim": rim}


def _at_radius(track: list[dict], rim: float) -> list[dict]:
    """A turned catch's track with its travel read at the catch's own radius, not the rim's,
    so its slopes are the faces' own."""
    k = float(np.mean([p["r"] for p in track])) / rim
    return [{**p, "s": p["s"] * k} | ({"from": p["from"] * k} if "from" in p else {}) | ({"to": p["to"] * k} if "to" in p else {}) for p in track]


def _span(*boxes) -> np.ndarray:
    pts = np.vstack(boxes)
    return np.array([pts.min(axis=0), pts.max(axis=0)])


def _angles(track: list[dict], steps: list[float]) -> tuple[float, float]:
    """Entry (lead) and return angles from a catch's bend profile: coming out (s growing) the
    steepest rise is the return face; going in (read backwards), the steepest rise is the lead.
    Slopes are read over 0.2 mm or more, and from where the catch first touches (a piece shows
    only past catch_mm3, already a little bent): a wall is all its bend at once."""
    prof = [(p["s"], p["bend"]) for p in track]
    peak_s, peak_b = max(prof, key=lambda q: q[1])
    # how far the catch travels from first touch to its first sample, each way
    before = track[0]["s"] - track[0]["from"] if "from" in track[0] else None
    after = track[-1]["to"] - track[-1]["s"] if "to" in track[-1] else None

    def side(seq, onset):
        # slopes over at least 0.2 mm of travel: each bend is bisected to 0.01 mm, which over
        # one 0.05 mm step would read a 18° ramp as 28°
        rise = 0.0
        for i, (s0, b0) in enumerate(seq):
            far = next(((s1, b1) for s1, b1 in seq[i + 1 :] if abs(s1 - s0) >= SLOPE_MM - 1e-9), None)
            if far is not None:
                rise = max(rise, (far[1] - b0) / abs(far[0] - s0))
        # a face shorter than that: its whole rise, from where the piece shows to its top
        top = next((i for i, (_, b) in enumerate(seq) if b >= 0.95 * peak_b), None)
        if top:
            rise = max(rise, (seq[top][1] - seq[0][1]) / max(abs(seq[top][0] - seq[0][0]), 1e-9))
        # and from first touch: a wall is all its bend at once
        if onset is not None and seq:
            reach = abs(seq[top or 0][0] - seq[0][0]) + onset
            rise = max(rise, seq[top or 0][1] / max(reach, 1e-3))
        return math.degrees(math.atan(max(rise, 0.0)))

    out_side = [q for q in prof if q[0] <= peak_s]  # coming out: from the first sample up to the peak
    in_side = [q for q in reversed(prof) if q[0] >= peak_s]  # going in: from the far end down to the peak
    return side(in_side, after), side(out_side, before)


def engage(joint: dict, bodies: dict, limits: dict, fits: dict | None, joints=None, materials=None) -> dict:
    """How a compliant joint goes on (COMPLIANCE 4.1 and 10.4)."""
    flex_body = (joint.get("flex") or {}).get("body") or joint["a"]
    a_ids, b_ids = sides(joint, joints)
    out = {
        "joint": joint["id"],
        "type": joint["type"],
        "a": joint["a"],
        "b": joint["b"],
        "a_side": a_ids,
        "b_side": b_ids,
        "flex_body": flex_body,
        "host": joint["b"] if flex_body in a_ids else joint["a"],
        "axis_w": None,
        "axis_from": None,
        "ok": False,
        "reason": None,
        "travel_mm": 0.0,
        "rest_gap_mm": None,
        "catches": [],
    }
    if flex_body not in a_ids + b_ids or flex_body not in bodies:
        out["reason"] = "unrooted"
        return out
    mover, other = _side(a_ids, bodies), _side(b_ids, bodies)
    center = to_trimesh(bodies[flex_body].solid).center_mass
    mat = (materials or {}).get(bodies[flex_body].material) or {}
    lock = math.degrees(math.atan(1 / float(mat.get("mu_high", DEFAULT_MU_HIGH))))
    on_a = flex_body in a_ids

    def measure(on, quick: bool) -> dict | None:
        off = -on
        turned = isinstance(off, Turn)
        sw = _sweep_turn(mover, other, off, limits, quick) if turned else _sweep(mover, other, off, center, limits, quick)
        if sw["collides"] and quick:
            return None
        catches = []
        for t in sw["tracks"]:
            peak = max(t, key=lambda p: p["bend"])
            lead, ret = _angles(_at_radius(t, sw["rim"]) if turned else t, sw["steps"])
            rest = next((p["bend"] for p in t if p["s"] == 0.0), 0.0)
            if turned:
                point = peak["c_rest"] if on_a else peak["c"]
                peak = {**peak, "dir": peak["dir_rest"] if on_a else peak["dir"]}
            else:
                shift_a = -off * peak["s"]  # back to a at rest
                point = peak["c"] + shift_a if on_a else peak["c"]
            bend = peak["dir"] if on_a else -peak["dir"]
            catches.append(
                {
                    "point_w": _r(point),
                    "bend_w": _r(bend, 4),
                    "deflection_mm": round(float(min(peak["bend"], CAP_MM)), 3),
                    "ring": bool(peak["ring"]),
                    "lead_deg": round(lead, 1),
                    "return_deg": round(ret, 1),
                    "rest_mm": round(float(rest), 3),
                    "at_mm": round(float(peak["s"]), 2),
                    "span_mm": [round(float(min(p["s"] for p in t)), 2), round(float(max(p["s"] for p in t)), 2)],
                    "center_w": _r(center),
                    "track_w": [_r(p["c"]) for p in t[:: max(1, len(t) // 24)]] + [_r(t[-1]["c"])],
                }
            )
        deepest = max((c["deflection_mm"] for c in catches), default=0.0)
        wall = max((c["lead_deg"] for c in catches), default=0.0)
        reason = None
        if sw["collides"] or deepest >= CAP_MM:
            reason = "collision"
        elif wall >= lock:
            reason = "wall"
        return {"on": on, "catches": catches, "travel": sw["travel"], "deepest": deepest, "wall": wall, "reason": reason, "lock": lock}

    tried = []
    for name, on in _candidates(joint, bodies, joints, flex_body):
        r = measure(on, quick=name != "joint.axis")
        if r is not None and name == "moving joint":
            r = _one_way(r)
        if r is not None:
            tried.append((name, r))
    good = [t for t in tried if t[1]["reason"] is None]
    if not good:
        for name, on in _searched(bodies, flex_body):
            r = measure(on, quick=True)
            if r is not None:
                tried.append((name, r))
        good = [t for t in tried if t[1]["reason"] is None]
    pick = good or tried
    if not pick:
        out["reason"] = "collision"
        return out
    # a way with catches before a way with none, then the least bend
    name, r = min(pick, key=lambda t: (not t[1]["catches"], t[1]["deepest"]))
    on = r["on"]
    if isinstance(on, Turn):
        # a turned detent's axis is the way its first catch moves going on, at rest
        out["turn"] = {"axis_w": _r(on.axis, 4), "origin_w": _r(on.origin), "deg": on.deg}
        on = on.heading(r["catches"][0]["point_w"]) if r["catches"] else unit(np.cross(on.axis, AXES["z"] if abs(on.axis[2]) < 0.9 else AXES["x"]))
        r = {**r, "on": on}
    out.update(
        axis_w=_r(r["on"], 4),
        axis_from=name,
        ok=r["reason"] is None,
        reason=r["reason"],
        travel_mm=round(float(r["travel"]), 2),
        catches=r["catches"],
        lock_deg=round(lock, 1),
    )
    out["rest_gap_mm"] = rest_gap(bodies[flex_body].solid, _side([i for i in (a_ids if not on_a else b_ids)], bodies), r["on"], r["catches"])
    return out


def _one_way(r: dict) -> dict:
    """A detent swept along its slide whose faces are walls one way and ramps the other is a
    ratchet: it goes on the free way (along the slide's travel), and its walls are its
    return faces, which lock it one way (COMPLIANCE 6.4, permanent_catch)."""
    if r["reason"] != "wall" or not r["catches"] or any(c["return_deg"] >= r["lock"] for c in r["catches"]):
        return r
    catches = [{**c, "lead_deg": c["return_deg"], "return_deg": c["lead_deg"]} for c in r["catches"]]
    wall = max(c["lead_deg"] for c in catches)
    return {**r, "on": -r["on"], "catches": catches, "wall": wall, "reason": None}


def rest_gap(flexing: Manifold, other: Manifold, axis: np.ndarray, catches: list[dict]) -> float | None:
    """The least gap, measured along the surface normal, between the flexing body's side faces
    and the other side, away from the catches: how loose a connector sits in its hole."""
    region = grown(box(other), 1.0)
    near = clip(flexing, region)
    if near.is_empty():
        return None
    mesh = to_trimesh(near)
    if len(mesh.faces) == 0:
        return None
    n = int(min(20_000, max(2_000, mesh.area * 4)))
    pts, faces = trimesh.sample.sample_surface(mesh, n, seed=0)
    normals = mesh.face_normals[faces]
    keep = np.abs(normals @ unit(axis)) < 0.5
    for c in catches:
        keep &= np.linalg.norm(pts - np.asarray(c["point_w"]), axis=1) > TRACK_MM
    pts, normals = pts[keep], normals[keep]
    if len(pts) == 0:
        return None
    theirs = to_trimesh(clip(other, grown(box(near), 2.0)))
    if len(theirs.faces) == 0:
        return None
    dense = np.vstack([theirs.vertices, trimesh.sample.sample_surface(theirs, 20_000, seed=1)[0]])
    approx, _ = cKDTree(dense).query(pts, distance_upper_bound=1.5)
    close = np.isfinite(approx)
    if not close.any():
        return None
    pts, normals = pts[close], normals[close]
    q, dist, _ = trimesh.proximity.closest_point(theirs, pts)
    toward = np.einsum("ij,ij->i", q - pts, normals)
    facing = (dist > 1e-6) & (toward > 0.7 * dist)
    if not facing.any():
        return None
    return round(float(dist[facing].min()), 3)


# --- passing a catch while taking the assembly apart -------------------------------------


def passable(piece_solid, move_axis_w, engagements, limits, moved=(), delta=None, mover=None, other=None) -> tuple[bool, dict | None]:
    """Whether one overlap piece met while a part moves along `move_axis_w` is a measured catch
    it may pass (COMPLIANCE 4.1): within 2 mm of a catch's track of one of `engagements` (those
    between the two bodies), along that joint's axis, bending no more than the catch did going
    on plus flex_slack_mm, on a joint that goes on (`ok`). `moved` are the bodies moving by
    `delta`, so the piece is compared in the frame the track was measured in. `mover` and
    `other` (the two solids, placed) let a piece whose spread is over the allowance be
    measured exactly. Returns the catch it matched (with the joint id) or None."""
    piece = piece_solid if isinstance(piece_solid, trimesh.Trimesh) else to_trimesh(piece_solid)
    axis = unit(move_axis_w)
    slack = float(limits.get("flex_slack_mm", 0.1))
    c = middle(piece)
    delta = np.zeros(3) if delta is None else np.asarray(delta, float)
    exact = None
    near = None
    for e in engagements:
        if not e.get("axis_w") or abs(float(unit(e["axis_w"]) @ axis)) < AXIS_COS:
            continue
        shift = delta if any(i in moved for i in e.get("b_side") or [e["b"]]) else np.zeros(3)
        here = c - shift
        for k in e["catches"]:
            track = np.asarray(k["track_w"], float)
            if _to_polyline(here, track) > TRACK_MM:
                continue
            near = {**k, "joint": e["joint"], "ok": e["ok"], "reason": e.get("reason")}
            if not e["ok"]:
                continue
            allow = k["deflection_mm"] + slack
            if k["ring"]:
                ring_center = np.asarray(k["center_w"], float) + shift
                if mover is not None and other is not None:
                    bend = ring_bend(piece, mover, other, ring_center, axis)
                else:
                    _, bend = _ring(piece.vertices, ring_center, axis)
            else:
                bend, _ = spread_bend(piece.vertices, axis)
                if bend > allow and mover is not None and other is not None:
                    if exact is None:
                        exact, _ = shift_bend(piece, mover, other, axis)
                    bend = min(bend, exact)
            near["bend_mm"] = round(float(bend), 3)
            if bend <= allow:
                return True, near
    return False, near


def _to_polyline(p: np.ndarray, pts: np.ndarray) -> float:
    if len(pts) == 1:
        return float(np.linalg.norm(p - pts[0]))
    a, b = pts[:-1], pts[1:]
    ab = b - a
    t = np.clip(np.einsum("ij,ij->i", p - a, ab) / np.maximum(np.einsum("ij,ij->i", ab, ab), 1e-12), 0, 1)
    return float(np.min(np.linalg.norm(a + ab * t[:, None] - p, axis=1)))


def _r(v, nd: int = 3) -> list[float]:
    return [round(float(x), nd) + 0.0 for x in v]


# --- issues ------------------------------------------------------------------------


def _across(solid: Manifold, axis) -> float:
    """How wide a body is across an axis (its box's largest extent square to it)."""
    if not axis:
        return float(np.ptp(box(solid), axis=0).max())
    pts = to_trimesh(solid).vertices
    a = unit(axis)
    flat = pts - np.outer(pts @ a, a)
    return float(np.ptp(flat, axis=0).max())


def issues_of(engagements: list[dict], bodies: dict, fits: dict | None, connectors: set[str]) -> list[dict]:
    """snap_blocked for a joint that can't be pushed on, tight_fit for a connector that sits
    closer to its hole than the printer's slip fit (COMPLIANCE 6.4)."""
    from clay_py.mechanics_common import make_issue

    out = []
    for e in engagements:
        name = e["flex_body"]
        # a pin goes into what it pins; a lid, a cap or a half goes onto what it covers
        into = e["a"] == name and _across(bodies[e["a"]].solid, e["axis_w"]) < 0.5 * _across(bodies[e["b"]].solid, e["axis_w"])
        pair = f"{e['a']} can't be pushed {'into' if into else 'onto'} {e['b']}"
        if e["reason"] == "wall":
            worst = max(e["catches"], key=lambda c: c["lead_deg"])
            out.append(
                make_issue(
                    "snap_blocked",
                    "error",
                    [e["a"], e["b"]],
                    f"{pair}: its catch meets a flat face ({worst['lead_deg']:.0f}°), steeper than the {e.get('lock_deg', 63):.0f}° a push can slide past.",
                    "Chamfer the hole's mouth or the catch's entry face at 30 to 45°.",
                    joint=e["joint"],
                    where=worst["point_w"],
                )
            )
        elif e["reason"] == "collision":
            out.append(
                make_issue(
                    "snap_blocked",
                    "error",
                    [e["a"], e["b"]],
                    f"{pair}: along every way it could go on, it runs into more than {CAP_MM:g} mm of solid material, which no catch bends past.",
                    "Make the catch shallower (0.2 to 0.5 mm), or give it a straight way in; declare the joint's axis if it goes on along a slant.",
                    joint=e["joint"],
                )
            )
        # grip fins and crush ribs touch what they hold by design: no slip fit to keep
        if e["type"] == "press" or name not in connectors or e.get("rest_gap_mm") is None:
            continue
        fit = (fits or {}).get(bodies[name].material) or {}
        slip = float(fit["slip"]) if fit.get("source") == "measured" and fit.get("slip") is not None else DEFAULT_SLIP_MM
        if e["rest_gap_mm"] < slip:
            host = e["b"] if name == e["a"] else e["a"]
            words = "this printer needs" if fit.get("source") == "measured" else "a typical printer needs"
            out.append(
                make_issue(
                    "tight_fit",
                    "warning",
                    [name, host],
                    f"{name} sits {e['rest_gap_mm']:.2f} mm from {host}'s hole wall; {words} {slip:.2f} mm to slide it in.",
                    f"Open the hole to {slip:.2f} mm clearance a side (clay_fit(\"slip\")), or print the tolerance coupon.",
                    joint=e["joint"],
                )
            )
    return out
