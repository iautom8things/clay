"""Split to fit: cut a part into pieces that fit a printer, joined by dowels, filament pins,
dovetails or jigsaw tabs (docs/PLUGINS.md, kind split)."""

from __future__ import annotations

import json
import math
import re
from collections import Counter

import manifold3d as mf
import numpy as np

import clay_plugin as cp
import connectors as cn
import picture
import splitter as sp
from clay_py import orient
from clay_py import cut_connectors as cc
from clay_py import cut_candidate
from clay_py.events import UserError

CUT_FACE_BONUS = 1500.0
KEEP_BONUS = 3000.0
SAME_DOWN = math.cos(math.radians(5))
WORDS = ["no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"]
D_NOMINAL = {"dowel": 4.0, "pin": 1.75, "dovetail": 3.0, "puzzle": 3.0, "magnet": 6.0, "pentagon": 6.0, "none": 0.0}
KEY_ALLOWANCE = 6.0


ZONE_KINDS = ("settings", "supports", "no_supports")


def _zone_refusal(obj) -> str | None:
    names = [v["name"] for v in obj.get("volumes") or [] if v.get("kind") in ZONE_KINDS]
    if not names:
        return None
    listed = names[0] if len(names) == 1 else f"{', '.join(names[:-1])} and {names[-1]}"
    return f"Split can't share the {obj.get('name') or obj['id']}'s {listed} between pieces yet."


