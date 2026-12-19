"""`clay-py curve-split`, the panel's Generating step (docs/PLUGINS.md 8.1): the result and its
three files, added seams, folder reuse and pruning, identical bytes on a rerun, refusals that keep
what was found, and, opt-in at 184k faces, the 3 s budget and the boy's forearms, neck and legs."""

import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
import pytest
import trimesh
from test_caps import capsule

import figure
from clay_py import curve_split, seams
from clay_py.events import UserError

FIT = {"press": 0.05, "slip": 0.2, "free": 0.4, "source": "default"}
PRINTER = {"id": "x1c", "room": [244, 244, 244]}
HEAD = [0.0, -9.0, 88.0]


@pytest.fixture(scope="module")
def fig():
    return figure.build()


@pytest.fixture(scope="module")
def stl(fig, tmp_path_factory):
    path = tmp_path_factory.mktemp("figure") / "figure.stl"
    fig.mesh.export(path)
    return str(path)


def ask(tmp_path, stl, out="out", **params) -> dict:
    spec = tmp_path / "request.json"
    req = {"stl": stl, "out_dir": str(tmp_path / out / "figure"), "name": "Figure", "params": params, "fit": FIT, "printer": PRINTER}
    spec.write_text(json.dumps(req))
    return curve_split.run_cli(str(spec))


@pytest.fixture(scope="module")
def head(stl, tmp_path_factory):
    where = tmp_path_factory.mktemp("head")
    return ask(where, stl, seeds=[{"at": HEAD}])


def test_the_result_and_its_three_files(head, fig, stl):
    r = head
    assert r["ok"] and not r["reused"] and len(r["key"]) == 16
    folder = Path(r["dir"])
    assert folder.name == r["key"] and sorted(p.name for p in folder.iterdir()) == ["caps.bin", "field.bin", "piece.bin", "result.json"]
    F = len(fig.mesh.faces)
    piece = np.frombuffer((folder / "piece.bin").read_bytes(), np.uint8)
    assert len(piece) == F and set(np.unique(piece)) == {0, 1} and r["piece"]["count"] == int(piece.sum())
    # The head is the piece: every face it holds is above the neck.
    assert fig.mesh.triangles_center[piece == 1][:, 2].min() > 70
    assert 0 < r["piece"]["share"] < 0.2 and r["piece"]["size"][2] < 25
    caps = np.frombuffer((folder / "caps.bin").read_bytes(), "<f4").reshape(-1, 3, 3)
    assert len(caps) == r["caps"]["triangles"] and r["caps"]["ranges"] == [[0, len(caps)]]
    f = r["field"]
    nx, ny = f["size"]
    assert f["file"] == "field.bin" and f["cell"] == 0.25 and f["layers"] == ["inset", "height", "depth_piece", "depth_rest"]
    assert len((folder / "field.bin").read_bytes()) == 4 * 4 * nx * ny
    d = np.asarray(r["pull"])
    assert np.linalg.norm(d) == pytest.approx(1, abs=1e-5) and d[2] > 0.9  # the head comes off upward
    # Each cap triangle faces +d, so the cut can't fold.
    n = np.cross(caps[:, 1] - caps[:, 0], caps[:, 2] - caps[:, 0])
    assert np.all(n @ d > 0)
    [seam] = r["seams"]
    assert seam["primary"] and seam["cap"] == 0 and not seam["added"] and seam["length_mm"] == pytest.approx(2 * np.pi * 4, rel=0.2)
    _, _, dist = seams.surface(stl).project(seam["points"])
    assert dist.max() < 0.01
    assert [s["stop"] for s in r["stops"]] == [1, 2, 3, 4, 5, 6]
    assert {"stop", "area_pct", "t", "max_height", "ok", "why"} <= set(r["stops"][0])
    assert r["auto"]["fill"] == "bulge" and r["auto"]["plug_on"] == "piece" and r["auto"]["tolerance"] == 0.2
    assert [c["code"] for c in r["checks"]] == ["slides_off", "inside", "thickness", "walls", "seat", "fits"]
    assert all(c["ok"] for c in r["checks"])
    # The tap comes back as the full rule for this render.
    [seed] = r["seeds"]
    assert seed["keep"] is False and seed["stl_sha256"] == r["sha256"] and seed["face"] >= 0 and seed["area_mm2"] > 0
    assert json.loads((folder / "result.json").read_text())["key"] == r["key"]


