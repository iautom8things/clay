import json

import numpy as np
import pytest
import trimesh

from clay_py.fit import fit


def row_major(m) -> list[float]:
    return np.asarray(m, dtype=float).ravel().tolist()


def move(x=0.0, y=0.0, z=0.0):
    return trimesh.transformations.translation_matrix([x, y, z])


def run(tmp_path, objects, pairs, times=None):
    """objects: {id: (mesh, role, frames)}; frames are 4x4 world matrices."""
    spec = {"times": times or [0.0], "objects": [], "pairs": pairs}
    for oid, (mesh, role, frames) in objects.items():
        path = tmp_path / f"{oid}.stl"
        mesh.export(path)
        spec["objects"].append({"id": oid, "role": role, "stl": str(path), "clearance": 0.4, "frames": [row_major(f) for f in frames]})
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    return fit(tmp_path / "spec.json", tmp_path / "out")


def cube(size=20):
    return trimesh.creation.box([size] * 3)


def test_overlap_is_measured_and_written_in_the_world(tmp_path):
    frames = [move(x=30 - 2.5 * i) for i in range(7)]
    out = run(tmp_path, {"holder": (cube(), "part", [np.eye(4)]), "tape": (cube(), "fixture", frames)}, [["tape", "holder"]], [i / 6 for i in range(7)])
    [pair] = out["pairs"]
    assert pair["status"] == "interferes"
    assert pair["max_interference_mm3"] == pytest.approx(5 * 20 * 20, rel=1e-3)  # 15 mm over, 5 mm deep
    assert pair["worst_t"] == pytest.approx(1.0)
    collision = trimesh.load(pair["collision_stl"])
    assert collision.volume == pytest.approx(2000, rel=1e-3)
    assert collision.bounds[0][0] == pytest.approx(5, abs=1e-6)
    assert "tape: hits holder, 2000 mm³ at t=1.00" in out["verdict"]


def test_gap_between_separate_objects(tmp_path):
    out = run(tmp_path, {"holder": (cube(), "part", [np.eye(4)]), "tape": (cube(), "fixture", [move(y=23)])}, [["tape", "holder"]])
    [pair] = out["pairs"]
    assert (pair["status"], pair["max_interference_mm3"], pair["collision_stl"]) == ("ok", 0, None)
    assert pair["min_clearance_mm"] == pytest.approx(3.0, abs=1e-6)
    assert pair["closest_point"][1] == pytest.approx(11.5, abs=0.01)
    assert out["verdict"] == "tape: ok, 3.00 mm clearance."


def test_only_a_fixture_in_a_part_can_be_tight(tmp_path):
    # The tape sits 0.1 mm above the holder, and 0.1 mm above the wall beside it.
    objects = {"holder": (cube(), "part", [np.eye(4)]), "tape": (cube(), "fixture", [move(z=20.1)]), "wall": (cube(), "context", [move(x=20)])}
    out = run(tmp_path, objects, [["tape", "holder"], ["wall", "holder"], ["tape", "wall"]])
    assert [p["status"] for p in out["pairs"]] == ["tight", "ok", "ok"]
    assert "wall: ok, touching holder" in out["verdict"]


def test_worst_t_comes_from_the_given_times(tmp_path):
    # Clay adds keyframe times to the samples, so frames aren't evenly spaced in t.
    frames = [move(x=30), move(x=15), move(x=30)]
    out = run(tmp_path, {"holder": (cube(), "part", [np.eye(4)]), "tape": (cube(), "fixture", frames)}, [["tape", "holder"]], [0.0, 0.3, 1.0])
    [pair] = out["pairs"]
    assert pair["status"] == "interferes"
    assert pair["worst_t"] == pytest.approx(0.3)


def test_a_thin_fixture_cannot_slip_through_a_thin_lip_between_frames(tmp_path):
    # A 1.2 mm ruler lifts 20 mm in one step, past a 1.8 mm lip at z 10..11.8: the two
    # frames alone both miss the lip.
    ruler = trimesh.creation.box([30, 20, 1.2], move(z=0.6))
    lip = trimesh.creation.box([40, 5, 1.8], move(y=8, z=10.9))
    out = run(tmp_path, {"sleeve": (lip, "part", [np.eye(4)]), "ruler": (ruler, "fixture", [np.eye(4), move(z=20)])}, [["ruler", "sleeve"]], [0.0, 1.0])
    [pair] = out["pairs"]
    assert pair["status"] == "interferes"
    assert 0.4 < pair["worst_t"] < 0.6
    assert pair["steps"] >= 40


