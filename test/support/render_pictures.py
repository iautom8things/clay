"""Pictures for hosted thread tests, written as PNGs.

Usage: render_pictures.py <out dir> <count> render|noise

`render` draws 1000x750 check_assembly-like pictures (shaded parts, outlines
and labels) near the p90 size of Clay's: about 140 KB as PNG and 50 KB as
a 768-pixel JPEG. `noise` draws 768x576 random pixels, which stay
over 200 KB as JPEG.
"""

import random
import sys

from PIL import Image, ImageDraw


def render(seed):
    random.seed(seed)
    image = Image.new("RGB", (1000, 750))
    draw = ImageDraw.Draw(image)
    for y in range(750):
        draw.line((0, y, 999, y), fill=(200 + y * 50 // 750, 205 + y * 40 // 750, 215))
    for _ in range(50):
        x, y, r = random.randrange(1000), random.randrange(750), random.randrange(30, 140)
        color = [random.randrange(60, 200) for _ in range(3)]
        for k in range(r, 0, -2):
            shade = (r - k) * 50 // r
            draw.ellipse((x - k, y - k * 0.7, x + k, y + k * 0.7),
                         fill=tuple(min(255, c + shade) for c in color))
        draw.ellipse((x - r, y - r * 0.7, x + r, y + r * 0.7), outline=(20, 20, 20), width=2)
    for _ in range(40):
        draw.text((random.randrange(950), random.randrange(730)), f"issue {random.randrange(99)}",
                  fill=(10, 10, 10))
    return image


def noise(seed):
    random.seed(seed)
    return Image.frombytes("RGB", (768, 576), random.randbytes(768 * 576 * 3))


if __name__ == "__main__":
    out, count, kind = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    for n in range(count):
        {"render": render, "noise": noise}[kind](n).save(f"{out}/{n}.png")
