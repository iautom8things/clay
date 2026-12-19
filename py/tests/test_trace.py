"""The Clay mat prints at true size, and photos of tools on it trace to within half a millimetre.

The photos are synthetic (clay_py.synth): library tools laid on the rendered mat, with shadows,
uneven light and a tilted phone camera, so the true outlines are known exactly.
"""

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

import cv2
import numpy as np
import pytest
from shapely import affinity
from shapely.geometry import Polygon, box
from shapely.ops import unary_union

from clay_py import mat, synth, trace
from clay_py.events import UserError

needs_openscad = pytest.mark.skipif(shutil.which("openscad") is None, reason="the synthetic tools are rendered with openscad")
TOLERANCE_MM = 0.5


def _traced(truth, tmp_path, name="trace"):
    done = trace.trace(truth["photo"], tmp_path / name, "auto", 150.0)
    return done, json.loads(Path(done["outlines"]).read_text())


def _assert_within_tolerance(truth, outlines, skip=()):
    rows = synth.compare(truth, outlines)
    for r in rows:
        if r["name"] in skip:
            continue
        assert r["found"], r
        assert r["hausdorff_mm"] <= TOLERANCE_MM, r
        assert r["bbox_err_mm"] <= TOLERANCE_MM, r
        assert r["holes"][0] == r["holes"][1], r
    return rows


# --- the mat ---------------------------------------------------------------------


@pytest.mark.parametrize("paper", ["letter", "a4"])
def test_mat_prints_at_the_paper_size(tmp_path, paper):
    done = mat.mat(tmp_path / "mat.pdf", paper)
    w, h = done["size_mm"]
    media = re.search(rb"/MediaBox \[ ?0 0 ([\d.]+) ([\d.]+) ?\]", Path(done["output"]).read_bytes())
    assert [float(v) for v in media.groups()] == pytest.approx([w / 25.4 * 72, h / 25.4 * 72], abs=0.01)

    page = cv2.imread(done["preview"], cv2.IMREAD_GRAYSCALE)
    px_per_mm = np.array([page.shape[1] / w, page.shape[0] / h])
    corners, ids, _ = cv2.aruco.ArucoDetector(mat.dictionary()).detectMarkers(page)
    assert sorted(ids.ravel()) == list(mat.PAPERS[paper]["ids"])
    for c, i in zip(corners, ids.ravel()):
        # detected corners sit on pixel edges; the layout the tracer uses must agree to 0.1 mm
        assert ((c.reshape(4, 2) + 0.5) / px_per_mm).ravel() == pytest.approx(mat.markers(paper)[i].ravel(), abs=0.1)


@pytest.mark.parametrize("paper", ["letter", "a4"])
def test_everything_printed_is_where_the_tracer_masks_it(paper):
    page, (sx, sy) = mat.render(paper)
    ys, xs = np.nonzero(np.asarray(page) < 128)
    x, y = (xs + 0.5) / sx, (ys + 0.5) / sy
    inside = np.zeros(len(xs), bool)
    for corners in mat.markers(paper).values():
        (x0, y0), (x1, y1) = corners.min(axis=0), corners.max(axis=0)
        inside |= (x >= x0) & (x <= x1) & (y >= y0) & (y <= y1)
    for x0, y0, x1, y1 in mat.printed_boxes(paper).values():
        inside |= (x >= x0) & (x <= x1) & (y >= y0) & (y <= y1)
    assert inside.all()
    x0, y0, x1, y1 = mat.working_area(paper)
    assert not ((x > x0) & (x < x1) & (y > y0) & (y < y1)).any()


# --- tracing --------------------------------------------------------------------


@needs_openscad
@pytest.mark.parametrize("seed", [101, 102, 103, 104])
def test_photos_trace_to_half_a_millimetre(tmp_path, seed):
    truth = synth.photo(tmp_path / "photo.jpg", seed)
    done, outlines = _traced(truth, tmp_path)
    assert done["count"] == len(truth["objects"]) and done["paper"] == "letter"
    assert done["marker_rms_mm"] < 0.3
    _assert_within_tolerance(truth, outlines)

    ids = [o["id"] for o in outlines["objects"]]
    assert ids == [f"t{k + 1}" for k in range(len(ids))]
    for o in outlines["objects"]:
        outer = Polygon(o["points"])
        assert outer.exterior.is_ccw and all(not Polygon(h).exterior.is_ccw for h in o["holes"])
        whole = Polygon(o["points"], o["holes"])
        assert whole.centroid.coords[0] == pytest.approx((0, 0), abs=0.05)  # points are about the centroid
        assert whole.area == pytest.approx(o["area_mm2"], abs=0.5)
    assert cv2.imread(done["preview"]) is not None and cv2.imread(done["rectified"]) is not None