def main(req):
    cut_candidate.request_deadline(req)
    obj, params, ctx = req["inputs"]["object"], req["params"], req["context"]
    oid, printer, fit = obj["id"], ctx["printer"], ctx["fit"]
    refusal = _zone_refusal(obj)
    if refusal:
        raise cp.UserError(refusal)
    try:
        kind = cc.choice(params, plane=True)
        cc.require_plan(kind, req.get("mode"))
        budget = cc.Budget() if kind in ("snap", "press") else None
        context = cc.load_context(req) if kind in ("snap", "press") else None
    except UserError as error:
        raise cp.UserError(str(error)) from error
    connector = "none" if kind in ("snap", "press", "none") else params["connector"]
    with open(ctx["catalog"]) as f:
        catalog = {it["id"]: it for it in json.load(f)["items"]}

    cp.progress("Loading", 0.02)
    if kind in ("snap", "press"):
        try:
            solid = context.source if context is not None else cc.load_exact_solid(obj["stl"])
        except UserError as error:
            raise cp.UserError(str(error)) from error
    else:
        mesh, solid = sp.load(obj["stl"])
    if solid is None:
        raise cp.UserError(f"{oid} isn't closed: run repair first.")
    box = sp.room(printer, params["margin"])
    rot0 = (obj.get("print") or {}).get("rotate")
    short = printer["title"].replace("Bambu Lab ", "")
    lo, hi = sp.bounds(solid)
    explicit = explicit_planes(params["cuts"], oid, lo, hi)
    if not explicit and sp.fits(sp.points(solid), box, rot0):
        raise cp.UserError(
            f"{oid} already fits the {short} ({sp.size_text(hi - lo)} mm): it needs no cut. "
            "print_orientation finds the way it fits best."
        )

    cp.progress("Choosing cuts", 0.1)
    # A rerun gets the dowels or magnets of the split it replaces as hardware: they go with it.
    mine = re.compile(rf"^{re.escape(oid)}_cut\d+(_\d+)?_(dowel|pin|magnet)_\d+(_[ab])?$")
    avoids = sp.hardware_avoids([h for h in obj.get("hardware") or [] if not mine.match(h["id"])], catalog)
    try:
        raw, planes = sp.plan_cuts(
            solid, box, explicit, avoids, D_NOMINAL[connector], cn.WALL,
            KEY_ALLOWANCE if connector in ("dovetail", "puzzle", "pentagon") else 0.0, rot0,
        )
    except sp.TooMany:
        raise cp.UserError(
            f"{oid} would need more than {sp.MAX_PIECES} pieces to fit the {short}: "
            "scale it down with fit_bed, or print it on the X1C."
        ) from None
    if len(raw) < 2:
        raise cp.UserError(f"Those cuts don't cross {oid}: nothing was cut.")

    first, held = piece_one(raw, avoids)
    order = [first] + sorted((i for i in range(len(raw)) if i != first), key=lambda i: _centroid_key(raw[i]))
    meshes = [raw[i] for i in order]
    copies = {h: order.index(i) for h, i in held.items()}

    cp.progress("Placing connectors", 0.35)
    contacts = cn.contacts(planes, meshes)
    lonely = cn.orient_pairs(contacts, 0, len(meshes))
    warnings = [f"Piece {i + 1} touches no other piece across a cut, so nothing joins it." for i in lonely]
    for a in avoids:
        crossed = [p for p in planes if a.gap(p) < 0]
        if crossed:
            warnings.append(f"The cut at {crossed[0].label()} passes through {a.label}: move the cut or the hardware.")
            break

    receivers: dict = {}
    original_cut_meshes = list(meshes) if req.get("mode") == "plan" else []
    if connector in ("dovetail", "puzzle"):
        meshes = add_keys(contacts, meshes, connector, params, fit, box, rot0, receivers, warnings)
    elif connector == "pentagon":
        meshes = add_pentagons(contacts, meshes, params, fit, avoids, box, rot0, receivers, warnings)

    development = None
    if kind in ("snap", "press"):
        surfaces = []
        original_meshes = [None] * len(meshes)
        for i, contact in enumerate(contacts):
            cap_triangles = []
            for host in (contact.plus, contact.minus):
                original = sp.to_trimesh(meshes[host])
                original_meshes[host] = {"vertices": original.vertices.tolist(), "faces": original.faces.tolist()}
                tri = original.triangles
                distances = tri @ contact.plane.normal - contact.plane.c
                cap_triangles.append(tri[np.all(np.abs(distances) < 1e-4, axis=1)])
            surfaces.append(cc.CapSurface(cap_triangles[0], contact.plane.normal, (contact.minus, contact.plus), i,
                                          paired_triangles=cap_triangles[1]))
        try:
            development = cc.develop(solid, meshes, surfaces, kind,
                                     allow_exterior_changes=params.get("allow_exterior_changes", False), context=context, budget=budget,
                                     original_meshes=original_meshes)
        except UserError as error:
            raise cp.UserError(str(error)) from error
        meshes = development.hosts

    initial_warnings = list(warnings)
    while True:
        warnings = list(initial_warnings)
        cp.progress("Orienting pieces", 0.55)
        faces = cut_faces(contacts, len(meshes))
        keep = rot0 or [0.0, 0.0, 0.0]
        teardropped = {order.index(i) for i in torn(raw, avoids, keep)}
        rotations = [
            orientation(m, box, faces[i], keep if i in teardropped else None, rot0) for i, m in enumerate(meshes)
        ]

        if connector in ("dowel", "pin"):
            cp.progress("Drilling dowel holes", 0.7)
            meshes = add_pins(contacts, meshes, rotations, params, catalog, fit, avoids, warnings)
        elif connector == "magnet":
            cp.progress("Carving magnet pockets", 0.7)
            meshes = add_magnets(contacts, meshes, rotations, params, catalog, fit, avoids, warnings)

        cp.progress("Writing pieces", 0.85)
        outputs, sizes = [], []
        for i, (m, rot) in enumerate(zip(meshes, rotations)):
            name = f"piece_{i + 1}.stl"
            if development is None:
                sp.to_trimesh(m).export(cp.out_path(req, name))
            else:
                cc.export_solid(m, cp.out_path(req, name))
            lo_i, hi_i = sp.bounds(m)
            sizes.append(hi_i - lo_i)
            poses = sp.fit_poses(sp.points(m), box, [rot] if rot else sp.QUARTER_TURNS)
            if not poses:
                warnings.append(f"Piece {i + 1} ({sp.size_text(hi_i - lo_i)} mm) doesn't fit the {short}: add a cut.")
            out = {"name": "piece", "type": "mesh", "file": name}
            if i:
                out["id"] = f"{oid}_{i + 1}"
            if poses:
                out["print"] = {"rotate": poses[0]}
            outputs.append(out)

        ids = [oid] + [f"{oid}_{i + 1}" for i in range(1, len(meshes))]
        place = placement(oid, contacts, planes, ids, obj, copies)
        count = Counter(p.item for c in contacts for p in c.connectors if isinstance(p, cn.Pin))
        keys = sum(1 for c in contacts for k in c.connectors if isinstance(k, cn.Key))
        magnets = [m for c in contacts for m in c.connectors if isinstance(m, cn.Magnet)]
        pegs = [p for c in contacts for p in c.connectors if isinstance(p, cn.Pentagon)]
        summary = summarise(obj, len(meshes), short, printer, count, keys, magnets, pegs, connector, contacts, sizes)
        result = {
            "summary": summary,
            "outputs": outputs,
            "warnings": warnings,
            "data": data(planes, contacts, outputs, sizes, catalog),
            "preview": {"explode": 0.6},
        }
        result["data"]["joint"] = kind
        if kind == "none":
            result["summary"] = f"Cut {oid} into {len(meshes)} pieces. No connector or retention is provided."
            place["joints"] = []
        if development is not None:
            outputs += cc.write_development(development, req["out_dir"], context=context)
            cc.bind_artifacts(development, outputs, req["out_dir"], obj["stl"])
            cc.assess_profile_load(development, context, outputs, out_dir=req["out_dir"], budget=budget)
            following = cc.advance_candidate(development, outputs, req["out_dir"])
            if following is not None:
                development = following
                meshes = development.hosts
                continue
            result["data"]["connector_development"] = development.data
            result["summary"] = f"Development {kind} geometry for {oid}. No released profile or production Apply."
            warnings.append("Development geometry only. Full tool/reaction, admission and printed Basic/Matte gates remain open.")
        break
    if req.get("mode") == "plan":
        cp.progress("Drawing the plan", 0.92)
        files = [cp.out_path(req, o["file"]) for o in outputs]
        if development is None and kind != "none":
            picture.draw(meshes, files, contacts, planes, ids, req["work_dir"], cp.out_path(req, "plan.png"))
        else:
            cc.draw_plan(outputs, req["out_dir"], cp.out_path(req, "plan.png"), result["summary"])
        result["outputs"] = outputs + [{"name": "plan", "type": "image", "file": "plan.png"}]
        deadline = ctx.get("cut_candidate", {}).get("deadline")
        originals = development.original_meshes if development is not None else [
            {"vertices": np.asarray(m.to_mesh64().vert_properties)[:, :3], "faces": np.asarray(m.to_mesh64().tri_verts)}
            for m in original_cut_meshes]
        actual_surfaces = []
        for i, contact in enumerate(contacts):
            triangles = []
            for host in (contact.plus, contact.minus):
                original = sp.to_trimesh(original_cut_meshes[host])
                distances = original.triangles @ contact.plane.normal - contact.plane.c
                triangles.append(original.triangles[np.all(np.abs(distances) < 1e-4, axis=1)])
            actual_surfaces.append(cc.CapSurface(triangles[0], contact.plane.normal, (contact.minus, contact.plus), i,
                                                paired_triangles=triangles[1]))
        geometry = cc.retain_geometry(req["out_dir"], originals, actual_surfaces, development=development,
                                      source=solid, deadline=deadline)
        geometry["record"]["placement_evidence"] = cc.plain_record(place)
        geometry["record"]["planes"] = [{"normal": list(plane.n), "at": plane.c} for plane in planes]
        result["candidate"] = cut_candidate.publish_plan(
            cc.plain_record(req), cc.plain_record(result), producer_file=__file__, profile_file=cc.PROFILE_FILE,
            geometry=geometry, effective=cc.plain_record({"mode": "plan", "params": {**params, "joint": kind, "connector": connector}}),
            deadline=deadline)
    else:
        result["place"] = place
    return result


