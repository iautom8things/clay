"""2D outlines for emboss: text and SVG through OpenSCAD, logos from images.

Every shape comes back as a list of closed contours (N x 2 arrays, mm) filled
even-odd, centred on the origin, so a glyph's holes and a logo's cut-outs need
no bookkeeping.
"""

import os
import re
import subprocess

import numpy as np

FONT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fonts")
BUNDLED = {
    "Atkinson Hyperlegible:style=Bold": "AtkinsonHyperlegible-Bold.ttf",
    "Atkinson Hyperlegible:style=Regular": "AtkinsonHyperlegible-Regular.ttf",
}
OPENSCAD_FONTS = {"liberation sans", "liberation mono", "liberation serif"}  # shipped inside OpenSCAD
NUM = r"-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?"


class OutlineError(Exception):
    """A shape that can't be made: the message is for the user."""


def parse_svg(text):
    """Contours of an OpenSCAD SVG export (absolute M, L and z only), y up."""
    contours = []
    for d in re.findall(r'\sd="([^"]*)"', text):
        for sub in re.split(r"[Zz]", d):
            pts = re.findall(rf"({NUM})\s*,\s*({NUM})", sub)
            if len(pts) >= 3:
                a = np.array(pts, dtype=float)
                a[:, 1] *= -1
                contours.append(a)
    return contours


def bounds(contours):
    pts = np.concatenate(contours)
    return pts.min(0), pts.max(0)


def centred(contours):
    lo, hi = bounds(contours)
    c = (lo + hi) / 2
    return [k - c for k in contours]


def scaled(contours, factor):
    return [k * factor for k in contours]


def openscad_2d(openscad, scad, work_dir, name):
    """Runs OpenSCAD on a 2D scad and returns (contours, warnings)."""
    src = os.path.join(work_dir, f"{name}.scad")
    out = os.path.join(work_dir, f"{name}.svg")
    with open(src, "w") as f:
        f.write(scad)
    try:
        r = subprocess.run([openscad, "-o", out, src], capture_output=True, text=True, timeout=120)
    except FileNotFoundError as e:
        raise OutlineError("OpenSCAD isn't installed where Clay expects it.") from e
    if r.returncode != 0 or not os.path.isfile(out):
        last = (r.stderr.strip().splitlines() or ["no output"])[-1]
        raise OutlineError(f"OpenSCAD couldn't draw the outline: {last}")
    warnings = ["OpenSCAD: " + line.split(":", 1)[1].strip() for line in r.stderr.splitlines() if line.startswith("WARNING:")]
    with open(out) as f:
        contours = parse_svg(f.read())
    return contours, warnings


def scad_string(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def font_uses():
    return "".join(f"use <{os.path.join(FONT_DIR, f)}>\n" for f in BUNDLED.values())


def text_outline(openscad, work_dir, text, font, cap_height, spacing=1.0):
    """Text with capitals `cap_height` mm tall, lines stacked 1.5 caps apart, centred."""
    probe, warns = openscad_2d(
        openscad, f'{font_uses()}text("H", size=10, font={scad_string(font)}, $fn=48);\n', work_dir, "probe")
    if not probe:
        raise OutlineError(f"The font {font!r} drew nothing.")
    lo, hi = bounds(probe)
    size = 10 * cap_height / (hi[1] - lo[1])
    lines = text.split("\n")
    body = "".join(
        f'translate([0, {-k * 1.5 * cap_height:.4f}]) text({scad_string(line)}, size={size:.4f}, '
        f'font={scad_string(font)}, halign="center", spacing={spacing}, $fn=48);\n'
        for k, line in enumerate(lines) if line.strip()
    )
    if not body:
        raise OutlineError("The text is empty.")
    contours, more = openscad_2d(openscad, font_uses() + body, work_dir, "text")
    if not contours:
        raise OutlineError("The text drew nothing: does the font have these letters?")
    font_warn = [w for w in warns + more if "font" in w.lower()]
    if not font_known(font):
        font_warn.append(f"The font {font.split(':')[0]!r} isn't installed, so OpenSCAD used its default font.")
    return centred(contours), font_warn


def font_known(font):
    """Whether OpenSCAD will find the family: bundled, or installed (fontconfig).
    True when fontconfig can't be asked."""
    family = font.split(":")[0].strip().lower()
    if family in OPENSCAD_FONTS or any(b.split(":")[0].lower() == family for b in BUNDLED):
        return True
    try:
        r = subprocess.run(["fc-list", ":", "family"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return True
    names = {n.strip().lower() for line in r.stdout.splitlines() for n in line.split(",")}
    return r.returncode != 0 or family in names


def svg_outline(openscad, work_dir, path, height):
    contours, warns = openscad_2d(openscad, f"import({scad_string(path)}, center=true);\n", work_dir, "logo")
    if not contours:
        raise OutlineError("The SVG has no filled shapes OpenSCAD can read (strokes need converting to paths).")
    return fit_height(centred(contours), height), warns


def image_outline(path, height):
    """A logo from a PNG or JPEG: the dark shapes on a light background (or the opaque
    ones on a transparent background), traced and simplified."""
    import cv2
    from PIL import Image, ImageOps

    img = ImageOps.exif_transpose(Image.open(path))
    if img.mode in ("RGBA", "LA") or (img.mode == "P" and "transparency" in img.info):
        alpha = np.asarray(img.convert("RGBA"))[:, :, 3]
        mask = (alpha > 127).astype(np.uint8) * 255
        if mask.min() == 255:
            mask = None
    else:
        mask = None
    if mask is None:
        gray = np.asarray(img.convert("L"))
        _, mask = cv2.threshold(gray, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
    mask = np.pad(mask, 2)
    found, _ = cv2.findContours(mask, cv2.RETR_LIST, cv2.CHAIN_APPROX_NONE)
    side = max(mask.shape)
    contours = []
    for c in found:
        if cv2.contourArea(c) < (side * 0.004) ** 2:
            continue
        c = cv2.approxPolyDP(c, 0.6, True).reshape(-1, 2).astype(float)
        if len(c) >= 3:
            c[:, 1] *= -1
            contours.append(c)
    if not contours:
        raise OutlineError("The image has no clear dark shape on a light background to trace.")
    return fit_height(centred(contours), height), []


def fit_height(contours, height):
    lo, hi = bounds(contours)
    return scaled(contours, height / max(hi[1] - lo[1], 1e-9))
