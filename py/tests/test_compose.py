"""`clay-py compose` (volume tools plan 3.2): a part's body with its adds joined and its carves cut
out, the one-line result, each volume's effects, the protected cuts that keep adds out of pockets,
repairs of an open or inverted body, and the failures that write nothing."""

import json
import os
import subprocess
import sys

import numpy as np
import pytest
import trimesh
from manifold3d import Manifold, OpType

from clay_py import compose, main
from clay_py.events import UserError
from clay_py.upload_validation import MESH_BYTES

BOX = Manifold.cube([20, 20, 20]).translate([-10, -10, 0])  # a 20 mm box part: on z = 0, centred in XY
HOLE = Manifold.cylinder(3.2, 3.0, 3.0, 38)  # d 6 h 3.2 as OpenSCAD makes it: 38 sides
SLIP = Manifold.cylinder(3.6, 3.2, 3.2, 41).translate([0, 0, -0.2])  # the same grown 0.2 mm by slip: 41 sides
EXACT = {"shape": "cylinder", "d": 6, "h": 3.2}
FIN = [[[10, 10, 20], [10, -10, 20], [30, 0, 30]]]  # a third face on the box's top edge: no repair closes it


def triangles(solid: Manifold) -> np.ndarray:
    m = solid.to_mesh64()
    return np.asarray(m.vert_properties)[:, :3][np.asarray(m.tri_verts, dtype=np.int64)]


def save(path, tri: np.ndarray) -> str:
    """A binary STL of triangles (n, 3, 3), corners as given, bit for bit."""
    records = np.zeros(len(tri), compose.STL)
    records["v"] = tri
    path.write_bytes(b"test".ljust(80, b" ") + len(tri).to_bytes(4, "little") + records.tobytes())
    return str(path)


def at(x=0.0, y=0.0, z=0.0) -> list[float]:
    m = np.eye(4)
    m[:3, 3] = [x, y, z]
    return m.ravel().tolist()


def spec(tmp_path, part, carves, blocks=(), cuts=(), **extra) -> str:
    """The spec for a body (a Manifold or triangles), carves of (cutter, matrix[, exact]), blocks to
    add of (block, matrix) and protected cuts of (id, cutter, matrix)."""
    body_tri = triangles(part) if isinstance(part, Manifold) else part
    entries = []
    for i, (cutter, matrix, *exact) in enumerate(carves):
        entry = {"id": f"hole_{i}", "stl": save(tmp_path / f"hole_{i}.stl", triangles(cutter)), "matrix": matrix}
        entries.append({**entry, "exact": exact[0]} if exact else entry)
    adds = [
        {"id": f"block_{i}", "stl": save(tmp_path / f"block_{i}.stl", triangles(block)), "matrix": matrix}
        for i, (block, matrix) in enumerate(blocks)
    ]
    protect = [
        {"id": id, "stl": save(tmp_path / f"cut_{i}.stl", triangles(cutter)), "matrix": matrix}
        for i, (id, cutter, matrix) in enumerate(cuts)
    ]
    path = tmp_path / "stand.compose.json"
    request = {"body": save(tmp_path / "stand.body.stl", body_tri), "carve": entries, "add": adds, "protect": protect, "holes": None}
    path.write_text(json.dumps({**request, "out": str(tmp_path / "stand.stl.1.tmp.stl"), **extra}))
    return str(path)


def run(tmp_path, body, *carves) -> dict:
    return compose.run_cli(spec(tmp_path, body, carves))


def fails(tmp_path, body, *carves) -> dict:
    with pytest.raises(compose.Failed) as e:
        run(tmp_path, body, *carves)
    assert not (tmp_path / "stand.stl.1.tmp.stl").exists()
    return {**e.value.fields, "message": str(e.value)}


def cli(monkeypatch, capsys, spec_path) -> tuple[int, list[dict]]:
    monkeypatch.setattr(sys, "argv", ["clay-py", "compose", "--spec", spec_path])
    try:
        main()
        status = 0
    except SystemExit as e:
        status = e.code
    return status, [json.loads(line) for line in capsys.readouterr().out.splitlines()]