# --- Cuts --------------------------------------------------------------------------------


def explicit_planes(cuts: list, oid: str, lo: np.ndarray, hi: np.ndarray) -> list[sp.Plane]:
    out = []
    for i, c in enumerate(cuts or []):
        if c.get("normal"):
            if len(c["normal"]) != 3 or not any(c["normal"]):
                raise cp.UserError(f"cuts[{i}].normal must be three numbers, not all zero.")
            point = c.get("point") or list((lo + hi) / 2)
            if len(point) != 3:
                raise cp.UserError(f"cuts[{i}].point must be three numbers.")
            plane = sp.Plane.through(point, c["normal"])
        else:
            axis = "xyz".index(c["axis"])
            plane = sp.Plane.make(sp.AXES[c["axis"]], float(c["at"]))
            if not lo[axis] < plane.c < hi[axis]:
                raise cp.UserError(
                    f"The cut at {plane.label()} misses {oid}: its {c['axis']} runs from {lo[axis]:g} to {hi[axis]:g} mm."
                )
        out.append(plane)
    return out


def piece_one(raw: list[mf.Manifold], avoids: list[sp.Avoid]) -> tuple[int, dict]:
    """The piece holding most hardware copies (the largest without any), and for each
    hardware id the piece most of its copies sit in."""
    where: dict[str, Counter] = {}
    for a in avoids:
        k = _holder(raw, a)
        if k is not None:
            where.setdefault(a.label, Counter())[k] += 1
    copies = Counter()
    for counts in where.values():
        copies.update(counts)
    vols = [m.volume() for m in raw]
    top = max(vols)
    floor = min(sp.bounds(m)[0][2] for m in raw)
    # Most hardware, then one the part stands on, the largest (within 1%), the first along the axes.
    first = min(
        range(len(raw)),
        key=lambda i: (-copies[i], sp.bounds(raw[i])[0][2] > floor + 0.5, -round(vols[i] / top, 2), _centroid_key(raw[i])),
    )
    return first, {h: c.most_common(1)[0][0] for h, c in where.items()}


