"""Heightmaps: the shipped textures and photos, as seamless float tiles in 0..1
(0 the surface, 1 full depth), and bilinear sampling with wrap-around."""

from __future__ import annotations

import json
import os
from dataclasses import dataclass

import numpy as np
from PIL import Image, ImageOps

HERE = os.path.dirname(os.path.abspath(__file__))
TEXTURES = os.path.join(HERE, "textures")


@dataclass
class Tile:
    """One seamless tile: `h[row, col]`, rows along v. `tile_mm` is the width the
    tile covers at scale 0; `aspect` is its height over its width."""

    name: str
    h: np.ndarray
    tile_mm: float
    aspect: float
    noun: str
    unit: str
    detail: float = 10.0  # the auto resolution is the tile width over this


def index() -> dict:
    with open(os.path.join(TEXTURES, "index.json")) as f:
        return json.load(f)


def load(pattern: str) -> Tile:
    meta = index()[pattern]
    path = os.path.join(TEXTURES, meta["file"])
    if not os.path.exists(path):
        # the heightmaps are a cache of make_textures.py (see its docstring)
        import make_textures

        make_textures.write_master(pattern)
    img = np.asarray(Image.open(path))
    h = img.astype(np.float32) / 65535.0
    return Tile(pattern, h, float(meta["tile_mm"]), float(meta["aspect"]), meta["noun"],
                meta["unit"], float(meta["detail"]))


def from_photo(path: str, size: int = 1024) -> Tile:
    """A photo as a tile: grayscale, contrast stretched between its 1st and 99th
    percentiles, then mirrored into a 2 x 2 tile so every edge meets its own
    reflection and the tile is seamless. Light is raised."""
    with Image.open(path) as im:
        im = ImageOps.exif_transpose(im).convert("L")
        w, h = im.size
        s = size / max(w, h)
        im = im.resize((max(8, round(w * s / 2)), max(8, round(h * s / 2))), Image.LANCZOS)
        g = np.asarray(im, dtype=np.float32)
    lo, hi = np.percentile(g, 1), np.percentile(g, 99)
    g = np.clip((g - lo) / max(hi - lo, 1e-6), 0, 1)
    tile = np.vstack([np.hstack([g, g[:, ::-1]]), np.hstack([g[::-1], g[::-1, ::-1]])])
    rows, cols = tile.shape
    # The photo's own proportions: one copy of the photo is half a tile each way.
    return Tile("image", tile, 0.0, rows / cols, "photo texture", "photo width", 120.0)


def blurred(h: np.ndarray, sigma_px: float) -> np.ndarray:
    """A periodic Gaussian blur (through the FFT, so it wraps like the tile).
    Sampling a tile with vertices coarser than its pixels would alias noisy
    textures; blurring to the vertex spacing first keeps the relief clean."""
    if sigma_px < 0.75:
        return h
    fy = np.fft.fftfreq(h.shape[0])
    fx = np.fft.rfftfreq(h.shape[1])
    gy, gx = np.meshgrid(fy, fx, indexing="ij")
    k = np.exp(-2 * (np.pi * sigma_px) ** 2 * (gx**2 + gy**2))
    return np.fft.irfft2(np.fft.rfft2(h) * k, s=h.shape).astype(np.float32)


def sample(h: np.ndarray, s: np.ndarray, t: np.ndarray) -> np.ndarray:
    """Bilinear sample at tile coordinates (s across, t down), both wrapping at 1."""
    rows, cols = h.shape
    x = (np.asarray(s) % 1.0) * cols - 0.5
    y = (np.asarray(t) % 1.0) * rows - 0.5
    x0, y0 = np.floor(x), np.floor(y)
    fx, fy = (x - x0).astype(np.float32), (y - y0).astype(np.float32)
    x0 = x0.astype(np.int64) % cols
    y0 = y0.astype(np.int64) % rows
    x1, y1 = (x0 + 1) % cols, (y0 + 1) % rows
    top = h[y0, x0] * (1 - fx) + h[y0, x1] * fx
    bottom = h[y1, x0] * (1 - fx) + h[y1, x1] * fx
    return top * (1 - fy) + bottom * fy