@pytest.mark.parametrize(
    "cutter, exact, removed",
    [
        (HOLE, None, 84.4),  # the 38-sided polygon's area x the 3.0 mm inside the box
        (SLIP, EXACT, 102.5),  # the 41-sided d 6.4 polygon x 3.2 mm
    ],
    ids=["exact", "slip"],
)
def test_a_carve_removes_its_polygon_times_its_depth(tmp_path, cutter, exact, removed):
    carve = (cutter, at(z=-0.2), exact) if exact else (cutter, at(z=-0.2))
    r = run(tmp_path, BOX, carve)
    effect = r["effects"]["hole_0"]
    assert effect["removed_mm3"] == pytest.approx(removed, rel=0.01)
    assert r["volume_mm3"] == pytest.approx(8000 - effect["removed_mm3"], rel=0.001)
    assert effect["sealed"] is False and effect.get("already", False) is False
    assert ("already" in effect) == (exact is not None)
    assert (r["pieces"], r["hollows"], r["repaired"]) == ({"body": 1, "U": 1, "F": 1}, 0, None)
    written = trimesh.load(tmp_path / "stand.stl.1.tmp.stl")
    assert len(written.faces) == r["triangles"] and written.is_watertight
    assert written.volume == pytest.approx(r["volume_mm3"], rel=1e-6)


def test_the_result_is_one_line_and_a_failure_one_line_with_its_code(tmp_path, monkeypatch, capsys):
    status, lines = cli(monkeypatch, capsys, spec(tmp_path, BOX, [(HOLE, at(z=-0.2))]))
    assert status == 0 and len(lines) == 1
    assert set(lines[0]) == {"event", "triangles", "volume_mm3", "pieces", "hollows", "repaired", "effects", "elapsed_s"}
    assert lines[0]["event"] == "done"

    status, lines = cli(monkeypatch, capsys, spec(tmp_path, np.vstack([triangles(BOX), FIN]), [(HOLE, at(z=-0.2))]))
    assert status == 1 and len(lines) == 1
    assert lines[0] == {"event": "error", "code": "not_closed", "open_edges": 2, "message": lines[0]["message"]}
    assert "stand.body.stl" in lines[0]["message"]


def test_a_closed_body_is_carved_and_added_to_without_loading_trimesh(tmp_path):
    block = Manifold.cube([4, 4, 4])
    path = spec(tmp_path, BOX, [(HOLE, at(z=-0.2), EXACT)], blocks=[(block, at(z=19.8))], cuts=[("tape", block, at(z=22))])
    code = "import sys; from clay_py import main; main(); print('trimesh' in sys.modules, file=sys.stderr)"
    result = subprocess.run([sys.executable, "-c", code, "compose", "--spec", path], capture_output=True, text=True, check=False)
    assert json.loads(result.stdout)["event"] == "done"
    assert result.stderr.strip().splitlines()[-1] == "False"


def test_a_part_with_no_carves_comes_out_as_its_body(tmp_path):
    r = run(tmp_path, BOX)
    assert (r["volume_mm3"], r["triangles"], r["effects"], r["pieces"]) == (8000.0, 12, {}, {"body": 1, "U": 1, "F": 1})


def test_a_carve_inside_the_body_is_sealed_and_counts_as_a_hollow_not_a_piece(tmp_path):
    r = run(tmp_path, BOX, (HOLE, at(z=8)))
    effect = r["effects"]["hole_0"]
    assert effect == {"removed_mm3": pytest.approx(HOLE.volume(), abs=1e-3), "sealed": True}
    assert r["pieces"] == {"body": 1, "U": 1, "F": 1} and r["hollows"] == 1


def test_a_carve_outside_the_body_removes_nothing(tmp_path):
    r = run(tmp_path, BOX, (HOLE, at(x=30)))
    assert r["effects"]["hole_0"] == {"removed_mm3": 0.0, "sealed": False}
    assert r["volume_mm3"] == pytest.approx(8000)


