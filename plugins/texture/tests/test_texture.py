"""texture: closed output, regions respected, the budget kept, thin walls safe, mating faces plain."""

import importlib.util
import json
import math
import os

import numpy as np
import pytest
import trimesh
from manifold3d import Manifold, OpType

import texture_mesh as tm
import texture_tiles

spec = importlib.util.spec_from_file_location("texture_main", os.path.join(os.path.dirname(__file__), "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)

DEFAULTS = {
    "pattern": "knurl", "depth": 0.6, "scale": 0, "rotation": 0, "projection": "auto", "axis": "auto",
    "direction": "out", "invert": False, "region": {"exclude": [{"side": "top"}, {"side": "bottom"}]},
    "outside_only": True, "edge_fade": 1, "resolution": 0, "max_triangles": 1_000_000,
}


def run(mesh, neighbours=(), **params):
    p = {**DEFAULTS, **params}
    tile = texture_tiles.load(p["pattern"])
    p["scale"] = p["scale"] or tile.tile_mm
    return tm.texture(mesh.vertices, mesh.faces, tile, p, name="part", neighbours=neighbours)


def block(size, at=(0, 0, 0)):
    """A box as a neighbour: its vertices, faces and one pose."""
    box = trimesh.creation.box(size)
    return box.vertices, box.faces, [trimesh.transformations.translation_matrix(at)]


def rounded_box(w=60, d=40, h=20, r=8):
    from shapely.geometry import box

    return trimesh.creation.extrude_polygon(box(-w / 2 + r, -d / 2 + r, w / 2 - r, d / 2 - r).buffer(r, 16), h)


def gate(res):
    """The host gate's verdict: closed and manifold."""
    return tm.open_edges(res.faces) == 0 and tm.manifold_ok(res.vertices, res.faces)


def filleted_box():
    pts = [Manifold.sphere(4, 24).translate((x, y, z)) for x in (4, 36) for y in (4, 26) for z in (4, 16)]
    m = Manifold.batch_hull(pts).to_mesh()
    return trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts)


def knob():
    body = Manifold.cylinder(18, 20, 20, 48)
    bore = Manifold.cylinder(14, 3, 3, 24).translate((0, 0, -1))
    m = (body - bore).to_mesh()
    return trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts)


@pytest.mark.parametrize("make,pattern", [
    (lambda: trimesh.creation.box((30, 30, 30)), "diamond"),
    (lambda: trimesh.creation.cylinder(radius=15, height=25, sections=36), "knurl"),
    (filleted_box, "hex"),
])
def test_output_is_closed_and_manifold(make, pattern):
    res = run(make(), pattern=pattern, resolution=0.7)
    assert gate(res)
    assert res.stats["triangles_after"] > res.stats["triangles_before"]


def test_top_and_bottom_stay_flat_and_whole():
    box = trimesh.creation.box((30, 20, 10))
    res = run(box, pattern="hex", resolution=0.5)
    out = trimesh.Trimesh(res.vertices, res.faces, process=False)
    for side, z in ((1, 5.0), (-1, -5.0)):
        flat = out.face_normals[:, 2] * side > 1 - 1e-9
        assert np.abs(out.vertices[out.faces[flat]][..., 2] - z).max() < 1e-6
        assert out.area_faces[flat].sum() == pytest.approx(600, rel=1e-6)
    # the sides did move
    assert np.abs(out.vertices[:, 0]).max() > 15.3


def test_sides_only_region_leaves_the_rest_untouched():
    box = trimesh.creation.box((30, 30, 30))
    res = run(box, pattern="brick", region={"include": [{"side": "left"}]}, resolution=0.6)
    out = trimesh.Trimesh(res.vertices, res.faces, process=False)
    assert out.vertices[:, 0].min() < -15.2  # the left face is textured
    assert out.vertices[:, 0].max() == pytest.approx(15, abs=1e-6)
    assert np.abs(out.vertices[:, 1]).max() == pytest.approx(15, abs=1e-6)


