"""The plug: the fit field, the six stops, auto, the cut's solids, measured gaps, and the refusals.

Shapes come from test_caps.py: capsule arms cut flat or along a wave, a wrist, a thin rod.
"""

import hashlib
import json
import math
import re

import numpy as np
import pytest
import shapely
import trimesh
from test_caps import capsule, marked, revolve, wrist

import figure
from clay_py import caps as cp
from clay_py import plug as pl
from clay_py import seams

TOL = 0.2


def plan(seam, tolerance=TOL, plug_on="auto"):
    caps = cp.build_caps(seam)
    pieces = cp.split(seam, caps)
    field = pl.fit_field(caps, pieces)
    return caps, pieces, field, pl.stops(field, tolerance, plug_on=plug_on)


@pytest.fixture(scope="module")
def flat():
    seam = capsule()
    return (seam, *plan(seam))


@pytest.fixture(scope="module")
def wavy():
    seam = capsule(amplitude=1.2)
    return (seam, *plan(seam))


def solid(mesh):
    return cp.Solid(mesh.vertices, mesh.faces)


def test_stop_areas_are_k_over_7_squared(wavy):
    *_, field, stops = wavy
    F0 = field.footprint
    for s in stops:
        want = (s.stop / 7) ** 2
        assert s.footprint.area / F0.area == pytest.approx(want, rel=0.005)
        assert s.area_pct == pytest.approx(100 * want, rel=0.005)
        assert s.as_dict()["area_pct"] == round(100 * want, 1)
    # Stops nest: each footprint is the set {inset >= t}, t falling as the area grows.
    assert all(a.t > b.t for a, b in zip(stops, stops[1:]))


def test_the_field_measures_the_cut(flat):
    _, caps, _, field, _ = flat
    nx, ny = field.nx, field.ny
    assert field.layers.shape == (4, ny, nx) and field.layers.dtype == np.float32
    assert len(field.tobytes()) == 4 * 4 * nx * ny
    info = field.describe()
    assert info["size"] == [nx, ny] and info["cell"] == 0.25 and info["layers"] == ["inset", "height", "depth_piece", "depth_rest"]
    inset = field.layer("inset")
    inside = inset > 0
    # A flat cut of a 6 mm capsule: inset is 6 mm at the middle, the cap has no height, and rays
    # run to the capsule's two ends at x = 26 and x = -26.
    assert inset.max() == pytest.approx(6.0, abs=0.2)
    assert np.abs(field.layer("height")[inside]).max() < 1e-6
    j, i = np.unravel_index(np.argmax(inset), inset.shape)
    assert field.layer("depth_piece")[j, i] == pytest.approx(21.0, abs=0.05)
    assert field.layer("depth_rest")[j, i] == pytest.approx(31.0, abs=0.05)
    assert np.all(field.layer("depth_piece")[~inside] == 0)
    # Cell (i, j) maps back onto the cut plane x = 5.
    x, y = field.centres()
    p = field.point(x[j, i], y[j, i], field.layer("height")[j, i])
    assert p[0] == pytest.approx(5.0, abs=1e-6) and np.hypot(p[1], p[2]) < 0.2
    assert np.allclose(field.d, caps.d)


def test_stops_say_which_are_safe_and_why(flat):
    *_, stops = flat
    by = {s.stop: s for s in stops}
    assert not by[1].ok and by[1].why == "Too narrow for a plug"
    assert not by[6].ok and by[6].why == "Walls under 1.2 mm"
    for k in (2, 3, 4, 5):
        s = by[k]
        assert s.ok and s.wall >= pl.MIN_WALL
        # A socket in the piece is as deep as the piece's rounded end at the socket's mouth, less
        # the gap and the floor. The rest is deeper than the param's limit. Neither is taller
        # than the footprint holds once its opening grows with the height.
        mouth = 6.0 - (s.t - TOL / math.cos(math.radians(pl.TAPER)))
        top = pl.tallest(s.footprint)
        assert pl.outline(s.footprint, top) is not None
        assert top == pl.MAX_H or pl.outline(s.footprint, top + 2 * pl.HEIGHT_MM) is None
        assert s.max_height["rest"] == pytest.approx(min(15.0 + math.sqrt(36 - mouth**2) - TOL - pl.FLOOR, top), abs=0.15)
        assert s.max_height["piece"] == min(pl.MAX_H, top)


