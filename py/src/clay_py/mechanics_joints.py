"""Checks of the joints themselves (docs/ASSEMBLY.md 3.1 and 3.3): glue and press fits
verified against the geometry, moving joints swept over their travel, guidance and
retention, flex beams, springs, stability, and pieces no joint holds."""

import math
from pathlib import Path

import numpy as np
import trimesh
from manifold3d import Manifold, OpType

from clay_py import mechanics_catch as catch
from clay_py import mechanics_flex as flex
from clay_py.mechanics_common import (
    DIRECTION_WORDS,
    FIXED,
    MOVING,
    add_op,
    and_words,
    first_part,
    make_issue,
    middle,
    parallel,
    retaining,
    rounded,
)
from clay_py.mechanics_states import dependents, joint_delta
from clay_py.mechanics_world import (
    AXES,
    Group,
    Move,
    Scene,
    State,
    box,
    clip,
    contacts,
    grown,
    place,
    probe,
    scene_for,
    unit,
    volume,
)
from clay_py.negative import to_trimesh


def _side(index, name, members) -> Group:
    solid = members[0].solid if len(members) == 1 else Manifold.batch_boolean([m.solid for m in members], OpType.Add)
    return Group(index, name, [m.id for m in members], solid, False, sum(m.mass_g for m in members), to_trimesh(solid).center_mass)


def _pair_scene(a, b, with_a=(), with_b=()) -> Scene:
    """a against b, nothing else; `with_a` and `with_b` are bodies fixed to either side."""
    g, h = _side(0, "a", [a, *with_a]), _side(1, "b", [b, *with_b])
    bodies = {m.id: m for m in (a, *with_a, b, *with_b)}
    return scene_for(g, [g, h], bodies, State("rest", "rest"))


def _catch_sides(j: dict, joints: list[dict], bodies: dict) -> tuple[list, list]:
    """A snap whose flexing arm is a part of its own: the arm rides with whichever side a
    fixed joint joins it to, so its catch counts."""
    arm = (j.get("flex") or {}).get("body")
    if j["type"] != "snap" or arm not in bodies or arm in (j["a"], j["b"]):
        return [], []
    with_a = any(k["type"] in ("glue", "screw", "press") and {k["a"], k["b"]} == {arm, j["a"]} for k in joints if k is not j)
    return ([bodies[arm]], []) if with_a else ([], [bodies[arm]])


def _free_translations(sc: Scene, limits: dict) -> list[str]:
    out = []
    for name, axis in AXES.items():
        for s in (1, -1):
            r = probe(sc, Move(("+" if s > 0 else "-") + name, "translate", s * axis), limits)
            if r.free:
                out.append(r.move.label)
    return out


def _gap(a: Manifold, b: Manifold) -> float:
    target = to_trimesh(b)
    if len(target.faces) == 0:
        return math.inf
    _, dist, _ = trimesh.proximity.closest_point(target, np.asarray(to_trimesh(a).vertices))
    return float(dist.min())


def _magnet_gap(j: dict, bodies: dict) -> float | None:
    """How close the joint's magnets come to what they pull on: the other side's magnets,
    else the part the magnet isn't gripped by (steel, or a magnet pulling on the part)."""
    mags = [bodies[h] for h in j.get("hardware") or [] if h in bodies]
    if not mags:
        return None
    sides = {m.id: set((m.item or {}).get("grips") or []) for m in mags}
    pairs = [(m, n) for m in mags for n in mags if m.id < n.id and not (sides[m.id] and sides[m.id] == sides[n.id])]
    if pairs:
        return min(_gap(m.solid, n.solid) for m, n in pairs)
    m = mags[0]
    other = [bodies[p] for p in (j["a"], j["b"]) if p not in sides[m.id]] or [bodies[j["b"]]]
    return min(_gap(m.solid, o.solid) for o in other)


