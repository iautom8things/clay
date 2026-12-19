"""Shared geometry for Magnet Pocket and Keyed Pentagonal Peg split connectors.

Used by both `plugins/split/` (plane cuts) and `plugins/curve_split/` (curved seam cuts).
"""

from __future__ import annotations

import math

import manifold3d as mf
import numpy as np

SEGMENTS = 32
PENTAGON_KEY_SCALE = 1.15  # extends vertex 0 by 15% so the 5-sided peg only inserts one way
PENTAGON_DRAFT_DEG = 3.0  # slight draft for clean self-aligning insertion
DEFAULT_CLEARANCE = 0.2  # mm radial/depth clearance when not overridden

# Catalog disc magnets, largest to smallest for auto selection.
MAGNET_PRESETS: dict[str, tuple[float, float]] = {
    "magnet_12x3": (12.0, 3.0),
    "magnet_10x3": (10.0, 3.0),
    "magnet_10x2": (10.0, 2.0),
    "magnet_8x3": (8.0, 3.0),
    "magnet_6x3": (6.0, 3.0),
    "magnet_6x2": (6.0, 2.0),
}
MAGNET_ORDER = list(MAGNET_PRESETS.keys())


def magnet_dimensions(
    preset: str,
    catalog: dict | None = None,
    *,
    diameter: float = 0.0,
    depth: float = 0.0,
    clearance: float = 0.0,
    fit_name: str = "press",
    fit: dict | None = None,
) -> tuple[str | None, float, float, float, float, str]:
    """Resolve `(item_id, nom_d, nom_t, pocket_d, pocket_depth, feature)` for a magnet pocket.

    Explicit `diameter`/`depth` override the preset; `clearance > 0` overrides the catalog's
    built-in pocket clearance.
    """
    fit = fit or {}
    hole_comp = float(fit.get("hole", 0.0))
    feat = "glue" if fit_name == "slip" else "press"

    item = (catalog or {}).get(preset) if preset in MAGNET_PRESETS else None
    if diameter > 0:
        nom_d = float(diameter)
        nom_t = float(depth) if depth > 0 else (float(item["dims"]["t"]) if item else 2.0)
        item_id = None
    elif item is not None:
        nom_d = float(item["dims"]["d"])
        nom_t = float(depth) if depth > 0 else float(item["dims"]["t"])
        item_id = preset if depth <= 0 else None
    elif preset in MAGNET_PRESETS:
        nom_d, default_t = MAGNET_PRESETS[preset]
        nom_t = float(depth) if depth > 0 else default_t
        item_id = preset if depth <= 0 else None
    else:
        nom_d, nom_t, item_id = 6.0, 2.0, "magnet_6x2"

    if clearance > 0:
        pocket_d = nom_d + float(clearance) + hole_comp
        pocket_depth = nom_t + float(clearance)
    elif item is not None and diameter <= 0 and depth <= 0 and feat in item.get("features", {}):
        pocket_d = float(item["features"][feat]["d"]) + hole_comp
        pocket_depth = float(item["features"][feat]["depth"])
    else:
        gap = float(fit.get("slip", 0.2)) if feat == "glue" else max(0.05, float(fit.get("press", 0.05)))
        pocket_d = nom_d + gap + hole_comp
        pocket_depth = nom_t + min(0.25, max(0.1, gap))

    return item_id, round(nom_d, 3), round(nom_t, 3), round(pocket_d, 3), round(pocket_depth, 3), feat


def magnet_pocket_cutter(
    pocket_d: float,
    pocket_depth: float,
    *,
    teardrop_phi: float | None = None,
    segments: int = SEGMENTS,
) -> mf.Manifold:
    """Centered cylindrical cutter spanning `[-pocket_depth, +pocket_depth]` along Z.

    Cutting both halves with this produces mirrored blind cylindrical pockets of depth
    `pocket_depth` on each side of the cut plane (z = 0).
    """
    r = pocket_d / 2.0
    circle = mf.CrossSection.circle(r, segments)
    if teardrop_phi is not None:
        q = math.pi / 4.0
        point = [
            (0.0, 0.0),
            (r * math.cos(teardrop_phi - q), r * math.sin(teardrop_phi - q)),
            (r * math.sqrt(2.0) * math.cos(teardrop_phi), r * math.sqrt(2.0) * math.sin(teardrop_phi)),
            (r * math.cos(teardrop_phi + q), r * math.sin(teardrop_phi + q)),
        ]
        circle = circle + mf.CrossSection([np.array(point)])
    return circle.extrude(2.0 * pocket_depth).translate((0.0, 0.0, -pocket_depth))


def pentagon_points(diameter: float, key_scale: float = PENTAGON_KEY_SCALE) -> np.ndarray:
    """5 CCW vertices of a self-aligning keyed pentagon centered at (0, 0).

    Vertex 0 along +Y is extended by `key_scale`, breaking 5-fold rotational symmetry so
    the peg keys against rotation and only mates in one orientation while staying strictly convex.
    """
    r = float(diameter) / 2.0
    pts = []
    for k in range(5):
        angle = math.pi / 2.0 + 2.0 * math.pi * k / 5.0
        rk = r * key_scale if k == 0 else r
        pts.append((rk * math.cos(angle), rk * math.sin(angle)))
    return np.asarray(pts, dtype=np.float64)


def pentagon_outer_radius(diameter: float, clearance: float = 0.0, key_scale: float = PENTAGON_KEY_SCALE) -> float:
    """Maximum radial extent from center, including key extension and socket clearance."""
    return (float(diameter) / 2.0) * key_scale + float(clearance)


def _peg_tip_scale(diameter: float, height: float) -> float:
    taper = 2.0 * float(height) * math.tan(math.radians(PENTAGON_DRAFT_DEG))
    return max(0.75, 1.0 - taper / max(float(diameter), 1e-6))


def pentagon_peg_solid(diameter: float, height: float, *, sink: float = 0.5) -> mf.Manifold:
    """Keyed 5-sided peg: anchored `-sink..0` in carrier, protruding `0..height` into host."""
    prof = mf.CrossSection([pentagon_points(diameter)])
    scale = _peg_tip_scale(diameter, height)
    root = prof.extrude(sink).translate((0.0, 0.0, -sink))
    shaft = prof.extrude(height, scale_top=(scale, scale))
    return mf.Manifold.batch_boolean([root, shaft], mf.OpType.Add)


def pentagon_socket_solid(
    diameter: float,
    height: float,
    clearance: float = DEFAULT_CLEARANCE,
    *,
    sink: float = 0.5,
) -> mf.Manifold:
    """Matching keyed 5-sided socket with `clearance` on walls and bottom (`-sink..height+clearance`)."""
    prof = mf.CrossSection([pentagon_points(diameter)])
    if clearance > 0:
        prof = prof.offset(float(clearance), mf.JoinType.Miter)
    scale = _peg_tip_scale(diameter, height)
    mouth = prof.extrude(sink).translate((0.0, 0.0, -sink))
    cavity = prof.extrude(height + clearance, scale_top=(scale, scale))
    return mf.Manifold.batch_boolean([mouth, cavity], mf.OpType.Add)
