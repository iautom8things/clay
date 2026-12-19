"""The mechanics check on small assemblies whose answers are known by hand."""

import json

import numpy as np
import pytest
import trimesh

from clay_py import mechanics_flex as flex
from clay_py.mechanics import mechanics

PLA = {"pla": {"e_mpa": 2750, "strain_once": 0.02, "strain_repeat": 0.01, "mu": 0.35, "density": 1.24}}
EYE = np.eye(4).ravel().tolist()


def box(lo, hi):
    lo, hi = np.asarray(lo, float), np.asarray(hi, float)
    b = trimesh.creation.box(hi - lo)
    b.apply_translation((lo + hi) / 2)
    return b


def cut(a, *others):
    return trimesh.boolean.difference([a, *others], engine="manifold")


def join(*parts):
    return trimesh.boolean.union(list(parts), engine="manifold")


def run(tmp_path, bodies, joints, monkeypatch, ground=None, links=(), frames=None, sequence=True, workers=1):
    """bodies: {id: (mesh, role)} or {id: (mesh, role, extra)}; meshes are in the world."""
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", str(workers))
    spec = {"bodies": [], "joints": joints, "materials": PLA, "sequence": sequence, "links": list(links), "frames": frames or {}}
    for bid, (mesh, role, *extra) in bodies.items():
        path = tmp_path / f"{bid}.stl"
        mesh.export(path)
        spec["bodies"].append({"id": bid, "role": role, "stl": str(path), "copies": [EYE]} | (extra[0] if extra else {}))
    if ground:
        spec["ground"] = ground
    (tmp_path / "spec.json").write_text(json.dumps(spec))
    return mechanics(tmp_path / "spec.json", tmp_path / "out")


def codes(out, obj=None):
    return sorted({i["code"] for i in out["issues"] if obj is None or obj in i["objects"]})


def rest(out, obj):
    return next(b for b in out["bodies"] if b["id"] == obj)["states"]["rest"]


# --- a peg in a hole -------------------------------------------------------------


def test_a_square_peg_in_a_blind_hole_is_free_only_upward(tmp_path, monkeypatch):
    block = cut(box([-20, -20, 0], [20, 20, 20]), box([-5.2, -5.2, 10], [5.2, 5.2, 21]))
    peg = box([-5, -5, 10], [5, 5, 30])
    out = run(tmp_path, {"block": (block, "part"), "peg": (peg, "part")}, [], monkeypatch, ground=["block"], sequence=False)
    assert rest(out, "peg")["free"] == ["+z"]
    assert {"-z", "+x", "-x", "+y", "-y"} <= set(rest(out, "peg")["blocked"])
    free = next(i for i in out["issues"] if i["code"] == "free")
    assert free["state"] == "rest" and "lifts straight up (+Z)" in free["message"]
    assert free["direction"] == {"type": "translate", "axis": [0.0, 0.0, 1.0]}
    assert "unjoined" in codes(out, "peg")


def test_a_part_buried_in_another_with_no_joint_overlaps(tmp_path, monkeypatch):
    # a pin whose plate has no hole for it: it can't go in, and nothing else says so
    block = cut(box([-20, -20, 0], [20, 20, 20]), box([-5.2, -5.2, 10], [5.2, 5.2, 21]))
    peg = box([-5, -5, 10], [5, 5, 30])
    plate = box([-20, -20, 20], [20, 20, 26])
    joints = [{"id": "sits", "type": "rests", "a": "peg", "b": "block", "removable": True, "purpose": "It drops into the hole."},
              {"id": "lid", "type": "rests", "a": "plate", "b": "block", "removable": True, "purpose": "The plate lies on the block."}]
    out = run(tmp_path, {"block": (block, "part"), "peg": (peg, "part"), "plate": (plate, "part")}, joints, monkeypatch, ground=["block"], sequence=False)
    [issue] = [i for i in out["issues"] if i["code"] == "overlaps"]
    assert issue["severity"] == "error" and set(issue["objects"]) == {"peg", "plate"}
    assert "share 600 mm³ of solid at rest" in issue["message"]


def test_resting_turns_free_lifting_into_a_warning(tmp_path, monkeypatch):
    block = cut(box([-20, -20, 0], [20, 20, 20]), box([-5.2, -5.2, 10], [5.2, 5.2, 21]))
    peg = box([-5, -5, 10], [5, 5, 30])
    joints = [{"id": "sits", "type": "rests", "a": "peg", "b": "block", "removable": True, "purpose": "It drops into the hole."}]
    out = run(tmp_path, {"block": (block, "part"), "peg": (peg, "part")}, joints, monkeypatch, ground=["block"])
    assert codes(out) == ["gravity_only"]
    steps = out["sequence"]["steps"]
    assert [s["objects"] for s in steps] == [["block"], ["peg"]]
    assert steps[1]["action"] == "drop" and steps[1]["direction"] == [0.0, 0.0, -1.0]