def torn(raw, avoids: list[sp.Avoid], rotate) -> set[int]:
    """The pieces holding a hardware hole that the part's print orientation cut as a teardrop
    (its axis within 60° of horizontal as printed): they keep that orientation."""
    up = orient.rotation(rotate).T @ [0, 0, 1]
    out = set()
    for a in avoids:
        axis = (a.b - a.a) / max(np.linalg.norm(a.b - a.a), 1e-9)
        if a.holes and abs(float(axis @ up)) < math.cos(math.radians(30)):
            k = _holder(raw, a)
            if k is not None:
                out.add(k)
    return out


def _holder(raw, a: sp.Avoid) -> int | None:
    """The piece with the most material around a hardware copy's middle."""
    mid = (a.a + a.b) / 2
    r = a.r + 3.0
    cube = mf.Manifold.cube((2 * r, 2 * r, 2 * r), True).translate(tuple(mid))
    vols = [(m ^ cube).volume() for m in raw]
    best = int(np.argmax(vols))
    return best if vols[best] > 0 else None


def _centroid_key(m: mf.Manifold):
    lo, hi = sp.bounds(m)
    return tuple(round(float(v), 1) for v in (lo + hi) / 2)


def cut_faces(contacts, n: int) -> list[list[tuple]]:
    """Per piece, its cut faces as (outward normal, area)."""
    faces = [[] for _ in range(n)]
    for c in contacts:
        nrm = c.plane.normal
        faces[c.plus].append((-nrm, c.region.area))
        faces[c.minus].append((nrm, c.region.area))
    return faces


# --- Connectors --------------------------------------------------------------------------


def add_keys(contacts, meshes, kind, params, fit, box, rot0, receivers, warnings):
    """Dovetail keys or jigsaw tabs: each key moves material from the piece it stands in to
    the piece that carries it; the socket is the key grown by the slip fit."""
    slip = float(fit.get("slip", 0.2))
    original = list(meshes)
    add = {i: [] for i in range(len(meshes))}
    sub = {i: [] for i in range(len(meshes))}
    for c in contacts:
        for island in cn.polygons(c.region):
            if island.area < cn.MIN_ISLAND_MM2:
                warnings.append(f"The {island.area:.0f} mm² patch of cut {c.cut + 1} at {c.plane.label()} is too small for a {_kind_word(kind)}: it is glued only.")
                continue
            keys = cn.keys_for(c, original, island, kind, params["per_cut"], box, rot0, receivers)
            if not keys:
                warnings.append(f"No {_kind_word(kind)} fits the {island.area:.0f} mm² patch of cut {c.cut + 1} at {c.plane.label()}: it is glued only.")
                continue
            for key in keys:
                host = c.plus if key.into == 1 else c.minus
                carrier = c.minus if host == c.plus else c.plus
                add[carrier].append(cn.key_solid(c.plane, key, 0.0) ^ original[host])
                sub[host].append(cn.key_solid(c.plane, key, slip))
                c.connectors.append(key)
            c.kind = kind
    out = []
    for i, m in enumerate(meshes):
        if add[i]:
            m = mf.Manifold.batch_boolean([m, *add[i]], mf.OpType.Add)
        if sub[i]:
            m = mf.Manifold.batch_boolean([m, *sub[i]], mf.OpType.Subtract)
        out.append(m)
    return out


