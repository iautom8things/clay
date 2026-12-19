"""Writes index.json from the templates' .scad files.

Each <name>.scad starts with `// title:` and `// description:` lines, and
optionally `// notes:` (for the agent: frame, anchors, print orientation) and
`// hold_motion: lift` (held tools come out straight up, so the phone gives
them that removal path when it pins them in the pocket). A laser template
(docs/LASER.md 8) says `// laser: <material>`, the material its parts are cut
from by default, and may say `// panels: <panel>; <panel>@<anchor> <joint> <other>
[if <param>]; ...`: one part per panel from the same file, each made with
defines {"panel": name}, the first the root and the others pinned to its anchor,
joined to another panel by a glue or rests joint, made only when the param is
on. Its
customizer parameters are the top-level assignments before `/* [Hidden] */`,
each with a comment line above it and grouped under `/* [Group] */`; they are
the phone's sliders. A template also has `include <.clay/clay.scad>` and a
`holds = [...]` list, which Clay rewrites when it makes a part from it.

    python3 priv/templates/build_index.py            # index.json
    python3 priv/templates/build_index.py --images   # also <name>.png card pictures (OpenSCAD;
                                                      # run under py/'s uv for a transparent one)

A picture is the template's defaults rendered with OpenSCAD, with the library's
French cleat rail ghosted behind it when the template publishes a `seat`
anchor. A laser template's is its panels' cut layers extruded to the material's
thickness, engraving on top, assembled on the root's anchors. index.json lists
it as `image` when the file exists.
"""

import json
import math
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
LIBRARY = HERE.parent / "library"
MATERIALS = HERE.parent / "laser" / "materials.json"
# Most-printed first: the order the phone shows them in.
ORDER = ["cleat_holder", "gridfinity_bin", "shadow_board", "drawer_insert", "hook", "laser_box",
         "laser_kerf_coupon"]