def _verify_held(j: dict, bodies: dict, sc: Scene, limits: dict) -> tuple[list[dict], tuple | None]:
    """A snap is held by its catch, so with the joint taken away every straight move of a
    off b still runs into something: the hook behind its lip. A snap whose catch isn't
    modelled, or doesn't engage, lets a lift straight off, and the check used to trust it (a
    spring "clipped" by a loose peg passed). Magnets hold by force along one direction, so
    a may come off that one way, if the magnets reach within MAGNET_GAP_MM of what they
    pull on; sideways the geometry must hold it."""
    # a snap's catch may be small (a split pin's bulb overlaps its neck by a fraction of a
    # mm³), so it registers at catch_mm3, not the probes' contact threshold
    fine = {**limits, "contact_mm3": limits.get("catch_mm3", 0.02)} if j["type"] == "snap" and j.get("flex") else limits
    free = _free_translations(sc, fine)
    words = and_words([DIRECTION_WORDS[f] for f in free])
    if j["type"] == "thread":
        # engaged threads stop a straight pull every way; unscrewing is the sequence's path
        ok = not free
        detail = "the threads hold it every way" if ok else f"comes off with nothing in the way: {words}"
        problem = (
            f"{j['a']}: the thread {j['id']} doesn't hold it on {j['b']}: it {words} without turning.",
            f"Model both threads so they engage at rest: {j['a']}'s thread reaching past {j['b']}'s crests, a turn or more of it.",
        )
        return [{"name": "threads", "ok": ok, "detail": detail}], None if ok else problem
    if j["type"] == "snap":
        ok = not free
        detail = "the catch holds it every way" if ok else f"comes off with nothing in the way: {words}"
        problem = (
            f"{j['a']}: the snap {j['id']} doesn't hold it on {j['b']}: with no catch in the way, it {words}.",
            f"Model the catch: a hook on the flexing arm behind a lip on {j['b']}, overlapping by the flex's deflection, so pulling {j['a']} off runs into it. Or glue or screw it.",
        )
        return [{"name": "catch", "ok": ok, "detail": detail}], None if ok else problem
    gap = _magnet_gap(j, bodies)
    checks, problems = [], []
    if gap is not None:
        near = gap <= MAGNET_GAP_MM
        checks.append({"name": "magnets", "ok": near, "detail": f"{gap:.1f} mm apart"})
        if not near:
            problems.append(f"its magnets are {gap:.1f} mm from what they pull on; a small magnet pulls hard only across about {MAGNET_GAP_MM:g} mm")
    sideways = len(free) > 1
    checks.append({"name": "located", "ok": not sideways, "detail": f"free: {words}" if free else "held every way but the pull"})
    if sideways:
        problems.append(f"it {words}, and magnets barely resist a sideways push")
    if not problems:
        return checks, None
    return checks, (
        f"{j['a']}: the magnet joint {j['id']} doesn't hold it on {j['b']}: " + "; ".join(problems) + ".",
        f"Bring the magnets within {MAGNET_GAP_MM:g} mm of each other when closed, and give {j['a']} a lip or pocket on {j['b']} so only the pull direction is open.",
    )


def _springs_resist(sc: Scene, d: np.ndarray, by: float, limits: dict) -> bool:
    """A press held by springs all round it (grip fins, a lid's side springs) is tight across
    its press: a move bends the springs on the side it heads for further. The net overlap
    can't show that, since the springs on the far side ease as much, so this looks only at
    the overlap ahead of the group's middle, after a move of `by` along d."""
    d = unit(d)
    off = float(np.asarray(sc.group.centroid, float) @ d)
    moved = place(sc.near, np.vstack([np.column_stack([np.eye(3), d * by]), [0, 0, 0, 1]]))
    for nb in sc.neighbours:
        before = (sc.near ^ nb.solid).trim_by_plane(d.tolist(), off).volume()
        after = (moved ^ nb.solid).trim_by_plane(d.tolist(), off).volume()
        if after - before > limits["contact_mm3"]:
            return True
    return False


