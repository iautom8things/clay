"""Unit tests for clay_py.color_simplify: stray speck cleanup and N-filament reduction."""

from __future__ import annotations

import numpy as np
import trimesh

from clay_py import color_simplify


def _grid_box(subdivisions: int = 3) -> trimesh.Trimesh:
    """Subdivided 20 x 20 x 20 mm box so individual triangles have small, predictable area."""
    mesh = trimesh.creation.box(extents=(20.0, 20.0, 20.0))
    for _ in range(subdivisions):
        mesh = mesh.subdivide()
    return mesh


def test_clean_specks_merges_tiny_isolated_triangles_into_neighbor_color():
    mesh = _grid_box(3)
    n = len(mesh.faces)
    # Paint the entire top (+Z) red (label 1), except 1 tiny isolated triangle painted blue (label 2).
    top = np.flatnonzero(mesh.face_normals[:, 2] > 0.9)
    assert len(top) > 10
    # Pick an interior top triangle whose neighbors are all on the top face.
    adj = color_simplify._face_adjacency_with_lengths(mesh)
    top_set = set(top.tolist())
    speck = next(f for f in top if all(nb in top_set for nb, _ in adj[int(f)]))
    speck_area = float(mesh.area_faces[speck])

    labels = np.zeros(n, dtype=np.int32)
    labels[top] = 1
    labels[speck] = 2

    cleaned, stats = color_simplify.clean_specks(mesh, labels, min_island_mm2=speck_area * 2.0)
    assert stats["islands_removed"] == 1
    assert stats["faces_merged"] == 1
    assert cleaned[speck] == 1  # merged into surrounding red (label 1), not unpainted base!
    assert (cleaned[top] == 1).all()


def test_clean_specks_keeps_regions_at_or_above_threshold():
    mesh = _grid_box(2)
    top = np.flatnonzero(mesh.face_normals[:, 2] > 0.9)
    labels = np.zeros(len(mesh.faces), dtype=np.int32)
    labels[top] = 1
    total_top = float(mesh.area_faces[top].sum())

    cleaned, stats = color_simplify.clean_specks(mesh, labels, min_island_mm2=total_top * 0.5)
    assert stats["islands_removed"] == 0
    assert np.array_equal(cleaned, labels)


def test_reduce_filaments_keeps_base_plus_largest_and_merges_nearest_in_lab():
    mesh = _grid_box(2)
    # Paint 5 distinct colors on 5 of the 6 box faces (6 total filaments including white base).
    normals = mesh.face_normals
    faces_by_dir = [
        np.flatnonzero(normals[:, 2] > 0.9),   # +Z
        np.flatnonzero(normals[:, 2] < -0.9),  # -Z
        np.flatnonzero(normals[:, 0] > 0.9),   # +X
        np.flatnonzero(normals[:, 0] < -0.9),  # -X
        np.flatnonzero(normals[:, 1] > 0.9),   # +Y
    ]
    labels = np.zeros(len(mesh.faces), dtype=np.int32)
    # Give different counts so top 3 painted colors are deterministic: labels 1, 2, 3.
    labels[faces_by_dir[0]] = 1  # full face: bright red
    labels[faces_by_dir[1]] = 2  # full face: bright blue
    labels[faces_by_dir[2]] = 3  # full face: bright green
    labels[faces_by_dir[3][:4]] = 4  # small patch: crimson (nearest to red = 1)
    labels[faces_by_dir[4][:2]] = 5  # tiny patch: off-white (nearest to white base = 0)

    palette = {
        1: {"color": "#dc2626", "material": "pla"},
        2: {"color": "#2563eb", "material": "pla"},
        3: {"color": "#16a34a", "material": "pla"},
        4: {"color": "#b91c1c", "material": "pla"},
        5: {"color": "#f8fafc", "material": "pla"},
    }

    reduced, remap, stats = color_simplify.reduce_filaments(
        mesh, labels, palette, base_color="#ffffff", max_filaments=4
    )
    assert stats["filaments_before"] == 6
    assert stats["filaments_after"] <= 4
    assert remap[4] == 1  # crimson merged into red
    assert remap[5] == 0  # off-white merged into white base
    assert set(np.unique(reduced).tolist()) <= {0, 1, 2, 3}
