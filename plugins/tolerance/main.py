"""Tolerance: a test print that measures the user's fits, and records what they read
off it (docs/PLUGINS.md, kind generate; `record` returns a `fit`, 3.4 and 4.11)."""

import json
import os

import clay_plugin as cp
import coupon

KEYS = ["press", "slip", "free", "hole", "slop"]
RANGES = {"press": (0, 1), "slip": (0, 1), "free": (0, 1), "hole": (-0.3, 0.5), "slop": (0, 1)}
SHORT = {"x1c": "X1C", "a1mini": "A1M"}
UNSET = -1
COLOR = "#f59e0b"  # one colour, so the coupon prints from one spool with no filament changes


def tag(printer: dict, material: str) -> str:
    return f"{SHORT.get(printer['id'], printer['id'].upper())} {material.upper()}"


def layout(nominal: float) -> dict:
    """Where each piece sits (coupon.py's sizes), so they lie side by side on one plate."""
    depth = 11.7 + nominal + 2 * max(coupon.GAPS)
    pegs_y = -(nominal + 6) - 5
    return {
        "pegs_y": pegs_y,
        "hinges": (0, pegs_y - 5 - 10.5),
        "thread_y": depth + 5,
        "bolt": (60, depth + 5 + 10),
    }


def has_bosl2(openscadpath: str) -> bool:
    return any(os.path.isfile(os.path.join(p, "BOSL2", "std.scad")) for p in openscadpath.split(os.pathsep) if p)


def make(req):
    p, ctx = req["params"], req["context"]
    printer, material, nominal = ctx["printer"], p["material"], float(p["nominal"])
    label = tag(printer, material)
    at = layout(nominal)
    warnings = []

    wanted = set(p["pieces"])
    pieces = []
    if "holes" in wanted:
        pieces += [
            ("holes", "tolerance_holes", "Tolerance holes", coupon.holes_scad(nominal, label)),
            ("pegs", "tolerance_pegs", "Tolerance peg", coupon.pegs_scad(nominal, label, at["pegs_y"])),
        ]
    if "hinges" in wanted:
        pieces.append(("hinges", "tolerance_hinges", "Tolerance hinges", coupon.hinges_scad(label, *at["hinges"])))
    if "thread" in wanted and has_bosl2(ctx.get("openscadpath") or ""):
        pieces += [
            ("thread", "tolerance_thread", "Tolerance thread", coupon.thread_scad(label, at["thread_y"])),
            ("bolt", "tolerance_bolt", "Tolerance bolt", coupon.bolt_scad(*at["bolt"])),
        ]
    elif "thread" in wanted:
        warnings.append("No thread sample: the bosl2 library plugin isn't installed, so slop can't be measured yet.")
    if not pieces:
        raise cp.UserError("Nothing to make: the thread sample needs the bosl2 plugin. Ask for holes or hinges.")
    if printer["id"] == "a1mini" and material == "abs":
        warnings.append("The A1 mini has no ABS profile: it is open, and ABS warps without an enclosure.")

    outputs = []
    for name, oid, title, scad in pieces:
        with open(cp.out_path(req, f"{oid}.scad"), "w") as f:
            f.write(scad)
        outputs.append({
            "name": name, "type": "scad", "file": f"{oid}.scad", "id": oid, "label": title,
            "print": {"test": True, "material": material}, "color": COLOR,
        })

    made = {name for name, *_ in pieces}
    parts = [
        f"{nominal:g} mm holes at 0 to 0.40 mm per side, upright and lying down, with a {nominal:g} mm peg" if "holes" in made else None,
        "print-in-place hinges at 0.2, 0.3 and 0.4 mm" if "hinges" in made else None,
        "an M8 thread plate at $slop 0.10, 0.15 and 0.20 with a bolt" if "thread" in made else None,
    ]
    parts = [x for x in parts if x]
    listed = parts[0] if len(parts) == 1 else ", ".join(parts[:-1]) + " and " + parts[-1]
    thread = "thread" in made
    return {
        "summary": (
            f"Made a tolerance coupon for the {printer['title']} in {material.upper()}: {listed}. "
            "Print it, then record what fits."
        ),
        "outputs": outputs,
        "warnings": warnings,
        "data": {"printer": printer["id"], "material": material, "nominal": nominal,
                 "gaps": coupon.GAPS, "hinge_gaps": coupon.HINGE_GAPS,
                 "thread_slops": coupon.THREAD_SLOPS if thread else []},
    }


def dowel_slip(catalog: str, nominal: float):
    """The catalog's slip hole for a steel dowel of the coupon's size, or None."""
    try:
        with open(catalog) as f:
            items = json.load(f)["items"]
    except (OSError, KeyError, ValueError):
        return None
    for item in items:
        if item.get("kind") == "pin" and item.get("d") == nominal:
            return (item.get("features", {}).get("slip") or {}).get("d")
    return None


def readings(p: dict, catalog: str):
    """The fit values the user read off the coupon, a note of how, and warnings."""
    fit = {k: float(p[k]) for k in KEYS if p[k] != UNSET}
    notes, warnings = [], []
    if p["steel"] != UNSET:
        slip_d = dowel_slip(catalog, float(p["nominal"]))
        if slip_d is None:
            raise cp.UserError(f"The catalog has no {p['nominal']:g} mm dowel to work out the hole fit from; give hole instead.")
        hole = round(float(p["nominal"]) + 2 * float(p["steel"]) - slip_d, 3)
        notes.append(f"a steel {p['nominal']:g} mm dowel slides at {coupon.label(p['steel'])}, so hole {hole:+g}")
        fit.setdefault("hole", hole)
    if not fit:
        raise cp.UserError(
            "Nothing to record: give what the coupon showed, e.g. slip (the tightest hole the peg slides into), "
            "press, free (the tightest hinge that turns), slop (the thread that turns by hand) or steel."
        )
    for k, v in fit.items():
        lo, hi = RANGES[k]
        if not lo <= v <= hi:
            raise cp.UserError(f"{k} {v:g} is outside {lo:g} to {hi:g} mm.")
    if "press" in fit and "slip" in fit and fit["press"] > fit["slip"]:
        warnings.append(f"press ({fit['press']:g}) is looser than slip ({fit['slip']:g}); check the readings.")
    if "slip" in fit and "free" in fit and fit["free"] < fit["slip"]:
        warnings.append(f"free ({fit['free']:g}) is tighter than slip ({fit['slip']:g}); a hinge usually needs more.")
    return fit, notes, warnings


def record(req):
    p, ctx = req["params"], req["context"]
    printer, material = ctx["printer"], p["material"]
    fit, notes, warnings = readings(p, ctx["catalog"])
    note = "; ".join(filter(None, notes + [p["note"].strip()]))
    shown = ", ".join(f"{k} {fit[k]:+g}" if k == "hole" else f"{k} {fit[k]:g}" for k in KEYS if k in fit)
    return {
        "summary": f"Recorded the {material.upper()} fit for the {printer['title']}: {shown} mm.",
        "outputs": [],
        "warnings": warnings,
        "fit": {"printer": printer["id"], "material": material, **fit, **({"note": note} if note else {})},
        "data": {"fit": fit, "note": note},
    }


def main(req):
    return make(req) if req["params"]["mode"] == "make" else record(req)


if __name__ == "__main__":
    cp.run(main)
