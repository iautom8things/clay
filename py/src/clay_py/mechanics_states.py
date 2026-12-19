"""States and probes (docs/ASSEMBLY.md 3.2): where each group is in every state, what it
carries, which of its moves are free, which its joints intend, and the free, loose and
gravity-only issues that follow."""

import networkx as nx
import numpy as np

from clay_py.mechanics_common import (
    DIRECTION_WORDS,
    HINGE_PIVOT_MM,
    MOVING,
    retaining,
    SLIDING,
    and_words,
    first_part,
    make_issue,
    moved_by,
    parallel,
    rounded,
)
from clay_py.mechanics_world import (
    NEAR_MM,
    Group,
    Move,
    Result,
    State,
    box,
    box_gap,
    contacts,
    grown,
    moves,
    pivots,
    place,
    probe,
    rotation,
    scene_for,
    translation,
    unit,
)
from clay_py.negative import to_trimesh


def joint_delta(j: dict, s: float) -> np.ndarray:
    if j["type"] == "hinge":
        return rotation(j["axis_w"], s, j.get("origin_w") or [0, 0, 0])
    return translation(unit(j["axis_w"]) * s)


def dependents(groups: list[Group], joints: list[dict], gid: int) -> set[int]:
    """gid and every group that rides on it: joints point from a (put on) to b (what it goes on)."""
    of = {o: g.index for g in groups for o in g.objects}
    graph = nx.DiGraph()
    graph.add_nodes_from(g.index for g in groups)
    holding = retaining(joints)
    for j in joints:
        ga, gb = of[j["a"]], of[j["b"]]
        if ga != gb and j["id"] not in holding:
            graph.add_edge(ga, gb)
    out = {gid} | nx.ancestors(graph, gid)
    return {g for g in out if not groups[g].ground}


def build_states(groups: list[Group], joints: list[dict]) -> list[State]:
    of = {o: g.index for g in groups for o in g.objects}
    states = [State("rest", "rest")]
    removed_seen = set()
    for j in joints:
        ga = of[j["a"]]
        if groups[ga].ground:
            continue
        if j["type"] in MOVING and j.get("axis_w"):
            lo, hi = j["travel"]
            moving = dependents(groups, joints, ga)
            end = hi if abs(hi) >= abs(lo) else lo
            if abs(end) > 1e-9:
                for kind, s in (("mid", (lo + hi) / 2 if lo < 0 < hi else end / 2), ("end", end)):
                    delta = joint_delta(j, s)
                    states.append(State(f"{j['id']} {kind}", kind, j["id"], {g: delta for g in moving}, set(), {j["id"]: s}))
        if j.get("removable") and j["a"] not in removed_seen:
            removed_seen.add(j["a"])
            states.append(State(f"{j['a']} removed", "removed", j["id"], {}, dependents(groups, joints, ga)))
    return states


def touched(state: State, groups: list[Group], g: Group) -> bool:
    """Whether a state changes anything within reach of group g."""
    if g.index in state.moved:
        return True
    gb = grown(box(g.solid), NEAR_MM)
    for h in list(state.moved) + list(state.removed):
        hb = box(groups[h].solid)
        if box_gap(gb, hb) <= 0:
            return True
        if h in state.moved and box_gap(gb, box(place(groups[h].solid, state.moved[h]))) <= 0:
            return True
    return False


def lifts_only(mv: Move, verts: np.ndarray | None, com: np.ndarray | None = None) -> bool:
    """True when gravity alone undoes the move: no point of the piece goes down (it lifts
    off what it rests on), or it tips about a contact with its centre of mass rising (a
    gridfinity tile rocking on a puzzle seam falls back flat)."""
    if mv.kind == "translate":
        return mv.axis[2] >= -1e-6
    if com is not None:
        arm = np.asarray(com, float) - mv.pivot
        rise = float(np.cross(mv.axis, arm)[2])
        if rise > 1e-3 * max(1.0, float(np.linalg.norm(arm))):
            return True
    if verts is None or len(verts) == 0:
        return abs(abs(mv.axis[2]) - 1) < 1e-6
    down = np.cross(mv.axis, verts - mv.pivot)[:, 2]
    return float(down.min()) >= -1e-6 * max(1.0, float(np.abs(down).max()))


