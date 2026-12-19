"""Lithophane: a photo as a closed, light-through relief, flat, curved or a lamp shade
(docs/PLUGINS.md, kind generate)."""

import math

import numpy as np
import trimesh
from PIL import Image, ImageOps

import clay_plugin as cp
import heightfield

FOOT_H = 4.0  # the stand's height
SINK = 1.0  # how far the lithophane sits down into its stand
OVERHANG_DEG = 45  # steepest slope from vertical: the classic no-support limit


def load_gray(path):
    """The photo upright (EXIF), as luminance 0..1, rows top to bottom."""
    try:
        img = Image.open(path)
        img = ImageOps.exif_transpose(img)
    except OSError as e:
        raise cp.UserError(f"Clay couldn't read the image: {e}.") from e
    if img.mode in ("RGBA", "LA", "P"):
        img = img.convert("RGBA")
        bg = Image.new("RGBA", img.size, (255, 255, 255, 255))
        img = Image.alpha_composite(bg, img)
    return img.convert("L")


def crop_to(img, aspect):
    """Centre crop to width/height = aspect."""
    w, h = img.size
    if abs(w / h - aspect) < 1e-3:
        return img
    if w / h > aspect:
        nw = round(h * aspect)
        x = (w - nw) // 2
        return img.crop((x, 0, x + nw, h))
    nh = round(w / aspect)
    y = (h - nh) // 2
    return img.crop((0, y, w, y + nh))


def tones(img, cols, rows, gamma=1.0):
    """Luminance on a cols x rows grid, auto contrast 1 to 99 percent, then gamma. 0 is black."""
    g = np.asarray(img.resize((cols, rows), Image.LANCZOS), dtype=float) / 255.0
    lo, hi = np.percentile(g, [1, 99])
    g = np.clip((g - lo) / (hi - lo), 0, 1) if hi - lo > 1e-6 else np.full_like(g, 0.5)
    return g ** gamma


def thickness(lum, lo, hi, positive=True):
    """Dark is thick in a positive lithophane: less light comes through."""
    return lo + (hi - lo) * ((1 - lum) if positive else lum)


def framed(t, cells, value, sides=True):
    """t padded with a frame `cells` wide (top and bottom only when sides is False)."""
    if cells <= 0:
        return t
    side = cells if sides else 0
    return np.pad(t, ((cells, cells), (side, side)), constant_values=value)


def no_overhangs(t, res, max_deg=OVERHANG_DEG):
    """Standing up, a spot thicker than the one below it hangs out over it. Limits how
    fast thickness may grow upward (row 0 is the bottom), so no slope passes `max_deg`
    from vertical and nothing needs support. It softens only edges that get darker
    going up, by about a millimetre, less than the light spreads in the plastic."""
    step = res * math.tan(math.radians(max_deg))
    out = t.copy()
    for j in range(1, out.shape[0]):
        np.minimum(out[j], out[j - 1] + step, out=out[j])
    return out


def grid_size(width, height, res, max_tris):
    """Columns, rows and the resolution, coarsened so the relief face stays under max_tris."""
    res0 = res
    while True:
        cols, rows = int(round(width / res)) + 1, int(round(height / res)) + 1
        if 2 * cols * rows <= max_tris:
            return cols, rows, res, res > res0
        res *= math.sqrt(2 * cols * rows / max_tris) * 1.01


def build(t, res, shape, arc_deg=120.0, z0=0.0):
    """(vertices, faces): smooth face toward the viewer (-Y, or outside), relief toward the light."""
    rows, cols = t.shape
    if shape == "flat":
        w = (cols - 1) * res

        def place(i, j, tt):
            return np.stack([i * res - w / 2, tt, z0 + j * res], -1)

        return heightfield.slab(t, place)

    if shape == "curved":
        w = (cols - 1) * res
        a = math.radians(arc_deg)
        r0 = w / a

        def place(i, j, tt):
            phi = -a / 2 + a * i / (cols - 1)
            r = r0 - tt
            return np.stack([r * np.sin(phi), r0 - r * np.cos(phi), z0 + j * res], -1)

        return heightfield.slab(t, place)

    # cylinder: the columns go once around, the last meeting the first
    r0 = cols * res / (2 * math.pi)

    def place(i, j, tt):
        phi = -math.pi + 2 * math.pi * i / cols
        r = r0 - tt
        return np.stack([r * np.sin(phi), -r * np.cos(phi), z0 + j * res], -1)

    return heightfield.slab(t, place, closed_u=True)


