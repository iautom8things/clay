"""Curve split: cut a piece off a part along a seam on its surface, with a tapered plug and
socket so it glues back one way (docs/PLUGINS.md 8.1, kind split).

The geometry is clay_py.curve_split, the same code the panel's preview runs, so the cut matches
what Generating showed. This file adds what a run needs on top: the printing orientation, the
outputs, the glue joint and the plan picture.
"""

from __future__ import annotations

import contextlib
import math
from concurrent.futures import ThreadPoolExecutor

import clay_plugin as cp
import picture
from clay_py import curve_split as cs
from clay_py import cut_connectors as cc
from clay_py import cut_candidate
from clay_py import orient
from clay_py import paint_transfer
from clay_py import plug as pl
from clay_py.events import UserError

CUT_DOWN = 3000.0  # a cut face toward the bed: the plug stands on its tip, or the socket prints mouth down
CUT_DOWN_COS = math.cos(math.radians(60))
SAME_DOWN = math.cos(math.radians(5))
SCORE_FACES = 20000  # orientations are scored on a copy simplified to this; overhang areas barely move
WORDS = ["no", "one", "two", "three", "four", "five", "six", "seven", "eight"]


def main(req):
    cut_candidate.request_deadline(req)
    obj, raw, ctx = req["inputs"]["object"], req["params"], req["context"]
    oid = obj["id"]
    name = obj.get("name") or oid
    printer = ctx["printer"]
    short = printer["title"].replace("Bambu Lab ", "")

    with clay_errors():
        kind = cc.choice(raw)
        cc.require_plan(kind, req.get("mode"))
        budget = cc.Budget() if kind in ("snap", "press") else None
        context = cc.load_context(req) if kind in ("snap", "press") else None
        normalized = {**raw, "fill": "planar"} if kind in ("snap", "press", "none") else raw
        p = cs.params(normalized, ctx["fit"])
        if p["fill"] == "bulge":
            pl.check_tolerance(p["gap"])
        plan = cs.Plan(obj["stl"], p, name).build(lambda stage, f: cp.progress(STAGES[stage], 0.05 + 0.45 * f))
        cp.progress("Cutting: building parts", 0.55)
        rest, piece, report = cs.cut(plan)
        development = None
        if kind in ("snap", "press"):
            surfaces = [cc.CapSurface(cap.points[cap.triangles], plan.caps.d, index=i)
                        for i, cap in enumerate(plan.caps.caps)]
            development = cc.develop(plan.caps.solid.manifold,
                                     [plan.pieces.rest.manifold, plan.pieces.piece.manifold], surfaces, kind,
                                     allow_exterior_changes=raw.get("allow_exterior_changes", False), context=context, budget=budget,
                                     original_meshes=[{"vertices": part.vertices.tolist(), "faces": part.faces.tolist()}
                                                      for part in (plan.pieces.rest, plan.pieces.piece)])
            rest, piece = map(cc.printable_mesh, development.hosts)
    cp.log(f"seconds: {plan.seconds}")

    while True:
        cp.progress("Orienting pieces", 0.75)
        d = plan.caps.d
        rot0 = (obj.get("print") or {}).get("rotate")
        # The rest's cut faces look along +d, the piece's along -d. Both are scored at once: most
        # of the scoring is numpy and hashing, which release the GIL. Simplifying isn't safe in
        # threads (fast_simplification's results change), so it comes first.
        lights = [orient.simplified(m, SCORE_FACES) for m in (rest, piece)]
        with ThreadPoolExecutor(2) as pool:
            poses = list(pool.map(lambda light, out: orientation(light, out, printer, rot0), lights, (d, -d)))

        cp.progress("Writing pieces", 0.85)
        ids = [oid, f"{oid}_2"]
        warnings = list(dict.fromkeys(plan.warnings + report["warnings"]))
        outputs, sizes, exported_pieces = [], [], []
        for i, (mesh, (rotate, fits)) in enumerate(zip((rest, piece), poses)):
            file = f"piece_{i + 1}.stl"
            stl_out = cp.out_path(req, file)
            mesh.export(stl_out)
            size = mesh.extents
            sizes.append(size)
            out = {"name": "piece", "type": "mesh", "file": file}
            if i:
                out["id"] = ids[1]
            if rotate is not None:
                out["print"] = {"rotate": rotate}
            if not fits:
                warnings.append(f"Piece {i + 1} ({size_text(size)} mm) doesn't fit the {short}: split it to fit first.")
            outputs.append(out)
            exported_pieces.append((ids[i], stl_out, mesh))
        if painted(obj):
            entry = (((obj.get("print") or {}).get("extras") or {}).get("print_extras")) or {}
            project_dir = (req.get("project") or {}).get("dir") or req["work_dir"]
            transferred, paint_warnings = paint_transfer.transfer_paint(
                obj["stl"], entry, project_dir, req["out_dir"], exported_pieces
            )
            if transferred is not None:
                warnings.extend(paint_warnings)
                for i, pid in enumerate(ids):
                    if pid in transferred:
                        outputs[i]["extras"] = {"print_extras": transferred[pid]}
            else:
                warnings.append(f"{upper(name)} has paint metadata whose face files couldn't be read: paint both pieces again in Colors.")

        loops = plan.loops
        contacts = len(loops) - 1
        result = {
            "summary": summary(name, sizes[1], loops, report),
            "outputs": outputs,
            "warnings": warnings,
            "data": data(plan, report, ids, sizes),
            "preview": {"explode": 0.6},
        }
        result["data"]["joint"] = kind
        if kind == "none":
            result["summary"] = f"Cut {name} into two pieces. No connector or retention is provided."
        if development is not None:
            outputs += cc.write_development(development, req["out_dir"], context=context)
            cc.bind_artifacts(development, outputs, req["out_dir"], obj["stl"])
            cc.assess_profile_load(development, context, outputs, out_dir=req["out_dir"], budget=budget)
            following = cc.advance_candidate(development, outputs, req["out_dir"])
            if following is not None:
                development = following
                rest, piece = map(cc.printable_mesh, development.hosts)
                continue
            result["data"]["connector_development"] = development.data
            result["summary"] = f"Development {kind} geometry for {name}. No released profile or production Apply."
            warnings.append("Development geometry only. Full tool/reaction, admission and printed Basic/Matte gates remain open.")
        break
    if req.get("mode") == "plan":
        cp.progress("Drawing the plan", 0.92)
        files = [cp.out_path(req, o["file"]) for o in outputs]
        if development is None and kind != "none":
            picture.draw(files, plan, report, ids, req["work_dir"], cp.out_path(req, "plan.png"))
        else:
            cc.draw_plan(outputs, req["out_dir"], cp.out_path(req, "plan.png"), result["summary"])
        result["outputs"] = outputs + [{"name": "plan", "type": "image", "file": "plan.png"}]
        deadline = ctx.get("cut_candidate", {}).get("deadline")
        overlays = cs.preview(plan, req["out_dir"], printer)
        originals = development.original_meshes if development is not None else [
            {"vertices": part.vertices, "faces": part.faces} for part in (plan.pieces.rest, plan.pieces.piece)]
        surfaces = [cc.CapSurface(cap.points[cap.triangles], plan.caps.d, index=i,
                                  paired_triangles=cap.points[cap.triangles]) for i, cap in enumerate(plan.caps.caps)]
        geometry = cc.retain_geometry(req["out_dir"], originals, surfaces, development=development,
                                      source=plan.caps.solid.manifold, deadline=deadline)
        geometry["record"]["cap_frame"] = {"d": plan.caps.d.tolist(), "u": plan.caps.u.tolist(), "v": plan.caps.v.tolist()}
        geometry["record"]["placement_evidence"] = cc.plain_record(place(oid, kind, report, contacts, p["fit"]))
        result["curve_preview"] = overlays
        result["candidate"] = cut_candidate.publish_plan(
            cc.plain_record(req), cc.plain_record(result), producer_file=__file__, profile_file=cc.PROFILE_FILE,
            geometry=geometry, effective=cc.plain_record({"mode": "plan", "params": {**raw, **p, "joint": kind}}),
            overlays=cc.plain_record(overlays), deadline=deadline)
    else:
        result["place"] = place(oid, kind, report, contacts, p["fit"])
    return result