def test_bore_is_left_plain_and_the_knob_gets_a_cylinder_projection():
    res = run(knob(), resolution=0.8)
    assert gate(res)
    assert res.stats["projection"] == "cylinder" and res.stats["axis"] == "z"
    assert res.stats["tiles_around"] == round(2 * math.pi * 20 / 3)
    r = np.linalg.norm(res.vertices[:, :2], axis=1)
    inner = r < 10
    assert np.abs(r[inner] - 3).max() < 0.01  # the bore's facets didn't move
    assert r.max() > 20.4


def test_budget_is_kept():
    cyl = trimesh.creation.cylinder(radius=20, height=40, sections=48)
    res = run(cyl, max_triangles=8_000)
    assert res.stats["triangles_after"] <= 8_000
    assert gate(res)
    assert any("8,000 triangles" in w for w in res.warnings)


def test_decimation_when_the_estimate_falls_short(monkeypatch):
    monkeypatch.setattr(tm, "FACE_AREA", 10.0)  # the estimate now thinks it needs very few faces
    cyl = trimesh.creation.cylinder(radius=10, height=15, sections=36)
    res = run(cyl, max_triangles=4_000)
    assert res.stats["triangles_after"] <= 4_000
    assert gate(res)


def test_inward_texture_is_clamped_on_a_thin_wall():
    outer = Manifold.cylinder(30, 20, 20, 96)
    inner = Manifold.cylinder(30, 19, 19, 96).translate((0, 0, 2))  # a 1 mm wall
    m = (outer - inner).to_mesh()
    tube = trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts)
    res = run(tube, pattern="knurl", depth=1.5, direction="in", resolution=0.8)
    assert gate(res)
    assert res.stats["clamped_points"] > 0
    assert any("thin" in w for w in res.warnings)
    r = np.linalg.norm(res.vertices[:, :2], axis=1)
    outer_wall = (r > 19.5) & (res.vertices[:, 2] > 3) & (res.vertices[:, 2] < 27)
    assert r[outer_wall].min() >= 20 - 0.4 - 0.02  # never past 40% of the wall
    assert r.max() <= 20 + 1e-6  # in keeps the size


def test_wall_thickness_sees_corners_and_ignores_the_ray_proxy():
    # A 1 mm thin-walled box: a dent beside the corner must see the side wall.
    m = (Manifold.cube((40, 30, 20)) - Manifold.cube((38, 28, 20)).translate((1, 1, 1))).to_mesh()
    cup = trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts)
    t = tm.wall_thickness(cup, np.array([[0.0, 0.5, 10.0]]), np.array([[-1.0, 0.0, 0.0]]))
    assert t[0] < 1.0  # straight in it is 40 mm of wall; at a slant the cavity is under 1 mm away
    # A solid ball over the ray proxy's size is solid all the way through.
    ball = trimesh.creation.icosphere(subdivisions=6, radius=30)
    pts = ball.vertices[:200]
    assert tm.wall_thickness(ball, pts, pts / 30).min() > 20


def test_open_mesh_is_refused():
    box = trimesh.creation.box((10, 10, 10))
    with pytest.raises(tm.TextureError, match="isn't closed: run repair first"):
        tm.texture(box.vertices, box.faces[:-1], texture_tiles.load("knurl"), {**DEFAULTS, "scale": 3}, name="lid")


def test_subdivision_keeps_neighbours_joined_and_edges_short():
    cyl = trimesh.creation.cylinder(radius=10, height=30, sections=32)
    v, f = tm.weld(cyl.vertices, cyl.faces)
    active = np.abs(cyl.face_normals[:, 2]) < 0.5
    sv, sf, sact, _ = tm.subdivide(v, f, active, 0.8, 10**7)
    assert tm.open_edges(sf) == 0
    e, eid = tm.edges_of(sf[sact])
    assert np.linalg.norm(sv[e[:, 0]] - sv[e[:, 1]], axis=1).max() <= 0.8 + 1e-9
    # same surface: the split faces still cover the original area exactly
    assert trimesh.Trimesh(sv, sf).area == pytest.approx(cyl.area, rel=1e-9)


