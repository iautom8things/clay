"""Measure a reference mesh so an LLM can model it in OpenSCAD.

Everything is in mm, in the normalized frame: Z up, XY centered, sitting on z=0.
"""

import json
import math
from pathlib import Path

import numpy as np
import trimesh
from shapely.geometry import LineString, Polygon
from shapely.ops import unary_union

from clay_py import mesh_input
from clay_py.events import UserError, log, progress

N_SECTIONS = 12
MAX_POINTS = 48
PROFILE_SAMPLES = 24


def r1(v):
    return round(float(v), 1)


def r3(v):
    return round(float(v), 3)


# --- sections ------------------------------------------------------------


def polygons(shapes) -> list[Polygon]:
    """Flatten repaired shapes (buffer(0) may return MultiPolygons) into non-empty polygons."""
    out = []
    for g in shapes:
        out.extend(getattr(g, "geoms", [g]))
    return [p for p in out if isinstance(p, Polygon) and not p.is_empty and p.area > 1e-6]


def slice_polygons(mesh, origin, normal, project) -> list[Polygon]:
    """Cross-section as shapely polygons in 2D. `project` maps 3D vertices to 2D."""
    path = mesh.section(plane_origin=origin, plane_normal=normal)
    if path is None:
        return []
    flat = trimesh.path.Path2D(entities=path.entities, vertices=project(path.vertices))
    return polygons(p.buffer(0) for p in flat.polygons_full)


