"""Assembly order through compliant joints (docs/COMPLIANCE.md 5), on the fixtures of
tests/fixtures/compliant, with the real engagement sweep and the real sequencer."""

import json
import math

import numpy as np
import pytest
import trimesh
from test_mechanics_catch import FIXTURES, MATERIALS, fixture

from clay_py import mechanics_catch as catch
from clay_py import mechanics_sequence as sequence
from clay_py.mechanics import mechanics
from clay_py.mechanics_common import LIMITS, compliant, extra_links, ground_of, links_of
from clay_py.mechanics_world import build_groups


_ENGAGED_CACHE: dict[str, tuple[dict, dict, list[dict], list[dict]]] = {}


def _engaged(name: str):
    cached = _ENGAGED_CACHE.get(name)
    if cached is None:
        spec, bodies, joints = fixture(name)
        engagements = [catch.engage(j, bodies, LIMITS, None, joints, MATERIALS) for j in joints if compliant(j)]
        cached = (spec, bodies, joints, engagements)
        _ENGAGED_CACHE[name] = cached
    return cached


def plan(name: str) -> tuple[dict, list[dict]]:
    spec, bodies, joints, engagements = _engaged(name)
    ground = ground_of(spec, bodies)
    groups = build_groups(bodies, links_of(spec, joints, set()), ground)
    return sequence.plan(bodies, groups, joints, {}, ground, LIMITS, engagements, extra_links(spec))


def order(seq: dict) -> list[list[str]]:
    return [s["objects"] for s in seq["steps"]]


@pytest.mark.parametrize("name", ["f1_pin_block", "f7_annular_cap", "f3_lid_two_hooks", "f12_grip_fins"])
def test_a_part_pushes_past_its_catches(name):
    seq, issues = plan(name)
    assert seq["ok"], seq["stuck"]
    assert issues == []
    [_, step] = seq["steps"]
    assert step["direction"] == pytest.approx([0, 0, -1], abs=1e-6)
    assert step["action"] in ("snap", "press") and step["catches"] and step["bench"] is None


def test_two_plates_on_two_pins_go_together_one_piece_at_a_time():
    seq, _ = plan("f2_two_pins_per_pin_joints")
    assert seq["ok"]
    assert sorted(map(tuple, order(seq)[1:3])) == [("pin_1",), ("pin_2",)]
    assert order(seq)[0] == ["plate_a"] and order(seq)[3] == ["plate_b"]
    assert all(len(s["objects"]) == 1 for s in seq["steps"]), "no lumped step"
    last = seq["steps"][3]
    assert last["joints"] == ["b_on_pin1", "b_on_pin2"]
    assert last["catches"] == [{"joint": "b_on_pin1", "count": 2}, {"joint": "b_on_pin2", "count": 2}]


def test_a_bridging_joint_never_passes_as_a_lumped_step():
    # The old fallback moved plate_b and both pins as one unchecked step
    seq, [issue] = plan("f2b_two_pins_one_joint")
    assert not seq["ok"] and seq["steps"] == []
    assert issue["code"] == "no_sequence"
    assert "The catch between pin_1 and plate_b has no joint: add a snap joint between them with flex body pin_1." in issue["message"]


def test_a_barb_with_a_wall_for_an_entry_face_cant_be_assembled():
    seq, [issue] = plan("f8_hook_wall")
    assert not seq["ok"]
    assert "lid can't come out of box: its catch's entry face is a wall" in issue["message"]


def test_a_ratchet_goes_in_along_its_slide():
    seq, issues = plan("f13_ratchet")
    assert seq["ok"] and issues == []
    [_, step] = seq["steps"]
    assert step["objects"] == ["bar"] and step["action"] == "slide"
    assert step["direction"] == pytest.approx([-1, 0, 0], abs=1e-6)
    assert step["catches"] == [{"joint": "ratchet", "count": 4}]


def test_connectors_go_into_their_seat_on_the_bench_first():
    # The trophy's shape: with plate_b standing (ground), plate_a is a part with two pins
    # seated in it. The pins go into plate_a in the hand, then plate_a with its pins goes on.
    _, bodies, joints, engagements = _engaged("f2_two_pins_per_pin_joints")
    groups = build_groups(bodies, links_of({}, joints, set()), ["plate_b"])
    seq, _ = sequence.plan(bodies, groups, joints, {}, ["plate_b"], LIMITS, engagements)
    assert seq["ok"], seq["stuck"]
    assert order(seq) == [["plate_b"], ["pin_1"], ["pin_2"], ["plate_a", "pin_1", "pin_2"]]
    assert [s["bench"] for s in seq["steps"]] == [None, "plate_a", "plate_a", None]
    pin_1, unit = seq["steps"][1], seq["steps"][3]
    assert pin_1["joints"] == ["pin1_in_a"] and pin_1["direction"] == pytest.approx([0, 0, -1], abs=1e-6)
    assert unit["joints"] == ["b_on_pin1", "b_on_pin2"] and unit["with"] == ["pin_1", "pin_2"]
    assert unit["direction"] == pytest.approx([0, 0, 1], abs=1e-6)