def place(oid, kind, report, contacts, fit) -> dict:
    """What a run places; a plan retains it as evidence for a later Apply."""
    if kind == "none":
        return {"hardware": [], "joints": [], "repoint": {}}
    hardware = []
    mag = report.get("magnet")
    if mag and mag.get("item"):
        import numpy as np

        u = np.asarray(mag["u"], dtype=float)
        v = np.asarray(mag["v"], dtype=float)
        d = np.asarray(mag["d"], dtype=float)
        at = [round(float(x), 3) + 0.0 for x in mag["at"]]
        jid = f"{oid}_cut1"
        hw_ids = []
        # Piece 1 (rest) lies on the -d side (facing +d); Piece 2 (piece) lies on the +d side (facing -d).
        for suffix, ref, rot_m in (
            ("a", "@piece_1", np.column_stack([u, v, d])),
            ("b", "@piece_2", np.column_stack([u, -v, -d])),
        ):
            hid = f"{jid}_magnet_1_{suffix}"
            hardware.append({
                "id": hid,
                "item": mag["item"],
                "parent": ref,
                "transform": {"translate": at, "rotate": orient.euler(rot_m)},
                "holes": {ref: mag["feature"]},
                "name": f"{mag['diameter']:g}x{mag['depth']:g} mm magnet, cut 1",
            })
            hw_ids.append(hid)
        return {"hardware": hardware, "joints": [joint(oid, report, contacts, fit, hw_ids)], "repoint": {}}
    return {"hardware": hardware, "joints": [joint(oid, report, contacts, fit)], "repoint": {}}


