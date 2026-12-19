"""Curve split from end to end (docs/PLUGINS.md 8.1): the steps the panel's preview
(`clay-py curve-split`) and the `curve_split` plugin both run, in one place, so Start cut cuts
exactly what Generating showed.

    p = curve_split.params(raw, fit)                    # checked, the gap taken from the fit
    plan = curve_split.Plan("boy.stl", p, name="Boy").build()
    result = curve_split.preview(plan, out_dir)         # 4.3's result, its three files written
    rest, piece, report = curve_split.cut(plan)         # the two pieces, rest first

The piece is marked by `seeds` (part rules plus `keep`, resolved by the part engine as the viewer
previews them) or by `curve` (closed loops of points on the surface; seeds then only choose the
side). Everything is in the part's own frame and deterministic from the STL and the params.

Refusals are `UserError`s (`seams.SeamError`, `caps.Refusal`) whose message is the panel text.
The preview turns them into `{"ok": false, "refusal": {...}}` with whatever was found before
them; the plugin passes them on as its error.
"""

from __future__ import annotations

import fcntl
import hashlib
import importlib.util
import json
import math
import os
import shutil
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from dataclasses import field as dc_field
from pathlib import Path

import manifold3d as mf
import numpy as np

from clay_py import caps as cp
from clay_py import parts, seams
from clay_py import plug as pl
from clay_py import split_connectors as sc
from clay_py.events import UserError, progress

FILLS = ("planar", "bulge", "magnet", "pentagon")
MAGNETS = (*sc.MAGNET_ORDER, "custom")
FITS = ("press", "slip", "free")
SIDES = ("auto", "piece", "rest")
MAX_SEEDS, MAX_LOOPS, MAX_POINTS = 32, 8, 128
MAX_HEIGHT, MAX_TAPER, MAX_AREA, MAX_TOLERANCE = 20.0, 30.0, 75.0, 1.0
MAX_MAGNET_D, MAX_MAGNET_DEPTH, MAX_PEG_SIZE = 25.0, 15.0, 25.0
CONNECTOR_WALL = 1.6  # minimum plastic wall around a magnet pocket or pentagonal socket on a curved cut
CONNECTOR_SKIN = 0.8  # minimum floor thickness behind a pocket or socket
KEEP_FOLDERS = 3  # preview folders kept per object
STALE_TMP_S = 600  # a temp folder this old belongs to a Generating that was stopped
MAX_WHERE = 64  # points a refusal marks, at most
VERSION = 1  # bump when the preview's files or result change shape: old folders stop matching
# The code a preview comes from: a change to it, as `bin/clay update` brings, starts new folders.
CODE = hashlib.sha256(b"".join(Path(m.__file__).read_bytes() for m in (seams, cp, pl, parts))
                      + Path(__file__).read_bytes()).hexdigest()[:16]


# --------------------------------------------------------------------------- params


def params(raw: dict, fit: dict) -> dict:
    """The plugin's params (manifest defaults filled or not) checked and normalised, with
    `gap`, the tolerance the cut uses: `tolerance` when set, else the measured `fit`. A press fit
    is held to the printer's XY error, the least a tapered plug seats at."""
    raw = dict(raw or {})
    seeds = [_seed(s, i) for i, s in enumerate(_list(raw.get("seeds"), "seeds", MAX_SEEDS))]
    curve = [_loop(c, i) for i, c in enumerate(_list(raw.get("curve"), "curve", MAX_LOOPS))]
    if not seeds and not curve:
        raise UserError("Mark the piece to cut off: seeds (points on it) or a curve (a closed loop round it).")
    fill = _choice(raw, "fill", FILLS, "bulge")
    fit_name = _choice(raw, "fit", FITS, "slip")
    plug_on = _choice(raw, "plug_on", SIDES, "auto")
    height = _number(raw, "height", 0.0, 0.0, MAX_HEIGHT)
    if 0 < height < pl.MIN_H:
        raise UserError(f"height must be 0 (auto) or {pl.MIN_H:g} to {MAX_HEIGHT:g} mm, not {height:g}.")
    taper = _number(raw, "taper", pl.TAPER, 0.0, MAX_TAPER)
    area = _number(raw, "area", 0.0, 0.0, MAX_AREA)
    tolerance = _number(raw, "tolerance", 0.0, 0.0, MAX_TOLERANCE)
    magnet = _choice(raw, "magnet", MAGNETS, "magnet_6x2")
    magnet_diameter = _number(raw, "magnet_diameter", 0.0, 0.0, MAX_MAGNET_D)
    magnet_depth = _number(raw, "magnet_depth", 0.0, 0.0, MAX_MAGNET_DEPTH)
    peg_size = _number(raw, "peg_size", 0.0, 0.0, MAX_PEG_SIZE)
    warnings = []
    if tolerance > 0:
        gap = tolerance
    else:
        gap = float((fit or {}).get(fit_name, {"press": 0.05, "slip": 0.2, "free": 0.4}[fit_name]))
        if fit_name == "press" and fill == "bulge" and gap < pl.XY_ERROR:
            warnings.append(f"A press fit uses a {pl.XY_ERROR:.2f} mm gap, the least a tapered plug seats at.")
            gap = pl.XY_ERROR
    return {"seeds": seeds, "curve": curve, "fill": fill, "height": height, "taper": taper, "area": area,
            "fit": fit_name, "tolerance": tolerance, "plug_on": plug_on, "gap": round(gap, 4),
            "magnet": magnet, "magnet_diameter": magnet_diameter, "magnet_depth": magnet_depth,
            "peg_size": peg_size, "warnings": warnings}


