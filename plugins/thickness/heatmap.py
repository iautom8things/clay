"""A per-face colour map of a mesh from a few directions, drawn without OpenSCAD.

OpenSCAD can't colour a mesh per face, so this splats dense surface samples
into a z-buffer per view (orthographic, far samples first so near ones win),
shades them by their normal, and lays the views out with matplotlib.
"""

import matplotlib

matplotlib.use("Agg")

import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402
import trimesh  # noqa: E402
from matplotlib.colors import LinearSegmentedColormap, Normalize  # noqa: E402

VIEWS = [
    ("Front left", -135, 30),
    ("Back right", 45, 30),
    ("Top", -90, 90),
    ("Bottom", -90, -90),
]
PIXELS = 480
SAMPLES = 3_000_000
BACKGROUND = (0.97, 0.97, 0.98)


def samples(area: float, span_mm: float, pixels: int) -> int:
    """Enough surface samples to cover every pixel of a view span_mm across."""
    per_mm2 = (pixels / max(span_mm, 1e-6)) ** 2
    return int(np.clip(area * per_mm2 * 3, 200_000, SAMPLES))


def camera(azimuth: float, elevation: float):
    """Right, up and forward unit vectors for a camera at that azimuth (-90 is the front, -Y)
    and elevation, looking at the middle."""
    a, e = np.radians(azimuth), np.radians(elevation)
    eye = np.array([np.cos(e) * np.cos(a), np.cos(e) * np.sin(a), np.sin(e)])
    forward = -eye
    up = np.array([0.0, 1.0, 0.0]) if abs(elevation) > 89 else np.array([0.0, 0.0, 1.0])
    right = np.cross(forward, up)
    right /= np.linalg.norm(right)
    return right, np.cross(right, forward), forward


def splat(points, normals, colors, view, pixels=PIXELS, pad=0.06):
    """One view: an RGB image, its depth buffer, and the projection (for markers)."""
    right, up, forward = camera(*view)
    u, v, depth = points @ right, points @ up, points @ forward
    lo_u, hi_u, lo_v, hi_v = u.min(), u.max(), v.min(), v.max()
    span = max(hi_u - lo_u, hi_v - lo_v) * (1 + 2 * pad) or 1.0
    scale = (pixels - 2) / span
    cu, cv = (lo_u + hi_u) / 2, (lo_v + hi_v) / 2

    def project(p):
        pu, pv = p @ right, p @ up
        return (pu - cu) * scale + pixels / 2, (cv - pv) * scale + pixels / 2, p @ forward

    x, y, _ = project(points)
    facing = -(normals @ forward)
    light = np.clip(0.35 + 0.65 * np.abs(facing), 0, 1)
    light = np.where(facing < 0, light * 0.55, light)  # inside faces seen through a hole are darker
    shaded = colors * light[:, None]

    img = np.empty((pixels, pixels, 3))
    img[:] = BACKGROUND
    zbuf = np.full((pixels, pixels), np.inf)
    # Far first, so near samples overwrite them; a face seen from behind loses every tie with
    # one seen from the front, so a thin wall's far side never shows through gaps in its near side.
    order = np.argsort(-(depth + np.where(facing < 0, span * 0.02, 0)))
    # Each sample covers 2 x 2 pixels; its four writes stay together in depth order.
    px = (np.floor(x[order]).astype(int)[:, None] + np.array([0, 1, 0, 1])).ravel().clip(0, pixels - 1)
    py = (np.floor(y[order]).astype(int)[:, None] + np.array([0, 0, 1, 1])).ravel().clip(0, pixels - 1)
    img[py, px] = np.repeat(shaded[order], 4, axis=0)
    zbuf[py, px] = np.repeat(depth[order], 4)
    return img, zbuf, project


def colormap(min_wall: float, cap: float):
    """Red under 0.8 mm (a 0.4 nozzle's two lines), amber to min_wall, then green to slate."""
    stops = [
        (0.0, "#b91c1c"),
        (min(0.8 / cap, 0.99), "#ef4444"),
        (min(0.8 / cap, 0.99) + 1e-3, "#f59e0b"),
        (min(min_wall / cap, 0.995), "#facc15"),
        (min(min(min_wall * 2, cap) / cap, 0.998), "#4ade80"),
        (1.0, "#94a3b8"),
    ]
    stops = sorted(stops)
    return LinearSegmentedColormap.from_list("thickness", stops), Normalize(0, cap)


