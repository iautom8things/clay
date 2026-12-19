"""Fastener check: does every copy of every piece of hardware sit in real holes, and does
something grip every screw, deep enough, without bottoming out or poking through?

Contract in docs/ASSEMBLY.md 2.4. Everything is in mm, world frame, at t = 0. Each copy is
measured along its own axis (+Z of its frame, pointing out of the hole the way it came in):

- the parts' material along the axis, sampled on a ring of rays just outside the hole, so
  the hole itself doesn't hide the part;
- the interference of the item's core (threads at the core diameter, every surface pulled
  in by 0.1 mm) with each printed part, which a missing or undersized hole shows;
- the thinnest wall around the hole, from rays out of the axis at 12 angles, 1 mm apart.

Then screws are paired with the nut or insert on their axis, and the issues of 2.4 come out
in the shared issue shape of section 1, one per hardware object, part and code.
"""

import json
import math
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
from manifold3d import Manifold, OpType

from clay_py.events import UserError, log, progress
from clay_py.negative import load_solid, matrix

GRIP = {"tap", "pilot", "thread", "insert", "trap", "slot", "press", "glue", "captive"}
THREADS = {"tap", "pilot", "thread"}
CONTACT_MM3 = 0.3  # more interference than this per copy is a missing hole
SHRINK = 0.1  # every surface of the item's core pulled in by this
RING = 8  # rays around the axis that sample the material
RING_SOLID = 0.75  # the share of them that must hit material for it to count
STEP = 0.1  # mm along the axis
WALL_ANGLES = 12
WALL_STEP = 1.0
WALL_INSERT = 1.6
WALL_OTHER = 1.2
PAIR_LATERAL = 3.0  # a nut or insert this close to a screw's axis is meant for it
PAIR_ANGLE = 10.0
MISALIGNED_MM = 0.3
MISALIGNED_DEG = 2.0
SEGMENTS = 24


@dataclass
class Part:
    id: str
    role: str
    solid: Manifold
    box: np.ndarray


@dataclass
class Copy:
    hw: dict
    n: int
    m: np.ndarray

    @property
    def origin(self) -> np.ndarray:
        return self.m[:3, 3]

    @property
    def axis(self) -> np.ndarray:
        return self.m[:3, 2] / np.linalg.norm(self.m[:3, 2])

    def point(self, z: float) -> np.ndarray:
        return self.origin + self.axis * z

    def lateral(self) -> tuple[np.ndarray, np.ndarray]:
        x = self.m[:3, 0] / np.linalg.norm(self.m[:3, 0])
        return x, np.cross(self.axis, x)


@dataclass
class Measure:
    """One copy against one part."""

    part: str
    feature: str | None
    material: list = field(default_factory=list)  # [[z0, z1], ...] in the copy's frame
    wall: float | None = None
    engage: float = 0.0
    interference: float = 0.0


# --- the item ----------------------------------------------------------------------------


def kind(hw) -> str:
    return hw["item"]["kind"]


def dims(hw) -> dict:
    return hw["item"].get("dims") or {}


def length(hw) -> float:
    return float(hw.get("length") or 0)


def extent(hw) -> tuple[float, float]:
    """The item's z range in its own frame (ASSEMBLY.md 2.2)."""
    d, L, k, p = dims(hw), length(hw), kind(hw), hw.get("params") or {}
    if k in ("screw", "wood_screw"):
        flat = hw["item"]["render"]["params"].get("head") == "flat"
        return (-L, 0.0 if flat else float(d.get("head_h", 0)))
    if k == "insert":
        return (-d["length"], 0.0)
    if k == "nut":
        return (-d["m"], 0.0)
    if k == "washer":
        return (0.0, d["t"])
    if k == "magnet":
        return (-d["t"], 0.0)
    if k == "bearing":
        return (0.0, d["w"])
    if k == "pin":
        return (-L / 2, L / 2)
    if k == "spring":
        return (0.0, float(p.get("free_length", 15)))
    return (-L, 0.0)