@pytest.mark.parametrize("rotation", [0, 30, -45])
def test_seamless_around_a_cylinder(rotation):
    c = 2 * math.pi * 17
    factor, rot, around = tm.seamless(c, 3, 3, rotation)
    a, b = c * math.cos(math.radians(rot)) / (3 * factor), -c * math.sin(math.radians(rot)) / (3 * factor)
    assert a == pytest.approx(round(a), abs=1e-9) and b == pytest.approx(round(b), abs=1e-9)
    assert abs(factor - 1) < 0.1 and abs(rot - rotation) < 6


def test_every_shipped_texture_is_seamless_and_in_range():
    from concurrent.futures import ThreadPoolExecutor
    import make_textures

    names = list(texture_tiles.index())
    # Verify disk cache round-trip once, then check every shipped generator in memory across threads.
    cached = texture_tiles.load(names[0])
    assert cached.h.shape == (1024, 1024)

    def check(name):
        fn, _ = make_textures.TEXTURES[name]
        h = np.clip(fn(), 0, 1).astype(np.float32)
        assert h.shape == (1024, 1024), name
        assert 0 <= h.min() and h.max() <= 1 and h.max() - h.min() > 0.5, name
        step = max(np.abs(np.diff(h, axis=0)).max(), np.abs(np.diff(h, axis=1)).max())
        wrap = max(np.abs(h[0] - h[-1]).max(), np.abs(h[:, 0] - h[:, -1]).max())
        assert wrap <= step + 1e-6, name

    with ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 2)) as pool:
        list(pool.map(check, names))


def test_photo_tile_is_mirrored_seamless(tmp_path):
    from PIL import Image

    ramp = np.tile(np.linspace(0, 255, 300, dtype=np.uint8), (200, 1))
    Image.fromarray(ramp).save(tmp_path / "ramp.png")
    t = texture_tiles.from_photo(str(tmp_path / "ramp.png"))
    assert np.abs(t.h[:, 0] - t.h[:, -1]).max() < 1e-6
    assert np.abs(t.h[0] - t.h[-1]).max() < 1e-6
    assert t.aspect == pytest.approx(200 / 300, rel=0.02)


def test_inside_corners_are_valleys_and_outside_ones_are_not():
    m = (Manifold.cube((60, 40, 5)) + Manifold.cube((5, 40, 40))).to_mesh()
    v, f = tm.weld(m.vert_properties[:, :3], m.tri_verts)
    normals, _ = tm.clay_region.face_normals(v, f)
    edges, crease, valley = tm.crease_edges(v, f, normals)
    mid = (v[edges[:, 0]] + v[edges[:, 1]]) / 2
    inside = np.isclose(mid[:, 0], 5) & np.isclose(mid[:, 2], 5)
    assert valley[inside].all() and inside[valley].all()
    assert crease[valley].all() and (crease & ~valley).sum() > 0


def test_offset_slides_the_pattern_and_smoothing_softens_it():
    tile = texture_tiles.load("grid")
    frame = tm.Frame("planar", np.array([0.0, 0, 1]), np.zeros(3), tile_w=5, tile_h=5)
    pts = np.column_stack([np.linspace(0, 10, 200), np.zeros(200), np.zeros(200)])
    n = np.tile([0.0, 0, 1], (200, 1))
    moved = tm.heights(pts, n, tm.replace(frame, offset=(1.25, 0.0)), tile.h)
    shifted = tm.heights(pts + [1.25, 0, 0], n, frame, tile.h)
    assert np.allclose(moved, shifted, atol=1e-6)
    box = trimesh.creation.box((30, 30, 30))
    sharp, soft = run(box, pattern="grid", resolution=0.5), run(box, pattern="grid", resolution=0.5, smoothing=1.0)
    spread = lambda r: np.ptp(np.abs(r.vertices[:, 0])[np.abs(r.vertices[:, 0]) > 14])
    assert spread(soft) < spread(sharp)


