"""The compliant-joint fixtures of docs/COMPLIANCE.md 9: small assemblies whose answers are
known by hand (F1 to F13).

    uv run python tests/fixtures/compliant/make.py stl [names...]
        renders every part with OpenSCAD into stl/<fixture>/<part>.stl, placed in the world,
        and writes specs.json: each fixture's bodies, joints (axes in the world) and ground,
        which tests/test_mechanics_catch.py and test_mechanics_sequence.py run.
    uv run python tests/fixtures/compliant/make.py project <dir> <prefix> [names...]
        writes a Clay project per fixture under <dir> (<prefix><name>, e.g. zt_seq_), for
        check_assembly over MCP.

Joints are declared as an agent should declare them now: which object bends, and the insertion
axis when it is known; no sizes (Clay measures them).
"""

import json
import math
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
import trimesh

HERE = Path(__file__).parent


def obj(id, part, translate=(0, 0, 0), rotate=(0, 0, 0), print_rot=(0, 0, 0)):
    return {
        "id": id,
        "name": id,
        "role": "part",
        "source": {"type": "scad", "file": "fixture.scad", "defines": {"part": part}},
        "parent": None,
        "anchor": None,
        "transform": {"translate": list(translate), "rotate": list(rotate)},
        "color": "#c9ccd1",
        "visible": True,
        "print": {"rotate": list(print_rot), "plate": "p", "material": "pla"},
    }


def snap(id, a, b, body, purpose, axis=None, flex_axis=None, kind=None, type="snap"):
    """A compliant joint. `axis` is the way a goes on b in a's frame; `flex_axis` the hint
    for the flex body's beam axis, in its own frame."""
    flex = {"body": body}
    if flex_axis is not None:
        flex["axis"] = list(flex_axis)
    if kind:
        flex["kind"] = kind
    j = {"id": id, "type": type, "a": a, "b": b, "flex": flex, "purpose": purpose}
    if axis is not None:
        j["axis"] = list(axis)
    return j


PIN = 'pin_d = {d}; pin_depth = {depth}; pin_lip = {lip}; pin_fit = {fit};{extra}\ninclude <lib.scad>\npart = "";\n'
BLOCK_PIN = """
if (part == "block") difference() { translate([-10, -10, 0]) cube([20, 20, 15]); translate([0, 0, 15]) mirror([0, 0, 1]) snap_hole(); }
if (part == "pin") headed_pin();
"""
PIN_OBJECTS = [obj("block", "block"), obj("pin", "pin", (0, 0, 15), print_rot=(0, 90, 0))]
PIN_JOINT = [snap("pin_in_block", "pin", "block", "pin", "The split pin pushes into the block until its bulb clicks open past the neck.", flex_axis=[0, 0, 1])]

F = {}
F["f1_pin_block"] = dict(scad=PIN.format(d=5, depth=10, lip=0.35, fit=0.1, extra="") + BLOCK_PIN, objects=PIN_OBJECTS, joints=PIN_JOINT)
F["f5_pin_lip_mismatch"] = dict(scad=PIN.format(d=5, depth=10, lip=0.8, fit=0.1, extra="") + BLOCK_PIN, objects=PIN_OBJECTS, joints=PIN_JOINT)
F["f6_small_pin"] = dict(
    scad=PIN.format(d=3, depth=6, lip=0.25, fit=0.05, extra="")
    + """
if (part == "block") difference() { translate([-6, -6, 0]) cube([12, 12, 10]); translate([0, 0, 10]) mirror([0, 0, 1]) snap_hole(); }
if (part == "pin") headed_pin();
""",
    objects=[obj("block", "block"), obj("pin", "pin", (0, 0, 10), print_rot=(0, 90, 0))],
    joints=[snap("pin_in_block", "pin", "block", "pin", "The small split pin pushes into the block until its bulb clicks open.", flex_axis=[0, 0, 1])],
)
# (new) F9: the same pin with no slot: the bulb is solid, nothing bends
F["f9_solid_boss"] = dict(scad=PIN.format(d=5, depth=10, lip=0.35, fit=0.1, extra=" slot_w = 0;") + BLOCK_PIN, objects=PIN_OBJECTS, joints=PIN_JOINT)
# (new) F10: a split pin whose 0.3 mm slot can't take both prongs' 0.25 mm bend
F["f10_narrow_slot"] = dict(scad=PIN.format(d=5, depth=10, lip=0.35, fit=0.1, extra=" slot_w = 0.3;") + BLOCK_PIN, objects=PIN_OBJECTS, joints=PIN_JOINT)