def radius(hw) -> float:
    d, k, p = dims(hw), kind(hw), hw.get("params") or {}
    if k == "nut":
        return d["s"] / 2 / math.cos(math.pi / 6)
    if k in ("washer", "bearing"):
        return d["od"] / 2
    if k == "spring":
        return float(p.get("od", 6)) / 2
    if k == "insert":
        return d["hole_d"] / 2
    return float(hw["item"].get("d") or d.get("d") or 3) / 2


def _cyl(r0: float, r1: float, z0: float, z1: float, segments: int = SEGMENTS) -> Manifold | None:
    if z1 - z0 <= 1e-6 or max(r0, r1) <= 0:
        return None
    return Manifold.cylinder(z1 - z0, max(r0, 0.0), max(r1, 0.0), segments).translate((0, 0, z0))


def core(hw) -> Manifold | None:
    """The item's core in its own frame: threads at the core diameter, pulled in by SHRINK.
    This is what must never cut into a printed part."""
    d, k, L, s, p = dims(hw), kind(hw), length(hw), SHRINK, hw.get("params") or {}
    pieces = []
    if k in ("screw", "wood_screw"):
        r = hw["item"]["render"]["params"]
        rc = d["core_d"] / 2 - s
        if r.get("head") == "flat":
            hh = d["head_h"]
            pieces += [_cyl(hw["item"]["d"] / 2 - s, d["head_d"] / 2 - s, -hh, -s), _cyl(rc, rc, -L + 0.3, -hh)]
        else:
            pieces += [_cyl(d["head_d"] / 2 - s, d["head_d"] / 2 - s, s, d["head_h"]), _cyl(rc, rc, -L + 0.3, -s)]
    elif k == "insert":
        pieces.append(_cyl(d["hole_d"] / 2 - s, d["hole_d"] / 2 - s, -d["length"] + s, -s))
    elif k == "nut":
        rr = (d["s"] - 2 * s) / 2 / math.cos(math.pi / 6)
        hexagon = _cyl(rr, rr, -d["m"] + s, -s, 6)
        pieces.append(hexagon.rotate((0, 0, 30)) if hexagon else None)
    elif k == "washer":
        pieces.append(_cyl(d["od"] / 2 - s, d["od"] / 2 - s, s, d["t"] - s))
    elif k == "magnet":
        pieces.append(_cyl(d["d"] / 2 - s, d["d"] / 2 - s, -d["t"] + s, -s))
    elif k == "bearing":
        pieces.append(_cyl(d["od"] / 2 - s, d["od"] / 2 - s, s, d["w"] - s))
    elif k == "pin":
        pieces.append(_cyl(d["d"] / 2 - s, d["d"] / 2 - s, -L / 2 + s, L / 2 - s))
    elif k == "spring":
        od, wire, free = float(p.get("od", 6)), float(p.get("wire", 0.6)), float(p.get("free_length", 15))
        outer, inner = _cyl(od / 2 - s, od / 2 - s, s, free - s), _cyl(od / 2 - wire + s, od / 2 - wire + s, s - 1, free + 1)
        pieces.append(outer - inner if outer and inner else outer)
    pieces = [x for x in pieces if x is not None]
    return Manifold.batch_boolean(pieces, OpType.Add) if pieces else None


def hole_radius(hw, shapes) -> float:
    """How far out of the axis the hole goes: the ring samples just outside it."""
    r = radius(hw)
    for sh in shapes or []:
        if sh[0] == "cyl":
            r = max(r, sh[1] / 2)
        elif sh[0] == "cone":
            r = max(r, sh[1] / 2)
        elif sh[0] in ("hex", "hexslot"):
            r = max(r, sh[1] / 2 / math.cos(math.pi / 6))
        elif sh[0] == "thread":  # BOSL2 adds 4 * slop to the diameter
            r = max(r, sh[1] / 2 + 2 * sh[6])
    return r


