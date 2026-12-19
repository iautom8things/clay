"""Generates the texture plugin's heightmaps: seamless 1024 px 16-bit grayscale
PNGs in textures/, where 0 is the surface and 1 is full depth, plus
textures/index.json with each one's natural tile size, title and gallery
category, and for the app's Texture panel textures/thumbs/<name>.png (a lit
swatch of about 20 mm) and textures/preview/<name>.png (an 8-bit 512 px
heightmap the viewer's live preview samples).

    cd py && uv run python ../plugins/texture/make_textures.py [--sheet sheet.png] [--only name,...]

Every texture is procedural and Clay's own. Run it again after changing one;
the output is deterministic (fixed seeds), so unchanged textures don't move.
The 16-bit heightmaps are a cache (git ignores them, at about 1 MB each):
texture_tiles.load writes a missing one with write_master on first use. The
index, swatches and previews are committed, since the app serves them.
"""

from __future__ import annotations

import argparse
import json
import os

import numpy as np
from PIL import Image
from scipy.spatial import cKDTree

N = 1024
HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "textures")
SQ3 = float(np.sqrt(3))

# The Texture panel's gallery shows them in this order.
CATEGORIES = ["grip", "geometric", "patterns", "organic", "fabric", "natural", "molded"]


def grid(aspect=1.0):
    """Pixel centres as tile coordinates: u in [0, 1), v in [0, aspect)."""
    t = (np.arange(N) + 0.5) / N
    u, v = np.meshgrid(t, t * aspect)
    return u, v


def smoothstep(e0, e1, x):
    t = np.clip((x - e0) / (e1 - e0), 0, 1)
    return t * t * (3 - 2 * t)


def tri(x):
    """Triangle wave: 0 on the integers, 1 half way between."""
    f = x - np.floor(x)
    return 1 - np.abs(2 * f - 1)


def frac(x):
    return x - np.floor(x)


def noise(seed, cycles_u, cycles_v=None):
    """Seamless smooth noise, zero mean and unit spread: white noise low-passed
    in Fourier space, so it wraps by construction. `cycles` is roughly how many
    blobs fit across the tile."""
    cycles_v = cycles_u if cycles_v is None else cycles_v
    rng = np.random.default_rng(seed)
    f = np.fft.fftfreq(N) * N
    fu, fv = np.meshgrid(f, f)
    spec = np.fft.fft2(rng.standard_normal((N, N)))
    spec *= np.exp(-0.5 * ((fu / cycles_u) ** 2 + (fv / cycles_v) ** 2))
    n = np.real(np.fft.ifft2(spec))
    return (n - n.mean()) / (n.std() + 1e-12)


def ring_noise(seed, cycles, width):
    """Seamless band-pass noise: only wavelengths near 1/cycles of the tile, so
    its zero crossings make even, maze-like lines."""
    rng = np.random.default_rng(seed)
    f = np.fft.fftfreq(N) * N
    fu, fv = np.meshgrid(f, f)
    r = np.hypot(fu, fv)
    spec = np.fft.fft2(rng.standard_normal((N, N)))
    spec *= np.exp(-0.5 * ((r - cycles) / width) ** 2)
    n = np.real(np.fft.ifft2(spec))
    return (n - n.mean()) / (n.std() + 1e-12)


def fbm(seed, cycles, octaves=4, gain=0.5):
    """Sums of seamless noise, each octave twice as fine and `gain` as strong."""
    h = np.zeros((N, N))
    a = 1.0
    for k in range(octaves):
        h += a * noise(seed + k, cycles * 2**k)
        a *= gain
    return h


def points(seed, count, aspect=1.0, jitter=1.0):
    """Jittered grid points in the tile [0, 1) x [0, aspect)."""
    rng = np.random.default_rng(seed)
    side = int(np.ceil(np.sqrt(count)))
    gx, gy = np.meshgrid(np.arange(side), np.arange(side))
    base = np.column_stack([gx.ravel(), gy.ravel()]).astype(float)[:count]
    pts = (base + 0.5 + (rng.random(base.shape) - 0.5) * jitter) / side
    pts[:, 1] *= aspect
    return pts