def _list(value, what: str, most: int) -> list:
    if value is None:
        return []
    if not isinstance(value, list):
        raise UserError(f"{what} must be a list.")
    if len(value) > most:
        raise UserError(f"{what} takes at most {most} items, it has {len(value)}.")
    return value


def _point(value, what: str) -> list[float]:
    try:
        p = [float(x) for x in value]
    except (TypeError, ValueError):
        p = []
    if len(p) != 3 or not all(math.isfinite(x) for x in p):
        raise UserError(f"{what} must be a point [x, y, z] in mm.")
    return p


def _seed(s, i: int) -> dict:
    """A part rule plus keep. The manifest's defaults for the optional fields (face -1, areas 0,
    hash "") mean "absent": the rule is then the natural part at `at`."""
    if not isinstance(s, dict):
        raise UserError(f"seeds[{i}] must be an object with at.")
    out = {"at": _point(s.get("at"), f"seeds[{i}].at"), "keep": bool(s.get("keep", False))}
    face = s.get("face")
    if isinstance(face, int) and not isinstance(face, bool) and face >= 0:
        out["face"] = face
    for k in ("area_mm2", "part_mm2"):
        v = s.get(k)
        if isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0:
            out[k] = float(v)
    if isinstance(s.get("stl_sha256"), str) and len(s["stl_sha256"]) == 64:
        out["stl_sha256"] = s["stl_sha256"]
    return out


def _loop(c, i: int) -> list[list[float]]:
    if not isinstance(c, list) or not 3 <= len(c) <= MAX_POINTS:
        raise UserError(f"curve[{i}] must be a closed loop of 3 to {MAX_POINTS} points.")
    return [_point(p, f"curve[{i}][{k}]") for k, p in enumerate(c)]


def _choice(raw, key, allowed, default):
    v = raw.get(key, default)
    if v not in allowed:
        raise UserError(f"{key} must be one of {', '.join(allowed)}, not {v!r}.")
    return v


def _number(raw, key, default, lo, hi) -> float:
    v = raw.get(key, default)
    try:
        v = float(v)
    except (TypeError, ValueError):
        raise UserError(f"{key} must be a number.") from None
    if not (math.isfinite(v) and lo <= v <= hi):
        raise UserError(f"{key} must be between {lo:g} and {hi:g}, not {v:g}.")
    return v


# --------------------------------------------------------------------------- the plan


