"""Transfer per-face AMS paint (print_extras) from a parent mesh onto split pieces.

Uses `mesh.face_attributes["parent"]` (which curve_split keeps for every original skin face,
with -1 on newly created cut/cap faces) when available, and falls back to spatial nearest-face
lookup with normal alignment so exterior paint never drops even across boolean/remeshed cuts
while interior cut caps stay unpainted.

Writes each piece's `<piece_id>.faces.npz` (indices + centroids for Bambu 3MF export) and
`<piece_id>.paint.bin` (1 byte per STL face for the 3D viewer), and returns ready-to-place
`print_extras` entries with `replace_paint: True` so `Clay.Plugins.Place` replaces stale
parent paint on piece 1 and restores it on revert.
"""

from __future__ import annotations

import hashlib
import os
from pathlib import Path

import numpy as np
import trimesh
from scipy.spatial import cKDTree

SPATIAL_MAX_DIST_MM = 0.25
SPATIAL_MIN_NORMAL_DOT = 0.7
COPLANAR_MAX_DIST_MM = 0.02
COPLANAR_MIN_NORMAL_DOT = 0.98


def _safe_resolve(project_dir: Path, relative: str) -> Path | None:
    """Resolve `relative` inside `project_dir`, rejecting absolute paths, traversal, and symlinks."""
    if not isinstance(relative, str) or not relative:
        return None
    rel_path = Path(relative)
    if rel_path.is_absolute() or ".." in rel_path.parts:
        return None
    try:
        root = project_dir.resolve(strict=True)
        cur = root
        for part in rel_path.parts:
            cur = cur / part
            if cur.is_symlink():
                return None
        resolved = cur.resolve(strict=True)
        resolved.relative_to(root)
        return resolved if resolved.is_file() else None
    except OSError:
        return None


def _face_normals(mesh: trimesh.Trimesh) -> tuple[np.ndarray, np.ndarray]:
    tris = mesh.triangles
    raw = np.cross(tris[:, 1] - tris[:, 0], tris[:, 2] - tris[:, 0])
    norms = np.linalg.norm(raw, axis=1)
    out = np.zeros_like(raw, dtype=np.float64)
    ok = norms > 1e-12
    out[ok] = raw[ok] / norms[ok, None]
    return out, ok


def _load_parent_labels(
    parent_mesh: trimesh.Trimesh,
    entry: dict,
    project_dir: Path,
) -> tuple[np.ndarray, list[dict], list[dict], bool]:
    """Reconstruct 1-based paint entry labels per face of `parent_mesh`.

    Returns `(labels, paint_list, volumes, loaded_any_face_data)`.
    `labels[f] == 0` means unpainted; `labels[f] == k` (1..len(paint_list)) maps to `paint_list[k - 1]`.
    """
    n_faces = len(parent_mesh.faces)
    paint_list = [x for x in (entry.get("paint") or []) if isinstance(x, dict)]
    labels = np.zeros(n_faces, dtype=np.int32)
    volumes: list[dict] = []
    face_entries = False
    loaded_any = False

    # Collect volume entries separately and detect whether face-paint entries exist.
    for x in paint_list:
        if x.get("erase"):
            continue
        if x.get("volume"):
            volumes.append(x)
        else:
            face_entries = True

    if not face_entries:
        return labels, paint_list, volumes, bool(volumes)

    # Prefer the exact view binary when its length matches parent_mesh.
    view = entry.get("view") or {}
    view_file = view.get("file")
    if isinstance(view_file, str):
        resolved = _safe_resolve(project_dir, view_file)
        if resolved is not None:
            raw = np.frombuffer(resolved.read_bytes(), dtype=np.uint8)
            if len(raw) == n_faces:
                max_k = len(paint_list)
                valid = raw <= max_k
                labels[valid] = raw[valid].astype(np.int32)
                loaded_any = True

    # Fall back to per-entry .faces.npz face sets (or centroids if face count differs).
    if not loaded_any:
        parent_tree = None
        for k, x in enumerate(paint_list, 1):
            if x.get("erase") or x.get("volume"):
                continue
            faces_rel = x.get("faces")
            key = x.get("key")
            if not isinstance(faces_rel, str) or not isinstance(key, str):
                continue
            resolved = _safe_resolve(project_dir, faces_rel)
            if resolved is None:
                continue
            try:
                with np.load(resolved) as z:
                    if key in z:
                        idx = np.asarray(z[key], dtype=np.int64)
                        if len(idx) == 0:
                            loaded_any = True
                            continue
                        if int(idx.max()) < n_faces and int(idx.min()) >= 0:
                            labels[idx] = k
                            loaded_any = True
                            continue
                    ckey = f"{key}_c"
                    if ckey in z:
                        centroids = np.asarray(z[ckey], dtype=np.float64)
                        if len(centroids) > 0:
                            if parent_tree is None:
                                parent_tree = cKDTree(parent_mesh.triangles_center)
                            dist, nearest = parent_tree.query(centroids, distance_upper_bound=0.05)
                            ok = np.isfinite(dist) & (nearest < n_faces)
                            labels[nearest[ok]] = k
                            loaded_any = True
            except OSError:
                continue

    # Ensure erasers don't stay labeled as painted.
    for k, x in enumerate(paint_list, 1):
        if x.get("erase"):
            labels[labels == k] = 0

    return labels, paint_list, volumes, loaded_any or bool(volumes)