def cells(seed, count, aspect=1.0, jitter=1.0, points_=None):
    """F1 and F2 distances to periodic feature points, in tile units, and the
    bisector distance to the nearest cell wall."""
    pts = points(seed, count, aspect, jitter) if points_ is None else np.asarray(points_, float)
    box = np.array([1.0, aspect])
    pts = np.mod(pts, box)
    u, v = grid(aspect)
    q = np.column_stack([u.ravel(), v.ravel()])
    tree = cKDTree(pts, boxsize=box)
    d, i = tree.query(q, k=2)
    p1, p2 = pts[i[:, 0]], pts[i[:, 1]]
    gap = p2 - p1
    gap -= np.round(gap / box) * box
    wall = (d[:, 1] ** 2 - d[:, 0] ** 2) / (2 * np.linalg.norm(gap, axis=1) + 1e-12)
    return d[:, 0].reshape(N, N), d[:, 1].reshape(N, N), wall.reshape(N, N)


def nearest(pts, k, aspect=1.0):
    """Distances (N, N, k) and indices of the k nearest periodic points."""
    box = np.array([1.0, aspect])
    pts = np.mod(np.asarray(pts, float), box)
    u, v = grid(aspect)
    d, i = cKDTree(pts, boxsize=box).query(np.column_stack([u.ravel(), v.ravel()]), k=k)
    return d.reshape(N, N, k), i.reshape(N, N, k)


def domes(pts, radii, aspect=1.0, k=6):
    """The highest of spherical caps of the given radii centred on the points."""
    d, i = nearest(pts, k, aspect)
    r = np.asarray(radii)[i]
    return np.sqrt(np.clip(r**2 - d**2, 0, None)).max(axis=2)


def norm01(h):
    lo, hi = np.percentile(h, 0.2), np.percentile(h, 99.8)
    return np.clip((h - lo) / (hi - lo + 1e-12), 0, 1)


def hex_lattice(u, v):
    """Offset from the nearest centre of a hex lattice with centres 1 apart
    across u (the tile is sqrt(3) tall), and the hex radius there (0 at the
    centre, 0.5 on a wall)."""
    walls = np.array([[1, 0], [0.5, SQ3 / 2], [0.5, -SQ3 / 2]])

    def radius(du, dv):
        return np.max(np.abs(du[..., None] * walls[:, 0] + dv[..., None] * walls[:, 1]), axis=-1)

    da, dva = u - np.round(u), v - np.round(v / SQ3) * SQ3
    ub, vb = u - 0.5, v - SQ3 / 2
    db, dvb = ub - np.round(ub), vb - np.round(vb / SQ3) * SQ3
    ra, rb = radius(da, dva), radius(db, dvb)
    a = ra <= rb
    return np.where(a, da, db), np.where(a, dva, dvb), np.minimum(ra, rb)


def hash01(*ids):
    """A repeatable pseudo-random 0..1 per integer cell id."""
    x = np.zeros_like(ids[0], dtype=np.uint64)
    for k, i in enumerate(ids):
        x ^= (np.asarray(i).astype(np.int64).astype(np.uint64) + np.uint64(0x9E3779B9 * (k + 1))) * np.uint64(0x85EBCA6B)
        x ^= x >> np.uint64(13)
        x *= np.uint64(0xC2B2AE35)
        x ^= x >> np.uint64(16)
    return (x % np.uint64(10007)).astype(float) / 10006.0


def weave(u, v, k, over):
    """Threads `k` per tile each way; `over(iu, iv)` says where the warp (along
    v) lies on top. Rounded threads, each dipping where it goes under."""
    iu, iv = np.floor(u * k).astype(int), np.floor(v * k).astype(int)
    fu, fv = u * k - iu, v * k - iv
    warp = over(iu, iv)
    across_u = np.sqrt(np.clip(np.sin(np.pi * fu), 0, 1))
    across_v = np.sqrt(np.clip(np.sin(np.pi * fv), 0, 1))
    along_v = 0.75 + 0.25 * np.sin(np.pi * fv)
    along_u = 0.75 + 0.25 * np.sin(np.pi * fu)
    return np.where(warp, across_u * along_v, across_v * along_u)


# --- grip ----------------------------------------------------------------------------


def knurl():
    """Diamond knurl: grooves along both diagonals leave truncated pyramids."""
    u, v = grid()
    h = np.minimum(tri(u + v), tri(u - v))
    return np.clip(h / 0.72, 0, 1)


def straight_knurl():
    """Straight knurl: sharp V ridges running along the tile, one per pitch."""
    u, _ = grid()
    return np.clip(tri(u) / 0.85, 0, 1)


def crosshatch():
    """Narrow diagonal grooves both ways cut into a flat face: flat diamonds."""
    u, v = grid()
    d = np.minimum(tri(u + v), tri(u - v)) / 2
    return smoothstep(0.03, 0.09, d)


def grip_dots():
    """Round grip studs on a hex lattice."""
    u, v = grid(SQ3)
    du, dv, _ = hex_lattice(u, v)
    r = np.hypot(du, dv) / 0.34
    return np.sqrt(np.clip(1 - r**2, 0, 1)) ** 0.6


