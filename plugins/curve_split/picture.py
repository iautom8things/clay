"""The plan picture: the two pieces pulled apart along the way they slide, the seams drawn on the
part (the ones the cut added dashed), the plug ringed. Drawn with clay_py.look so it matches
Clay's other pictures."""

from __future__ import annotations

import math
import os

import numpy as np
import trimesh

from clay_py import look

PULL = 0.6  # the piece moves this share of its size along the pull direction, at least MIN_PULL
MIN_PULL = 8.0  # mm
TUBE = 0.3  # mm, seam line radius
DASH = 1.5  # mm per dash and per gap of an added seam
SEAM_COLOUR, ADDED_COLOUR, PLUG_COLOUR = "#111827", "#d97706", "#dc2626"


def draw(files: list[str], plan, report, ids, work_dir: str, out: str) -> str:
    d = np.asarray(plan.caps.d, float)
    piece = plan.pieces.piece.vertices
    shift = d * max(MIN_PULL, PULL * float(np.linalg.norm(np.ptp(piece, axis=0))))
    specs = [
        {"id": ids[0], "label": f"{ids[0]} (piece 1)", "stl": files[0], "color": look.PALETTE[0]},
        {"id": ids[1], "label": f"{ids[1]} (piece 2)", "stl": files[1], "color": look.PALETTE[1], "matrix": _move(shift)},
    ]
    drawn = [lp for lp, info in zip(plan.seam.loops, plan.loops) if not info["added"]]
    added = [lp for lp, info in zip(plan.seam.loops, plan.loops) if info["added"]]
    for key, loops, colour, label, dashed in (
        ("seams", drawn, SEAM_COLOUR, "seam", False),
        ("added", added, ADDED_COLOUR, "seam added to free it (dashed)", True),
    ):
        if loops:
            path = os.path.join(work_dir, f"plan_{key}.stl")
            # Each seam on both pieces: on the part where it was, and on the piece pulled away.
            trimesh.util.concatenate([_tube(lp.points + t, dashed) for lp in loops for t in (0.0, shift)]).export(path)
            specs.append({"id": key, "label": label + "s" * (len(loops) > 1 and not dashed), "stl": path, "color": colour})
    plug = report.get("plug")
    if plug is not None:
        path = os.path.join(work_dir, "plan_plug.stl")
        ring = _plug_ring(plug)
        if plug["on"] == "piece":
            ring.apply_translation(shift)
        ring.export(path)
        specs.append({"id": "plug", "label": "plug", "stl": path, "color": PLUG_COLOUR})

    markers = []
    for k, (lp, info) in enumerate(zip(plan.seam.loops, plan.loops)):
        markers.append({"at": lp.points.mean(axis=0).tolist(), "label": str(k + 1), "color": ADDED_COLOUR if info["added"] else SEAM_COLOUR})
    notes = _notes(plan, report, ids)
    objs = look.load_objects(specs)
    look.render(objs, look._views([_facing(d), _across(d, ids[1])]), out,
                size=(1000, 1000), markers=markers, notes=notes)
    return out


def _move(t) -> list[float]:
    m = np.eye(4)
    m[:3, 3] = t
    return m.ravel().tolist()


def _facing(d) -> dict:
    """An iso view from the side the piece slides off to, turned toward the front, so the cut
    face on the part shows beside the piece."""
    toward = math.degrees(math.atan2(d[1], d[0])) if np.hypot(d[0], d[1]) > 0.2 else -90.0
    az = min((toward + 50, toward - 50), key=lambda a: abs((a + 90 + 180) % 360 - 180))
    el = 30 if d[2] < 0.7 else 55
    return {"title": "Plan", "azimuth": round((az + 180) % 360 - 180, 1), "elevation": el}


def _across(d, piece: str) -> dict:
    """A close-up of the piece square to the pull direction, from the front side, so its cut and
    plug show in profile."""
    side = np.cross(d, [0.0, 0.0, 1.0])
    if np.linalg.norm(side) < 0.2:
        side = np.array([0.0, -1.0, 0.0])
    side /= np.linalg.norm(side)
    if side[1] > 0:
        side = -side
    az = math.degrees(math.atan2(side[1], side[0]))
    return {"title": "Piece 2", "azimuth": round(az, 1), "elevation": 15, "fit": [piece]}


def _tube(points, dashed: bool) -> trimesh.Trimesh:
    P = np.asarray(points, float)
    Q = np.roll(P, -1, axis=0)
    along = np.r_[0.0, np.cumsum(np.linalg.norm(Q - P, axis=1))[:-1]]
    parts = []
    for a, b, s in zip(P, Q, along):
        if dashed and int(s // DASH) % 2:
            continue
        if np.linalg.norm(b - a) < 1e-6:
            continue
        parts.append(trimesh.creation.cylinder(radius=TUBE, segment=[a, b], sections=6))
    return trimesh.util.concatenate(parts)


def _plug_ring(plug) -> trimesh.Trimesh:
    """A ring round the plug's base, a little outside it, in the plug's frame."""
    f = plug["frame"]
    O, ex, ey, ax = (np.asarray(f[k], float) for k in ("origin", "x", "y", "axis"))
    ring = np.asarray(plug["outline"], float)
    t = np.roll(ring, -1, axis=0) - np.roll(ring, 1, axis=0)
    t /= np.maximum(np.linalg.norm(t, axis=1, keepdims=True), 1e-12)
    out = ring + 0.6 * np.stack([t[:, 1], -t[:, 0]], axis=1)
    pts = O + out[:, :1] * ex + out[:, 1:] * ey + 0.5 * plug["height"] * ax
    return _tube(pts, False)


def _notes(plan, report, ids) -> list[str]:
    loops = plan.loops
    notes = [f"Seam 1, {loops[0]['length_mm']:.0f} mm long, is the main cut."]
    extra = [str(k + 1) for k in range(1, len(loops))]
    if extra:
        what = "small contacts the cut also frees, glued flat" if any(lp["added"] for lp in loops) else "small contacts, glued flat"
        notes.append(f"Seam{'s' * (len(extra) > 1)} {', '.join(extra)}: {what}.")
    plug = report.get("plug")
    if plug is None:
        notes.append("Planar fill: the cut is glued flat.")
    else:
        carrier = ids[1] if plug["on"] == "piece" else ids[0]
        notes.append(f"Plug on {carrier}: {plug['height']:.1f} mm high, {plug['area_pct']:.0f} % of the cut, "
                     f"{plug['taper']:g}° taper, {plug['gap']:.2f} mm gap.")
    notes.append(f"{ids[1]} slides off along ({', '.join(f'{v:.2f}' for v in plan.caps.d)}).")
    return notes