def add_pins(contacts, meshes, rotations, params, catalog, fit, avoids, warnings):
    """Dowel or filament-pin holes in every patch of every cut, through both pieces."""
    feature = params["fit"]
    choice = params["dowel"]
    connector = params["connector"]
    holes = {i: [] for i in range(len(meshes))}
    ups = [orient.rotation(r).T @ [0, 0, 1] if r else np.array([0.0, 0.0, 1.0]) for r in rotations]
    for c in contacts:
        placed = []
        for island in cn.polygons(c.region):
            if island.area < cn.MIN_ISLAND_MM2:
                continue
            items = cn.dowel_items(island, choice, connector)
            pins = cn.pins_for(c, meshes, island, items, catalog, fit, feature, avoids, params["per_cut"])
            if pins and connector == "dowel" and pins[0].item == cn.PIN and items[0] != cn.PIN:
                warnings.append(
                    f"Cut {c.cut + 1} at {c.plane.label()} has no room for a dowel there; it uses filament pins."
                )
            elif pins and connector == "dowel" and choice == "auto" and items[0] == cn.PIN:
                warnings.append(
                    f"Cut {c.cut + 1} at {c.plane.label()} is {cn.thickness(island):.1f} mm thick, too thin for a 3 mm dowel; it uses filament pins."
                )
            placed += pins
        c.connectors, c.kind = placed, ("pin" if placed else "none")
        for pin in placed:
            item = catalog[pin.item]
            depth = pin.length / 2 + float(item["features"][pin.feature].get("extra", 0.5))
            for side in (c.plus, c.minus):
                holes[side].append(cn.hole_cutter(c.plane, pin, depth, ups[side]))
    for k in sorted({c.cut for c in contacts}):
        mine = [c for c in contacts if c.cut == k]
        if not any(c.connectors for c in mine):
            raise cp.UserError(
                f"Cut {k + 1} at {mine[0].plane.label()} has no room for dowels or filament pins: "
                "use connector puzzle or dovetail for a thin plate, none to glue it, or move the cut."
            )
        bare = [c for c in mine if not c.connectors]
        if bare:
            warnings.append(
                f"{_count(len(bare)).capitalize()} small patch{'es' * (len(bare) > 1)} of cut {k + 1} at "
                f"{mine[0].plane.label()} had no room for a pin: {'they are' if len(bare) > 1 else 'it is'} glued only."
            )
    return [mf.Manifold.batch_boolean([m, *holes[i]], mf.OpType.Subtract) if holes[i] else m for i, m in enumerate(meshes)]


def add_pentagons(contacts, meshes, params, fit, avoids, box, rot0, receivers, warnings):
    """Self-aligning keyed 5-sided pegs on one half and matching clearance sockets in the other."""
    original = list(meshes)
    add = {i: [] for i in range(len(meshes))}
    sub = {i: [] for i in range(len(meshes))}
    peg_size = float(params.get("peg_size", 0) or 0)
    peg_height = float(params.get("peg_height", 0) or 0)
    clearance = float(params.get("clearance", 0) or 0)
    for c in contacts:
        placed = []
        for island in cn.polygons(c.region):
            if island.area < cn.MIN_ISLAND_MM2:
                warnings.append(
                    f"The {island.area:.0f} mm² patch of cut {c.cut + 1} at {c.plane.label()} is too small for a keyed pentagonal peg: it is glued only."
                )
                continue
            pegs = cn.pentagons_for(
                c, original, island, params["per_cut"], fit, params["fit"], avoids, box, rot0, receivers,
                peg_size=peg_size, peg_height=peg_height, clearance=clearance,
            )
            if not pegs:
                warnings.append(
                    f"No keyed pentagonal peg fits the {island.area:.0f} mm² patch of cut {c.cut + 1} at {c.plane.label()}: it is glued only."
                )
                continue
            for peg in pegs:
                host = c.plus if peg.into == 1 else c.minus
                carrier = c.minus if host == c.plus else c.plus
                add[carrier].append(cn.pentagon_peg(c.plane, peg))
                sub[host].append(cn.pentagon_socket(c.plane, peg))
                placed.append(peg)
        c.connectors = placed
        c.kind = "pentagon" if placed else "none"
    for k in sorted({c.cut for c in contacts}):
        mine = [c for c in contacts if c.cut == k]
        if not any(c.connectors for c in mine):
            raise cp.UserError(
                f"Cut {k + 1} at {mine[0].plane.label()} has no room for a keyed pentagonal peg: "
                "reduce peg_size/peg_height, use connector puzzle or pin, or move the cut."
            )
    out = []
    for i, m in enumerate(meshes):
        if add[i]:
            m = mf.Manifold.batch_boolean([m, *add[i]], mf.OpType.Add)
        if sub[i]:
            m = mf.Manifold.batch_boolean([m, *sub[i]], mf.OpType.Subtract)
        out.append(m)
    return out