def tread():
    """Tyre tread: rows of slanted blocks, alternating direction, with grooves."""
    u, v = grid()
    rows = 2
    row = np.floor(v * rows)
    fv = v * rows - row
    slant = np.where(row % 2 == 0, 1.0, -1.0)
    x = u * 3 + slant * fv * 0.6
    across = np.minimum(frac(x), 1 - frac(x)) / 3
    along = np.minimum(fv, 1 - fv) / rows
    return smoothstep(0.012, 0.03, np.minimum(across, along))


def ribs():
    """Rounded grip ribs with narrow valleys."""
    u, _ = grid()
    return np.sqrt(np.clip(np.sin(np.pi * frac(u)), 0, 1))


def rubber():
    """Soft rubber pads: rounded bumps of a few sizes, packed loosely."""
    pts = points(51, 64, jitter=0.8)
    radii = 0.045 + 0.03 * np.random.default_rng(52).random(len(pts))
    return norm01(domes(pts, radii))


# --- geometric -------------------------------------------------------------------------


def diamond():
    """Sharp square pyramids, one per tile."""
    u, v = grid()
    return np.minimum(tri(u), tri(v))


def hex_cells():
    """Hexagonal cells with bevelled edges and narrow grooves. Centres sit 1
    apart across u, so the tile is sqrt(3) tall and the lattice repeats exactly."""
    u, v = grid(SQ3)
    _, _, r = hex_lattice(u, v)
    return smoothstep(0.035, 0.16, 0.5 - r)


def hex_outline():
    """Raised hexagon outlines: a honeycomb of thin walls."""
    u, v = grid(SQ3)
    _, _, r = hex_lattice(u, v)
    return 1 - smoothstep(0.03, 0.07, 0.5 - r)


def grid_tiles():
    """Square tiles split by narrow grooves."""
    u, v = grid()
    d = np.minimum(np.minimum(frac(u), 1 - frac(u)), np.minimum(frac(v), 1 - frac(v)))
    return smoothstep(0.03, 0.08, d)


def dots():
    """Round domed dots on a square grid."""
    u, v = grid()
    r = np.hypot(frac(u) - 0.5, frac(v) - 0.5) / 0.3
    return np.sqrt(np.clip(1 - r**2, 0, 1))


def chevron():
    """Broad flat-topped chevrons pointing along the tile."""
    u, v = grid()
    y = v * 2 + tri(u)
    return smoothstep(0.08, 0.22, tri(y) / 2)


def triangles():
    """Triangular pyramids: three groove families at 60 degrees."""
    u, v = grid(SQ3)
    h = np.minimum(np.minimum(tri(2 * v / SQ3), tri(u + v / SQ3)), tri(-u + v / SQ3))
    return np.clip(h / 0.66, 0, 1)


def cubes():
    """Tumbling blocks: each hex split into three rhombi at three heights, so it
    reads as stacked cubes."""
    u, v = grid(SQ3)
    du, dv, r = hex_lattice(u, v)
    ang = np.degrees(np.arctan2(dv, du)) % 360
    face = np.select([(ang >= 90) & (ang < 210), (ang >= 210) & (ang < 330)], [1.0, 0.62], 0.3)
    # the three seams from the centre to every other corner
    seam = np.full(u.shape, np.inf)
    for a in (90, 210, 330):
        d = np.array([np.cos(np.radians(a)), np.sin(np.radians(a))])
        t = np.clip(du * d[0] + dv * d[1], 0, None)
        seam = np.minimum(seam, np.hypot(du - t * d[0], dv - t * d[1]))
    edge = np.minimum(seam, 0.5 - r)
    return face * smoothstep(0.012, 0.035, edge)


def circles():
    """Concentric rings, one target per tile."""
    u, v = grid()
    d = np.hypot(frac(u) - 0.5, frac(v) - 0.5)
    rings = 0.5 + 0.5 * np.cos(2 * np.pi * d * 4.5)
    return rings * smoothstep(0.5, 0.42, d)


def flutes():
    """Classic flutes: rounded concave channels side by side."""
    u, _ = grid()
    x = 2 * frac(u) - 1
    return 1 - np.sqrt(np.clip(1 - x**2, 0, 1)) * 0.95


def plus_signs():
    """Raised plus signs on a square grid."""
    u, v = grid()
    x, y = np.abs(frac(u) - 0.5), np.abs(frac(v) - 0.5)
    a, b = 0.09, 0.3
    d = np.minimum(np.maximum(x - a, y - b), np.maximum(x - b, y - a))
    return smoothstep(0.02, -0.02, d)


