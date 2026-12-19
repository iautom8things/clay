from pathlib import Path

import pytest
from clay_py import fonts, look, mat, trace, views
from matplotlib import get_data_path


def test_configured_font_is_shared_by_every_image_label(monkeypatch):
    path = str(Path(get_data_path()) / "fonts/ttf/DejaVuSans.ttf")
    monkeypatch.setenv("CLAY_FONT", path)
    for loader in (fonts.font, look.font, views._font, mat._font, trace._font):
        loaded = loader(23)
        assert loaded.path == path
        assert loaded.size == 23


def test_missing_configured_font_fails_instead_of_changing_layout(monkeypatch):
    monkeypatch.setenv("CLAY_FONT", "/missing/dejavu.ttf")
    with pytest.raises(OSError):
        fonts.font(23)


def test_default_font_is_the_locked_wheel_font(monkeypatch):
    monkeypatch.delenv("CLAY_FONT", raising=False)
    path = str(Path(get_data_path()) / "fonts/ttf/DejaVuSans.ttf")
    for loader in (fonts.font, look.font, views._font, mat._font, trace._font):
        loaded = loader(23)
        assert loaded.path == path
        assert loaded.getname() == ("DejaVu Sans", "Book")