def test_a_painted_dab_textures_part_of_a_face_and_stays_closed(tmp_path):
    import json

    box = trimesh.creation.box((30, 30, 30))
    sel = tmp_path / "sel.json"
    front = np.flatnonzero(box.face_normals[:, 1] < -0.99).tolist()
    sel.write_text(json.dumps({"triangles": front, "strokes": [{"add": True, "dabs": [[0, -15, 0, 5, 0, -1, 0]]}]}))
    res = run(box, pattern="dots", resolution=0.5, region={"include": [{"selection": {"id": "s", "file": str(sel)}}]})
    assert gate(res)
    moved = res.vertices[res.vertices[:, 1] < -15 - 1e-6]
    assert len(moved) and np.all(np.hypot(moved[:, 0], moved[:, 2]) < 5)


def test_a_selection_counts_faces_in_the_input_order_past_dropped_slivers(tmp_path):
    # A CAD fan writes faces that weld to a line; the selection's indices still name
    # the input's faces.
    import json

    box = trimesh.creation.box((30, 30, 30))
    v = np.vstack([box.vertices, box.vertices[:1] + 1e-6])
    sliver = [[0, len(v) - 1, 1]]
    f = np.vstack([sliver, box.faces])
    front = (np.flatnonzero(box.face_normals[:, 1] < -0.99) + 1).tolist()
    sel = tmp_path / "sel.json"
    sel.write_text(json.dumps({"triangles": front, "strokes": [{"add": True, "faces": front}]}))
    region = {"include": [{"selection": {"id": "s", "file": str(sel)}}]}
    res = run(trimesh.Trimesh(v, f, process=False), pattern="dots", resolution=1, region=region)
    assert gate(res)
    moved = res.vertices[np.abs(res.vertices[:, 1]) > 15 + 1e-6]
    assert len(moved) and np.all(moved[:, 1] < 0)


def test_a_big_wall_beside_pockets_stays_outside_however_few_faces_cast():
    # A wall is a few big triangles, a pocket hundreds of small ones. A wall that casts no
    # ray must not take the answer of the pocket its centre happens to be nearest.
    body = Manifold.cube((110, 50, 20))
    pockets = [Manifold.cylinder(18, 6, 6, 64).translate((x, y, 3)) for x in range(15, 100, 16) for y in (13, 37)]
    m = (body - Manifold.batch_boolean(pockets, OpType.Add)).to_mesh()
    part = trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts)
    upright = np.abs(part.face_normals[:, 2]) < 0.5
    hidden = tm.hidden_faces(part, upright, max_rays=300)
    c = part.triangles_center
    on_wall = upright & (np.isclose(c[:, 0], 0) | np.isclose(c[:, 0], 110) | np.isclose(c[:, 1], 0) | np.isclose(c[:, 1], 50))
    assert on_wall.sum() and not hidden[on_wall].any()
    in_pocket = upright & ~on_wall
    assert hidden[in_pocket].mean() > 0.95


def test_faces_close_to_another_part_stay_plain_and_the_rest_are_textured():
    box = trimesh.creation.box((40, 40, 20))
    # A lug 0.3 mm off the +Y wall, 10 mm wide and 10 mm tall.
    res = run(box, [block((10, 4, 10), (0, 22.3, 0))], pattern="dots", resolution=0.7)
    assert gate(res)
    assert res.stats["kept_clear_mm2"] > 100
    moved = res.vertices[res.vertices[:, 1] > 20 + 1e-6]
    assert len(moved)
    # depth 0.6 + clearance 0.5 past the lug's edge, less the wall's gap to it
    reach = math.sqrt(1.1**2 - 0.3**2)
    assert np.all((np.abs(moved[:, 0]) > 5 + reach - 0.5) | (np.abs(moved[:, 2]) > 5 + reach - 0.5))
    assert np.any(np.abs(moved[:, 0]) > 12)
    # What it leaves plain and what it textures add up to what it was asked to texture.
    plain = run(box, pattern="dots", resolution=0.7)
    assert res.stats["region_area_mm2"] + res.stats["kept_clear_mm2"] == pytest.approx(plain.stats["region_area_mm2"], abs=0.2)