def test_auto_takes_the_largest_safe_stop_up_to_four(flat):
    _, _, _, field, stops = flat
    auto = pl.choose(field, stops, TOL)
    assert auto == {"fill": "bulge", "stop": 4, "area_pct": 32.7, "height": 5.0, "taper": 10.0, "tolerance": TOL, "plug_on": "piece", "why": ""}
    # Forced to the rest, the socket goes into the piece: 21 mm deep leaves 0.6 * 21 - 1.2 > 5.
    assert pl.choose(field, pl.stops(field, TOL, plug_on="rest"), TOL, plug_on="rest")["plug_on"] == "rest"


def probe(mesh_solid, points):
    return mesh_solid.inside(np.asarray(points, float))


def wall_and_top_points(report, z_frac=(0.25, 0.5, 0.8), every=7):
    """Points on the plug's drafted walls and its top, each with its outward normal."""
    p = report["plug"]
    f = p["frame"]
    O, ex, ey, ax = (np.array(f[k]) for k in ("origin", "x", "y", "axis"))
    ring = np.array(p["outline"])
    h, th = p["height"], math.radians(p["taper"])
    t = np.roll(ring, -1, axis=0) - np.roll(ring, 1, axis=0)
    t /= np.linalg.norm(t, axis=1, keepdims=True)
    n2 = np.stack([t[:, 1], -t[:, 0]], axis=1)
    pts, nrm = [], []
    for z in (h * k for k in z_frac):
        q = ring - z * math.tan(th) * n2
        for i in range(0, len(ring), every):
            pts.append(O + q[i, 0] * ex + q[i, 1] * ey + z * ax)
            nh = n2[i, 0] * ex + n2[i, 1] * ey
            nrm.append(math.cos(th) * nh + math.sin(th) * ax)
    c = np.asarray(shapely.Polygon(ring).representative_point().coords[0])
    top = [O + c[0] * ex + c[1] * ey + h * ax]
    return np.array(pts), np.array(nrm), np.array(top), ax


@pytest.mark.parametrize("plug_on", ["piece", "rest"])
def test_gap_probes_show_the_tolerance_on_the_top_and_walls(wavy, plug_on):
    seam, caps, pieces, field, _ = wavy
    rest, piece, report = pl.cut(seam, caps, field, tolerance=TOL, plug_on=plug_on, pieces=pieces)
    assert report["plug"]["on"] == plug_on
    carrier, host = (solid(piece), solid(rest)) if plug_on == "piece" else (solid(rest), solid(piece))
    pts, nrm, top, ax = wall_and_top_points(report)
    for base, n in ((pts, nrm), (top, np.repeat(ax[None], len(top), axis=0))):
        assert probe(carrier, base - 0.02 * n).all()
        gap = base + (TOL - 0.01) * n
        assert not probe(carrier, gap).any() and not probe(host, gap).any()
        assert probe(host, base + (TOL + 0.01) * n).all()


def test_a_bulge_cut_gives_two_whole_pieces_that_add_up(wavy):
    seam, caps, pieces, field, _ = wavy
    rest, piece, report = pl.cut(seam, caps, field, tolerance=TOL, pieces=pieces)
    A, B = solid(rest), solid(piece)
    for s in (A, B):
        assert len(s.manifold.decompose()) == 1
    v = report["volumes"]
    assert v["rest"] + v["piece"] == pytest.approx(v["part"] - v["gap"], rel=pl.VOLUME_TOL)
    assert v["gap"] > 0 and report["overlap_mm3"] < cp.OVERLAP and cp.overlap(A, B) < cp.OVERLAP
    assert len(cp.extraction(B, A, caps.d)) == 0
    # The plug stands on the piece: 32.7 %, 5 mm, walls 2.4 mm round the socket.
    plug = report["plug"]
    assert {k: plug[k] for k in ("on", "stop", "area_pct", "height", "taper", "gap")} == {
        "on": "piece", "stop": 4, "area_pct": 32.7, "height": 5.0, "taper": 10.0, "gap": TOL}
    assert plug["wall_min"] >= pl.MIN_WALL
    assert {c["code"] for c in report["checks"]} == {"slides_off", "inside", "thickness", "walls", "seat"}
    # Faces keep their STL face through the booleans; the plug, socket and caps have none.
    piece_mask = np.asarray(seam.piece)
    rp, pp = rest.face_attributes["parent"], piece.face_attributes["parent"]
    assert set(pp[pp >= 0]) <= set(seam.parent[piece_mask]) and set(rp[rp >= 0]) <= set(seam.parent[~piece_mask])
    assert len(set(pp[pp >= 0])) > 0.9 * piece_mask.sum() and (pp < 0).any() and (rp < 0).any()