def test_a_moving_part_is_checked_along_its_own_motion(tmp_path):
    # The drawer slides 60 mm toward -Y into a still stop; its tool rides along in a slot.
    drawer = [np.eye(4), move(y=-60)]
    tool = [move(z=30), move(y=-60, z=30)]
    stop = trimesh.creation.box([40, 4, 40], move(y=-55))
    objects = {"drawer": (cube(), "part", drawer), "tool": (cube(4), "fixture", tool), "stop": (stop, "context", [np.eye(4)])}
    out = run(tmp_path, objects, [["tool", "drawer"], ["stop", "drawer"]], [0.0, 1.0])
    tool_pair, stop_pair = out["pairs"]
    assert tool_pair["status"] == "ok" and tool_pair["steps"] > 1
    assert stop_pair["status"] == "interferes"
    # full overlap from when the drawer's front passes the stop's far side, y = -57
    assert stop_pair["worst_t"] == pytest.approx(47 / 60, abs=0.01)
    assert "stop: hits drawer" in out["verdict"] and "(drawer sliding forward)" in out["verdict"]


def test_a_fixture_path_is_checked_against_context(tmp_path):
    objects = {
        "holder": (cube(), "part", [np.eye(4)]),
        "tape": (cube(10), "fixture", [move(z=30), move(y=60, z=30)]),
        "wall": (trimesh.creation.box([40, 10, 40], move(y=30, z=30)), "context", [np.eye(4)]),
    }
    out = run(tmp_path, objects, [["tape", "holder"], ["wall", "holder"], ["tape", "wall"]], [0.0, 1.0])
    assert [p["status"] for p in out["pairs"]] == ["ok", "ok", "interferes"]
    assert "tape: hits wall" in out["verdict"]
    assert trimesh.load(out["pairs"][2]["collision_stl"]).bounds[0][1] == pytest.approx(25, abs=0.01)


def tool_rack(a_moves_by, b_moves_by=(0, 0, 0)):
    """Two tools standing 20 mm apart on a holder, the cleat rail behind, as Clay's check_fit
    writes them: world frames at t = i/24 for what moves, one frame for what doesn't, and its
    pairs (fixtures and context against parts, fixtures against context, fixtures against each
    other when one moves, the moving one first)."""
    times = [i / 24 for i in range(25)]

    def frames(at, by):
        return [move(*np.add(at, np.multiply(by, t))) for t in times] if any(by) else [move(*at)]

    tool = trimesh.creation.box([20, 10, 30], move(z=15))
    objects = {
        "holder": (trimesh.creation.box([100, 40, 10], move(z=5)), "part", [np.eye(4)]),
        "a": (tool, "fixture", frames((-20, 0, 10.4), a_moves_by)),
        "b": (tool, "fixture", frames((20, 0, 10.4), b_moves_by)),
        "rail": (trimesh.creation.box([200, 19, 90], move(y=40, z=45)), "context", [np.eye(4)]),
    }
    pairs = [["a", "holder"], ["b", "holder"], ["rail", "holder"], ["a", "rail"], ["b", "rail"], ["a", "b"]]
    return objects, pairs, times