def add_magnets(contacts, meshes, rotations, params, catalog, fit, avoids, warnings):
    """Mirrored cylindrical blind magnet pockets carved into both halves of every contact patch."""
    choice = params.get("magnet") or "auto"
    diameter = float(params.get("magnet_diameter", 0) or 0)
    depth = float(params.get("magnet_depth", 0) or 0)
    clearance = float(params.get("clearance", 0) or 0)
    feature = params["fit"]
    holes = {i: [] for i in range(len(meshes))}
    ups = [orient.rotation(r).T @ [0, 0, 1] if r else np.array([0.0, 0.0, 1.0]) for r in rotations]
    for c in contacts:
        placed = []
        for island in cn.polygons(c.region):
            if island.area < cn.MIN_ISLAND_MM2:
                continue
            mags = cn.magnets_for(
                c, meshes, island, choice, catalog, fit, feature, avoids, params["per_cut"],
                diameter=diameter, depth=depth, clearance=clearance,
            )
            placed += mags
        c.connectors, c.kind = placed, ("magnet" if placed else "none")
        for mag in placed:
            for side in (c.plus, c.minus):
                holes[side].append(cn.magnet_cutter(c.plane, mag, ups[side]))
    for k in sorted({c.cut for c in contacts}):
        mine = [c for c in contacts if c.cut == k]
        if not any(c.connectors for c in mine):
            raise cp.UserError(
                f"Cut {k + 1} at {mine[0].plane.label()} has no room for magnet pockets: "
                "pick a smaller magnet preset (e.g. magnet_6x2), reduce magnet_diameter/magnet_depth, or move the cut."
            )
        bare = [c for c in mine if not c.connectors]
        if bare:
            warnings.append(
                f"{_count(len(bare)).capitalize()} small patch{'es' * (len(bare) > 1)} of cut {k + 1} at "
                f"{mine[0].plane.label()} had no room for a magnet pocket: {'they are' if len(bare) > 1 else 'it is'} glued only."
            )
    return [mf.Manifold.batch_boolean([m, *holes[i]], mf.OpType.Subtract) if holes[i] else m for i, m in enumerate(meshes)]


def _kind_word(kind: str) -> str:
    return {"dovetail": "dovetail key", "puzzle": "jigsaw tab", "pentagon": "keyed pentagonal peg"}.get(kind, kind)


# --- Orientation -------------------------------------------------------------------------


def orientation(m: mf.Manifold, box, faces, keep, rot0) -> list[float] | None:
    """The best scored way to print a piece that fits the printer: overhangs, bed contact and
    height as clay_py.orient scores them, a cut face on the bed when the piece is stocky, and
    the input's own orientation for a piece whose hardware holes were cut for it."""
    mesh = sp.to_trimesh(m)
    light = orient.simplified(mesh)
    pts = sp.points(m)
    cands = orient.candidates(light) + ([list(rot0)] if rot0 else [])
    keep_down = orient.rotation(keep).T @ [0, 0, -1] if keep is not None else None
    best = None
    seen = []
    for i, rot in enumerate(cands):
        poses = sp.fit_poses(pts, box, [rot])
        if not poses:
            continue
        rotate = poses[0]
        down = orient.rotation(rotate).T @ [0, 0, -1]
        if any(float(down @ d) > SAME_DOWN for d in seen):
            continue
        seen.append(down)
        sc = orient.score(light, rotate)
        total = sc["score"] - (0 if sc["fits_bed"] else orient.TOO_BIG)
        ext = sc["size_mm"]
        stocky = ext[2] <= 1.5 * min(ext[0], ext[1])
        if stocky and any(float(down @ nrm) > SAME_DOWN for nrm, _ in faces):
            total -= CUT_FACE_BONUS
        if keep_down is not None and float(down @ keep_down) > SAME_DOWN:
            total -= KEEP_BONUS
        key = (round(total, 1), i)
        if best is None or key < best[0]:
            best = (key, rotate)
    return best[1] if best else None


# --- Placement and words -----------------------------------------------------------------


