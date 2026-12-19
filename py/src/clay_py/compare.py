"""How far is the model from the reference, and where."""

from pathlib import Path

import numpy as np
import trimesh

from clay_py import mesh_input
from clay_py.events import UserError, log

SAMPLES = 5000
MIN_CLUSTER = 0.005  # share of samples off by more than tolerance before we call it a region
AXIS_WORDS = [("wide", "narrow", "X"), ("deep", "shallow", "Y"), ("tall", "short", "Z")]


def load(path) -> trimesh.Trimesh:
    if not Path(path).is_file():
        raise UserError(f"mesh not found: {path}")
    mesh = mesh_input.load(path, force="mesh")
    if len(mesh.faces) == 0:
        raise UserError(f"{path} contains no triangles")
    return mesh


def signed_deviation(points, target: trimesh.Trimesh) -> np.ndarray:
    """Distance from each point to target's surface; positive when the point is outside it."""
    closest, dist, tri = trimesh.proximity.closest_point(target, points)
    side = np.einsum("ij,ij->i", points - closest, target.face_normals[tri])
    return np.where(side >= 0, dist, -dist)


def stats(d) -> dict:
    a = np.abs(d)
    return {"mean": round(float(a.mean()), 2), "p95": round(float(np.percentile(a, 95)), 2), "max": round(float(a.max()), 2)}


def region(points, ref) -> str:
    """Words for where a cluster of points sits relative to the reference (front is -Y)."""
    off = np.median(points, axis=0) - ref.bounds.mean(axis=0)
    names = [("right", "left"), ("back", "front")]
    horiz = [names[i][0 if off[i] > 0 else 1] for i in range(2) if abs(off[i]) > 0.15 * ref.extents[i]]
    z0, z1 = np.percentile(points[:, 2], [10, 90])
    where = "on the " + "-".join(horiz) + " side" if horiz else "all around"
    return f"{where} at z={z0:.0f}-{z1:.0f}"


def _volume(m):
    return m.volume if m.is_watertight else m.convex_hull.volume


def compare(model_path, ref_path) -> dict:
    model, ref = load(model_path), load(ref_path)
    size = float(max(ref.extents))
    tol = max(1.0, 0.02 * size)

    log("sampling surfaces")
    m_pts = model.sample(SAMPLES, seed=1)
    r_pts = ref.sample(SAMPLES, seed=2)
    # model points outside the reference are bulges; reference points outside the model are missing material
    m_dev = signed_deviation(m_pts, ref)
    r_dev = signed_deviation(r_pts, model)
    both = np.abs(np.concatenate([m_dev, r_dev]))

    bbox_delta = (model.extents - ref.extents).round(2)
    min_delta = (model.bounds[0] - ref.bounds[0]).round(2)
    max_delta = (model.bounds[1] - ref.bounds[1]).round(2)
    vol_ratio = _volume(model) / _volume(ref)

    notes = []
    for i, (big, small, axis) in enumerate(AXIS_WORDS):
        d = bbox_delta[i]
        if abs(d) > tol:
            notes.append(f"model is {abs(d):.1f}mm too {big if d > 0 else small} ({axis})")
    shift = model.bounds.mean(axis=0) - ref.bounds.mean(axis=0)
    moved = [f"{v:+.1f}mm in {axis}" for v, (_, _, axis) in zip(shift, AXIS_WORDS) if abs(v) > tol]
    if moved:
        notes.append("model's bounding box center is shifted " + ", ".join(moved))
    bulge = m_pts[m_dev > tol]
    if len(bulge) > MIN_CLUSTER * SAMPLES:
        notes.append(f"model bulges up to {m_dev.max():.1f}mm beyond the reference {region(bulge, ref)}")
    missing = r_pts[r_dev > tol]
    if len(missing) > MIN_CLUSTER * SAMPLES:
        notes.append(f"model is missing material (up to {r_dev.max():.1f}mm) {region(missing, ref)}")
    if abs(vol_ratio - 1) > 0.05:
        notes.append(f"volume is {vol_ratio * 100:.0f}% of the reference")
    s = stats(both)
    if not notes:
        verdict = f"model matches the reference within {tol:.1f}mm (mean {s['mean']}mm, p95 {s['p95']}mm)"
    else:
        verdict = "; ".join(notes) + f". Overall mean deviation {s['mean']}mm, p95 {s['p95']}mm."
    verdict = verdict[0].upper() + verdict[1:]

    return {
        "bbox_delta_mm": bbox_delta.tolist(),
        "bounds_min_delta_mm": min_delta.tolist(),
        "bounds_max_delta_mm": max_delta.tolist(),
        "mean_dev_mm": s["mean"],
        "p95_dev_mm": s["p95"],
        "max_dev_mm": s["max"],
        "model_to_ref": stats(m_dev),
        "ref_to_model": stats(r_dev),
        "volume_ratio": round(float(vol_ratio), 3),
        "watertight": {"model": bool(model.is_watertight), "ref": bool(ref.is_watertight)},
        "tolerance_mm": round(tol, 2),
        "verdict": verdict,
    }