# --- sampling ----------------------------------------------------------------------------


def _segment_hits(solid: Manifold, a: np.ndarray, b: np.ndarray) -> list[float]:
    length = float(np.linalg.norm(b - a))
    hits = sorted(h.distance * length for h in solid.ray_cast(tuple(a), tuple(b)))
    out = []
    for t in hits:  # a ray through an edge reports both triangles
        if not out or t - out[-1] > 1e-5:
            out.append(t)
    return out


def intervals_on_line(solid: Manifold, start: np.ndarray, direction: np.ndarray, reach: float) -> list[tuple[float, float]]:
    """Solid intervals [t0, t1] of the segment start + direction * t, t in [0, reach], with
    `start` outside the solid."""
    hits = _segment_hits(solid, start, start + direction * reach)
    return [(hits[i], hits[i + 1]) for i in range(0, len(hits) - 1, 2)]


def material(copy: Copy, part: Part, r: float, z_lo: float, z_hi: float) -> list[list[float]]:
    """Where `part` is solid along the copy's axis, z in the copy's frame within [z_lo, z_hi]:
    sampled on RING rays at radius r, solid where most of them are."""
    corners = np.array([[x, y, z] for x in part.box[:, 0] for y in part.box[:, 1] for z in part.box[:, 2]])
    far = float(np.max(np.abs((corners - copy.origin) @ copy.axis))) + 10.0
    top = max(far, z_hi + 10.0)
    reach = top - min(-far, z_lo - 10.0)
    zs = np.arange(z_lo, z_hi + STEP / 2, STEP)
    counts = np.zeros(len(zs))
    faces = []  # every surface crossing, to put the interval ends exactly on a face
    ex, ey = copy.lateral()
    for k in range(RING):
        a = 2 * math.pi * k / RING
        start = copy.point(top) + r * (math.cos(a) * ex + math.sin(a) * ey)
        for t0, t1 in intervals_on_line(part.solid, start, -copy.axis, reach):
            counts += (zs <= top - t0) & (zs >= top - t1)
            faces += [top - t0, top - t1]
    solid = counts >= RING * RING_SOLID
    faces = np.array(faces)

    def snap(z):
        if len(faces):
            near = faces[np.abs(faces - z) <= 1.5 * STEP]
            if len(near):
                return round(float(near[np.argmin(np.abs(near - z))]), 2)
        return round(float(z), 2)

    out, begin = [], None
    for z, s in zip(zs, solid, strict=True):
        if s and begin is None:
            begin = z
        if not s and begin is not None:
            out.append([snap(begin), snap(z - STEP)])
            begin = None
    if begin is not None:
        out.append([snap(begin), round(float(zs[-1]), 2)])
    return out


def overlap(intervals, lo: float, hi: float) -> float:
    return sum(max(0.0, min(hi, b) - max(lo, a)) for a, b in intervals)


def min_wall(copy: Copy, part: Part, spans) -> float | None:
    """The thinnest wall around the hole: rays out of the axis, WALL_ANGLES around, every
    WALL_STEP along the spans where the part is solid, keeping clear of the span's faces.
    Each angle's wall is its median over the heights, so a ray grazing a sloped or wavy
    face doesn't read as a thin wall, while a hole too close to an edge (thin at one angle
    all the way down) does."""
    ex, ey = copy.lateral()
    reach = float(np.linalg.norm(part.box[1] - part.box[0])) + 10.0
    zs = [float(z) for a0, a1 in spans for z in np.arange(a0 + WALL_STEP / 2, a1 - WALL_STEP / 4, WALL_STEP)]
    if not zs:
        zs = [(a0 + a1) / 2 for a0, a1 in spans]
    per_angle = []
    for k in range(WALL_ANGLES):
        a = 2 * math.pi * k / WALL_ANGLES
        out = (math.cos(a) * ex + math.sin(a) * ey) * reach
        walls = []
        for z in zs:
            centre = copy.point(z)
            hits = _segment_hits(part.solid, centre, centre + out)
            if len(hits) >= 2 and len(hits) % 2 == 0:  # odd: the axis is in material, no hole here
                walls.append(hits[1] - hits[0])
        if walls:
            per_angle.append(float(np.median(walls)))
    return round(min(per_angle), 2) if per_angle else None