def test_a_fit_carve_over_a_hole_the_body_already_has_says_so(tmp_path):
    # The part's code already makes a d 6 hole 3 mm deep; the slip carve only widens it.
    drilled = BOX - HOLE.translate([0, 0, -0.2])
    r = run(tmp_path, drilled, (SLIP, at(z=-0.2), EXACT))
    effect = r["effects"]["hole_0"]
    assert effect["already"] is True
    # an annulus and a lid, a fraction of the 102.5 mm3 cutter: removal alone wouldn't flag it
    assert 0 < effect["removed_mm3"] < 0.2 * SLIP.volume()


@pytest.mark.parametrize(
    "exact, hole, grown",
    [
        ({"shape": "box", "size": [4, 6, 3]}, Manifold.cube([4, 6, 3]).translate([-2, -3, 0]), Manifold.cube([4.4, 6.4, 3.4]).translate([-2.2, -3.2, -0.2])),
        ({"shape": "sphere", "d": 6}, Manifold.sphere(3.0, 38), Manifold.sphere(3.2, 41)),
    ],
    ids=["box", "sphere"],
)
def test_a_box_or_sphere_can_be_the_nominal_hole_too(tmp_path, exact, hole, grown):
    drilled = BOX - hole.translate([0, 0, 10])
    assert run(tmp_path, drilled, (grown, at(z=10), exact))["effects"]["hole_0"]["already"] is True
    assert run(tmp_path, BOX, (grown, at(z=10), exact))["effects"]["hole_0"]["already"] is False


@pytest.mark.parametrize("width, pieces", [(2.0, 2), (0.4, 1)])
def test_a_carve_that_splits_the_part_counts_pieces_by_the_1_mm_rule(tmp_path, width, pieces):
    # A slot through a 40 mm bar: 2 mm leaves two pieces, 0.4 mm prints as one (clay_py.pieces).
    bar = Manifold.cube([40, 10, 10])
    slot = Manifold.cube([width, 12, 12]).translate([-width / 2, -1, -1])
    r = run(tmp_path, bar, (slot, at(x=20)))
    assert r["pieces"] == {"body": 1, "U": 1, "F": pieces} and r["hollows"] == 0


def test_a_carve_that_splits_a_part_with_an_add_counts_the_body_on_its_own(tmp_path):
    # Two boxes 3 mm apart, a bridge added across them, and a 2 mm slot that cuts the bridge.
    two = Manifold.batch_boolean([BOX, BOX.translate([23, 0, 0])], OpType.Add)
    bridge = Manifold.cube([16, 4, 4]).translate([3, -2, 0])
    slot = Manifold.cube([2, 6, 6]).translate([10.5, -3, 19])
    r = compose.run_cli(spec(tmp_path, two, [(slot, at())], blocks=[(bridge, at(z=19.8))]))
    assert r["pieces"] == {"body": 2, "U": 1, "F": 2}


def test_a_body_that_crosses_itself_fails_the_sanity_check(tmp_path):
    # Two closed shells overlapping, as a repair cap through a wall makes: valid to Manifold, but
    # the carve over the overlap takes its material away twice,
    crossed = np.vstack([triangles(Manifold.cube([20, 20, 20])), triangles(Manifold.cube([10, 10, 10]).translate([15, 5, 5]))])
    e = fails(tmp_path, crossed, (Manifold.cube([4, 4, 4]), at(17, 7, 7)))
    assert e["code"] == "self_intersecting"

    # and the union with an add over it counts that material once, so the body shrinks.
    with pytest.raises(compose.Failed) as e:
        compose.run_cli(spec(tmp_path, crossed, [], blocks=[(Manifold.cube([4, 4, 4]), at(17, 7, 7))]))
    assert e.value.fields == {"code": "self_intersecting"}


# --- adds and the cuts they keep open (plan 3.2 step 4, 3.4) -------------------------------------

BLOCK = Manifold.cube([12, 12, 12]).translate([-6, -6, 0])  # a 12 mm block, standing on z = 0 like a primitive box
# A pocket for a 10 mm tape grown by 0.4, from z = 9.6 up through the box's top, as clay_negative cuts it,
POCKET = Manifold.cube([10.8, 10.8, 20.4]).translate([-5.4, -5.4, 9.6])
# and a 2 x 4 x 4 detent the code puts back on the pocket's wall.
DETENT = Manifold.cube([2, 4, 4]).translate([3.4, -2, 13])
HELD = Manifold.batch_boolean([BOX - POCKET, DETENT], OpType.Add)


