"""clay-py mechanics: try to put an assembly together (docs/ASSEMBLY.md, section 3).

Groups are pieces that can't move relative to each other (glued, screwed, pressed, snapped,
or gripped hardware). In every state (rest, each moving joint half way and at its end, each
removable piece taken away) each group is pushed in every direction and turned about the
places it touches; whatever gets 5 mm without meeting anything is free. Free moves no joint
intends, play, moving joints that bind or fall out, flex beams past their limits and pieces
that can't go in in any order become issues in one shape, shared with the fastener check.

The work is split: mechanics_catch (how each compliant joint goes on, measured from the
meshes), mechanics_states (states and probes), mechanics_joints (each joint's own checks),
mechanics_flex (compliant features against the material), mechanics_sequence (the assembly
order), mechanics_pool (worker processes).
"""

import time
from pathlib import Path

from clay_py import mechanics_catch as catch
from clay_py import mechanics_sequence as sequence
from clay_py.events import UserError, log, progress
from clay_py.mechanics_common import SEVERITY, compliant, extra_links, ground_of, joints_of, limits_of, links_of, load_spec, make_issue
from clay_py.mechanics_flex import flex_checks
from clay_py.mechanics_joints import arrows, guided, overlapping, retention, spring_checks, stability, sweeps, unjoined, verify_fixed
from clay_py.mechanics_pool import engage_all, make_pool, plan_async, probe_all
from clay_py.mechanics_states import build_states, group_states, to_probe
from clay_py.mechanics_world import build_groups, load_bodies
from clay_py.negative import to_trimesh


def _summary(issues, bodies, joints, seq) -> str:
    counts = {s: sum(1 for i in issues if i["severity"] == s) for s in SEVERITY}
    parts = sum(1 for b in bodies.values() if b.role == "part")
    hardware = sum(1 for b in bodies.values() if b.role == "hardware")
    head = []
    if counts["error"]:
        head.append(f"{counts['error']} error{'s' * (counts['error'] != 1)}")
    if counts["warning"]:
        head.append(f"{counts['warning']} warning{'s' * (counts['warning'] != 1)}")
    text = (", ".join(head) if head else "No problems") + "."
    text += f" {parts} part{'s' * (parts != 1)}, {hardware} hardware, {len(joints)} joint{'s' * (len(joints) != 1)}"
    if seq is not None:
        n = len(seq.get("steps") or [])
        text += f"; assembles in {n} step{'s' * (n != 1)}." if seq["ok"] else "; can't be assembled in any order found."
    else:
        text += "."
    return text


def _forces(seq: dict | None, flex_numbers: dict, limits: dict) -> list[dict]:
    """Each step's push: the sum of its joints' push_n; over push_n (40 N) is `stiff`."""
    out = []
    for step in (seq or {}).get("steps") or []:
        pushes = [flex_numbers[j]["push_n"] for j in step.get("joints") or [] if (flex_numbers.get(j) or {}).get("push_n") is not None]
        step["force_n"] = round(sum(pushes), 1) if pushes else None
        # one joint over the limit already says so itself; the step speaks when the sum is what crosses it
        if step["force_n"] is not None and step["force_n"] > limits["push_n"] and max(pushes) <= limits["push_n"]:
            catches = sum(c["count"] for c in step.get("catches") or [])
            out.append(
                make_issue(
                    "stiff",
                    "warning",
                    step["objects"],
                    f"{step['objects'][0]}: step {step['n']} pushes past {catches} catch{'es' * (catches != 1)} at once ({', '.join(step['joints'])}), {step['force_n']:.0f} N, hard to do by hand.",
                    "Make the catches shallower or their lead faces gentler, or split the step so fewer catches go at once.",
                    joint=step["joints"][0] if step.get("joints") else None,
                )
            )
    return out


def mechanics(spec_path, out_dir) -> dict:
    started = time.monotonic()
    spec = load_spec(spec_path)
    pool = []
    try:
        return _check(spec, Path(out_dir).expanduser(), pool, started)
    finally:
        for p in pool:
            p.terminate()