# --- patterns --------------------------------------------------------------------------


def brick():
    """Running bond: two courses per tile, bricks twice as long as tall,
    sunk mortar joints with a small bevel and a little face texture."""
    u, v = grid()
    row = np.floor(v * 2)
    x = u + 0.5 * (row % 2)
    fx = x - np.floor(x)
    fy = v * 2 - row
    d = np.minimum(np.minimum(fx, 1 - fx), 0.5 * np.minimum(fy, 1 - fy))
    face = smoothstep(0.022, 0.045, d)
    return np.clip(face * (0.92 + 0.08 * norm01(noise(31, 18))), 0, 1)


def herringbone():
    """Herringbone parquet: columns of planks slanting one way, then the other,
    each plank a little higher or lower than its neighbours."""
    u, v = grid()
    cols = 4
    c = np.floor(u * cols)
    fu = u * cols - c
    slant = np.where(c % 2 == 0, 1.0, -1.0)
    y = (v * cols + slant * fu) * 1.0
    plank = np.floor(y)
    fy = y - plank
    d = np.minimum(np.minimum(fu, 1 - fu), np.minimum(fy, 1 - fy) * 0.7)
    level = 0.85 + 0.15 * hash01(c, np.mod(plank, cols))
    return smoothstep(0.02, 0.06, d) * level


def scale_rows(rows, cols, ring=None):
    """Overlapping round scales in offset rows; each covers the row above it.
    Returns the distance from the visible scale's centre over its radius."""
    u, v = grid()
    best = np.full(u.shape, np.inf)
    r = 0.62 / cols
    for dr in (0, 1, 2):
        row = np.floor(v * rows) - dr + 1
        cy = row / rows
        shift = 0.5 * (np.mod(row, 2))
        for dc in (-1, 0, 1):
            cx = (np.floor(u * cols - shift) + dc + 0.5 + shift) / cols
            d = np.hypot(u - cx, v - cy) / r
            # lower rows lie on top: the first row that covers the point wins
            take = (d < 1) & ~np.isfinite(best)
            best = np.where(take, d, best)
    return np.where(np.isfinite(best), best, 1.0)


def scales():
    """Fish scales: each scale rises toward its rim, then drops to the next."""
    d = scale_rows(4, 4)
    return np.clip(d, 0, 1) ** 1.5 * smoothstep(1.0, 0.94, d)


def fans():
    """Art deco fans: scales filled with concentric arcs."""
    d = scale_rows(4, 3)
    return (0.5 + 0.5 * np.cos(2 * np.pi * d * 4)) * smoothstep(1.0, 0.95, d)


def waves():
    """Regular sine waves running across the tile."""
    u, v = grid()
    y = v * 3 + 0.25 * np.sin(2 * np.pi * u)
    return 0.5 + 0.5 * np.cos(2 * np.pi * y)


def zigzag():
    """Sharp zigzag ridges."""
    u, v = grid()
    return tri(v * 3 + tri(u * 2) * 0.6)


def stone_tiles():
    """Square setts: stone tiles of slightly different heights, gently domed,
    with deep joints."""
    u, v = grid()
    k = 3
    iu, iv = np.floor(u * k), np.floor(v * k)
    fu, fv = u * k - iu, v * k - iv
    d = np.minimum(np.minimum(fu, 1 - fu), np.minimum(fv, 1 - fv))
    dome = 1 - 0.25 * ((2 * fu - 1) ** 2 + (2 * fv - 1) ** 2) / 2
    level = 0.8 + 0.2 * hash01(np.mod(iu, k), np.mod(iv, k))
    return smoothstep(0.02, 0.09, d) * dome * level + 0.03 * noise(61, 24)


def lattice():
    """A diagonal trellis of raised bars."""
    u, v = grid()
    d = np.minimum(tri(u + v), tri(u - v)) / 2
    return 1 - smoothstep(0.035, 0.06, d)


# --- organic ---------------------------------------------------------------------------


def voronoi():
    """Irregular flat cells split by narrow grooves."""
    _, _, wall = cells(41, 16, jitter=0.9)
    return smoothstep(0.012, 0.035, wall)


def crystal():
    """Faceted crystal: every cell a pyramid rising from its walls."""
    _, _, wall = cells(71, 20, jitter=0.95)
    return norm01(np.sqrt(np.clip(wall, 0, None)))