HEADER = re.compile(r"^// (title|description|notes|hold_motion|laser|panels): (.+)$")
PANEL = re.compile(r"^([a-z0-9_]+)(?:@([a-z0-9_]+))?(?:\s+(glue|rests)\s+([a-z0-9_]+))?(?:\s+if\s+([A-Za-z_][A-Za-z0-9_]*))?$")
GROUP = re.compile(r"^/\*\s*\[(.+?)\]\s*\*/$")
ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+?);\s*(?://\s*(.*))?$")
COMMENT = re.compile(r"^//\s?(.*)$")
HINT = re.compile(r"^\[([^\]]+)\]")


def value(raw):
    if raw in ("true", "false"):
        return raw == "true"
    if raw.startswith('"'):
        return json.loads(raw)
    try:
        v = float(raw)
    except ValueError:
        return None  # lists and expressions aren't sliders
    return int(v) if v.is_integer() and not any(c in raw for c in ".eE") else v


def hint(text, default):
    m = HINT.match(text or "")
    if not m:
        return {}
    parts = m[1].split(":") if isinstance(default, (int, float)) and not isinstance(default, bool) else []
    try:
        nums = [float(p) for p in parts]
    except ValueError:
        nums = []
    num = lambda v: int(v) if v.is_integer() else v
    if len(nums) == 3:
        return {"min": num(nums[0]), "step": num(nums[1]), "max": num(nums[2])}
    if len(nums) == 2:
        return {"min": num(nums[0]), "max": num(nums[1])}
    if len(nums) == 1:
        return {"min": 0, "max": num(nums[0])}
    return {"options": [o.strip().strip('"').split(":")[0] for o in m[1].split(",")]}


def entry(path):
    lines = path.read_text().splitlines()
    meta = {m[1]: m[2].strip() for m in map(HEADER.match, lines) if m}
    if "title" not in meta or "description" not in meta:
        sys.exit(f"{path.name}: needs // title: and // description:")
    if not any(l.strip() == "include <.clay/clay.scad>" for l in lines):
        sys.exit(f"{path.name}: needs include <.clay/clay.scad>")
    if not any(re.match(r"^holds\s*=\s*\[.*\];", l) for l in lines):
        sys.exit(f"{path.name}: needs a top-level holds = [...]; list")

    params, group, note = {}, None, None
    for raw in lines:
        line = raw.strip()
        if re.match(r"^/\*\s*\[\s*Hidden\s*\]\s*\*/$", line, re.I) or re.match(r"^(module|function)\s", line):
            break
        if g := GROUP.match(line):
            group, note = g[1], None
        elif HEADER.match(line):
            note = None
        elif c := COMMENT.match(line):
            note = c[1].strip()
        elif a := ASSIGN.match(line):
            name, default = a[1], value(a[2].strip())
            if default is not None and not name.startswith("$"):
                if not note:
                    sys.exit(f"{path.name}: parameter {name} has no comment above it")
                params[name] = {"default": default, "description": note, "group": group,
                                **hint(a[3], default)}
            note = None
        else:
            note = None

    if meta.get("hold_motion", "lift") != "lift":
        sys.exit(f"{path.name}: hold_motion can only be lift")
    image = {"image": f"{path.stem}.png"} if (HERE / f"{path.stem}.png").exists() else {}
    optional = {k: meta[k] for k in ("notes", "hold_motion", "laser") if k in meta}
    if "panels" in meta:
        if "laser" not in meta:
            sys.exit(f"{path.name}: panels are laser parts, so it needs // laser:")
        optional["panels"] = panels(path, meta["panels"], params)
    return {"name": path.stem, "title": meta["title"], "description": meta["description"],
            **optional, **image, "params": params}


def panels(path, text, params):
    out = []
    for i, item in enumerate(p.strip() for p in text.split(";")):
        m = PANEL.match(item)
        if not m:
            sys.exit(f"{path.name}: can't read panel {item!r}")
        name, anchor, joint, other, flag = m.groups()
        if (i == 0) != (anchor is None) or (i > 0) != (joint is not None):
            sys.exit(f"{path.name}: the first panel is the root; every other has @anchor and a joint")
        if flag and flag not in params:
            sys.exit(f"{path.name}: panel {name} depends on {flag}, which isn't a parameter")
        out.append({k: v for k, v in {"panel": name, "anchor": anchor, "joint": joint, "to": other,
                                       "if": flag}.items() if v})
    names = {p["panel"] for p in out}
    for p in out:
        if p.get("to") and p["to"] not in names:
            sys.exit(f"{path.name}: panel {p['panel']} joins {p['to']}, which isn't a panel")
    return out


STUB = """clay_self = "";
module clay_anchor(name, at = [0, 0, 0], rot = [0, 0, 0])
  echo(clay_anchor = [name, at, is_num(rot) ? [0, 0, rot] : rot]);
module clay_negative(id) {}
module clay_fixture(id) {}
module clay_object(id) {}
function clay_box(id) = undef;
function clay_clearance(id) = undef;
clay_layer = "all";
_card_sheet = 3;
module clay_cut() if (clay_layer == "cut" || clay_layer == "all") children();
module clay_engrave() if (clay_layer == "engrave" || clay_layer == "all") children();
module clay_score() if (clay_layer == "score" || clay_layer == "all") children();
function clay_sheet() = _card_sheet;
function clay_slot(kind = "press") = _card_sheet + (kind == "slip" ? 0.1 : kind == "free" ? 0.25 : 0);
"""


def openscad(args, cwd):
    p = subprocess.run(["openscad", "--backend=manifold", *args], cwd=cwd, capture_output=True, text=True)
    if p.returncode != 0:
        sys.exit(p.stdout + p.stderr)
    return p.stdout + p.stderr


def image(path):
    """Renders <name>.png from the template's defaults, beside a ghost rail if it hangs on one."""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / ".clay").mkdir()
        (tmp / ".clay" / "clay.scad").write_text(STUB)
        (tmp / path.name).write_text(path.read_text())
        if "laser" in (e := entry(path)):
            (tmp / "picture.scad").write_text(laser_picture(path, e, tmp))
            return picture(path, tmp)
        log = openscad(["-o", "part.stl", "--summary", "all", "--summary-file", "summary.json",
                        path.name], tmp)
        box = json.loads((tmp / "summary.json").read_text())["geometry"]["bounding_box"]
        seat = re.search(r'clay_anchor = \["seat", (\[[^\]]*\]), (\[[^\]]*\])\]', log)
        rail = ""
        if seat:
            at, rot = json.loads(seat[1]), json.loads(seat[2])
            length = box["max"][0] - box["min"][0] + 40
            rail = (f"use <{LIBRARY / 'french_cleat_rail.scad'}>\n"
                    f"%translate({at}) rotate({rot})\n"
                    f"    translate([0, -19.05 / 2, -(88.9 - 19.05)]) french_cleat_rail(length = {length});\n")
        # An imported mesh, so the preview draws no cut faces; Clay's part colour.
        (tmp / "picture.scad").write_text(f'color("#D3C1AC") import("part.stl");\n{rail}')
        picture(path, tmp)