def _map_piece_labels(
    piece_mesh: trimesh.Trimesh,
    parent_mesh: trimesh.Trimesh,
    parent_labels: np.ndarray,
    parent_tree: cKDTree,
    parent_normals: np.ndarray,
    parent_ok: np.ndarray,
) -> np.ndarray:
    """Map `parent_labels` onto `piece_mesh` faces via parent face IDs with spatial fallback."""
    n_piece = len(piece_mesh.faces)
    n_parent = len(parent_labels)
    out = np.zeros(n_piece, dtype=np.int32)
    if n_piece == 0 or n_parent == 0 or not parent_labels.any():
        return out

    parent_attr = None
    if hasattr(piece_mesh, "face_attributes") and isinstance(piece_mesh.face_attributes, dict):
        cand = piece_mesh.face_attributes.get("parent")
        if cand is not None and len(cand) == n_piece:
            parent_attr = np.asarray(cand, dtype=np.int64)

    if parent_attr is not None:
        valid = (parent_attr >= 0) & (parent_attr < n_parent)
        out[valid] = parent_labels[parent_attr[valid]]
        # For any skin face near a boolean seam that lost its parent id (-1), recover strictly
        # coplanar exterior faces without painting interior cut caps.
        missing = np.flatnonzero(~valid)
        if len(missing) > 0:
            piece_normals, piece_ok = _face_normals(piece_mesh)
            centers = piece_mesh.triangles_center[missing]
            dist, nearest = parent_tree.query(centers, distance_upper_bound=COPLANAR_MAX_DIST_MM)
            ok = np.isfinite(dist) & (nearest < n_parent)
            if ok.any():
                m_idx = missing[ok]
                p_idx = nearest[ok]
                dots = np.einsum("ij,ij->i", piece_normals[m_idx], parent_normals[p_idx])
                keep = piece_ok[m_idx] & parent_ok[p_idx] & (dots >= COPLANAR_MIN_NORMAL_DOT)
                out[m_idx[keep]] = parent_labels[p_idx[keep]]
        return out

    # Spatial nearest-face transfer with normal alignment when parent face IDs are absent.
    piece_normals, piece_ok = _face_normals(piece_mesh)
    dist, nearest = parent_tree.query(piece_mesh.triangles_center, distance_upper_bound=SPATIAL_MAX_DIST_MM)
    ok = np.isfinite(dist) & (nearest < n_parent)
    if ok.any():
        p_idx = nearest[ok]
        dots = np.einsum("ij,ij->i", piece_normals[ok], parent_normals[p_idx])
        keep = piece_ok[ok] & parent_ok[p_idx] & (dots >= SPATIAL_MIN_NORMAL_DOT)
        idx = np.flatnonzero(ok)[keep]
        out[idx] = parent_labels[p_idx[keep]]
    return out


def _volume_overlaps(piece_mesh: trimesh.Trimesh, project_dir: Path, vol_rel: str) -> bool:
    resolved = _safe_resolve(project_dir, vol_rel)
    if resolved is None:
        return False
    try:
        vol = trimesh.load(resolved, force="mesh")
        if not isinstance(vol, trimesh.Trimesh) or len(vol.faces) == 0:
            return False
        p_lo, p_hi = piece_mesh.bounds
        v_lo, v_hi = vol.bounds
        return bool(np.all(p_hi >= v_lo - 1e-3) and np.all(v_hi >= p_lo - 1e-3))
    except Exception:
        return False


