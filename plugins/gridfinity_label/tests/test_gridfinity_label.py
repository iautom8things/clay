"""gridfinity_label: catalog icons, default text, and real labels with closed colour volumes."""

import importlib.util
import os

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
spec = importlib.util.spec_from_file_location("label_main", os.path.join(os.path.dirname(HERE), "main.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)

CATALOG = main.load_catalog(os.path.join(REPO, "priv", "hardware", "index.json"))


def label(**entry):
    return main.spec(entry, CATALOG)


def test_catalog_icons_become_gflabel_fragments():
    assert label(icons=["m3_nut"]) == {"icons": "{nut}", "text": "M3", "shown": "M3 nut"}
    assert label(icons=["m4_washer"])["icons"] == "{washer}"
    assert label(icons=["m3_insert"])["icons"] == "{threaded_insert}"
    assert label(icons=["magnet_6x3"]) == {"icons": "{magnet}", "text": "6×3", "shown": "6×3 magnet"}


def test_screws_draw_their_drive_and_head_at_the_length_in_the_text():
    shcs = label(text="M3x8", icons=["m3_shcs"])
    assert shcs["icons"] == "{head(hex)} {bolt(8, socket)}"
    assert shcs["text"] == "M3×8"
    assert label(icons=["m4_flat"], length=20)["icons"] == "{head(hex)} {bolt(20, countersunk)}"
    assert label(icons=["m5_button"])["text"] == "M5×20"
    assert label(icons=["wood6_flat"]) == {"icons": "{head(phillips)} {bolt(19.1, countersunk, tapping)}",
                                           "text": '#6×3/4"', "shown": '#6×3/4" flat wood screw'}


def test_tools_and_raw_fragments_pass_through():
    assert label(text="2.5 mm hex", icons=["hex_key"])["icons"] == "{head(hex)}"
    assert label(text="Bits", icons=["{head(torx)}"])["icons"] == "{head(torx)}"


def test_bad_icons_and_empty_labels_are_the_users_to_fix():
    import clay_plugin as cp

    with pytest.raises(cp.UserError, match="isn't a hardware catalog id"):
        label(icons=["m3_bolt"])
    with pytest.raises(cp.UserError, match="bearing"):
        label(icons=["bearing_608"])
    with pytest.raises(cp.UserError, match="needs text or icons"):
        label()


def test_lines_split_icons_from_words_only_when_asked():
    entry = label(text="M3x8", icons=["m3_shcs"])
    assert main.line(entry) == "{head(hex)} {bolt(8, socket)} M3×8"
    assert main.line(entry, split=True) == "{head(hex)} {bolt(8, socket)}\nM3×8"


@pytest.mark.parametrize("style", ["pred", "cullenect", "plain"])
def test_a_real_label_and_its_colour_volume_are_closed(style, tmp_path):
    body, sketch, texts = main.draw(style, [label(icons=["m3_nut"])], main.DEFAULT_WIDTH[style], 1)
    lift = -body.bounding_box().min.Z
    main.export(body, str(tmp_path / "label.stl"), lift)
    main.export(main.paint_volume(sketch), str(tmp_path / "text.stl"), lift)
    assert texts == ["{nut} M3"]
    assert main.open_edges(str(tmp_path / "label.stl")) == 0
    assert main.open_edges(str(tmp_path / "text.stl")) == 0


def test_a_wood_screw_label_falls_back_to_two_lines(tmp_path):
    _, _, texts = main.draw("pred", [label(icons=["wood6_flat"])], 1, 1)
    assert texts == ['{head(phillips)} {bolt(19.1, countersunk, tapping)}\n#6×3/4"']


def test_text_uses_bundled_open_sans_instead_of_system_arial():
    body, sketch = main.render("plain", ["M3×8"], 1, 1)
    assert sketch.area == pytest.approx(74.5209234341578, rel=1e-6)
    assert body.volume == pytest.approx(391.87492905239134, rel=1e-6)