def picture(path, tmp):
    out = HERE / f"{path.stem}.png"
    openscad(["-o", str(out), "--imgsize=600,450", "--autocenter", "--viewall",
              "--camera=0,0,0,60,0,-35,0", "--projection=p", "--colorscheme=Tomorrow",
              "picture.scad"], tmp)
    transparent(out)
    print(out.name)


def laser_picture(path, e, tmp):
    """A laser template as the scene shows it: each panel's cut layer extruded to its material's
    thickness with the engraving burned on top, pinned on the root panel's anchors."""
    material = json.loads(MATERIALS.read_text())["materials"][e["laser"]]
    t = material["thickness"]
    defaults = {k: p["default"] for k, p in e["params"].items()}
    shown = [p for p in e.get("panels") or [{"panel": None}] if not p.get("if") or defaults.get(p["if"])]
    anchors, body = {}, []
    for p in shown:
        name = p["panel"] or "part"
        defines = ["-D", f"_card_sheet={t}"] + (["-D", f'panel="{name}"'] if p["panel"] else [])
        for layer in ("cut", "engrave"):
            run = subprocess.run(["openscad", "--backend=manifold", "-o", f"{name}_{layer}.dxf",
                                  "-D", f'clay_layer="{layer}"', *defines, path.name],
                                 cwd=tmp, capture_output=True, text=True)
            if layer == "cut" and not anchors:
                for a in re.finditer(r'clay_anchor = \["(\w+)", (\[[^\]]*\]), (\[[^\]]*\])\]', run.stderr):
                    anchors[a[1]] = (a[2], a[3])
        at, rot = anchors.get(p.get("anchor"), ("[0, 0, 0]", "[0, 0, 0]"))
        # Panels that interlock flush read as one block in one colour: shade each by the way it faces.
        color = shade(material["color"], {0: 0.94, 1: 0.86, 2: 1.0}[facing(json.loads(rot))])
        engrave = (f'  color("{material["engrave_color"]}") translate([0, 0, {t}]) '
                   f'linear_extrude(0.05) import("{name}_engrave.dxf");\n'
                   if (Path(tmp) / f"{name}_engrave.dxf").exists() else "")
        body.append(f'translate({at}) rotate({rot}) {{\n'
                    f'  color("{color}") linear_extrude({t}) import("{name}_cut.dxf");\n'
                    f'{engrave}}}\n')
    return "".join(body)


def facing(rot):
    """The axis (0 x, 1 y, 2 z) a panel's face points along once OpenSCAD's rotate(rot) turns it."""
    rx, ry, rz = (math.radians(a) for a in rot)
    x, y, z = 0.0, -math.sin(rx), math.cos(rx)
    x, z = x * math.cos(ry) + z * math.sin(ry), -x * math.sin(ry) + z * math.cos(ry)
    x, y = x * math.cos(rz) - y * math.sin(rz), x * math.sin(rz) + y * math.cos(rz)
    return max(range(3), key=lambda i: abs((x, y, z)[i]))


def shade(hex_color, f):
    rgb = [min(255, round(int(hex_color[i:i + 2], 16) * f)) for i in (1, 3, 5)]
    return "#" + "".join(f"{c:02x}" for c in rgb)


def transparent(out):
    """Keys out OpenSCAD's background, so the app's studio backdrop shows through (needs Pillow,
    which the py project has: cd py && uv run python ../priv/templates/build_index.py --images)."""
    try:
        from PIL import Image, ImageChops
    except ImportError:
        return
    img = Image.open(out).convert("RGB")
    bg = Image.new("RGB", img.size, img.getpixel((0, 0)))
    img.putalpha(ImageChops.difference(img, bg).convert("L").point(lambda v: 255 if v >= 4 else 0))
    img.crop(img.getbbox() or (0, 0, *img.size)).save(out)


def main():
    paths = sorted(HERE.glob("*.scad"))
    if "--images" in sys.argv:
        for p in paths:
            image(p)
    entries = [entry(p) for p in paths]
    rank = {n: i for i, n in enumerate(ORDER)}
    entries.sort(key=lambda e: (rank.get(e["name"], len(ORDER)), e["title"]))
    (HERE / "index.json").write_text(json.dumps(entries, indent=2) + "\n")
    print(f"index.json: {len(entries)} templates")


if __name__ == "__main__":
    main()
