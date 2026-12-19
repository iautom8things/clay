"""Relief: a photo or heightmap as a plaque, flat on the bed (docs/PLUGINS.md, kind generate)."""

import numpy as np
import trimesh
from PIL import Image, ImageOps
from scipy import ndimage

import clay_plugin as cp
import heightfield

MAX_SIDE_CELLS = 700  # grid points along the longest side; 0.14 mm at 100 mm


def load_gray(path):
    try:
        img = ImageOps.exif_transpose(Image.open(path))
    except OSError as e:
        raise cp.UserError(f"Clay couldn't read the image: {e}.") from e
    if img.mode in ("RGBA", "LA", "P"):
        img = Image.alpha_composite(Image.new("RGBA", img.size, (0, 0, 0, 255)), img.convert("RGBA"))
    return img.convert("L")


def heights(img, cols, rows, res, smoothing, invert):
    """0..1 per grid point, bright high unless invert; auto contrast 1 to 99 percent,
    then a Gaussian blur `smoothing` mm wide so photo noise doesn't print as fuzz."""
    g = np.asarray(img.resize((cols, rows), Image.LANCZOS), dtype=float) / 255.0
    if smoothing > 0:
        g = ndimage.gaussian_filter(g, smoothing / res, mode="nearest")
    lo, hi = np.percentile(g, [1, 99])
    g = np.clip((g - lo) / (hi - lo), 0, 1) if hi - lo > 1e-6 else np.zeros_like(g)
    return 1 - g if invert else g


def grid(size, aspect):
    """Columns, rows and mm per cell for a plaque whose longest side is `size`."""
    w, h = (size, size / aspect) if aspect >= 1 else (size * aspect, size)
    res = max(0.1, max(w, h) / (MAX_SIDE_CELLS - 1))
    return int(round(w / res)) + 1, int(round(h / res)) + 1, res


def steep_share(z, res):
    """Share of the top steeper than 45 degrees."""
    gy, gx = np.gradient(z, res)
    return float((np.hypot(gx, gy) > 1).mean())


def plaque(z, res):
    """(vertices, faces): z per grid point (row 0 at the front, -Y), a flat bottom on z = 0."""
    rows, cols = z.shape
    w, h = (cols - 1) * res, (rows - 1) * res

    def place(i, j, t):
        return np.stack([i * res - w / 2, j * res - h / 2, t], -1)

    return heightfield.slab(z, place)


def main(req):
    p = req["params"]
    cp.progress("Reading the image", 0.05)
    img = load_gray(req["inputs"]["image"]["path"])
    aspect = img.size[0] / img.size[1]
    short = p["size"] * min(aspect, 1 / aspect)
    if short < 5:
        raise cp.UserError(f"The image is {img.size[0]} x {img.size[1]} pixels, so a {p['size']:g} mm plaque would be "
                           f"{short:.1f} mm across: crop it closer to square or make it bigger (size).")
    cols, rows, res = grid(p["size"], aspect)

    cp.progress("Making the height map", 0.3)
    hmap = heights(img, cols, rows, res, p["smoothing"], p["invert"])[::-1]  # image top to the back
    z = p["base"] + p["depth"] * hmap

    cp.progress("Building the mesh", 0.6)
    v, f = plaque(z, res)
    mesh = trimesh.Trimesh(v, f, process=False)
    mesh.export(cp.out_path(req, "relief.stl"))

    w, d, hgt = mesh.extents
    warnings = []
    usable = req["context"]["printer"].get("usable") or [244, 244, 250]
    if w > usable[0] or d > usable[1]:
        warnings.append(f"At {w:.0f} x {d:.0f} mm it is bigger than the "
                        f"{req['context']['printer'].get('title', 'printer')}'s usable bed.")
    steep = steep_share(z, res)
    if steep > 0.05:
        warnings.append(f"{steep:.0%} of the top is steeper than 45 degrees and will print stepped; "
                        "raise smoothing or lower depth.")

    hi = "dark" if p["invert"] else "bright"
    return {
        "summary": (f"Made a {w:.0f} x {d:.0f} mm relief plaque, {p['base']:g} mm base with {hi} parts raised "
                    f"up to {p['depth']:g} mm; it prints flat as it sits."),
        "outputs": [{"name": "mesh", "type": "mesh", "file": "relief.stl", "id": "relief", "label": "Relief",
                     "print": {"rotate": [0, 0, 0]}}],
        "warnings": warnings,
        "data": {"columns": cols, "rows": rows, "resolution_mm": round(res, 3), "triangles": int(len(mesh.faces)),
                 "size_mm": [round(float(s), 2) for s in (w, d, hgt)]},
        "preview": {"views": ["iso", {"preset": "top", "title": "Top"}]},
    }


if __name__ == "__main__":
    cp.run(main)