def test_nothing_that_moved_comes_within_the_depth_plus_the_gap():
    # 30 degrees, since a quarter turn of a box hides a transposed inverse.
    box = trimesh.creation.box((40, 40, 20))
    lug = trimesh.creation.box((12, 2, 10))
    T = trimesh.transformations
    pose = T.translation_matrix((0, 24, 0)) @ T.rotation_matrix(math.radians(30), (0, 0, 1))
    res = run(box, [(lug.vertices, lug.faces, [pose])], pattern="dots", resolution=0.7)
    placed = trimesh.Trimesh(T.transform_points(lug.vertices, pose), lug.faces)
    moved = res.vertices[res.vertices[:, 1] > 20 + 1e-6]
    start = moved.copy()
    start[:, 1] = 20
    assert trimesh.proximity.closest_point(placed, start)[1].min() >= 0.6 + 0.5


def test_near_others_matches_the_exact_distance_under_any_pose():
    rng = np.random.default_rng(1)
    for _ in range(4):
        box = trimesh.creation.box(rng.uniform(5, 40, 3))
        pose = trimesh.transformations.random_rotation_matrix(rng.random(3))
        pose[:3, 3] = rng.uniform(-5, 5, 3)
        mm = float(rng.uniform(0.7, 2.5))
        local = trimesh.sample.sample_surface(box, 3000, seed=7)[0] + rng.normal(0, mm, (3000, 3))
        near = tm.near_others([(box.vertices, box.faces, [pose])], trimesh.transformations.transform_points(local, pose), mm)
        true = np.abs(trimesh.proximity.signed_distance(box, local))
        assert near[true <= 0.85 * mm].all()
        assert not near[true > 1.15 * mm].any()


def test_faces_a_part_swings_past_stay_plain_too():
    box = trimesh.creation.box((40, 40, 20))
    still, faces, _ = block((10, 4, 10))
    poses = [trimesh.transformations.translation_matrix(at) for at in ((0, 22.3, 0), (0, -22.3, 0))]
    res = run(box, [(still, faces, poses)], pattern="dots", resolution=0.7)
    assert gate(res)
    moved = res.vertices[res.vertices[:, 1] < -20 - 1e-6]
    assert len(moved) and np.all((np.abs(moved[:, 0]) > 5) | (np.abs(moved[:, 2]) > 5))


def test_a_patch_beside_another_part_too_small_for_the_pattern_stays_plain():
    body = Manifold.cube((60, 60, 20), True) + Manifold.cube((8, 8, 8), True).translate((0, 34, 0))
    m = body.to_mesh()
    part = trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts)
    boss = lambda r: r.vertices[(r.vertices[:, 1] > 31) & (np.abs(r.vertices[:, 2]) < 3)]
    alone = run(part, pattern="dots", scale=8, resolution=0.8)
    assert np.abs(boss(alone)[:, 0]).max() > 4 + 1e-3
    # Something sits on the boss's end, 1 mm of its 8 mm walls is close to it.
    res = run(part, [block((8, 4, 8), (0, 40.3, 0))], pattern="dots", scale=8, resolution=0.8)
    assert gate(res)
    assert np.abs(boss(res)[:, 0]).max(initial=0) <= 4 + 1e-6
    assert res.vertices[:, 0].max() > 30 + 1e-3


def test_a_face_wholly_beside_another_part_keeps_its_exact_triangles():
    body = Manifold.cube((60, 60, 20), True) + Manifold.cube((8, 8, 8), True).translate((0, 34, 0))
    m = body.to_mesh()
    part = trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts)
    end = part.triangles[np.isclose(part.triangles_center[:, 1], 38) & (part.face_normals[:, 1] > 0.99)]
    nb = trimesh.creation.box((8, 4, 8))
    res = run(part, [(nb.vertices, nb.faces, [trimesh.transformations.translation_matrix((0, 40.3, 0))])],
              pattern="dots", scale=8, resolution=0.8)
    have = {tuple(sorted(map(tuple, t))) for t in np.round(res.vertices[res.faces], 6)}
    for t in np.round(end, 6):
        assert tuple(sorted(map(tuple, t))) in have