@needs_openscad
def test_pliers_keep_their_hole_and_small_holes_go():
    pliers, ruler = synth.outline(synth.KIT["pliers"]), synth.outline(synth.KIT["ruler"])
    assert len(pliers.interiors) == 1 and Polygon(pliers.interiors[0]).area > 150
    assert len(ruler.interiors) == 1 and Polygon(ruler.interiors[0]).area < 150  # the hanging hole


@needs_openscad
def test_the_camera_is_found_from_the_markers(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 105, tilt=18.0)
    photo, f35 = trace.read_photo(truth["photo"])
    fit = trace.fit_homography(trace.detect(photo), "letter")
    for focal in (f35, None):  # from EXIF, and worked out from the homography alone
        cam = trace.camera(np.linalg.inv(fit.H), photo.shape[1::-1], focal)
        assert cam["tilt_deg"] == pytest.approx(18.0, abs=1.5)
        assert cam["height_mm"] == pytest.approx(truth["camera"]["height_mm"], rel=0.08)
        assert list(cam["nadir"]) == pytest.approx(truth["camera"]["nadir"], abs=0.08 * truth["camera"]["height_mm"])


def test_a_mat_check_names_the_paper_and_refuses_a_photo_without_the_mat(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 105, tilt=10.0)
    done = trace.mat_check(truth["photo"])
    assert (done["paper"], done["markers"], done["missing"]) == ("letter", 4, None)
    assert done["marker_rms_mm"] < trace.RMS_WARN_MM

    blank = tmp_path / "blank.png"
    cv2.imwrite(str(blank), np.full((600, 800, 3), 255, np.uint8))
    with pytest.raises(UserError, match="No Clay mat markers found"):
        trace.mat_check(blank)


@needs_openscad
def test_an_a4_mat_is_recognised(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 106, paper="a4")
    done, outlines = _traced(truth, tmp_path)
    assert done["paper"] == outlines["paper"] == "a4"
    _assert_within_tolerance(truth, outlines)


@needs_openscad
def test_three_markers_are_enough(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 107, cover=(2,))
    done, outlines = _traced(truth, tmp_path)
    assert "The bottom right marker wasn't found; traced from the other three." in done["warnings"]
    _assert_within_tolerance(truth, outlines)


@needs_openscad
def test_two_markers_say_which_are_missing(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 108, cover=(0, 3))
    with pytest.raises(UserError, match=r"only 2 of the 4 .* the top left and bottom left ones are missing\. Retake"):
        trace.trace(truth["photo"], tmp_path / "trace", "auto", 150.0)


@needs_openscad
def test_an_object_touching_a_marker_is_traced_up_to_the_marker(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 109, touch=0, tools=["small hex keys", "pliers", "pencil"])
    done, outlines = _traced(truth, tmp_path)
    touching = [o for o in outlines["objects"] if o["touches_edge"]]
    assert len(touching) == 1
    assert any(w.startswith(f"{touching[0]['id']} touches the top left marker") for w in done["warnings"])
    _assert_within_tolerance(truth, outlines, skip={"small hex keys"})

    # What it traced is the tool less the masked marker (and whatever else it reached).
    w, h = mat.page_size("letter")
    m = trace.PRINT_MARGIN_MM
    printed = [box(*(c.min(axis=0) - m), *(c.max(axis=0) + m)) for c in mat.markers("letter").values()]
    printed += [box(x0 - m, y0 - m, x1 + m, y1 + m) for x0, y0, x1, y1 in mat.printed_boxes("letter").values()]
    visible = truth["objects"][0]["polygon"].difference(affinity.affine_transform(unary_union(printed), [1, 0, 0, -1, -w / 2, h / 2]))
    assert synth.hausdorff(synth.traced_polygon(touching[0]), visible) <= TOLERANCE_MM


@needs_openscad
def test_a_big_shadow_is_trimmed_with_a_warning(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 110, shadow="big", tools=["screwdriver", "hex keys", "pencil"])
    done, outlines = _traced(truth, tmp_path)
    rows = _assert_within_tolerance(truth, outlines)
    screwdriver = next(r["id"] for r in rows if r["name"] == "screwdriver")
    assert any(w.startswith(f"{screwdriver}: trimmed a shadow reaching") for w in done["warnings"])