def test_an_add_joins_the_body_and_says_what_it_adds(tmp_path):
    r = compose.run_cli(spec(tmp_path, BOX, [], blocks=[(BLOCK, at(z=19.8))]))
    # 0.2 mm of it is sunk into the box, which already has that material
    added = 12 * 12 * 11.8
    assert r["effects"]["block_0"] == {"added_mm3": pytest.approx(added, rel=1e-6), "trimmed_by": [], "floats": False}
    assert r["volume_mm3"] == pytest.approx(8000 + added, rel=1e-6)
    assert (r["pieces"], r["hollows"], r["repaired"]) == ({"body": 1, "U": 1, "F": 1}, 0, None)


def test_an_add_across_a_pocket_keeps_it_open_and_the_detent_inside_it(tmp_path):
    slab = Manifold.cube([24, 24, 2]).translate([-12, -12, 0])
    path = spec(tmp_path, HELD, [(HOLE, at(z=-0.2))], blocks=[(slab, at(z=19.8))], cuts=[("tape", POCKET, at())])
    r = compose.run_cli(path)
    # Above the top, the slab less the pocket's opening; below it, only what overhangs the box.
    added = (24 * 24 - 10.8**2) * 1.8 + (24 * 24 - 20 * 20) * 0.2
    assert r["effects"]["block_0"] == {"added_mm3": pytest.approx(added, rel=1e-6), "trimmed_by": ["tape"], "floats": False}
    # Every bit of the body stays, the detent too: R trims the slab, not the part.
    removed = r["effects"]["hole_0"]["removed_mm3"]
    assert r["volume_mm3"] == pytest.approx(HELD.volume() + added - removed, rel=1e-6)
    written = trimesh.load(tmp_path / "stand.stl.1.tmp.stl")
    assert not written.contains([[0, 0, 20.9]])[0], "the pocket is open through the slab"
    assert written.contains([[4.4, 0, 15]])[0], "the detent is still there"


@pytest.mark.parametrize("x, stops", [(5.3, True), (5.35, False)], ids=["1.6 mm3", "0.8 mm3"])
def test_an_add_stops_at_a_cut_it_reaches_by_more_than_1_mm3(tmp_path, x, stops):
    # A 4 mm block on the box's top, its edge 0.1 or 0.05 mm over the pocket's.
    block = Manifold.cube([4, 4, 4]).translate([x, -2, 0])
    r = compose.run_cli(spec(tmp_path, BOX - POCKET, [], blocks=[(block, at(z=20))], cuts=[("tape", POCKET, at())]))
    effect = r["effects"]["block_0"]
    assert effect["trimmed_by"] == (["tape"] if stops else [])
    assert effect["added_mm3"] == pytest.approx(64 - (5.4 - x) * 16, rel=1e-6)


def test_an_add_names_only_the_cuts_it_reaches(tmp_path):
    # The block reaches the tape's pocket, and not the part's holes off to one side.
    holes = Manifold.cube([2, 2, 2]).translate([-9, -9, 30])
    cuts = [("tape", POCKET, at()), ("clay_holes()", holes, at())]
    r = compose.run_cli(spec(tmp_path, BOX - POCKET, [], blocks=[(BLOCK, at(z=19.8))], cuts=cuts))
    assert r["effects"]["block_0"]["trimmed_by"] == ["tape"]


def test_a_carve_through_an_add_cuts_it_too(tmp_path):
    # A 12 mm block on the box's top, and a d 6 hole straight down through both: carves win.
    through = Manifold.cylinder(40, 3.0, 3.0, 38)
    r = compose.run_cli(spec(tmp_path, BOX, [(through, at(z=-1))], blocks=[(BLOCK, at(z=20))]))
    written = trimesh.load(tmp_path / "stand.stl.1.tmp.stl")
    assert not written.contains([[0, 0, 26]])[0], "the hole goes through the block"
    # It takes the 32 mm of itself that the box and the block fill, not only the box's 20.
    assert r["effects"]["hole_0"]["removed_mm3"] == pytest.approx(through.volume() * 32 / 40, rel=1e-3)