def with_stand(mesh, depth):
    """A foot under a flat lithophane, as wide as it and `depth` deep, one union."""
    import manifold3d as m3d

    lo, hi = mesh.bounds
    yc = (lo[1] + hi[1]) / 2
    foot = trimesh.creation.box(
        (hi[0] - lo[0], depth, FOOT_H),
        trimesh.transformations.translation_matrix(((lo[0] + hi[0]) / 2, yc, FOOT_H / 2)),
    )
    a = m3d.Manifold(m3d.Mesh(vert_properties=mesh.vertices.astype(np.float32), tri_verts=mesh.faces.astype(np.uint32)))
    b = m3d.Manifold(m3d.Mesh(vert_properties=foot.vertices.astype(np.float32), tri_verts=foot.faces.astype(np.uint32)))
    out = (a + b).to_mesh()
    return trimesh.Trimesh(np.asarray(out.vert_properties)[:, :3], np.asarray(out.tri_verts), process=False)


def backlit(t, k=0.9):
    """What it looks like lit from behind: light falls off as exp(-k * thickness)
    (Beer-Lambert, k per mm roughly white PLA's), normalised to the thinnest spot."""
    light = np.exp(-k * (t - t.min()))
    img = Image.fromarray((255 * light[::-1]).astype(np.uint8), "L")
    scale = max(1, int(round(600 / max(img.size))))
    if max(img.size) > 900:
        img.thumbnail((900, 900), Image.LANCZOS)
    elif scale > 1:
        img = img.resize((img.size[0] * scale, img.size[1] * scale), Image.NEAREST)
    warm = Image.merge("RGB", [img.point(lambda v: v), img.point(lambda v: int(v * 0.93)), img.point(lambda v: int(v * 0.8))])
    return warm


# Bambu process settings a lithophane wants (print_extras, docs/PLUGINS.md 4.10),
# found by slicing: enough walls that the whole plate, frame included, is walls
# and no infill pattern shows in the light. Asking for 100 % infill instead
# fails to slice with the default crosshatch pattern, and the brim Bambu adds on
# its own already holds a tall thin plate.
LINE_W = 0.42


def settings(max_thickness):
    return {"wall_loops": str(max(5, math.ceil((max_thickness + 1) / (2 * LINE_W))))}