def test_a_small_patch_far_from_another_part_keeps_its_texture():
    # At a 30 mm tile no wall can hold two. Only those beside what the pin cleared go plain.
    box = trimesh.creation.box((40, 40, 20))
    res = run(box, [block((4, 40, 20), (-22.3, 0, 0))], pattern="dots", scale=30, resolution=0.5)
    assert gate(res)
    assert np.any(res.vertices[:, 0] > 20 + 1e-3), "the far wall went plain"
    assert res.vertices[:, 0].min() >= -20 - 1e-6


def test_the_largest_patch_stays_even_when_every_patch_is_small():
    # Clearing both Y walls leaves the X walls, each too small for two tiles and beside what went.
    box = trimesh.creation.box((12, 12, 6))
    sides = [block((12, 2, 6), (0, 7.3, 0)), block((12, 2, 6), (0, -7.3, 0))]
    res = run(box, sides, pattern="dots", scale=8, resolution=0.3, edge_fade=0.3, projection="triplanar")
    assert np.abs(res.vertices[:, 0]).max() > 6 + 1e-3


def test_a_scrap_the_block_leaves_on_a_wall_stays_plain_and_counts_as_kept_clear():
    # The block leaves about 2 mm and 5 mm at the ends of the 40 mm wall, too narrow for two
    # 8 mm tiles. It stops 3 mm short of the -X wall, so no other wall is within its reach.
    box = trimesh.creation.box((40, 40, 20))
    res = run(box, [block((31, 4, 20), (-1.5, 22.3, 0))], pattern="dots", scale=8, resolution=0.7)
    assert gate(res)
    assert res.vertices[:, 1].max() <= 20 + 1e-6
    assert res.stats["kept_clear_mm2"] == pytest.approx(40 * 20, abs=1)
    assert res.stats["region_area_mm2"] == pytest.approx(3 * 40 * 20, abs=1)


def paint(tmp_path, box, dabs, normals):
    faces = np.flatnonzero(np.any([box.face_normals @ np.array(n) > 0.99 for n in normals], axis=0)).tolist()
    sel = tmp_path / "sel.json"
    sel.write_text(json.dumps({"triangles": faces, "strokes": [{"add": True, "dabs": dabs}]}))
    return {"include": [{"selection": {"id": "s", "file": str(sel)}}]}


def test_paint_wholly_beside_another_part_is_a_clear_error(tmp_path):
    box = trimesh.creation.box((40, 40, 20))
    region = paint(tmp_path, box, [[0, 20, 0, 3, 0, 1, 0]], [(0, 1, 0)])
    with pytest.raises(tm.TextureError, match="keep_clear"):
        run(box, [block((10, 4, 10), (0, 21.3, 0))], pattern="dots", resolution=0.4, region=region)


def test_what_is_left_of_a_painted_stroke_beside_another_part_stays_however_small(tmp_path):
    # The lug clears the first dab's near side. What is left of it is under two 8 mm tiles and
    # beside what went, and the second dab is the biggest patch.
    box = trimesh.creation.box((40, 40, 20))
    region = paint(tmp_path, box, [[7, 20, 0, 6, 0, 1, 0], [-12, -20, 0, 8, 0, -1, 0]], [(0, 1, 0), (0, -1, 0)])
    res = run(box, [block((10, 4, 10), (0, 21.3, 0))], pattern="dots", scale=8, resolution=0.6, edge_fade=0.3, region=region)
    moved = res.vertices[res.vertices[:, 1] > 20 + 1e-6]
    assert np.any(moved[:, 0] > 7), "the rest of the dab was dropped"


def test_a_painted_wall_beside_a_cleared_wall_stays_however_small(tmp_path):
    # At a 30 mm tile the +X wall is under two tiles and meets the cleared +Y wall.
    box = trimesh.creation.box((40, 30, 20))
    dabs = [[0, 15, 0, 4, 0, 1, 0], [20, 5, 0, 8, 1, 0, 0], [0, -15, 0, 8, 0, -1, 0]]
    region = paint(tmp_path, box, dabs, [(0, 1, 0), (1, 0, 0), (0, -1, 0)])
    res = run(box, [block((44, 4, 24), (0, 17.3, 0))], pattern="knurl", scale=30, resolution=0.6, edge_fade=0.3, region=region)
    assert res.vertices[:, 0].max() > 20 + 1e-3, "the painted wall was dropped"