@dataclass
class Plan:
    """Generating curve: everything from the seam to the stops, built step by step so a refusal
    keeps what came before it."""

    stl: str
    p: dict
    name: str = "the part"
    sha256: str = ""
    surface: seams.Surface | None = None
    seam: seams.Seam | None = None
    caps: cp.Caps | None = None
    pieces: cp.Pieces | None = None
    field: pl.Field | None = None
    stops: list = dc_field(default_factory=list)
    auto: dict | None = None
    seeds: list = dc_field(default_factory=list)  # the seeds as followed on this render
    warnings: list = dc_field(default_factory=list)
    seconds: dict = dc_field(default_factory=dict)

    def build(self, report=None) -> Plan:
        """Runs every step; `report(stage, fraction)` hears progress. Raises the first refusal."""
        report = report or (lambda stage, fraction: None)
        clock = _Clock(self.seconds)
        p = self.p
        report("seam", 0.0)
        raw = Path(self.stl).read_bytes()
        self.sha256 = hashlib.sha256(raw).hexdigest()
        triangles = seams.read_stl(self.stl)
        tree = None
        with ThreadPoolExecutor(1) as pool:
            # Seeds need the part engine's tree: it grows while the seam's surface is built.
            grown = pool.submit(parts.prepare, triangles) if p["seeds"] and not p["curve"] else None
            self.surface = seams.surface(triangles, self.name)
            clock("load")
            if grown is not None:
                tree = grown.result()
                tree.sha256 = self.sha256
                clock("parts")
        self.seeds = _snap(self.surface, p["seeds"], self.sha256, tree)
        self.seam = seams.seam(self.surface, seeds=self.seeds, curve=p["curve"] or None, tree=tree, name=self.name)
        self.warnings += p["warnings"] + self.seam.warnings
        clock("seam")
        report("surface", 0.4)
        self.caps = cp.build_caps(self.seam, name=self.name)
        self.warnings += self.caps.warnings
        clock("caps")
        self.pieces = cp.split(self.seam, self.caps, name=self.name)
        clock("split")
        report("room", 0.7)
        self.field = pl.fit_field(self.caps, self.pieces)
        clock("field")
        self.stops = pl.stops(self.field, p["gap"], p["taper"], p["plug_on"])
        self.auto = pl.choose(self.field, self.stops, p["gap"], p["taper"], p["plug_on"], self.name)
        clock("stops")
        report("room", 1.0)
        return self

    @property
    def loops(self) -> list[dict]:
        """Each seam loop (longest first) with its cap: length, area, added, primary."""
        by_loop = {c.index: (k, c) for k, c in enumerate(self.caps.caps)} if self.caps else {}
        out = []
        for i, lp in enumerate(self.seam.loops):
            k, c = by_loop.get(i, (None, None))
            out.append({"length_mm": round(lp.length_mm, 1), "cap_mm2": round(c.area, 1) if c else None,
                        "added": bool(lp.added), "drawn": bool(lp.drawn), "primary": bool(c and c.primary), "cap": k})
        return out


class _Clock:
    def __init__(self, into: dict):
        self.into, self.t = into, time.perf_counter()

    def __call__(self, stage: str):
        now = time.perf_counter()
        self.into[stage] = round(now - self.t, 3)
        self.t = now


def _rule(seed: dict) -> dict:
    return {k: seed[k] for k in ("at", "face", "area_mm2", "part_mm2", "stl_sha256") if k in seed}


def _snap(s: seams.Surface, seeds: list[dict], sha: str, tree) -> list[dict]:
    """Seeds made on another render, or by the agent from a picture, may sit off the surface:
    each is moved onto it when it is within FAR_MM, past the part engine's own reach; farther
    off is refused. With the part engine's tree, each comes back as the full rule this render
    resolves it to (its face, areas and hash), so the seam takes its stored face and the panel
    and a rerun keep the rule as resolved."""
    if not seeds:
        return []
    out = []
    if tree is None:
        close, _, dist = s.project([sd["at"] for sd in seeds])
    for i, sd in enumerate(seeds):
        rule = _rule(sd)
        if not (sd.get("stl_sha256") == sha and "face" in sd):
            q, d = (close[i], dist[i]) if tree is None else parts.closest(tree, sd["at"])[1:]
            if d > seams.FAR_MM:
                raise seams.SeamError("far_point", f"A seed is {d:.1f} mm off {s.name}: put it on the part.", [sd["at"]])
            reach = 0.0 if tree is None else max(parts.FAR_MM, parts.FAR_SHARE * tree.diag)
            if d > reach:
                rule["at"] = [round(float(x), 4) for x in q]
        if tree is not None:
            try:
                rule = parts.follow(tree, rule)[1]
            except ValueError as e:
                raise seams.SeamError("far_point", f"A seed is off {s.name}'s surface: put it on the part.", [sd["at"]]) from e
        out.append({**rule, "keep": bool(sd.get("keep"))})
    return out


# --------------------------------------------------------------------------- the cut