def verify_fixed(joints: list[dict], bodies: dict, limits: dict, unverified: set[str]) -> tuple[dict, list[dict]]:
    """Glue needs contact area within the glue gap; a press fit needs (almost) no play across
    its press direction; a snap's catch must stop a coming off b, and magnets must reach.
    Returns {joint id: [checks]} and issues for joints that fail."""
    checks, issues = {}, []
    held = retaining(joints)
    for j in joints:
        if j["type"] not in ("glue", "press", "snap", "magnet", "thread") or j["id"] in unverified or j["id"] in held:
            continue
        a, b = bodies[j["a"]], bodies[j["b"]]
        sc = _pair_scene(a, b, *_catch_sides(j, joints, bodies))
        if j["type"] in ("snap", "magnet", "thread"):
            checks[j["id"]], problem = _verify_held(j, bodies, sc, limits)
            if problem:
                unverified.add(j["id"])
                issues.append(make_issue("joint_unverified", "error", [j["a"], j["b"]], *problem, joint=j["id"], where=middle(sc.solid)))
        elif j["type"] == "glue":
            c = contacts(sc, within=limits["glue_gap_mm"])
            ok = c.area >= limits["glue_area_mm2"]
            checks[j["id"]] = [{"name": "contact", "ok": ok, "detail": f"{c.area:.0f} mm² within {limits['glue_gap_mm']} mm"}]
            if not ok:
                unverified.add(j["id"])
                issues.append(
                    make_issue(
                        "joint_unverified",
                        "error",
                        [j["a"], j["b"]],
                        f"{j['a']}: the glue joint {j['id']} has only {c.area:.0f} mm² of surface within {limits['glue_gap_mm']} mm of {j['b']}, under the {limits['glue_area_mm2']:.0f} mm² glue needs.",
                        "Give the glued faces more contact, or use a screw or snap.",
                        joint=j["id"],
                        where=middle(sc.solid),
                    )
                )
        else:
            fine = {**limits, "step_mm": 0.05, "free_mm": 0.5}
            press_axis = unit(j["axis_w"]) if j.get("axis_w") else None
            plays = []
            for name, axis in AXES.items():
                for s in (1, -1):
                    r = probe(sc, Move(("+" if s > 0 else "-") + name, "translate", s * axis), fine)
                    plays.append((r.move.label, r.play_mm if not r.free else math.inf, s * axis))
            if press_axis is None:
                press_axis = max(plays, key=lambda p: p[1])[2]
            # A measured press fit sets the joint's own limit (docs/PLUGINS.md 4.11).
            allowed = float(j.get("press_play_mm", limits["press_play_mm"]))
            loose = [p for p in plays if abs(p[2] @ press_axis) < 0.9 and p[1] > allowed]
            if j.get("flex"):
                loose = [p for p in loose if not _springs_resist(sc, p[2], allowed, limits)]
            ok = not loose
            detail = "tight across the press" if ok else ", ".join(f"{lab} {('free' if math.isinf(v) else f'{v:.2f} mm')}" for lab, v, _ in loose)
            checks[j["id"]] = [{"name": "press", "ok": ok, "detail": detail}]
            if not ok:
                unverified.add(j["id"])
                issues.append(
                    make_issue(
                        "joint_unverified",
                        "error",
                        [j["a"], j["b"]],
                        f"{j['a']}: the press fit {j['id']} has play across its press direction ({detail}).",
                        "Size the fit 0.05 to 0.1 mm per side, or glue it.",
                        joint=j["id"],
                        where=middle(sc.solid),
                    )
                )
    return checks, issues