def intended(mv: Move, g: Group, joints: list[dict], state: State, verts: np.ndarray | None = None,
             com: np.ndarray | None = None) -> str | None:
    """Which joint (or 'rests') allows this move of group g in this state, or None.
    `verts` and `com` are the group's vertices and centre of mass as placed, for telling
    which turns gravity undoes."""
    for j in joints:
        if j["a"] not in g.objects or j["b"] in g.objects:
            continue
        t = j["type"]
        if t == "rests":
            if lifts_only(mv, verts, com):
                return "rests"
            continue
        if t not in MOVING or not j.get("axis_w"):
            continue
        want = "rotate" if t == "hinge" else "translate"
        if mv.kind != want:
            continue
        c = parallel(mv.axis, j["axis_w"])
        if abs(abs(c) - 1) > 1e-3:
            continue
        if t == "hinge":
            origin = np.asarray(j.get("origin_w") or [0, 0, 0], float)
            off = mv.pivot - origin
            if np.linalg.norm(off - (off @ unit(j["axis_w"])) * unit(j["axis_w"])) > HINGE_PIVOT_MM:
                continue
        lo, hi = j["travel"]
        pos = state.position.get(j["id"], 0.0)
        if c > 0 and (pos < hi - 1e-6 or j.get("removable")):
            return j["id"]
        if c < 0 and pos > lo + 1e-6:
            return j["id"]
    return None


def moves_intended(g: Group, joints: list[dict]) -> bool:
    return any(j["a"] in g.objects and j["b"] not in g.objects and j["type"] in MOVING for j in joints)


def _state_phrase(state: State, joints: list[dict]) -> str:
    if state.kind == "rest":
        return "at rest"
    j = next(j for j in joints if j["id"] == state.joint)
    if state.kind == "removed":
        return f"with {j['a']} removed"
    if state.kind == "mid":
        return f"with {j['a']} half way along {j['id']}"
    return f"with {j['a']} at the end of {j['id']}"


def _move_words(r: Result, touching: dict[str, str]) -> str:
    mv = r.move
    if mv.kind == "translate":
        return DIRECTION_WORDS.get(mv.label, f"moves along {mv.label}")
    swing = np.cross(mv.axis, r.tip - mv.pivot)
    swing = unit(swing)
    end = "its far end swinging down" if swing[2] < -0.5 else "its far end swinging up" if swing[2] > 0.5 else "its far end swinging sideways"
    about = f"its contact with {touching[mv.pivot_name]}" if mv.pivot_name in touching else "its middle"
    verb = "turns" if abs(mv.axis[2]) > 0.9 else "tips"
    return f"{verb} about {about}, {end}"


def probe_group(g: Group, groups, bodies, joints, state, limits) -> dict:
    sc = scene_for(g, groups, bodies, state, dependents(groups, joints, g.index))
    c = contacts(sc)
    pv = pivots(sc, c)
    touching = {}
    if len(c.points):
        tree_pts = c.points
        for name, p in pv:
            if name == "centroid":
                continue
            i = int(np.argmin(np.linalg.norm(tree_pts - p, axis=1)))
            touching[name] = c.bodies[i]
    extra = {}
    for j in joints:
        if (j["a"] in g.objects or j["b"] in g.objects) and j.get("axis_w"):
            extra[j["id"]] = unit(j["axis_w"])
        if j["type"] == "hinge" and j["a"] in g.objects and j.get("origin_w"):
            pv.append((j["id"], np.asarray(j["origin_w"], float)))
            touching.setdefault(j["id"], j["b"])
    results = [probe(sc, mv, limits) for mv in moves(extra, pv)]
    return {"scene": sc, "contact": c, "results": results, "touching": touching, "pivots": pv}