def cut(plan: Plan):
    """The two pieces as trimesh meshes, rest first, faces tagged with their STL face
    (`face_attributes["parent"]`, -1 on faces the cut made), and plug.cut's report."""
    p = plan.p
    if p["fill"] == "planar":
        return pl.cut(plan.seam, plan.caps, plan.field, fill="planar", name=plan.name, pieces=plan.pieces)
    if p["fill"] == "magnet":
        return _cut_magnet(plan)
    if p["fill"] == "pentagon":
        return _cut_pentagon(plan)
    return pl.cut(plan.seam, plan.caps, plan.field, fill="bulge", area=p["area"], height=p["height"], taper=p["taper"],
                  tolerance=p["gap"], plug_on=p["plug_on"], name=plan.name, pieces=plan.pieces, stop_list=plan.stops)


def _best_cap_cell(field: pl.Field, min_inset: float, need_rest: float, need_piece: float):
    """Best (ux, vy, h, margin) cell inside the primary cap meeting inset and both depth needs."""
    gx, gy = field.centres()
    inset = field.layer("inset")
    d_rest = field.layer("depth_rest")
    d_piece = field.layer("depth_piece")
    h = field.layer("height")
    margin = np.minimum(inset - min_inset, np.minimum(d_rest - need_rest, d_piece - need_piece))
    ok = (inset > 0) & (margin >= 0.0)
    if not ok.any():
        return None
    flat = int(np.argmax(np.where(ok, margin, -np.inf)))
    iy, ix = np.unravel_index(flat, margin.shape)
    return float(gx[iy, ix]), float(gy[iy, ix]), float(h[iy, ix]), float(margin[iy, ix]), float(inset[iy, ix])


def _cut_magnet(plan: Plan):
    """Planar curve cut with mirrored cylindrical blind magnet pockets on both halves."""
    p = plan.p
    field = plan.field
    item_id, nom_d, nom_t, pocket_d, pocket_depth, feat = sc.magnet_dimensions(
        p["magnet"],
        diameter=p["magnet_diameter"],
        depth=p["magnet_depth"],
        clearance=p["tolerance"],
        fit_name=p["fit"],
    )
    r = pocket_d / 2.0
    spot = _best_cap_cell(field, r + CONNECTOR_WALL, pocket_depth + CONNECTOR_SKIN, pocket_depth + CONNECTOR_SKIN)
    if spot is None:
        max_inset = float(field.layer("inset").max()) if field.layer("inset").size else 0.0
        raise cp.Refusal(
            "no_magnet_room",
            f"No room in the cut surface for a {nom_d:g} × {nom_t:g} mm magnet pocket "
            f"(widest safe radius {max(0.0, max_inset - CONNECTOR_WALL):.1f} mm): pick a smaller magnet or Planar fill.",
        )
    ux, vy, z_cap, _, inset_here = spot
    O = field.point(ux, vy, z_cap)
    frame = np.column_stack([field.u, field.v, field.d, O])
    cutter = sc.magnet_pocket_cutter(pocket_d, pocket_depth).transform(frame)

    rest_s = cp.Solid.of(mf.Manifold.batch_boolean([plan.pieces.rest.manifold, cutter], mf.OpType.Subtract), [plan.pieces.rest])
    piece_s = cp.Solid.of(mf.Manifold.batch_boolean([plan.pieces.piece.manifold, cutter], mf.OpType.Subtract), [plan.pieces.piece])
    for s, who in ((rest_s, plan.name), (piece_s, "the piece")):
        if len(s.manifold.decompose()) != 1:
            raise cp.Refusal("wall_breach", f"A {nom_d:g} × {nom_t:g} mm magnet pocket would break through {who}: pick a smaller magnet.")
    wall_min = round(inset_here - r, 2)
    report = {
        "fill": "magnet",
        "pull": np.round(plan.caps.d, 6).tolist(),
        "seams": [{"loop": c.index, "primary": c.primary, "cap_mm2": round(c.area, 1), "length_mm": round(c.length, 1)} for c in plan.caps.caps],
        "plug": None,
        "magnet": {
            "item": item_id,
            "diameter": nom_d,
            "depth": nom_t,
            "pocket_d": pocket_d,
            "pocket_depth": pocket_depth,
            "feature": feat,
            "wall_min": wall_min,
            "at": [round(float(x), 4) for x in O],
            "u": [round(float(x), 6) for x in field.u],
            "v": [round(float(x), 6) for x in field.v],
            "d": [round(float(x), 6) for x in field.d],
        },
        "checks": list(plan.pieces.checks) + [
            {"code": "walls", "ok": True, "mm": wall_min, "text": f"Walls at least {wall_min:.1f} mm round the magnet pocket"}
        ],
        "volumes": {"part": round(plan.pieces.volume, 3), "rest": round(rest_s.volume, 3), "piece": round(piece_s.volume, 3)},
        "overlap_mm3": round(cp.overlap(rest_s, piece_s), 4),
        "warnings": list(plan.caps.warnings),
    }
    return rest_s.mesh(), piece_s.mesh(), report