def bubbles():
    """Packed bubbles of many sizes."""
    rng = np.random.default_rng(81)
    pts = rng.random((90, 2))
    radii = 0.025 + 0.06 * rng.random(90) ** 2
    return norm01(domes(pts, radii, k=8))


def labyrinth():
    """Labyrinth: even, winding ridges like a coral maze."""
    n = ring_noise(91, 6, 1.0)
    return 1 - smoothstep(0.0, 0.55, np.abs(n))


def bumps():
    """Smooth random bumps at a few scales."""
    return norm01(fbm(101, 4, octaves=3, gain=0.45))


def ripples():
    """Wind ripples: wavy parallel ridges that drift and merge."""
    u, v = grid()
    drift = 0.6 * noise(111, 2, 3) + 0.15 * noise(112, 6)
    return 0.5 + 0.5 * np.sin(2 * np.pi * (v * 7 + drift))


# --- fabric ----------------------------------------------------------------------------


def carbon():
    """2x2 twill weave: four tows each way, each passing over two and under two,
    stepping one tow per row."""
    u, v = grid()
    h = weave(u, v, 4, lambda iu, iv: ((iu + iv) % 4) < 2)
    fibre = 0.04 * np.where(((np.floor(u * 4) + np.floor(v * 4)) % 4) < 2, np.sin(2 * np.pi * 24 * u), np.sin(2 * np.pi * 24 * v))
    return norm01(h + fibre)


def plain_weave():
    """Plain weave: over one, under one."""
    u, v = grid()
    return norm01(weave(u, v, 4, lambda iu, iv: ((iu + iv) % 2) == 0))


def twill():
    """2/1 twill: diagonal ribs, each thread over two and under one."""
    u, v = grid()
    return norm01(weave(u, v, 6, lambda iu, iv: ((iu - iv) % 3) < 2))


def basket():
    """Basket weave: pairs of flat strips alternating direction."""
    u, v = grid()
    k = 2
    bu, bv = np.floor(u * k), np.floor(v * k)
    warp = ((bu + bv) % 2) == 0
    strands = 3
    x = np.where(warp, u, v) * k * strands
    across = np.sqrt(np.clip(np.sin(np.pi * frac(x)), 0, 1))
    along = np.where(warp, frac(v * k), frac(u * k))
    dip = 0.8 + 0.2 * np.sin(np.pi * along)
    return norm01(across * dip)


def knit():
    """Stocking stitch: columns of V-shaped loops."""
    u, v = grid()
    cols, rows = 4, 6
    fu, fv = frac(u * cols), frac(v * rows)
    h = np.zeros_like(u)
    for side in (-1, 1):
        x = (fu - 0.5 - side * 0.22) / 0.27
        y = (fv - 0.5) / 0.75
        c, s = np.cos(np.radians(30 * side)), np.sin(np.radians(30 * side))
        xr, yr = c * x - s * y, s * x + c * y
        h = np.maximum(h, np.sqrt(np.clip(1 - xr**2 - yr**2, 0, 1)))
    return norm01(h)


def chainmail():
    """European 4-in-1 mail: rings on two offset lattices."""
    u, v = grid()
    h = np.zeros_like(u)
    for ox, oy, lift in ((0.0, 0.0, 1.0), (0.5, 0.5, 0.85)):
        x, y = frac(u * 2 + ox) - 0.5, frac(v * 2 + oy) - 0.5
        t = np.abs(np.hypot(x, y) - 0.36) / 0.09
        h = np.maximum(h, lift * np.sqrt(np.clip(1 - t**2, 0, 1)))
    return h


# --- natural ---------------------------------------------------------------------------


def wood():
    """Grain: growth rings running along v, wobbling, with fine fibres."""
    u, v = grid()
    rings = 6
    wobble = 0.35 * noise(21, 2, 1) + 0.08 * noise(22, 6, 2)
    x = (u + wobble / rings) * rings
    f = x - np.floor(x)
    late = smoothstep(0.62, 0.8, f) * (1 - smoothstep(0.9, 1.0, f))
    fibre = noise(23, 90, 6)
    h = 1 - 0.75 * late + 0.12 * fibre
    return norm01(h)


def leather():
    """Pebbled grain: domed pebbles about 2 mm across (at the 10 mm tile) split
    by creases, with a few soft wrinkles running through."""
    f1, _, wall = cells(11, 22, jitter=0.95)
    pebble = np.sqrt(smoothstep(0.0, 0.035, wall))
    dome = 1 - 0.4 * smoothstep(0.0, 0.14, f1)
    wrinkle = 1 - smoothstep(0.0, 0.25, np.abs(noise(12, 2, 3)))
    fine = noise(13, 30)
    h = pebble * dome + 0.04 * fine - 0.25 * wrinkle
    return norm01(h)