def test_a_tile_rocking_on_a_puzzle_seam_falls_back_flat():
    # A tile 50 mm long with a tab past the seam at x = 0, turning about the seam's top
    # edge: its far end and its centre of mass go up while the tab dips. Gravity puts it
    # back, so that turn is held by gravity only (rests), not free.
    from clay_py.mechanics_states import lifts_only
    from clay_py.mechanics_world import Move

    verts = box([-50, -30, 0], [0, 30, 5]).vertices.tolist() + box([0, -5, 1], [6, 5, 4]).vertices.tolist()
    verts = np.asarray(verts)
    rock = Move("ry", "rotate", np.array([0.0, 1.0, 0.0]), np.array([0.0, 0.0, 5.0]))
    assert not lifts_only(rock, verts)
    assert lifts_only(rock, verts, com=np.array([-25.0, 0.0, 2.5]))
    # The same turn of a tile whose weight sits past the seam tips it over: free.
    assert not lifts_only(rock, verts, com=np.array([10.0, 0.0, 2.5]))


# --- flex ------------------------------------------------------------------------


def test_cantilever_numbers_match_the_hand_calculation():
    n = flex.beam({"length": 20, "thickness": 2, "width": 6, "deflection": 1, "lead_angle": 30, "return_angle": 90, "repeat": False}, PLA["pla"])
    assert n["strain"] == pytest.approx(1.5 * 2 * 1 / 20**2)  # 0.0075
    p = 2750 * 6 * 2**3 * 1 / (4 * 20**3)  # 4.125 N
    assert n["force_n"] == pytest.approx(p, abs=0.01)
    t = np.tan(np.radians(30))
    assert n["push_n"] == pytest.approx(p * (0.35 + t) / (1 - 0.35 * t), abs=0.01)  # 4.79 N
    assert n["pull_n"] is None  # a 90° face can't be pulled over
    assert n["side_play_mm"] == pytest.approx(2 * 20**3 / (3 * 2750 * 2 * 6**3 / 12), abs=0.01)  # 0.054 mm
    assert n["limit"] == 0.02


def test_a_beam_bent_across_its_layers_gets_half_the_limit():
    across = flex.beam({"length": 20, "thickness": 2, "width": 6, "deflection": 1, "axis": [0, 0, 1], "repeat": True}, PLA["pla"], print_up=[0, 0, 1])
    along = flex.beam({"length": 20, "thickness": 2, "width": 6, "deflection": 1, "axis": [1, 0, 0], "repeat": True}, PLA["pla"], print_up=[0, 0, 1])
    assert (across["limit"], along["limit"]) == (0.005, 0.01)


def wedge(x_root, x_tip, z_low, z_high, y=3.0):
    """A hook's barb: flat on top at z_high, reaching from x_root to x_tip there, ramping back
    to nothing at z_low, so it pushes on and won't pull off."""
    pts = [[x, sy, z] for sy in (-y, y) for x, z in ((x_root, z_high), (x_tip, z_high), (x_root, z_low))]
    return trimesh.convex.convex_hull(np.array(pts, float))


def snap_box(tmp_path, monkeypatch, deflection, hooks=True):
    """A lid whose two arms reach down the base's ends, each hooked `deflection` mm under it;
    skirts along its long sides keep it from sliding off sideways. Printed on its side, so the
    arms bend in the layer plane."""
    base = box([-18, -10, 0], [18, 10, 10])
    arms = [box([-20, -3, -3], [-18, 3, 10]), box([18, -3, -3], [20, 3, 10]), box([-20, -12, 6], [20, -10, 13]), box([-20, 10, 6], [20, 12, 13])]
    if hooks:
        arms += [wedge(-18.01, -18 + deflection, -3, 0), wedge(18.01, 18 - deflection, -3, 0)]
    lid = join(box([-20, -10, 10], [20, 10, 13]), *arms)
    snap = {"body": "lid", "kind": "cantilever", "repeat": False}
    joints = [{"id": "lid_snap", "type": "snap", "a": "lid", "b": "base", "axis_w": [0, 0, -1], "flex": snap, "purpose": "Two arms snap under the base."}]
    bodies = {"base": (base, "part"), "lid": (lid, "part", {"print_up": [0, 1, 0]})}
    return run(tmp_path, bodies, joints, monkeypatch, ground=["base"], sequence=False)


def test_a_snap_whose_catches_engage_holds_the_lid_and_is_measured(tmp_path, monkeypatch):
    out = snap_box(tmp_path, monkeypatch, 0.5)
    assert {"joint_unverified", "snap_blocked", "free"}.isdisjoint(codes(out))
    assert out["groups"][0]["objects"] == ["base", "lid"]
    [e] = out["engagements"]
    assert e["ok"] and e["axis_from"] == "joint.axis"
    assert [c["deflection_mm"] for c in e["catches"]] == pytest.approx([0.5, 0.5], abs=0.03)
    assert all(c["return_deg"] > 76 for c in e["catches"])  # flat tops: they lock


