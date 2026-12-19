"""Pick a part's print orientation (docs/ASSEMBLY.md 4.2).

Candidates are the six quarter turns and the part's largest convex-hull faces set on the bed, each
turned about Z so its footprint lines up with the axes. Each is scored with the printability
check's overhang analysis; lower is better.
"""

import json
import math
from pathlib import Path

import numpy as np
import trimesh
from shapely.geometry import MultiPoint

from clay_py import printability as pr
from clay_py.events import UserError, log

BED = (256.0, 256.0, 250.0)
MARGIN = 6.0
MAX_CANDIDATES = 12
SAME_DOWN_DEG = 5.0
SIMPLIFY_ABOVE = 40000
QUARTER_TURNS = ([0, 0, 0], [180, 0, 0], [90, 0, 0], [-90, 0, 0], [0, 90, 0], [0, -90, 0])
UP_COS = math.cos(math.radians(45))

W_BED, BED_CAP, W_HEIGHT = 0.5, 2000.0, 2.0
FLEX_PENALTY, POCKET_PENALTY, TOO_BIG = 5000.0, 3000.0, 100000.0


def rotation(rotate) -> np.ndarray:
    """OpenSCAD's rotate([rx, ry, rz]) as a 3x3 matrix: Rz · Ry · Rx."""
    rx, ry, rz = (math.radians(float(v)) for v in rotate)
    cx, sx, cy, sy, cz, sz = math.cos(rx), math.sin(rx), math.cos(ry), math.sin(ry), math.cos(rz), math.sin(rz)
    x = np.array([[1, 0, 0], [0, cx, -sx], [0, sx, cx]])
    y = np.array([[cy, 0, sy], [0, 1, 0], [-sy, 0, cy]])
    z = np.array([[cz, -sz, 0], [sz, cz, 0], [0, 0, 1]])
    return z @ y @ x


def euler(r) -> list[float]:
    """The [rx, ry, rz] that rotation() turns back into r, rounded to 0.01°."""
    ry = math.asin(float(np.clip(-r[2, 0], -1, 1)))
    if abs(r[2, 0]) < 1 - 1e-9:
        rx, rz = math.atan2(r[2, 1], r[2, 2]), math.atan2(r[1, 0], r[0, 0])
    else:  # gimbal lock: fold rx into rz
        rx, rz = 0.0, math.atan2(-r[0, 1], r[1, 1])
    return [_clean(math.degrees(a)) for a in (rx, ry, rz)]


def _clean(deg) -> float:
    v = round(deg, 2) + 0.0
    return 0.0 if v == -180.0 or abs(v) < 0.005 else (180.0 if v == 180.0 else v)


def placed(mesh, rotate) -> tuple[trimesh.Trimesh, np.ndarray]:
    """The mesh turned by `rotate` and set on the bed: lowest point z = 0, centred on x = y = 0.
    Returns it and the 4x4 that does it, so other points (pockets, axes) can follow."""
    m = np.eye(4)
    m[:3, :3] = rotation(rotate)
    turned = trimesh.transform_points(mesh.vertices, m)
    lo, hi = turned.min(axis=0), turned.max(axis=0)
    m[:3, 3] = [-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]]
    out = mesh.copy()
    out.apply_transform(m)
    return out, m


def _down_dirs(mesh) -> list[np.ndarray]:
    """Directions in the part's frame to turn toward the bed: the largest hull faces' normals."""
    try:
        hull = mesh.convex_hull
        order = np.argsort(-hull.facets_area)
        normals = [hull.facets_normal[i] for i in order[: MAX_CANDIDATES * 2]]
    except Exception:  # degenerate hulls (flat sheets) have no facets
        normals = []
    return [np.asarray(n, dtype=float) for n in normals]


def _yaw_aligned(mesh, r) -> np.ndarray:
    """r followed by the turn about Z that lines the footprint's smallest box up with X and Y."""
    pts = mesh.vertices @ r.T
    hull = MultiPoint(pts[:, :2]).convex_hull
    if hull.geom_type != "Polygon":
        return r
    with np.errstate(divide="ignore", invalid="ignore"):  # shapely warns on collinear runs
        rect = np.asarray(hull.minimum_rotated_rectangle.exterior.coords)
    edge = rect[1] - rect[0]
    angle = math.atan2(edge[1], edge[0])
    angle = (angle + math.pi / 4) % (math.pi / 2) - math.pi / 4  # the smallest turn that squares it
    if abs(angle) < math.radians(0.5):
        return r
    c, s = math.cos(-angle), math.sin(-angle)
    return np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]]) @ r


def candidates(mesh) -> list[list[float]]:
    """Up to MAX_CANDIDATES rotations, each putting a different direction of the part down."""
    out, downs = [], []

    def add(r):
        down = r.T @ np.array([0.0, 0.0, -1.0])  # the part-frame direction now facing the bed
        if any(np.degrees(np.arccos(np.clip(down @ d, -1, 1))) < SAME_DOWN_DEG for d in downs):
            return
        downs.append(down)
        out.append(euler(r))

    for q in QUARTER_TURNS:
        add(rotation(q))
    for n in _down_dirs(mesh):
        if len(out) >= MAX_CANDIDATES:
            break
        r = trimesh.geometry.align_vectors(n, [0, 0, -1])[:3, :3]
        add(_yaw_aligned(mesh, r))
    return out