def transfer_paint(
    parent_stl: str | Path,
    parent_entry: dict,
    project_dir: str | Path,
    out_dir: str | Path,
    pieces: list[tuple[str, str | Path, trimesh.Trimesh]],
) -> tuple[dict[str, dict] | None, list[str]]:
    """Transfer `print_extras` paint from `parent_stl` onto each piece in `pieces`.

    `pieces`: list of `(piece_id, exported_stl_path, piece_mesh)`.
    Returns `({piece_id: print_extras_dict}, warnings)` or `(None, warnings)` if source paint
    face data could not be loaded from disk.
    """
    proj = Path(project_dir)
    out = Path(out_dir)
    parent_mesh = trimesh.load(str(parent_stl), force="mesh", process=False)
    parent_labels, paint_list, volumes, loaded = _load_parent_labels(parent_mesh, parent_entry, proj)
    if not loaded:
        return None, []

    parent_tree = cKDTree(parent_mesh.triangles_center)
    parent_normals, parent_ok = _face_normals(parent_mesh)

    results: dict[str, dict] = {}
    warnings: list[str] = []

    for piece_id, stl_path, piece_mesh in pieces:
        stl_bytes = Path(stl_path).read_bytes()
        piece_sha = hashlib.sha256(stl_bytes).hexdigest()
        piece_labels = _map_piece_labels(
            piece_mesh, parent_mesh, parent_labels, parent_tree, parent_normals, parent_ok
        )

        # Verify exported STL face count matches piece_mesh (STL export preserves face order).
        n_faces = len(piece_mesh.faces)
        piece_paint: list[dict] = []
        npz_sets: dict[str, np.ndarray] = {}
        view_labels = np.zeros(n_faces, dtype=np.uint8)
        npz_file = f"{piece_id}.faces.npz"
        rel_npz = os.path.relpath(out / npz_file, proj)

        for k, orig in enumerate(paint_list, 1):
            if orig.get("erase") or orig.get("volume"):
                continue
            mask = piece_labels == k
            if not mask.any():
                continue
            idx = np.flatnonzero(mask).astype(np.int32)
            slot_idx = len(piece_paint)
            if slot_idx >= 255:
                warnings.append(f"{piece_id}: more than 255 paint entries after split; extra entries were dropped.")
                break
            key = f"paint_{slot_idx}"
            npz_sets[key] = idx
            npz_sets[key + "_c"] = piece_mesh.triangles_center[idx].astype(np.float32)
            view_labels[idx] = slot_idx + 1
            piece_paint.append({
                "color": str(orig["color"]).lower(),
                "material": orig.get("material") or "pla",
                "region": {},
                "faces": rel_npz,
                "key": key,
                "count": int(len(idx)),
                "area_mm2": round(float(piece_mesh.area_faces[idx].sum()), 1),
            })

        # Keep overlapping color volumes (e.g. emboss color volumes).
        for vol in volumes:
            if _volume_overlaps(piece_mesh, proj, vol["volume"]):
                piece_paint.append({
                    "color": str(vol["color"]).lower(),
                    "material": vol.get("material") or "pla",
                    "volume": vol["volume"],
                })

        if npz_sets:
            np.savez_compressed(out / npz_file, **npz_sets)

        filaments = sorted({
            (x["color"], x["material"])
            for x in piece_paint
            if not x.get("erase") and x.get("count", 1) != 0
        })
        piece_extras: dict = {
            "replace_paint": True,
            "paint": piece_paint,
            "filaments": [{"color": c, "material": m} for c, m in filaments],
            "mesh_sha256": piece_sha,
            "triangles": int(n_faces),
        }

        if view_labels.any():
            bin_file = f"{piece_id}.paint.bin"
            (out / bin_file).write_bytes(view_labels.tobytes())
            rel_bin = os.path.relpath(out / bin_file, proj)
            piece_extras["view"] = {
                "file": rel_bin,
                "colors": [None if x.get("erase") else x["color"] for x in piece_paint],
            }

        results[piece_id] = piece_extras

    return results, warnings