def test_a_snap_arm_glued_to_the_lid_still_counts_its_catch(tmp_path, monkeypatch):
    base = box([-18, -10, 0], [18, 10, 10])
    lid = box([-20, -12, 10], [20, 12, 13])
    arms = join(
        box([-20, -3, -3], [-18, 3, 10]),
        box([18, -3, -3], [20, 3, 10]),
        box([-20, -12, 6], [20, -10, 10]),
        box([-20, 10, 6], [20, 12, 10]),
        box([-18, -3, -3], [-17, 3, 0]),
        box([17, -3, -3], [18, 3, 0]),
    )
    beam = {"body": "arms", "length": 20, "thickness": 2, "width": 6, "deflection": 1, "axis": [0, 0, -1], "bend": [1, 0, 0], "axis_w": [0, 0, -1], "bend_w": [1, 0, 0], "repeat": False}
    joints = [
        {"id": "arms_glue", "type": "glue", "a": "arms", "b": "lid", "purpose": "The clip frame is glued under the lid."},
        {"id": "lid_snap", "type": "snap", "a": "lid", "b": "base", "flex": beam, "purpose": "The clip's hooks snap under the base."},
    ]
    bodies = {"base": (base, "part"), "lid": (lid, "part"), "arms": (arms, "part")}
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["base"], sequence=False)
    assert "joint_unverified" not in codes(out)
    assert [c["ok"] for c in next(j for j in out["joints"] if j["id"] == "lid_snap")["checks"]] == [True]


def test_a_snap_without_a_catch_is_not_trusted(tmp_path, monkeypatch):
    out = snap_box(tmp_path, monkeypatch, 1.0, hooks=False)
    [issue] = [i for i in out["issues"] if i["code"] == "joint_unverified"]
    assert "lifts straight up (+Z)" in issue["message"]
    assert "free" in codes(out, "lid") and len(out["groups"]) == 2


def test_a_spring_on_a_peg_called_a_snap_is_caught(tmp_path, monkeypatch):
    """The birdhouse detent again: a separate spring strip whose root peg drops into a hole,
    declared a snap. Nothing clips it down, so it lifts out."""
    base = cut(box([-40, -20, 0], [40, 20, 10]), box([-32.2, -2.2, 2], [-27.8, 2.2, 11]))
    spring = join(box([-32, -3, 10], [28, 3, 12]), box([-32, -2, 2.2], [-28, 2, 10.5]))
    beam = {"body": "spring", "length": 8, "thickness": 1, "width": 4, "deflection": 0.3, "axis": [0, 0, -1], "bend": [1, 0, 0], "axis_w": [0, 0, -1], "bend_w": [1, 0, 0]}
    joints = [{"id": "root", "type": "snap", "a": "spring", "b": "base", "flex": beam, "purpose": "The root clips into the base."}]
    out = run(tmp_path, {"base": (base, "part"), "spring": (spring, "part")}, joints, monkeypatch, ground=["base"], sequence=False)
    assert {"joint_unverified", "free"} <= set(codes(out, "spring"))


def test_a_snap_bent_too_far_is_overstrained(tmp_path, monkeypatch):
    out = snap_box(tmp_path, monkeypatch, 2.0)  # 2 mm on a 13 mm arm 2 mm thick: about 3.5 %
    [issue] = [i for i in out["issues"] if i["code"] == "overstrained"]
    assert issue["severity"] == "error"
    assert [c["deflection_mm"] for c in out["engagements"][0]["catches"]] == pytest.approx([2.0, 2.0], abs=0.03)


# --- a tray held by a separate detent spring ---------------------------------------