TWO_PLATES = (
    PIN.format(d=5, depth=10, lip=0.35, fit=0.1, extra="")
    + """
pts = [-20, 20];
if (part == "plate_a") difference() { translate([-30, -10, 0]) cube([60, 20, 14]); for (x = pts) translate([x, 0, 14]) mirror([0, 0, 1]) snap_hole(); }
if (part == "plate_b") difference() { translate([-30, -10, 0]) cube([60, 20, 14]); for (x = pts) translate([x, 0, 0]) snap_hole(); }
if (part == "pin") double_pin();
"""
)
PLATES = [
    obj("plate_a", "plate_a"),
    obj("plate_b", "plate_b", (0, 0, 14), print_rot=(180, 0, 0)),
    obj("pin_1", "pin", (-20, 0, 14), print_rot=(0, 90, 0)),
    obj("pin_2", "pin", (20, 0, 14), print_rot=(0, 90, 0)),
]
IN_A = [
    snap("pin1_in_a", "pin_1", "plate_a", "pin_1", "Pin 1 clicks into plate a.", flex_axis=[0, 0, 1]),
    snap("pin2_in_a", "pin_2", "plate_a", "pin_2", "Pin 2 clicks into plate a.", flex_axis=[0, 0, 1]),
]
F["f2_two_pins_per_pin_joints"] = dict(
    scad=TWO_PLATES,
    objects=PLATES,
    joints=IN_A
    + [
        snap("b_on_pin1", "plate_b", "pin_1", "pin_1", "Plate b presses onto pin 1 and clicks.", flex_axis=[0, 0, 1]),
        snap("b_on_pin2", "plate_b", "pin_2", "pin_2", "Plate b presses onto pin 2 and clicks.", flex_axis=[0, 0, 1]),
    ],
)
# one joint between the plates whose flex body is a pin: the scene refuses it (the connector
# rule); a spec that carries it anyway must not pass by moving the snapped plates as one
F["f2b_two_pins_one_joint"] = dict(
    scad=TWO_PLATES,
    objects=PLATES,
    joints=IN_A + [snap("plates", "plate_b", "plate_a", "pin_1", "Plate b presses onto both pins and clicks shut.", flex_axis=[0, 0, 1])],
    scene=False,
)