STAGES = {"seam": "Finding the seam", "surface": "Cut surface", "room": "Room for a plug"}


MARKS = 3  # points of a refusal's `where` the agent reads


@contextlib.contextmanager
def clay_errors():
    """clay_py's refusals are the user's to act on: their text goes to the agent with the refusal's
    code (docs/PLUGINS.md 8.1) and the first spots the panel would mark, which the text points at."""
    try:
        yield
    except UserError as e:
        code = getattr(e, "code", None)
        if code is None:
            raise cp.UserError(str(e)) from e
        where = [[round(float(v), 1) for v in p] for p in getattr(e, "where", [])[:MARKS]]
        marked = f", marked at {', '.join(map(str, where))} in the part's own frame" if where else ""
        raise cp.UserError(f"{e} ({code}{marked})") from e


# --- Orientation -------------------------------------------------------------------------


def orientation(light, cut_out, printer, rot0=None) -> tuple[list[float] | None, bool]:
    """The best scored way to print a piece, given its copy simplified to SCORE_FACES: overhangs,
    bed contact and height as clay_py.orient scores them, and never a cut face toward the bed
    (compliance trap 4): a plug standing on its tip needs support all round, and a socket printed
    mouth down a bridged ceiling. Returns the rotation and whether the piece fits the printer
    that way."""
    cands, seen = [], []
    for rot in orient.candidates(light) + ([list(rot0)] if rot0 else []):
        down = orient.rotation(rot).T @ [0.0, 0.0, -1.0]
        if not any(float(down @ s) > SAME_DOWN for s in seen):
            seen.append(down)
            cands.append((rot, float(down @ cut_out) > CUT_DOWN_COS))
    # A pose with a cut face down only counts when every pose has one.
    if not all(down for _, down in cands):
        cands = [(rot, down) for rot, down in cands if not down]
    spec = {"bed": printer.get("bed") or [256, 256, 250], "printer": printer.get("title")}
    best = None
    for i, (rot, down) in enumerate(cands):
        sc = orient.score(light, rot, spec)
        key = (round(sc["score"] + CUT_DOWN * down, 1), i)
        if best is None or key < best[0]:
            best = (key, [float(v) for v in rot], sc["fits_bed"])
    return (best[1], best[2]) if best else (None, False)


# --- Words and data ----------------------------------------------------------------------


def upper(s: str) -> str:
    return s[:1].upper() + s[1:]


def size_text(size) -> str:
    return " × ".join(f"{v:.0f}" for v in size)


def count(n: int, noun: str) -> str:
    word = WORDS[n] if n < len(WORDS) else str(n)
    return f"{word} {noun}{'s' * (n != 1)}"