def tray_and_spring(rooted):
    """The birdhouse in miniature: a tray slides out the front (-Y) over a slab; a separate
    spring blade lies in a channel in the slab, its root in a pocket at the back, and a bump
    near its tip clicks into a socket in the tray floor."""
    slab = cut(
        box([-50, -60, 0], [50, 60, 10]),
        box([-2.2, -45, 4], [2.2, 52, 11]),  # channel for the blade, open on top
        box([-6.2, 40, 4], [6.2, 52, 11]),  # pocket for the root
    )
    walls = [box([-45, -60, 10], [-40.3, 60, 30]), box([40.3, -60, 10], [45, 60, 30]), box([-45, 52, 10], [45, 57, 30])]
    lips = [box([-40.4, -60, 25.2], [-37, 52.1, 28]), box([37, -60, 25.2], [40.4, 52.1, 28])]  # hold the rim down
    frame = join(slab, *walls, *lips)
    # the bump ramps up 1.5 mm over 2 mm each way, so the tray pushes past it both ways
    bump = trimesh.convex.convex_hull(np.array([[x, y, z] for x in (-2, 2) for y, z in ((-32, 10), (-25, 10), (-30, 11.5), (-27, 11.5))], float))
    spring = join(box([-6, 40.2, 4], [6, 51.8, 10]), box([-2, -35, 4], [2, 40.2, 10]), bump)
    tray = cut(box([-40, -50, 10], [40, 51.7, 25]), box([-38, -48, 13], [38, 49.7, 26]), box([-3, -30.3, 9], [3, -26.7, 14]))
    snap = {
        "body": "spring",
        "length": 70,
        "thickness": 6,
        "width": 4,
        "deflection": 1.5,
        "axis": [0, -1, 0],
        "bend": [0, 0, -1],
        "axis_w": [0, -1, 0],
        "bend_w": [0, 0, -1],
        "repeat": True,
        "cycles": 1000,  # the tray comes out for cleaning, not every day
    }
    joints = [
        {"id": "click", "type": "detent", "a": "tray", "b": "spring", "flex": snap, "purpose": "A bump clicks into the tray."},
        {"id": "slide", "type": "slide", "a": "tray", "b": "frame", "axis_w": [0, -1, 0], "travel": [0, 100], "removable": True, "retained_by": "click", "purpose": "The tray slides out the front."},
    ]
    if rooted:
        joints.append({"id": "root", "type": "glue", "a": "spring", "b": "frame", "purpose": "The root is glued in its pocket."})
    return {"frame": (frame, "part"), "tray": (tray, "part"), "spring": (spring, "part")}, joints


def test_a_spring_held_only_at_its_root_is_caught_without_being_told(tmp_path, monkeypatch):
    bodies, joints = tray_and_spring(rooted=False)
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["frame"], workers=2)
    free = next(i for i in out["issues"] if i["code"] == "free")
    assert free["objects"] == ["spring"] and free["state"] == "tray removed"
    assert "lifts straight up (+Z)" in free["message"]
    assert {"unjoined", "flex_unrooted"} <= set(codes(out, "spring"))
    assert out["timings"]["workers"] == 2
    [click] = out["engagements"]
    assert max(c["deflection_mm"] for c in click["catches"]) == pytest.approx(1.5, abs=0.05)  # the bump's height


def test_the_same_spring_glued_at_its_root_passes(tmp_path, monkeypatch):
    bodies, joints = tray_and_spring(rooted=True)
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["frame"])
    assert [i for i in out["issues"] if i["severity"] == "error"] == []
    assert ["frame", "spring"] in [g["objects"] for g in out["groups"]]
    slide = next(j for j in out["joints"] if j["id"] == "slide")
    assert {"name": "retained", "ok": True, "detail": "held by click (spring stops it)"} in slide["checks"]
    assert next(c for c in slide["checks"] if c["name"] == "sweep")["ok"]
    tray = out["sequence"]["steps"][-1]
    assert tray["objects"] == ["tray"] and tray["action"] == "slide" and tray["direction"] == [0.0, 1.0, 0.0]


def test_a_spring_printed_in_one_piece_with_the_frame_is_rooted(tmp_path, monkeypatch):
    bodies, joints = tray_and_spring(rooted=False)
    frame = join(bodies["frame"][0], bodies.pop("spring")[0])
    bodies["frame"] = (frame, "part")
    joints[0] = {**joints[0], "b": "frame", "flex": {**joints[0]["flex"], "body": "frame"}}
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["frame"])
    assert "flex_unrooted" not in codes(out)


def test_a_snap_latch_that_retains_a_slide_still_lets_the_slide_be_checked(tmp_path, monkeypatch):
    # The prove-out feeder: a latch tongue printed with the frame, as a snap the tray's slide
    # names in retained_by. A snap joins its two pieces into one group, which left the tray
    # glued to the frame: its slide was never swept and nothing it did was checked.
    bodies, joints = tray_and_spring(rooted=False)
    frame = join(bodies["frame"][0], bodies.pop("spring")[0])
    bodies["frame"] = (frame, "part")
    joints[0] = {**joints[0], "type": "snap", "b": "frame", "flex": {**joints[0]["flex"], "body": "frame"}}
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["frame"])
    assert ["tray"] in [g["objects"] for g in out["groups"]], "the tray moves on its own, not stuck to the frame"
    slide = next(j for j in out["joints"] if j["id"] == "slide")
    assert next(c for c in slide["checks"] if c["name"] == "sweep")["ok"]
    assert {"name": "retained", "ok": True, "detail": "held by click (frame stops it)"} in slide["checks"]