def _cut_pentagon(plan: Plan):
    """Planar curve cut with a self-aligning keyed 5-sided pentagonal peg and matching clearance socket."""
    p = plan.p
    field = plan.field
    clearance = max(0.05, float(p["gap"]))
    max_inset = float(field.layer("inset").max()) if field.layer("inset").size else 0.0
    size = float(p["peg_size"]) if p["peg_size"] > 0 else round(float(np.clip((max_inset - CONNECTOR_WALL) * 1.4, 4.0, 10.0)), 2)
    height = float(p["height"]) if p["height"] > 0 else round(float(np.clip(0.8 * size, 2.5, 5.0)), 2)
    outer_r = sc.pentagon_outer_radius(size, clearance)

    sides = ["piece", "rest"] if p["plug_on"] == "auto" else [p["plug_on"]]
    chosen = None
    for side in sides:
        # Peg on "piece" protrudes along -d into "rest"; peg on "rest" protrudes along +d into "piece".
        need_rest = (height + clearance + CONNECTOR_SKIN) if side == "piece" else 1.0
        need_piece = 1.0 if side == "piece" else (height + clearance + CONNECTOR_SKIN)
        spot = _best_cap_cell(field, outer_r + CONNECTOR_WALL, need_rest, need_piece)
        if spot is not None and (chosen is None or spot[3] > chosen[1][3]):
            chosen = (side, spot)
    if chosen is None:
        raise cp.Refusal(
            "no_pentagon_room",
            f"No room in the cut surface for a {size:g} mm keyed pentagonal peg ({height:g} mm high): "
            "reduce peg size or height, or use Planar fill.",
        )

    side, (ux, vy, z_cap, _, inset_here) = chosen
    O = field.point(ux, vy, z_cap)
    axis = -field.d if side == "piece" else field.d
    e2 = -field.v if side == "piece" else field.v
    frame = np.column_stack([field.u, e2, axis, O])

    peg = sc.pentagon_peg_solid(size, height).transform(frame)
    sock = sc.pentagon_socket_solid(size, height, clearance).transform(frame)
    carrier, host = (plan.pieces.piece, plan.pieces.rest) if side == "piece" else (plan.pieces.rest, plan.pieces.piece)
    carrier2 = cp.Solid.of(mf.Manifold.batch_boolean([carrier.manifold, peg], mf.OpType.Add), [carrier])
    host2 = cp.Solid.of(mf.Manifold.batch_boolean([host.manifold, sock], mf.OpType.Subtract), [host])
    rest_s, piece_s = (host2, carrier2) if side == "piece" else (carrier2, host2)

    for s, who in ((rest_s, plan.name), (piece_s, "the piece")):
        if len(s.manifold.decompose()) != 1:
            raise cp.Refusal("wall_breach", f"A {size:g} mm pentagonal peg would break through {who}: reduce peg size or height.")
    shared = cp.overlap(rest_s, piece_s)
    if shared >= pl.OVERLAP:
        raise cp.Refusal("wall_breach", "The keyed pentagonal peg and socket overlap: increase clearance or reduce peg size.")

    wall_min = round(inset_here - outer_r, 2)
    report = {
        "fill": "pentagon",
        "pull": np.round(plan.caps.d, 6).tolist(),
        "seams": [{"loop": c.index, "primary": c.primary, "cap_mm2": round(c.area, 1), "length_mm": round(c.length, 1)} for c in plan.caps.caps],
        "plug": None,
        "pentagon": {
            "on": side,
            "size": size,
            "height": height,
            "clearance": round(clearance, 3),
            "wall_min": wall_min,
        },
        "checks": list(plan.pieces.checks) + [
            {"code": "walls", "ok": True, "mm": wall_min, "text": f"Walls at least {wall_min:.1f} mm round the pentagonal socket"},
            {"code": "seat", "ok": True, "mm": round(clearance, 2), "text": f"{clearance:.2f} mm clearance round the pentagonal peg"},
        ],
        "volumes": {"part": round(plan.pieces.volume, 3), "rest": round(rest_s.volume, 3), "piece": round(piece_s.volume, 3)},
        "overlap_mm3": round(shared, 4),
        "warnings": list(plan.caps.warnings),
    }
    return rest_s.mesh(), piece_s.mesh(), report


