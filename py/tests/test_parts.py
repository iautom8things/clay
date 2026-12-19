"""The part engine (clay_py.parts): parts stop at creases, rules come back exactly on the
same render and follow a changed one, refine() puts a part's border on its crease, and the
tree doesn't depend on face winding."""

import hashlib
import struct

import numpy as np
import pytest
from manifold3d import Manifold

from clay_py import parts

SEGMENTS = 48
HEAD = (0, -3, 82)


def triangles(manifold) -> np.ndarray:
    mesh = manifold.to_mesh()
    return np.asarray(mesh.vert_properties)[:, :3][np.asarray(mesh.tri_verts)].astype(np.float32)


def figure() -> np.ndarray:
    """A head on a neck, a tapered torso, two arms and two legs, unioned so every joint is a
    concave crease. Mirror-symmetric in x only: the head leans forward."""
    body = (
        Manifold.sphere(14, SEGMENTS).translate(HEAD)
        + Manifold.cylinder(14, 6, 6, SEGMENTS).translate((0, -1, 60))
        + Manifold.cylinder(32, 12, 10, SEGMENTS).scale((1, 0.7, 1)).translate((0, 2, 30))
    )
    for s in (-1, 1):
        body = body + Manifold.cylinder(26, 4, 4, SEGMENTS).rotate((0, s * 120, 0)).translate((s * 8, 0, 56))
        body = body + Manifold.cylinder(32, 5, 5, SEGMENTS).translate((s * 6, 0, 0))
    return triangles(body)


def plate() -> np.ndarray:
    """A 60 x 40 x 6 CAD plate with a 16 mm bore."""
    return triangles(Manifold.cube((60, 40, 6)) - Manifold.cylinder(10, 8, 8, SEGMENTS).translate((30, 20, -2)))


def subdivide(tri):
    """Each triangle into four at its edge midpoints; also each new face's original face."""
    a, b, c = tri[:, 0], tri[:, 1], tri[:, 2]
    ab, bc, ca = (a + b) / 2, (b + c) / 2, (c + a) / 2
    quads = [np.stack(x, 1) for x in ((a, ab, ca), (ab, b, bc), (ca, bc, c), (ab, bc, ca))]
    return np.concatenate(quads), np.tile(np.arange(len(tri)), 4)


def normals(tri):
    n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0]).astype(np.float64)
    return n / np.linalg.norm(n, axis=1)[:, None]


def mask(tree, node):
    out = np.zeros(tree.F, bool)
    out[parts.faces(tree, node)] = True
    return out


def iou(tree, a, b):
    return tree.face_area[a & b].sum() / tree.face_area[a | b].sum()


@pytest.fixture(scope="module")
def fig():
    return figure()


@pytest.fixture(scope="module")
def tree(fig):
    return parts.prepare(fig)


def top_of_head(tree):
    return int(np.argmax(tree.cen[:, 2]))


def mid_arm(tree, side=1):
    """A face halfway along the arm on the given side of x = 0."""
    x = side * tree.cen[:, 0]
    return int(np.flatnonzero((x > 16) & (x < 22))[0])


TREE_ARRAYS = ("leaf", "parent", "left", "right", "height", "area", "lo", "hi", "leafpos", "face_order", "leaf_start", "rim_order", "rim_start")


def test_the_tree_is_the_same_every_run(fig, tree):
    again = parts.prepare(fig)
    for name in TREE_ARRAYS:
        np.testing.assert_array_equal(getattr(again, name), getattr(tree, name), err_msg=name)


def test_every_node_is_one_range_and_heights_rise(tree):
    assert tree.root == tree.N - 1 and tree.parent[tree.root] == -1
    child = np.flatnonzero(tree.parent >= 0)
    assert np.all(tree.height[tree.parent[child]] > tree.height[child]), "strictly increasing up the tree"
    assert np.all(tree.area[tree.parent[child]] > tree.area[child])
    assert sorted(tree.face_order.tolist()) == list(range(tree.F))
    for node in (tree.root, parts.natural(tree, 0), int(tree.parent[tree.leaf[0]])):
        got = np.sort(parts.faces(tree, node))
        want = np.flatnonzero((tree.lo[node] <= tree.leafpos[tree.leaf]) & (tree.leafpos[tree.leaf] < tree.hi[node]))
        np.testing.assert_array_equal(got, want)
        assert parts.faces(tree, node).size and tree.face_area[got].sum() == pytest.approx(tree.area[node])