def bark():
    """Bark: long plates split by deep, branching fissures."""
    n = noise(121, 7, 1.2) + 0.35 * noise(122, 16, 3)
    plates = smoothstep(0.0, 0.8, np.abs(n))
    return norm01(plates + 0.08 * noise(123, 60, 10))


def cobblestone():
    """Cobblestones: rounded stones of different sizes in sunk joints."""
    f1, _, wall = cells(131, 24, jitter=1.0)
    joint = smoothstep(0.0, 0.05, wall)
    dome = np.sqrt(np.clip(1 - (f1 / 0.16) ** 2, 0, 1))
    return norm01(joint * (0.55 + 0.45 * dome) + 0.03 * noise(132, 30))


def cracked():
    """Dried mud: flat plates split by thin, ragged cracks."""
    u, v = grid()
    _, _, wall = cells(141, 30, jitter=1.0)
    rag = wall + 0.006 * noise(142, 40)
    plate = 0.85 + 0.15 * norm01(noise(143, 12))
    return smoothstep(0.002, 0.01, rag) * plate


def stone():
    """Rough stone: ridged noise at several scales."""
    h = np.zeros((N, N))
    a = 1.0
    for k in range(4):
        h += a * (1 - np.abs(noise(151 + k, 3 * 2**k)))
        a *= 0.5
    return norm01(h)


# --- molded ----------------------------------------------------------------------------


def sand_matte():
    """Sand-blasted matte: fine even grain."""
    return norm01(noise(161, 110) + 0.5 * noise(162, 220))


def spark_erosion():
    """Spark-eroded (EDM) finish: overlapping small craters."""
    rng = np.random.default_rng(171)
    pts = rng.random((900, 2))
    radii = 0.012 + 0.012 * rng.random(900)
    d, i = nearest(pts, 4)
    r = radii[i]
    crater = np.clip(d / r, 0, 1) ** 2
    return norm01(crater.min(axis=2))


def stipple():
    """Fine stipple: tiny scattered dots."""
    rng = np.random.default_rng(181)
    pts = rng.random((700, 2))
    return norm01(domes(pts, np.full(700, 0.014), k=3))


def haircell():
    """Haircell: soft, irregular little bumps, like moulded plastic grain."""
    f1, _, wall = cells(191, 180, jitter=1.0)
    return norm01(np.sqrt(smoothstep(0.0, 0.02, wall)) + 0.15 * noise(192, 50))


def hammered():
    """Hammered metal: overlapping shallow dimples."""
    f1, _, _ = cells(201, 40, jitter=1.0)
    return norm01(f1**1.5)


def brushed():
    """Brushed finish: fine streaks running along the tile."""
    return norm01(noise(211, 260, 3) + 0.5 * noise(212, 120, 1.5))


def concrete():
    """Cast concrete: soft unevenness with small air pockets."""
    rng = np.random.default_rng(221)
    pts = rng.random((260, 2))
    radii = 0.006 + 0.012 * rng.random(260) ** 2
    pores = domes(pts, radii, k=3)
    return norm01(fbm(222, 6, octaves=4, gain=0.55) - 25 * pores)


# name: (generator, meta). `tile_mm` is the tile width at scale 0; `detail`: the auto
# resolution is tile_mm / detail (capped by the depth), fine enough to draw the
# texture's smallest feature; `depth` is the depth the panel suggests for it.
def m(title, category, tile_mm, detail, noun, unit="tile", aspect=1.0, depth=0.6):
    return {"title": title, "category": category, "tile_mm": tile_mm, "detail": detail, "aspect": float(aspect),
            "noun": noun, "unit": unit, "depth": depth}


