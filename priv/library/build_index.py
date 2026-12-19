"""Writes index.json from the library's .scad files.

Each <name>.scad starts with `// title:`, `// role:` and `// description:` lines,
and optionally `// notes:`, and defines `module <name>(` with one numeric
parameter per line, each with a comment line above it. The description is one
sentence the user reads in the phone's library; notes are for the agent (pose,
anchors, what was measured). Run from anywhere: python3 priv/library/build_index.py

    cd py && uv run python ../priv/library/build_index.py --images

renders each model's picture for the Add sheet instead, into
priv/static/images/library/<name>.png: raw clay on a transparent background
(the background is keyed out with Pillow, which the py project has), so the
app's studio backdrop shows through in light and dark.
"""

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROLES = ("fixture", "context")
HEADER = re.compile(r"^// (title|role|description|notes): (.+)$")
PARAM = re.compile(r"^\s*([a-z_][a-z0-9_]*)\s*=\s*(-?[0-9.]+)\s*,?\s*$")
COMMENT = re.compile(r"^\s*//\s?(.*)$")


def entry(path):
    name = path.stem
    lines = path.read_text().splitlines()
    meta = {m[1]: m[2].strip() for m in map(HEADER.match, lines) if m}
    start = next((i for i, l in enumerate(lines) if l.startswith(f"module {name}(")), None)
    if start is None:
        sys.exit(f"{path.name}: no `module {name}(`")
    if meta.get("role") not in ROLES or "title" not in meta or "description" not in meta:
        sys.exit(f"{path.name}: needs // title:, // role: ({'|'.join(ROLES)}) and // description:")

    params, notes = {}, []
    for line in lines[start + 1 :]:
        if line.startswith(")"):
            break
        if c := COMMENT.match(line):
            notes.append(c[1].strip())
        elif p := PARAM.match(line):
            if not notes:
                sys.exit(f"{path.name}: parameter {p[1]} has no comment above it")
            value = float(p[2])
            params[p[1]] = {"default": int(value) if value.is_integer() and "." not in p[2] else value,
                            "description": " ".join(notes)}
            notes = []
        elif line.strip():
            sys.exit(f"{path.name}: can't read parameter line: {line.strip()}")

    notes = {"notes": meta["notes"]} if "notes" in meta else {}
    return {"name": name, "title": meta["title"], "role": meta["role"],
            "description": meta["description"], **notes, "params": params}


PICTURES = HERE.parent / "static" / "images" / "library"
# Kiln's raw clay (DESIGN.md 3.1) on OpenSCAD's Tomorrow background, which is keyed out.
CLAY = "#D3C1AC"


def picture(path):
    """Renders <name>.png from the model's defaults, three-quarter view, transparent."""
    PICTURES.mkdir(parents=True, exist_ok=True)
    out = PICTURES / f"{path.stem}.png"
    with tempfile.TemporaryDirectory() as tmp:
        scad = Path(tmp) / "picture.scad"
        scad.write_text(f'use <{path}>\ncolor("{CLAY}") {path.stem}();\n')
        p = subprocess.run(["openscad", "--backend=manifold", "-o", str(out), "--imgsize=600,450",
                            "--autocenter", "--viewall", "--camera=0,0,0,60,0,-35,0",
                            "--projection=p", "--colorscheme=Tomorrow", str(scad)],
                           capture_output=True, text=True)
        if p.returncode != 0:
            sys.exit(p.stdout + p.stderr)
    try:
        from PIL import Image, ImageChops
    except ImportError:
        print(f"{out.name} (opaque: run under the py project for a transparent one)")
        return
    img = Image.open(out).convert("RGB")
    bg = Image.new("RGB", img.size, img.getpixel((0, 0)))
    img.putalpha(ImageChops.difference(img, bg).convert("L").point(lambda v: 255 if v >= 4 else 0))
    img.crop(img.getbbox() or (0, 0, *img.size)).save(out)
    print(out.name)


def main():
    if "--images" in sys.argv:
        for p in sorted(HERE.glob("*.scad")):
            picture(p)
        return
    entries = [entry(p) for p in sorted(HERE.glob("*.scad"))]
    entries.sort(key=lambda e: (ROLES.index(e["role"]), e["title"]))
    (HERE / "index.json").write_text(json.dumps(entries, indent=2) + "\n")
    print(f"index.json: {len(entries)} models")


if __name__ == "__main__":
    main()