def simplify_rings(polys: list[Polygon], budget: int = MAX_POINTS) -> list[dict]:
    """Outer rings and holes, each simplified; all rings share the point budget by perimeter."""
    rings = [("outer", p.exterior) for p in polys] + [("hole", h) for p in polys for h in p.interiors]
    rings.sort(key=lambda r: -r[1].length)
    rings = rings[: budget // 4]
    total = sum(r.length for _, r in rings) or 1.0
    out = []
    for kind, ring in rings:
        n = max(4, int(budget * ring.length / total))
        pts = _simplify_to(ring, n)
        out.append({"kind": kind, "points": [[r1(x), r1(y)] for x, y in pts]})
    return out


def _simplify_to(ring, n: int):
    coords = list(ring.coords)[:-1]
    tol = ring.length / 1000
    while len(coords) > n:
        coords = list(LineString(list(ring.coords)).simplify(tol).coords)[:-1]
        tol *= 1.5
    return coords


def section_stats(polys: list[Polygon]) -> dict:
    if not polys:
        return {"area": 0, "loops": 0}
    shape = unary_union(polys)
    area = shape.area
    perimeter = sum(p.length for p in polys)
    outer_perimeter = sum(p.exterior.length for p in polys)
    outer_area = sum(Polygon(p.exterior).area for p in polys)
    minx, miny, maxx, maxy = shape.bounds
    holes = [h for p in polys for h in p.interiors]
    stats = {
        "area": r1(area),
        "perimeter": r1(perimeter),
        "loops": len(polys) + len(holes),
        "solids": len(polys),
        "holes": len(holes),
        "bbox": [r1(minx), r1(miny), r1(maxx), r1(maxy)],
        "size": [r1(maxx - minx), r1(maxy - miny)],
        "center": [r1(shape.centroid.x), r1(shape.centroid.y)],
        "equiv_radius": r1(math.sqrt(outer_area / math.pi)),
        # 1.0 for a circle; uses outer outlines so a tube still reads as round
        "circularity": r3(4 * math.pi * outer_area / outer_perimeter**2),
    }
    walls = [p.exterior.distance(h) for p in polys for h in p.interiors]
    if walls:
        stats["min_wall"] = r1(min(walls))
        stats["hole_equiv_radius"] = r1(math.sqrt(max(Polygon(h).area for h in holes) / math.pi))
    stats["rings"] = simplify_rings(polys)
    return stats


def horizontal_sections(mesh, n=N_SECTIONS) -> list[dict]:
    z0, z1 = mesh.bounds[:, 2]
    out = []
    for i in range(n):
        z = z0 + (z1 - z0) * (i + 0.5) / n
        polys = slice_polygons(mesh, [0, 0, z], [0, 0, 1], lambda v: v[:, :2])
        out.append({"z": r1(z), **section_stats(polys), "_polys": polys})
    return out


def vertical_sections(mesh) -> list[dict]:
    cx, cy = (mesh.bounds[0, :2] + mesh.bounds[1, :2]) / 2
    d = np.array([1, 1, 0]) / math.sqrt(2)
    planes = [
        ("XZ (front, y=%.1f)" % cy, [cx, cy, 0], [0, 1, 0], lambda v: v[:, [0, 2]], "x"),
        ("YZ (side, x=%.1f)" % cx, [cx, cy, 0], [1, 0, 0], lambda v: v[:, [1, 2]], "y"),
        ("diagonal (x=y)", [cx, cy, 0], [1, -1, 0], lambda v: np.c_[(v - [cx, cy, 0]) @ d, v[:, 2]], "along x=y"),
    ]
    out = []
    for name, origin, normal, project, u in planes:
        polys = slice_polygons(mesh, origin, normal, project)
        st = section_stats(polys)
        for k in ("equiv_radius", "circularity"):
            st.pop(k, None)
        out.append({"plane": name, "u_axis": u, "v_axis": "z", **st, "_polys": polys})
    return out


# --- symmetry and repeating features --------------------------------------


def radius_vs_angle(poly: Polygon, center, bins=360) -> np.ndarray:
    """Outer radius at each angle around center (max over the outline)."""
    ring = poly.exterior.segmentize(poly.exterior.length / (bins * 4))
    xy = np.asarray(ring.coords) - center
    ang = (np.degrees(np.arctan2(xy[:, 1], xy[:, 0])) % 360).astype(int) % bins
    r = np.full(bins, np.nan)
    np.fmax.at(r, ang, np.hypot(xy[:, 0], xy[:, 1]))
    ok = ~np.isnan(r)
    if ok.sum() < bins // 4:
        return r
    idx = np.arange(bins)
    return np.interp(idx, idx[ok], r[ok], period=bins)


def radial_fft(poly: Polygon, center) -> dict:
    r = radius_vs_angle(poly, center)
    mean = float(np.nanmean(r))
    spec = np.abs(np.fft.rfft(r - mean)) * 2 / len(r)
    k = np.arange(len(spec))
    band = spec[2:91]  # k=1 is just an off-center outline
    order = np.argsort(band)[::-1][:3] + 2
    peaks = [{"count": int(k[i]), "amplitude_mm": r3(spec[i])} for i in order]
    top = peaks[0]
    noise = float(np.median(band)) or 1e-9
    # low counts or huge amplitudes are the outline itself (a rectangle is k=2/4), not ridges
    repeating = (
        top["count"] >= 5
        and max(0.2, 0.01 * mean) < top["amplitude_mm"] < 0.2 * mean
        and top["amplitude_mm"] > 4 * noise
    )
    return {
        "mean_radius": r1(mean),
        "radius_range": [r1(np.nanmin(r)), r1(np.nanmax(r))],
        "peaks": peaks,
        "repeating": bool(repeating),
        "count": top["count"] if repeating else 0,
        "amplitude_mm": top["amplitude_mm"] if repeating else 0,
    }


def fit_circle(xy: np.ndarray, tol=0.03, rounds=3):
    """Least-squares circle, refit on inliers so a handle or spout doesn't drag it."""
    keep = np.ones(len(xy), bool)
    for _ in range(rounds):
        x, y = xy[keep].T
        A = np.c_[2 * x, 2 * y, np.ones(len(x))]
        (cx, cy, k), *_ = np.linalg.lstsq(A, x * x + y * y, rcond=None)
        R = math.sqrt(max(k + cx * cx + cy * cy, 0))
        keep = np.abs(np.hypot(*(xy - [cx, cy]).T) - R) < max(tol * R, 0.5)
        if keep.sum() < 8:
            break
    return np.array([cx, cy]), R


def revolution_test(mesh, n=PROFILE_SAMPLES) -> dict:
    """Is the shape a solid of revolution around a vertical axis? Radius profile r(z),
    plus where it departs from round (handles, spouts, tabs)."""
    z0, z1 = mesh.bounds[:, 2]
    rows, bumps = [], []
    for i in range(n + 1):
        # stay just inside the ends so flat tops/bottoms still cut
        z = z0 + (z1 - z0) * min(max(i / n, 0.005), 0.995)
        polys = slice_polygons(mesh, [0, 0, z], [0, 0, 1], lambda v: v[:, :2])
        if not polys:
            continue
        main = max(polys, key=lambda p: p.area)
        ring = np.asarray(main.exterior.segmentize(main.exterior.length / 720).coords)
        c, R = fit_circle(ring)
        r = radius_vs_angle(main, c, bins=180)
        # drop fine repeating detail (ridges, knurling) so only lumps count as off-round
        spec = np.fft.rfft(r)
        spec[7:] = 0
        smooth = np.fft.irfft(spec, len(r))
        tol = max(0.03 * R, 0.5)
        coverage = float(np.mean(np.abs(smooth - R) < tol))
        for b in np.where(smooth > R + tol)[0]:
            bumps.append((z, b * 2.0, float(r[b])))
        for p in polys:
            if p is not main:
                pc = np.asarray(p.exterior.coords) - c
                far = np.hypot(*pc.T).max()
                a = math.degrees(math.atan2(p.centroid.y - c[1], p.centroid.x - c[0])) % 360
                bumps.append((z, a, float(far)))
        hole = max((Polygon(h) for h in main.interiors), key=lambda h: h.area, default=None)
        rows.append({
            "z": r1(z),
            "r_outer": r1(R),
            "r_inner": r1(math.sqrt(hole.area / math.pi)) if hole else None,
            "round_coverage": r3(coverage),
            "extra_pieces": len(polys) - 1,
            "_center": c,
        })
    if not rows:
        return {"is_revolved": False}
    round_rows = [r for r in rows if r["round_coverage"] >= 0.97 and r["extra_pieces"] == 0]
    body_rows = [r for r in rows if r["round_coverage"] >= 0.6]
    centers = np.array([r["_center"] for r in (body_rows or rows)])
    drift = float(np.ptp(centers, axis=0).max())
    frac = len(round_rows) / len(rows)
    steady = drift < 0.05 * max(mesh.extents[:2])
    for r in rows:
        del r["_center"]
    return {
        "is_revolved": bool(frac >= 0.9 and steady),
        "mostly_revolved": bool(len(body_rows) / len(rows) >= 0.8 and steady),
        "round_fraction": r3(frac),
        "axis_xy": [r1(v) for v in np.median(centers, axis=0)],
        "axis_drift_mm": r1(drift),
        "protrusions": _protrusions(bumps, np.median(centers, axis=0)),
        "profile": rows,
    }


def _protrusions(bumps, center) -> list[dict]:
    """Group off-round bits into features: runs of neighboring angles across all slices."""
    if not bumps:
        return []
    b = np.array(bumps)
    bins = (b[:, 1] // 6).astype(int) % 60
    used = np.zeros(60, bool)
    used[bins] = True
    if used.all():
        return []
    # walk the circle starting from an empty bin so runs don't wrap
    start = int(np.argmin(used))
    runs, cur = [], []
    for i in range(start, start + 61):
        k = i % 60
        if used[k] and i < start + 60:
            cur.append(k)
        elif cur:
            runs.append(cur)
            cur = []
    names = ["+X", "+X+Y", "+Y", "-X+Y", "-X", "-X-Y", "-Y", "+X-Y"]
    out = []
    for run in runs:
        g = b[np.isin(bins, run)]
        zs = np.unique(g[:, 0])
        if len(zs) < 2:
            continue
        ang = np.radians(g[:, 1])
        mean_ang = math.degrees(math.atan2(np.sin(ang).mean(), np.cos(ang).mean())) % 360
        far = g[np.argmax(g[:, 2])]
        reach, reach_ang = far[2], math.radians(far[1])
        out.append({
            "direction": names[round(mean_ang / 45) % 8],
            "angle_deg": r1(mean_ang),
            "angle_span_deg": [r1(run[0] * 6), r1(run[-1] * 6 + 6)],
            "z_range": [r1(zs.min()), r1(zs.max())],
            "reach_r": r1(reach),
            "reach_xy": [r1(center[0] + reach * math.cos(reach_ang)), r1(center[1] + reach * math.sin(reach_ang))],
            "slices": int(len(zs)),
        })
    out.sort(key=lambda p: -p["slices"])
    return out[:4]


# --- primitive fits ------------------------------------------------------


def _dist_box(p, half):
    q = np.abs(p) - half
    outside = np.linalg.norm(np.maximum(q, 0), axis=1)
    inside = np.minimum(q.max(axis=1), 0)
    return np.abs(outside + inside)


def primitive_fits(mesh, samples, axis_xy=None) -> dict:
    size = float(max(mesh.extents))
    vol = float(mesh.volume) if mesh.is_watertight else None
    fits = {}

    obb = mesh.bounding_box_oriented
    half = obb.primitive.extents / 2
    local = trimesh.transform_points(samples, np.linalg.inv(obb.primitive.transform))
    fits["box"] = {"size": [r1(v) for v in sorted(obb.primitive.extents, reverse=True)], "_d": _dist_box(local, half), "_vol": float(np.prod(obb.primitive.extents))}

    lo, hi = mesh.bounds
    c = np.array(axis_xy) if axis_xy is not None else (lo[:2] + hi[:2]) / 2
    radial = np.hypot(*(samples[:, :2] - c).T)
    R = float(np.percentile(radial, 90))
    zc, hz = (lo[2] + hi[2]) / 2, (hi[2] - lo[2]) / 2
    dr, dz = radial - R, np.abs(samples[:, 2] - zc) - hz
    d_cyl = np.abs(np.where((dr > 0) | (dz > 0), np.hypot(np.maximum(dr, 0), np.maximum(dz, 0)), np.maximum(dr, dz)))
    fits["cylinder_z"] = {"radius": r1(R), "height": r1(2 * hz), "axis_xy": [r1(v) for v in c], "_d": d_cyl, "_vol": math.pi * R * R * 2 * hz}

    center, radius, _ = trimesh.nsphere.fit_nsphere(samples)
    fits["sphere"] = {"radius": r1(radius), "center": [r1(v) for v in center], "_d": np.abs(np.linalg.norm(samples - center, axis=1) - radius), "_vol": 4 / 3 * math.pi * radius**3}

    for f in fits.values():
        d = f.pop("_d")
        pvol = f.pop("_vol")
        f["mean_err_mm"] = r1(d.mean())
        f["rel_err"] = r3(d.mean() / size)
        if vol:
            f["volume_ratio"] = r3(vol / pvol)
    best = min(fits, key=lambda k: fits[k]["rel_err"])
    return {"best": best, **fits}


def orientation(samples) -> dict:
    centered = samples - samples.mean(axis=0)
    vals, vecs = np.linalg.eigh(np.cov(centered.T))
    order = np.argsort(vals)[::-1]
    vals, vecs = vals[order], vecs[:, order]
    main = vecs[:, 0]
    yaw = math.degrees(math.atan2(main[1], main[0])) % 180
    tilt = math.degrees(math.acos(min(1, abs(main[2]))))
    axis = "xyz"[int(np.argmax(np.abs(main)))]
    spread = np.sqrt(vals)
    return {
        "principal_axes": [[r3(v) for v in vecs[:, i]] for i in range(3)],
        "principal_spread_mm": [r1(v) for v in spread],
        "long_axis": axis,
        "long_axis_yaw_deg": r1(yaw),
        "long_axis_tilt_from_z_deg": r1(tilt),
        "elongation": r3(spread[0] / spread[1]) if spread[1] > 0 else None,
    }


# --- plots ---------------------------------------------------------------


def _draw_polys(ax, polys, color="#f59e0b"):
    from matplotlib.patches import PathPatch
    from matplotlib.path import Path as MPath

    for p in polys:
        rings = [p.exterior, *p.interiors]
        verts, codes = [], []
        for ring in rings:
            xy = np.asarray(ring.coords)
            verts.extend(xy)
            codes.extend([MPath.MOVETO] + [MPath.LINETO] * (len(xy) - 2) + [MPath.CLOSEPOLY])
        ax.add_patch(PathPatch(MPath(verts, codes), facecolor=color, edgecolor="#7c2d12", lw=1, alpha=0.85))


def _frame(ax, bounds, title):
    (x0, y0), (x1, y1) = bounds
    pad = 0.06 * max(x1 - x0, y1 - y0, 1)
    ax.set_xlim(x0 - pad, x1 + pad)
    ax.set_ylim(y0 - pad, y1 + pad)
    ax.set_aspect("equal")
    ax.grid(True, lw=0.3, alpha=0.6)
    ax.set_title(title, fontsize=9)
    ax.tick_params(labelsize=7)


def plot_sections(hsec, mesh, path):
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    cols = 4
    rows = math.ceil(len(hsec) / cols)
    fig, axes = plt.subplots(rows, cols, figsize=(cols * 3.2, rows * 3.2))
    xy = mesh.bounds[:, :2]
    for ax, s in zip(axes.flat, hsec):
        _draw_polys(ax, s["_polys"])
        info = f"z={s['z']} mm"
        if s["area"]:
            info += f"\n{s['size'][0]}x{s['size'][1]} mm, {s['loops']} loop{'s' * (s['loops'] != 1)}"
            if "min_wall" in s:
                info += f", wall {s['min_wall']}"
        _frame(ax, xy, info)
    for ax in axes.flat[len(hsec):]:
        ax.axis("off")
    fig.suptitle("Horizontal sections (top view, mm; same scale in every panel)", fontsize=11)
    fig.tight_layout()
    fig.savefig(path, dpi=110)
    plt.close(fig)


def _dim(ax, a, b, text, offset, vertical=False):
    ax.annotate("", a, b, arrowprops=dict(arrowstyle="<->", color="#1d4ed8", lw=1))
    mid = ((a[0] + b[0]) / 2, (a[1] + b[1]) / 2)
    ax.text(mid[0] + (offset if vertical else 0), mid[1] + (0 if vertical else offset), text,
            color="#1d4ed8", fontsize=8, ha="center", va="center", rotation=90 if vertical else 0,
            bbox=dict(fc="white", ec="none", pad=1))  # fmt: skip


def silhouette(mesh, dims, px=1000) -> list[Polygon]:
    """Projected outline, by rasterizing the triangles and tracing the contours."""
    import cv2

    tri = mesh.triangles[:, :, dims]
    lo = tri.reshape(-1, 2).min(axis=0)
    scale = (px - 1) / max(np.ptp(tri.reshape(-1, 2), axis=0).max(), 1e-9)
    size = np.ceil(np.ptp(tri.reshape(-1, 2), axis=0) * scale).astype(int) + 3
    img = np.zeros((size[1], size[0]), np.uint8)
    # one triangle at a time: fillPoly on many polygons XORs where they overlap
    for t in np.round((tri - lo) * scale + 1).astype(np.int32):
        cv2.fillConvexPoly(img, t, 255)
    # sub-pixel triangles leave pinholes; close them
    img = cv2.morphologyEx(img, cv2.MORPH_CLOSE, np.ones((3, 3), np.uint8))
    contours, hierarchy = cv2.findContours(img, cv2.RETR_CCOMP, cv2.CHAIN_APPROX_SIMPLE)
    big = [cv2.contourArea(c) > 30 for c in contours]

    def to_mm(c):
        return (c.reshape(-1, 2) - 1) / scale + lo

    polys = []
    for i, c in enumerate(contours):
        if hierarchy[0][i][3] != -1 or not big[i]:
            continue
        holes = [to_mm(contours[j]) for j in range(len(contours)) if hierarchy[0][j][3] == i and big[j]]
        polys.append(Polygon(to_mm(c), holes).simplify(0.7 / scale).buffer(0))
    return polygons(polys)


def plot_profile(mesh, vsec, path):
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    views = [("Front (looking +Y)", [0, 2], "X", "Z"), ("Right (looking -X)", [1, 2], "Y", "Z"), ("Top (looking -Z)", [0, 1], "X", "Y")]
    fig, axes = plt.subplots(2, 3, figsize=(13, 8.5))
    for ax, (title, dims, u, v) in zip(axes[0], views):
        lo, hi = mesh.bounds[0, dims], mesh.bounds[1, dims]
        _draw_polys(ax, silhouette(mesh, dims), color="#fbbf24")
        _frame(ax, (lo, hi), title)
        span = max(hi - lo)
        off = 0.035 * span
        _dim(ax, (lo[0], lo[1] - off), (hi[0], lo[1] - off), f"{u} {hi[0] - lo[0]:.1f}", -off)
        _dim(ax, (hi[0] + off, lo[1]), (hi[0] + off, hi[1]), f"{v} {hi[1] - lo[1]:.1f}", off, vertical=True)
        pad = 0.12 * span
        ax.set_xlim(lo[0] - pad, hi[0] + pad)
        ax.set_ylim(lo[1] - pad, hi[1] + pad)
        ax.set_xlabel(f"{u} (mm)", fontsize=8)
        ax.set_ylabel(f"{v} (mm)", fontsize=8)
    for ax, s in zip(axes[1], vsec):
        _draw_polys(ax, s["_polys"], color="#fb923c")
        if s["_polys"]:
            b = unary_union(s["_polys"]).bounds
            _frame(ax, ((b[0], b[1]), (b[2], b[3])), f"Section {s['plane']}")
        else:
            ax.set_title(f"Section {s['plane']}: empty", fontsize=9)
        ax.set_xlabel(f"{s['u_axis']} (mm)", fontsize=8)
        ax.set_ylabel("z (mm)", fontsize=8)
    fig.suptitle(f"Silhouettes and center sections. Overall {mesh.extents[0]:.1f} x {mesh.extents[1]:.1f} x {mesh.extents[2]:.1f} mm (X x Y x Z)", fontsize=11)
    fig.tight_layout()
    fig.savefig(path, dpi=110)
    plt.close(fig)


# --- summary -------------------------------------------------------------


def summarize(d) -> str:
    x, y, z = d["bbox_mm"]
    lines = [f"Overall {x} x {y} x {z} mm (X wide, Y deep, Z tall)."]
    (x0, y0, z0), (x1, y1, _) = d["bounds_mm"]
    if abs(z0) < 0.5 and abs(x0 + x1) < 1 and abs(y0 + y1) < 1:
        lines[0] += " Sits on z=0, centered on X/Y."
    else:
        lines[0] += f" Bounds {d['bounds_mm']}."
    vol = f"volume {d['volume_mm3'] / 1000:.1f} cm3" if d["watertight"] else "not watertight (volume unreliable)"
    lines.append(f"Surface {d['area_mm2'] / 100:.0f} cm2, {vol}, {d['triangles']} triangles.")

    fits = d["primitive_fits"]
    best = fits["best"]
    desc = {"box": f"box {' x '.join(map(str, fits['box']['size']))}", "cylinder_z": f"vertical cylinder r={fits['cylinder_z']['radius']} h={fits['cylinder_z']['height']}", "sphere": f"sphere r={fits['sphere']['radius']}"}
    lines.append(f"Closest simple shape: {desc[best]} (mean error {fits[best]['mean_err_mm']} mm, {fits[best]['rel_err'] * 100:.0f}% of size).")

    rev = d["revolution"]
    if rev["is_revolved"]:
        lines.append(f"Solid of revolution about a vertical axis at XY {rev['axis_xy']}. Model it with rotate_extrude of the r(z) profile.")
    elif rev.get("mostly_revolved"):
        lines.append(f"Round body about a vertical axis at XY {rev['axis_xy']} (fully round at {rev['round_fraction'] * 100:.0f}% of heights) with added features. Likely rotate_extrude body plus separate parts.")
    else:
        o = d["orientation"]
        lines.append(f"Not a solid of revolution. Long axis is {o['long_axis']} (yaw {o['long_axis_yaw_deg']} deg, elongation {o['elongation']}).")
    if rev.get("profile") and rev.get("mostly_revolved"):
        pts = rev["profile"][:: max(1, len(rev["profile"]) // 8)]
        prof = ", ".join(f"z{p['z']}:r{p['r_outer']}" + (f"/in{p['r_inner']}" if p["r_inner"] else "") for p in pts)
        lines.append(f"Radius profile (outer/inner): {prof}.")

    for p in rev.get("protrusions", []) if rev.get("mostly_revolved") else []:
        lines.append(f"Protrusion toward {p['direction']} (angle {p['angle_deg']} deg from +X about the axis), z {p['z_range'][0]}-{p['z_range'][1]}, reaching r={p['reach_r']} (to about XY {p['reach_xy']}).")

    rep = d["radial_features"]
    if rep.get("repeating"):
        lines.append(f"Repeating radial features at mid height: {rep['count']} around, amplitude {rep['amplitude_mm']} mm on mean radius {rep['mean_radius']} (use cos modulation in a polyhedron).")

    lines.append("Horizontal sections (z: size, loops, notes):")
    for s in d["sections"]:
        if not s["area"]:
            lines.append(f"  z{s['z']}: empty")
            continue
        note = f"  z{s['z']}: {s['size'][0]}x{s['size'][1]}, {s['solids']} solid"
        if s["holes"]:
            note += f" {s['holes']} hole (hole r~{s['hole_equiv_radius']}, min wall {s['min_wall']})"
        if s["circularity"] > 0.95:
            note += f", round r~{s['equiv_radius']}"
        c = s["center"]
        if abs(c[0]) > 0.05 * x or abs(c[1]) > 0.05 * y:
            note += f", center offset {c}"
        lines.append(note)

    walls = [s["min_wall"] for s in d["sections"] if "min_wall" in s]
    if walls:
        lines.append(f"Min wall around holes: {min(walls)}-{max(walls)} mm across sections.")
    floor = _floor(d) if rev.get("mostly_revolved") else None
    if floor:
        lines.append(floor)
    lines.append("See sections.png and profile.png; analysis.json has simplified outlines (mm) per section.")
    text = "\n".join(lines)
    return text if len(text) <= 2500 else text[:2480] + "\n[truncated]"


def _floor(d):
    """Cup-like shapes: solid bottom below the first section with a hole."""
    secs = d["sections"]
    first_hole = next((s for s in secs if s.get("holes")), None)
    if first_hole and secs[0] is not first_hole and not secs[0].get("holes"):
        return f"Closed bottom: sections become hollow between z={secs[secs.index(first_hole) - 1]['z']} and z={first_hole['z']}."
    return None


# --- entry ---------------------------------------------------------------


def analyze(mesh_path, out_json, out_dir) -> dict:
    if not Path(mesh_path).is_file():
        raise UserError(f"mesh not found: {mesh_path}")
    out_dir = Path(out_dir).expanduser().resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    mesh = mesh_input.load(mesh_path, force="mesh")
    if len(mesh.faces) == 0:
        raise UserError(f"{mesh_path} contains no triangles")
    log(f"{len(mesh.faces)} triangles")
    samples = mesh.sample(4000, seed=0)

    progress("sections", 0.1)
    hsec = horizontal_sections(mesh)
    vsec = vertical_sections(mesh)
    progress("symmetry", 0.4)
    rev = revolution_test(mesh)
    mid = hsec[len(hsec) // 2]["_polys"]
    radial = radial_fft(max(mid, key=lambda p: p.area), np.array(rev.get("axis_xy", [0, 0]))) if mid else {}
    progress("fits", 0.55)
    fits = primitive_fits(mesh, samples, rev.get("axis_xy"))

    data = {
        "mesh": str(Path(mesh_path).resolve()),
        "units": "mm",
        "bbox_mm": [r1(v) for v in mesh.extents],
        "bounds_mm": [[r1(v) for v in b] for b in mesh.bounds],
        "triangles": len(mesh.faces),
        "watertight": bool(mesh.is_watertight),
        "volume_mm3": r1(mesh.volume) if mesh.is_watertight else None,
        "area_mm2": r1(mesh.area),
        "orientation": orientation(samples),
        "sections": [{k: v for k, v in s.items() if k != "_polys"} for s in hsec],
        "vertical_sections": [{k: v for k, v in s.items() if k != "_polys"} for s in vsec],
        "revolution": rev,
        "radial_features": radial,
        "primitive_fits": fits,
    }

    progress("plots", 0.7)
    sections_png, profile_png = out_dir / "sections.png", out_dir / "profile.png"
    plot_sections(hsec, mesh, sections_png)
    plot_profile(mesh, vsec, profile_png)
    data["images"] = [str(sections_png), str(profile_png)]
    data["summary"] = summarize(data)

    Path(out_json).expanduser().parent.mkdir(parents=True, exist_ok=True)
    Path(out_json).write_text(json.dumps(data, indent=1))
    return {"summary": data["summary"], "json": str(Path(out_json).resolve()), "images": data["images"], "bbox_mm": data["bbox_mm"]}