def test_every_face_close_to_another_part_is_a_clear_error():
    box = trimesh.creation.box((10, 10, 10))
    with pytest.raises(tm.TextureError, match="keep_clear"):
        run(box, [block((12, 12, 12))], pattern="dots", resolution=0.8)


def test_walls_all_round_wrap_with_a_whole_number_of_tiles():
    res = run(rounded_box(), pattern="zigzag", resolution=0.8)
    assert gate(res)
    s = res.stats
    assert s["projection"] == "wrap" and s["axis"] == "z"
    perimeter = 2 * (44 + 24) + 2 * math.pi * 8
    assert s["tiles_around"] * s["tile_mm"][0] == pytest.approx(perimeter, abs=0.1)


def test_a_wall_kept_clear_still_counts_toward_the_wrap():
    # The panel can't see keep_clear, and a part's pattern shouldn't change when a neighbour moves.
    res = run(trimesh.creation.box((100, 50, 30)), [block((100, 4, 30), (0, 27.3, 0))], pattern="zigzag", resolution=0.8)
    assert gate(res)
    s = res.stats
    assert s["projection"] == "wrap" and s["axis"] == "z"
    assert s["tiles_around"] * s["tile_mm"][0] == pytest.approx(300, abs=0.1)
    assert res.vertices[:, 1].max() <= 25 + 1e-6


def test_a_wrap_with_no_closed_loop_says_it_fell_back(monkeypatch):
    monkeypatch.setattr(tm, "outline_of", lambda *a: None)
    res = run(trimesh.creation.box((30, 30, 30)), pattern="dots", resolution=1, projection="wrap")
    assert res.stats["projection"] == "triplanar"
    assert any("blended from three sides" in w for w in res.warnings)


def test_wrap_keeps_the_pattern_on_a_wall_wider_than_the_ring():
    base = Manifold.cube((40, 40, 10), True).translate((0, 0, 5))
    body = base + Manifold.cube((30, 30, 20), True).translate((0, 0, 20))
    m = body.to_mesh()
    res = run(trimesh.Trimesh(m.vert_properties[:, :3], m.tri_verts), pattern="zigzag", resolution=0.5)
    assert res.stats["projection"] == "wrap"
    wall = res.vertices[(res.vertices[:, 1] > 20 - 1e-3) & (res.vertices[:, 2] > 2) & (res.vertices[:, 2] < 8)]

    def spread(lo, hi):
        rows = [wall[(np.abs(wall[:, 2] - z) < 0.1) & (wall[:, 0] > lo) & (wall[:, 0] < hi)] for z in np.arange(2.5, 7.5, 0.3)]
        return np.median([np.ptp(r[:, 1]) for r in rows if len(r) > 3])

    assert spread(15.5, 18.5) > 0.5 * spread(-10, 10)


@pytest.mark.parametrize("region,why", [
    ({"include": [{"side": "front"}]}, "one wall"),
    ({"exclude": []}, "the caps count too"),
])
def test_a_region_that_isnt_walls_all_round_does_not_wrap(region, why):
    res = run(trimesh.creation.box((30, 30, 30)), pattern="dots", resolution=1, region=region)
    assert res.stats["projection"] == "triplanar", why


