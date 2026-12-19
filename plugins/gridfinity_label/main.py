"""Gridfinity label: bin labels with gflabel, in two colours (docs/PLUGINS.md, kind generate).

gflabel (BSD-3-Clause, pinned in pyproject.toml) draws the label base and the
text; this file maps Clay's hardware catalog onto gflabel's icons, renders one
mesh per physical label, and returns the raised text as a print_extras colour
volume so the export prints it in a second AMS colour.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import re
from importlib.resources import files

import clay_plugin as cp

STYLES = ("pred", "predbox", "tailorbox", "modern", "cullenect", "plain")
HEADS = {"socket": "socket", "button": "round", "flat": "countersunk", "pan": "pan"}
DRIVES = (("hex key", "hex"), ("phillips", "phillips"), ("pozi", "pozi"), ("torx", "torx"))
SIMPLE = {"nut": "{nut}", "washer": "{washer}", "insert": "{threaded_insert}", "magnet": "{magnet}"}
# Tools that aren't catalog items, by the word the agent passes.
TOOLS = {"hex_key": "{head(hex)}", "torx_key": "{head(torx)}", "phillips": "{head(phillips)}",
         "screwdriver": "{head(slot)}"}
MIN_TEXT_MM = 3.0  # shorter than this, raised text blurs into the label
GAP = 4.0
# A width of 0 means the style's usual one; some styles fit one bin size only.
DEFAULT_WIDTH = {"pred": 1, "predbox": 5, "tailorbox": 5, "modern": 4, "cullenect": 1, "plain": 1}
FIXED_WIDTHS = {"predbox": {4, 5, 6, 7}, "tailorbox": {5}, "modern": {3, 4, 5, 6, 7, 8}}
# The raised text, and its colour volume reaching a little past it, like emboss's.
DEPTH = 0.4


def load_catalog(path):
    with open(path) as f:
        return {i["id"]: i for i in json.load(f)["items"]}


def length_from(text):
    """'M3 x 8', 'M3x8', 'M3×8' -> 8.0, else None."""
    m = re.search(r"[x×]\s*(\d+(?:\.\d+)?)", text or "")
    return float(m.group(1)) if m else None


def fmt(v):
    return f"{v:g}"


def icon_spec(icon, catalog, length):
    """A gflabel fragment for a catalog item id, a tool word, or a raw fragment ('{nut}')."""
    icon = icon.strip()
    if icon.startswith("{"):
        return icon
    if icon in TOOLS:
        return TOOLS[icon]
    item = catalog.get(icon)
    if item is None:
        raise cp.UserError(f"{icon} isn't a hardware catalog id, a tool ({', '.join(TOOLS)}) or a gflabel fragment like {{nut}}.")
    kind = item["kind"]
    if kind in SIMPLE:
        return SIMPLE[kind]
    if kind in ("screw", "wood_screw"):
        head = HEADS.get(item["render"]["params"].get("head"), "pan")
        tool = ((item.get("tool") or {}).get("name") or "").lower()
        drive = next((d for word, d in DRIVES if word in tool), None)
        size = length or item.get("length_default") or 10
        bolt = f"{{bolt({fmt(round(size, 1))}, {head}{', tapping' if kind == 'wood_screw' else ''})}}"
        return (f"{{head({drive})}} " if drive else "") + bolt
    raise cp.UserError(f"{icon} is a {kind}: labels have icons for screws, nuts, washers, inserts and magnets.")


def default_text(icons, catalog, length):
    """The size from the first catalog icon: 'M3x8' for a screw, 'M3' for a nut."""
    for icon in icons:
        item = catalog.get(icon.strip())
        if item:
            size = item.get("size") or item.get("short") or ""
            if item["kind"] in ("screw", "wood_screw"):
                n = length or item.get("length_default")
                inch = next((x["label"] for x in item.get("lengths", []) if abs(x["mm"] - (n or 0)) < 0.05 and "in" in x["label"]), None)
                if inch:
                    return f"{size}×{inch.replace(' in', '"')}"
                return f"{size}×{fmt(round(n, 1))}" if n else size
            if item["kind"] == "magnet":
                return item.get("short", "").replace(" magnet", "")
            return size
    return ""


def spec(entry, catalog):
    """One label: (gflabel text, its icons then its words; the words and what the icon is, for people)."""
    text = entry.get("text") or ""
    length = entry.get("length") or length_from(text)
    icons = entry.get("icons") or []
    text = re.sub(r"(?<=\d)\s*[xX]\s*(?=\d)", "×", text or default_text(icons, catalog, length))
    frags = " ".join(icon_spec(i, catalog, length) for i in icons)
    if not frags and not text:
        raise cp.UserError("A label needs text or icons.")
    item = next((catalog[i.strip()] for i in icons if i.strip() in catalog), None)
    what = ""
    if item:
        what = item["kind"].replace("_", " ") if item["kind"] not in ("screw", "wood_screw") else \
            item.get("short", "").replace(item.get("size", ""), "").strip()
    shown = (text.replace("\n", " ") + (f" {what}" if what else "")).strip()
    return {"icons": frags, "text": text, "shown": shown}


def line(entry, split=False):
    """gflabel's text for one label: icons then words, on one line or (split) two."""
    return (entry["icons"] + ("\n" if split and entry["icons"] and entry["text"] else " ") + entry["text"]).strip()


