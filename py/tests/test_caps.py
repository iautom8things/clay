"""Cut surfaces: the pull direction, caps that never fold and stay inside, exact surgery, and the
refusals each built case must fire.

The shapes are surfaces of revolution whose seam is a ring of vertices, so each loop is exactly a
row of the mesh: a capsule arm cut flat or along a wavy curve, a sleeve, a sphere shaved thin,
cups cut round the outside. test_plug.py builds on them.
"""

import json
import math
from dataclasses import dataclass

import numpy as np
import pytest

from clay_py import caps as cp


@dataclass
class Marked:
    """What caps reads from a seam (seams.Seam has the same fields)."""

    vertices: np.ndarray
    faces: np.ndarray
    parent: np.ndarray
    piece: np.ndarray
    loops: list


def revolve(profile, n=96, wave=None):
    """A closed surface of revolution round x. `profile` is (x, r) from pole to pole; row k of
    vertices is profile point k, and `wave(k, phi)` shifts a row along x. Returns the vertices,
    outward faces, and each face's band (0 at the first pole)."""
    profile = np.asarray(profile, float)
    phi = 2 * np.pi * np.arange(n) / n
    V, rows = [[profile[0, 0], 0.0, 0.0]], []
    for k in range(1, len(profile) - 1):
        x, r = profile[k]
        shift = wave(k, phi) if wave else 0.0
        rows.append(len(V))
        V.extend(np.stack([x + shift * np.ones(n), r * np.cos(phi), r * np.sin(phi)], axis=1).tolist())
    V.append([profile[-1, 0], 0.0, 0.0])
    V = np.array(V)
    i, j = np.arange(n), (np.arange(n) + 1) % n
    F = [np.stack([np.zeros(n, int), rows[0] + j, rows[0] + i], 1)]
    band = [np.zeros(n, int)]
    for k in range(len(rows) - 1):
        a, b = rows[k], rows[k + 1]
        F += [np.stack([a + i, a + j, b + j], 1), np.stack([a + i, b + j, b + i], 1)]
        band += [np.full(2 * n, k + 1)]
    F.append(np.stack([rows[-1] + i, rows[-1] + j, np.full(n, len(V) - 1)], 1))
    band.append(np.full(n, len(rows)))
    F, band = np.vstack(F).astype(np.int64), np.concatenate(band)
    tri = V[F]
    if np.einsum("ij,ij->i", tri[:, 0], np.cross(tri[:, 1], tri[:, 2])).sum() < 0:
        F = F[:, ::-1]
    return V, F, band