def wide_tray(rib):
    """A short, wide tray between two side rails; with `rib`, a rib down the frame's middle
    runs in a slot in the tray that fits it."""
    frame = join(box([-60, -20, 0], [60, 20, 5]), box([-60, -20, 5], [-50.2, 20, 10]), box([50.2, -20, 5], [60, 20, 10]))
    tray = box([-50, -15, 5], [50, 15, 8])
    if rib:
        frame = join(frame, box([-2, -20, 5], [2, 20, 8]))
        tray = cut(tray, box([-2.2, -16, 4], [2.2, 16, 9]))
    joints = [{"id": "slide", "type": "slide", "a": "tray", "b": "frame", "axis_w": [0, -1, 0], "travel": [0, 10], "retained_by": "friction", "purpose": "The tray slides."}]
    return {"frame": (frame, "part"), "tray": (tray, "part")}, joints


def test_a_wide_short_slide_racks_and_a_centre_rib_guides_it(tmp_path, monkeypatch):
    for d in ("wide", "rib"):
        (tmp_path / d).mkdir()
    bodies, joints = wide_tray(rib=False)
    out = run(tmp_path / "wide", bodies, joints, monkeypatch, ground=["frame"], sequence=False)
    assert "jams" in codes(out, "tray")
    bodies, joints = wide_tray(rib=True)
    out = run(tmp_path / "rib", bodies, joints, monkeypatch, ground=["frame"], sequence=False)
    assert "jams" not in codes(out, "tray"), out["issues"]


# --- a hinge ----------------------------------------------------------------------


def test_a_hinge_turns_about_its_pin_and_nothing_else(tmp_path, monkeypatch):
    # The base holds a rod along X at z = 20 between two cheeks; the lid's knuckle rings it.
    rod = trimesh.creation.cylinder(radius=3, height=60, sections=48)
    rod.apply_transform(trimesh.transformations.rotation_matrix(np.pi / 2, [0, 1, 0]))
    rod.apply_translation([0, 0, 20])
    # The cheeks carry a bar the open lid leans on at 90° (it then stands at y -6..-2).
    cheeks = [box([-30, -4, 0], [-20.3, 4, 45]), box([20.3, -4, 0], [30, 4, 45])]
    stop = box([-30, -1.5, 27], [30, 4, 45])
    base = join(box([-30, -40, 0], [30, 0, 14]), *cheeks, rod, stop)
    ring = trimesh.creation.annulus(r_min=3.3, r_max=6, height=40, sections=48)
    ring.apply_transform(trimesh.transformations.rotation_matrix(np.pi / 2, [0, 1, 0]))
    ring.apply_translation([0, 0, 20])
    lid = join(ring, box([-20, -40, 14], [20, -3, 18]))
    joints = [
        {
            "id": "lid_hinge",
            "type": "hinge",
            "a": "lid",
            "b": "base",
            "axis_w": [-1, 0, 0],
            "origin_w": [0, 0, 20],
            "travel": [0, 90],
            "retained_by": "gravity",
            "purpose": "The lid swings up on the rod.",
        }
    ]
    out = run(tmp_path, {"base": (base, "part"), "lid": (lid, "part")}, joints, monkeypatch, ground=["base"], sequence=False)
    assert [i for i in out["issues"] if i["severity"] == "error"] == []
    assert rest(out, "lid")["free"] == ["-rx@lid_hinge"]  # -X opens it, about the rod
    hinge = out["joints"][0]
    assert hinge["status"] == "ok"
    assert next(c for c in hinge["checks"] if c["name"] == "sweep")["detail"] == "turns 90° clear"
    assert codes(out) == ["gravity_only"]  # opening lifts the lid, so gravity closes it


# --- a screwed bracket --------------------------------------------------------------


def screw(at):
    head = trimesh.creation.cylinder(radius=2.75, height=3, sections=24)
    head.apply_translation([0, 0, 1.5])
    shank = trimesh.creation.cylinder(radius=1.15, height=12, sections=24)
    shank.apply_translation([0, 0, -6])
    s = join(head, shank)
    s.apply_translation(at)
    return s


M3 = {"kind": "screw", "tool": {"name": "2.5 mm hex key", "d": 6.5, "length": 80}, "dims": {"head_h": 3}, "grips": ["base"]}