def test_a_drawn_shoulder_curve_reports_the_seams_it_added(stl, fig, tmp_path):
    r = ask(tmp_path, stl, curve=[figure.shoulder_curve(fig).tolist()])
    assert r["ok"] and r["attached"]
    assert [(s["drawn"], s["added"]) for s in r["seams"]] == [(True, False), (False, True), (False, True)]
    assert sum(1 for s in r["seams"] if s["primary"]) == 1
    caps = sorted(r["caps"]["ranges"][s["cap"]][1] for s in r["seams"])
    assert sum(caps) == r["caps"]["triangles"]


def test_the_same_request_reuses_its_folder_and_three_are_kept(stl, tmp_path):
    first = ask(tmp_path, stl, seeds=[{"at": HEAD}], fill="planar")
    again = ask(tmp_path, stl, seeds=[{"at": HEAD}], fill="planar")
    assert again["reused"] and again["key"] == first["key"] and again["dir"] == first["dir"]
    assert {k: v for k, v in again.items() if k != "reused"} == {k: v for k, v in first.items() if k != "reused"}
    base = tmp_path / "out" / "figure"
    # Backdate `first` and seed two newer sibling folders so one real new run triggers pruning to 3.
    old_t = time.time() - 60
    os.utime(base / first["key"], (old_t, old_t))
    for i in range(2):
        peer = base / f"peer{i:012d}"
        peer.mkdir()
        (peer / "result.json").write_text("{}")
    ask(tmp_path, stl, seeds=[{"at": HEAD}], fill="planar", taper=5)
    left = sorted(p.name for p in base.iterdir() if not p.name.startswith("."))
    assert len(left) == 3 and first["key"] not in left


def test_the_key_names_the_code_and_the_printer(monkeypatch):
    p = curve_split.params({"seeds": [{"at": HEAD}]}, FIT)
    k = curve_split.key("ab" * 32, p, "Figure", PRINTER)
    assert curve_split.key("ab" * 32, p, "Figure", {**PRINTER, "room": [180, 180, 180]}) != k
    assert curve_split.key("ab" * 32, p, "Figure", {**PRINTER, "id": "p1s"}) != k
    monkeypatch.setattr(curve_split, "CODE", "0" * 16)
    assert curve_split.key("ab" * 32, p, "Figure", PRINTER) != k


def test_two_requests_for_one_key_take_turns(stl, tmp_path):
    """Two tabs ask at once: the second waits and reuses the first's folder."""
    for where in "ab":
        (tmp_path / where).mkdir()
    with ThreadPoolExecutor(2) as pool:
        runs = list(pool.map(lambda where: ask(tmp_path / where, stl, out=tmp_path / "out", seeds=[{"at": HEAD}], fill="planar"), "ab"))
    assert sorted(r["reused"] for r in runs) == [False, True] and runs[0]["dir"] == runs[1]["dir"]


def test_a_stopped_runs_temp_folder_goes_when_it_is_stale(stl, tmp_path):
    out = tmp_path / "out" / "figure"
    stale, fresh = out / ".0123456789abcdef-stale", out / ".0123456789abcdef-fresh"
    for d in (stale, fresh):
        d.mkdir(parents=True)
    old = time.time() - curve_split.STALE_TMP_S - 60
    os.utime(stale, (old, old))
    ask(tmp_path, stl, seeds=[{"at": HEAD}], fill="planar")
    assert not stale.exists() and fresh.exists()


def test_two_runs_write_identical_bytes(head, stl, tmp_path):
    a = head
    b = ask(tmp_path, stl, out="b", seeds=[{"at": HEAD}])
    for name in ("piece.bin", "caps.bin", "field.bin"):
        assert (Path(a["dir"]) / name).read_bytes() == (Path(b["dir"]) / name).read_bytes()
    drop = {"dir", "seconds", "reused"}
    assert {k: v for k, v in a.items() if k not in drop} == {k: v for k, v in b.items() if k not in drop}