def test_an_add_inside_a_pocket_adds_nothing_and_leaves_it_open(tmp_path):
    r = compose.run_cli(spec(tmp_path, BOX - POCKET, [], blocks=[(Manifold.cube([4, 4, 4]), at(-2, -2, 12))], cuts=[("tape", POCKET, at())]))
    assert r["effects"]["block_0"] == {"added_mm3": 0.0, "trimmed_by": ["tape"], "floats": False}
    assert r["volume_mm3"] == pytest.approx((BOX - POCKET).volume(), rel=1e-6)
    assert r["pieces"] == {"body": 1, "U": 1, "F": 1}


def test_protected_cuts_are_read_only_for_a_part_with_adds(tmp_path):
    path = spec(tmp_path, BOX, [(HOLE, at(z=-0.2))], cuts=[("tape", POCKET, at())])
    (tmp_path / "cut_0.stl").unlink()
    assert compose.run_cli(path)["volume_mm3"] == pytest.approx(8000 - 84.437, rel=0.001)


@pytest.mark.parametrize(
    "adds, floats",
    [
        ([(BLOCK, at(z=19.8))], [False]),
        ([(BLOCK, at(z=20))], [False]),  # Manifold joins what touches
        ([(BLOCK, at(z=20.3))], [True]),  # one piece by the 1 mm rule, but it prints loose
        ([(BLOCK, at(z=19.8)), (BLOCK, at(x=8, z=31.6))], [False, False]),
        ([(BLOCK, at(x=40)), (BLOCK, at(z=19.8))], [True, False]),
    ],
    ids=["sunk 0.2 mm", "on the face", "0.3 mm above", "standing in another add", "away"],
)
def test_an_add_floats_when_its_piece_holds_none_of_the_body(tmp_path, adds, floats):
    r = compose.run_cli(spec(tmp_path, BOX, [], blocks=adds))
    assert [r["effects"][f"block_{i}"]["floats"] for i in range(len(adds))] == floats
    # A loose add is a piece of U, so carving doesn't take the blame for it.
    loose = 2 if any(floats) else 1
    assert r["pieces"] == {"body": 1, "U": loose, "F": loose}


def test_a_floating_add_beside_a_part_of_two_pieces_still_floats(tmp_path):
    two = Manifold.batch_boolean([BOX, BOX.translate([40, 0, 0])], OpType.Add)
    r = compose.run_cli(spec(tmp_path, two, [], blocks=[(BLOCK, at(x=40, z=19.8)), (BLOCK, at(x=80))]))
    assert [r["effects"][f"block_{i}"]["floats"] for i in range(2)] == [False, True]
    assert r["pieces"] == {"body": 2, "U": 3, "F": 3}


def test_an_open_body_is_repaired_then_carved(tmp_path):
    lidless = triangles(BOX)
    top = np.all(lidless[:, :, 2] == 20, axis=1)
    assert top.sum() == 2
    r = run(tmp_path, lidless[~top], (HOLE, at(z=-0.2)))
    assert r["repaired"] == {"loops": 1, "widest_mm": pytest.approx(20 * 2**0.5, abs=0.01), "flipped": False}
    assert r["volume_mm3"] == pytest.approx(8000 - 84.437, rel=0.001)


def test_a_body_that_only_needs_a_duplicate_face_dropped_reports_no_repair(tmp_path):
    doubled = np.vstack([triangles(BOX), triangles(BOX)[:1]])
    r = run(tmp_path, doubled, (HOLE, at(z=-0.2)))
    assert r["repaired"] is None
    assert r["volume_mm3"] == pytest.approx(8000 - 84.437, rel=0.001)


def test_an_inverted_body_is_turned_right_side_out(tmp_path):
    r = run(tmp_path, triangles(BOX)[:, ::-1], (HOLE, at(z=-0.2)))
    assert r["repaired"] == {"loops": 0, "widest_mm": 0.0, "flipped": True}
    assert r["volume_mm3"] == pytest.approx(8000 - 84.437, rel=0.001)


