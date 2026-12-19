"""Assembly by disassembly (docs/ASSEMBLY.md 3.4, docs/COMPLIANCE.md 5).

Take the assembly apart one body at a time: hardware out along its own +Z, parts along the
way their snaps go on, their joint axes or motion path, away from what they rest on, then
along the world axes. A move works when it carries the body clear of every remaining body's
box plus 5 mm without growing its interference with any of them, except where the overlap is
a measured catch of a compliant joint between the two that it may push past
(`mechanics_catch.passable`). A part with snap pins or clips seated in it comes off with
them when they come out of it on their own, and those come out first, in the hand (bench
steps). The steps, reversed, are the assembly order.
"""

import math

import numpy as np
from manifold3d import Manifold
from scipy.spatial.transform import Rotation, Slerp

from clay_py import mechanics_catch as catch
from clay_py.mechanics_common import and_words
from clay_py.mechanics_world import (
    AXES,
    Group,
    State,
    box,
    clear_distance,
    clip,
    contacts,
    grown,
    place,
    scene_for,
    translation,
    unit,
    volume,
)
from clay_py.negative import to_trimesh

CLEAR_MM = 5.0
LIFTS_MM = (3.0, 8.0, 15.0)
MAX_MM = 1000.0
STEP_MM = 0.5
WORLD = [("+z", AXES["z"]), ("-z", -AXES["z"]), ("+x", AXES["x"]), ("-x", -AXES["x"]), ("+y", AXES["y"]), ("-y", -AXES["y"])]
ACTIONS = {"slide": "slide", "hinge": "hinge", "snap": "snap", "press": "press", "glue": "glue", "rests": "drop", "thread": "thread"}
COMPLIANT = ("snap", "detent", "press")
RIGID = ("glue", "screw", "press", "magnet")
HARDWARE_ACTIONS = {"screw": "screw", "wood_screw": "screw", "insert": "heat_set", "magnet": "press", "pin": "press", "bearing": "press"}
SEPARATE = (2000, 5.0, 20.0, -0.05)  # directions tried, percentile of contacts allowed against it, refine cone (deg), least score
SEPARATE_CONTACTS = 4000  # contact normals it looks at, at most


def _label(v: np.ndarray) -> str:
    for name, a in WORLD:
        if np.allclose(v, a, atol=1e-6):
            return name
    return "[" + ",".join(f"{x:.2f}" for x in v) + "]"


OWN_LABELS = {"own": "+Z (its own)", "own-": "-Z (its own)"}

WAY_WORDS = {
    "+z": "up",
    "-z": "down",
    "+x": "right",
    "-x": "left",
    "+y": "back",
    "-y": "out the front",
    "path": "along its motion path",
    "+Z (its own)": "along its own axis",
    "-Z (its own)": "back along its own axis",
}


def _way(label: str) -> str:
    if label in WAY_WORDS:
        return WAY_WORDS[label]
    return "straight off what it touches" if label.startswith("[") else label


def _stuck_line(bid: str, attempts: list[tuple]) -> str:
    """'frame can't come out: tray is in the way up, down, left and right, and post going back.'
    The user reads it on a phone: words for the ways tried, grouped by what blocks them. A
    catch that blocks says why in its own sentence (COMPLIANCE 5.7)."""
    by: dict[str | None, list[str]] = {}
    whys: list[str] = []
    for label, blocker, *rest in attempts:
        why = rest[0] if rest else None
        if why:
            if why not in whys:
                whys.append(why)
            continue
        if " then " in label:  # the two-leg tries add nothing a reader can act on
            continue
        way = _way(label)
        if way not in by.setdefault(blocker, []):
            by[blocker].append(way)
    lines = []
    if by:
        parts = [f"{b} is in the way going {and_words(ways)}" if b else f"going {and_words(ways)} never gets clear" for b, ways in by.items()]
        lines.append(f"{bid} can't come out: {'; '.join(parts)}.")
    lines += whys
    return " ".join(lines) if lines else f"{bid} can't come out: no way out was found."


def _between(m0: np.ndarray, m1: np.ndarray, f: float) -> np.ndarray:
    if np.allclose(m0, m1, atol=1e-12):
        return m0
    out = np.eye(4)
    out[:3, :3] = Slerp([0, 1], Rotation.from_matrix([m0[:3, :3], m1[:3, :3]]))(f).as_matrix()
    out[:3, 3] = m0[:3, 3] + (m1[:3, 3] - m0[:3, 3]) * f
    return out