def retention(groups, bodies, joints, probes, limits) -> tuple[dict, list[dict]]:
    checks, issues = {}, []
    of = {o: g for g in groups for o in g.objects}
    for j in joints:
        if j["type"] not in ("slide", "hinge") or not j.get("axis_w"):
            continue
        g = of[j["a"]]
        lo, hi = j["travel"]
        out_sign = 1 if hi > 0 else -1 if lo < 0 else 0
        p = probes.get(("rest", g.index))
        if not p or out_sign == 0:
            continue
        outward = [r for r in p["results"] if r.move.kind == ("rotate" if j["type"] == "hinge" else "translate") and parallel(r.move.axis, j["axis_w"]) * out_sign > 0.999]
        if j["type"] == "hinge":
            origin = np.asarray(j.get("origin_w") or [0, 0, 0], float)
            outward = [r for r in outward if r.move.pivot_name == j["id"] or np.linalg.norm(r.move.pivot - origin) < 1e-6]
        moves_out = any(r.free for r in outward)
        by = j.get("retained_by") or "none"
        name = j["a"]
        if j["type"] == "hinge":  # does opening lift its centre of mass?
            arm = g.centroid - np.asarray(j.get("origin_w") or [0, 0, 0], float)
            up = unit(np.cross(unit(j["axis_w"]) * out_sign, arm))[2]
        else:
            up = unit(j["axis_w"])[2] * out_sign
        detail, issue = None, None
        if by == "none":
            issue = (
                "unretained",
                f"{name}: nothing holds it at rest ({j['id']} has no retainer), so it moves on its own when the assembly tilts.",
                "Add a detent, snap or magnet and name it in retained_by, or ask the user.",
            )
            detail = "no retainer"
        elif by == "gravity":
            if up > 0.1:
                lifts = "swings open" if j["type"] == "hinge" else "lifts off"
                issue = (
                    "gravity_only",
                    f"{name}: only gravity keeps it on {j['b']} ({j['id']}); it {lifts} if pushed up or the assembly is turned over.",
                    "Add a catch or a screw, or ask the user to accept it.",
                )
                detail = "held by gravity"
            else:
                issue = ("unretained", f"{name}: {j['id']} is retained by gravity, but it moves out sideways, so gravity doesn't hold it.", "Add a detent, snap or magnet, or ask the user.")
                detail = "gravity can't hold a sideways slide"
        elif by == "friction":
            # The probes can't see friction, and a printed sliding fit (0.2 mm a side) has none
            # to speak of, so the user decides.
            issue = (
                "unretained",
                f"{name}: only friction holds it at rest ({j['id']}); the check can't measure friction, and printed fits loosen with wear.",
                "Add a detent, snap or magnet and name it in retained_by, or ask the user to accept friction.",
            )
            detail = "held by friction (unchecked)"
        elif (k := next((k for k in joints if k["id"] == by), None)) and k["type"] == "magnet":
            gap = magnet_gap(k, g, of, bodies)
            if gap is None or gap <= MAGNET_GAP_MM:
                detail = f"held by {by}'s magnets" + (f", {gap:.1f} mm apart" if gap is not None else "")
            else:
                issue = (
                    "unretained",
                    f"{name}: {by}'s magnets are {gap:.1f} mm apart at rest; a small magnet pulls hard only across about {MAGNET_GAP_MM:g} mm, so it barely holds.",
                    f"Bring {by}'s magnets within {MAGNET_GAP_MM:g} mm of each other (or of the steel) when {name} is closed.",
                )
                detail = f"magnets {gap:.1f} mm apart"
        elif moves_out:
            issue = (
                "unretained",
                f"{name}: {by} should hold it at rest, but it slides out without meeting anything; the catch doesn't engage.",
                f"Make {by}'s catch reach into {name}, or check its deflection.",
            )
            detail = f"{by} doesn't engage"
        else:
            blocker = next((r.blocker for r in outward if not r.free), None)
            detail = f"held by {by}" + (f" ({blocker} stops it)" if blocker else "")
        checks.setdefault(j["id"], []).append({"name": "retained", "ok": issue is None or issue[0] == "gravity_only", "detail": detail})
        if issue:
            code, msg, fix = issue
            sev = "warning"
            issues.append(
                make_issue(
                    code,
                    sev,
                    g.objects,
                    msg,
                    fix,
                    joint=j["id"],
                    state="rest",
                    where=rounded(g.centroid),
                    direction={"type": "translate", "axis": rounded(unit(j["axis_w"]) * out_sign)} if j["type"] == "slide" else None,
                )
            )
    return checks, issues


MAGNET_GAP_MM = 1.0


def magnet_gap(k: dict, g, of: dict, bodies: dict) -> float | None:
    """The gap at rest between a magnet joint's magnets on the moving side (group g) and what
    they pull on: the magnets on the other side, else the other side itself (steel). A magnet
    retainer holds by force, not by a catch in the way, so the probe can't see it."""
    mine = [h for h in k.get("hardware") or [] if h in bodies and of[h] is g]
    other = [h for h in k.get("hardware") or [] if h in bodies and of[h] is not g]
    if not mine and not other:
        return None
    if not mine:
        mine = [o for o in g.objects if o in bodies and bodies[o].role == "part"]
    if not other:
        b = k["b"] if of.get(k["a"]) is g else k["a"]
        other = [o for o in of[b].objects] if b in of else []
    pts = np.vstack([np.asarray(to_trimesh(bodies[h].solid).vertices) for h in mine])
    target = to_trimesh(_union([bodies[o].solid for o in other if o in bodies]))
    if len(target.faces) == 0:
        return None
    _, dist, _ = trimesh.proximity.closest_point(target, pts)
    return float(dist.min())


