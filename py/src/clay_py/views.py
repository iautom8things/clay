"""2x2 grid (iso, front, right, top) of the model with the reference as a ghost."""

import math
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
import trimesh
from PIL import Image, ImageDraw

from clay_py import mesh_input
from clay_py.events import UserError, log
from clay_py.fonts import font as _font

OPENSCAD = "openscad"
FOV = 22.5  # OpenSCAD's fixed camera field of view, degrees
FOOTER = 56

# name, gimbal rotation (OpenSCAD $vpr), orthographic
VIEWS = [
    ("Iso", (55, 0, 25), False),
    ("Front", (90, 0, 0), True),
    ("Right", (90, 0, 90), True),
    ("Top", (0, 0, 0), True),
]


def _rotation(rx, ry, rz):
    """World -> camera rotation for OpenSCAD's gimbal $vpr (camera looks down its -Z)."""
    r = trimesh.transformations.euler_matrix(*np.radians([rx, ry, rz]), axes="sxyz")[:3, :3]
    return r.T


def _extent(bounds, rot):
    """Width/height of the box `bounds` seen through the gimbal rotation, plus its near depth."""
    corners = np.array([[x, y, z] for x in bounds[:, 0] for y in bounds[:, 1] for z in bounds[:, 2]])
    cam = (corners - bounds.mean(axis=0)) @ _rotation(*rot).T
    return np.ptp(cam[:, 0]), np.ptp(cam[:, 1]), cam[:, 2].max()


def cameras(bounds, aspect) -> list[str]:
    """One gimbal camera per view. Orthographic views share one scale so they can be compared."""
    fit = 1.12 / (2 * math.tan(math.radians(FOV / 2)))  # distance per mm of view height
    need = {name: _extent(bounds, rot) for name, rot, _ in VIEWS}
    ortho_h = max(max(h, w / aspect) for (name, _, o) in VIEWS if o for w, h, _ in [need[name]])
    t = bounds.mean(axis=0)
    out = []
    for name, rot, ortho in VIEWS:
        w, h, near = need[name]
        # perspective needs to back off past the near half of the box
        dist = ortho_h * fit if ortho else max(h, w / aspect) * fit + 0.5 * near
        out.append(f"{t[0]:.3f},{t[1]:.3f},{t[2]:.3f},{rot[0]},{rot[1]},{rot[2]},{dist:.3f}")
    return out


def _render(scad, out, cam, ortho, w, h):
    cmd = [
        OPENSCAD, "--backend=manifold", f"--imgsize={w},{h}", f"--camera={cam}",
        "--colorscheme=Tomorrow", f"--projection={'o' if ortho else 'p'}",
        "-o", str(out), str(scad),
    ]  # fmt: skip
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0 or not Path(out).exists():
        raise UserError(f"openscad failed: {res.stderr.strip()[-800:]}")


def _dims(bounds):
    return " x ".join(f"{v:.1f}" for v in np.ptp(bounds, axis=0))


def views(model, ref, out, size=1200) -> dict:
    paths = [p for p in (model, ref) if p]
    for p in paths:
        if not Path(p).is_file():
            raise UserError(f"mesh not found: {p}")
    model_b = mesh_input.load(model, force="mesh").bounds
    ref_b = mesh_input.load(ref, force="mesh").bounds if ref else None
    both = model_b if ref_b is None else np.array([np.minimum(model_b[0], ref_b[0]), np.maximum(model_b[1], ref_b[1])])

    pw, ph = size // 2, (size - FOOTER) // 2
    with tempfile.TemporaryDirectory() as tmp:
        scad = Path(tmp) / "views.scad"
        body = f'color("#f59e0b") import("{Path(model).resolve()}");\n'
        if ref:
            body += f'%import("{Path(ref).resolve()}");\n'
        scad.write_text(body)

        cams = cameras(both, pw / ph)
        jobs = [(Path(tmp) / f"{i}.png", cams[i], ortho) for i, (_, _, ortho) in enumerate(VIEWS)]
        with ThreadPoolExecutor(len(jobs)) as pool:
            list(pool.map(lambda j: _render(scad, j[0], j[1], j[2], pw, ph), jobs))

        grid = Image.new("RGB", (pw * 2, ph * 2 + FOOTER), "white")
        draw = ImageDraw.Draw(grid)
        label = _font(max(14, size // 50))
        for i, ((name, _, ortho), (png, _, _)) in enumerate(zip(VIEWS, jobs)):
            x, y = (i % 2) * pw, (i // 2) * ph
            grid.paste(Image.open(png).convert("RGB"), (x, y))
            draw.text((x + 12, y + 10), name + ("" if ortho else " (perspective)"), fill="#111827", font=label)
        draw.line([(pw, 0), (pw, ph * 2)], fill="#9ca3af", width=1)
        draw.line([(0, ph), (pw * 2, ph)], fill="#9ca3af", width=1)

    small = _font(max(12, size // 70))
    note = f"Model (orange) {_dims(model_b)} mm (X x Y x Z)"
    if ref_b is not None:
        note += f"    Reference (grey ghost) {_dims(ref_b)} mm"
    draw.text((12, ph * 2 + 8), note, fill="#111827", font=small)
    draw.text((12, ph * 2 + 8 + small.size + 6), "Front looks along +Y, Right looks along -X, Top looks down -Z. Front, Right and Top share one scale.", fill="#4b5563", font=small)

    Path(out).expanduser().parent.mkdir(parents=True, exist_ok=True)
    grid.save(out)
    log(f"wrote {out}")
    return {"path": str(Path(out).resolve())}