def test_a_flipped_copy_gives_the_same_tree(fig, tree):
    flipped = fig.copy()
    pick = np.random.default_rng(0).choice(len(fig), len(fig) // 50, replace=False)
    flipped[pick] = flipped[pick][:, [0, 2, 1]]
    again = parts.prepare(flipped)
    for name in TREE_ARRAYS:
        np.testing.assert_array_equal(getattr(again, name), getattr(tree, name), err_msg=name)
    for node in parts.stops(tree, top_of_head(tree)):
        np.testing.assert_array_equal(parts.refine(again, node), parts.refine(tree, node))


def test_a_click_on_the_head_stops_at_the_neck(fig, tree):
    got = mask(tree, parts.natural(tree, top_of_head(tree)))
    head = np.all(np.abs(np.linalg.norm(fig - np.float32(HEAD), axis=2) - 14) < 0.05, axis=1)
    assert iou(tree, got, head) > 0.97
    assert tree.face_area[got & ~head].sum() < 0.02 * tree.face_area[head].sum(), "only faces on the crease"
    assert tree.cen[got, 2].min() > 66, "none down the neck"


def test_an_arm_stops_at_the_shoulder_and_bigger_takes_more(tree):
    face = mid_arm(tree)
    node = parts.natural(tree, face)
    assert tree.cen[parts.faces(tree, node), 0].min() > 6, "the arm, not the torso"
    ladder = parts.stops(tree, face)
    assert node in ladder
    assert all(tree.area[b] >= parts.STEP * tree.area[a] for a, b in zip(ladder, ladder[1:]))
    assert tree.area[ladder[-1]] * parts.STEP > tree.total, "up to the whole figure"


def test_cad_faces_and_the_bore_are_each_one_part():
    tri = plate()
    tree = parts.prepare(tri)
    n = normals(tri)
    top = np.flatnonzero((n[:, 2] > 0.99) & (tree.cen[:, 2] > 5.99))
    bore = np.flatnonzero((np.abs(n[:, 2]) < 0.01) & (np.hypot(tree.cen[:, 0] - 30, tree.cen[:, 1] - 20) < 8.5))
    for want in (top, bore):
        got = parts.faces(tree, parts.natural(tree, int(want[0])))
        assert sorted(got.tolist()) == want.tolist()


def test_a_rule_resolves_exactly_on_its_own_render(tree, monkeypatch):
    monkeypatch.setattr(tree, "sha256", "a" * 64)
    for face in (top_of_head(tree), mid_arm(tree), int(np.argmin(tree.cen[:, 2]))):
        for node in parts.stops(tree, face):
            rule = parts.describe(tree, node, face, tree.cen[face], tree.sha256)
            assert rule["stl_sha256"] == tree.sha256 and rule["face"] == face
            assert parts.resolve(tree, rule) == node
            # without the render's hash it finds the face by its point, and the same node
            assert parts.resolve(tree, {k: v for k, v in rule.items() if k != "stl_sha256"}) == node


def test_a_rule_without_an_area_is_the_natural_part(tree):
    face = top_of_head(tree)
    assert parts.resolve(tree, {"at": tree.cen[face].tolist()}) == parts.natural(tree, face)


def test_a_rule_follows_a_subdivided_render(fig, tree):
    fine, parent = subdivide(fig)
    other = parts.prepare(fine)
    for face in (top_of_head(tree), mid_arm(tree), int(np.argmin(tree.cen[:, 2]))):
        node = parts.natural(tree, face)
        rule = parts.describe(tree, node, face, tree.cen[face], "old")
        got = mask(other, parts.resolve(other, rule, "new"))
        assert iou(other, mask(tree, node)[parent], got) >= 0.9


def test_follow_rewrites_a_rule_for_the_new_render(fig, tree):
    fine, _ = subdivide(fig)
    other = parts.prepare(fine)
    other.sha256 = "new"
    face = mid_arm(tree)
    node = parts.natural(tree, face)
    rule = parts.describe(tree, node, face, tree.cen[face], "old")
    got, moved = parts.follow(other, rule)
    assert moved["stl_sha256"] == "new" and moved["area_mm2"] == other.area[got] and moved["part_mm2"] == other.total
    assert parts.resolve(other, moved) == got and parts.follow(other, moved)[1] == moved, "on its render a rule stays put"


@pytest.mark.parametrize("about", ["origin", "centre"])
def test_a_rule_follows_a_uniform_rescale(fig, tree, about):
    centre = (tree.bbox[0] + tree.bbox[1]) / 2 if about == "centre" else np.zeros(3)
    bigger = parts.prepare((fig - centre) * 1.5 + centre)
    for face in (top_of_head(tree), mid_arm(tree)):
        node = parts.natural(tree, face)
        rule = parts.describe(tree, node, face, tree.cen[face], "old")
        got = np.sort(parts.faces(bigger, parts.resolve(bigger, rule, "new")))
        np.testing.assert_array_equal(got, np.sort(parts.faces(tree, node)))


def test_a_point_off_the_surface_is_refused(tree):
    with pytest.raises(ValueError, match="mm from the surface"):
        parts.resolve(tree, {"at": [0, 0, 200], "area_mm2": 100.0})
    with pytest.raises(ValueError, match="is a point"):
        parts.resolve(tree, {"at": [0, 0], "area_mm2": 100.0})


def test_a_click_takes_its_part_and_inside_another_colours_stroke_a_part_of_it(tree):
    head, arm = top_of_head(tree), mid_arm(tree)
    natural = parts.natural(tree, arm)
    # A stroke elsewhere, a stroke in the same colour, or a bigger one leaves the arm's
    # natural part alone.
    for node, face, key in ((parts.natural(tree, head), head, "skin"), (natural, arm, "erase"), (tree.root, head, "skin")):
        assert parts.region(tree, [{"node": node, "face": face, "key": key}], arm, "erase") == natural
    # A Remove where the arm was painted whole takes the arm's child under it.
    took = parts.region(tree, [{"node": natural, "face": arm, "key": "skin"}], arm, "erase")
    assert tree.parent[took] == natural and mask(tree, took)[arm]
    # The resize ladder runs to the whole figure whatever else is painted.
    strokes = [{"node": parts.natural(tree, head), "face": head, "key": "skin"}]
    assert tree.area[parts.stops(tree, arm, strokes, "red")[-1]] * parts.STEP > tree.total


def test_smaller_strokes_sit_on_top_and_equal_ones_in_order(tree, monkeypatch):
    monkeypatch.setattr(tree, "sha256", "r" * 64)
    head, arm = top_of_head(tree), mid_arm(tree)
    node = parts.natural(tree, arm)
    whole = {"rule": parts.describe(tree, tree.root, head, tree.cen[head], tree.sha256), "key": "skin"}
    red = {"rule": parts.describe(tree, node, arm, tree.cen[arm], tree.sha256), "key": "red"}
    arm_faces = mask(tree, node)
    for items, small in (([whole, red], 1), ([red, whole], 0)):
        owner = parts.replay(tree, items)
        assert (owner[arm_faces] == small).all() and (owner[~arm_faces] == 1 - small).all()
    assert (parts.replay(tree, [red, {**red, "key": "blue"}])[arm_faces] == 1).all(), "the later of equal parts"
    assert parts.layers(tree, [node, tree.root, node]) == [1, 0, 2]


def crease_fit(tree, faces):
    """Of a face set's border on the figure: the share of its edges whose crease is above
    the median, and how far (mm) its farthest edge is off the head/neck crease, where the
    head's sphere meets the neck's cylinder."""
    inside = np.zeros(tree.F, bool)
    inside[faces] = True
    h = np.arange(3 * tree.F)
    h = h[(tree.tw > h) & (inside[h // 3] != inside[np.maximum(tree.tw, 0) // 3])]
    f, k = h // 3, h % 3
    tri = tree.triangles.astype(np.float64)
    mid = (tri[f, k] + tri[f, (k + 1) % 3]) / 2
    off = np.maximum(np.abs(np.linalg.norm(mid - HEAD, axis=1) - 14), np.abs(np.hypot(mid[:, 0], mid[:, 1] + 1) - 6))
    return float((tree.hrank[h] > tree.E // 2).mean()), float(off.max())


def head_faces(fig):
    return np.all(np.abs(np.linalg.norm(fig - np.float32(HEAD), axis=2) - 14) < 0.05, axis=1)


def head_part(tree, fig):
    """The part on the head's resize ladder nearest the head's own area."""
    want = tree.face_area[head_faces(fig)].sum()
    return min(parts.stops(tree, top_of_head(tree)), key=lambda v: abs(np.log(tree.area[v] / want)))


def test_refine_puts_a_border_that_wandered_back_on_its_crease(fig):
    # Leaves that cross any crease, up to 0.2 % of the area: the head's part ends where its
    # leaves do, off the neck crease, as parts below the natural level do on a real
    # figure's weak creases.
    tree = parts.prepare(fig, {"lam": 10.0, "max_frac": 0.002})
    face = top_of_head(tree)
    node = head_part(tree, fig)
    share, off = crease_fit(tree, parts.faces(tree, node))
    assert off > 5 and share < 0.95, "the border wanders off the crease"
    got = parts.refine(tree, node, keep=[face])
    share, off = crease_fit(tree, got)
    assert off < 0.6 and share == 1.0, "every border edge on the crease"
    head = head_faces(fig)
    assert iou(tree, mask(tree, node), head) < 0.98 < 0.995 < iou(tree, np.isin(np.arange(tree.F), got), head)


def test_refine_leaves_borders_on_sharp_creases_and_holes_alone(tree):
    plate_tree = parts.prepare(plate())
    for face in (0, int(np.argmax(plate_tree.cen[:, 2]))):
        node = parts.natural(plate_tree, face)
        np.testing.assert_array_equal(np.sort(parts.refine(plate_tree, node)), np.sort(parts.faces(plate_tree, node)))
    # The arm's flat end is its own part, a hole in the arm's part within reach of its border.
    fine = parts.prepare(subdivide(figure())[0])
    arm = parts.natural(fine, mid_arm(fine))
    np.testing.assert_array_equal(np.sort(parts.refine(fine, arm)), np.sort(parts.faces(fine, arm)))


def test_refine_keeps_its_own_face(fig):
    tree = parts.prepare(fig, {"lam": 10.0, "max_frac": 0.002})
    node = head_part(tree, fig)
    inside = mask(tree, node)
    h = np.arange(3 * tree.F)
    across = (tree.tw >= 0) & (inside[h // 3] != inside[np.maximum(tree.tw, 0) // 3])
    rim_in = np.unique(h[across & inside[h // 3]] // 3)
    rim_out = np.unique(h[across & ~inside[h // 3]] // 3)
    plain = parts.refine(tree, node)
    assert not np.isin(rim_in, plain).all() and np.isin(rim_out, plain).any(), "the border moves both ways"
    for face in np.r_[rim_in, rim_out]:
        assert face in parts.refine(tree, node, keep=[face])


def test_replay_refines_only_when_asked(fig):
    tree = parts.prepare(fig, {"lam": 10.0, "max_frac": 0.002})
    tree.sha256 = "r" * 64
    head, arm = top_of_head(tree), mid_arm(tree)
    node = head_part(tree, fig)
    other = parts.region(tree, [{"node": node, "face": head, "key": "skin"}], arm, "red")
    items = [
        {"rule": parts.describe(tree, node, head, tree.cen[head], tree.sha256), "key": "skin"},
        {"rule": parts.describe(tree, other, arm, tree.cen[arm], tree.sha256), "key": "red"},
    ]
    np.testing.assert_array_equal(parts.replay(tree, items), parts.replay(tree, items, refine=False))
    owner = parts.replay(tree, items, refine=True)
    for i, face in enumerate((head, arm)):
        assert owner[face] == i
    np.testing.assert_array_equal(np.flatnonzero(owner == 0), np.sort(parts.refine(tree, node, keep=[head])))
    tree.sha256 = None


def test_parts_painted_alike_paint_as_one(fig):
    # The head's two halves meet off any crease: refined apart, each pulls back from the
    # other and a strip between them is left out; painted alike they paint the head.
    tree = parts.prepare(fig, {"lam": 10.0, "max_frac": 0.002})
    tree.sha256 = "r" * 64
    node = head_part(tree, fig)
    halves = []
    for v in np.flatnonzero(tree.parent == node):
        own = parts.faces(tree, v)
        halves.append((int(v), int(own[len(own) // 2])))
    whole = np.sort(parts.refine(tree, node, keep=[halves[0][1]]))
    apart = np.concatenate([parts.refine(tree, v, keep=[f]) for v, f in halves])
    assert not np.isin(whole, apart).all()
    items = [{"rule": parts.describe(tree, v, f, tree.cen[f], tree.sha256), "key": "skin"} for v, f in halves]
    np.testing.assert_array_equal(np.flatnonzero(parts.replay(tree, items, refine=True) >= 0), whole)
    # Neither takes the other's faces.
    (a, fa), (b, fb) = halves
    assert not np.isin(parts.refine(tree, a, keep=[fa], same=[b]), parts.faces(tree, b)).any()
    assert not np.isin(parts.refine(tree, b, keep=[fb], same=[a]), parts.faces(tree, a)).any()
    tree.sha256 = None


def test_mirror_finds_the_plane_and_twins_the_arm(tree):
    plane = parts.mirror(tree)
    assert plane["axis"] == 0 and abs(plane["offset"]) < 1e-6
    face = mid_arm(tree)
    rule = parts.describe(tree, parts.natural(tree, face), face, tree.cen[face], None)
    other = parts.twin(tree, rule, plane)
    got = parts.faces(tree, parts.resolve(tree, other))
    assert tree.cen[got, 0].max() < -6, "the other arm"
    assert other["area_mm2"] == pytest.approx(rule["area_mm2"], rel=0.02)
    head = top_of_head(tree)
    assert parts.twin(tree, parts.describe(tree, parts.natural(tree, head), head, tree.cen[head], None), plane) is None, "the head is centred"
    assert parts.mirror(parts.prepare(plate() + np.float32([0, 0, 0]))) is not None


def test_separate_bodies_hang_under_one_root():
    big, small = triangles(Manifold.sphere(5, 24)), triangles(Manifold.sphere(3, 24).translate((20, 0, 0)))
    tree = parts.prepare(np.concatenate([big, small]))
    child = np.flatnonzero(tree.parent >= 0)
    assert (tree.parent == -1).sum() == 1 and np.all(tree.height[tree.parent[child]] > tree.height[child])
    ladder = parts.stops(tree, len(big))
    assert sorted(parts.faces(tree, ladder[-2]).tolist()) == list(range(len(big), len(big) + len(small))), "the small sphere on its own"


def test_prepare_stl_keeps_the_files_face_order(tmp_path, fig):
    path = tmp_path / "figure.stl"
    write_stl(path, fig)
    tree = parts.prepare_stl(path)
    assert tree.sha256 == hashlib.sha256(path.read_bytes()).hexdigest()
    np.testing.assert_array_equal(tree.triangles, fig)
    np.testing.assert_array_equal(tree.leaf, parts.prepare(fig).leaf)


def test_an_empty_mesh_is_refused():
    with pytest.raises(ValueError, match="no faces"):
        parts.prepare(np.zeros((0, 3, 3)))


def write_stl(path, tri):
    tri = np.asarray(tri, dtype="<f4").reshape(-1, 9)
    rec = np.zeros(len(tri), dtype=[("n", "<f4", 3), ("v", "<f4", 9), ("a", "<u2")])
    rec["v"] = tri
    with open(path, "wb") as fh:
        fh.write(b"\0" * 80 + struct.pack("<I", len(tri)) + rec.tobytes())