def width_arg(style, units):
    """gflabel's width: units for the gridfinity bases; a plain label is as wide as a pred one."""
    return f"{fmt(units)}u" if style != "plain" else f"{fmt(units * 42 - 4.2)}mm"


def render(style, specs, units, divisions):
    """One physical label: (body, text) build123d solids, top of the base at z = 0."""
    import pint
    from build123d import BuildPart, BuildSketch, FontStyle, Mode, add, extrude
    from gflabel.cli import base_name_to_subclass
    from gflabel.label import render_divided_label
    from gflabel.options import LabelStyle, RenderOptions
    from gflabel.util import unit_registry

    logging.getLogger("gflabel").setLevel(logging.WARNING)
    base_type = base_name_to_subclass(style)
    width = pint.Quantity(width_arg(style, units))
    args = argparse.Namespace(
        base=style, width=width, height=pint.Quantity(12, unit_registry.mm) if style == "plain" else None,
        label_depth=None, depth=DEPTH, margin=base_type.DEFAULT_MARGIN, font=None, font_size=None,
        font_size_maximum=None, font_style=FontStyle.REGULAR.name.lower(),
        font_path=files("gflabel").joinpath("resources/OpenSans-Regular.ttf"), no_overheight=False,
        column_gap=0.4, version="latest", window_depth=0.8, style=LabelStyle.EMBOSSED, divisions=divisions,
    )
    options = RenderOptions.from_args(args)
    with BuildPart() as part:
        body = base_type(args)
        with BuildSketch(mode=Mode.PRIVATE) as sketch:
            add(render_divided_label(specs, body.area, divisions=divisions, options=options))
        add(body.part)
    text = extrude(sketch.sketch, amount=DEPTH)
    return part.part.fuse(text).clean(), sketch.sketch


def draw(style, group, width, divisions):
    """render() for one physical label's entries. gflabel can fail in OpenCASCADE on some
    icon and text pairs on one line (a tapping bolt beside text), so it tries again with
    the words under the icons. Returns (body, sketch, the gflabel texts used)."""
    for split in (False, True):
        texts = [line(g, split) for g in group] + [""] * (divisions - len(group))
        try:
            return (*render(style, texts, width, divisions), texts)
        except SystemExit as e:  # gflabel exits on what it can't draw, after logging why
            raise cp.UserError(f"gflabel can't make this {style} label: {e.code if isinstance(e.code, str) else 'see the log'}.") from e
        except Exception as e:
            if "Fragment" in type(e).__name__:
                raise cp.UserError(f"gflabel couldn't read {' | '.join(texts)}: {e}") from e
            if split or not any(g["icons"] and g["text"] for g in group):
                raise
            cp.log(f"{' | '.join(texts)} failed on one line ({type(e).__name__}: {e}); trying two lines")


def paint_volume(sketch):
    """The text's colour volume: the letters from just under the base's top to just over their own."""
    from build123d import Plane, extrude

    return extrude(Plane.XY.offset(-0.05) * sketch, amount=DEPTH + 0.1)


def open_edges(path):
    """Edges of a binary STL not shared by an even number of faces, after welding
    vertices within 1e-5 mm: the host's own test for closed (docs/PLUGINS.md 4.3)."""
    import numpy as np

    with open(path, "rb") as f:
        data = f.read()
    n = int.from_bytes(data[80:84], "little")
    rec = np.frombuffer(data, dtype=np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]), count=n, offset=84)
    verts = np.round(rec["v"].reshape(-1, 3).astype(float) / 1e-5).astype(np.int64)
    _, ids = np.unique(verts, axis=0, return_inverse=True)
    tris = ids.reshape(-1, 3)
    edges = np.sort(np.concatenate([tris[:, [0, 1]], tris[:, [1, 2]], tris[:, [2, 0]]]), axis=1)
    _, counts = np.unique(edges, axis=0, return_counts=True)
    return int((counts % 2).sum())


def export(shape, path, lift):
    from build123d import Pos, export_stl

    export_stl(Pos(0, 0, lift) * shape, path, tolerance=0.01, angular_tolerance=0.2)


