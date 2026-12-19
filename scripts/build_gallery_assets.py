"""Build seed assets locally. Serving or replaying never calls this script."""
import importlib.util
import json
import re
import subprocess
from pathlib import Path

import numpy as np
import trimesh
from PIL import Image
from clay_py.mat import mat

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "priv/static/gallery"
SOURCE = ROOT / "priv/gallery/sources"

SEEDS = [
    ("cleat-holder", "French-cleat tool holder", "A compact drill, within reach.", [
        ("A place for the drill", "Hang my drill chuck down so I can lift it straight out.", "Start with an open cradle and a back plate.", "width=58;rail=19.05;chuck=44;"),
        ("Match the wall", "My cleats are 19.05 mm thick, with 21 mm above the rail.", "The beveled hook sits below that gap. Check your actual rail before printing.", "width=64;rail=19.05;chuck=44;"),
        ("Room to lift", "Keep the front open for the handle.", "The opening stays clear. Download this example and tune it to your drill.", "width=68;rail=19.05;chuck=44;")]),
    ("odd-tool-insert", "Odd-tool drawer insert", "Give awkward tools their own place.", [
        ("Size the drawer", "My drawer is 250 by 190 mm inside.", "Start with a flat insert and three separate pockets.", "height=8;"),
        ("Keep tools apart", "Leave room for pliers, a knife and a screwdriver.", "The pockets have different shapes. These are example outlines, not traces of your tools.", "height=12;"),
        ("Leave a floor", "Make it deeper, with a solid base.", "A 3 mm floor remains under each pocket. Check the outline against your tools.", "height=14;")]),
    ("gridfinity-drawer", "Gridfinity drawer layout", "A large drawer, in printable tiles.", [
        ("Lay out the grid", "My drawer is 412 by 297 mm inside.", "A 9 by 7 grid at 42 mm pitch leaves 34 mm along the length and 3 mm along the width.", "columns=3;rows=3;"),
        ("Split for the bed", "My printer has a 256 mm bed.", "Split the layout into tiles. The largest example tile is 210 by 168 mm.", "columns=5;rows=4;"),
        ("Download a tile", "Leave out magnets for now.", "This simplified recessed-grid example has no magnets. Check compatibility with your bins.", "columns=5;rows=4;")]),
    ("latch-test", "Latch coupon, then the part", "Try a small snap before a full print.", [
        ("Start small", "I want a lid that clicks on and comes off again.", "Begin with a short tray and a lid. A coupon uses less material than the full part.", "full_part=0;clearance=0.2;"),
        ("Compare clearance", "Give the tongue a little more room.", "Increase clearance to 0.3 mm per side. Print and test the coupon before choosing a fit.", "full_part=0;clearance=0.3;"),
        ("Grow the tray", "Show the full-size version too.", "The same example latch extends to the larger tray. Its physical fit still needs a test print.", "full_part=1;clearance=0.3;")]),
]


def render(stl, png):
    mesh = trimesh.load(stl, force="mesh")
    eye = np.array([0.55, -0.8, 0.8])
    eye /= np.linalg.norm(eye)
    right = np.cross([0, 0, 1], eye)
    right /= np.linalg.norm(right)
    up = np.cross(eye, right)
    projected = (mesh.vertices - mesh.bounds.mean(axis=0)) @ np.array([right, up, eye]).T
    span = np.ptp(projected[:, :2], axis=0)
    scale = min(800 / span[0], 540 / span[1])
    projected[:, 0] = projected[:, 0] * scale + 480
    projected[:, 1] = 360 - projected[:, 1] * scale
    depth = np.full((720, 960), -np.inf)
    pixels = np.zeros((720, 960, 4), dtype=np.uint8)
    light = np.array([-0.4, -0.6, 0.8])
    light /= np.linalg.norm(light)
    token = re.search(r"--k-role-part:\s*#([0-9a-fA-F]{6})", (ROOT / "assets/css/tokens.css").read_text()).group(1)
    base = np.array([int(token[i:i+2], 16) for i in (0, 2, 4)])
    for face, normal in zip(mesh.faces, mesh.face_normals):
        if normal @ eye <= 0:
            continue
        triangle = projected[face]
        lo = np.maximum(np.floor(triangle[:, :2].min(axis=0)).astype(int), [0, 0])
        hi = np.minimum(np.ceil(triangle[:, :2].max(axis=0)).astype(int), [959, 719])
        x0, y0 = lo
        x1, y1 = hi
        if x1 < x0 or y1 < y0:
            continue
        xs, ys = np.meshgrid(np.arange(x0, x1+1)+0.5, np.arange(y0, y1+1)+0.5)
        a, b, c = triangle
        divisor = (b[1]-c[1])*(a[0]-c[0]) + (c[0]-b[0])*(a[1]-c[1])
        if abs(divisor) < 1e-8:
            continue
        wa = ((b[1]-c[1])*(xs-c[0]) + (c[0]-b[0])*(ys-c[1])) / divisor
        wb = ((c[1]-a[1])*(xs-c[0]) + (a[0]-c[0])*(ys-c[1])) / divisor
        wc = 1 - wa - wb
        z = wa*a[2] + wb*b[2] + wc*c[2]
        region = depth[y0:y1+1, x0:x1+1]
        visible = (wa >= 0) & (wb >= 0) & (wc >= 0) & (z > region)
        region[visible] = z[visible]
        color = base * (0.65 + 0.35 * max(0, normal @ light))
        pixels[y0:y1+1, x0:x1+1][visible] = [*color.astype(np.uint8), 255]
    Image.fromarray(pixels).save(png)


def export(scad, stl, definitions=""):
    args = ["openscad", "-o", str(stl)]
    if definitions:
        args += ["-D", definitions]
    subprocess.run(args + [str(scad)], check=True, capture_output=True)


def build():
    sessions = []
    for slug, title, summary, steps in SEEDS:
        folder = OUT / slug
        folder.mkdir(parents=True, exist_ok=True)
        source = (SOURCE / f"{slug}.scad").read_text()
        frames = []
        for i, (label, user, assistant, definitions) in enumerate(steps, 1):
            scad, stl = folder / f"step-{i}.scad", folder / f"step-{i}.stl"
            scad.write_text(source)
            export(scad, stl, definitions)
            render(stl, folder / f"step-{i}.png")
            if i == len(steps):
                (folder / "part.scad").write_text(source + "\n" + definitions + "\n")
                (folder / "part.stl").write_bytes(stl.read_bytes())
            scad.unlink()
            stl.unlink()
            frames.append({"title": label, "user": user, "assistant": assistant})
        sessions.append({"slug": slug, "title": title, "summary": summary, "steps": frames})
    (ROOT / "priv/gallery/sessions.json").write_text(json.dumps(sessions, indent=2) + "\n")
    spec = importlib.util.spec_from_file_location("coupon", ROOT / "plugins/tolerance/coupon.py")
    coupon = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(coupon)
    folder = OUT / "fit-coupon"
    for name, source in [("holes", coupon.holes_scad(6, "PLA")), ("peg", coupon.pegs_scad(6, "PLA", 0))]:
        scad = folder / f"{name}.scad"
        scad.write_text(source)
        export(scad, folder / f"{name}.stl")
        render(folder / f"{name}.stl", folder / f"{name}.png")
    for paper in ("letter", "a4"):
        mat(folder / f"clay-mat-{paper}.pdf", paper)


if __name__ == "__main__":
    build()