def draw(mesh: trimesh.Trimesh, face_values: np.ndarray, min_wall: float, cap: float, title: str, spots, path: str):
    """The 2 x 2 map of every view, with numbered spots and a legend, as a 1000 x 1000 PNG."""
    cmap, norm = colormap(min_wall, cap)
    face_rgb = cmap(norm(np.minimum(face_values, cap)))[:, :3]
    points, fi = trimesh.sample.sample_surface(mesh, samples(mesh.area, max(mesh.extents), PIXELS), seed=3)
    normals, colors = mesh.face_normals[fi], face_rgb[fi]

    fig, axes = plt.subplots(2, 2, figsize=(10, 10), dpi=100)
    fig.subplots_adjust(left=0.02, right=0.98, top=0.93, bottom=0.11, wspace=0.03, hspace=0.08)
    fig.suptitle(title, fontsize=14)
    for ax, view in zip(axes.ravel(), VIEWS):
        img, zbuf, project = splat(points, normals, colors, view[1:])
        ax.imshow(img, interpolation="nearest")
        ax.set_title(view[0], fontsize=11)
        ax.set_axis_off()
        for k, spot in enumerate(spots, 1):
            x, y, d = project(np.asarray([spot["at"]]))
            xi, yi = int(np.clip(x[0], 0, PIXELS - 1)), int(np.clip(y[0], 0, PIXELS - 1))
            window = zbuf[max(0, yi - 2) : yi + 3, max(0, xi - 2) : xi + 3]
            if np.isfinite(window).any() and d[0] <= window.min() + 1.0:
                ax.plot(x[0], y[0], "o", ms=16, mfc="none", mec="#111827", mew=2)
                ax.text(x[0] + 11, y[0] - 9, str(k), fontsize=11, weight="bold", color="#111827")
    cax = fig.add_axes([0.12, 0.05, 0.76, 0.022])
    bar = fig.colorbar(plt.cm.ScalarMappable(norm=norm, cmap=cmap), cax=cax, orientation="horizontal")
    ticks = sorted({0.0, 0.8, min_wall, min(2 * min_wall, cap), cap})
    bar.set_ticks(ticks)
    bar.set_ticklabels([f"{t:g}" if t < cap else f"{t:g}+" for t in ticks])
    bar.set_label("wall thickness, mm (red won't print with a 0.4 mm nozzle)", fontsize=10)
    fig.savefig(path)
    plt.close(fig)


def closeup(mesh, face_values, min_wall, cap, spot, path, size_mm=24.0):
    """The worst spot from outside, along its face normal, cropped to size_mm across."""
    cmap, norm = colormap(min_wall, cap)
    center = np.asarray(spot["at"])
    near = np.linalg.norm(mesh.triangles_center - center, axis=1) < size_mm
    sub = mesh.submesh([np.nonzero(near)[0]], append=True)
    values = face_values[near]
    points, fi = trimesh.sample.sample_surface(sub, samples(sub.area, 2 * size_mm, 900), seed=4)
    nrm = np.asarray(spot["normal"], float)
    az = np.degrees(np.arctan2(nrm[1], nrm[0]))
    el = np.degrees(np.arcsin(np.clip(nrm[2], -1, 1)))
    img, _, project = splat(points, sub.face_normals[fi], cmap(norm(np.minimum(values, cap)))[fi][:, :3], (az, el), pixels=900)
    fig, ax = plt.subplots(figsize=(9, 9), dpi=100)
    fig.subplots_adjust(left=0.01, right=0.99, top=0.94, bottom=0.01)
    ax.imshow(img, interpolation="nearest")
    x, y, _ = project(center[None])
    ax.plot(x[0], y[0], "o", ms=26, mfc="none", mec="#111827", mew=2.5)
    ax.set_title(f"Spot 1: {spot['min_mm']:g} mm thick, {spot['area_mm2']:g} mm² under {min_wall:g} mm", fontsize=13)
    ax.set_axis_off()
    fig.savefig(path)
    plt.close(fig)
