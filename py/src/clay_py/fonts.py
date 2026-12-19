"""Image labels use the font shipped with the locked Matplotlib wheel."""

import os
from pathlib import Path

from matplotlib import get_data_path
from PIL import ImageFont


def font(size):
    if path := os.environ.get("CLAY_FONT"):
        return ImageFont.truetype(path, size)
    return ImageFont.truetype(
        str(Path(get_data_path()) / "fonts/ttf/DejaVuSans.ttf"), size
    )