TEXTURES = {
    # grip
    "knurl": (knurl, m("Diamond knurl", "grip", 3, 10, "knurl", "pitch")),
    "straight_knurl": (straight_knurl, m("Straight knurl", "grip", 2, 10, "straight knurl", "pitch", depth=0.5)),
    "crosshatch": (crosshatch, m("Crosshatch", "grip", 4, 24, "crosshatch", "pitch", depth=0.5)),
    "grip_dots": (grip_dots, m("Grip studs", "grip", 3, 14, "studded grip", "pitch", SQ3, 0.5)),
    "tread": (tread, m("Tread", "grip", 12, 40, "tread pattern", depth=0.8)),
    "ribs": (ribs, m("Ribs", "grip", 2.5, 12, "ribbed grip", "pitch", depth=0.5)),
    "rubber": (rubber, m("Rubber pads", "grip", 10, 40, "rubbery pad texture", depth=0.5)),
    # geometric
    "diamond": (diamond, m("Pyramids", "geometric", 4, 12, "diamond texture", "pitch")),
    "hex": (hex_cells, m("Hexagons", "geometric", 6, 24, "hex texture", "cell", SQ3)),
    "hex_outline": (hex_outline, m("Honeycomb", "geometric", 6, 40, "honeycomb", "cell", SQ3, 0.5)),
    "grid": (grid_tiles, m("Grid", "geometric", 5, 40, "grid texture", "cell", depth=0.5)),
    "dots": (dots, m("Dots", "geometric", 3, 14, "dot texture", "pitch", depth=0.4)),
    "chevron": (chevron, m("Chevron", "geometric", 8, 30, "chevron texture", depth=0.5)),
    "triangles": (triangles, m("Triangles", "geometric", 5, 14, "triangle texture", "pitch", SQ3)),
    "cubes": (cubes, m("Cubes", "geometric", 8, 40, "tumbling-block texture", "cell", SQ3, 0.5)),
    "circles": (circles, m("Circles", "geometric", 8, 40, "ring texture", depth=0.4)),
    "flutes": (flutes, m("Flutes", "geometric", 5, 16, "fluting", "pitch")),
    "plus": (plus_signs, m("Plus", "geometric", 5, 40, "plus-sign texture", "pitch", depth=0.4)),
    # patterns
    "brick": (brick, m("Brick", "patterns", 20, 40, "brick texture", "brick length")),
    "herringbone": (herringbone, m("Herringbone", "patterns", 20, 60, "herringbone", depth=0.5)),
    "scales": (scales, m("Scales", "patterns", 12, 40, "scale texture")),
    "fans": (fans, m("Fans", "patterns", 15, 60, "art deco fans", depth=0.5)),
    "waves": (waves, m("Waves", "patterns", 12, 30, "wave texture")),
    "zigzag": (zigzag, m("Zigzag", "patterns", 8, 30, "zigzag texture", depth=0.5)),
    "tiles": (stone_tiles, m("Stone tiles", "patterns", 24, 60, "stone tile texture")),
    "lattice": (lattice, m("Lattice", "patterns", 8, 40, "lattice", depth=0.5)),
    # organic
    "voronoi": (voronoi, m("Voronoi", "organic", 8, 24, "voronoi texture")),
    "crystal": (crystal, m("Crystal", "organic", 10, 24, "crystal texture")),
    "bubbles": (bubbles, m("Bubbles", "organic", 12, 40, "bubble texture")),
    "labyrinth": (labyrinth, m("Labyrinth", "organic", 15, 60, "labyrinth texture", depth=0.5)),
    "bumps": (bumps, m("Bumps", "organic", 15, 24, "bumpy texture")),
    "ripples": (ripples, m("Ripples", "organic", 20, 40, "ripple texture", depth=0.5)),
    # fabric
    "carbon": (carbon, m("Carbon twill", "fabric", 4, 12, "carbon weave", "weave repeat", depth=0.4)),
    "plain_weave": (plain_weave, m("Plain weave", "fabric", 4, 14, "woven texture", "weave repeat", depth=0.4)),
    "twill": (twill, m("Twill", "fabric", 4, 18, "twill", "weave repeat", depth=0.4)),
    "basket": (basket, m("Basket weave", "fabric", 10, 30, "basket weave", "weave repeat", depth=0.5)),
    "knit": (knit, m("Knit", "fabric", 8, 30, "knit texture", depth=0.5)),
    "chainmail": (chainmail, m("Chainmail", "fabric", 8, 40, "chainmail", depth=0.6)),
    # natural
    "wood": (wood, m("Wood grain", "natural", 30, 60, "wood grain", depth=0.4)),
    "leather": (leather, m("Leather", "natural", 10, 28, "leather grain", depth=0.4)),
    "bark": (bark, m("Bark", "natural", 30, 50, "bark texture", depth=0.8)),
    "cobblestone": (cobblestone, m("Cobblestone", "natural", 25, 50, "cobblestone texture", depth=0.8)),
    "cracked": (cracked, m("Dry mud", "natural", 30, 80, "cracked-mud texture", depth=0.4)),
    "stone": (stone, m("Rough stone", "natural", 20, 40, "rough stone texture", depth=0.6)),
    # molded
    "sand_matte": (sand_matte, m("Sand matte", "molded", 8, 60, "sand-matte finish", depth=0.25)),
    "spark_erosion": (spark_erosion, m("Spark erosion", "molded", 10, 70, "spark-eroded finish", depth=0.25)),
    "stipple": (stipple, m("Stipple", "molded", 10, 70, "stipple", depth=0.3)),
    "haircell": (haircell, m("Haircell", "molded", 10, 70, "haircell grain", depth=0.3)),
    "hammered": (hammered, m("Hammered", "molded", 15, 40, "hammered finish", depth=0.4)),
    "brushed": (brushed, m("Brushed", "molded", 10, 80, "brushed finish", depth=0.2)),
    "concrete": (concrete, m("Concrete", "molded", 20, 60, "concrete texture", depth=0.4)),
}