def test_a_given_area_takes_the_nearest_safe_stop_and_a_given_height_holds(wavy):
    seam, caps, pieces, field, _ = wavy
    _, _, report = pl.cut(seam, caps, field, area=10, height=3.0, tolerance=TOL, pieces=pieces)
    assert report["plug"]["stop"] == 2 and report["plug"]["height"] == 3.0 and not report["warnings"]


def test_planar_fill_is_the_surgery_alone(wavy):
    seam, caps, pieces, field, _ = wavy
    rest, piece, report = pl.cut(seam, caps, field, fill="planar", pieces=pieces)
    assert report["plug"] is None and report["fill"] == "planar"
    assert rest.volume + piece.volume == pytest.approx(pieces.volume, rel=1e-9)
    assert report["seams"] == [{"loop": 0, "primary": True, "cap_mm2": round(caps.primary.area, 1), "length_mm": round(caps.primary.length, 1)}]


def test_a_forced_plug_side_on_a_thin_arm_breaks_through():
    seam = wrist()
    caps, pieces, field, stops = plan(seam, plug_on="rest")
    # The arm narrows right past the cut: a socket in it breaks out at every stop, which the
    # stops see from the field before anything is built.
    wide = [s for s in stops if not s.narrow and s.wall >= pl.MIN_WALL]
    assert wide and not any(s.ok for s in stops)
    assert all(s.walls["rest"] and s.why == "Its socket would break through" for s in wide)
    with pytest.raises(cp.Refusal, match="A plug on this side would break through the piece.") as e:
        pl.cut(seam, caps, field, tolerance=TOL, plug_on="rest", pieces=pieces)
    assert e.value.code == "wall_breach"
    # The plug on the arm, its socket in the body, fits.
    _, _, report = pl.cut(seam, caps, field, tolerance=TOL, plug_on="piece", pieces=pieces)
    assert report["plug"]["on"] == "piece"


def test_a_thin_rod_has_no_room_for_a_plug():
    seam = capsule(R=1.8, cut=0.0, n=48)
    caps, pieces, field, stops = plan(seam)
    assert not any(s.ok for s in stops)
    auto = pl.choose(field, stops, TOL)
    assert auto["fill"] == "planar"
    assert auto["why"] == "No room for a plug: the cut is 3.6 mm across and a plug needs 5.5. Planar fill glues flat."
    with pytest.raises(cp.Refusal, match="No room for a plug") as e:
        pl.cut(seam, caps, field, tolerance=TOL, pieces=pieces)
    assert e.value.code == "no_plug_room"
    rest, piece, _ = pl.cut(seam, caps, field, fill="planar", pieces=pieces)
    assert rest.is_watertight and piece.is_watertight


def test_a_bar_that_narrows_both_ways_says_how_deep_the_cut_is():
    """A wide cut on a short bulge: a bar of radius 2 swells to 6 for a millimetre round the cut,
    so no socket has room on either side. The refusal names that depth, the best any stop
    reaches, and it is short of a plug."""
    xs = np.round(np.r_[np.arange(-20, -4, 0.5), np.arange(-4, 4.01, 0.25), np.arange(4.5, 20.01, 0.5)], 6)
    ends = np.linspace(math.pi, math.pi / 2, 8)[1:-1]
    prof = [(-22.0, 0.0)] + [(-20 + 2 * math.cos(t), 2 * math.sin(t)) for t in ends]
    prof += [(x, max(2.0, 6 - 1.6 * max(abs(x) - 0.5, 0.0))) for x in xs]
    prof += [(20 - 2 * math.cos(t), 2 * math.sin(t)) for t in ends[::-1]] + [(22.0, 0.0)]
    V, F, band = revolve(prof, 96)
    seam = marked(V, F, band >= list(xs).index(0.0) + len(ends) + 1)
    caps, pieces, field, stops = plan(seam)
    assert not any(s.ok for s in stops)
    auto = pl.choose(field, stops, TOL, name="the bar")
    said = re.fullmatch(r"No room for a plug: the cut is (\d+\.\d) mm deep and a plug needs 3\.4\. Planar fill glues flat\.", auto["why"])
    best = max(s.socket_depth[side] for s in stops for side in pl.SIDES if not s.narrow and s.wall >= pl.MIN_WALL)
    assert said and float(said[1]) == round(best, 1) and best < pl.MIN_H + TOL + pl.FLOOR