# --- the check ---------------------------------------------------------------------------


def _load_parts(spec) -> list[Part]:
    parts = []
    for p in spec.get("parts") or []:
        solid, note = load_solid(p["stl"])
        if note:
            log(f"{p['id']}: {note}")
        m = matrix(p.get("matrix") or np.eye(4).ravel(), f"part {p['id']} matrix")
        solid = solid.transform(m[:3, :])
        parts.append(Part(id=p["id"], role=p.get("role", "part"), solid=solid, box=np.array(solid.bounding_box()).reshape(2, 3)))
    return parts


def _copies(spec) -> list[Copy]:
    copies = []
    for hw in spec.get("hardware") or []:
        for n, m in enumerate(hw.get("copies") or []):
            copies.append(Copy(hw=hw, n=n, m=matrix(m, f"{hw['id']} copy {n + 1}")))
    return copies


def _near(copy: Copy, part: Part, margin: float) -> bool:
    lo, hi = extent(copy.hw)
    pts = np.array([copy.point(lo), copy.point(hi)])
    a, b = pts.min(axis=0) - margin, pts.max(axis=0) + margin
    return bool(np.all(a <= part.box[1]) and np.all(b >= part.box[0]))


def measure(copy: Copy, parts: list[Part]) -> list[Measure]:
    hw = copy.hw
    lo, hi = extent(hw)
    shapes = hw.get("shapes") or {}
    holes = hw.get("holes") or {}
    item_core = core(hw)
    placed = item_core.transform(copy.m[:3, :]) if item_core else None
    out = []
    for part in parts:
        feature = holes.get(part.id)
        if not feature and not _near(copy, part, radius(hw) + 2):
            continue
        # Outside its own hole; a part it has no feature in may hold a neighbour's
        # bigger hole on the same axis (an insert's), so sample further out there.
        r = hole_radius(hw, shapes.get(part.id)) + (0.5 if feature else 1.0)
        mat = material(copy, part, r, lo - 2, hi + 2)
        span = [[max(a, lo), min(b, hi)] for a, b in mat if min(b, hi) > max(a, lo)]
        inter = 0.0
        if placed is not None and part.role != "context":
            inter = float((placed ^ part.solid).volume())
        if not feature and not span and inter <= 0:
            continue
        msr = Measure(part=part.id, feature=feature, material=mat, interference=round(inter, 2))
        if feature and span and part.role != "context":
            msr.wall = min_wall(copy, part, span)
        msr.engage = round(overlap(span, *thread_region(hw)), 2) if feature in THREADS or part.role == "context" else 0.0
        if kind(hw) == "insert" and feature == "insert":
            msr.engage = round(overlap(span, lo, hi), 2)
        out.append(msr)
    return out


def thread_region(hw) -> tuple[float, float]:
    L = length(hw)
    if hw["item"]["render"]["params"].get("head") == "flat":
        return (-L, -dims(hw).get("head_h", 0))
    return (-L, 0.0)


def pair(screw: Copy, candidates: list[Copy]):
    """The nut or insert on the screw's axis meant for it: (copy, lateral mm, angle deg, z) or None."""
    best = None
    L = length(screw.hw)
    for c in candidates:
        cos = float(np.clip(abs(np.dot(screw.axis, c.axis)), -1, 1))
        angle = math.degrees(math.acos(cos))
        if angle > PAIR_ANGLE:
            continue
        rel = c.origin - screw.origin
        z = float(np.dot(rel, screw.axis))
        lateral = float(np.linalg.norm(rel - z * screw.axis))
        if lateral > PAIR_LATERAL or not (-L - 5 <= z <= 5):
            continue
        if best is None or lateral < best[1]:
            best = (c, lateral, angle, z)
    return best


