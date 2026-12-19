"""Gridfinity baseplate: a drawer's baseplate in tiles that fit the printer (docs/PLUGINS.md, kind generate).

GridFlock (plugins/gridfinity/lib/gridflock) plans the tiles and draws them with
puzzle tabs; kennetek's gridfinity-rebuilt draws weighted tiles. This file only
does the drawer arithmetic, asks GridFlock for its plan, and writes one .scad
per tile, so each tile stays an editable OpenSCAD part.
"""

import json
import math
import os
import re
import subprocess

import clay_plugin as cp

CELL = 42.0
# A strip of padding narrower than this can't be printed as its own part: it
# becomes clearance instead.
MIN_STRIP = 5.0
N, E, S, W = range(4)

# One colour for every tile, so the export prints them from one AMS slot.
COLOR = "#64748b"
MAGNET = {"item": "magnet_6x2", "title": "6 x 2 mm disc magnets", "per_cell": 4}
SCREW = {"item": "m3_flat", "length": 10, "title": "M3 x 10 flat head screws (or #6 x 1/2 in flat head wood screws)"}


def grid(drawer, clearance):
    """Whole cells in the drawer less the clearance, and the padding left over per axis."""
    plate = [d - clearance for d in drawer]
    units = [int(math.floor(p / CELL + 1e-9)) for p in plate]
    padding = [round(p - u * CELL, 3) for p, u in zip(plate, units)]
    return plate, units, padding


def side_padding(padding, align):
    """Padding per side [N, E, S, W]: split evenly (center), or all of it at the back and right (corner)."""
    px, py = padding
    if align == "corner":
        return [py, px, 0.0, 0.0]
    return [py / 2, px / 2, py / 2, px / 2]


def gridflock_settings(p, plate, bed, padding):
    """GridFlock's variables for these params, as name -> value. `edge_adjust`
    turns padding too thin to print as a strip into clearance."""
    style = p["style"]
    magnets = bool(p["magnets"]) or style == "magnets"
    pads = side_padding(padding, p["padding"])
    adjust = [0.0, 0.0, 0.0, 0.0]
    if p["spacers"] == "separate":
        adjust = [-x if 0 < x < MIN_STRIP else 0.0 for x in pads]
    s = {
        "plate_size": plate,
        "bed_size": bed,
        "filler_x": 0,
        "filler_y": 0,
        "alignment": [0, 0] if p["padding"] == "corner" else [0.5, 0.5],
        "edge_adjust": adjust,
        "separate_edge_padding": p["spacers"] == "separate",
        "connector_intersection_puzzle": p["connectors"] == "puzzle",
        "intersection_puzzle_fit": p["puzzle_fit"],
        "magnets": magnets,
        # GridFlock's tile numbers are cut 0.5 mm into the bottom; Clay's export reads
        # the digits' ceilings as overhangs and turns on supports for them.
        "numbering": False,
    }
    if style == "screws":
        s.update({
            "vertical_screw_diameter": 3.6,
            "vertical_screw_countersink_top": [7.0, 2.1],
            "vertical_screw_plate_corners": True,
            "vertical_screw_segment_corners": True,
        })
    return s


def scad_value(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (list, tuple)):
        return "[" + ", ".join(scad_value(x) for x in v) + "]"
    if isinstance(v, float):
        return f"{v:g}" if v != int(v) else str(int(v))
    if isinstance(v, str):
        return json.dumps(v)
    return str(v)


def parse_echo(text):
    """GridFlock's `clay_plan` echo as segments: dicts of col, row, centre, size, padding, cells, number."""
    m = re.search(r"ECHO: clay_plan = (\[.*\]), clay_height = ([0-9.eE+-]+)", text)
    if not m:
        raise RuntimeError(f"GridFlock printed no plan:\n{text[-2000:]}")
    segments = []
    for (col, row), centre, size, pad, cells, number in json.loads(m.group(1)):
        segments.append({"col": col, "row": row, "centre": centre, "size": size, "padding": pad,
                         "cells": cells, "number": number + 1})
    return segments, float(m.group(2))