def test_failures_name_their_code_and_write_nothing(tmp_path):
    e = fails(tmp_path, np.vstack([triangles(BOX), FIN]), (HOLE, at()))
    assert (e["code"], e["open_edges"]) == ("not_closed", 2)

    # a shell inside out beside one right side out: no turn makes it positive
    cube = triangles(Manifold.cube([20, 20, 20]))
    half = np.vstack([cube, (cube + [40, 0, 0])[:, ::-1]])
    assert fails(tmp_path, half, (HOLE, at()))["code"] == "inverted"

    assert fails(tmp_path, BOX, (Manifold.cube([30, 30, 30]), at(-15, -15, -5)))["code"] == "empty"


@pytest.mark.parametrize(
    "case, id",
    [
        ("missing", None),
        ("34 bytes", None),
        ("no triangles", None),
        ("not an stl", None),
        ("missing carve", "hole_0"),
        ("open carve", "hole_0"),
        ("inside-out carve", "hole_0"),
        ("open add", "block_0"),
        ("missing protected cut", "tape"),
    ],
)
def test_what_compose_cannot_read_is_unreadable(tmp_path, case, id):
    block = Manifold.cube([4, 4, 4])
    path = spec(tmp_path, BOX, [(HOLE, at())], blocks=[(block, at(z=19))], cuts=[("tape", block, at(z=19))])
    body, hole = tmp_path / "stand.body.stl", tmp_path / "hole_0.stl"
    if case == "missing":
        body.unlink()
    elif case == "34 bytes":  # shorter than a binary STL's 84-byte header
        body.write_bytes(bytes(34))
    elif case == "no triangles":
        body.write_text("solid nothing here\n")
    elif case == "not an stl":
        body.write_bytes(bytes(range(256)) * 3)
    elif case == "missing carve":
        hole.unlink()
    elif case == "open carve":
        save(hole, triangles(HOLE)[1:])
    elif case == "inside-out carve":
        save(hole, triangles(HOLE)[:, ::-1])
    elif case == "open add":
        save(tmp_path / "block_0.stl", triangles(block)[1:])
    else:
        (tmp_path / "cut_0.stl").unlink()
    with pytest.raises(compose.Failed) as e:
        compose.run_cli(path)
    # a volume's or a protected cut's STL names it, so Clay can say which one it is
    assert e.value.fields == {"code": "unreadable", **({"id": id} if id else {})}


def test_hosted_a_body_over_the_mesh_limit_is_too_large(tmp_path, monkeypatch, capsys):
    monkeypatch.setenv("CLAY_HOSTED", "true")
    monkeypatch.setenv("CLAY_ROLE", "worker")
    path = spec(tmp_path, BOX, [(HOLE, at(z=-0.2))])
    status, lines = cli(monkeypatch, capsys, path)
    assert status == 0 and lines[0]["event"] == "done"

    os.truncate(tmp_path / "stand.body.stl", MESH_BYTES + 1)
    status, lines = cli(monkeypatch, capsys, path)
    assert status == 1
    assert lines == [{"event": "error", "code": "too_large", "mb": 50.0, "message": lines[0]["message"]}]


def test_an_ascii_stl_reads_as_its_binary_twin(tmp_path):
    binary = run(tmp_path, BOX, (HOLE, at(z=-0.2)))
    m = BOX.to_mesh64()
    body = trimesh.Trimesh(np.array(m.vert_properties[:, :3]), np.array(m.tri_verts), process=False)
    (tmp_path / "stand.body.stl").write_bytes(body.export(file_type="stl_ascii").encode())
    assert (tmp_path / "stand.body.stl").read_bytes().startswith(b"solid")
    ascii = compose.run_cli(str(tmp_path / "stand.compose.json"))
    assert {k: ascii[k] for k in ("volume_mm3", "effects", "repaired")} == {k: binary[k] for k in ("volume_mm3", "effects", "repaired")}