def _check(spec: dict, out: Path, pools: list, started: float) -> dict:
    out.mkdir(parents=True, exist_ok=True)
    for old in [*out.glob("arrow_*.stl"), *out.glob("copies_*.stl")]:
        old.unlink()
    limits = limits_of(spec)
    materials = spec.get("materials") or {}
    densities = {k: float(v.get("density", 1.24)) for k, v in materials.items()}
    timings = {}

    progress("loading")
    bodies = load_bodies(spec, densities)
    timings["load_s"] = round(time.monotonic() - started, 2)
    joints = joints_of(spec)
    every_joint = joints_of(spec, flexures=True)
    ground = ground_of(spec, bodies)
    unverified = set(spec.get("unverified") or [])

    progress("verifying joints")
    t0 = time.monotonic()
    joint_checks, issues = verify_fixed(joints, bodies, limits, unverified)
    groups = build_groups(bodies, links_of(spec, joints, unverified), ground)
    if not any(g.ground for g in groups):
        raise UserError("nothing is ground: give a context object, or a part to stand on")
    timings["verify_s"] = round(time.monotonic() - t0, 2)

    t0 = time.monotonic()
    states = build_states(groups, joints)
    only = set(spec.get("probe") or []) or None
    pool = make_pool(spec, bodies, len(to_probe(groups, states, only)) + 1 + sum(1 for j in joints if compliant(j)))
    if pool is not None:
        pools.append(pool)
    timings["pool_s"] = round(time.monotonic() - t0, 2)
    progress("measuring catches")
    t1 = time.monotonic()
    engagements = engage_all(spec, bodies, joints, limits, pool)
    issues += catch.issues_of(engagements, bodies, spec.get("fits"), sequence.Planner.connectors_of(joints))
    timings["engage_s"] = round(time.monotonic() - t1, 2)
    planned = None
    if spec.get("sequence", True) and pool is not None:
        planned = plan_async(pool, unverified, engagements)
    probes = probe_all(groups, bodies, joints, states, limits, only, pool, unverified)
    body_states, found = group_states(probes, groups, bodies, joints, states, limits)
    issues += found
    timings["probe_s"] = round(time.monotonic() - t0, 2)

    t0 = time.monotonic()
    engagement: dict[str, float] = {}  # the deepest catch bend met while sweeping moving joints
    progress("sweeping moving joints")
    sweep_checks, found = sweeps(groups, bodies, joints, limits, engagement, engagements)
    issues += found
    guide_checks, found = guided(groups, bodies, joints, probes, states, limits)
    issues += found
    retain_checks, found = retention(groups, bodies, joints, probes, limits)
    issues += found
    flex_numbers, found = flex_checks(groups, bodies, every_joint, materials, limits, engagements, spec.get("fits"))
    issues += found
    spring_numbers, found = spring_checks(groups, bodies, joints, limits)
    issues += found
    ground_part = not any(bodies[g].role == "context" for g in ground)
    issues += stability(groups, bodies, ground_part)
    issues += unjoined(bodies, groups, joints, set(ground))
    issues += overlapping(bodies, every_joint)
    timings["joints_s"] = round(time.monotonic() - t0, 2)

    seq = None
    if spec.get("sequence", True):
        t0 = time.monotonic()
        progress("taking it apart")
        if planned is not None:
            seq, found = planned.get()
        else:
            seq, found = sequence.plan(bodies, groups, joints, spec.get("frames") or {}, ground, limits, engagements, extra_links(spec))
        issues += found
        issues += _forces(seq, flex_numbers, limits)
        timings["sequence_wait_s"] = round(time.monotonic() - t0, 2)

    issues += spec.get("issues") or []
    issues.sort(key=lambda i: SEVERITY.get(i["severity"], 3))
    arrows(issues, out, bodies)

    joint_report = []
    for j in every_joint:
        checks = joint_checks.get(j["id"], []) + sweep_checks.get(j["id"], []) + guide_checks.get(j["id"], []) + retain_checks.get(j["id"], [])
        mine = [i for i in issues if i.get("joint") == j["id"] and i["severity"] == "error"]
        status = "unverified" if j["id"] in unverified else "failed" if mine or any(not c["ok"] for c in checks if c["name"] != "retained") else "ok"
        row = {"id": j["id"], "type": j["type"], "status": status, "checks": checks}
        if j["id"] in flex_numbers:
            row["flex"] = {"body": (j.get("flex") or {}).get("body"), **flex_numbers[j["id"]]}
        if j["id"] in spring_numbers:
            row["spring"] = spring_numbers[j["id"]]
        joint_report.append(row)

    # Every copy of a hardware object as one world-frame mesh, so pictures can draw it as one thing.
    together = {}
    for b in bodies.values():
        if len(b.copies) > 1:
            path = out / f"copies_{b.id}.stl"
            to_trimesh(b.solid).export(path)
            together[b.id] = str(path.resolve())

    timings["workers"] = pool._processes if pool is not None else 1
    log(f"mechanics timings: {timings}")
    return {
        "summary": _summary(issues, bodies, every_joint, seq),
        "issues": issues,
        "ground": ground,
        "groups": [{"id": g.id, "objects": g.objects, "ground": g.ground} for g in groups],
        "states": [s.name for s in states],
        "bodies": body_states,
        "joints": joint_report,
        "sequence": seq,
        "engagements": [{k: v for k, v in e.items() if k not in ("a_side", "b_side")} | {"catches": [{k: v for k, v in c.items() if k not in ("track_w", "center_w")} for c in e["catches"]]} for e in engagements],
        "notes": [b.note for b in bodies.values() if b.note],
        "copies_stl": together,
        "timings": timings,
    }