def fasteners(spec_path, out_dir) -> dict:
    spec = json.loads(Path(spec_path).read_text())
    Path(out_dir).mkdir(parents=True, exist_ok=True)
    parts = _load_parts(spec)
    copies = _copies(spec)
    if not copies:
        return {"fasteners": [], "issues": []}

    measures = {}
    for i, c in enumerate(copies):
        progress("measuring", i / len(copies))
        measures[(c.hw["id"], c.n)] = measure(c, parts)

    receivers = [c for c in copies if kind(c.hw) in ("nut", "insert")]
    findings: dict = {}  # (code, hw id, part or None) -> {"copies": [...], ...}

    def add(code, copy, part=None, **info):
        f = findings.setdefault((code, copy.hw["id"], part), {"copies": [], "info": [], "copy": copy})
        f["copies"].append(copy.n + 1)
        f["info"].append(info)

    rows = []
    for c in copies:
        hw, ms = c.hw, measures[(c.hw["id"], c.n)]
        paired = pair(c, [r for r in receivers if r.hw["id"] != hw["id"]]) if kind(hw) in ("screw", "wood_screw") else None
        jammed = set()

        if paired:
            other, lateral, angle, z = paired
            if lateral > MISALIGNED_MM or angle > MISALIGNED_DEG:
                add("misaligned", c, other=other.hw["id"], lateral=lateral, angle=angle)
            L, d = length(hw), dims(other.hw)
            if kind(other.hw) == "insert":
                ins = d["length"]
                engaged = overlap([[z - ins, z]], -L, 0.0)
                if engaged < 0.8 * ins:
                    add("short_engagement", c, other=other.hw["id"], engage=engaged, need=0.8 * ins, into="insert")
                depth = (other.hw["item"]["features"]["insert"]["depth"])
                if -L < z - depth - 0.05:
                    grip = next((p for p, f in (other.hw.get("holes") or {}).items() if f == "insert"), None)
                    if grip and not (hw.get("holes") or {}).get(grip):
                        add("bottoms_out", c, grip, past=(z - depth) + L, other=other.hw["id"])
                        jammed.add(grip)
            else:
                m, pitch = d["m"], d.get("pitch", 0.5)
                past = (z - m) - (-L)
                if past < pitch:
                    add("short_engagement", c, other=other.hw["id"], engage=max(0.0, overlap([[z - m, z]], -L, 0.0)), need=m + pitch, into="nut")

        for msr in ms:
            if msr.interference > CONTACT_MM3 and msr.part not in jammed:
                add("hole_missing", c, msr.part, mm3=msr.interference, feature=msr.feature)
            if msr.wall is not None:
                limit = WALL_INSERT if kind(hw) == "insert" else WALL_OTHER
                if msr.wall < limit:
                    add("thin_wall", c, msr.part, wall=msr.wall, limit=limit)

        if not ms or all(not m.material and m.interference <= 0 for m in ms):
            add("floating", c)
        elif kind(hw) in ("screw", "wood_screw"):
            _screw_checks(c, ms, paired, add)

        rows.append({
            "id": hw["id"], "copy": c.n + 1,
            "axis": [round(float(v), 4) for v in c.axis], "at": [round(float(v), 3) for v in c.origin],
            "parts": [{"id": m.part, "feature": m.feature, "material_mm": m.material, "min_wall_mm": m.wall,
                       "engage_mm": m.engage, "interference_mm3": m.interference} for m in ms],
            "pair": paired[0].hw["id"] if paired else None,
        })

    progress("done", 1.0)
    issues = [_issue(code, hw_id, part, f, spec) for (code, hw_id, part), f in findings.items()]
    issues.sort(key=lambda i: ({"error": 0, "warning": 1, "info": 2}[i["severity"]], i["objects"][0], i["code"]))
    return {"fasteners": rows, "issues": issues}