def openscad(req, scad, work, name):
    path = os.path.join(work, name)
    with open(path, "w") as f:
        f.write(scad)
    # The gridfinity library plugin ships GridFlock; it is looked up beside this
    # plugin too, so planning works even before Clay has registered it.
    lib = os.path.join(os.path.dirname(req["plugin"]["dir"]), "gridfinity", "lib")
    paths = [os.environ.get("OPENSCADPATH"), req["context"].get("openscadpath"), lib]
    env = {**os.environ, "OPENSCADPATH": os.pathsep.join(p for p in paths if p)}
    exe = req["context"].get("openscad") or "openscad"
    proc = subprocess.run([exe, "--export-format=echo", "-o", "-", path], capture_output=True, text=True,
                          cwd=work, env=env, timeout=120)
    return proc.stdout + proc.stderr


def plan(req, settings):
    lines = ["include <gridflock/gridflock.scad>"]
    lines += [f"{k} = {scad_value(v)};" for k, v in settings.items()]
    lines += ["_segment_gap = 0;", "clay_echo_plan = true;", "clay_segment = [-2, -2];"]
    return parse_echo(openscad(req, "\n".join(lines) + "\n", req["work_dir"], "plan.scad"))


def kennetek_height(req, magnets):
    """The weighted baseplate's height, from kennetek's own numbers."""
    scad = "\n".join([
        "include <gridfinity-rebuilt-openscad/src/core/standard.scad>",
        "include <gridfinity-rebuilt-openscad/src/core/gridfinity-baseplate.scad>",
        "use <gridfinity-rebuilt-openscad/src/core/gridfinity-rebuilt-utility.scad>",
        "use <gridfinity-rebuilt-openscad/gridfinity-rebuilt-baseplate.scad>",
        f"echo(clay_height = calculate_offset(1, {scad_value(bool(magnets))}, 0) + BASEPLATE_HEIGHT);",
    ])
    out = openscad(req, scad + "\n", req["work_dir"], "height.scad")
    m = re.search(r"clay_height = ([0-9.eE+-]+)", out)
    if not m:
        raise RuntimeError(f"kennetek printed no height:\n{out[-2000:]}")
    return float(m.group(1))


def name_tiles(segments):
    """Ids and labels: real tiles are r<row>c<col> from the front left, spacer strips are numbered."""
    real_cols = sorted({s["col"] for s in segments if s["cells"][0] > 0})
    tiles, k = [], 0
    for s in sorted(segments, key=lambda s: (s["col"], s["row"])):
        cx, cy = s["cells"]
        if cx > 0 and cy > 0:
            c = real_cols.index(s["col"]) + 1
            r = 1 + sum(1 for o in segments if o["col"] == s["col"] and o["row"] < s["row"] and o["cells"][1] > 0)
            name = f"r{r}c{c}"
            label = f"Baseplate {name} ({cx} x {cy})"
        else:
            k += 1
            name = f"spacer_{k}"
            label = f"Baseplate spacer {k}"
        tiles.append({**s, "id": f"baseplate_{name}", "name": name, "label": label, "spacer": not (cx > 0 and cy > 0)})
    return tiles


def neighbours(tiles, tol=0.01):
    """Pairs of tiles sharing a seam at least one cell long, where puzzle tabs join them."""
    pairs = []
    for i, a in enumerate(tiles):
        for b in tiles[i + 1:]:
            for ax in (0, 1):
                other = 1 - ax
                lo_a, hi_a = a["centre"][ax] - a["size"][ax] / 2, a["centre"][ax] + a["size"][ax] / 2
                lo_b, hi_b = b["centre"][ax] - b["size"][ax] / 2, b["centre"][ax] + b["size"][ax] / 2
                if abs(hi_a - lo_b) > tol and abs(hi_b - lo_a) > tol:
                    continue
                o_lo = max(a["centre"][other] - a["size"][other] / 2, b["centre"][other] - b["size"][other] / 2)
                o_hi = min(a["centre"][other] + a["size"][other] / 2, b["centre"][other] + b["size"][other] / 2)
                spacer = a["spacer"] or b["spacer"]
                if o_hi - o_lo >= (min(a["size"][other], b["size"][other]) - tol if spacer else CELL - tol):
                    pairs.append((a, b))
    return pairs