BOX_LID = """
$fn = 32;
part = "";
module window(s) translate([s > 0 ? 17.9 : -20.1, -4.3, 7.5]) cube([2.2, 8.6, 2.6]);
module hook(s, barb) mirror([s > 0 ? 0 : 1, 0, 0]) {
  translate([16.7, -4, 9]) cube([1.2, 8, 11.01]);
  rotate([90, 0, 0]) translate([0, 0, -4]) linear_extrude(8) polygon(barb);
}
if (part == "box") difference() {
  translate([-20, -15, 0]) cube([40, 30, 20]);
  translate([-18, -13, 2]) cube([36, 26, 20]);
  for (s = HOOKS) window(s);
}
if (part == "lid") { translate([-20, -15, 20]) cube([40, 30, 2]); for (s = [1, -1]) hook(s, len(search(s, HOOKS)) > 0 ? BARB : FLAT); }
"""
RAMP = "BARB = [[16.7, 8.0], [17.9, 8.0], [18.5, 9.5], [18.5, 10.0], [16.7, 10.0]];\nFLAT = [[16.7, 8.0], [17.9, 8.0], [17.9, 10.0], [16.7, 10.0]];\n"
LID = [obj("box", "box"), obj("lid", "lid", print_rot=(180, 0, 0))]
F["f3_lid_two_hooks"] = dict(
    scad="HOOKS = [1, -1];\n" + RAMP + BOX_LID,
    objects=LID,
    joints=[snap("lid_snap", "lid", "box", "lid", "Two cantilever hooks on the lid click into windows in opposite walls of the box.")],
)
F["f3b_lid_one_hook"] = dict(
    scad="HOOKS = [1];\n" + RAMP + BOX_LID,
    objects=LID,
    joints=[snap("lid_snap", "lid", "box", "lid", "One cantilever hook on the lid clicks into a window in the box wall; a plain tab locates the other side.")],
)
# the lid printed upright, its hooks along the build direction; the axis hint is wrong (X)
F["f3c_lid_hook_layers_lie"] = dict(
    scad="HOOKS = [1];\n" + RAMP + BOX_LID,
    objects=[obj("box", "box"), obj("lid", "lid", print_rot=(0, 0, 0))],
    joints=[snap("lid_snap", "lid", "box", "lid", "One hook clicks into the box wall; its axis hint says X though the beam runs along Z.", flex_axis=[1, 0, 0])],
)
# (new) F8: the hook's barb is square: its entry face is a wall, it can't be pushed on
F["f8_hook_wall"] = dict(
    scad="HOOKS = [1];\nBARB = [[16.7, 8.0], [18.5, 8.0], [18.5, 10.0], [16.7, 10.0]];\nFLAT = [[16.7, 8.0], [17.9, 8.0], [17.9, 10.0], [16.7, 10.0]];\n" + BOX_LID,
    objects=LID,
    joints=[snap("lid_snap", "lid", "box", "lid", "One hook with a square barb is meant to click into the box wall.")],
)
# (new) F11: a 60 cm³ lid carrying the hooks itself
F["f11_big_lid"] = dict(
    scad="""
$fn = 32;
part = "";
module hook(s) mirror([s > 0 ? 0 : 1, 0, 0]) {
  translate([36.7, -4, 9]) cube([1.2, 8, 11.01]);
  rotate([90, 0, 0]) translate([0, 0, -4]) linear_extrude(8) polygon([[36.7, 8.0], [37.9, 8.0], [38.5, 9.5], [38.5, 10.0], [36.7, 10.0]]);
}
if (part == "box") difference() {
  translate([-40, -30, 0]) cube([80, 60, 20]);
  translate([-38, -28, 2]) cube([76, 56, 20]);
  for (s = [1, -1]) translate([s > 0 ? 37.9 : -40.1, -4.3, 7.5]) cube([2.2, 8.6, 2.6]);
}
if (part == "lid") { translate([-40, -30, 20]) cube([80, 60, 12.5]); for (s = [1, -1]) hook(s); }
""",
    objects=[obj("box", "box"), obj("lid", "lid", print_rot=(180, 0, 0))],
    joints=[snap("lid_snap", "lid", "box", "lid", "Two hooks on the big lid click into windows in the box walls.", axis=[0, 0, -1])],
)

F["f7_annular_cap"] = dict(
    scad="""
$fn = 96;
part = "";
if (part == "tube") rotate_extrude() polygon([[8, 0], [10, 0], [10, 14.8], [10.4, 15.6], [10.4, 16.0], [10, 16.8], [10, 20], [8, 20]]);
if (part == "cap") rotate_extrude() polygon([[0, 20.1], [10.1, 20.1], [10.1, 16.9], [10.5, 16.1], [10.5, 15.5], [10.1, 14.7], [10.1, 12], [11.6, 12], [11.6, 22.1], [0, 22.1]]);
""",
    objects=[obj("tube", "tube"), obj("cap", "cap", print_rot=(180, 0, 0))],
    joints=[snap("cap_on_tube", "cap", "tube", "cap", "The cap's ring groove snaps over the bead round the tube's rim.", axis=[0, 0, -1])],
)

