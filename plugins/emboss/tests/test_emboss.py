"""emboss: outlines from OpenSCAD and images, faces and cylinders found, one boolean."""

import importlib.util
import os
import shutil
import sys

import manifold3d as m3d
import numpy as np
import pytest
import trimesh
from PIL import Image, ImageDraw

HERE = os.path.dirname(__file__)
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("emboss_main", os.path.join(HERE, "..", "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)
import outline  # noqa: E402

OPENSCAD = shutil.which("openscad")
needs_openscad = pytest.mark.skipif(not OPENSCAD, reason="OpenSCAD isn't installed")


def square(cx=0, cy=0, s=10):
    return np.array([[cx - s, cy - s], [cx + s, cy - s], [cx + s, cy + s], [cx - s, cy + s]], float)


def test_parse_svg_flips_y_and_keeps_holes():
    svg = '<svg><path d="\nM 0,0 L 10,0 L 10,-10 z\nM 2,-2 L 4,-2 L 4,-4 z\n"/></svg>'
    cs = outline.parse_svg(svg)
    assert len(cs) == 2 and cs[0][2].tolist() == [10.0, 10.0]


def test_image_outline_traces_a_ring_with_its_hole():
    im = Image.new("L", (200, 200), 255)
    d = ImageDraw.Draw(im)
    d.ellipse((20, 20, 180, 180), fill=0)
    d.ellipse((70, 70, 130, 130), fill=255)
    path = os.path.join(os.environ.get("TMPDIR", "/tmp"), "emboss_ring.png")
    im.save(path)
    contours, _ = outline.image_outline(path, 20)
    cs = m3d.CrossSection(contours, m3d.FillRule.EvenOdd)
    ring = np.pi * (10 ** 2 - 3.75 ** 2)
    assert abs(cs.area() - ring) / ring < 0.05


@needs_openscad
def test_text_capitals_are_the_size_asked(tmp_path):
    contours, warns = outline.text_outline(OPENSCAD, str(tmp_path), "HELL", "Atkinson Hyperlegible:style=Bold", 8)
    lo, hi = outline.bounds(contours)
    assert abs((hi[1] - lo[1]) - 8) < 0.05 and warns == []


def box():
    return trimesh.creation.box((80, 50, 12), trimesh.transformations.translation_matrix((0, 0, 6)))


def test_planar_face_is_found_from_outside():
    s = main.Surface(box(), "front", [0, 0])
    pts, dirs, d = s.planar(np.array([[0.0, 0.0], [30.0, 4.0], [60.0, 0.0]]))
    assert np.allclose(pts[0], [0, -25, 6]) and np.allclose(pts[1], [30, -25, 10])
    assert np.isnan(d[2])  # off the face


def test_a_round_side_is_fitted_as_a_cylinder():
    mug = trimesh.creation.cylinder(radius=40, height=90, sections=180)
    s = main.Surface(mug, "left", [0, 0])
    cyl = s.fit_cylinder(30)
    assert cyl and abs(cyl["r"] - 40) < 0.2 and np.allclose(cyl["center"], [0, 0], atol=0.2)
    assert main.Surface(box(), "front", [0, 0]).fit_cylinder(30) is None


def test_emboss_adds_and_deboss_removes_the_letters_volume():
    mesh = box()
    s = main.Surface(mesh, "top", [0, 0])
    cs = m3d.CrossSection([square(s=5)], m3d.FillRule.EvenOdd)  # 10 x 10 mm
    body = main.to_manifold(mesh)
    raised, miss = main.shell(cs, s, -main.SINK, 1.0, False)
    sunk, _ = main.shell(cs, s, -0.6, main.OVER, False)
    assert miss == 0
    assert abs((body + raised).volume() - body.volume() - 100) < 0.01
    assert abs(body.volume() - (body - sunk).volume() - 60) < 0.01


def test_a_wrapped_shell_follows_the_cylinder():
    mug = trimesh.creation.cylinder(radius=40, height=90, sections=360)
    s = main.Surface(mug, "front", [0, 0])
    s.cylinder = s.fit_cylinder(40)
    cs = m3d.CrossSection([square(s=15)], m3d.FillRule.EvenOdd)
    shell, miss = main.shell(cs, s, 0.0, 1.0, True)
    v = np.asarray(shell.to_mesh().vert_properties)[:, :3]
    r = np.hypot(v[:, 0], v[:, 1])
    assert miss == 0 and r.min() > 39.9 and r.max() < 41.05


def test_facing_follows_the_print_rotation():
    down = np.array([0, 0, -1.0])
    assert main.facing(down, None) == "down"
    assert main.facing(down, [180, 0, 0]) == "up"
    assert main.facing(np.array([0, -1.0, 0]), [0, 0, 0]) == "sideways"


def test_thin_strokes_are_measured():
    thin = m3d.CrossSection([np.array([[0, 0], [20, 0], [20, 0.3], [0, 0.3]], float)], m3d.FillRule.EvenOdd)
    thick = m3d.CrossSection([square(s=5)], m3d.FillRule.EvenOdd)
    assert main.stroke_share(thin) > 0.9 and main.stroke_share(thick) < 0.05


def test_a_round_side_is_centred_on_the_body_not_the_box():
    body = trimesh.creation.cylinder(radius=40, height=90, sections=180)
    handle = trimesh.creation.box((12, 30, 60), trimesh.transformations.translation_matrix((0, 52, 0)))
    mug = trimesh.boolean.union([body, handle], engine="manifold")
    s = main.Surface(mug, "left", [0, 0])
    s.cylinder = s.fit_cylinder(20)
    pts, _, _ = s.points(np.zeros((1, 2)))
    assert np.allclose(pts[0][:2], [-40, 0], atol=0.2)  # the leftmost point, not toward the handle


def test_the_wall_behind_a_face_is_measured_for_a_deboss():
    outer = trimesh.creation.box((40, 30, 20))
    cup = trimesh.Trimesh(*_hollow(outer, 1.0))
    s = main.Surface(cup, "front", [0, 0])
    assert s.wall(20, 8) == pytest.approx(1.0, abs=0.01)
    assert main.Surface(box(), "front", [0, 0]).wall(20, 8) == pytest.approx(50, abs=0.01)


def _hollow(mesh, wall):
    lo, hi = mesh.bounds
    inner = m3d.Manifold.cube(tuple(hi - lo - 2 * wall), True).translate(tuple((lo + hi) / 2))
    solid = m3d.Manifold.cube(tuple(hi - lo), True).translate(tuple((lo + hi) / 2))
    out = (solid - inner).to_mesh()
    return np.asarray(out.vert_properties)[:, :3], np.asarray(out.tri_verts)