def _union(solids):
    out = solids[0]
    for s in solids[1:]:
        out = out + s
    return out


def _flex_pairs(engagements, of) -> dict[frozenset, list[dict]]:
    """The measured engagements between each pair of groups (every catch, not one per pair)."""
    out: dict[frozenset, list[dict]] = {}
    for e in engagements:
        if e["a"] in of and e["b"] in of:
            out.setdefault(frozenset((of[e["a"]].index, of[e["b"]].index)), []).append(e)
    return out


def sweeps(groups, bodies, joints, limits, engagement: dict, engagements=()) -> tuple[dict, list[dict]]:
    """Each slide, hinge and spring over its travel. Overlap with what clicks against it is
    allowed piece by piece where it is a measured catch (`mechanics_catch.passable`), and the
    deepest bend met is recorded in `engagement`."""
    checks, issues = {}, []
    of = {o: g for g in groups for o in g.objects}
    flexes = _flex_pairs(engagements, of)
    unheld = {g.index for g in groups if not g.ground and not any(o in held_ids(joints) for o in g.objects)}
    for j in joints:
        if j["type"] not in MOVING or not j.get("axis_w"):
            continue
        g = of[j["a"]]
        if g.ground:
            continue
        lo, hi = j["travel"]
        if abs(hi - lo) < 1e-9:
            continue
        moving = dependents(groups, joints, g.index)
        mover = Manifold.batch_boolean([groups[m].solid for m in moving], add_op()) if len(moving) > 1 else groups[g.index].solid
        mverts = to_trimesh(mover).vertices
        if j["type"] == "hinge":
            origin = np.asarray(j.get("origin_w") or [0, 0, 0], float)
            a = unit(j["axis_w"])
            rel = mverts - origin
            radius = float(np.linalg.norm(rel - np.outer(rel @ a, a), axis=1).max())
            step = math.degrees(limits["sweep_mm"] / max(radius, 1e-6))
            unit_word = "°"
        else:
            step = limits["sweep_mm"]
            unit_word = " mm"
        positions = sorted(set([0.0] + list(np.arange(0, hi, step)[1:]) + [hi] + list(np.arange(0, lo, -step)[1:]) + [lo]))
        swept = np.vstack([box(place(mover, joint_delta(j, s))) for s in (lo, 0.0, hi)])
        region = grown(np.array([swept.min(axis=0), swept.max(axis=0)]), 1.0)
        obstacles = []
        for h in groups:
            if h.index in moving:
                continue
            if h.index in unheld and frozenset((g.index, h.index)) not in flexes:
                continue
            o = clip(h.solid, region)
            if not o.is_empty() and o.volume() > 1e-9:
                obstacles.append((h, o, volume(mover, o), flexes.get(frozenset((g.index, h.index)))))
        bound = None
        deepest = {}
        for s in sorted(positions, key=abs):
            if s == 0:
                continue
            m = place(mover, joint_delta(j, s))
            for h, o, base, fj in obstacles:
                v = volume(m, o)
                if v - base <= limits["contact_mm3"]:
                    continue
                if fj:
                    both = m ^ o
                    move = joint_delta(j, s)[:3, 3] - joint_delta(j, s - np.sign(s) * min(step, abs(s)))[:3, 3]
                    passed = True
                    for piece in catch.pieces(both, limits.get("catch_mm3", 0.02)):
                        heading = unit(move) if np.linalg.norm(move) > 1e-9 else unit(j["axis_w"])
                        if j["type"] == "hinge":
                            arm = piece.vertices.mean(axis=0) - np.asarray(j.get("origin_w") or [0, 0, 0], float)
                            heading = unit(np.cross(unit(j["axis_w"]) * np.sign(s), arm))
                        ok, k = catch.passable(piece, heading, fj, limits, moved={o for gi in moving for o in groups[gi].objects}, delta=joint_delta(j, s)[:3, 3], mover=m, other=o)
                        if k is not None and "bend_mm" in k:
                            deepest[k["joint"]] = max(deepest.get(k["joint"], 0.0), k["bend_mm"])
                        if not ok:
                            passed = False
                            break
                    if passed:
                        continue
                bound = (s, h, v - base, m ^ o)
                break
            if bound:
                break
        engagement.update({k: max(engagement.get(k, 0.0), v) for k, v in deepest.items()})
        verb = "turns" if j["type"] == "hinge" else "slides"
        if bound:
            s, h, extra, both = bound
            hit = first_part(h, bodies)
            issues.append(
                make_issue(
                    "binds",
                    "error",
                    [j["a"], hit],
                    f"{j['a']}: moving along {j['id']}, it runs into {hit} at {abs(s):.1f}{unit_word} ({extra:.0f} mm³).",
                    "Make room along the path, or shorten the travel.",
                    joint=j["id"],
                    state=f"{j['id']} sweep",
                    where=middle(both),
                    direction={"type": "translate", "axis": rounded(unit(j["axis_w"]) * (1 if s > 0 else -1))}
                    if j["type"] != "hinge"
                    else {"type": "rotate", "axis": rounded(unit(j["axis_w"])), "pivot": rounded(j.get("origin_w") or [0, 0, 0])},
                )
            )
            checks.setdefault(j["id"], []).append({"name": "sweep", "ok": False, "detail": f"runs into {hit} at {abs(s):.1f}{unit_word}"})
        else:
            span = f"{lo:g}..{hi:g}{unit_word}" if lo < 0 else f"{hi:g}{unit_word}"
            checks.setdefault(j["id"], []).append({"name": "sweep", "ok": True, "detail": f"{verb} {span} clear"})
    return checks, issues