def screw_holes(tiles, units):
    """The intersections GridFlock drills with plate and segment corners on: its
    is_corner and is_edge rules, one cell in from each corner."""
    def edge(i, bound, inset=0):
        last = math.ceil(bound - 0.25) - inset
        return (i == inset and i <= last) or (i == last and i >= inset)

    def corner(i, bounds):
        return edge(i[0], bounds[0], 1) and edge(i[1], bounds[1], 1)

    holes = set()
    for t in tiles:
        n = t["cells"]
        first = [sum({o["col"]: o["cells"][0] for o in tiles if o["col"] < t["col"]}.values()),
                 sum(o["cells"][1] for o in tiles if o["col"] == t["col"] and o["row"] < t["row"])]
        for ix in range(n[0] + 1):
            for iy in range(n[1] + 1):
                g = (ix + first[0], iy + first[1])
                if corner(g, units):
                    holes.add(g)
                elif not (edge(g[0], units[0]) or edge(g[1], units[1])) and corner((ix, iy), n):
                    holes.add(g)
    return holes


def rests(tile, tiles, connectors, clearance):
    """How a tile is held: it lies in the drawer. Its puzzle tabs lock it to its
    neighbours sideways, which the purpose says; the mechanics check can't verify
    tabs this small as a press fit (they are modelled with 0.15 to 0.25 mm play
    and print tight), so they aren't press joints."""
    i = tiles.index(tile)
    held = f"{tile['id']} lies in the drawer, {mm(clearance / 2)} mm clear of its walls"
    if connectors == "puzzle":
        near = [b["id"] for a, b in neighbours(tiles) if a is tile] + [a["id"] for a, b in neighbours(tiles) if b is tile]
        if near:
            held += f"; GridFlock puzzle tabs lock it to {', '.join(sorted(near))} (tap them home with a mallet)"
    return {"id": f"rests_{tile['name']}", "type": "rests", "a": f"@tile_{i + 1}", "b": "@drawer",
            "removable": False, "purpose": held + "."}


HEADER = """// title: {title}
// description: {description}
// notes: Made by the gridfinity_baseplate plugin from GridFlock and gridfinity-rebuilt-openscad (both MIT, in plugins/gridfinity). The frame is the tile's centre with its bottom on z = 0; the scene places it where it sits in the drawer. Each tile is its own file: change the whole baseplate with another plugin_run, not here. Prints flat as modelled with no supports.
"""


def gridflock_tile(tile, settings, meta):
    visible, hidden = [], []
    if settings["connector_intersection_puzzle"]:
        visible += ["/* [Puzzle tabs] */",
                    "// How tight the puzzle tabs fit: 0 is loose, 1 is tight (tap them home with a mallet)",
                    f"intersection_puzzle_fit = {scad_value(settings['intersection_puzzle_fit'])}; // [0:0.1:1]"]
    if settings["magnets"]:
        visible += ["/* [Magnets] */",
                    "// Pocket diameter for the 6 x 2 mm magnets, pressed in from the side",
                    "magnet_diameter = 5.9; // [5.6:0.05:6.4]",
                    "// Pocket height",
                    "magnet_height = 2.25; // [1.8:0.05:3]"]
    for k, v in settings.items():
        if k == "intersection_puzzle_fit" and settings["connector_intersection_puzzle"]:
            continue
        hidden.append(f"{k} = {scad_value(v)};")
    hidden.append(f"clay_segment = [{tile['col']}, {tile['row']}];")
    return "\n".join([HEADER.format(**meta).rstrip(), "", "include <gridflock/gridflock.scad>", "",
                      *visible, "", "/* [Hidden] */", *hidden]) + "\n"


def kennetek_tile(tile, magnets, meta):
    pad = tile["padding"]
    total = [pad[E] + pad[W], pad[N] + pad[S]]
    fit = [(pad[E] - pad[W]) / total[0] if total[0] else 0, (pad[N] - pad[S]) / total[1] if total[1] else 0]
    shift = [(pad[W] - pad[E]) / 2, (pad[S] - pad[N]) / 2, 0]
    return "\n".join([
        HEADER.format(**meta).rstrip(), "",
        "include <gridfinity-rebuilt-openscad/src/core/standard.scad>",
        "use <gridfinity-rebuilt-openscad/gridfinity-rebuilt-baseplate.scad>",
        "use <gridfinity-rebuilt-openscad/src/core/gridfinity-rebuilt-holes.scad>", "",
        "/* [Magnets] */",
        "// Holes for 6 x 2 mm magnets in each cell",
        f"enable_magnet = {scad_value(bool(magnets))};",
        "// Crush ribs hold the magnets without glue",
        "crush_ribs = true;", "",
        "/* [Hidden] */",
        "$fa = 8;", "$fs = 0.25;",
        f"cells = {scad_value(tile['cells'])};",
        f"size = {scad_value(tile['size'])};",
        f"fit = {scad_value([round(f, 4) for f in fit])};",
        "hole_options = bundle_hole_options(refined_hole=false, magnet_hole=enable_magnet, screw_hole=false,"
        " crush_ribs=crush_ribs, chamfer=true, supportless=false);",
        "",
        "// style 1 is kennetek's weighted plate; the shift centres the tile, padding included.",
        f"translate({scad_value([round(x, 4) for x in shift])}) gridfinityBaseplate(cells, 42, size, 1, hole_options, 0, fit);",
    ]) + "\n"