# (new) F12: six grip fins round a hole hold a peg 0.15 mm each; one patterned polygon
F["f12_grip_fins"] = dict(
    scad="""
$fn = 64;
part = "";
n = 6; r_hole = 5.2; r_tip = 3.85; w = 0.8;
// each fin leans 30° off radial so it bends, not crushes; all six in one polygon
fins = [for (k = [0:n-1]) let(a = k * 360 / n, t = 30, p = [[r_hole + 0.3, -w/2], [r_hole + 0.3, w/2], [r_tip, w/2], [r_tip, -w/2]])
          each [for (q = p) let(x = q[0] * cos(t) - q[1] * sin(t), y = q[0] * sin(t) + q[1] * cos(t)) [x * cos(a) - y * sin(a), x * sin(a) + y * cos(a)]]];
paths = [for (k = [0:n-1]) [4*k, 4*k+1, 4*k+2, 4*k+3]];
if (part == "block") difference() {
  translate([-10, -10, 0]) cube([20, 20, 15]);
  translate([0, 0, 3]) linear_extrude(13) difference() { circle(r = r_hole); polygon(fins, paths); }
}
if (part == "peg") { translate([0, 0, 3.2]) cylinder(r1 = 3.2, r2 = 4, h = 0.8); translate([0, 0, 4]) cylinder(r = 4, h = 16); }
""",
    objects=[obj("block", "block"), obj("peg", "peg", print_rot=(0, 0, 0))],
    joints=[snap("peg_fins", "peg", "block", "block", "Six grip fins round the hole hold the peg.", axis=[0, 0, -1], kind="fins", type="press")],
)

# (new) F13: a ratchet. The bar slides in (-X) past a pawl printed with the frame; each tooth
# ramps up 1 mm over 3 mm going in and drops sheer going out, so it locks one way.
F["f13_ratchet"] = dict(
    scad="""
part = "";
teeth = [for (i = [0:7]) let(x0 = 20 + 4 * i) each [[x0, 4], [x0 + 3, 5], [x0 + 3, 4]]];
if (part == "bar") linear_extrude(6) polygon(concat([[0, -4], [60, -4], [60, 4]], [for (i = [len(teeth)-1:-1:0]) teeth[i]], [[0, 4]]));
if (part == "frame") {
  translate([-5, -8, -2]) cube([75, 20, 2]);
  translate([-5, -6, 0]) cube([75, 1.8, 6]);
  translate([-5, -6, 6.2]) cube([75, 4, 1.5]);  // a lip over the bar's near edge holds it down
  translate([-5, -4.2, 0]) cube([4.8, 8.4, 6]);  // the stop the bar rests against, all the way in
  linear_extrude(6) polygon([[35.1, 4.5], [35.9, 4.5], [35.9, 5.3], [54, 5.3], [54, 10], [50, 10], [50, 6.5], [35.1, 6.5]]);
}
""",
    objects=[obj("frame", "frame"), obj("bar", "bar", print_rot=(0, 0, 0))],
    joints=[
        {"id": "bar_slide", "type": "slide", "a": "bar", "b": "frame", "axis": [1, 0, 0], "travel": [0, 70], "removable": True, "retained_by": "ratchet", "purpose": "The bar slides along the frame's guide."},
        snap("ratchet", "bar", "frame", "frame", "The frame's pawl rides the bar's teeth going in and catches going out.", type="detent"),
    ],
)


# --- frames -----------------------------------------------------------------------------


def rotation(r) -> np.ndarray:
    """OpenSCAD rotate([x, y, z]): about X, then Y, then Z."""
    x, y, z = (math.radians(v) for v in r)
    rx = np.array([[1, 0, 0], [0, math.cos(x), -math.sin(x)], [0, math.sin(x), math.cos(x)]])
    ry = np.array([[math.cos(y), 0, math.sin(y)], [0, 1, 0], [-math.sin(y), 0, math.cos(y)]])
    rz = np.array([[math.cos(z), -math.sin(z), 0], [math.sin(z), math.cos(z), 0], [0, 0, 1]])
    return rz @ ry @ rx