def checks(plan: Plan, printer: dict | None = None) -> list[dict]:
    """The panel's checklist: the planar cut's own checks, then the plug's walls and seat, and
    whether both pieces fit the printer."""
    out = [dict(c) for c in plan.pieces.checks]
    auto, gap = plan.auto, plan.p["gap"]
    if auto["fill"] == "bulge":
        s = plan.stops[auto["stop"] - 1]
        out.append({"code": "walls", "ok": True, "mm": round(s.wall, 2), "text": f"Walls at least {s.wall:.1f} mm round the socket"})
    else:
        out.append({"code": "walls", "ok": False, "text": auto["why"]})
    seats = gap >= pl.XY_ERROR - 1e-9
    out.append({"code": "seat", "ok": seats, "mm": gap,
                "text": f"{gap:.2f} mm gap round the plug" if seats else f"A gap under {pl.XY_ERROR:.2f} mm won't let the plug seat."})
    room = (printer or {}).get("room") or (printer or {}).get("usable")
    if room:
        title = (printer.get("title") or printer.get("id") or "printer").replace("Bambu Lab ", "")
        title = title.upper() if title.islower() else title
        sizes = [np.ptp(s.vertices, axis=0) for s in (plan.pieces.rest, plan.pieces.piece)]
        fits = all(np.all(np.sort(z) <= np.sort(np.asarray(room, float)[:3]) + 1e-6) for z in sizes)
        out.append({"code": "fits", "ok": bool(fits), "text": f"Both pieces fit the {title}" if fits else f"A piece is too big for the {title}"})
    return out


# --------------------------------------------------------------------------- the preview


def key(sha: str, p: dict, name: str, printer: dict | None = None) -> str:
    """The preview folder's name: the STL's hash and everything the preview depends on, the code
    and the printer the checklist names included."""
    printer = {k: v for k, v in (printer or {}).items() if k in ("id", "title", "room", "usable")}
    body = {"v": VERSION, "code": CODE, "stl": sha, "name": name, "printer": printer, **{k: v for k, v in p.items() if k != "warnings"}}
    return hashlib.sha256(json.dumps(body, sort_keys=True, separators=(",", ":")).encode()).hexdigest()[:16]


def preview(plan: Plan, folder, printer: dict | None = None) -> dict:
    """Writes piece.bin, caps.bin and field.bin into `folder` and returns 4.3's result."""
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    seam, caps_ = plan.seam, plan.caps
    (folder / "piece.bin").write_bytes(np.asarray(seam.stl_piece, np.uint8).tobytes())
    tris, ranges = caps_.triangles()
    (folder / "caps.bin").write_bytes(np.ascontiguousarray(tris, "<f4").tobytes())
    (folder / "field.bin").write_bytes(np.ascontiguousarray(plan.field.layers, "<f4").tobytes())
    return {
        "ok": True,
        "sha256": plan.sha256,
        "piece": _piece(plan),
        "seams": _seams(plan),
        "attached": bool(seam.attached),
        "pull": _r(caps_.d, 6),
        "caps": {"file": "caps.bin", "triangles": len(tris), "ranges": [list(r) for r in ranges]},
        "field": {"file": "field.bin", **plan.field.describe()},
        "stops": [s.as_dict() for s in plan.stops],
        "auto": plan.auto,
        "checks": checks(plan, printer),
        "seeds": plan.seeds,
        "warnings": list(dict.fromkeys(plan.warnings)),
    }


def _piece(plan: Plan) -> dict:
    s, on = plan.surface, np.asarray(plan.seam.stl_piece, bool)
    area = s.farea * s.live
    size = np.ptp(plan.pieces.piece.vertices, axis=0) if plan.pieces else np.ptp(s.V[np.unique(s.F[on])], axis=0)
    return {"file": "piece.bin", "count": int(on.sum()), "size": _r(size, 1), "share": round(float(area[on].sum() / area.sum()), 4)}


def _seams(plan: Plan) -> list[dict]:
    return [{**info, "points": _r(lp.points, 4)} for info, lp in zip(plan.loops, plan.seam.loops)]


def _r(a, k: int):
    return np.round(np.asarray(a, float), k).tolist()


