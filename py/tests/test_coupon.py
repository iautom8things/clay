"""Reading the fit coupon from a photo on the Clay mat (clay_py.coupon).

The photos are clay_py.synth_coupon renders of the printed STLs: perspective, soft light and
shadows, blur, noise and JPEG, at 3 MP to keep the suite quick. The study numbers are in
docs/TRACING.md, "Reading the fit coupon".
"""

import json
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

from clay_py import coupon, synth_coupon
from clay_py.events import UserError

SENSOR = (1512, 2016)
FIXTURE = Path(__file__).resolve().parents[2] / "test" / "fixtures" / "fit_coupon" / "peg-in-010.jpg"


def _photo(tmp_path, seed, **kw):
    kw.setdefault("tilt", 6.0)
    return synth_coupon.photo(tmp_path / f"coupon-{seed}.jpg", seed, sensor=SENSOR, **kw)["photo"]


def test_the_layout_is_the_printed_coupons():
    mesh = synth_coupon._mesh("holes")
    assert mesh.bounds[1, :2] == pytest.approx([coupon.LENGTH, coupon.DEPTH], abs=1e-6)
    bottom = mesh.vertices[np.abs(mesh.vertices[:, 2]) < 1e-6][:, :2]
    for i, gap in enumerate(coupon.GAPS):
        rim = bottom[np.linalg.norm(bottom - [coupon.hole_x(i), coupon.HOLE_Y], axis=1) < coupon.NOMINAL / 2 + 0.6]
        assert len(rim) >= 90, coupon.LABELS[i]
        assert rim.mean(axis=0) == pytest.approx([coupon.hole_x(i), coupon.HOLE_Y], abs=0.01)
        assert np.linalg.norm(rim - rim.mean(axis=0), axis=1).mean() == pytest.approx(coupon.NOMINAL / 2 + gap, abs=0.01)


@pytest.mark.parametrize(
    "seed, colour, slide, press",
    [
        (21, "orange", 0.10, None),
        (22, "black", 0.0, None),  # the end hole: the outline says which end it is
        (23, "grey", 0.40, 0.25),
        (24, "blue", 0.15, 0.10),  # neighbours, their handles splayed
    ],
)
def test_the_pegs_holes_are_read(tmp_path, seed, colour, slide, press):
    turns = [-80, -100] if press is not None and abs(slide - press) < 0.06 else None
    read = coupon.read(_photo(tmp_path, seed, slide=slide, press=press, colour=colour, turns=turns))
    assert (read["slip"], read["press"]) == (slide, press)
    assert [h["covered"] for h in read["holes"]] == [g in (slide, press) for g in coupon.GAPS]


def test_a_photo_without_the_mat_is_refused():
    holes = Path(synth_coupon.GALLERY) / "holes.png"
    with pytest.raises(UserError, match="No Clay mat markers found"):
        coupon.read(holes)


def test_a_coupon_without_a_peg_is_refused(tmp_path):
    with pytest.raises(UserError, match="Clay found no peg"):
        coupon.read(_photo(tmp_path, 25, slide=None, colour="red"))


def test_a_handle_lying_along_the_row_is_refused(tmp_path):
    # The handle over the next two holes hides them as well as the peg's own.
    with pytest.raises(UserError, match="Clay found 3 holes covered"):
        coupon.read(_photo(tmp_path, 26, slide=0.15, colour="green", turns=[0]))


@pytest.mark.parametrize("seed, slide, turn, holes", [(27, 0.30, 0, ".30 and .40"), (28, 0.05, 180, "0 and .05")])
def test_a_handle_along_the_row_over_the_end_hole_is_not_a_second_peg(tmp_path, seed, slide, turn, holes):
    # Two holes covered, as a slide and a press would be, but no handle off the front edge from either.
    with pytest.raises(UserError, match=f"can't see a handle pointing off the front edge from the {holes} holes"):
        coupon.read(_photo(tmp_path, seed, slide=slide, colour="orange", turns=[turn]))


def test_a_peg_in_another_colour_is_refused_for_it(tmp_path):
    with pytest.raises(UserError, match="isn't the coupon's colour"):
        coupon.read(_photo(tmp_path, 29, slide=0.20, colour="orange", peg_colour="black"))


def test_the_mats_printing_is_not_a_handle():
    # Dark ink by the front edge, such as the mat's printed text, has a black coupon's colour.
    black = np.array([25.0, 0.0, 0.0], np.float32)
    k = coupon.K
    lab = np.tile(black, (60 * k, 80 * k, 1))
    traceable = np.ones(lab.shape[:2], bool)
    page = coupon.Page(lab, None, None, "letter", None, traceable)
    at = coupon.Placement(np.array([10.0, 30.0]), np.array([1.0, 0.0]), np.array([0.0, 1.0]), black, coupon.PLATE_DE, 1.0)
    assert coupon.handle(page, at, 0) == 1.0
    traceable[: 30 * k] = False  # printed, all the way from the front edge
    assert coupon.handle(page, at, 0) == 0.0


def _cli(image) -> dict:
    run = subprocess.run(
        [sys.executable, "-c", "from clay_py import main; main()", "fit-coupon", "--image", str(image)],
        capture_output=True,
        text=True,
        timeout=300,
        check=False,
    )
    lines = [json.loads(line) for line in run.stdout.splitlines()]
    assert run.returncode == 0 and lines[-1]["event"] == "done", run.stderr[-2000:]
    return lines[-1]


def test_the_cli_speaks_json_lines():
    done = _cli(FIXTURE)
    assert done["slip"] == 0.1 and done["press"] is None and done["paper"] == "letter"
    assert [h["label"] for h in done["holes"] if h["covered"]] == [".10"]


def test_the_cli_answers_a_photo_it_cant_read_with_how_to_retake_it():
    # A refusal is the reading, not the tool failing: Clay shows it to the user as it is.
    done = _cli(Path(synth_coupon.GALLERY) / "holes.png")
    assert done["refused"].startswith("No Clay mat markers found") and "slip" not in done