def test_minus_zero_welds_to_zero(tmp_path):
    # A box on the origin's corner, with every other triangle's zeros written as -0.0.
    tri = triangles(Manifold.cube([20, 20, 20])).astype(np.float32)
    odd = tri[::2]
    odd[odd == 0] = -0.0
    tri[::2] = odd
    assert np.signbit(tri[tri == 0]).any() and not np.signbit(tri[tri == 0]).all()
    r = run(tmp_path, tri, (HOLE, at(10, 10, -0.2)))
    assert r["repaired"] is None
    assert r["volume_mm3"] == pytest.approx(8000 - 84.437, rel=0.001)


def test_catalog_holes_are_refused_for_now(tmp_path):
    with pytest.raises(UserError, match='"holes"'):
        compose.run_cli(spec(tmp_path, BOX, [(HOLE, at())], holes={"stl": "holes.stl"}))


@pytest.mark.parametrize("exact", [{"shape": "cone", "d": 6}, {"shape": "cylinder", "d": 0, "h": 3}], ids=["cone", "flat"])
def test_a_nominal_shape_that_isnt_a_primitive_is_refused(tmp_path, exact):
    with pytest.raises(UserError, match="exact shape"):
        run(tmp_path, BOX, (HOLE, at(), exact))


@pytest.mark.parametrize(
    "change, refusal",
    [
        ({"body": None}, '"body" and "out"'),
        ({"carve": {"id": "hole_0"}}, "must be a list"),
        ({"carve": [{"id": "hole_0"}]}, "needs an id and an stl"),
        ({"carve": [{"id": "a", "stl": "a.stl", "matrix": at()}] * 2}, "two volumes are called a"),
        ({"carve": [{"id": "a", "stl": "a.stl", "matrix": at()[:15]}]}, "16 finite numbers"),
        ({"add": [{"id": "block"}]}, "add 0 needs an id and an stl"),
        ({"add": [{"id": "a", "stl": "a.stl", "matrix": at()[:15]}]}, "add a's matrix"),
        ({"carve": [{"id": "a", "stl": "a.stl", "matrix": at()}], "add": [{"id": "a", "stl": "b.stl", "matrix": at()}]}, "two volumes are called a"),
        ({"protect": "tape"}, '"protect" must be a list'),
        ({"protect": [{"id": "tape", "stl": "t.stl", "matrix": at()}] * 2}, "two protected cuts are called tape"),
    ],
    ids=[
        "no body",
        "carve not a list",
        "carve without stl",
        "same id twice",
        "15 numbers",
        "add without stl",
        "add with 15 numbers",
        "a carve and an add of one id",
        "protect not a list",
        "same cut twice",
    ],
)
def test_a_malformed_spec_is_refused(tmp_path, change, refusal):
    with pytest.raises(UserError, match=refusal):
        compose.run_cli(spec(tmp_path, BOX, [], **change))


@pytest.mark.parametrize(
    "text, refusal",
    [(None, "can't read the compose spec"), ("{not json", "can't read the compose spec"), ("[]", '"body" and "out"')],
    ids=["missing", "not json", "a list"],
)
def test_a_spec_file_that_isnt_a_json_object_is_refused(tmp_path, text, refusal):
    path = tmp_path / "stand.compose.json"
    if text is not None:
        path.write_text(text)
    with pytest.raises(UserError, match=refusal):
        compose.run_cli(str(path))


def test_measure_zones_reports_overlap_and_writes_no_stl(tmp_path):
    body_stl = save(tmp_path / "stand.stl", triangles(BOX))
    zone_box = Manifold.cube([10, 10, 10]).translate([-5, -5, 0])
    z_hit = save(tmp_path / "z_hit.stl", triangles(zone_box))
    z_air = save(tmp_path / "z_air.stl", triangles(zone_box))
    spec_path = tmp_path / "zones.compose.json"
    spec_path.write_text(
        json.dumps(
            {
                "body": body_stl,
                "zones": [
                    {"id": "z_hit", "stl": z_hit, "matrix": at(0, 0, 5)},
                    {"id": "z_air", "stl": z_air, "matrix": at(50, 0, 0)},
                ],
            }
        )
    )
    res = compose.run_cli(str(spec_path))
    assert res["effects"]["z_hit"]["covers_mm3"] == pytest.approx(1000.0, rel=1e-3)
    assert res["effects"]["z_air"]["covers_mm3"] == 0.0