def placement(oid, contacts, planes, ids, obj, copies) -> dict:
    hardware, joints = [], []
    per_cut = Counter()
    for c in contacts:
        k = c.cut + 1
        per_cut[k] += 1
        jid = f"{oid}_cut{k}" if per_cut[k] == 1 else f"{oid}_cut{k}_{per_cut[k]}"
        a, b = f"@piece_{c.a + 1}", f"@piece_{c.b + 1}"
        hw = []
        for pin in (p for p in c.connectors if isinstance(p, cn.Pin)):
            kind = "pin" if pin.item == cn.PIN else "dowel"
            hid = f"{jid}_{kind}_{len(hw) + 1}"
            hardware.append(
                {
                    "id": hid,
                    "item": pin.item,
                    "length": int(pin.length) if float(pin.length).is_integer() else pin.length,
                    "parent": b,
                    "transform": cn.pin_frame(c.plane, pin),
                    "holes": {a: pin.feature, b: pin.feature},
                    "name": f"{'Filament pin' if kind == 'pin' else 'Dowel'}, cut {k}",
                }
            )
            hw.append(hid)
            joints.append(
                {"id": f"{hid}_in", "type": "press", "a": f"@{hid}", "b": b, "hardware": [hid], "axis": [0, 0, 1],
                 "purpose": f"{_pin_words(pin)} {len(hw)} of cut {k} is pressed into {ids[c.b]} with a drop of glue; {ids[c.a]} goes on over it."}
            )
        # Mirrored disc magnet pairs: one magnet hardware item per half when using a catalog preset.
        mag_hw = []
        for m_idx, mag in enumerate((m for m in c.connectors if isinstance(m, cn.Magnet)), 1):
            if mag.item:
                for suffix, piece_idx, side in (("a", c.plus, 1), ("b", c.minus, -1)):
                    piece_ref = f"@piece_{piece_idx + 1}"
                    hid = f"{jid}_magnet_{m_idx}_{suffix}"
                    hardware.append(
                        {
                            "id": hid,
                            "item": mag.item,
                            "parent": piece_ref,
                            "transform": cn.magnet_frame(c.plane, mag, side),
                            "holes": {piece_ref: mag.feature},
                            "name": f"{_mm(mag.diameter)}x{_mm(mag.depth)} mm magnet, cut {k}",
                        }
                    )
                    mag_hw.append(hid)
        # Glue holds a cut; dowels align it and grip both pieces through their press holes. A
        # press joint would be truer, but the mechanics check probes it without its dowels.
        if mag_hw:
            joints.append({
                "id": jid, "type": "magnet", "a": a, "b": b, "hardware": mag_hw,
                "purpose": purpose_text(c, ids),
            })
        else:
            joints.append({"id": jid, "type": "glue", "a": a, "b": b, "purpose": purpose_text(c, ids)})

    oid_ = obj["id"]
    repoint = {}
    for j in obj.get("joints") or []:
        held = Counter(copies[h] for h in j.get("hardware") or [] if h in copies)
        if not held:
            continue
        piece, _ = held.most_common(1)[0]
        if piece == 0:
            continue
        change = {side: f"@piece_{piece + 1}" for side in ("a", "b") if j.get(side) == oid_}
        if change:
            repoint[j["id"]] = change
    return {"hardware": hardware, "joints": joints, "repoint": repoint}


def _pin_words(pin) -> str:
    return "Filament pin" if pin.item == cn.PIN else "Dowel"


def _count(n: int) -> str:
    return WORDS[n] if n < len(WORDS) else str(n)


def _mm(v: float) -> str:
    return f"{v:g}"


def purpose_text(c, ids) -> str:
    a, b = ids[c.a], ids[c.b]
    where = f"across the cut at {c.plane.label()}"
    pins = [p for p in c.connectors if isinstance(p, cn.Pin)]
    keys = [k for k in c.connectors if isinstance(k, cn.Key)]
    mags = [m for m in c.connectors if isinstance(m, cn.Magnet)]
    pegs = [p for p in c.connectors if isinstance(p, cn.Pentagon)]
    if pins:
        groups = Counter((p.item, p.length) for p in pins)
        parts = []
        for (item, length), n in sorted(groups.items()):
            if item == cn.PIN:
                parts.append(f"{_count(n)} filament pin{'s' * (n > 1)} ({_mm(length)} mm)")
            else:
                d = item.split("_")[1]
                parts.append(f"{_count(n)} {d} x {_mm(length)} mm dowel{'s' * (n > 1)}")
        text = " and ".join(parts)
        return f"{text[0].upper()}{text[1:]}, glued, join {a} to {b} {where}."
    if mags:
        n = len(mags)
        m0 = mags[0]
        return (
            f"{_count(n).capitalize()} mirrored {_mm(m0.diameter)} x {_mm(m0.depth)} mm magnet pocket pair{'s' * (n > 1)} "
            f"({2 * n} magnets total) hold {a} to {b} {where}."
        )
    if pegs:
        n = len(pegs)
        p0 = pegs[0]
        return (
            f"{_count(n).capitalize()} keyed pentagonal peg{'s' * (n > 1)} "
            f"({_mm(p0.size)} mm, {_mm(p0.height)} mm high, {p0.clearance:.2f} mm clearance) align and join {a} to {b} {where}."
        )
    if keys:
        n = len(keys)
        noun = "dovetail key" if keys[0].kind == "dovetail" else "jigsaw tab"
        slide = _direction(c.plane, keys[0].s)
        how = f"{a} slides on along {slide}" if keys[0].kind == "dovetail" else f"{a} drops onto them along {slide}"
        return f"{_count(n).capitalize()} {noun}{'s' * (n > 1)}, glued, join {a} to {b} {where}; {how}."
    return f"{a} is glued to {b} {where}."