def summary(name, size, loops, report) -> str:
    cut = f"Cut a {size_text(size)} mm piece off {name} along a {loops[0]['length_mm']:.0f} mm seam"
    added = sum(lp["added"] for lp in loops)
    others = len(loops) - 1 - added
    extra = ""
    if added:
        extra += f"; {count(added, 'seam')} {'was' if added == 1 else 'were'} added where it still touched"
    if others:
        extra += f"; {count(others, 'small contact')} {'was' if others == 1 else 'were'} cut too"
    mag = report.get("magnet")
    if mag is not None:
        return (
            f"{cut}, with mirrored {mag['diameter']:g} × {mag['depth']:g} mm magnet pockets on both halves{extra}. "
            "Glue two magnets facing each other to snap the pieces together."
        )
    pent = report.get("pentagon")
    if pent is not None:
        where = "the piece" if pent["on"] == "piece" else name
        return (
            f"{cut}, with a {pent['size']:g} mm keyed pentagonal peg ({pent['height']:g} mm high) on {where}{extra}. "
            "It resists rotation and aligns one way."
        )
    plug = report.get("plug")
    if plug is None:
        return f"{cut}, with a flat cut to glue{extra}."
    where = "the piece" if plug["on"] == "piece" else name
    return f"{cut}, with a {plug['height']:.1f} mm tapered plug on {where}{extra}. Glue it in; it only fits one way."


def joint(oid, report, contacts, fit, mag_hw=None) -> dict:
    extra = f", plus {count(contacts, 'small glued contact')}" if contacts else ""
    mag = report.get("magnet")
    if mag is not None:
        purpose = (
            f"Mirrored {mag['diameter']:g} × {mag['depth']:g} mm cylindrical magnet pockets "
            f"(2 magnets total) hold @piece_2 to @piece_1 across the curved cut{extra}."
        )
        if mag_hw:
            return {"id": f"{oid}_cut1", "type": "magnet", "a": "@piece_2", "b": "@piece_1", "hardware": mag_hw, "purpose": purpose}
        return {"id": f"{oid}_cut1", "type": "glue", "a": "@piece_2", "b": "@piece_1", "purpose": purpose}
    pent = report.get("pentagon")
    if pent is not None:
        carrier, host = ("@piece_2", "@piece_1") if pent["on"] == "piece" else ("@piece_1", "@piece_2")
        purpose = (
            f"A {pent['size']:g} mm keyed pentagonal peg ({pent['height']:g} mm high) on {carrier} fits a matching "
            f"5-sided socket in {host} with {pent['clearance']:.2f} mm clearance across the curved cut{extra}."
        )
        return {"id": f"{oid}_cut1", "type": "glue", "a": "@piece_2", "b": "@piece_1", "purpose": purpose}
    plug = report.get("plug")
    if plug is None:
        purpose = f"@piece_2 is glued to @piece_1 across the curved cut{extra}."
    else:
        carrier, host = ("@piece_2", "@piece_1") if plug["on"] == "piece" else ("@piece_1", "@piece_2")
        how = "push it in, glue optional" if fit == "press" else "glue it"
        purpose = (f"A {plug['height']:.1f} mm tapered plug on {carrier} fits a socket in {host} with "
                   f"{plug['gap']:.2f} mm clearance across the curved cut{extra}; {how}.")
    return {"id": f"{oid}_cut1", "type": "glue", "a": "@piece_2", "b": "@piece_1", "purpose": purpose}


def data(plan, report, ids, sizes) -> dict:
    plug = report.get("plug")
    out = {
        "fill": report["fill"],
        "seams": [{k: lp[k] for k in ("length_mm", "cap_mm2", "added", "primary")} for lp in plan.loops],
        "pull": [round(float(v), 4) for v in plan.caps.d],
        "plug": None if plug is None else {**{k: plug[k] for k in ("on", "stop", "area_pct", "height", "taper", "gap", "wall_min")},
                                          "fit": plan.p["fit"]},
        "checks": report["checks"],
        "volumes": report.get("volumes"),
        "overlap_mm3": report.get("overlap_mm3"),
        "pieces": [{"id": i, "size": [round(float(v), 1) for v in s]} for i, s in zip(ids, sizes)],
        "seeds": plan.seeds,
    }
    if report.get("magnet") is not None:
        out["magnet"] = {k: report["magnet"][k] for k in ("item", "diameter", "depth", "pocket_d", "pocket_depth", "wall_min")}
    if report.get("pentagon") is not None:
        out["pentagon"] = report["pentagon"]
    return out


def painted(obj) -> bool:
    entry = (((obj.get("print") or {}).get("extras") or {}).get("print_extras")) or {}
    return any(not e.get("erase") for e in entry.get("paint") or [])


if __name__ == "__main__":
    cp.run(main)