def test_a_refusal_keeps_what_was_found(stl, fig, tmp_path):
    r = ask(tmp_path, stl, seeds=[{"at": [0, -40, 88]}])
    assert r["ok"] is False and r["refusal"]["code"] == "far_point" and r["refusal"]["text"].startswith("A seed is ")
    assert r["refusal"]["where"] == [[0.0, -40.0, 88.0]] and "seams" not in r
    # Self-crossing order round the neck: the seam can't be found, nothing else is.
    crossing = [figure.NECK[k] for k in (0, 4, 2, 6)]
    r = ask(tmp_path, stl, curve=[crossing])
    assert r["ok"] is False and r["refusal"]["code"] in ("self_crossing", "backtrack")


def test_a_curve_round_the_neck_takes_the_head_off_with_a_plug(fig, stl):
    """The ring round the neck traces cleanly, and the head comes off with a plug in one piece."""
    p = curve_split.params({"curve": [figure.NECK], "seeds": [{"at": HEAD}]}, FIT)
    plan = curve_split.Plan(stl, p, "Figure").build()
    assert plan.warnings == [] and plan.auto["fill"] == "bulge"
    rest, piece, report = curve_split.cut(plan)
    assert report["plug"]["on"] in ("piece", "rest") and report["plug"]["stop"] == plan.auto["stop"]
    assert len(report["tried"]) == 1 and rest.is_watertight and piece.is_watertight


def test_the_head_of_a_rescaled_figure_lands_its_plug(fig, tmp_path):
    """The neck crease of the figure at 1.04: the land under the plug fits on the first try."""
    bigger = fig.mesh.copy()
    bigger.apply_scale(1.04)
    path = tmp_path / "bigger.stl"
    bigger.export(path)
    plan = curve_split.Plan(str(path), curve_split.params({"seeds": [{"at": [0.0, -9.36, 91.52]}]}, FIT), "Figure").build()
    _, _, report = curve_split.cut(plan)
    assert report["plug"]["stop"] == plan.auto["stop"] and report["plug"]["height"] == plan.auto["height"]
    assert [t.get("why") for t in report["tried"]] == [None]


def test_a_request_needs_a_marking(stl, tmp_path):
    with pytest.raises(UserError, match="^Mark the piece to cut off"):
        ask(tmp_path, stl)
    with pytest.raises(UserError, match="^fill must be one of planar, bulge"):
        ask(tmp_path, stl, seeds=[{"at": HEAD}], fill="wavy")


def test_a_plug_height_is_auto_or_at_least_the_shortest_plug():
    with pytest.raises(UserError, match=r"^height must be 0 \(auto\) or 2 to 20 mm, not 1\.5\.$"):
        curve_split.params({"seeds": [{"at": HEAD}], "height": 1.5}, FIT)
    assert curve_split.params({"seeds": [{"at": HEAD}], "height": 2}, FIT)["height"] == 2


def test_the_cli_speaks_json_lines(stl, tmp_path):
    req = {"stl": stl, "out_dir": str(tmp_path / "out"), "params": {"seeds": [{"at": HEAD}], "fill": "planar"}, "fit": FIT}
    (tmp_path / "request.json").write_text(json.dumps(req))
    out = subprocess.run([sys.executable, "-c", "from clay_py import main; main()", "curve-split", "--spec", str(tmp_path / "request.json")],
                         capture_output=True, text=True, check=True)
    events = [json.loads(line) for line in out.stdout.splitlines()]
    assert [e["event"] for e in events[:-1]] == ["progress"] * (len(events) - 1)
    assert {e["stage"] for e in events[:-1]} == {"seam", "surface", "room"}
    done = events[-1]
    assert done["event"] == "done" and done["ok"] and done["key"] == Path(done["dir"]).name


TESTMESH = os.environ.get("CLAY_TESTMESH")


@pytest.mark.skipif(not TESTMESH, reason="set CLAY_TESTMESH to the folder holding boy.stl")
def test_boy_generating_within_budget(tmp_path):
    """Generating as the host runs it, Python's start included: at most 3 s at 184k faces."""
    stl = tmp_path / "boy.stl"
    shutil.copy(os.path.join(TESTMESH, "boy.stl"), stl)
    req = {"stl": str(stl), "out_dir": str(tmp_path / "out"), "name": "Boy", "fit": FIT, "printer": PRINTER,
           "params": {"seeds": [{"at": [-15.6, -3.6, 34.5]}, {"at": [-12.6, -1.6, 47.6], "area_mm2": 259.2}]}}
    (tmp_path / "request.json").write_text(json.dumps(req))
    t = time.perf_counter()
    out = subprocess.run([sys.executable, "-c", "from clay_py import main; main()", "curve-split", "--spec", str(tmp_path / "request.json")],
                         capture_output=True, text=True, check=True)
    seconds = time.perf_counter() - t
    done = json.loads(out.stdout.splitlines()[-1])
    print(f"curve-split on boy.stl: {seconds:.2f} s, stages {done['seconds']}")
    assert done["ok"] and done["auto"]["fill"] == "bulge" and done["auto"]["plug_on"] == "piece"
    assert seconds <= 3.0