def refusal(e: UserError) -> dict:
    where = np.asarray(getattr(e, "where", np.zeros((0, 3))), float).reshape(-1, 3)
    where = where[:: max(1, math.ceil(len(where) / MAX_WHERE))]
    out = {"code": getattr(e, "code", "refused"), "text": str(e), "where": _r(where, 3)}
    data = getattr(e, "data", None) or {}
    return {**out, **{k: v for k, v in data.items() if k != "tried"}}


def run_cli(spec_path: str) -> dict:
    """`clay-py curve-split`: the request from `--spec`, the result of docs/PLUGINS.md 8.1. Files
    go in `out_dir/<key>/`; a folder already there for the same STL and params is reused, and only
    the newest KEEP_FOLDERS stay. Runs for one key take turns, so the second reuses the first's."""
    req = json.loads(Path(spec_path).read_text())
    if "producer" in req:
        return _producer_cli(req)
    for k in ("stl", "out_dir"):
        if not isinstance(req.get(k), str) or not req[k]:
            raise UserError(f"The request needs {k}.")
    if not os.path.isfile(req["stl"]):
        raise UserError(f"No STL at {req['stl']}.")
    name = req.get("name") or "the part"
    p = params(req.get("params") or {}, req.get("fit") or {})
    sha = hashlib.sha256(Path(req["stl"]).read_bytes()).hexdigest()
    k = key(sha, p, name, req.get("printer"))
    out_dir = Path(req["out_dir"])
    out_dir.mkdir(parents=True, exist_ok=True)
    with open(out_dir / f".{k}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _generate(req, p, name, k, out_dir)


def _producer_cli(req):
    """The host's registered request invokes the real producer exactly once."""
    from clay_py import cut_candidate

    producer = req["producer"]
    request = producer["request"]
    deadline = cut_candidate.request_deadline(request)
    if request.get("mode") != "plan" or request.get("plugin", {}).get("id") != "curve_split":
        raise UserError("Curve preview needs the registered curve_split planning request.")
    plugin = Path(request["plugin"]["dir"]).resolve()
    manifest_path = plugin / "manifest.json"
    cut_candidate.asset(manifest_path, "manifest.json", "plugin", sha256=producer["manifest_sha256"], deadline=deadline)
    manifest = json.loads(manifest_path.read_bytes())
    entry = plugin / manifest["runtime"]["entry"]
    if entry.absolute() != Path(producer["entry"]).resolve():
        raise UserError("Registered curve producer entry changed.")
    cut_candidate.asset(entry, "main.py", "plugin", sha256=producer["entry_sha256"], deadline=deadline)
    sdk = Path(producer["sdk"]).resolve()
    cut_candidate.asset(sdk, "clay_plugin.py", "sdk", sha256=producer["sdk_sha256"], deadline=deadline)
    saved_path = list(sys.path)
    saved_modules = {name: sys.modules.pop(name, None) for name in ("picture", "clay_plugin")}
    try:
        sys.path[:0] = [str(plugin), str(sdk.parent)]
        spec = importlib.util.spec_from_file_location("_clay_registered_curve_split", entry)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        try:
            result = module.cc.plain_record(module.main(request))
        except module.cp.UserError as error:
            if isinstance(error.__cause__, UserError):
                return _producer_refusal(req, error.__cause__)
            raise
    finally:
        sys.path[:] = saved_path
        for name, previous in saved_modules.items():
            sys.modules.pop(name, None)
            if previous is not None:
                sys.modules[name] = previous
    descriptor = result["candidate"]
    envelope = request["context"].get("cut_candidate", {})
    cut_candidate.lookup(Path(descriptor["dir"]).parent, descriptor["id"],
                         manifest_sha256=descriptor["manifest_sha256"], deadline=envelope.get("deadline"))
    overlays = result["curve_preview"]
    key_ = descriptor["id"][:16]
    out_dir = Path(req["out_dir"])
    with cut_candidate._root(out_dir, create=True):
        pass
    tmp = Path(tempfile.mkdtemp(prefix=f".{key_}-", dir=out_dir))
    try:
        for name in ("piece.bin", "caps.bin", "field.bin"):
            retained = next(item for item in descriptor["assets"] if item["file"] == "preview/" + name)
            source = Path(descriptor["dir"]) / retained["file"]
            # Copy retained bytes, after publication and before the overlay pruner.
            with cut_candidate._root(source.parent) as (source_fd, _), cut_candidate._file(source_fd, source.name) as source_file:
                with cut_candidate._root(tmp) as (target_fd, _), cut_candidate._file(target_fd, name, create=True) as target:
                    sha, size = cut_candidate._transfer(source_file, cut_candidate._Budget(envelope.get("deadline"), None), target,
                                                       label=retained["file"])
            if sha != retained["sha256"] or size != retained["size"]:
                raise UserError("Retained curve preview bytes changed during transfer.")
        response = {**overlays, "key": key_, "candidate": descriptor, "producer_result": result}
        (tmp / "result.json").write_text(json.dumps(response, allow_nan=False, sort_keys=True))
        folder = out_dir / key_
        # Actual capture is currently unavailable. This path always invokes the
        # producer; an old cached success never authorizes current-request reuse.
        with cut_candidate._root(out_dir) as (fd, _), cut_candidate._publication_lock(fd, cut_candidate._Budget(envelope.get("deadline"), None)):
            if folder.exists():
                if folder.is_symlink():
                    raise UserError("Curve preview destination is a symlink.")
                shutil.rmtree(folder)
            os.rename(tmp, folder)
        _prune(out_dir)
        return {**response, "dir": str(folder), "reused": False}
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _producer_refusal(req, error):
    from clay_py import cut_candidate

    out = Path(req["out_dir"])
    with cut_candidate._root(out, create=True):
        pass
    key_ = hashlib.sha256(json.dumps(req, sort_keys=True, allow_nan=False).encode()).hexdigest()[:16]
    result = {"ok": False, "refusal": refusal(error), "key": key_, "warnings": [],
              "candidate_unavailable": "final producer refused before a complete result existed"}
    tmp = Path(tempfile.mkdtemp(prefix=f".{key_}-", dir=out))
    try:
        (tmp / "result.json").write_text(json.dumps(result, allow_nan=False, sort_keys=True))
        folder = out / key_
        os.rename(tmp, folder)
        _prune(out)
        return {**result, "dir": str(folder), "reused": False}
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _generate(req: dict, p: dict, name: str, k: str, out_dir: Path) -> dict:
    folder = out_dir / k
    cached = folder / "result.json"
    if cached.is_file():
        result = json.loads(cached.read_text())
        os.utime(folder)
        return {**result, "dir": str(folder.resolve()), "reused": True}

    plan = Plan(req["stl"], p, name)
    tmp = Path(tempfile.mkdtemp(prefix=f".{k}-", dir=out_dir))
    tmp.chmod(0o755)
    try:
        try:
            plan.build(lambda stage, fraction: progress(stage, fraction))
            result = preview(plan, tmp, req.get("printer"))
        except UserError as e:
            result = _refused(plan, tmp, e)
        result = {"key": k, **result, "seconds": plan.seconds}
        (tmp / "result.json").write_text(json.dumps(result, sort_keys=True))
        if folder.exists():
            shutil.rmtree(folder)
        os.replace(tmp, folder)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    _prune(out_dir)
    return {**result, "dir": str(folder.resolve()), "reused": False}


def _refused(plan: Plan, folder: Path, e: UserError) -> dict:
    """A refusal with what was found before it: the piece and its seams when the seam was."""
    out = {"ok": False, "sha256": plan.sha256, "refusal": refusal(e), "warnings": list(dict.fromkeys(plan.warnings))}
    if plan.seam is not None:
        (folder / "piece.bin").write_bytes(np.asarray(plan.seam.stl_piece, np.uint8).tobytes())
        out.update(piece=_piece(plan), seams=_seams(plan), attached=bool(plan.seam.attached), seeds=plan.seeds)
    return out


def _prune(out_dir: Path) -> None:
    """The newest KEEP_FOLDERS previews stay. A stopped Generating leaves its temp folder and
    lock file behind: they go once they are STALE_TMP_S old."""
    folders = [d for d in out_dir.iterdir() if d.is_dir() and not d.name.startswith(".") and (d / "result.json").is_file()]
    folders.sort(key=lambda d: (d.stat().st_mtime, d.name), reverse=True)
    for d in folders[KEEP_FOLDERS:]:
        shutil.rmtree(d, ignore_errors=True)
    old = time.time() - STALE_TMP_S
    for d in out_dir.glob(".*"):
        if d.name == ".publish.lock":
            continue
        if d.stat().st_mtime >= old:
            continue
        if d.is_dir():
            shutil.rmtree(d, ignore_errors=True)
        else:
            d.unlink(missing_ok=True)