def to_probe(groups, states, only) -> list[tuple[State, Group]]:
    todo = []
    for st in states:
        for g in groups:
            if g.ground or g.index in st.removed:
                continue
            if only and not (set(g.objects) & only):
                continue
            if st.kind != "rest" and not touched(st, groups, g):
                continue
            todo.append((st, g))
    return todo


def portable(p: dict) -> dict:
    """A probe without its geometry, so it can come back from a worker."""
    return {k: v for k, v in p.items() if k != "scene"}


def group_states(probes, groups, bodies, joints, states, limits) -> tuple[list[dict], list[dict]]:
    """Per-body state summaries for the report, and the free / loose / gravity issues."""
    issues = []
    by_name = {s.name: s for s in states}
    summaries = {}
    for g in groups:
        if g.ground:
            continue
        free_by_state = {}
        rests_by_state = {}
        for st in states:
            p = probes.get((st.name, g.index))
            if not p:
                continue
            summary = {"free": [], "blocked": {}, "play_mm": 0.0}
            unintended, rests = [], []
            verts, com = None, None
            if any(j["type"] == "rests" and j["a"] in g.objects for j in joints):
                pose = st.moved.get(g.index, np.eye(4))
                verts = to_trimesh(place(g.solid, pose)).vertices
                com = (pose @ np.append(g.centroid, 1.0))[:3]
            for r in p["results"]:
                why = intended(r.move, g, joints, st, verts, com)
                if r.free:
                    summary["free"].append(r.move.label)
                    if why == "rests":
                        rests.append(r)
                    elif why is None:
                        unintended.append(r)
                else:
                    if r.move.kind == "translate":
                        summary["blocked"][r.move.label] = r.blocker
                    summary["play_mm"] = max(summary["play_mm"], round(r.play_mm, 2))
            summaries.setdefault(g.index, {})[st.name] = summary
            if unintended:
                free_by_state[st.name] = unintended
            if rests:
                rests_by_state[st.name] = rests

            if st.kind == "rest" and not unintended and not moves_intended(g, joints):
                blocked = [r for r in p["results"] if not r.free]
                if blocked:
                    worst = max(blocked, key=lambda r: r.play_mm)
                    if worst.play_mm > limits["loose_mm"]:
                        name = first_part(g, bodies)
                        sev = "error" if worst.play_mm > limits["loose_error_mm"] else "warning"
                        how = SLIDING.get(worst.move.label, "sliding") if worst.move.kind == "translate" else _rot_words(worst, p["touching"])
                        issues.append(
                            make_issue(
                                "loose",
                                sev,
                                g.objects,
                                f"{name}: {'it' if worst.move.kind == 'translate' else 'its far end'} moves {worst.play_mm:.1f} mm, {how}, before {worst.blocker} stops it.",
                                "Guide the far end, or tighten the fit where it sits.",
                                state="rest",
                                where=rounded(worst.tip),
                                direction=worst.move.direction(),
                                moved=moved_by(worst, g.objects),
                            )
                        )

        for j in joints:
            if j["type"] in MOVING and j["a"] in g.objects:
                for st_name, rs in list(free_by_state.items()):
                    st = by_name[st_name]
                    if st.joint == j["id"] and st.kind in ("mid", "end"):
                        if not (st.kind == "end" and j.get("removable")):
                            name = first_part(g, bodies)
                            touching = probes[(st_name, g.index)]["touching"]
                            chosen = _telling(rs, touching)
                            r0 = chosen[0]
                            if st.kind == "end" and all(abs(abs(parallel(r.move.axis, j["axis_w"])) - 1) < 1e-3 for r in rs):
                                unit_word = "°" if j["type"] == "hinge" else " mm"
                                said = f"nothing stops it there: it goes on past {abs(st.position[j['id']]):g}{unit_word}"
                                fix = "Add an end stop, or make the joint removable if it is meant to come off."
                            else:
                                said = f"nothing guides it: it {and_words([_move_words(r, touching) for r in chosen])}"
                                fix = "Guide it along more of its travel, or add a stop."
                            issues.append(
                                make_issue(
                                    "falls_out",
                                    "error",
                                    g.objects,
                                    f"{name}: {_state_phrase(st, joints)}, {said}.",
                                    fix,
                                    joint=j["id"],
                                    state=st_name,
                                    where=rounded(r0.tip),
                                    direction=r0.move.direction(),
                                    moved=moved_by(r0, g.objects),
                                )
                            )
                        del free_by_state[st_name]

        if free_by_state:
            rank = {"rest": 0, "removed": 1, "mid": 2, "end": 3}
            st_name = min(free_by_state, key=lambda s: (by_name[s].kind != "rest", len(free_by_state[s]), rank[by_name[s].kind]))
            rs = free_by_state[st_name]
            st = by_name[st_name]
            name = first_part(g, bodies)
            touching = probes[(st_name, g.index)]["touching"]
            chosen = _telling(rs, touching)
            words = and_words([_move_words(r, touching) for r in chosen])
            lead = "nothing holds it down" if any(r.move.label == "+z" for r in rs) else "nothing holds it"
            r0 = chosen[0]
            hidden = [o for i in st.removed for o in groups[i].objects]
            issues.append(
                make_issue(
                    "free",
                    "error",
                    g.objects,
                    f"{name}: {_state_phrase(st, joints)}, {lead}. It {words}.",
                    "Add a joint that holds it (glue, a screw or a snap), or shape it so something blocks that move.",
                    state=st_name,
                    where=rounded(r0.tip if r0.move.kind == "rotate" else g.centroid),
                    direction=r0.move.direction(),
                    moved=moved_by(r0, g.objects),
                )
                | ({"hidden": hidden} if hidden else {})
            )
        if rests_by_state:
            order = {"rest": 0, "removed": 1, "mid": 2, "end": 3}
            st_name = min(rests_by_state, key=lambda s: order[by_name[s].kind])
            r0 = next((r for r in rests_by_state[st_name] if r.move.label == "+z"), rests_by_state[st_name][0])
            name = first_part(g, bodies)
            j = next(j for j in joints if j["type"] == "rests" and j["a"] in g.objects)
            issues.append(
                make_issue(
                    "gravity_only",
                    "warning",
                    g.objects,
                    f"{name}: held by gravity only ({j['id']}). {_state_phrase(by_name[st_name], joints).capitalize()} it lifts off if the assembly tips or is carried upside down.",
                    "Glue it, add a clip or a snap, or ask the user to accept it.",
                    joint=j["id"],
                    state=st_name,
                    where=rounded(g.centroid),
                    direction=r0.move.direction(),
                    moved=moved_by(r0, g.objects),
                )
            )

    bodies_out = []
    for g in groups:
        for o in g.objects:
            bodies_out.append({"id": o, "group": g.id, "states": summaries.get(g.index, {}) if not g.ground else {}})
    return bodies_out, issues


def _rot_words(r: Result, touching: dict) -> str:
    about = f"its contact with {touching[r.move.pivot_name]}" if r.move.pivot_name in touching else "its middle"
    axis = "Z" if abs(r.move.axis[2]) > 0.9 else "X" if abs(r.move.axis[0]) > 0.9 else "Y" if abs(r.move.axis[1]) > 0.9 else "its axis"
    return f"turning about {axis} at {about}"


def _telling(rs: list[Result], touching: dict) -> list[Result]:
    """The moves that say the most: every free translation (up first), then one rotation,
    preferably about a place it touches with its far end dropping."""
    order = ["+z", "-z", "-y", "+y", "-x", "+x"]
    moves_ = sorted((r for r in rs if r.move.kind == "translate"), key=lambda r: order.index(r.move.label) if r.move.label in order else 9)
    turns = [r for r in rs if r.move.kind == "rotate"]
    if turns:

        def score(r):
            swing = unit(np.cross(r.move.axis, r.tip - r.move.pivot))
            return (r.move.pivot_name not in touching, swing[2] > -0.5, r.move.label)

        moves_.append(min(turns, key=score))
    return moves_[:4]