def seam_error(h):
    """The biggest step across the wrap (last column to first, last row to
    first) over the biggest step inside the tile: at most 1 when seamless."""
    wrap = max(np.abs(h[:, 0] - h[:, -1]).max(), np.abs(h[0, :] - h[-1, :]).max())
    inner = max(np.abs(np.diff(h, axis=1)).max(), np.abs(np.diff(h, axis=0)).max())
    return float(wrap / (inner + 1e-12))


def swatch(h, meta, size=192):
    """A lit swatch of about 20 mm of the texture (at least one tile, at most
    six across): light from the upper left over a warm grey, so it reads as
    relief rather than as a grey map."""
    across = int(np.clip(round(20 / meta["tile_mm"]), 1, 6))
    aspect = meta["aspect"]
    down = int(np.ceil(across / aspect)) + 1
    big = np.tile(h, (down, across))
    small = np.asarray(Image.fromarray((big * 65535).astype(np.uint16)).resize(
        (size, max(size, round(size * down * aspect / across))), Image.LANCZOS), float) / 65535
    small = small[:size, :size]
    gy, gx = np.gradient(small)
    slope = np.hypot(gx, gy)
    k = 1.1 / (np.percentile(slope, 97) + 1e-9)
    light = np.array([-0.55, -0.55, 0.63])
    n = np.dstack([-gx * k, -gy * k, np.ones_like(small)])
    n /= np.linalg.norm(n, axis=2, keepdims=True)
    shade = np.clip(n @ light, 0, 1) * 0.72 + 0.28 * (0.55 + 0.45 * small)
    base = np.array([231, 222, 208]) / 255
    rgb = np.clip(shade[..., None] * base * 1.08, 0, 1)
    return Image.fromarray((rgb * 255).astype(np.uint8), "RGB")


def write_master(name):
    """Writes textures/<name>.png and returns the heightmap. Atomic, so two runs
    asking for the same texture at once both read a whole file."""
    fn, _meta = TEXTURES[name]
    h = np.clip(fn(), 0, 1)
    path = os.path.join(OUT, f"{name}.png")
    tmp = f"{path}.{os.getpid()}.tmp"
    Image.fromarray(np.round(h * 65535).astype(np.uint16)).save(tmp, format="PNG", compress_level=1)
    os.replace(tmp, path)
    return h


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sheet", help="also write a contact sheet PNG of every texture tiled 2 x 2")
    ap.add_argument("--only", help="regenerate just these textures, comma separated (the index is rewritten)")
    a = ap.parse_args()
    only = set(a.only.split(",")) if a.only else None
    for d in ("", "thumbs", "preview"):
        os.makedirs(os.path.join(OUT, d), exist_ok=True)
    index, sheet = {}, []
    for order, (name, (_fn, meta)) in enumerate(TEXTURES.items()):
        index[name] = {**meta, "file": f"{name}.png", "order": order}
        if only and name not in only:
            continue
        h = write_master(name)
        swatch(h, meta).save(os.path.join(OUT, "thumbs", f"{name}.png"), optimize=True)
        rows = round(512 * meta["aspect"])
        prev = Image.fromarray((h * 255).round().astype(np.uint8)).resize((512, rows), Image.LANCZOS)
        prev.save(os.path.join(OUT, "preview", f"{name}.png"), optimize=True)
        sheet.append(np.asarray(swatch(h, meta, 256)))
        print(f"{name}: mean {h.mean():.2f}, wrap step / inner step {seam_error(h):.2f}")
    with open(os.path.join(OUT, "index.json"), "w") as f:
        json.dump(index, f, indent=1, sort_keys=True)
        f.write("\n")
    if a.sheet and sheet:
        cols = 8
        blank = np.zeros_like(sheet[0])
        sheet += [blank] * (-len(sheet) % cols)
        rows = [np.hstack(sheet[i : i + cols]) for i in range(0, len(sheet), cols)]
        Image.fromarray(np.vstack(rows)).save(a.sheet)


if __name__ == "__main__":
    main()
