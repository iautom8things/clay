"""Color Simplify & Noise Cleanup for painted meshes (AIMIA / Bambu parity).

Provides two composable operations over per-face filament label arrays (`0` = part's own base
color, `1..m` = painted filament slots):

  1. `reduce_filaments`: reduces the painted palette to at most `max_filaments` total filaments
     (including the part's own base color) by keeping the most prominent swatches by surface area
     and remapping every remaining swatch to its perceptually nearest kept color in CIE L*a*b*.
  2. `clean_specks`: finds connected components of identically labeled painted triangles whose
     total surface area is below `min_island_mm2` and merges each tiny speck into the surrounding
     label sharing the longest boundary edge with it.
"""

from __future__ import annotations

from collections import deque
import math

import numpy as np
import trimesh


def _hex_to_lab(hex_color: str) -> tuple[float, float, float]:
    """sRGB `#rrggbb` to CIE L*a*b* (D65), matching `Clay.Filaments` and `clay_py.export3mf`."""
    h = str(hex_color or "").strip().lstrip("#")
    if len(h) != 6:
        return (0.0, 0.0, 0.0)
    rgb = []
    for i in (0, 2, 4):
        c = int(h[i : i + 2], 16) / 255.0
        rgb.append(((c + 0.055) / 1.055) ** 2.4 if c > 0.04045 else c / 12.92)
    r, g, b = rgb
    x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
    y = 0.2126 * r + 0.7152 * g + 0.0722 * b
    z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
    fx, fy, fz = (v ** (1.0 / 3.0) if v > 0.008856 else 7.787 * v + 16.0 / 116.0 for v in (x, y, z))
    return (116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))


def _lab_distance(a: tuple[float, float, float], b: tuple[float, float, float]) -> float:
    return math.sqrt((a[0] - b[0]) ** 2 + (a[1] - b[1]) ** 2 + (a[2] - b[2]) ** 2)


def _face_adjacency_with_lengths(mesh: trimesh.Trimesh) -> list[list[tuple[int, float]]]:
    """Per-face adjacency list of `(neighbor_face, shared_edge_length)`."""
    n = len(mesh.faces)
    adj: list[list[tuple[int, float]]] = [[] for _ in range(n)]
    if n == 0:
        return adj
    pairs = mesh.face_adjacency
    edges = mesh.face_adjacency_edges
    if len(pairs) == 0:
        return adj
    verts = mesh.vertices
    lengths = np.linalg.norm(verts[edges[:, 0]] - verts[edges[:, 1]], axis=1)
    for (f1, f2), length in zip(pairs, lengths):
        w = max(float(length), 1e-6)
        f1i, f2i = int(f1), int(f2)
        adj[f1i].append((f2i, w))
        adj[f2i].append((f1i, w))
    return adj


def clean_specks(
    mesh: trimesh.Trimesh,
    labels: np.ndarray,
    min_island_mm2: float,
    *,
    max_passes: int = 4,
) -> tuple[np.ndarray, dict]:
    """Merge isolated painted triangle islands smaller than `min_island_mm2` into their
    surrounding color (neighbor with the longest shared boundary edge).

    Returns `(cleaned_labels, {"islands_removed": int, "faces_merged": int})`.
    """
    out = np.asarray(labels, dtype=np.int32).copy()
    threshold = float(min_island_mm2 or 0.0)
    if threshold <= 0.0 or len(out) == 0 or not (out > 0).any():
        return out, {"islands_removed": 0, "faces_merged": 0}

    areas = np.asarray(mesh.area_faces, dtype=np.float64)
    adj = _face_adjacency_with_lengths(mesh)
    n = len(out)
    total_islands = 0
    total_faces = 0

    for _ in range(max_passes):
        visited = np.zeros(n, dtype=bool)
        merges: list[tuple[list[int], int]] = []

        for seed in range(n):
            lbl = int(out[seed])
            if lbl <= 0 or visited[seed]:
                continue
            comp: list[int] = []
            comp_area = 0.0
            q: deque[int] = deque([seed])
            visited[seed] = True
            while q:
                f = q.popleft()
                comp.append(f)
                comp_area += float(areas[f])
                for nb, _ in adj[f]:
                    if not visited[nb] and int(out[nb]) == lbl:
                        visited[nb] = True
                        q.append(nb)

            if comp_area >= threshold or len(comp) == n:
                continue

            border_weights: dict[int, float] = {}
            for f in comp:
                for nb, w in adj[f]:
                    nb_lbl = int(out[nb])
                    if nb_lbl != lbl:
                        border_weights[nb_lbl] = border_weights.get(nb_lbl, 0.0) + w
            if not border_weights:
                continue
            # Prefer the neighbor sharing the longest perimeter (tie-break: base 0, then lower label).
            target = max(border_weights.items(), key=lambda kv: (kv[1], kv[0] == 0, -kv[0]))[0]
            merges.append((comp, target))

        if not merges:
            break
        for comp, target in merges:
            out[comp] = target
            total_islands += 1
            total_faces += len(comp)

    return out, {"islands_removed": total_islands, "faces_merged": total_faces}