def main(req):
    p = req["params"]
    img_in = req["inputs"]["image"]
    shape = p["shape"]
    lo_t, hi_t = p["min_thickness"], p["max_thickness"]
    if hi_t <= lo_t + 0.2:
        raise cp.UserError("max_thickness must be at least 0.2 mm above min_thickness.")
    warnings = []

    cp.progress("Reading the photo", 0.05)
    img = load_gray(img_in["path"])
    aspect = img.size[0] / img.size[1]
    width = p["width"]
    height = p["height"] or round(width / aspect, 1)
    if p["height"]:
        img = crop_to(img, width / height)
    if min(width, height) < 10:
        raise cp.UserError(f"The picture would be {width:g} x {height:g} mm, too small to see: give it a width and "
                           "height of 10 mm or more, or crop the photo closer to square.")

    border = p["frame"]
    sides = shape != "cylinder"
    full_w = width + (2 * border if sides else 0)
    full_h = height + 2 * border
    max_tris = int(req["limits"].get("max_triangles", 1_500_000) * 0.97)
    cols, rows, res, coarser = grid_size(full_w, full_h, p["resolution"], max_tris)
    if coarser:
        warnings.append(f"Resolution lowered from {p['resolution']:g} to {res:.2f} mm per pixel to stay under "
                        f"{max_tris:,} triangles; make it smaller or narrower for finer detail.")

    cells = int(round(border / res)) if border > 0 else 0
    img_cols = cols - (2 * cells if sides else 0)
    img_rows = rows - 2 * cells
    if img.size[0] * 4 < img_cols or img.size[1] * 4 < img_rows:
        warnings.append(f"The photo is only {img.size[0]} x {img.size[1]} pixels for a {width:g} x {height:g} mm picture, "
                        "so it will look blocky; a bigger photo gives finer detail.")
    cp.progress("Mapping tones to thickness", 0.25)
    lum = tones(img, img_cols, img_rows, p["gamma"])
    t = thickness(lum, lo_t, hi_t, p["positive"])[::-1]  # row 0 at the bottom
    t = no_overhangs(framed(t, cells, hi_t + 1.0, sides), res)

    if shape == "cylinder" and t.shape[1] * res / (2 * math.pi) < hi_t + 6:
        raise cp.UserError(f"A {width:g} mm wide photo makes a lamp shade too narrow to light; use a width of 120 mm or more.")

    stand = bool(p["stand"]) and shape == "flat"
    if p["stand"] and shape != "flat":
        warnings.append(f"A {shape} lithophane stands on its own, so it has no stand.")
    if shape == "flat" and not stand and full_h > 6 * (hi_t + 1):
        warnings.append("It prints standing on a thin edge, held by the brim; set stand: true for a foot it also stands on later.")

    cp.progress("Building the mesh", 0.5)
    v, f = build(t, res, shape, p["arc"], z0=FOOT_H - SINK if stand else 0.0)
    mesh = trimesh.Trimesh(v, f, process=False)
    if stand:
        cp.progress("Adding the stand", 0.75)
        mesh = with_stand(mesh, max(20.0, 0.25 * full_h))

    lo, hi = mesh.bounds
    mesh.apply_translation([-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]])
    cp.progress("Writing", 0.9)
    mesh.export(cp.out_path(req, "lithophane.stl"))

    size = mesh.extents
    usable = req["context"]["printer"].get("usable") or [244, 244, 250]
    if any(s > u for s, u in zip(size, usable)):
        warnings.append(f"It is {size[0]:.0f} x {size[1]:.0f} x {size[2]:.0f} mm, bigger than the "
                        f"{req['context']['printer'].get('title', 'printer')}'s usable "
                        f"{usable[0]} x {usable[1]} x {usable[2]} mm.")

    what = {"flat": "flat", "curved": f"curved ({p['arc']:g} degree arc)", "cylinder": "lamp shade"}[shape]
    frame = f", {border:g} mm frame" if border > 0 else ""
    summary = (f"Made a {what} lithophane, {width:g} x {height:g} mm{frame}, {lo_t:g} to {hi_t:g} mm thick "
               f"at {res:.2f} mm per pixel; it prints standing up. "
               f"Print it in white PLA and light it from behind.")
    backlit(t).save(cp.out_path(req, "backlit.png"))
    print_extras = {"settings": settings(hi_t)}
    return {
        "summary": summary,
        "outputs": [{
            "name": "mesh", "type": "mesh", "file": "lithophane.stl", "id": "lithophane",
            "label": "Lithophane", "color": "#f5f5f0",
            "print": {"rotate": [0, 0, 0]},
            "extras": {"print_extras": print_extras},
        }, {"name": "backlit", "type": "image", "file": "backlit.png"}],
        "warnings": warnings,
        "data": {"columns": int(t.shape[1]), "rows": int(t.shape[0]), "resolution_mm": round(res, 3),
                 "triangles": int(len(mesh.faces)), "size_mm": [round(float(s), 2) for s in size],
                 "print_extras": print_extras},
        # The relief faces the light (+Y, or inside); a raking look at it shows the picture.
        "preview": {"views": [{"preset": "back", "title": "Relief side", "elevation": 35, "ortho": False}, "iso"]},
    }


if __name__ == "__main__":
    cp.run(main)