def drawer_scad(drawer, depth):
    """The drawer as context: its floor and the bottom of its walls, low so they don't hide
    the tiles in pictures."""
    w, d = drawer
    deep = f" It is {depth:g} mm deep; the walls are drawn 8 mm tall." if depth else ""
    return f"""// title: Drawer
// description: The inside of the {w:g} x {d:g} mm drawer the baseplate lies in, for checks and pictures; never printed.{deep}

/* [Hidden] */
inside = {scad_value([w, d])};
height = 8;
wall = 3;

translate([0, 0, -wall]) difference() {{
    translate([-inside.x / 2 - wall, -inside.y / 2 - wall, 0]) cube([inside.x + 2 * wall, inside.y + 2 * wall, height + wall]);
    translate([-inside.x / 2, -inside.y / 2, wall]) cube([inside.x, inside.y, height + 1]);
}}
"""


def mm(v):
    return f"{v:g}"


def padding_text(pads):
    """'16.5 mm padding left and right and 1 mm front and back', '33 mm padding on the right and 2 mm at the back'."""
    def axis(lo, hi, both, low, high):
        if lo == hi:
            return [f"{mm(lo)} mm {both}"] if lo else []
        return [f"{mm(v)} mm {where}" for v, where in ((lo, low), (hi, high)) if v]

    parts = axis(pads[W], pads[E], "left and right", "on the left", "on the right") + \
        axis(pads[S], pads[N], "front and back", "at the front", "at the back")
    if not parts:
        return "no padding"
    return " and ".join([parts[0].replace(" mm ", " mm padding ", 1)] + parts[1:])