def _direction(plane: sp.Plane, s2) -> str:
    u, v, _ = plane.basis()
    s3 = s2[0] * u + s2[1] * v
    for name, axis in sp.AXES.items():
        if abs(abs(float(s3 @ axis)) - 1) < 1e-6:
            return name
    return "(" + ", ".join(f"{x:.2f}" for x in s3) + ")"


def summarise(obj, n, short, printer, count, keys, magnets, pegs, connector, contacts, sizes) -> str:
    name = obj.get("name") or obj["id"]
    if name.lower().replace(" ", "_") == obj["id"]:
        name = f"the {name.lower()}"
    under = f"each under {printer['usable'][0]:g} mm"
    dowels = sum(v for k, v in count.items() if k != cn.PIN)
    pins = count.get(cn.PIN, 0)
    joined = []
    if dowels:
        joined.append(f"{dowels} dowel{'s' * (dowels > 1)}")
    if pins:
        joined.append(f"{pins} filament pin{'s' * (pins > 1)}")
    if magnets:
        joined.append(f"{len(magnets)} magnet pair{'s' * (len(magnets) > 1)}")
    if pegs:
        joined.append(f"{len(pegs)} keyed pentagonal peg{'s' * (len(pegs) > 1)}")
    if keys:
        word = "dovetail key" if connector == "dovetail" else "jigsaw tab"
        joined.append(f"{keys} {word}{'s' * (keys > 1)}")
    how = f"joined by {' and '.join(joined)}" if joined else "glued at the cuts"
    largest = max(sizes, key=lambda s: float(np.prod(s)))
    first = f"Cut {name} into {n} pieces for the {short}, {under}, {how}."
    second = f"The largest is {sp.size_text(largest)} mm"
    bought = [b["text"] for b in buy_list(contacts) if b["item"] != cn.PIN]
    if bought:
        second += "; buy " + ", ".join(bought)
    if pins:
        second += (", and" if bought else ";") + " cut the pins from 1.75 mm filament"
    return f"{first} {second}."


def buy_list(contacts) -> list[dict]:
    groups = Counter((p.item, p.length) for c in contacts for p in c.connectors if isinstance(p, cn.Pin))
    out = []
    for (item, length), n in sorted(groups.items()):
        if item == cn.PIN:
            text = f"{n} filament pin{'s' * (n > 1)}, 1.75 x {_mm(length)} mm"
        else:
            text = f"{n} x {item.split('_')[1]} x {_mm(length)} mm dowel pins"
        out.append({"item": item, "length": length, "count": n, "text": text})
    mag_groups = Counter(
        (m.item, m.diameter, m.depth) for c in contacts for m in c.connectors if isinstance(m, cn.Magnet)
    )
    for (item, d, t), pairs in sorted(mag_groups.items(), key=lambda kv: (kv[0][0] or "", kv[0][1], kv[0][2])):
        total = 2 * pairs
        text = f"{total} x {_mm(d)} x {_mm(t)} mm disc magnets"
        out.append({"item": item or f"magnet_{_mm(d)}x{_mm(t)}", "diameter": d, "depth": t, "count": total, "text": text})
    return out


def data(planes, contacts, outputs, sizes, catalog) -> dict:
    cuts = []
    for k, plane in enumerate(planes):
        mine = [c for c in contacts if c.cut == k]
        cuts.append(
            {
                "cut": k + 1,
                "plane": plane.label(),
                "normal": list(plane.n),
                "at": plane.c,
                "area_mm2": round(sum(c.region.area for c in mine), 1),
                "connectors": sum(len(c.connectors) for c in mine),
                "joins": [[c.a + 1, c.b + 1] for c in mine],
            }
        )
    return {
        "cuts": cuts,
        "buy": buy_list(contacts),
        "pieces": [
            {"file": o["file"], "size_mm": [round(float(v), 1) for v in s], "rotate": (o.get("print") or {}).get("rotate")}
            for o, s in zip(outputs, sizes)
        ],
    }


if __name__ == "__main__":
    cp.run(main)