def test_a_plug_that_fails_when_built_says_what_stopped_it():
    """When the stops allowed a plug but each one built failed, the refusal names the reason most
    of them failed for and its best quantity, never a depth that wasn't short."""
    tried = [{"side": "piece", "stop": 4, "why": "land", "land_mm": 0.31}, {"side": "piece", "stop": 3, "why": "land", "land_mm": 0.12},
             {"side": "piece", "stop": 2, "why": "Too narrow for a plug"}, {"side": "rest", "stop": 4, "why": "breach", "breach": 1.3}]
    assert pl.no_fit(tried, "Boy") == "No room for a plug: a flat seat for it lacks 0.1 mm of room inside Boy. Planar fill glues flat."
    tried = [{"side": "piece", "stop": 4, "why": "breach", "breach": 1.3}, {"side": "piece", "stop": 3, "why": "breach", "breach": 0.2}]
    assert pl.no_fit(tried, "Boy") == "No room for a plug: the walls round its socket in Boy would be under 1.2 mm. Planar fill glues flat."
    tried = [{"side": "rest", "stop": 4, "why": "outside", "plug_out": 0.42}]
    assert pl.no_fit(tried, "Boy") == "No room for a plug: the plug would stick out of Boy by 0.42 mm³. Planar fill glues flat."
    assert pl.no_fit([{"side": "piece", "stop": 1, "why": "Too narrow for a plug"}], "Boy") is None


def test_the_tolerance_gate(wavy):
    seam, caps, pieces, field, _ = wavy
    pl.check_tolerance(0.1)
    with pytest.raises(cp.Refusal, match="A gap under 0.10 mm won't let the plug seat.") as e:
        pl.cut(seam, caps, field, tolerance=0.05, pieces=pieces)
    assert e.value.code == "loose_seat"


def test_two_runs_give_identical_bytes():
    def run():
        seam = capsule(amplitude=1.2)
        caps, pieces, field, stops = plan(seam)
        rest, piece, report = pl.cut(seam, caps, field, tolerance=TOL, pieces=pieces)
        tris, _ = caps.triangles()
        blobs = [tris.tobytes(), field.tobytes(), json.dumps([s.as_dict() for s in stops], sort_keys=True).encode(),
                 json.dumps(report, sort_keys=True).encode()]
        for m in (rest, piece):
            blobs += [np.asarray(m.vertices).tobytes(), np.asarray(m.faces).tobytes(), m.face_attributes["parent"].tobytes()]
        return [hashlib.sha256(b).hexdigest() for b in blobs]

    assert run() == run()


def test_the_auto_side_is_the_arm_on_the_figure():
    fig = figure.build()
    seam = seams.seam(seams.surface(fig.triangles, "Figure"), piece=fig.part("arm_r"))
    caps = cp.build_caps(seam, name="Figure")
    # Shoulder, elbow and fist each leave a loop; the shoulder's cap is the primary one.
    assert len(caps.caps) == 3 and caps.primary.area == max(c.area for c in caps.caps)
    for c in caps.caps:
        assert np.all(c.normals() @ caps.d > 0)
    tris, ranges = caps.triangles()
    assert ranges[0] == (0, len(caps.primary.triangles)) and sum(r[1] for r in ranges) == len(tris)
    pieces = cp.split(seam, caps, name="Figure")
    field = pl.fit_field(caps, pieces)
    auto = pl.choose(field, pl.stops(field, TOL), TOL)
    assert auto["fill"] == "bulge" and auto["plug_on"] == "piece"
    rest, piece, report = pl.cut(seam, caps, field, tolerance=TOL, name="Figure", pieces=pieces)
    assert report["plug"]["on"] == "piece" and pl.MIN_H <= report["plug"]["height"] <= pl.HEIGHT
    assert rest.is_watertight and piece.is_watertight


def test_a_loose_sliver_is_dropped_and_faces_keep_their_parents():
    big = trimesh.creation.box((10, 10, 10))
    tiny = trimesh.creation.box((0.4, 0.4, 0.4)).apply_translation([20, 0, 0])
    both = trimesh.util.concatenate([big, tiny])
    s = cp.Solid(both.vertices, both.faces, np.arange(len(both.faces)) + 7)
    kept, warnings = pl._whole(cp.Solid.of(s.manifold, [s]))
    assert kept.volume == pytest.approx(1000.0) and warnings == ["Dropped 1 loose sliver the plug left behind."]
    assert sorted(kept.parent) == list(range(7, 7 + len(big.faces)))
    chunky = trimesh.util.concatenate([big, trimesh.creation.box((2, 2, 2)).apply_translation([20, 0, 0])])
    assert pl._whole(cp.Solid(chunky.vertices, chunky.faces))[0] is None