def test_the_whole_check_runs_on_a_fixture(tmp_path, monkeypatch):
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "2")
    s = json.loads((FIXTURES / "specs.json").read_text())["f1_pin_block"]
    spec = {**s, "bodies": [{**b, "stl": str(FIXTURES / b["stl"])} for b in s["bodies"]], "materials": MATERIALS, "links": [{"a": "pin", "b": "block", "joint": "pin_in_block"}]}
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    out = mechanics(tmp_path / "spec.json", tmp_path / "out")
    assert out["sequence"]["ok"]
    assert "no_sequence" not in {i["code"] for i in out["issues"]}
    assert "joint_unverified" not in {i["code"] for i in out["issues"]}, "the bulbs' small catch registers"
    [e] = out["engagements"]
    assert e["joint"] == "pin_in_block" and [c["deflection_mm"] for c in e["catches"]] == pytest.approx([0.25, 0.25], abs=0.03)


# --- a plug glued into a slanted cut (compliance trap 2) ---------------------------


PLA = {"pla": {"e_mpa": 2750, "strain_once": 0.02, "strain_repeat": 0.01, "mu": 0.35, "density": 1.24}}
EYE = np.eye(4).ravel().tolist()
TILT = 18.0  # degrees off +z: inside the 25° that snaps a pull direction to the axis


def tilted(mesh: trimesh.Trimesh) -> trimesh.Trimesh:
    out = mesh.copy()
    out.apply_transform(trimesh.transformations.rotation_matrix(math.radians(TILT), [0, 1, 0]))
    return out


def check_glued(tmp_path, base, piece):
    spec = {"bodies": [], "materials": PLA, "sequence": True, "links": [], "frames": {}, "ground": ["base"],
            "joints": [{"id": "glued", "type": "glue", "a": "piece", "b": "base", "purpose": "The plug is glued in its socket."}]}
    for bid, mesh in (("base", base), ("piece", piece)):
        mesh.export(tmp_path / f"{bid}.stl")
        spec["bodies"].append({"id": bid, "role": "part", "stl": str(tmp_path / f"{bid}.stl"), "copies": [EYE]})
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    return mechanics(tmp_path / "spec.json", tmp_path / "out")


def plug_and_socket(wall: bool):
    """A 6 mm peg under a 12 mm block, 8 mm deep in a straight-walled socket 0.2 mm wider, and
    with `wall` a wall the block's side rests against, as an arm's cut touches the body. All
    tilted 18° about y."""
    peg = trimesh.creation.cylinder(radius=3.0, height=8.0, sections=48)
    peg.apply_translation([0, 0, 1.0])
    head = trimesh.creation.box((12, 12, 6))
    head.apply_translation([0, 0, 8.0])
    piece = trimesh.boolean.union([peg, head], engine="manifold")
    block = trimesh.creation.box((30, 30, 20))
    block.apply_translation([0, 0, -5.0])
    parts = [block]
    if wall:
        side = trimesh.creation.box((4, 12, 6))
        side.apply_translation([8.05, 0, 8.0])
        parts.append(side)
    socket = trimesh.creation.cylinder(radius=3.2, height=10.0, sections=48)
    base = trimesh.boolean.difference([trimesh.boolean.union(parts, engine="manifold"), socket], engine="manifold")
    return tilted(base), tilted(piece)


def leaves_along_its_axis(out) -> bool:
    step = next(s for s in out["sequence"]["steps"] if s["objects"] == ["piece"])
    # The step goes on: down the plug's axis, the way it came off reversed.
    axis = np.array([math.sin(math.radians(TILT)), 0.0, math.cos(math.radians(TILT))])
    return float(np.dot(step["direction"], -axis)) > math.cos(math.radians(3))


def test_a_plug_slanted_off_an_axis_comes_out_along_its_own_axis(tmp_path, monkeypatch):
    """Pulled straight up it jams within a millimetre; the mean contact normal frees it."""
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "1")
    out = check_glued(tmp_path, *plug_and_socket(wall=False))
    assert out["sequence"]["ok"], out["issues"]
    assert leaves_along_its_axis(out)


def test_a_slanted_plug_that_also_touches_a_wall_comes_out_along_its_axis(tmp_path, monkeypatch):
    """The wall pulls the mean contact normal 30° off the plug's axis; the direction nearly
    every contact faces is the axis."""
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "1")
    out = check_glued(tmp_path, *plug_and_socket(wall=True))
    assert out["sequence"]["ok"], out["issues"]
    assert leaves_along_its_axis(out)


def test_a_bodys_pull_directions_are_searched_once_while_its_neighbours_stay(monkeypatch):
    """directions() and lifts() both ask for them, and the search costs about 140 ms at 4000 contacts."""
    searched = []
    search = sequence._separating
    monkeypatch.setattr(sequence, "_separating", lambda n: searched.append(n.tobytes()) or search(n))
    plan("f8_hook_wall")
    assert len(searched) == 1
