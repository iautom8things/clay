"""Shared pieces of the mechanics check: limits, the spec, and the issue shape (docs/ASSEMBLY.md 3)."""

import json
from pathlib import Path

from manifold3d import Manifold

from clay_py.events import UserError
from clay_py.mechanics_world import Group, Result, box, rotation, translation, unit

LIMITS = {
    "contact_mm3": 0.5,
    "free_mm": 5.0,
    "step_mm": 0.25,
    "loose_mm": 0.5,
    "loose_error_mm": 2.0,
    "press_play_mm": 0.1,
    "glue_area_mm2": 20.0,
    "glue_gap_mm": 0.5,
    "push_n": 40.0,
    "hold_n": 2.0,
    "sweep_mm": 0.5,
    "guide_ratio": 1.5,
    "flex_slack_mm": 0.1,
    "flex_mismatch_mm": 0.3,
    "catch_mm3": 0.02,
}
FIXED = {"glue", "screw", "press", "snap", "magnet", "thread"}
HINGE_PIVOT_MM = 5.0  # turning about a parallel line this close (a knuckle's bearing surface) is the hinge
RETAINERS = {"detent"}  # they hold a piece at rest; the piece doesn't ride on them
MOVING = {"slide", "hinge", "spring"}
DIRECTION_WORDS = {
    "+z": "lifts straight up (+Z)",
    "-z": "drops down (-Z)",
    "+x": "slides right (+X)",
    "-x": "slides left (-X)",
    "+y": "slides back (+Y)",
    "-y": "slides forward (-Y)",
}
SLIDING = {"+z": "lifting (+Z)", "-z": "dropping (-Z)", "+x": "sliding right (+X)", "-x": "sliding left (-X)", "+y": "sliding back (+Y)", "-y": "sliding forward (-Y)"}
SEVERITY = {"error": 0, "warning": 1, "info": 2}


# --- the spec ----------------------------------------------------------------------


def load_spec(path) -> dict:
    p = Path(path)
    if not p.is_file():
        raise UserError(f"spec not found: {path}")
    spec = json.loads(p.read_text())
    for key in ("bodies", "joints"):
        if not isinstance(spec.get(key), list):
            raise UserError(f'spec needs a "{key}" list (docs/ASSEMBLY.md 3.5)')
    ids = [b.get("id") for b in spec["bodies"]]
    if len(set(ids)) != len(ids):
        raise UserError("body ids must be unique")
    for b in spec["bodies"]:
        if not b.get("stl"):
            raise UserError(f"body {b.get('id')} has no stl")
    known = set(ids)
    for j in spec["joints"]:
        for k in ("a", "b"):
            if k == "b" and j.get("type") == "flexure" and j.get("b") is None:
                continue  # a flexure acts on nothing in particular
            if j.get(k) not in known:
                raise UserError(f"joint {j.get('id')}: {k} {j.get(k)!r} is not a body of the spec")
    return spec


def limits_of(spec: dict) -> dict:
    return {**LIMITS, **(spec.get("limits") or {})}


def joints_of(spec: dict, flexures: bool = False) -> list[dict]:
    """The spec's joints, travel as floats. Flexures (a hinge or spring inside one part) join
    and move nothing, so only the flex check and the report see them (`flexures=True`)."""
    joints = [dict(j) for j in spec["joints"] if flexures or j.get("type") != "flexure"]
    for j in joints:
        j["travel"] = [float(v) for v in (j.get("travel") or [0, 0])]
    return joints


def compliant(j: dict) -> bool:
    """A joint whose catch bends: a snap, detent or press fit with flex (COMPLIANCE 3.1)."""
    return j["type"] in ("snap", "detent", "press") and bool(j.get("flex"))


def extra_links(spec: dict) -> list[tuple[str, str]]:
    """Links no joint names: hardware gripped by a part or pinned on other hardware."""
    return [(link["a"], link["b"]) for link in spec.get("links") or [] if link.get("joint") is None]


def retaining(joints: list[dict]) -> set[str]:
    """Joints that only hold a moving piece at rest: every detent, and a snap or magnet a
    slide or hinge names in retained_by. They don't join groups, so the slide behind a
    latch is still swept and probed (a snap-latched tray hid its binding rails before)."""
    named = {j.get("retained_by") for j in joints if isinstance(j.get("retained_by"), str)}
    return {j["id"] for j in joints if j["type"] in RETAINERS or j["id"] in named}


def links_of(spec: dict, joints: list[dict], unverified: set[str]) -> list[tuple[str, str]]:
    skip = unverified | retaining(joints)
    given = spec.get("links") or []
    links = [(link["a"], link["b"]) for link in given if link.get("joint") not in skip]
    named = {link.get("joint") for link in given}
    links += [(j["a"], j["b"]) for j in joints if j["type"] in FIXED and j["id"] not in skip and j["id"] not in named]
    return links


def ground_of(spec: dict, bodies: dict) -> list[str]:
    return list(spec.get("ground") or [b.id for b in bodies.values() if b.role == "context"])


# --- issues and words -------------------------------------------------------------


def parallel(a, b) -> float:
    a, b = unit(a), unit(b)
    return float(a @ b)


def and_words(words: list[str]) -> str:
    words = list(dict.fromkeys(words))
    if not words:
        return ""
    return words[0] if len(words) == 1 else ", ".join(words[:-1]) + " and " + words[-1]


def first_part(g: Group, bodies: dict) -> str:
    parts = [o for o in g.objects if bodies[o].role == "part"]
    return (parts or g.objects)[0]


def middle(solid: Manifold) -> list[float] | None:
    if solid.is_empty():
        return None
    b = box(solid)
    return [round(float(v), 2) for v in (b[0] + b[1]) / 2]


def make_issue(code, severity, objects, message, fix, joint=None, state=None, where=None, direction=None, moved=None) -> dict:
    return {
        "code": code,
        "severity": severity,
        "objects": list(objects),
        "joint": joint,
        "state": state,
        "message": message,
        "fix": fix,
        "where": where,
        "direction": direction,
        "moved": moved,
        "image": None,
    }


def moved_by(r: Result, objects: list[str]) -> dict:
    """The objects 10 mm or 10° along the move, for the issue's picture."""
    m = translation(r.move.axis * 10) if r.move.kind == "translate" else rotation(r.move.axis, 10, r.move.pivot)
    return {"objects": list(objects), "delta": [round(float(v), 5) for v in m.ravel()]}


def rounded(p) -> list[float]:
    return [round(float(v), 2) for v in p]


def add_op():
    from manifold3d import OpType

    return OpType.Add