def test_the_pattern_keeps_its_contrast_around_a_rounded_corner_and_across_the_seam():
    box = rounded_box()
    v, f = tm.weld(box.vertices, box.faces)
    normals, _ = tm.clay_region.face_normals(v, f)
    z = np.array([0.0, 0.0, 1.0])
    mask = np.abs(normals @ z) < 0.5
    tile = texture_tiles.load("zigzag")
    outline = tm.outline_of(v, f, mask, z, 0.05)
    side = outline.length / round(outline.length / tile.tile_mm)
    lengthwise = np.column_stack([outline.points, np.full(len(outline.points), 10.0)])
    out = np.roll(outline.points, -1, axis=0) - outline.points
    outward = np.column_stack([out[:, 1], -out[:, 0], np.zeros(len(out))])
    outward /= np.linalg.norm(outward, axis=1, keepdims=True)
    blurred = texture_tiles.blurred(tile.h, 2)

    def walk(kind):
        frame = tm.Frame(kind, z, np.zeros(3), 0, side, side * tile.aspect, outline=outline)
        return tm.heights(lengthwise, outward, frame, blurred)

    arc = (np.abs(outward[:, 0]) > 0.5) & (np.abs(outward[:, 1]) > 0.5)
    flat = np.abs(outward[:, 1]) > 0.999
    wrap = walk("wrap")
    assert np.ptp(wrap[arc]) > 0.9 * np.ptp(wrap[flat])
    assert np.ptp(walk("triplanar")[arc]) < np.ptp(wrap[arc])
    assert np.abs(np.diff(wrap, append=wrap[0])).max() < 0.1


def test_the_host_s_flat_poses_reach_texture_and_the_switch_turns_them_off(tmp_path):
    stl = tmp_path / "neighbour-lid.stl"
    trimesh.creation.box((2, 2, 2)).export(stl)
    pose = list(np.eye(4).reshape(-1))
    pose[3] = 5.0
    obj = {"neighbours": [{"id": "lid", "stl": str(stl), "poses": [pose]}]}

    [(vertices, faces, poses)] = main.neighbours_of(obj, {"keep_clear": True})
    assert len(vertices) and len(faces)
    assert poses[0][:3, 3].tolist() == [5.0, 0.0, 0.0]
    assert main.neighbours_of(obj, {"keep_clear": False}) == []


def test_the_summary_says_what_stayed_plain_and_how_it_wrapped():
    res = run(rounded_box(), [block((20, 4, 10), (0, 22.3, 0))], pattern="zigzag", resolution=0.8)
    tile = texture_tiles.load("zigzag")
    text = main.summary("Case", tile, {**DEFAULTS, "region": DEFAULTS["region"]}, res.stats)
    assert "faces that meet other parts are plain" in text
    assert "tiles around the Z axis" in text


@pytest.mark.parametrize("excluded,verb", [(["top"], "is"), (["sides"], "are"), (["top", "bottom"], "are")])
def test_the_plain_phrase_agrees_with_what_it_names(excluded, verb):
    region = {"exclude": [{"side": s} for s in excluded]}
    assert f" {verb} plain" in main.plain_phrase(region, 0, 1.0, 0)


def test_a_warning_names_what_keep_clear_could_not_see():
    obj = {"neighbours_left_out": [{"id": "lid", "why": "hidden"}, {"id": "pin", "why": "failed"}]}
    warning = main.left_out_warning(obj, {"keep_clear": True})
    assert "lid (hidden)" in warning and "pin (failed)" in warning
    assert main.left_out_warning(obj, {"keep_clear": False}) is None
    assert main.left_out_warning({"neighbours_left_out": []}, {"keep_clear": True}) is None


def test_the_held_hardware_warning_names_only_what_keep_clear_isn_t_keeping_off():
    obj = {"id": "case", "neighbours": [{"id": "shown"}],
           "hardware": [{"id": "shown", "feature": "press"}, {"id": "hidden", "feature": "press"}, {"id": "loose", "feature": None}]}
    on = main.held_warning(obj, {"keep_clear": True, "direction": "out"}, 0)
    assert "holds hidden:" in on
    off = main.held_warning(obj, {"keep_clear": False, "direction": "out"}, 0)
    assert "holds shown, hidden:" in off
    assert main.held_warning(obj, {"keep_clear": False, "direction": "in"}, 0) is None
    assert main.held_warning(obj, {"keep_clear": False, "direction": "out"}, 3) is None
    assert main.held_warning({"id": "case", "hardware": [], "neighbours": []}, {"keep_clear": True, "direction": "out"}, 0) is None