class Planner:
    def __init__(self, bodies, groups: list[Group], joints, frames, ground, limits, engagements=(), extra_links=()):
        self.bodies = bodies
        self.groups = groups
        self.joints = [j for j in joints if j.get("b") is not None]
        self.joint_by = {j["id"]: j for j in self.joints}
        self.frames = frames
        self.limits = limits
        self.fixed = {b.id for b in bodies.values() if b.id in ground or b.role == "context"}
        self.order = {bid: i for i, bid in enumerate(bodies)}
        self.rigid = _rigid(bodies, self.joints, extra_links)
        self.engagements = [e for e in engagements if e.get("catches") is not None]
        self.engs: dict[frozenset, list[dict]] = {}
        for e in self.engagements:
            a_side = {m for x in e.get("a_side") or [e["a"]] for m in self.rigid_members(x)}
            b_side = {m for x in e.get("b_side") or [e["b"]] for m in self.rigid_members(x)}
            for x in a_side:
                for y in b_side:
                    if x != y:
                        self.engs.setdefault(frozenset((x, y)), []).append(e)
        self.compliant = [j for j in self.joints if _compliant(j)]
        self.bending = {(j.get("flex") or {}).get("body") for j in self.compliant} - {None}
        self.connectors = self.connectors_of(self.joints)
        self.touch = self._contacts()
        self.pulls: dict[tuple[str, frozenset], list[np.ndarray]] = {}

    @staticmethod
    def connectors_of(joints) -> set[str]:
        """Parts that click into two parts or more as the flex body of each joint: a snap pin,
        a double-sided clip (COMPLIANCE 3.2)."""
        ends: dict[str, set] = {}
        for j in joints:
            body = (j.get("flex") or {}).get("body")
            if _compliant(j) and body in (j["a"], j.get("b")):
                ends.setdefault(body, set()).add(j["b"] if body == j["a"] else j["a"])
        return {c for c, e in ends.items() if len(e) >= 2}

    def rigid_members(self, bid: str) -> list[str]:
        return [o for o, r in self.rigid.items() if r == self.rigid.get(bid)] or [bid]

    def seated(self, host: str, present: set[str]) -> list[str]:
        """Connectors that go into `host` first: each is a and flex body of a compliant joint to it."""
        out = []
        for j in self.compliant:
            c = j["a"]
            if j["b"] == host and c in self.connectors and j["flex"].get("body") == c and c in present and c not in out:
                out.append(c)
        return sorted(out, key=self.order.get)

    def _contacts(self) -> dict[str, dict]:
        """Each body's contact points, normals and the body each one touches, at rest."""
        singles = [Group(i, b.id, [b.id], b.solid, False, b.mass_g, np.zeros(3)) for i, b in enumerate(self.bodies.values())]
        out = {}
        for g in singles:
            if g.objects[0] in self.fixed:
                continue
            c = contacts(scene_for(g, singles, self.bodies, State("rest", "rest")), density=1.0)
            out[g.objects[0]] = {"points": c.points, "normals": c.normals, "bodies": np.array(c.bodies, dtype=object)}
        return out

    def _touching(self, bid: str, present: set[str]) -> set[str]:
        t = self.touch.get(bid)
        if t is None or len(t["bodies"]) == 0:
            return set()
        return {b for b in set(t["bodies"].tolist()) if b in present}

    def _away(self, bid: str, present: set[str]) -> list[np.ndarray]:
        """The directions that pull a body straight off what it touches: a world axis within
        25° of the mean contact normal, the exact mean normal, then the direction most of the
        contacts face. A plug glued into a slanted cut only comes out along its own axis, which
        the mean normal misses when the cut also touches elsewhere (compliance trap 2). They
        change only when a body it touches leaves, so each is worked out once."""
        key = (bid, frozenset(self._touching(bid, present)))
        if key not in self.pulls:
            self.pulls[key] = self._pulls(bid, key[1])
        return self.pulls[key]

    def _pulls(self, bid: str, touching: frozenset) -> list[np.ndarray]:
        if not touching:
            return []
        t = self.touch[bid]
        keep = np.array([b in touching for b in t["bodies"].tolist()])
        normals = -t["normals"][keep]
        out = []
        n = normals.mean(axis=0)
        if np.linalg.norm(n) >= 0.2:
            n = unit(n)
            out += [a for _, a in WORLD if n @ a > math.cos(math.radians(25))][:1] + [n]
        s = _separating(normals)
        if s is not None:
            out.append(s)
        unique = []
        for d in out:
            if not any(np.allclose(d, u, atol=1e-3) for u in unique):
                unique.append(d)
        return unique

    def directions(self, bid: str, present: set[str]) -> list[tuple[str, object]]:
        b = self.bodies[bid]
        if b.role == "hardware":
            # a pin has no head: it can leave its bore by either end
            return [("+z", "own"), ("-z", "own-")] if (b.item or {}).get("kind") == "pin" else [("+z", "own")]
        out: list[tuple[str, object]] = []
        # the way each of its snaps goes on, backwards, first (COMPLIANCE 5.3)
        for e in self.engagements:
            if bid in (e.get("a_side") or [e["a"]]) and e.get("axis_w") and e["b"] in present:
                out.append((f"back along the way {e['joint']} goes on", -unit(e["axis_w"])))
        for j in self.joints:
            if j["a"] == bid and j.get("axis_w") and j["type"] in ("slide", "spring"):
                lo, hi = j["travel"]
                out.append((j["id"], unit(j["axis_w"]) * (1 if hi > 0 or lo == 0 else -1)))
        if bid in self.frames:
            out.append(("path", "path"))
        out += [("away", d) for d in self._away(bid, present)]
        out += [(name, a) for name, a in WORLD]
        unique, seen = [], []
        for name, d in out:
            if isinstance(d, np.ndarray):
                if any(isinstance(s, np.ndarray) and np.allclose(s, d, atol=1e-3) for s in seen):
                    continue
                seen.append(d)
            unique.append((name, d))
        return unique

    def _pieces(self, ids: list[str], how) -> list[tuple[str, Manifold, np.ndarray | None]]:
        """What moves: each copy of hardware along its own +Z, everything else as given."""
        pieces = []
        for i in ids:
            b = self.bodies[i]
            if isinstance(how, str) and how in ("own", "own-"):
                sign = -1.0 if how == "own-" else 1.0
                pieces += [(i, place(b.local, c), sign * unit(c[:3, 2])) for c in b.copies]
            else:
                pieces.append((i, b.solid, how if isinstance(how, np.ndarray) else None))
        return pieces

    def _allowed(self, mover: str, other: str) -> dict | None:
        b = self.bodies[mover]
        o = self.bodies[other]
        if b.role == "hardware" and other in ((b.item or {}).get("grips") or []):
            return {"any": True}
        if o.role == "hardware" and mover in ((o.item or {}).get("grips") or []):
            return {"any": True}
        engs = self.engs.get(frozenset((mover, other)))
        return {"engs": engs} if engs else None

    def _blocked(self, owner, other, moved, ob, d, delta, allow, ids) -> tuple[bool, str | None]:
        """Whether an overlap that grew blocks the move: every piece of it must be a catch the
        move may pass. Returns (blocked, a sentence saying why when a catch is what blocks)."""
        engs = (allow or {}).get("engs")
        bends = owner in self.bending or other in self.bending
        if not engs and not bends:
            return True, None
        found = catch.pieces(moved ^ ob, float(self.limits.get("catch_mm3", 0.02)))
        if not found:
            return False, None
        for piece in found:
            if engs and d is not None:
                ok, k = catch.passable(piece, d(piece) if callable(d) else d, engs, self.limits, moved=set(ids), delta=delta, mover=moved, other=ob)
                if ok:
                    continue
                return True, _why(owner, other, k)
            if not engs and catch.spread_bend(piece.vertices, (d(piece) if callable(d) else d) if d is not None else AXES["z"])[0] < catch.CAP_MM:
                flexer = owner if owner in self.bending else other
                rest = other if flexer == owner else owner
                return True, f"The catch between {flexer} and {rest} has no joint: add a snap joint between them with flex body {flexer}."
            return True, None
        return False, None

    def try_move(self, ids: list[str], how, present: set[str]) -> dict:
        """Move `ids` out: straight (a vector, or 'own' +Z per copy), along their motion path,
        or ('lift', d1, h, d2): h mm along d1 out of a pocket, then along d2 until clear."""
        others = [o for o in present if o not in ids]
        if isinstance(how, str) and how == "path":
            return self._path(ids, others)
        obstacles = [grown(box(self.bodies[o].solid), CLEAR_MM) for o in others]
        if isinstance(how, tuple):
            _, d1, h, d2 = how
            pieces = self._pieces(ids, d2)
            rest = max(clear_distance([box(place(s, translation(d1 * h)))], obstacles, d2) for _, s, _ in pieces)
            if not math.isfinite(rest) or rest > MAX_MM:
                return {"ok": False, "blocker": None}

            def lifted(s, _d):
                return translation(d1 * min(s, h) + d2 * max(0.0, s - h))

            r = self._sweep(ids, pieces, others, h + rest, lifted, lambda s, _d: d1 if s <= h else d2)
            if r["ok"]:
                r.update(distance=rest, then={"direction": d1, "distance_mm": h})
            return r
        pieces = self._pieces(ids, how)
        dist = max(clear_distance([box(s)], obstacles, d) for _, s, d in pieces)
        if not math.isfinite(dist) or dist > MAX_MM:
            return {"ok": False, "blocker": None}
        return self._sweep(ids, pieces, others, dist, lambda s, d: translation(d * s), lambda s, d: d)

    def lifts(self, bid: str, present: set[str]) -> list[tuple[str, tuple]]:
        """Two-leg moves for a piece sitting in a pocket: out of it first, then away."""
        out = []
        firsts = [("+z", AXES["z"])]
        firsts += [("away", d) for d in self._away(bid, present) if not np.allclose(d, AXES["z"])]
        for name1, d1 in firsts:
            for h in LIFTS_MM:
                for name2, d2 in WORLD:
                    if abs(d2 @ d1) > 0.99:
                        continue
                    out.append((f"{name1} {h:g} mm then {name2}", ("lift", d1, h, d2)))
        return out

    def _sweep(self, ids, pieces, others, dist, delta, heading) -> dict:
        pairs = []
        for owner, solid, d in pieces:
            region = _span(box(solid), box(place(solid, delta(dist, d))))
            for o in others:
                ob = clip(self.bodies[o].solid, grown(region, 1.0))
                if ob.is_empty() or ob.volume() < 1e-9:
                    continue
                allow = self._allowed(owner, o)
                if allow and allow.get("any"):
                    continue
                pairs.append((owner, solid, d, o, ob, volume(solid, ob), allow))
        if not pairs:
            return {"ok": True, "distance": dist}
        n = max(1, math.ceil(dist / STEP_MM))
        order = sorted(range(1, n + 1), key=lambda k: (k & -k) * -1)
        for k in order:
            s = dist * k / n
            for owner, solid, d, o, ob, base, allow in pairs:
                m4 = delta(s, d)
                m = place(solid, m4)
                v = volume(m, ob)
                if v - base <= self.limits["contact_mm3"]:
                    continue
                blocked, why = self._blocked(owner, o, m, ob, heading(s, d), m4[:3, 3], allow, ids)
                if blocked:
                    return {"ok": False, "blocker": o, "at": s, "why": why}
        return {"ok": True, "distance": dist}

    def _path(self, ids, others) -> dict:
        if len(ids) != 1 or ids[0] not in self.frames:
            return {"ok": False, "blocker": None}
        bid = ids[0]
        f = self.frames[bid]
        mats = [np.asarray(m, float).reshape(4, 4) for m in f["matrices"]]
        rest_inv = np.linalg.inv(mats[0])
        deltas = [m @ rest_inv for m in mats]
        body = self.bodies[bid]
        verts = to_trimesh(body.solid).vertices
        poses = [deltas[0]]
        for d0, d1 in zip(deltas, deltas[1:]):
            travel = np.linalg.norm((verts @ (d1 - d0)[:3, :3].T) + (d1 - d0)[:3, 3], axis=1).max()
            m = max(1, math.ceil(travel / STEP_MM))
            poses += [_between(d0, d1, i / m) for i in range(1, m + 1)]
        last = deltas[-1]
        tail = unit(deltas[-1][:3, 3] - deltas[-2][:3, 3]) if len(deltas) > 1 else None
        obstacles = [grown(box(self.bodies[o].solid), CLEAR_MM) for o in others]
        end_solid = place(body.solid, last)
        extra = 0.0
        if tail is not None and np.linalg.norm(tail) > 0:
            extra = clear_distance([box(end_solid)], obstacles, tail)
            if not math.isfinite(extra) or extra > MAX_MM:
                return {"ok": False, "blocker": None}
            n = max(1, math.ceil(extra / STEP_MM))
            poses += [translation(tail * extra * k / n) @ last for k in range(1, n + 1)]
        elif clear_distance([box(end_solid)], obstacles, np.zeros(3)) > 0:
            return {"ok": False, "blocker": None}
        region = _span(*[box(place(body.solid, p)) for p in (poses[0], poses[len(poses) // 2], poses[-1])])
        for o in others:
            ob = clip(self.bodies[o].solid, grown(region, 1.0))
            if ob.is_empty() or ob.volume() < 1e-9:
                continue
            allow = self._allowed(bid, o)
            if allow and allow.get("any"):
                continue
            base = volume(body.solid, ob)
            for i, p in enumerate(poses[1:], 1):
                m = place(body.solid, p)
                v = volume(m, ob)
                if v - base <= self.limits["contact_mm3"]:
                    continue
                heading = unit(p[:3, 3] - poses[i - 1][:3, 3])
                heading = heading if np.linalg.norm(heading) > 0 else None
                if np.abs(p[:3, :3] - poses[i - 1][:3, :3]).max() > 1e-9:
                    # a step that turns (a bayonet lid's twist): each piece of the overlap
                    # moves its own way
                    step = poses[i - 1] @ np.linalg.inv(p)

                    def heading(piece, step=step):
                        c = catch.middle(piece)
                        return unit(c - (step @ np.append(c, 1.0))[:3])

                blocked, why = self._blocked(bid, o, m, ob, heading, p[:3, 3], allow, ids)
                if blocked:
                    return {"ok": False, "blocker": o, "why": why}
        travel = float(np.linalg.norm(last[:3, 3])) + extra
        return {"ok": True, "distance": travel, "direction": -unit(poses[1][:3, 3] - poses[0][:3, 3]) if len(poses) > 1 else None}

    def tool_access(self, bid: str, present: set[str]) -> str | None:
        b = self.bodies[bid]
        item = b.item or {}
        tool = item.get("tool")
        if b.role != "hardware" or not tool or item.get("kind") not in ("screw", "wood_screw"):
            return None
        head = float((item.get("dims") or {}).get("head_h", 0.0))
        for c in b.copies:
            z = unit(c[:3, 2])
            start = c[:3, 3] + z * head
            cyl = Manifold.cylinder(float(tool["length"]), float(tool["d"]) / 2, float(tool["d"]) / 2, 24)
            align = np.eye(4)
            align[:3, :3] = _frame(z)
            align[:3, 3] = start
            cyl = place(cyl, align)
            for o in present:
                if o == bid:
                    continue
                if volume(cyl, self.bodies[o].solid) > self.limits["contact_mm3"]:
                    return o
        return None




def _separating(normals: np.ndarray) -> np.ndarray | None:
    """The direction nearly every contact faces (normals pointing away from what the body
    touches): of SEPARATE[0] directions over the sphere, the one whose worst SEPARATE[1] % of
    contacts face it best, then the mean of the contacts within SEPARATE[2]° of it, which a
    drafted plug's seat and land make its axis. None when every direction runs into much."""
    count, pct, cone, least = SEPARATE
    if len(normals) == 0:
        return None
    n = normals[:: max(1, math.ceil(len(normals) / SEPARATE_CONTACTS))]
    i = np.arange(count) + 0.5
    z = 1.0 - 2.0 * i / count
    r = np.sqrt(np.clip(1.0 - z * z, 0.0, 1.0))
    th = math.pi * (1.0 + math.sqrt(5.0)) * i
    dirs = np.stack([np.cos(th) * r, np.sin(th) * r, z], axis=1)
    score = np.percentile(n @ dirs.T, pct, axis=0)
    k = int(np.argmax(score))
    if score[k] < least:
        return None
    near = n[n @ dirs[k] > math.cos(math.radians(cone))]
    m = near.sum(axis=0) if len(near) else dirs[k]
    return unit(m) if np.linalg.norm(m) > 1e-9 else dirs[k]


def _compliant(j: dict) -> bool:
    return j["type"] in COMPLIANT and bool(j.get("flex"))


def _rigid(bodies, joints, extra_links) -> dict[str, int]:
    """Bodies that move as one in a step: glued, screwed, pressed (without flex) or
    magnet-fixed together, with the hardware those joints use and hardware that grips a part.
    Snaps are not here: a snapped piece is its own step (COMPLIANCE 5.4)."""
    import networkx as nx

    graph = nx.Graph()
    graph.add_nodes_from(bodies)
    for j in joints:
        if j["type"] in RIGID and not _compliant(j) and j["a"] in bodies and j["b"] in bodies:
            graph.add_edge(j["a"], j["b"])
    for b in bodies.values():
        for g in (b.item or {}).get("grips") or []:
            if g in bodies:
                graph.add_edge(b.id, g)
    for a, b in extra_links:
        if a in bodies and b in bodies:
            graph.add_edge(a, b)
    out = {}
    for i, comp in enumerate(nx.connected_components(graph)):
        for o in comp:
            out[o] = i
    return out


def _why(owner: str, other: str, k: dict | None) -> str | None:
    """A catch that blocks, in words the user can act on (COMPLIANCE 5.7)."""
    if not k:
        return None
    if not k.get("ok"):
        if k.get("reason") == "wall":
            return f"{owner} can't come out of {other}: its catch's entry face is a wall ({k['lead_deg']:.0f}°), so it can't be pushed on."
        return f"{owner} can't come out of {other}: its catch runs into solid material that nothing bends past."
    if "bend_mm" in k:
        return f"{owner} can't come out of {other}: its catch needs {k['bend_mm']:.2f} mm of bend here, and it bends {k['deflection_mm']:.2f} mm going on along {k['joint']}."
    return None


def _frame(z: np.ndarray) -> np.ndarray:
    helper = np.array([1.0, 0, 0]) if abs(z[0]) < 0.9 else np.array([0, 1.0, 0])
    x = unit(np.cross(helper, z))
    y = np.cross(z, x)
    return np.column_stack([x, y, z])


def _span(*boxes) -> np.ndarray:
    pts = np.vstack(boxes)
    return np.array([pts.min(axis=0), pts.max(axis=0)])


def _action(p: Planner, ids: list[str], placed: set[str]) -> str:
    """How a step goes in: by its parts' joints to what is already there; hardware riding fixed
    in a part doesn't count."""
    parts = [i for i in ids if p.bodies[i].role != "hardware"]
    if not parts:
        if any(j["a"] in ids and j["type"] == "glue" for j in p.joints):
            return "glue"
        return HARDWARE_ACTIONS.get((p.bodies[ids[0]].item or {}).get("kind"), "place")
    mine = [p.joint_by[j] for j in _joints_of(p, parts, placed)]
    for t in ("slide", "hinge", "snap", "thread", "press", "glue", "rests"):
        if any(j["type"] == t for j in mine):
            return ACTIONS[t]
    return "place"


def _joints_of(p: Planner, ids: list[str], placed: set[str]) -> list[str]:
    """A step's joints: those it makes with what is already there, and the hardware's."""
    out = []
    for j in p.joints:
        a_in, b_in = j["a"] in ids, j["b"] in ids
        if (a_in and not b_in and j["b"] in placed) or (b_in and not a_in and j["a"] in placed) or set(j.get("hardware") or []) & set(ids):
            out.append(j["id"])
    return out


def _targets(p: Planner, ids: list[str], joint_ids: list[str]) -> dict:
    """What a step goes on or into, for its words: `to`, the other ends of its joints, and
    `into`, true when what moves bends and is narrow beside what it goes in (a pin into its
    hole), false otherwise (a half onto the pins, a lid onto its box)."""
    to, inside = [], []
    by = {e["joint"]: e for e in p.engagements}
    for jid in joint_ids:
        j = p.joint_by[jid]
        other = j["b"] if j["a"] in ids else j["a"]
        if other not in to and other not in ids:
            to.append(other)
        if _compliant(j):
            # a pin goes into its hole; a lid, a cap or a half goes onto what it covers
            axis = (by.get(jid) or {}).get("axis_w")
            narrow = catch._across(p.bodies[ids[0]].solid, axis) < 0.5 * catch._across(p.bodies[other].solid, axis)
            inside.append((j.get("flex") or {}).get("body") in ids and narrow)
    return {"to": to, "into": bool(inside) and all(inside)}


def _catches(p: Planner, joint_ids: list[str]) -> list[dict]:
    by = {e["joint"]: e for e in p.engagements}
    return [{"joint": j, "count": len(by[j]["catches"])} for j in joint_ids if j in by and by[j]["catches"]]


def plan(bodies, groups, joints, frames, ground, limits, engagements=(), extra_links=()) -> tuple[dict, list[dict]]:
    p = Planner(bodies, groups, joints, frames, ground, limits, engagements, extra_links)
    remaining = [bid for bid in bodies if bid not in p.fixed]
    removed, stuck = _take_apart(p, remaining, set(bodies), bench=False)
    if stuck is not None:
        return {"ok": False, "steps": [], "stuck": stuck}, [_no_sequence(stuck, remaining)]
    issues = [i for r in removed for i in r.pop("issues", [])]
    steps = []
    ground_parts = [g for g in ground if g in bodies and bodies[g].role == "part"]
    placed = set(p.fixed)
    if ground_parts:
        steps.append({"n": 1, "objects": ground_parts, "action": "place", "base": True, "joints": [], "direction": None, "distance_mm": 0, "then": None, "path": None, "tool": None, "catches": [], "force_n": None, "bench": None})

    def emit(r, bench):
        nonlocal placed
        ids = r["objects"]
        item = (bodies[ids[0]].item or {}) if len(ids) == 1 else {}
        js = _joints_of(p, ids, placed)
        step = {
            "n": len(steps) + 1,
            "objects": ids,
            "action": _action(p, ids, placed),
            "joints": js,
            "direction": r["direction"],
            "distance_mm": r["distance_mm"],
            "then": r["then"],
            "path": r["path"],
            "tool": (item.get("tool") or {}).get("name"),
            "catches": _catches(p, js),
            "force_n": None,
            "bench": bench,
            **_targets(p, ids, js),
        }
        if not steps:
            step["base"] = True
        if r["subassembly"]:
            step["subassembly"] = True
        if r.get("with"):
            step["with"] = r["with"]
        steps.append(step)
        placed.update(ids)

    for r in reversed(removed):
        if r.get("bench"):
            # in the hand: the host is there, nothing else yet
            on_table, placed = placed, {r["objects"][0]}
            for sub in reversed(r["bench"]):
                emit(sub, r["objects"][0])
            placed = on_table
        emit(r, None)
    return {"ok": True, "steps": steps, "stuck": None}, issues


def _no_sequence(stuck: list[str], remaining: list[str]) -> dict:
    return {
        "code": "no_sequence",
        "severity": "error",
        "objects": list(remaining),
        "joint": None,
        "state": None,
        "message": " ".join(stuck),
        "fix": "Change a joint or a shape so one of these pieces has a straight way out, or split a piece.",
        "where": None,
        "direction": None,
        "moved": None,
        "image": None,
    }


def _take_apart(p: Planner, remaining: list[str], present: set[str], bench: bool) -> tuple[list[dict], list[str] | None]:
    """Remove `remaining` from `present` one unit at a time. Returns what came out, in order,
    or the no_sequence sentences. On the bench (a part with its connectors), the part is
    ground and the connectors go in in scene order."""
    bodies, joints = p.bodies, p.joints
    remaining = list(remaining)
    present = set(present)
    removable_a = {j["a"] for j in joints if j.get("removable")}
    # a goes on b: b can't come out while a is still on it (a detent only holds a in place)
    carries = [(j["a"], j["b"]) for j in joints if j["type"] != "detent"]
    # and hardware fastening a joint comes out before either of its pieces, except the piece
    # it is fixed in: a magnet glued into a lid comes out with the lid, not before it. A magnet
    # joint's magnets only face each other across the gap, so neither side waits on them.
    rigid = p.rigid
    carries += [
        (h, end)
        for j in joints
        if j["type"] != "magnet"
        for h in j.get("hardware") or []
        for end in (j["a"], j["b"])
        if rigid.get(h) is None or rigid.get(h) != rigid.get(end) or h not in bodies
    ]
    # hardware that fastens a part to what stays put (a post, a wall) goes in right after
    # that part, before anything closes around it, so it comes out last
    mounting = {h for j in joints if any(bodies[e].role == "context" for e in (j["a"], j["b"]) if e in bodies) for h in j.get("hardware") or []}
    removed: list[dict] = []
    last: set[str] = set()
    subplans: dict[tuple, list | None] = {}

    def near_last(bid):
        return bool(p._touching(bid, present | last) & last)

    def riders(ids):
        return {a for a, b in carries if b in ids and a in present and a not in ids and a not in p.fixed}

    def fixed_riders(bid):
        """What rides on bid fixed in it (a magnet glued into a lid): it comes out with bid."""
        out, todo = [], [bid]
        while todo:
            cur = todo.pop()
            for a, b in carries:
                if b == cur and a in present and a not in out and a != bid and rigid.get(a) == rigid.get(bid):
                    out.append(a)
                    todo.append(a)
        return out

    def sub_plan(host, conns):
        key = (host, tuple(conns))
        if key not in subplans:
            out, stuck = _take_apart(p, conns, {host, *conns}, bench=True)
            subplans[key] = None if stuck is not None else out
        return subplans[key]

    while remaining:

        def key(bid):
            b = bodies[bid]
            # What comes off for service first, then where we just were, so each part's hardware
            # comes out right before it and goes back right after it. On the bench, the last
            # in scene order comes out first, so they go in in scene order.
            return (bool(riders([bid])), bid not in removable_a, bid in mounting, not near_last(bid), b.role != "hardware", len(p._touching(bid, present)), -p.order[bid] if bench else p.order[bid])

        found = None
        attempts: dict[str, list[tuple]] = {}
        ranked = sorted(remaining, key=key)

        def attempt(bid, unit_ids, tries, record):
            for name, how in tries:
                r = p.try_move(unit_ids, how, present)
                if record:
                    label = name if name.startswith("back along") else _label(how) if isinstance(how, np.ndarray) else OWN_LABELS.get(how, name) if isinstance(how, str) else name
                    attempts.setdefault(bid, []).append((label, r.get("blocker"), r.get("why")))
                if r["ok"]:
                    return (unit_ids, name, how, r)
            return None

        # A part with its connectors seated in it comes off as one, when they come out of it
        # on their own (COMPLIANCE 5.5); tried before the connectors alone.
        if not bench:
            for bid in ranked:
                conns = [c for c in p.seated(bid, present) if c in remaining]
                if not conns or bodies[bid].role != "part":
                    continue
                unit_ids = [bid, *conns]
                unit_ids += [r for u in list(unit_ids) for r in fixed_riders(u) if r not in unit_ids]
                if riders(unit_ids):
                    continue
                hit = attempt(bid, unit_ids, p.directions(bid, present), False)
                if hit is None:
                    continue
                inner = sub_plan(bid, conns)
                if inner is None:
                    continue
                found = (*hit, inner, conns)
                break

        unburdened = [bid for bid in ranked if not riders([bid])]
        tiers = [(unburdened, False), (unburdened, True)] + ([(ranked, False), (ranked, True)] if len(unburdened) < len(ranked) else [])
        for pool, compound in tiers if found is None else []:
            for bid in pool:
                if compound and (bodies[bid].role == "hardware" or near_last(bid)):
                    continue
                tries = p.lifts(bid, present) if compound else p.directions(bid, present)
                # stay where we are: a piece next to the one just removed may need two legs out
                if not compound and bodies[bid].role != "hardware" and near_last(bid):
                    tries = tries + p.lifts(bid, present)
                unit_ids = [bid] if not riders([bid]) else [bid, *fixed_riders(bid)]
                hit = attempt(bid, unit_ids, tries, not compound)
                if hit:
                    found = (*hit, None, None)
                    break
            if found:
                break
        if not found and not bench:
            # last resort: a group that only glue, screws, press fits or magnets join, as one
            comps: dict[int, list[str]] = {}
            for bid in remaining:
                comps.setdefault(rigid.get(bid, -1), []).append(bid)
            for ids in comps.values():
                if len(ids) < 2 or riders(ids):
                    continue
                for name, how in WORLD:
                    r = p.try_move(ids, how, present)
                    if r["ok"]:
                        found = (ids, name, how, r, None, None)
                        break
                if found:
                    break
        if not found:
            return removed, [_stuck_line(bid, attempts.get(bid, [])) for bid in remaining]
        ids, name, how, r, inner, conns = found
        present_before = set(present)
        if isinstance(how, str) and how in ("own", "own-"):
            out_dir = (-1.0 if how == "own-" else 1.0) * unit(bodies[ids[0]].copies[0][:3, 2])
        elif isinstance(how, str) and how == "path":
            out_dir = -r["direction"] if r.get("direction") is not None else None
        elif isinstance(how, tuple):
            out_dir = how[3]
        else:
            out_dir = how
        issues = []
        blocked_tool = p.tool_access(ids[0], present_before) if len(ids) == 1 else None
        if blocked_tool:
            item = bodies[ids[0]].item or {}
            issues.append(
                {
                    "code": "no_tool_access",
                    "severity": "warning",
                    "objects": ids,
                    "joint": None,
                    "state": None,
                    "message": f"{ids[0]}: the {(item.get('tool') or {}).get('name', 'tool')} can't reach it; {blocked_tool} is in the way when it goes in.",
                    "fix": "Make room for the tool above the screw, or change the assembly order.",
                    "where": [round(float(v), 2) for v in bodies[ids[0]].copies[0][:3, 3]],
                    "direction": {"type": "translate", "axis": [round(float(v), 4) for v in unit(bodies[ids[0]].copies[0][:3, 2])]},
                    "moved": None,
                    "image": None,
                }
            )
        then = r.get("then")
        removed.append(
            {
                "objects": ids,
                "direction": None if out_dir is None else _vec(-out_dir),
                "distance_mm": round(float(r["distance"]), 1),
                "then": None if not then else {"direction": _vec(-then["direction"]), "distance_mm": round(float(then["distance_mm"]), 1)},
                "path": {"object": ids[0], "from_t": 1} if isinstance(how, str) and how == "path" else None,
                "subassembly": len(ids) > 1,
                "bench": inner,
                "with": conns,
                "issues": issues + [i for b in inner or [] for i in b.pop("issues", [])],
            }
        )
        for i in ids:
            remaining.remove(i)
            present.discard(i)
        last = set(ids)
    return removed, None


def _vec(v) -> list[float]:
    return [round(float(x), 4) + 0.0 for x in v]