def marked(V, F, piece) -> Marked:
    """A seam from a face mask: loops along the mask's border, the piece on their left."""
    piece = np.asarray(piece, bool)
    nv = len(V)
    he = F[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    on = np.repeat(piece, 3)
    rest = set((he[~on, 0] * nv + he[~on, 1]).tolist())
    nxt = {int(a): int(b) for a, b in he[on] if b * nv + a in rest}
    loops, seen = [], set()
    for s in sorted(nxt):
        if s in seen:
            continue
        cyc, v = [s], nxt[s]
        seen.add(s)
        while v != s:
            cyc.append(v)
            seen.add(v)
            v = nxt[v]
        loops.append(np.array(cyc))
    return Marked(V, F, np.arange(len(F)) + 1000, piece, loops)


def capsule_profile(R, x0, x1, step=0.5, extra=()):
    prof = [(x0 - R, 0.0)]
    prof += [(x0 + R * math.cos(t), R * math.sin(t)) for t in np.linspace(math.pi, math.pi / 2, 12, endpoint=False)[1:]]
    prof += [(x, R) for x in sorted(set(np.round(np.r_[np.arange(x0, x1, step), x1, extra], 6)))]
    prof += [(x1 + R * math.cos(t), R * math.sin(t)) for t in np.linspace(math.pi / 2, 0, 13)[1:-1]]
    return prof + [(x1 + R, 0.0)]


def capsule(R=6.0, cut=5.0, amplitude=0.0, n=96):
    """A capsule arm along x, radius R, from -26 to 26 mm, cut at x = cut: the piece is the +x end.
    With an amplitude the seam is a wave of three bumps."""
    prof = capsule_profile(R, -20, 20)
    row = [p[0] for p in prof].index(cut)
    wave = (lambda k, phi: amplitude * np.sin(3 * phi) * max(0.0, 1 - abs(k - row) / 4)) if amplitude else None
    V, F, band = revolve(prof, n, wave)
    return marked(V, F, band >= row)


def wrist(n=96):
    """An arm of radius 6 that narrows to 2.5 within 2.5 mm past the cut at x = 0, like a wrist:
    a socket in it breaks through."""
    prof = [(-26.0, 0.0)] + [(-20 + 6 * math.cos(t), 6 * math.sin(t)) for t in np.linspace(math.pi, math.pi / 2, 12, endpoint=False)[1:]]
    prof += [(x, 6.0) for x in np.arange(-20, 0.01, 0.5)]
    prof += [(x, 6 - 1.4 * x) for x in np.arange(0.25, 2.5, 0.25)]
    prof += [(x, 2.5) for x in np.arange(2.5, 20.01, 0.5)]
    prof += [(20 + 2.5 * math.cos(t), 2.5 * math.sin(t)) for t in np.linspace(math.pi / 2, 0, 8)[1:-1]] + [(22.5, 0.0)]
    V, F, band = revolve(prof, n)
    return marked(V, F, band >= [p[0] for p in prof].index(0.0))


def sleeve():
    """The middle of a bar: its two cut faces face opposite ways."""
    prof = capsule_profile(5.0, -15, 15)
    xs = [p[0] for p in prof]
    V, F, band = revolve(prof, 64)
    return marked(V, F, (band >= xs.index(-3.0)) & (band < xs.index(3.0)))


def shaving(R=15.0, depth=0.6):
    """A sphere with a 0.6 mm slice taken off its +x pole."""
    a = math.acos(1 - depth / R)
    ang = sorted(set(np.round(np.r_[np.linspace(0, math.pi, 120), a], 9)))
    prof = [(R * math.cos(t), R * math.sin(t)) for t in ang]
    prof[0], prof[-1] = (R, 0.0), (-R, 0.0)
    V, F, band = revolve(prof, 96)
    return marked(V, F, band < ang.index(round(a, 9)))


def cup(wall, floor=3.0, height=20.0, radius=10.0, at=10.0):
    """A cup standing on x = 0 along +x, cut round its outside at x = at: the cut must dive past
    the hollow to the floor."""
    p = [(0.0, 0.0)] + [(0.0, r) for r in np.arange(0.5, radius, 0.5)] + [(0.0, radius)]
    p += [(x, radius) for x in sorted(set(np.round(np.r_[np.arange(0.5, height, 0.5), at], 6)))]
    p += [(height, r) for r in np.arange(radius - 0.25, radius - wall, -0.25)] + [(height, radius - wall)]
    p += [(x, radius - wall) for x in np.arange(height - 0.5, floor, -0.5)] + [(floor, radius - wall)]
    p += [(floor, r) for r in np.arange(radius - wall - 0.5, 0.2, -0.5)] + [(floor, 0.0)]
    p = [(float(x), float(r)) for x, r in p]
    V, F, band = revolve(p, 96)
    return marked(V, F, band < p.index((at, radius)))


def rim_distance(cap):
    return cp.Rim(cap.points[: cap.n]).distance(cap.points[cap.n :])


@pytest.fixture(scope="module")
def flat():
    seam = capsule()
    caps = cp.build_caps(seam)
    return seam, caps, cp.split(seam, caps)


@pytest.fixture(scope="module")
def wavy():
    seam = capsule(amplitude=1.2)
    caps = cp.build_caps(seam)
    return seam, caps, cp.split(seam, caps)


def test_a_flat_cut_pulls_straight_off_and_halves_the_volume_exactly(flat):
    seam, caps, pieces = flat
    # The piece is the +x end, so it slides off along +x.
    assert np.allclose(caps.d, [1, 0, 0], atol=1e-9) and caps.score == pytest.approx(1.0)
    assert len(caps.caps) == 1 and caps.primary.primary
    assert np.all(caps.primary.normals() @ caps.d > 1 - 1e-9)
    assert pieces.rest.volume + pieces.piece.volume == pytest.approx(pieces.volume, rel=1e-9)
    assert cp.overlap(pieces.rest, pieces.piece) < cp.OVERLAP
    for s in (pieces.rest, pieces.piece):
        assert len(s.manifold.decompose()) == 1
    # Skin faces keep their parents; cap faces have none.
    piece = np.asarray(seam.piece)
    assert sorted(pieces.piece.parent[pieces.piece.parent >= 0]) == sorted(seam.parent[piece])
    assert sorted(pieces.rest.parent[pieces.rest.parent >= 0]) == sorted(seam.parent[~piece])
    assert (pieces.rest.parent < 0).sum() == len(caps.primary.triangles)
    assert [c["code"] for c in pieces.checks] == ["slides_off", "inside", "thickness"]


def test_a_cut_without_thickness_samples_reports_an_unmeasured_check():
    seam = capsule(R=1.0, n=32)
    caps = cp.build_caps(seam)
    pieces = cp.split(seam, caps)
    check = next(c for c in pieces.checks if c["code"] == "thickness")
    assert pieces.thickness is None
    assert check["ok"] is False
    assert "mm" not in check
    assert check["text"] == "Thickness could not be measured away from the cut edge"
    json.dumps(pieces.checks, allow_nan=False)


def test_a_wavy_cut_has_no_folds_and_stays_inside(wavy):
    seam, caps, pieces = wavy
    assert caps.d[0] > 0.999
    cap = caps.primary
    assert np.all(cap.normals() @ caps.d > 0)
    # Interior points are 0.4 mm inside, or half their distance to the rim when that is less.
    rim = rim_distance(cap)
    sd = caps.solid.signed(cap.points[cap.n :], 1.0)
    assert np.all(sd >= np.minimum(cp.MARGIN, rim / 2) - 1e-3)
    assert np.all(sd[rim >= 2 * cp.MARGIN] >= cp.MARGIN - 1e-3)
    assert pieces.rest.volume + pieces.piece.volume == pytest.approx(pieces.volume, rel=1e-9)
    # The rim is the seam itself: every loop vertex, in order.
    assert np.array_equal(cap.loop, seam.loops[0]) and np.array_equal(cap.points[: cap.n], seam.vertices[seam.loops[0]])


def test_cap_triangles_come_as_float32_with_the_primary_first(wavy):
    _, caps, _ = wavy
    tris, ranges = caps.triangles()
    assert tris.dtype == np.float32 and tris.shape == (len(caps.primary.triangles), 3, 3)
    assert ranges == [(0, len(caps.primary.triangles))]
    nrm = np.cross(tris[:, 1] - tris[:, 0], tris[:, 2] - tris[:, 0])
    assert np.all(nrm @ caps.d > 0)


def test_loops_given_backwards_are_turned_round():
    seam = capsule(amplitude=1.2)
    back = Marked(seam.vertices, seam.faces, seam.parent, seam.piece, [lp[::-1] for lp in seam.loops])
    assert [lp.tolist() for lp in cp.oriented(back)] == [lp.tolist() for lp in seam.loops]
    caps = cp.build_caps(back)
    assert np.all(caps.primary.normals() @ caps.d > 0)


def test_a_sleeve_in_the_middle_of_a_bar_is_hooked():
    with pytest.raises(cp.Refusal, match="can't slide off in a straight line") as e:
        cp.build_caps(sleeve())
    assert e.value.code == "hooked" and len(e.value.where)


def test_a_knotted_loop_has_no_pull_direction():
    # Every projection of a trefoil crosses itself, though it faces a way.
    t = np.linspace(0, 2 * np.pi, 400, endpoint=False)
    knot = np.stack([np.sin(t) + 2 * np.sin(2 * t), np.cos(t) - 2 * np.cos(2 * t), -np.sin(3 * t)], axis=1)
    assert np.linalg.norm(cp.vector_area(knot)) > 1
    with pytest.raises(cp.Refusal) as e:
        cp.pull_direction([knot])
    assert e.value.code == "no_pull_direction"


def test_a_cut_round_a_thin_walled_cup_pokes_out():
    # The cut must dive past the hollow, and a 0.6 mm wall has no room 0.4 mm inside.
    with pytest.raises(cp.Refusal, match="would poke out of the cup here") as e:
        cp.build_caps(cup(wall=0.6), name="the cup")
    assert e.value.code == "cap_outside" and len(e.value.where)


def test_a_cut_round_a_thick_cup_is_pushed_inside_and_its_thin_floor_refused():
    seam = cup(wall=3.0)
    caps = cp.build_caps(seam, name="the cup")
    cap = caps.primary
    assert cap.pushed > 0 and caps.warnings
    assert np.all(cap.normals() @ caps.d > 0)
    sd = caps.solid.signed(cap.points[cap.n :], 1.0)
    assert np.all(sd >= np.minimum(cp.MARGIN, rim_distance(cap) / 2) - 1e-3)
    # Pushed under the floor's top, the cut leaves a skin of floor on the rest.
    with pytest.raises(cp.Refusal, match="The cup would be 0.8 mm thin behind the cut") as e:
        cp.split(seam, caps, name="the cup")
    assert e.value.code == "thin_piece"


def test_a_shaving_is_too_thin():
    seam = shaving()
    caps = cp.build_caps(seam)
    with pytest.raises(cp.Refusal, match=r"The piece would be 0\.[3-6] mm thin behind the cut in \d+ spots\.") as e:
        cp.split(seam, caps)
    assert e.value.code == "thin_piece"
    assert e.value.as_dict()["code"] == "thin_piece" and len(e.value.as_dict()["where"]) >= cp.THIN_SPOTS


def test_allowed_thin_spots_still_fail_the_thickness_check(monkeypatch):
    # Let this fixture through the existing spot-count policy, without changing its thickness.
    monkeypatch.setattr(cp, "THIN_SPOTS", 1000000)
    seam = shaving()
    pieces = cp.split(seam, cp.build_caps(seam))
    check = next(c for c in pieces.checks if c["code"] == "thickness")
    assert check["mm"] < cp.THIN
    assert check["ok"] is False

    seam = capsule()
    pieces = cp.split(seam, cp.build_caps(seam))
    check = next(c for c in pieces.checks if c["code"] == "thickness")
    assert check["mm"] >= cp.THIN
    assert check["ok"] is True


def test_solid_queries_agree_with_the_capsule():
    seam = capsule()
    s = cp.Solid(seam.vertices, seam.faces)
    P = np.array([[5.0, 0, 0], [5.0, 5.8, 0], [5.0, 6.2, 0], [30.0, 0, 0]])
    assert s.inside(P).tolist() == [True, True, False, False]
    assert np.allclose(s.signed(P, 0.6), [0.6, 0.2, -0.2, -0.6], atol=0.01)
    # A ray from the middle runs to the far end of the capsule along a slanted axis too.
    assert s.depth(P[:1], [1.0, 0, 0])[0] == pytest.approx(21.0, abs=1e-6)
    slant = np.array([1.0, 0.3, 0.2]) / np.linalg.norm([1.0, 0.3, 0.2])
    hits = s.hits(P[0], slant)
    assert len(hits) == 2 and hits[0] < 0 < hits[1]