def _screw_checks(c: Copy, ms: list[Measure], paired, add) -> None:
    hw, L = c.hw, length(c.hw)
    d = float(hw["item"]["d"])
    features = {m.part: m.feature for m in ms}
    grip = [m for m in ms if m.feature in THREADS]
    wood = [m for m in ms if m.feature is None and m.engage > 0 and kind(hw) == "wood_screw"]
    # the wood a wood screw goes into counts as its grip
    context_engage = sum(m.engage for m in ms if m.engage > 0 and m.feature is None)

    if not grip and not paired and not (kind(hw) == "wood_screw" and context_engage > 0):
        last = None
        for m in ms:
            if m.material:
                lowest = min(a for a, _ in m.material)
                if last is None or lowest < last[1]:
                    last = (m.part, lowest)
        add("no_thread", c, last[0] if last else None, features=features)

    for m in grip + wood:
        need = hw["item"]["features"].get(m.feature or "pilot", {}).get("min_engage") or (2.5 * d if kind(hw) == "wood_screw" else 2 * d)
        if m.engage < need - 0.05:
            add("short_engagement", c, m.part, engage=m.engage, need=need, into=m.feature or "wood")

    solid = [a for m in ms for a, _ in m.material if m.material]
    if solid:
        lowest = min(solid)
        allowance = 0.3
        if paired and kind(paired[0].hw) == "nut":
            nut_bottom = paired[3] - dims(paired[0].hw)["m"]
            lowest = min(lowest, nut_bottom)
            allowance = 3 * dims(paired[0].hw).get("pitch", 0.5) + 1.5
        elif paired and kind(paired[0].hw) == "insert":
            # past the insert's hole is bottoms_out's business, not this one
            lowest = min(lowest, paired[3] - paired[0].hw["item"]["features"]["insert"]["depth"])
        if -L < lowest - allowance:
            add("protrudes", c, None, by=lowest - (-L))


def _stock(hw, want_min: float, want_max: float):
    lengths = [x["mm"] for x in hw["item"].get("lengths") or []]
    fits = [x for x in lengths if want_min - 1e-6 <= x <= want_max + 1e-6]
    return fits


def _fmt(x: float) -> str:
    return f"{x:.1f}".rstrip("0").rstrip(".")


def _label(hw, length_mm) -> str:
    for x in hw["item"].get("lengths") or []:
        if abs(x["mm"] - length_mm) < 1e-6:
            return x["label"]
    return f"{_fmt(length_mm)} mm"


SEVERITY = {
    "hole_missing": "error", "no_thread": "error", "short_engagement": "error", "bottoms_out": "error",
    "protrudes": "warning", "thin_wall": "warning", "misaligned": "error", "floating": "warning",
    "stock_length": "warning",
}