BOY_NECK = [[-3.174, 4.269, 52.0], [2.133, 4.763, 52.0], [6.804, 2.513, 52.0], [7.81, -2.181, 52.0],
            [4.029, -5.377, 52.0], [-1.311, -5.746, 52.0], [-6.046, -3.802, 52.0], [-7.13, 0.935, 52.0]]


def boy_plan(**params) -> curve_split.Plan:
    return curve_split.Plan(str(Path(TESTMESH) / "boy.stl"), curve_split.params(params, FIT), "Boy").build()


@pytest.mark.skipif(not TESTMESH, reason="set CLAY_TESTMESH to the folder holding boy.stl")
def test_boy_cuts_both_forearms_alike():
    """Each forearm is fused to the torso along its inner side. Its seam sits at the bottom of the
    crease there, so the cut runs into the part on both sides of the figure, not across the
    crease's air on the left one."""
    why = []
    for at in ([-14.48, -4.83, 33.30], [14.78, -4.93, 33.31]):
        plan = boy_plan(seeds=[{"at": at}], fill="planar")
        rest, piece, _ = curve_split.cut(plan)
        assert rest.is_watertight and piece.is_watertight
        why.append(plan.auto["why"])
    # Seen along the pull, each cut is a narrow strip down the arm's side: both glue flat.
    assert all(re.fullmatch(r"No room for a plug: the cut is \d\.\d mm across and a plug needs 5\.5\. Planar fill glues flat\.", w) for w in why)


@pytest.mark.skipif(not TESTMESH, reason="set CLAY_TESTMESH to the folder holding boy.stl")
def test_boy_neck_curve_takes_the_head_off_with_a_plug():
    plan = boy_plan(curve=[BOY_NECK], seeds=[{"at": [0.0, -19.5, 60.0]}])
    assert plan.warnings == []  # every seam laid on the surface, none kept to the mesh's edges
    _, piece, report = curve_split.cut(plan)
    assert report["plug"]["stop"] == plan.auto["stop"] and piece.bounds[1][2] > 95


@pytest.mark.skipif(not TESTMESH, reason="set CLAY_TESTMESH to the folder holding boy.stl")
def test_boy_lower_legs_seat_their_plug_at_the_first_try():
    for at in ([-6.0, 3.0, 14.0], [6.0, 3.0, 14.0]):
        plan = boy_plan(seeds=[{"at": at}])
        _, _, report = curve_split.cut(plan)
        assert [t.get("why") for t in report["tried"]] == [None] and report["warnings"] == []


def test_cli_returns_valid_json_when_the_cut_has_no_thickness_samples(tmp_path):
    seam = capsule(R=1.0, n=32)
    stl = tmp_path / "narrow.stl"
    trimesh.Trimesh(seam.vertices, seam.faces, process=False).export(stl)
    req = {"stl": str(stl), "out_dir": str(tmp_path / "out"),
           "params": {"curve": [seam.vertices[seam.loops[0]].tolist()], "fill": "planar"}, "fit": FIT}
    spec = tmp_path / "request.json"
    spec.write_text(json.dumps(req))

    def reject_constant(value):
        raise ValueError(f"Invalid JSON number: {value}")

    for reused in (False, True):
        out = subprocess.run([sys.executable, "-c", "from clay_py import main; main()", "curve-split", "--spec", str(spec)],
                             capture_output=True, text=True, check=True)
        events = [json.loads(line, parse_constant=reject_constant) for line in out.stdout.splitlines()]
        done = events[-1]
        assert done["event"] == "done" and done["ok"]
        assert done["reused"] is reused
        check = next(c for c in done["checks"] if c["code"] == "thickness")
        assert not check["ok"] and "mm" not in check
        cached = json.loads((Path(done["dir"]) / "result.json").read_text(), parse_constant=reject_constant)
        assert cached["checks"] == done["checks"]