def reduce_filaments(
    mesh: trimesh.Trimesh,
    labels: np.ndarray,
    palette: dict[int, dict],
    base_color: str,
    max_filaments: int,
) -> tuple[np.ndarray, dict[int, int], dict]:
    """Reduce painted labels so total filaments (base + distinct painted swatches) <= `max_filaments`.

    `palette`: `{label_id: {"color": "#rrggbb", "material": "pla"}}` for `label_id >= 1`.
    Returns `(reduced_labels, label_remap, {"filaments_before": int, "filaments_after": int})`.
    """
    out = np.asarray(labels, dtype=np.int32).copy()
    limit = int(max_filaments or 0)
    if limit <= 0 or len(out) == 0:
        return out, {}, {"filaments_before": 1, "filaments_after": 1}

    areas = np.asarray(mesh.area_faces, dtype=np.float64)
    # Group label ids by (color, material) swatch and measure total painted area per swatch.
    swatch_area: dict[tuple[str, str], float] = {}
    swatch_rep: dict[tuple[str, str], int] = {}
    label_swatch: dict[int, tuple[str, str]] = {}

    for lbl_id, info in sorted(palette.items()):
        mask = out == lbl_id
        if not mask.any():
            continue
        sw = (str(info["color"]).lower(), str(info.get("material") or "pla"))
        label_swatch[lbl_id] = sw
        swatch_area[sw] = swatch_area.get(sw, 0.0) + float(areas[mask].sum())
        swatch_rep.setdefault(sw, lbl_id)

    before = 1 + len(swatch_area)  # base color + distinct painted swatches
    if before <= limit:
        return out, {}, {"filaments_before": before, "filaments_after": before}

    keep_painted = max(0, limit - 1)
    ranked = sorted(swatch_area.items(), key=lambda kv: (-kv[1], kv[0]))
    kept_swatches = [sw for sw, _ in ranked[:keep_painted]]
    kept_set = set(kept_swatches)

    # Candidate targets: base color (label 0) + kept painted swatches (their representative label).
    targets: list[tuple[int, tuple[float, float, float]]] = [(0, _hex_to_lab(base_color))]
    for sw in kept_swatches:
        targets.append((swatch_rep[sw], _hex_to_lab(sw[0])))

    remap: dict[int, int] = {}
    for lbl_id, sw in label_swatch.items():
        if sw in kept_set:
            continue
        src_lab = _hex_to_lab(sw[0])
        best_target = min(targets, key=lambda t: (_lab_distance(src_lab, t[1]), t[0]))[0]
        remap[lbl_id] = best_target
        out[out == lbl_id] = best_target

    after_swatches = {label_swatch[int(lbl)] for lbl in np.unique(out) if int(lbl) > 0 and int(lbl) in label_swatch}
    after = 1 + len(after_swatches)
    return out, remap, {"filaments_before": before, "filaments_after": after}


def simplify(
    mesh: trimesh.Trimesh,
    labels: np.ndarray,
    palette: dict[int, dict],
    base_color: str,
    *,
    min_island_mm2: float = 0.0,
    max_filaments: int = 0,
) -> tuple[np.ndarray, dict]:
    """Run filament reduction (if `max_filaments > 0`) and stray-speck cleanup (if `min_island_mm2 > 0`)."""
    cur, remap, red_stats = reduce_filaments(mesh, labels, palette, base_color, max_filaments)
    cur, speck_stats = clean_specks(mesh, cur, min_island_mm2)
    return cur, {**red_stats, **speck_stats, "remap": remap}