def placed(o) -> np.ndarray:
    m = np.eye(4)
    m[:3, :3] = rotation(o["transform"]["rotate"])
    m[:3, 3] = o["transform"]["translate"]
    return m


def print_up(o) -> list[float]:
    """The part's own direction that points up on the bed (Clay.Hardware.Holes.print_up/1)."""
    return [round(float(v), 6) + 0.0 for v in rotation(o["print"]["rotate"]).T @ np.array([0.0, 0, 1])]


def world_joint(j: dict, frames: dict) -> dict:
    """The joint as the spec carries it: axes also in the world (Clay.Mechanics.Spec)."""
    j = json.loads(json.dumps(j))
    if j.get("axis"):
        j["axis_w"] = [round(float(v), 6) for v in frames[j["a"]][:3, :3] @ np.array(j["axis"], float)]
    f = j.get("flex")
    if f:
        f.setdefault("material", "pla")
        if j["type"] in ("snap", "detent"):
            f.setdefault("kind", "cantilever")
        f.setdefault("repeat", j["type"] in ("detent", "flexure", "spring"))
        if f.get("axis"):
            f["axis_w"] = [round(float(v), 6) for v in frames[f["body"]][:3, :3] @ np.array(f["axis"], float)]
    j["travel"] = j.get("travel") or None
    return {k: v for k, v in j.items() if v is not None}


# --- outputs ------------------------------------------------------------------------------


def render(name: str, f: dict, out: Path) -> dict:
    d = out / "stl" / name
    d.mkdir(parents=True, exist_ok=True)
    work = out / ".work"
    work.mkdir(exist_ok=True)
    shutil.copy(HERE / "lib.scad", work / "lib.scad")
    (work / "fixture.scad").write_text(f["scad"])
    frames, bodies = {}, []
    for o in f["objects"]:
        part = o["source"]["defines"]["part"]
        raw = work / f"{o['id']}.stl"
        subprocess.run(["openscad", "-o", str(raw), "-D", f'part="{part}"', str(work / "fixture.scad")], check=True, capture_output=True)
        mesh = trimesh.load(raw)
        frames[o["id"]] = placed(o)
        mesh.apply_transform(frames[o["id"]])
        mesh.export(d / f"{o['id']}.stl")
        bodies.append({"id": o["id"], "role": "part", "stl": f"stl/{name}/{o['id']}.stl", "print_up": list(frames[o["id"]][:3, :3] @ np.array(print_up(o))), "material": "pla"})
    shutil.rmtree(work)
    return {"bodies": bodies, "joints": [world_joint(j, frames) for j in f["joints"]], "ground": [f["objects"][0]["id"]]}


def project(name: str, f: dict, root: Path, prefix: str) -> Path:
    d = root / f"{prefix}{name}"
    (d / ".clay").mkdir(parents=True, exist_ok=True)
    shutil.copy(HERE / "lib.scad", d / "lib.scad")
    (d / "fixture.scad").write_text(f["scad"])
    meta = {"title": f"{prefix}{name}".replace("_", " "), "main": "fixture.scad", "agent_backend": "claude", "created_at": "2026-10-04T17:00:00Z"}
    (d / ".clay/project.json").write_text(json.dumps(meta, indent=2))
    scene = {"version": 1, "objects": f["objects"], "joints": f["joints"]}
    (d / ".clay/scene.json").write_text(json.dumps(scene, indent=1))
    return d


if __name__ == "__main__":
    mode, *rest = sys.argv[1:] or ["stl"]
    if mode == "stl":
        names = rest or list(F)
        path = HERE / "specs.json"
        specs = json.loads(path.read_text()) if path.exists() else {}
        for n in names:
            specs[n] = render(n, F[n], HERE)
            print(n)
        path.write_text(json.dumps(specs, indent=1, sort_keys=True))
    else:
        root, prefix, *names = rest
        for n in names or [k for k in F if F[k].get("scene", True)]:
            print(project(n, F[n], Path(root), prefix))