def bracket(bridge):
    holes = [trimesh.creation.cylinder(radius=1.25, height=12, sections=24) for _ in range(2)]
    for h, x in zip(holes, (-15, 15), strict=True):
        h.apply_translation([x, 0, 14])
    base = cut(box([-30, -15, 0], [30, 15, 20]), *holes)
    if bridge:  # a bridge over the left screw with a hole the screw fits through but the key doesn't
        hole = trimesh.creation.cylinder(radius=3.0, height=10, sections=24)
        hole.apply_translation([-15, 0, 52])
        base = join(base, cut(box([-30, -15, 50], [0, 15, 54]), hole), box([-30, -15, 20], [-26, 15, 54]))
    clear = [trimesh.creation.cylinder(radius=1.75, height=10, sections=24) for _ in range(2)]
    for h, x in zip(clear, (-15, 15), strict=True):
        h.apply_translation([x, 0, 22])
    plate = cut(box([-25, -10, 20], [25, 10, 24]), *clear)
    # One screw in its own frame (+Z out of the hole, under the head at 0), a copy at each hole.
    copies = [trimesh.transformations.translation_matrix([x, 0, 24]).ravel().tolist() for x in (-15, 15)]
    joints = [{"id": "fix", "type": "screw", "a": "plate", "b": "base", "hardware": ["screws"], "purpose": "Two M3 screws tap into the base."}]
    bodies = {"base": (base, "part"), "plate": (plate, "part"), "screws": (screw([0, 0, 0]), "hardware", {"item": M3, "copies": copies})}
    links = [{"a": "plate", "b": "base", "joint": "fix"}, {"a": "screws", "b": "base", "joint": None}]
    return bodies, joints, links


def test_a_screwed_bracket_is_fully_fixed_and_screws_go_in_last(tmp_path, monkeypatch):
    bodies, joints, links = bracket(bridge=False)
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["base"], links=links)
    assert codes(out) == []
    assert out["groups"] == [{"id": "g1", "objects": ["base", "plate", "screws"], "ground": True}]
    steps = out["sequence"]["steps"]
    assert [(s["objects"], s["action"]) for s in steps] == [(["base"], "place"), (["plate"], "place"), (["screws"], "screw")]
    assert steps[2]["direction"] == [0.0, 0.0, -1.0] and steps[2]["tool"] == "2.5 mm hex key"


def test_a_screw_the_key_cant_reach_is_reported(tmp_path, monkeypatch):
    bodies, joints, links = bracket(bridge=True)
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["base"], links=links)
    [issue] = [i for i in out["issues"] if i["code"] == "no_tool_access"]
    assert "2.5 mm hex key" in issue["message"] and "base" in issue["message"]


def test_screws_into_a_post_go_in_right_after_the_part_they_mount(tmp_path, monkeypatch):
    def holes(r, xs, z0, z1):
        out = []
        for x in xs:
            c = trimesh.creation.cylinder(radius=r, height=z1 - z0, sections=24)
            c.apply_translation([x, 0, (z0 + z1) / 2])
            out.append(c)
        return out

    post = cut(box([-30, -15, 0], [30, 15, 20]), *holes(1.25, (-22, -15, 15, 22), 8, 21))
    frame = cut(box([-25, -10, 20], [25, 10, 24]), *holes(1.75, (-15, 15), 19, 25), *holes(1.25, (-22, 22), 19, 25))
    # the cap's holes clear the mounting screws' heads and hex key, so nothing forces their order
    cap = cut(box([-25, -10, 24], [25, 10, 28]), *holes(3.6, (-15, 15), 23, 29), *holes(1.75, (-22, 22), 23, 29))
    at = lambda xs, z: [trimesh.transformations.translation_matrix([x, 0, z]).ravel().tolist() for x in xs]
    joints = [
        {"id": "mount", "type": "screw", "a": "frame", "b": "post", "hardware": ["post_screws"], "purpose": "Two screws hold the frame on the post."},
        {"id": "lid", "type": "screw", "a": "cap", "b": "frame", "hardware": ["cap_screws"], "purpose": "Two screws hold the cap on the frame."},
    ]
    bodies = {
        "post": (post, "context"),
        "frame": (frame, "part"),
        "cap": (cap, "part"),
        "post_screws": (screw([0, 0, 0]), "hardware", {"item": M3, "copies": at((-15, 15), 24)}),
        "cap_screws": (screw([0, 0, 0]), "hardware", {"item": M3, "copies": at((-22, 22), 28)}),
    }
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["post"])
    assert [s["objects"] for s in out["sequence"]["steps"]] == [["frame"], ["post_screws"], ["cap"], ["cap_screws"]]


# --- something that can't be assembled ----------------------------------------------


def test_a_part_sealed_inside_another_has_no_assembly_order(tmp_path, monkeypatch):
    shell = cut(box([-20, -20, 0], [20, 20, 30]), box([-10, -10, 5], [10, 10, 25]))
    cube = box([-6, -6, 5], [6, 6, 17])
    joints = [{"id": "inside", "type": "rests", "a": "cube", "b": "shell", "purpose": "It sits in the box."}]
    out = run(tmp_path, {"shell": (shell, "part"), "cube": (cube, "part")}, joints, monkeypatch, ground=["shell"])
    assert out["sequence"]["ok"] is False and out["sequence"]["steps"] == []
    [issue] = [i for i in out["issues"] if i["code"] == "no_sequence"]
    assert issue["message"].startswith("cube can't come out: shell is in the way going up")
    assert "can't be assembled" in out["summary"]


