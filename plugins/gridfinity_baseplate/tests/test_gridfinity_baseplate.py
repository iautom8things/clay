"""gridfinity_baseplate: the drawer arithmetic, and GridFlock's tile plan for the worked example."""

import importlib.util
import os
import shutil

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PLUGIN = os.path.dirname(HERE)
spec = importlib.util.spec_from_file_location("baseplate_main", os.path.join(PLUGIN, "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)

DEFAULTS = {"clearance": 1, "magnets": 0, "style": "plain", "padding": "center", "spacers": "fill",
            "connectors": "puzzle", "puzzle_fit": 1, "drawer_height": 0}


def test_whole_cells_and_padding_for_the_412_by_297_drawer():
    plate, units, padding = main.grid([412, 297], 1)
    assert plate == [411, 296]
    assert units == [9, 7]
    assert padding == [33, 2]
    assert main.side_padding(padding, "center") == [1, 16.5, 1, 16.5]
    assert main.side_padding(padding, "corner") == [2, 33, 0, 0]


def test_padding_too_thin_for_a_strip_becomes_clearance():
    s = main.gridflock_settings({**DEFAULTS, "spacers": "separate"}, [411, 296], [244, 244], [33, 2])
    assert s["separate_edge_padding"] is True
    assert s["edge_adjust"] == [-1, 0, -1, 0]
    assert main.gridflock_settings(DEFAULTS, [411, 296], [244, 244], [33, 2])["edge_adjust"] == [0, 0, 0, 0]


def test_screws_style_drills_plate_and_tile_corners():
    s = main.gridflock_settings({**DEFAULTS, "style": "screws"}, [411, 296], [244, 244], [33, 2])
    assert s["vertical_screw_plate_corners"] and s["vertical_screw_segment_corners"]
    assert main.gridflock_settings({**DEFAULTS, "style": "magnets"}, [411, 296], [244, 244], [33, 2])["magnets"]


def test_parse_echo_reads_gridflock_plan():
    text = ("ECHO: clay_plan = [[[0, 0], [-113.25, -42.5], [184.5, 211], [0, 0, 1, 16.5], [4, 5], 0], "
            "[[1, 0], [92.25, -105.5], [226.5, 85], [0, 16.5, 1, 0], [5, 2], 2]], clay_height = 4.65\n")
    segments, height = main.parse_echo(text)
    assert height == 4.65
    assert segments[1] == {"col": 1, "row": 0, "centre": [92.25, -105.5], "size": [226.5, 85],
                           "padding": [0, 16.5, 1, 0], "cells": [5, 2], "number": 3}


def tile(col, row, centre, size, cells):
    return {"col": col, "row": row, "centre": centre, "size": size, "padding": [0, 0, 0, 0], "cells": cells, "number": 0}


def test_neighbours_need_a_shared_seam_a_cell_long():
    a = tile(0, 0, [0, 0], [84, 84], [2, 2])
    right = tile(1, 0, [84, 21], [84, 84], [2, 2])      # overlaps a by 63 mm along the seam
    corner = tile(1, 1, [84, 105], [84, 84], [2, 2])    # touches a only at a corner
    named = main.name_tiles([a, right, corner])
    pairs = {(x["id"], y["id"]) for x, y in main.neighbours(named)}
    assert pairs == {("baseplate_r1c1", "baseplate_r1c2"), ("baseplate_r1c2", "baseplate_r2c2")}


needs_openscad = pytest.mark.skipif(shutil.which("openscad") is None, reason="needs OpenSCAD")


def plan_for(printer_usable, tmp_path, **params):
    req = {"plugin": {"dir": PLUGIN}, "context": {"openscadpath": "", "openscad": shutil.which("openscad")},
           "work_dir": str(tmp_path)}
    plate, units, padding = main.grid([412, 297], 1)
    settings = main.gridflock_settings({**DEFAULTS, **params}, plate, [printer_usable, printer_usable], padding)
    segments, height = main.plan(req, settings)
    return main.name_tiles(segments), units, height


@needs_openscad
def test_the_worked_example_is_four_tiles_on_the_x1c(tmp_path):
    tiles, units, height = plan_for(244, tmp_path)
    assert height == pytest.approx(4.65)
    assert [t["id"] for t in tiles] == ["baseplate_r1c1", "baseplate_r2c1", "baseplate_r1c2", "baseplate_r2c2"]
    assert sum(t["cells"][0] * t["cells"][1] for t in tiles) == 63
    # Every tile, padding included, fits the X1C's usable bed with room for the 3.5 mm tabs.
    assert all(max(t["size"]) <= 244 - 3.5 for t in tiles)
    # The tiles cover the plate exactly: 411 x 296 mm.
    assert sum(t["size"][0] * t["size"][1] for t in tiles) == pytest.approx(411 * 296)
    assert len(main.neighbours(tiles)) == 5


@needs_openscad
def test_the_worked_example_is_nine_tiles_on_the_a1_mini(tmp_path):
    tiles, _, _ = plan_for(168, tmp_path)
    assert len(tiles) == 9
    assert all(max(t["size"]) <= 168 - 3.5 for t in tiles)
    assert sum(t["size"][0] * t["size"][1] for t in tiles) == pytest.approx(411 * 296)


@needs_openscad
def test_separate_spacers_make_strips_only_where_the_padding_is_wide(tmp_path):
    tiles, _, _ = plan_for(244, tmp_path, spacers="separate")
    strips = [t for t in tiles if t["spacer"]]
    assert strips and all(min(t["size"]) == pytest.approx(16.5) for t in strips)


@needs_openscad
def test_screw_holes_follow_gridflocks_rule(tmp_path):
    tiles, units, _ = plan_for(244, tmp_path, style="screws")
    holes = main.screw_holes(tiles, units)
    # Four plate corners one cell in, plus each tile's own corners one cell in that
    # aren't on the plate's outer edge.
    assert {(1, 1), (8, 1), (1, 6), (8, 6)} <= holes
    assert all(0 < x < units[0] and 0 < y < units[1] for x, y in holes)


def test_the_summary_names_the_padding_where_it_is():
    assert main.padding_text([1, 16.5, 1, 16.5]) == "16.5 mm padding left and right and 1 mm front and back"
    assert main.padding_text([2, 33, 0, 0]) == "33 mm padding on the right and 2 mm at the back"
    assert main.padding_text([0, 0, 0, 0]) == "no padding"