def guided(groups, bodies, joints, probes, states, limits) -> tuple[dict, list[dict]]:
    """A slide is guided along at least 1.5 times the span across it, or it racks like a drawer."""
    checks, issues = {}, []
    of = {o: g for g in groups for o in g.objects}
    for j in joints:
        if j["type"] != "slide" or not j.get("axis_w"):
            continue
        g = of[j["a"]]
        axis = unit(j["axis_w"])
        worst = None
        held = []
        for st in states:
            if st.name != "rest" and not (st.joint == j["id"] and (st.kind == "mid" or (st.kind == "end" and not j.get("removable")))):
                continue
            p = probes.get((st.name, g.index))
            if not p or len(p["contact"].points) == 0:
                continue
            on_b = np.array([of[o].index == of[j["b"]].index for o in p["contact"].bodies], dtype=bool)
            if not on_b.any():
                continue
            pts = p["contact"].points[on_b]
            normals = p["contact"].normals[on_b]
            length, span = _guide(pts, normals, axis)
            held.append(f"{st.position.get(j['id'], 0):g}")
            if span > 0 and (worst is None or length / span < worst[0] / worst[1]):
                worst = (length, span, st.name)
        if worst is None:
            continue
        length, span, st_name = worst
        ok = length >= limits["guide_ratio"] * span
        checks.setdefault(j["id"], []).append({"name": "guided", "ok": ok, "detail": f"held at {', '.join(held)} mm; guided {length:.0f} mm along, side guides {span:.0f} mm apart"})
        if not ok:
            issues.append(
                make_issue(
                    "jams",
                    "warning",
                    g.objects,
                    f"{j['a']}: {j['id']} guides it along {length:.0f} mm but its side guides are {span:.0f} mm apart ({st_name}), under 1.5 to 1, so it can rack and stick like a drawer.",
                    "Lengthen the guides, or guide it from closer together, such as a rib down the middle in a slot that fits it (both sides touching), or ask the user.",
                    joint=j["id"],
                    state=st_name,
                    where=rounded(g.centroid),
                )
            )
    return checks, issues


GUIDE_BIN_MM = 2.0
GUIDE_MIN_POINTS = 5