def main(req):
    p = req["params"]
    printer = req["context"]["printer"]
    drawer = [float(v) for v in p["drawer"]]
    clearance = p["clearance"]
    plate, units, padding = grid(drawer, clearance)
    if min(units) < 1:
        raise cp.UserError(
            f"A {mm(drawer[0])} x {mm(drawer[1])} mm drawer is too small for one 42 mm gridfinity cell "
            f"with {mm(clearance)} mm clearance.")

    weighted = p["style"] == "weighted"
    warnings = []
    connectors = "none" if weighted else p["connectors"]
    if weighted and p["connectors"] == "puzzle":
        warnings.append("Weighted tiles come from kennetek's generator, which has no puzzle tabs: "
                        "the tiles butt together and the drawer's walls hold them.")
    settings = gridflock_settings({**p, "connectors": connectors}, plate, printer["usable"][:2], padding)

    cp.progress("Planning tiles", 0.2)
    segments, height = plan(req, settings)
    if weighted:
        height = kennetek_height(req, p["magnets"])
    tiles = name_tiles(segments)

    pads = side_padding(padding, p["padding"])
    folded = [pads[i] for i in range(4) if settings["edge_adjust"][i] < 0]
    if folded:
        warnings.append(f"The {mm(folded[0])} mm padding strips were too thin to print on their own, "
                        "so they are left as clearance instead.")
        pads = [x + a for x, a in zip(pads, settings["edge_adjust"])]

    total = f"{units[0]} x {units[1]}"
    cp.progress("Writing tiles", 0.6)
    outputs = []
    for t in tiles:
        cx, cy = t["cells"]
        meta = {
            "title": f"Gridfinity baseplate {t['name']}" if not t["spacer"] else t["label"],
            "description": (f"Tile {t['name']} ({cx} x {cy} cells, {mm(t['size'][0])} x {mm(t['size'][1])} mm) "
                            f"of a {total} gridfinity baseplate for a "
                            f"{mm(drawer[0])} x {mm(drawer[1])} mm drawer, sized for the {printer['title']}.")
            if not t["spacer"] else
            f"A {mm(t['size'][0])} x {mm(t['size'][1])} mm padding strip of the gridfinity baseplate.",
        }
        scad = kennetek_tile(t, p["magnets"], meta) if weighted else gridflock_tile(t, settings, meta)
        file = f"{t['id']}.scad"
        with open(cp.out_path(req, file), "w") as f:
            f.write(scad)
        outputs.append({
            "name": "tile", "type": "scad", "file": file, "id": t["id"], "label": t["label"],
            "transform": {"translate": [round(t["centre"][0], 3), round(t["centre"][1], 3), 0], "rotate": [0, 0, 0]},
            "color": COLOR, "print": {"rotate": [0, 0, 0]},
        })

    with open(cp.out_path(req, "drawer.scad"), "w") as f:
        f.write(drawer_scad(drawer, p["drawer_height"]))
    outputs.append({"name": "drawer", "type": "scad", "file": "drawer.scad", "id": "drawer",
                    "label": f"Drawer {mm(drawer[0])} x {mm(drawer[1])}", "role": "context"})

    joints = [rests(t, tiles, connectors, clearance) for t in sorted(tiles, key=lambda t: t["number"])]

    real = [t for t in tiles if not t["spacer"]]
    largest = max(tiles, key=lambda t: t["size"][0] * t["size"][1])
    tabs = {"puzzle": ", joined by GridFlock puzzle tabs", "none": " that butt together"}[connectors]
    strips = f" and {len(tiles) - len(real)} spacer strips" if len(tiles) > len(real) else ""
    pieces = (f"in one piece that fits the {printer['title']}" if len(tiles) == 1 else
              f"in {len(real)} tiles{strips} that fit the {printer['title']} "
              f"(largest {mm(largest['size'][0])} x {mm(largest['size'][1])} mm){tabs}")
    summary = (f"Gridfinity baseplate for a {mm(drawer[0])} x {mm(drawer[1])} mm drawer: {total} units "
               f"({mm(units[0] * CELL)} x {mm(units[1] * CELL)} mm) with {padding_text(pads)}, {pieces}.")

    magnets = bool(p["magnets"]) or p["style"] == "magnets"
    cells = units[0] * units[1]
    buy = []
    if magnets:
        buy.append({"item": MAGNET["item"], "count": cells * MAGNET["per_cell"], "title": MAGNET["title"],
                    "note": "pressed into the pockets from the side; the magnet jig in plugins/gridfinity/lib/gridflock/mag_insert_jig.scad helps"
                    if not weighted else "pressed into the crush-rib holes from the top"})
        summary += f" Buy {cells * MAGNET['per_cell']} {MAGNET['title']}."
    if p["style"] == "screws":
        n = len(screw_holes(tiles, units))
        buy.append({"item": SCREW["item"], "length": SCREW["length"], "count": n, "title": SCREW["title"]})
        summary += f" {n} countersunk screw holes hold it to the drawer floor."
    if p["drawer_height"]:
        bins = math.floor((p["drawer_height"] - height - 4.4 - 1) / 7)
        summary += f" Bins up to {bins} units tall fit under the drawer above." if bins >= 2 else ""
        if bins < 2:
            warnings.append(f"Only {mm(p['drawer_height'] - height)} mm is left above the baseplate: even a 2 unit bin won't fit.")

    layout = [{"id": t["id"], "cells": t["cells"], "size_mm": t["size"], "centre_mm": t["centre"],
               "padding_mm": dict(zip("NESW", t["padding"])), "number": t["number"]} for t in tiles]
    return {
        "summary": summary,
        "outputs": outputs,
        "warnings": warnings,
        "place": {"joints": joints},
        "preview": {"explode": 0.08},
        "data": {"units": units, "grid_mm": [units[0] * CELL, units[1] * CELL], "padding_mm": dict(zip("NESW", pads)),
                 "plate_mm": plate, "height_mm": round(height, 2), "printer": printer["id"],
                 "generator": "kennetek weighted" if weighted else "GridFlock", "tiles": layout, "buy": buy},
    }


if __name__ == "__main__":
    cp.run(main)