# --- a hinged lid with magnets glued into both sides --------------------------------


def test_a_hinged_lid_with_glued_magnets_assembles_magnets_lid_then_pin(tmp_path, monkeypatch):
    def magnet(x, z0):
        m = trimesh.creation.cylinder(radius=3, height=2, sections=24)
        m.apply_translation([x, 0, z0 + 1])
        return m

    def along_x(r, x0, x1, y=13.5, z=22):
        c = trimesh.creation.cylinder(radius=r, height=x1 - x0, sections=32)
        c.apply_transform(trimesh.transformations.rotation_matrix(np.pi / 2, [0, 1, 0]))
        c.apply_translation([(x0 + x1) / 2, y, z])
        return c

    pockets = [trimesh.creation.cylinder(radius=3.1, height=2.2, sections=24) for _ in range(2)]
    for p, x in zip(pockets, (-15, 15), strict=True):
        p.apply_translation([x, -4, 19])
    lid_pockets = [trimesh.creation.cylinder(radius=3.1, height=2.2, sections=24) for _ in range(2)]
    for p, x in zip(lid_pockets, (-15, 15), strict=True):
        p.apply_translation([x, -4, 21])
    # Two knuckles on the box; the bore opens at the left end only (blind at the right).
    knuckles = join(along_x(3.5, -25, -10), along_x(3.5, 10, 25), box([-25, 9, 14], [-10, 13.5, 22]), box([10, 9, 14], [25, 13.5, 22]))
    base = cut(join(box([-25, -10, 0], [25, 10, 20]), knuckles), *pockets, along_x(1.6, -26, 22))
    lid = cut(join(box([-25, -10, 20], [25, 9.5, 24]), box([-9.7, 9, 20], [9.7, 13.5, 24]), along_x(3.5, -9.7, 9.7)), *lid_pockets, along_x(1.6, -11, 11))
    pin = trimesh.creation.cylinder(radius=1.5, height=43.5, sections=32)  # its own frame, along Z
    at = trimesh.transformations.translation_matrix([-0.25, 13.5, 22]) @ trimesh.transformations.rotation_matrix(np.pi / 2, [0, 1, 0])
    bodies = {
        "base": (base, "part"),
        "lid": (lid, "part"),
        "pin": (pin, "hardware", {"item": {"kind": "pin"}, "copies": [at.ravel().tolist()]}),
        "base_magnets": (join(magnet(-15, 18), magnet(15, 18)).apply_translation([0, -4, 0]), "hardware", {"item": {"kind": "magnet"}}),
        "lid_magnets": (join(magnet(-15, 20), magnet(15, 20)).apply_translation([0, -4, 0]), "hardware", {"item": {"kind": "magnet"}}),
    }
    joints = [
        {"id": "pin_glue", "type": "glue", "a": "pin", "b": "base", "purpose": "Glued at one end."},
        {"id": "bm", "type": "glue", "a": "base_magnets", "b": "base", "purpose": "Glued in."},
        {"id": "lm", "type": "glue", "a": "lid_magnets", "b": "lid", "purpose": "Glued in."},
        {"id": "close", "type": "magnet", "a": "lid", "b": "base", "hardware": ["base_magnets", "lid_magnets"], "purpose": "Magnets hold the lid."},
        {"id": "hinge", "type": "hinge", "a": "lid", "b": "base", "hardware": ["pin"], "axis_w": [-1, 0, 0], "origin_w": [0, 13.5, 22], "travel": [0, 90], "retained_by": "close", "purpose": "The lid swings up."},
    ]
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["base"])
    steps = out["sequence"]["steps"]
    # the magnets go into the box before the lid covers them, and the pin goes in from the open left end
    assert [s["objects"] for s in steps] == [["base"], ["base_magnets"], ["lid", "lid_magnets"], ["pin"]]
    assert steps[1]["direction"] == [0.0, 0.0, -1.0]
    assert steps[2]["action"] == "hinge"
    assert steps[3]["direction"] == [1.0, 0.0, 0.0]