def _guide(pts: np.ndarray, normals: np.ndarray, axis: np.ndarray) -> tuple[float, float]:
    """How far along the axis a slide is guided, and how far apart its side guides are.

    A drawer racks when its side guides are close to it in length and far apart across
    it. For a slide that runs level, the side guides are the contacts facing sideways,
    and the span that matters is the closest pair facing opposite ways: a centre rib in
    a slot guides a 109 mm tray from 4 mm apart, whatever the outer rails do. Without
    sideways contacts on both sides (or for a slide that runs up), every contact counts,
    and the span is their extent across."""
    along = pts @ axis
    side = np.cross(axis, [0.0, 0.0, 1.0])
    if np.linalg.norm(side) > 0.7:
        side = side / np.linalg.norm(side)
        facing = normals @ side
        plus, minus = facing > 0.5, facing < -0.5
        if plus.sum() >= GUIDE_MIN_POINTS and minus.sum() >= GUIDE_MIN_POINTS:
            def faces(mask):
                bins, counts = np.unique(np.round(pts[mask] @ side / GUIDE_BIN_MM), return_counts=True)
                return bins[counts >= GUIDE_MIN_POINTS] * GUIDE_BIN_MM

            a, b = faces(plus), faces(minus)
            if len(a) and len(b):
                guides = plus | minus
                length = float(np.ptp(along[guides]))
                return length, float(np.abs(a[:, None] - b[None, :]).min()) or GUIDE_BIN_MM
    across_pts = pts - np.outer(along, axis)
    _, _, vt = np.linalg.svd(across_pts - across_pts.mean(axis=0), full_matrices=False)
    return float(np.ptp(along)), float(max(np.ptp(across_pts @ v) for v in vt[:2]))


def spring_checks(groups, bodies, joints, limits) -> tuple[dict, list[dict]]:
    out, issues = {}, []
    of = {o: g for g in groups for o in g.objects}
    for j in joints:
        if j["type"] != "spring":
            continue
        springs = [bodies[h] for h in j.get("hardware") or [] if h in bodies and (bodies[h].item or {}).get("kind") == "spring"]
        if not springs or not j.get("axis_w"):
            continue
        a = of[j["a"]]
        lo, hi = j["travel"]
        mesh_rest = to_trimesh(a.solid)
        for sp in springs:
            params = (sp.item or {}).get("values") or {}
            if not all(params.get(k) for k in ("od", "wire", "free_length", "coils")):
                continue
            for end, s in (("rest", 0.0), ("end", hi if abs(hi) >= abs(lo) else lo)):
                mesh = mesh_rest.copy().apply_transform(joint_delta(j, s))
                for c in sp.copies:
                    o, z = c[:3, 3], unit(c[:3, 2])
                    hits, _, _ = mesh.ray.intersects_location([o + z * 0.01], [z])
                    if len(hits) == 0:
                        continue
                    length = float(np.min(np.linalg.norm(hits - o, axis=1)))
                    n = flex.spring(params, length)
                    out.setdefault(j["id"], {})[end] = n
                    if n["past_solid"]:
                        issues.append(
                            make_issue(
                                "spring_solid",
                                "error",
                                [sp.id, j["a"]],
                                f"{sp.id}: {'at rest' if end == 'rest' else 'at the end of travel'} it is squeezed to {length:.1f} mm, past its solid length of {n['solid_length']:.1f} mm.",
                                "Deepen the spring pocket, shorten the travel, or pick a shorter spring.",
                                joint=j["id"],
                                where=rounded(o),
                            )
                        )
                    break
    return out, issues


def stability(groups, bodies, ground_part: bool) -> list[dict]:
    if not ground_part:
        return []
    from shapely.geometry import MultiPoint, Point

    verts = np.vstack([to_trimesh(b.solid).vertices for b in bodies.values()])
    zmin = verts[:, 2].min()
    base = verts[verts[:, 2] < zmin + 0.5][:, :2]
    if len(base) < 3:
        return []
    mass = sum(b.mass_g for b in bodies.values())
    if mass <= 0:
        return []
    com = sum(g.centroid * g.mass_g for g in groups) / max(sum(g.mass_g for g in groups), 1e-9)
    hull = MultiPoint([tuple(p) for p in base]).convex_hull
    if hull.buffer(1e-6).contains(Point(com[0], com[1])):
        return []
    off = hull.exterior.distance(Point(com[0], com[1]))
    return [
        make_issue(
            "tips_over",
            "warning",
            [groups[0].objects[0]],
            f"{groups[0].objects[0]}: the centre of mass sits {off:.0f} mm outside what it stands on, so it tips over.",
            "Widen the base, or move weight over it.",
            where=rounded(com),
        )
    ]


