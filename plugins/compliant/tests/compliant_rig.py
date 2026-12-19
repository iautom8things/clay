"""Renders the guide's snippets with OpenSCAD, places the parts by their anchors the way
Clay's scene does (docs/SCENES.md, World matrices), and runs Clay's mechanics check on
them. Expected marginal warnings are asserted by the snippet tests."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import time
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
PLUGIN = HERE.parent
REPO = PLUGIN.parent.parent
GUIDE = PLUGIN / "guide.md"
OPENSCADPATH = os.pathsep.join([str(REPO / "plugins" / "bosl2" / "lib"), str(PLUGIN / "lib")])

# What .clay/clay.scad gives a part outside Clay: anchors echoed, fits at Clay's defaults.
CLAY_SCAD = """
clay_self = "";
module clay_anchor(name, at = [0, 0, 0], rot = [0, 0, 0])
  echo(clay_anchor = [name, at, is_num(rot) ? [0, 0, rot] : rot]);
function clay_fit(kind) = kind == "press" ? 0.05 : kind == "slip" ? 0.2 : kind == "free" ? 0.4 : kind == "hole" ? 0 : kind == "slop" ? 0.15 : undef;
"""


# The include lines the guide gives, before every snippet.
HEADER = """include <BOSL2/std.scad>
include <BOSL2/joiners.scad>
include <BOSL2/hinges.scad>
include <compliant/compliant.scad>
include <.clay/clay.scad>
"""


def openscad() -> str:
    exe = shutil.which("openscad")
    if not exe:
        raise RuntimeError("openscad is not on PATH")
    return exe


def snippets() -> dict[str, str]:
    """The guide's code blocks, by the name on their first line (`// <name>`)."""
    out = {}
    for block in re.findall(r"```openscad\n(.*?)```", GUIDE.read_text(), re.S):
        name = re.match(r"//\s*(\w+)", block)
        if name:
            out[name.group(1)] = block
    return out


def lid_examples() -> dict[str, str]:
    """The manifest's lid examples (they bring their own include lines), by style."""
    manifest = json.loads((PLUGIN / "manifest.json").read_text())
    out = {}
    for ex in manifest["examples"]:
        style = re.search(r'cp_lid\("(\w+)"', ex["scad"])
        if style and "compliant/lids.scad" in ex["scad"]:
            out[style.group(1)] = ex["scad"]
    return out


def parts_of(code: str) -> list[str]:
    return sorted(set(re.findall(r'part == "(\w+)"', code)))


def render(code: str, part: str, work: Path, header: str = HEADER, sources: dict | None = None) -> dict:
    """Render one part of a snippet: its STL, its anchors and how long OpenSCAD took."""
    work.mkdir(parents=True, exist_ok=True)
    (work / ".clay").mkdir(exist_ok=True)
    (work / ".clay" / "clay.scad").write_text(CLAY_SCAD)
    for name, content in (sources or {}).items():
        (work / name).write_text(content)
    src = work / "snippet.scad"
    src.write_text(header + code)
    stl = work / f"{part}.stl"
    env = {**os.environ, "OPENSCADPATH": OPENSCADPATH}
    started = time.monotonic()
    run = subprocess.run(
        [openscad(), "--backend=manifold", "-D", f'part="{part}"', "-o", str(stl), str(src)],
        cwd=work, env=env, capture_output=True, text=True, timeout=120,
    )
    seconds = time.monotonic() - started
    log = run.stdout + run.stderr
    if run.returncode != 0 or not stl.exists():
        raise RuntimeError(f"{part} failed to render:\n{log}")
    anchors = {}
    for line in re.findall(r"ECHO: clay_anchor = (\[.*\])", log):
        name, at, rot = json.loads(line)
        anchors[name] = (at, rot)
    warnings = [l for l in log.splitlines() if l.startswith("WARNING") or l.startswith("ERROR")]
    return {"stl": stl, "anchors": anchors, "seconds": seconds, "warnings": warnings}


def rot(r) -> np.ndarray:
    """OpenSCAD's rotate([x, y, z]): about X, then Y, then Z."""
    x, y, z = np.radians(r)
    rx = np.array([[1, 0, 0], [0, np.cos(x), -np.sin(x)], [0, np.sin(x), np.cos(x)]])
    ry = np.array([[np.cos(y), 0, np.sin(y)], [0, 1, 0], [-np.sin(y), 0, np.cos(y)]])
    rz = np.array([[np.cos(z), -np.sin(z), 0], [np.sin(z), np.cos(z), 0], [0, 0, 1]])
    return rz @ ry @ rx