def _disk(shape, centre, r):
    yy, xx = np.mgrid[: shape[0], : shape[1]]
    return (yy - centre[0]) ** 2 + (xx - centre[1]) ** 2 <= r**2


def test_a_bite_walled_by_guesses_is_filled_and_a_sharp_notch_kept():
    # A 30 x 150 mm bar at 10 px/mm with a 4 mm deep bite out of one edge: filled back when its
    # walls were guessed (the tool's edge lost in a shadow as dark as itself), left alone when
    # they were real edges.
    shape = (800, 1000)
    whole = np.zeros(shape, bool)
    whole[250:550, 150:850] = True
    bite = _disk(shape, (570, 500), 60) & whole
    me = whole & ~bite
    walls = _disk(shape, (570, 500), 63) & me  # the tool's rim along the bite
    filled, depth, _ = trace.fill_bites(me, walls)
    assert not (filled & ~whole).any()
    # The closing disk dips into an 11 mm wide mouth by 0.8 mm; the rest of the 4 mm is back.
    assert np.nonzero(bite & ~filled)[0].min() >= 550 - 10
    assert 25 <= depth <= 45  # px from the traced tool: most of the 40 px bite
    kept, depth, _ = trace.fill_bites(me, np.zeros(shape, bool))
    assert (kept == me).all() and depth == 0


def test_a_hole_is_real_only_where_it_shows_the_paper():
    shape = (400, 400)
    hole = _disk(shape, (200, 200), 60)
    lit, shaded = hole.astype(np.uint8), np.zeros(shape, np.uint8)
    assert trace.real_hole(hole, lit, walls_flat=0.0)  # a wrench's ring: lit paper, ringed by edges
    assert trace.real_hole(hole, shaded, walls_flat=0.1)  # a pliers' loop in its own shadow
    assert not trace.real_hole(hole, lit, walls_flat=1.0)  # a light grey tool's own face, walled by guesses
    assert not trace.real_hole(hole, 2 * lit, walls_flat=0.0)  # brighter than the paper: a highlight
    stripe = np.zeros((400, 700), bool)
    stripe[199:219, 20:620] = True  # 2 x 60 mm: a highlight along a glossy tool's rounded edge
    assert not trace.real_hole(stripe, stripe.astype(np.uint8), walls_flat=0.0)


def test_ids_read_top_to_bottom_then_left_to_right():
    def at(x0, y0, x1, y1):
        return trace.Traced(box(x0, y0, x1, y1), [])

    # a long tool on the left and a short one on the right that starts a millimetre higher share a row
    long, short, low, below = at(45, 44, 85, 204), at(120, 43, 150, 113), at(120, 130, 150, 200), at(40, 215, 160, 235)
    assert trace.reading_order([below, low, short, long]) == [long, short, low, below]


@needs_openscad
def test_the_cli_speaks_json_lines(tmp_path):
    truth = synth.photo(tmp_path / "photo.jpg", 101)
    run = subprocess.run(
        [sys.executable, "-c", "from clay_py import main; main()", "trace", "--image", truth["photo"], "--out-dir", str(tmp_path / "cli")],
        capture_output=True,
        text=True,
        timeout=600,
        check=False,
    )
    lines = [json.loads(line) for line in run.stdout.splitlines()]
    assert run.returncode == 0 and lines[-1]["event"] == "done", run.stderr[-2000:]
    done = lines[-1]
    assert {"outlines", "preview", "rectified", "paper", "count", "marker_rms_mm", "camera", "warnings"} <= done.keys()
    assert Path(done["outlines"]).is_file() and all(e["event"] == "progress" for e in lines[:-1])
    saved = json.loads(Path(done["outlines"]).read_text())
    assert saved["warnings"] == done["warnings"] and saved["marker_rms_mm"] == done["marker_rms_mm"]
    # The camera in the scene frame (page centre, +Y up), so parallax can be taken out per tool.
    w, h = mat.page_size("letter")
    nx, ny = truth["camera"]["nadir"]
    assert saved["camera"] == done["camera"]
    assert saved["camera"]["nadir"] == pytest.approx([nx - w / 2, h / 2 - ny], abs=0.08 * truth["camera"]["height_mm"])
    assert saved["camera"]["height_mm"] == pytest.approx(truth["camera"]["height_mm"], rel=0.08)