def picture(req, outputs, p, two):
    """labels.png: the labels from above in their two colours, drawn by OpenSCAD, which the
    host's preview can't show (it draws a part in one colour). False when OpenSCAD fails."""
    import subprocess

    rows = []
    for o in outputs:
        t = o["transform"]["translate"]
        body = cp.out_path(req, o["file"])
        rows.append(f'translate({t}) {{ color({json.dumps(p["base_color"], ensure_ascii=False)}) import({json.dumps(body, ensure_ascii=False)});')
        vol = o.get("extras", {}).get("print_extras", {}).get("paint", [{}])[0].get("volume")
        if two and vol:
            volume = os.path.join(req["project"]["dir"], vol)
            rows.append(f'  color({json.dumps(p["text_color"], ensure_ascii=False)}) translate([0, 0, 0.01]) import({json.dumps(volume, ensure_ascii=False)});')
        rows.append("}")
    scad = os.path.join(req["work_dir"], "labels.scad")
    with open(scad, "w") as f:
        f.write("\n".join(rows) + "\n")
    exe = req["context"].get("openscad") or "openscad"
    proc = subprocess.run([exe, "-o", cp.out_path(req, "labels.png"), "--imgsize=1000,1000", "--viewall", "--autocenter",
                           "--projection=ortho", "--camera=0,0,0,0,0,0,0", "--colorscheme=Tomorrow", scad],
                          capture_output=True, text=True, timeout=120)
    if proc.returncode != 0 or not os.path.exists(cp.out_path(req, "labels.png")):
        cp.log(f"labels.png failed: {proc.stderr[-500:]}")
        return False
    return True


def main(req):
    p = req["params"]
    catalog = load_catalog(req["context"]["catalog"])
    entries = p["labels"]
    divisions = p["divisions"]
    width = p["width"] or DEFAULT_WIDTH[p["style"]]
    if p["style"] in FIXED_WIDTHS and width not in FIXED_WIDTHS[p["style"]]:
        raise cp.UserError(f"{p['style']} labels come in {', '.join(fmt(w) for w in sorted(FIXED_WIDTHS[p['style']]))} "
                           f"units wide (the bin they fit), not {fmt(width)}.")
    specs = [spec(e, catalog) for e in entries]
    groups = [specs[i:i + divisions] for i in range(0, len(specs), divisions)]

    outputs, data, warnings, y = [], [], [], 0.0
    two = bool(p["two_color"])
    for k, group in enumerate(groups, 1):
        cp.progress(f"Label {k} of {len(groups)}", 0.1 + 0.8 * (k - 1) / len(groups))
        shown = [g["shown"] for g in group]
        body, sketch, texts = draw(p["style"], group, width, divisions)
        tall = sketch.bounding_box().size.Y
        if tall < MIN_TEXT_MM:
            warnings.append(f"Label {k}'s text shrank to {tall:.1f} mm tall to fit, too small to read or print: "
                            "shorten it, split it over lines with \\n, or use a wider label.")
        box = body.bounding_box()
        lift = -box.min.Z
        name = f"label_{k}"
        export(body, cp.out_path(req, f"{name}.stl"), lift)
        size = [round(box.size.X, 2), round(box.size.Y, 2), round(box.size.Z, 2)]
        out = {"name": "label", "type": "mesh", "file": f"{name}.stl", "id": name,
               "label": "Label " + " / ".join(shown),
               "color": p["base_color"], "print": {"rotate": [0, 0, 0]},
               "transform": {"translate": [0, round(y - box.max.Y, 3), 0], "rotate": [0, 0, 0]}}
        vol = f"{name}_text.stl"
        if two:
            export(paint_volume(sketch), cp.out_path(req, vol), lift)
            if open_edges(cp.out_path(req, vol)):
                os.remove(cp.out_path(req, vol))
                warnings.append(f"{name}'s text didn't make a closed colour volume, so it prints as raised text "
                                "in the label's colour.")
        if two and os.path.exists(cp.out_path(req, vol)):
            rel = os.path.relpath(cp.out_path(req, vol), req["project"]["dir"])
            out["extras"] = {"print_extras": {
                "paint": [{"color": p["text_color"], "material": "pla", "volume": rel}],
                "filaments": [{"color": p["text_color"], "material": "pla"}],
            }}
        outputs.append(out)
        data.append({"id": name, "says": shown, "gflabel": texts, "size_mm": size})
        y -= box.size.Y + GAP

    cp.progress("Drawing the labels", 0.95)
    if picture(req, outputs, p, two):
        outputs.append({"name": "picture", "type": "image", "file": "labels.png"})
    first = data[0]["size_mm"]
    colours = " in two colours" if two else " with raised text"
    summary = (f"{len(groups)} {p['style']} label{'s' if len(groups) > 1 else ''}, "
               f"{fmt(first[0])} x {fmt(first[1])} mm each,{colours}: "
               + "; ".join(" / ".join(d["says"]) for d in data) + ".")
    return {"summary": summary, "outputs": outputs, "warnings": warnings,
            "preview": {"views": [{"title": "Labels", "azimuth": -90, "elevation": 50}]},
            "data": {"labels": data, "style": p["style"], "width_u": width}}


if __name__ == "__main__":
    cp.run(main)