def magnet_lid(tmp_path, monkeypatch, lip, lift=0.0):
    """A flat lid on a box, a pair of magnets glued into each, facing across the seam."""

    def magnets(z0):
        out = []
        for x in (-15, 15):
            m = trimesh.creation.cylinder(radius=3, height=2, sections=24)
            m.apply_translation([x, 0, z0 + 1])
            out.append(m)
        return join(*out)

    base = cut(box([-25, -10, 0], [25, 10, 20]), *[box([x - 3.1, -3.1, 17.9], [x + 3.1, 3.1, 20.1]) for x in (-15, 15)])
    top = box([-25, -10, 20 + lift], [25, 10, 24 + lift])
    if lip:
        top = join(top, cut(box([-24.8, -9.8, 17 + lift], [24.8, 9.8, 20 + lift]), box([-23, -8, 16], [23, 8, 21 + lift])))
        base = cut(base, cut(box([-24.85, -9.85, 17], [24.85, 9.85, 21]), box([-22.9, -7.9, 16], [22.9, 7.9, 22])))
    lid = cut(top, *[box([x - 3.1, -3.1, 19.9 + lift], [x + 3.1, 3.1, 22.1 + lift]) for x in (-15, 15)])
    bodies = {
        "base": (base, "part"),
        "lid": (lid, "part"),
        "base_magnets": (magnets(18), "hardware", {"item": {"kind": "magnet", "grips": ["base"]}}),
        "lid_magnets": (magnets(20 + lift), "hardware", {"item": {"kind": "magnet", "grips": ["lid"]}}),
    }
    joints = [
        {"id": "bm", "type": "glue", "a": "base_magnets", "b": "base", "purpose": "Glued in."},
        {"id": "lm", "type": "glue", "a": "lid_magnets", "b": "lid", "purpose": "Glued in."},
        {"id": "close", "type": "magnet", "a": "lid", "b": "base", "hardware": ["base_magnets", "lid_magnets"], "purpose": "Magnets hold the lid on."},
    ]
    return run(tmp_path, bodies, joints, monkeypatch, ground=["base"], sequence=False)


def test_magnets_hold_a_lid_located_by_a_lip(tmp_path, monkeypatch):
    out = magnet_lid(tmp_path, monkeypatch, lip=True)
    assert "joint_unverified" not in codes(out)
    assert [c["ok"] for c in next(j for j in out["joints"] if j["id"] == "close")["checks"]] == [True, True]


def test_magnets_on_a_flat_lid_that_slides_off_are_not_trusted(tmp_path, monkeypatch):
    out = magnet_lid(tmp_path, monkeypatch, lip=False)
    [issue] = [i for i in out["issues"] if i["code"] == "joint_unverified"]
    assert "magnets barely resist a sideways push" in issue["message"]


def test_magnets_too_far_apart_are_not_trusted(tmp_path, monkeypatch):
    out = magnet_lid(tmp_path, monkeypatch, lip=True, lift=2.5)
    [issue] = [i for i in out["issues"] if i["code"] == "joint_unverified"]
    assert "from what they pull on" in issue["message"]


# --- a plunger on a compression spring ----------------------------------------------


def test_a_spring_pressed_past_its_solid_length_is_caught(tmp_path, monkeypatch):
    """A plunger in a bore rides on a 15 mm spring (solid at 4.8 mm). Pushed 8 mm in from
    12 mm, the spring would have to be 4 mm long."""
    base = cut(box([-10, -10, 0], [10, 10, 30]), box([-4, -4, 5], [4, 4, 31]))
    plunger = box([-3.8, -3.8, 17], [3.8, 3.8, 40])
    spring = trimesh.creation.cylinder(radius=3, height=12, sections=24)
    spring.apply_translation([0, 0, 6])  # its own frame: seated end at z = 0, body above
    seat = trimesh.transformations.translation_matrix([0, 0, 5]).ravel().tolist()
    values = {"od": 6, "wire": 0.6, "free_length": 15, "coils": 6, "solid_length": 4.8, "rate_n_mm": 1.0}
    bodies = {
        "base": (base, "part"),
        "plunger": (plunger, "part"),
        "spring": (spring, "hardware", {"item": {"kind": "spring", "values": values, "grips": ["base"]}, "copies": [seat]}),
    }
    joints = [
        {"id": "push", "type": "spring", "a": "plunger", "b": "base", "hardware": ["spring"], "axis_w": [0, 0, -1], "travel": [0, 8], "purpose": "The spring pushes the plunger back up."},
        {"id": "seat", "type": "glue", "a": "spring", "b": "base", "purpose": "The spring sits glued on the bore floor."},
    ]
    out = run(tmp_path, bodies, joints, monkeypatch, ground=["base"], sequence=False)
    [issue] = [i for i in out["issues"] if i["code"] == "spring_solid"]
    assert "4.0 mm" in issue["message"] and "4.8 mm" in issue["message"]
    numbers = next(j for j in out["joints"] if j["id"] == "push")["spring"]
    assert numbers["rest"]["past_solid"] is False


def test_an_arm_reaching_past_its_foot_tips_over(tmp_path, monkeypatch):
    foot = box([-5, -5, 0], [5, 5, 4])
    arm = box([-5, -5, 4], [120, 5, 14])
    joints = [{"id": "arm_glue", "type": "glue", "a": "arm", "b": "foot", "purpose": "The arm is glued on the foot."}]
    out = run(tmp_path, {"foot": (foot, "part"), "arm": (arm, "part")}, joints, monkeypatch, ground=["foot"], sequence=False)
    assert codes(out) == ["tips_over"]