def held_ids(joints) -> set[str]:
    """A piece is held when it is the `a` of a joint, or either side of a fixed one; being what
    something else slides on or clicks into says nothing about how the piece itself is held."""
    return {j["a"] for j in joints} | {j["b"] for j in joints if j["type"] in FIXED}


def unjoined(bodies, groups, joints, ground) -> list[dict]:
    held = held_ids(joints)
    used = {h for j in joints for h in j.get("hardware") or []}
    out = []
    for b in bodies.values():
        if b.id in ground or b.role == "context":
            continue
        if b.role == "part" and b.id not in held:
            others = [j["id"] for j in joints if j["b"] == b.id]
            said = f"; {and_words(others)} only say{'s' * (len(others) == 1)} what moves against it" if others else ""
            out.append(
                make_issue(
                    "unjoined", "error", [b.id], f"{b.id}: no joint says how it is held{said}.", "Add a joint that says how it is held: glue, screw, press, snap, or rests.", where=middle(b.solid)
                )
            )
        if b.role == "hardware" and b.id not in used:
            out.append(make_issue("unjoined", "warning", [b.id], f"{b.id}: no joint uses it.", "List it in the hardware of the joint it fastens.", where=middle(b.solid)))
    return out


OVERLAP_MM3 = 1.0  # two parts no joint joins may touch, not share this much solid


def overlapping(bodies, joints) -> list[dict]:
    """Two parts that share solid at rest with no joint between them: one runs into the other
    (a pin with no hole in the part it should go into), which no move takes apart. Joined
    parts may overlap on purpose (a press fit's interference, a preloaded catch): their joint
    checks them."""
    joined = {frozenset((j["a"], j.get("b"))) for j in joints}
    parts = [b for b in bodies.values() if b.role == "part" and not b.solid.is_empty()]
    out = []
    for i, a in enumerate(parts):
        for b in parts[i + 1 :]:
            if frozenset((a.id, b.id)) in joined:
                continue
            ba, bb = box(a.solid), box(b.solid)
            if np.any(np.maximum(ba[0], bb[0]) > np.minimum(ba[1], bb[1])):
                continue
            both = a.solid ^ b.solid
            v = both.volume()
            if v <= OVERLAP_MM3:
                continue
            out.append(
                make_issue(
                    "overlaps",
                    "error",
                    [a.id, b.id],
                    f"{a.id} and {b.id} share {v:.0f} mm³ of solid at rest, and no joint joins them: one runs into the other, so they can't go together.",
                    f"Cut the hole or pocket {a.id} or {b.id} needs (a pin with no socket), or move them apart; if they are meant to be joined, add the joint.",
                    where=middle(both),
                )
            )
    return out


def arrows(issues: list[dict], out: Path, bodies) -> None:
    """A red arrow STL along each issue's direction, from where it happens, for its picture."""
    for n, issue in enumerate(issues, 1):
        d, w = issue.get("direction"), issue.get("where")
        if not d or not w:
            continue
        w = np.asarray(w, float)
        if d["type"] == "translate":
            axis, start = unit(d["axis"]), w
        else:
            pivot = np.asarray(d["pivot"], float)
            arm = w - pivot
            axis = unit(np.cross(d["axis"], arm))
            start = w
            if np.linalg.norm(axis) < 1e-9:
                continue
        length = 30.0
        shaft = trimesh.creation.cylinder(radius=1.2, height=length * 0.7, sections=16)
        shaft.apply_translation([0, 0, length * 0.35])
        head = trimesh.creation.cone(radius=3.5, height=length * 0.3, sections=16)
        head.apply_translation([0, 0, length * 0.7])
        arrow = trimesh.util.concatenate([shaft, head])
        align = trimesh.geometry.align_vectors([0, 0, 1], axis)
        arrow.apply_transform(align)
        arrow.apply_translation(start)
        path = out / f"arrow_{n}.stl"
        arrow.export(path)
        issue["arrow"] = str(path.resolve())