def matrix(translate=(0, 0, 0), rotate=(0, 0, 0)) -> np.ndarray:
    m = np.eye(4)
    m[:3, :3] = rot(rotate)
    m[:3, 3] = translate
    return m


def place(objects: dict, rendered: dict) -> dict[str, np.ndarray]:
    """World matrices: world(parent) . A(anchor) . L(transform) . inverse(S(at))."""
    world: dict[str, np.ndarray] = {}

    def of(oid):
        if oid in world:
            return world[oid]
        o = objects[oid]
        m = of(o["parent"]) if o.get("parent") else np.eye(4)
        if o.get("anchor"):
            m = m @ matrix(*rendered[o["parent"]]["anchors"][o["anchor"]])
        m = m @ matrix(o.get("translate", (0, 0, 0)), o.get("rotate", (0, 0, 0)))
        if o.get("at"):
            m = m @ np.linalg.inv(matrix(*rendered[oid]["anchors"][o["at"]]))
        world[oid] = m
        return m

    for oid in objects:
        of(oid)
    return world


def materials() -> dict:
    return json.loads((REPO / "priv" / "hardware" / "index.json").read_text())["materials"]


def spec(objects: dict, joints: list[dict], rendered: dict, world: dict, tmp: Path) -> dict:
    """A mechanics spec as Clay.Mechanics.Spec writes it, for these placed parts."""
    bodies = []
    for oid, o in objects.items():
        up = rot(o.get("print_rotate", (0, 0, 0)))[2]
        bodies.append({
            "id": oid, "role": "part", "stl": str(rendered[oid]["stl"]), "copies": [world[oid].ravel().tolist()],
            "print_up": up.tolist(), "material": o.get("material", "pla"), "mass_g": None, "item": None, "length": None,
        })
    out = []
    for j in joints:
        j = json.loads(json.dumps(j))
        ra = world[j["a"]][:3, :3]
        if "axis" in j:
            j["axis_w"] = (ra @ np.asarray(j["axis"], float)).tolist()
        if "origin_anchor" in j:
            j["origin"] = rendered[j["a"]]["anchors"][j.pop("origin_anchor")][0]
        if "origin" in j:
            j["origin_w"] = (world[j["a"]] @ np.append(np.asarray(j["origin"], float), 1))[:3].tolist()
        f = j.get("flex")
        if f and "axis" in f:
            f["axis_w"] = (world[f["body"]][:3, :3] @ np.asarray(f["axis"], float)).tolist()
        out.append(j)
    fixed = {"glue", "screw", "press", "snap", "magnet", "thread"}
    links = [{"a": j["a"], "b": j["b"], "joint": j["id"]} for j in out if j["type"] in fixed and j.get("b")]
    mats = materials()
    return {
        "name": tmp.name, "bodies": bodies, "joints": out, "links": links, "ground": [next(iter(objects))],
        "frames": frames(objects, rendered, world), "unverified": [], "fasteners": [], "issues": [], "materials": mats,
        "fits": {m: {"slop": 0.15, "slip": 0.2, "source": "default"} for m in {o.get("material", "pla") for o in objects.values()}},
        "sequence": True, "probe": None,
    }


def frames(objects: dict, rendered: dict, world: dict) -> dict:
    """Motion frames for objects with a `path` (keyframes in their own frame, as a scene's
    motion path): the world matrix at rest, then at each keyframe."""
    out = {}
    for oid, o in objects.items():
        if not o.get("path"):
            continue
        s = matrix(*rendered[oid]["anchors"][o["at"]]) if o.get("at") else np.eye(4)
        # world(t) = world(parent) . A . L . D(t) . inverse(S): D after the rest pose
        keys = [{}] + o["path"]
        mats = [world[oid] @ s @ matrix(k.get("translate", (0, 0, 0)), k.get("rotate", (0, 0, 0))) @ np.linalg.inv(s) for k in keys]
        out[oid] = {"times": [i / (len(keys) - 1) for i in range(len(keys))], "matrices": [m.ravel().tolist() for m in mats]}
    return out


def check(scene: dict, code: str, tmp: Path, header: str = HEADER) -> dict:
    """Render a scene's parts from its snippet, place them, run Clay's mechanics check."""
    from clay_py.mechanics import mechanics

    objects, joints = scene["objects"], scene["joints"]
    rendered = {oid: render(code, o["part"], tmp / oid, header) for oid, o in objects.items()}
    world = place(objects, rendered)
    s = spec(objects, joints, rendered, world, tmp)
    (tmp / "spec.json").write_text(json.dumps(s))
    return mechanics(tmp / "spec.json", tmp / "out")
