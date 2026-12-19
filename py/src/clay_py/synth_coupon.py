"""Synthetic phone photos of the fit coupon on the Clay mat with pegs left in its holes, for
testing clay_py.coupon.

The coupon and the peg are the printed STLs from priv/static/gallery/fit-coupon, drawn by
synth3d: a perspective phone 40-60 cm up, a soft key light and the room, shadows, the hole walls
darkening the paper inside each hole, then blur, noise and JPEG. A peg stands upside down in its
hole with its tip on the mat, its handle over the plate or off the front edge, in the coupon's
own filament.

    uv run --project py python -m clay_py.synth_coupon --out DIR [--count 12]
"""

import argparse
import functools
import json
import math
from pathlib import Path

import numpy as np
import trimesh
from shapely import affinity
from shapely.geometry import MultiPoint

from clay_py import coupon, mesh_input, synth3d

GALLERY = Path(__file__).resolve().parents[3] / "priv" / "static" / "gallery" / "fit-coupon"
FILAMENTS = {  # linear albedo, specular strength, shininess
    "orange": ((0.70, 0.17, 0.02), 0.08, 20),
    "red": ((0.45, 0.03, 0.03), 0.08, 20),
    "blue": ((0.03, 0.10, 0.42), 0.08, 20),
    "green": ((0.04, 0.24, 0.06), 0.08, 20),
    "black": ((0.03, 0.03, 0.034), 0.12, 25),
    "grey": ((0.16, 0.16, 0.17), 0.08, 20),
}
PEG_AXIS = (coupon.NOMINAL / 2 + 3, (coupon.NOMINAL + 6) / 2)  # peg.scad: where the peg stands on its handle


@functools.cache
def _mesh(name: str) -> trimesh.Trimesh:
    return mesh_input.load(GALLERY / f"{name}.stl", force="mesh")


def _turn(angle) -> np.ndarray:
    return trimesh.transformations.rotation_matrix(math.radians(angle), [0, 0, 1])


def _shift(x, y, z=0.0) -> np.ndarray:
    return trimesh.transformations.translation_matrix([x, y, z])


def peg_in(i: int, turn: float) -> np.ndarray:
    """The peg in hole `i`, coupon frame: upside down, its tip on the mat, its handle pointing
    `turn` degrees from the row (0 toward .40, -90 off the front edge)."""
    tip = _mesh("peg").bounds[1, 2]
    flip = trimesh.transformations.rotation_matrix(math.pi, [1, 0, 0])  # the axis goes to (6, -6)
    return _shift(coupon.hole_x(i), coupon.HOLE_Y, tip) @ _turn(turn) @ _shift(-PEG_AXIS[0], PEG_AXIS[1]) @ flip


def _body(name, T, finish) -> tuple:
    mesh = _mesh(name).copy()
    mesh.apply_transform(T)
    albedo, ks, shine = finish
    return mesh.vertices, mesh.faces, synth3d.corner_normals(mesh), np.zeros(len(mesh.faces), int), [(np.asarray(albedo, np.float32), ks, shine)]


def _footprint(Ts) -> MultiPoint:
    return MultiPoint([p for name, T in Ts for p in trimesh.transform_points(_mesh(name).vertices, T)[:, :2]]).convex_hull


def photo(out, seed, slide=0.10, press=None, colour=None, paper="letter", distance=None, zoom=None, tilt=None,
          turns=None, sensor=(3024, 4032), peg_colour=None) -> dict:
    """Write a synthetic photo of the coupon with a peg in the `slide` hole (and one in the
    `press` hole) to `out`, and return its truth beside it as JSON. `turns` gives each peg's
    handle direction (`peg_in`); by default each points off the front edge, give or take 10°.
    The pegs are in the coupon's `colour` unless `peg_colour` says otherwise."""
    rng = np.random.default_rng(seed)
    colour = colour or str(rng.choice(list(FILAMENTS)))
    zoom = int(zoom or rng.choice([1, 2]))
    distance = float(distance or rng.uniform(480 if zoom == 2 else 400, 600))
    tilt = float(rng.uniform(0, 12) if tilt is None else tilt)
    f35 = float(rng.choice([24, 26])) * zoom
    cam = synth3d.phone(paper, rng, distance, tilt, f35, portrait=rng.random() < 0.8, sensor=sensor)
    if cam is None:
        raise ValueError(f"the page doesn't fit a {zoom}x photo from {distance:.0f} mm")
    H, eye, size = cam

    holes = [coupon.GAPS.index(g) for g in (slide, press) if g is not None]
    turns = list(turns) if turns is not None else [-90 + rng.normal(0, 5) for _ in holes]
    pegs = [peg_in(i, t) for i, t in zip(holes, turns)]
    region = synth3d.traceable(paper)
    for _ in range(400):
        angle = rng.uniform(0, 360)
        x, y = rng.uniform(-50, 50), rng.uniform(-70, 70)
        place = _shift(x, y) @ _turn(angle) @ _shift(-coupon.LENGTH / 2, -coupon.DEPTH / 2)
        laid = [("holes", place)] + [("peg", place @ T) for T in pegs]
        foot = _footprint(laid)
        grow = eye[2] / (eye[2] - 15)
        if region.contains(foot.union(affinity.scale(foot, grow, grow, origin=(eye[0], eye[1]))).convex_hull):
            break
    else:
        raise ValueError("the coupon doesn't fit inside the markers")

    finishes = {"holes": FILAMENTS[colour], "peg": FILAMENTS[peg_colour or colour]}
    light = synth3d.lights(rng)
    lit, _ = synth3d.lit_page(paper, [_body(name, T, finishes[name]) for name, T in laid], eye, light, rng)
    px_per_mm = synth3d.shoot(out, lit, paper, H, size, f35, True, rng)
    truth = {
        "photo": str(out), "paper": paper, "slide": slide, "press": press, "colour": colour, "peg_colour": peg_colour or colour,
        "coupon": {"angle": angle, "centre": [x, y]}, "turns": turns,
        "camera": {"height_mm": float(eye[2]), "nadir": [float(eye[0]), float(eye[1])], "tilt_deg": tilt, "zoom": zoom,
                   "f35": f35, "distance_mm": distance, "px_per_mm": px_per_mm, "size": list(size)},
    }
    Path(out).with_suffix(".json").write_text(json.dumps(truth))
    return truth


def main() -> None:
    p = argparse.ArgumentParser(prog="python -m clay_py.synth_coupon")
    p.add_argument("--out", required=True)
    p.add_argument("--count", type=int, default=12)
    p.add_argument("--first-seed", type=int, default=5000)
    args = p.parse_args()
    out = Path(args.out)
    for seed in range(args.first_seed, args.first_seed + args.count):
        rng = np.random.default_rng(seed + 1)
        slide = float(rng.choice(coupon.GAPS[1:]))
        press = float(rng.choice([g for g in coupon.GAPS if g < slide])) if rng.random() < 0.4 else None
        truth = photo(out / f"coupon-{seed}.jpg", seed, slide=slide, press=press)
        print(json.dumps({k: truth[k] for k in ("photo", "slide", "press", "colour")}))


if __name__ == "__main__":
    main()