def fits_bed(extents, bed=BED, margin=MARGIN) -> bool:
    w, d = sorted(extents[:2])
    side = sorted([bed[0] - 2 * margin, bed[1] - 2 * margin])
    return bool(w <= side[0] + 1e-6 and d <= side[1] + 1e-6 and extents[2] <= bed[2] + 1e-6)


def score(mesh, rotate, spec=None, max_overhang=45.0) -> dict:
    """One candidate's numbers and score (docs/ASSEMBLY.md 4.2)."""
    spec = spec or {}
    m, _ = placed(mesh, rotate)
    r = rotation(rotate)
    _, regions = pr.overhangs(m, 0.0, max_overhang)
    support = float(sum(x["area"] for x in regions if pr._needs_support(x)))
    contact, _, _ = pr.bed_contact(m, 0.0)
    ext = m.extents
    notes, total = [], support - W_BED * min(contact, BED_CAP) + W_HEIGHT * float(ext[2])
    for f in spec.get("flex") or []:
        axis = r @ _unit(f["axis"])
        if abs(axis[2]) > UP_COS:
            total += FLEX_PENALTY
            notes.append(f"a flexing beam{_of(f)} stands within 45° of Z, so it bends across layers")
    for h in spec.get("holes") or []:
        if h.get("feature") not in ("insert", "captive"):
            continue
        axis = r @ _unit(h["axis"])
        if axis[2] < UP_COS:
            total += POCKET_PENALTY
            notes.append(f"{'an insert hole' if h['feature'] == 'insert' else 'a captive pocket'}{_of(h)} doesn't open upward")
    bed = tuple(spec.get("bed") or BED)
    fits = fits_bed(ext, bed)
    if not fits:
        total += TOO_BIG
        notes.append(f"{ext[0]:.0f} x {ext[1]:.0f} x {ext[2]:.0f} mm doesn't fit the {bed[0]:.0f} x {bed[1]:.0f} x {bed[2]:.0f} mm {spec.get('printer') or 'X1C'}")
    if support > 0:
        notes.append(f"{support:.0f} mm² needs support")
    return {
        "rotate": [float(v) for v in rotate],
        "score": round(float(total), 1),
        "overhang_area_mm2": round(support, 1),
        "bed_contact_mm2": round(float(contact), 1),
        "height_mm": round(float(ext[2]), 2),
        "size_mm": [round(float(v), 2) for v in ext],
        "fits_bed": fits,
        "notes": notes,
    }


def _of(entry) -> str:
    return f" ({entry['id']})" if entry.get("id") else ""


def _unit(v) -> np.ndarray:
    a = np.asarray(v, dtype=float)
    n = np.linalg.norm(a)
    if a.shape != (3,) or n == 0:
        raise UserError(f"axis must be three numbers, not all zero: {v}")
    return a / n


def simplified(mesh, target=SIMPLIFY_ABOVE) -> trimesh.Trimesh:
    """A lighter copy for scoring; overhang areas barely change."""
    if len(mesh.faces) <= target:
        return mesh
    try:
        import fast_simplification

        v, f = fast_simplification.simplify(mesh.vertices, mesh.faces, 1 - target / len(mesh.faces))
        return trimesh.Trimesh(v, f, process=True)
    except Exception as e:  # never fail an orientation over a simplification
        log(f"simplify failed ({e}); scoring the full mesh")
        return mesh


def choose(mesh, spec=None, rotate=None) -> dict:
    """Scores `rotate` alone, or every candidate. Candidates come back best first."""
    light = simplified(pr.without_slivers(mesh)[0])
    rotations = [rotate] if rotate is not None else candidates(light)
    scored = sorted((score(light, r, spec) for r in rotations), key=lambda c: c["score"])
    return {"candidates": scored, "best": scored[0]["rotate"]}


def orient(mesh_path, out_dir, spec_path=None, rotate=None, image=False) -> dict:
    """Every candidate, best first, and `shown`: `rotate` scored, or the best. Writes the shown
    orientation set on the bed (oriented.stl) and, with `image`, its printability picture."""
    mesh = pr.load(mesh_path)
    spec = json.loads(Path(spec_path).read_text()) if spec_path else None
    log(f"orienting {mesh_path}: {len(mesh.faces)} triangles")
    result = choose(mesh, spec)
    shown = choose(mesh, spec, rotate)["candidates"][0] if rotate is not None else result["candidates"][0]
    out_dir = Path(out_dir).expanduser()
    out_dir.mkdir(parents=True, exist_ok=True)
    m, _ = placed(mesh, shown["rotate"])
    stl = out_dir / "oriented.stl"
    m.export(stl)
    result.update(shown=shown, stl=str(stl.resolve()))
    if image:
        a = pr.analyze_part(m)
        result["image"] = pr.picture(a["mesh"], stl, a, out_dir / "orientation.png", 1.2, 45.0)
        result["summary"] = pr.summary(Path(mesh_path).name, a, 1.2, 45.0)
    return result