def _issue(code, hw_id, part, f, spec) -> dict:
    copy, infos, n = f["copy"], f["info"], len(f["copies"])
    hw = copy.hw
    item = hw["item"]
    them = "them" if len(hw.get("copies") or []) > 1 else "it"
    which = "" if n == len(hw.get("copies") or []) else f" (copies {', '.join(map(str, f['copies']))})"
    first = infos[0]
    fix = None
    direction = None

    if code == "hole_missing":
        worst = max(i["mm3"] for i in infos)
        feat = first.get("feature")
        msg = (f"{hw_id}: {item['title']} runs into {part}'s material, up to {worst:.1f} mm³ per copy{which}. "
               + ("The part has no hole for it." if not feat else f"Its {feat} hole is missing or too small: is clay_holes() subtracted in {part}?"))
        fix = f"Name {part} in {hw_id}'s holes and subtract clay_holes() in {part}." if not feat else f"Subtract clay_holes() after {part}'s body, or check the hole isn't filled by later geometry."
    elif code == "no_thread":
        insert = item["id"].replace("_shcs", "").replace("_button", "").replace("_flat", "") + "_insert"
        msg = f"{hw_id}: nothing grips {them}" + (f" in {part}" if part else "") + f"{which}: only clearance holes, and no nut or insert on the axis."
        fix = (f"Add {insert} copies under {them}, or make {part or 'the far part'}'s feature tap." if kind(hw) == "screw"
               else f"Make {part or 'the far part'}'s feature pilot, or drive {them} into wood.")
    elif code == "short_engagement":
        worst = min(i["engage"] for i in infos)
        need = first["need"]
        into = first.get("into")
        msg = f"{hw_id}: only {_fmt(worst)} mm of thread " + (f"in {part}" if part else f"in the {into}") + f"{which}; it needs {_fmt(need)} mm."
        L = length(hw)
        fits = _stock(hw, L + (need - worst), L + (need - worst) + 10)
        fix = f"Use the {_label(hw, fits[0])} length." if fits else "Use a longer screw, or a thicker boss under it."
    elif code == "bottoms_out":
        past = max(i["past"] for i in infos)
        msg = f"{hw_id}: the tip runs {_fmt(past)} mm past the bottom of the insert's hole in {part}{which}, so it jams before it clamps."
        L = length(hw)
        fits = [x for x in _stock(hw, 0, L - past)]
        fix = (f"Use the {_label(hw, fits[-1])} length, or give {hw_id} a relief hole in {part}." if fits
               else f"Give {hw_id} a relief hole in {part}.")
    elif code == "protrudes":
        by = max(i["by"] for i in infos)
        L = length(hw)
        fits = _stock(hw, 0, L - by)
        msg = f"{hw_id}: the tip comes {_fmt(by)} mm out of the far side{which}."
        fix = f"Use the {_label(hw, fits[-1])} length." if fits else "Use a shorter screw or a thicker part."
        direction = {"type": "translate", "axis": [round(-float(v), 4) for v in copy.axis]}
    elif code == "thin_wall":
        wall = min(i["wall"] for i in infos)
        msg = f"{hw_id}: only {_fmt(wall)} mm of {part} around its hole{which}; it wants {_fmt(first['limit'])} mm."
        fix = "Thicken the wall or add a boss around the hole."
    elif code == "misaligned":
        worst = max(infos, key=lambda i: i["lateral"])
        msg = (f"{hw_id}: {_fmt(worst['lateral'])} mm and {_fmt(worst['angle'])}° off {worst['other']}'s axis{which}, "
               "so the thread won't start.")
        fix = f"Pin {worst['other']} to the same anchors as {hw_id}."
    elif code == "floating":
        msg = f"{hw_id}: {them} {'touch' if them == 'them' else 'touches'} no part{which}."
        fix = "Check its parent, anchor and transform."
    else:
        msg = f"{hw_id}: {code}"

    return {
        "code": code,
        "severity": SEVERITY.get(code, "warning"),
        "objects": [hw_id] + ([part] if part else []),
        "joint": hw.get("joint"),
        "state": "rest",
        "message": msg,
        "fix": fix,
        "where": [round(float(v), 2) for v in copy.origin],
        "direction": direction,
        "moved": None,
        "image": None,
        "copies": f["copies"],
    }


def stock_length_issues(result: dict) -> None:
    """A stock_length warning beside each short_engagement or protrudes issue that a stock length fixes."""
    extra = []
    for i in result["issues"]:
        if i["code"] in ("short_engagement", "protrudes", "bottoms_out") and i["fix"] and i["fix"].startswith("Use the "):
            extra.append({**i, "code": "stock_length", "severity": "warning",
                          "message": f"{i['objects'][0]}: the stock length that fits is not the one chosen.", "direction": None})
    result["issues"].extend(extra)


def run(spec_path, out_dir) -> dict:
    try:
        result = fasteners(spec_path, out_dir)
    except KeyError as e:
        raise UserError(f"fasteners spec is missing {e}") from e
    stock_length_issues(result)
    return result
