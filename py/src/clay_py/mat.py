"""The Clay mat: a printable page whose four ArUco markers turn one photo into a true-scale,
top-down image (docs/TRACING.md).

Page coordinates are millimetres from the page's top-left corner, x right and y down. The
layout lives here so the renderer and the tracer can't disagree about where anything is.
"""

from pathlib import Path

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageFont

from clay_py.fonts import font

PAPERS = {
    "letter": {"size": (215.9, 279.4), "ids": (0, 1, 2, 3)},
    "a4": {"size": (210.0, 297.0), "ids": (4, 5, 6, 7)},
}
CORNERS = ("top left", "top right", "bottom right", "bottom left")  # marker order, same as ids
MARKER_MM = 30.0
INSET_MM = 10.0  # from the page corner to the marker's outer corner
DICTIONARY = cv2.aruco.DICT_4X4_50
DPI = 300
SCALE_BAR_MM = 100.0
# From 50 cm with 2x zoom the page still fits the frame, and a thick tool traces about half as
# much too big as from the 28 cm that filling the frame at 1x takes. A tall tool's shadow can
# bridge a finger's width: a 45 mm tape measure 15-17 mm from a block traced as one outline with
# it in 2 of 10 photos (docs/TRACING.md, "Accuracy").
INSTRUCTIONS = (
    "Print at 100%. Lay tools flat inside the markers, clear of them.",
    "Keep them a finger's width apart, and tall tools their own height apart.",
    "Photograph from straight above with 2x zoom from about 50 cm, the whole page in the frame.",
)


def dictionary():
    return cv2.aruco.getPredefinedDictionary(DICTIONARY)


def paper_of(marker_id: int) -> str | None:
    return next((p for p, spec in PAPERS.items() if marker_id in spec["ids"]), None)


def page_size(paper: str) -> tuple[float, float]:
    return PAPERS[paper]["size"]


def markers(paper: str) -> dict[int, np.ndarray]:
    """Each marker's four corners in page mm, in the order the detector reports them
    (the marker's own top-left, top-right, bottom-right, bottom-left)."""
    w, h = page_size(paper)
    far_x, far_y = w - INSET_MM - MARKER_MM, h - INSET_MM - MARKER_MM
    origins = [(INSET_MM, INSET_MM), (far_x, INSET_MM), (far_x, far_y), (INSET_MM, far_y)]
    square = np.array([[0, 0], [1, 0], [1, 1], [0, 1]], dtype=float) * MARKER_MM
    return {i: square + o for i, o in zip(PAPERS[paper]["ids"], origins)}


def working_area(paper: str) -> tuple[float, float, float, float]:
    """The rectangle between the markers' inner edges, (x0, y0, x1, y1). Nothing is printed in it."""
    w, h = page_size(paper)
    edge = INSET_MM + MARKER_MM
    return (edge, edge, w - edge, h - edge)


def printed_boxes(paper: str) -> dict[str, tuple[float, float, float, float]]:
    """Boxes around everything printed besides the markers. Both sit in the strips between two
    markers, at least 5 mm (one marker cell) clear of them so detection keeps its white border."""
    w, h = page_size(paper)
    edge = INSET_MM + MARKER_MM + 5
    return {
        "text": (edge, 17.0, w - edge, 33.0),
        "scale bar": (w / 2 - SCALE_BAR_MM / 2 - 3, h - 36.0, w / 2 + SCALE_BAR_MM / 2 + 3, h - 14.0),
    }


def _font(size_px: int) -> ImageFont.FreeTypeFont:
    return font(size_px)


def render(paper: str, dpi: int = DPI) -> tuple[Image.Image, tuple[float, float]]:
    """The page as a greyscale image, plus its exact px/mm on each axis.

    Every edge is placed from its mm position and rounded to the nearest pixel, so nothing
    drifts by more than half a pixel (0.04 mm at 300 dpi)."""
    w_mm, h_mm = page_size(paper)
    w_px, h_px = round(w_mm / 25.4 * dpi), round(h_mm / 25.4 * dpi)
    sx, sy = w_px / w_mm, h_px / h_mm
    img = Image.new("L", (w_px, h_px), 255)
    draw = ImageDraw.Draw(img)

    def box(x0, y0, x1, y1, fill=0):
        draw.rectangle([round(x0 * sx), round(y0 * sy), round(x1 * sx) - 1, round(y1 * sy) - 1], fill=fill)

    cells = 6  # a 4x4 code inside a one-cell black border
    for marker_id, corners in markers(paper).items():
        bits = cv2.aruco.generateImageMarker(dictionary(), marker_id, cells, borderBits=1)
        (x0, y0), cell = corners[0], MARKER_MM / cells
        for r in range(cells):
            for c in range(cells):
                if bits[r, c] < 128:
                    box(x0 + c * cell, y0 + r * cell, x0 + (c + 1) * cell, y0 + (r + 1) * cell)

    # Scale bar: 100 mm long, 1.5 mm tall, ticks every 10 mm, labelled below.
    bar_top = printed_boxes(paper)["scale bar"][1] + 6
    x0, x1 = w_mm / 2 - SCALE_BAR_MM / 2, w_mm / 2 + SCALE_BAR_MM / 2
    box(x0, bar_top, x1, bar_top + 1.5)
    for i in range(11):
        at, tick = x0 + i * 10, 4.0 if i in (0, 5, 10) else 2.5
        box(max(x0, at - 0.2), bar_top - tick, min(x1, at + 0.2), bar_top)
    label = _font(round(2.6 * sy))
    draw.text((w_mm / 2 * sx, (bar_top + 3.5) * sy), f"{SCALE_BAR_MM:g} mm", font=label, fill=0, anchor="mt")

    _, text_top, _, text_bottom = printed_boxes(paper)["text"]
    font = _font(round(2.45 * sy))  # 7 pt, on 4.2 mm lines centred in the text's box
    for i, line in enumerate(INSTRUCTIONS):
        y = (text_top + text_bottom) / 2 + (i - (len(INSTRUCTIONS) - 1) / 2) * 4.2
        draw.text((w_mm / 2 * sx, y * sy), line, font=font, fill=0, anchor="mm")
    return img, (sx, sy)


def mat(out, paper: str = "letter") -> dict:
    out = Path(out)
    out.parent.mkdir(parents=True, exist_ok=True)
    img, (sx, sy) = render(paper)
    # dpi per axis, so the PDF's MediaBox is the paper size exactly and it prints at 100%.
    dpi = (sx * 25.4, sy * 25.4)
    img.convert("1", dither=Image.Dither.NONE).save(out, "PDF", dpi=dpi, title=f"Clay mat ({paper})")
    preview = out.with_suffix(".png")
    img.save(preview, dpi=dpi)
    return {"output": str(out), "paper": paper, "size_mm": list(page_size(paper)), "preview": str(preview)}