def test_a_tool_slid_out_into_its_neighbour_hits_it_and_one_lifted_out_clears_it(tmp_path):
    for case in ("slide", "lift"):
        (tmp_path / case).mkdir()
    objects, pairs, times = tool_rack(a_moves_by=(60, 0, 0))  # "slide_x": out to the right, through b
    out = run(tmp_path / "slide", objects, pairs, times)
    ab = out["pairs"][-1]
    assert (ab["other"], ab["part"], ab["status"]) == ("a", "b", "interferes")
    # fully inside b when it has come 40 of its 60 mm, at t = 2/3
    assert ab["max_interference_mm3"] == pytest.approx(20 * 10 * 30, rel=1e-3)
    assert ab["worst_t"] == pytest.approx(2 / 3, abs=1e-3)
    assert trimesh.load(ab["collision_stl"]).bounds.ravel() == pytest.approx([10, -5, 10.4, 30, 5, 40.4], abs=1e-4)  # STL is float32
    assert "a: hits b, 6000 mm³ at t=0.67 (sliding right), near (20.0, 0.0, 25.4)." in out["verdict"]
    assert [p["status"] for p in out["pairs"][:-1]] == ["ok"] * 5

    objects, pairs, times = tool_rack(a_moves_by=(0, 0, 60))  # "lift": straight up, clear of b
    out = run(tmp_path / "lift", objects, pairs, times)
    ab = out["pairs"][-1]
    assert (ab["status"], ab["max_interference_mm3"], ab["min_clearance_mm"]) == ("ok", 0, pytest.approx(20))
    assert "a: ok, 0.40 mm clearance; clear of rail and b." in out["verdict"]


def test_two_tools_that_both_move_are_compared_at_the_same_t(tmp_path):
    # a slides right while b lifts: they only meet while a's top is still above b's bottom. In
    # b's frame a moves (60, 0, -60); the overlap (60t - 20)(30 - 60t) x 10 mm peaks at t = 5/12.
    objects, pairs, times = tool_rack(a_moves_by=(60, 0, 0), b_moves_by=(0, 0, 60))
    ab = run(tmp_path, objects, pairs, times)["pairs"][-1]
    assert ab["status"] == "interferes"
    assert ab["max_interference_mm3"] == pytest.approx(250, rel=1e-3)
    assert ab["worst_t"] == pytest.approx(5 / 12, abs=1e-3)


def test_replay_uses_exact_interpolated_worst_pose_and_checked_bytes(tmp_path):
    import hashlib

    # Neither supplied endpoint hits. The adaptive sweep finds the collision.
    ruler = trimesh.creation.box([30, 20, 1.2], move(z=0.6))
    lip = trimesh.creation.box([40, 5, 1.8], move(y=8, z=10.9))
    world = trimesh.transformations.euler_matrix(0, 0, 0.37)
    world[:3, 3] = [17, -23, 11]
    result = run(tmp_path, {
        "lip": (lip, "part", [world]),
        "ruler": (ruler, "fixture", [world, world @ move(z=20)]),
    }, [["ruler", "lip"]], [0, 1])
    pair = result["pairs"][0]
    meshes = {}
    for obj in result["checked"]["objects"]:
        path = tmp_path / f"{obj['id']}.stl"
        assert obj["h"] == hashlib.sha256(path.read_bytes()).hexdigest()
        meshes[obj["id"]] = trimesh.load(path).apply_transform(np.array(pair["worst_frames"][obj["id"]]).reshape(4, 4))
    oracle = trimesh.boolean.intersection(list(meshes.values()), engine="manifold")
    artifact = trimesh.load(pair["collision_stl"])
    assert oracle.volume == pytest.approx(artifact.volume, abs=1e-3)
    np.testing.assert_allclose(oracle.bounds, artifact.bounds, atol=1e-5)
    expected = world @ move(z=20 * pair["worst_t"])
    np.testing.assert_allclose(np.array(pair["worst_frames"]["ruler"]).reshape(4, 4), expected)
    assert 0 < pair["worst_t"] < 1
    assert result["checked"]["times"] == [0, 1]


@pytest.mark.parametrize("times", [[0, float("nan")], [0, float("inf")], [0.5, 0.2], [-1, 1]])
def test_nonfinite_or_unordered_replay_times_refuse(tmp_path, times):
    from clay_py.events import UserError

    with pytest.raises(UserError, match="times must be finite"):
        run(tmp_path, {"a": (cube(), "part", [np.eye(4), move(z=20)])}, [], times)


def test_singular_or_nonfinite_replay_frames_refuse(tmp_path):
    from clay_py.events import UserError

    for bad in [np.zeros((4, 4)), np.full((4, 4), float("nan"))]:
        with pytest.raises(UserError, match="finite|rigid"):
            run(tmp_path, {"a": (cube(), "part", [bad])}, [])
