"""Compliant features with answers known by hand, built with Manifold for the flex tests."""

import math
from pathlib import Path

import numpy as np
import trimesh
from manifold3d import CrossSection, Manifold

from clay_py.mechanics_world import Body
from clay_py.negative import to_manifold

HERE = Path(__file__).parent


def cube(lo, size) -> Manifold:
    return Manifold.cube(list(size)).translate(list(lo))


def stl(name: str) -> Manifold:
    return to_manifold(trimesh.load(HERE / name))


def body(bid: str, solid: Manifold, up=(0, 0, 1), material="pla", role="part", translate=(0, 0, 0)) -> Body:
    m = np.eye(4)
    m[:3, 3] = translate
    world = solid.translate(list(translate)) if any(translate) else solid
    return Body(bid, role, solid, [m], world, world.volume() / 1000 * 1.24, material, None if up is None else np.asarray(up, float), None, None)


def straight_hook(length=20.0, h=2.0, b=6.0, barb=1.0) -> Manifold:
    """A constant 2 x 6 beam standing on a block, a 1 mm barb on its +x face from z = length."""
    base = cube([-5, -2, -5], [12, b + 4, 5])
    beam = cube([0, 0, 0], [h, b, length + 1.5])
    tooth = cube([h, 0, length], [barb, b, 1.5])
    return base + beam + tooth


def tapered_hook(length=20.0, h=2.0, b=6.0) -> Manifold:
    """Bayer design 2: thickness tapers from h at the root to h / 2 at the hook; the beam runs
    along +y and the hook is on +x."""
    prof = CrossSection([[(0, 0), (h, 0), (h / 2, length), (h / 2 + 0.6, length), (h / 2 + 0.6, length + 1.5), (0, length + 1.5)]])
    beam = prof.extrude(b)
    base = cube([-5, -5, -2], [12, 5, b + 4])
    return base + beam


def sector(r1: float, r2: float, a0: float, a1: float, n: int = 120) -> list[tuple[float, float]]:
    t = np.linspace(a0, a1, n)
    outer = [(r2 * math.cos(x), r2 * math.sin(x)) for x in t]
    inner = [(r1 * math.cos(x), r1 * math.sin(x)) for x in t[::-1]]
    return outer + inner


def slotted_pin(r1=2.0, r2=3.0, fingers=4, gap_deg=20.0, length=10.0, bead=0.3) -> Manifold:
    """A tube on a solid stem, split by radial slots into fingers for `length`, each finger with
    a bead on its outside at the tip."""
    stem = Manifold.cylinder(5, r2, r2, 180).translate([0, 0, -5])
    half = math.radians((360 / fingers - gap_deg) / 2)
    fingers_cs = CrossSection([sector(r1, r2, math.radians(k * 360 / fingers) - half, math.radians(k * 360 / fingers) + half) for k in range(fingers)])
    beads_cs = CrossSection([sector(r1, r2 + bead, math.radians(k * 360 / fingers) - half, math.radians(k * 360 / fingers) + half) for k in range(fingers)])
    tube = CrossSection([sector(r1, r2, 0, 2 * math.pi, 240)])
    root = tube.extrude(1.0)
    return stem + root + fingers_cs.extrude(length + 1.5).translate([0, 0, 1.0]) + beads_cs.extrude(1.5).translate([0, 0, 1.0 + length])


def sector_moments(r1: float, r2: float, half: float) -> tuple[float, float, float]:
    """Area, centroid radius and centroidal I (bending radially) of an annular sector."""
    area = half * (r2**2 - r1**2)
    xbar = 2 / 3 * (r2**3 - r1**3) * math.sin(half) / area
    ixx = (r2**4 - r1**4) / 4 * (half + math.sin(2 * half) / 2)
    return area, xbar, ixx - area * xbar**2


def split_pin(slot=1.8, h=1.6, b=3.5, length=7.0, lip=0.25) -> Manifold:
    """Two prongs h thick across a slot, joined by a stem, each with a lip on its outside."""
    stem = cube([-(slot / 2 + h), -b / 2, -6], [slot + 2 * h, b, 6])
    prongs = cube([slot / 2, -b / 2, 0], [h, b, length + 1.5]) + cube([-(slot / 2 + h), -b / 2, 0], [h, b, length + 1.5])
    lips = cube([slot / 2 + h, -b / 2, length], [lip, b, 1.5]) + cube([-(slot / 2 + h + lip), -b / 2, length], [lip, b, 1.5])
    return stem + prongs + lips


def flat_hinge(web_h=0.4, gap=1.0, width=30.0) -> Manifold:
    """F4: two trays joined along x by a thin web `gap` long, printed flat."""

    def tray(y):
        return cube([0, y, 0], [width, 20, 8]) - cube([2, y + 2, 2], [width - 4, 16, 8])

    return tray(gap / 2) + tray(-20 - gap / 2) + cube([0, -gap / 2 - 0.1, 0], [width, gap + 0.2, web_h])


def series_hinge(web_h=0.5, gap=1.5, block=3.0, width=20.0) -> Manifold:
    """Two leaves joined by two webs in series with a block between (a two-segment hinge)."""
    e = block / 2 + gap
    leaf_a = cube([0, e, 0], [width, 15, 4])
    leaf_b = cube([0, -e - 15, 0], [width, 15, 4])
    mid = cube([0, -block / 2, 0], [width, block, 4])
    webs = cube([0, block / 2 - 0.1, 0], [width, gap + 0.2, web_h]) + cube([0, -e - 0.1, 0], [width, gap + 0.2, web_h])
    return leaf_a + leaf_b + mid + webs


def c_loop(r_out=5.0, wall=0.8, leaf=20.0, height=10.0) -> Manifold:
    """Two leaves joined by a half ring (a circular living hinge), drawn so the hinge line is Z."""
    r_in = r_out - wall
    ring = CrossSection([sector(r_in, r_out, -math.pi / 2, math.pi / 2, 160)])
    leaf_a = CrossSection.square([leaf, 3.0]).translate([-leaf, r_in])
    leaf_b = CrossSection.square([leaf, 3.0]).translate([-leaf, -r_in - 3.0])
    return (ring + leaf_a + leaf_b).extrude(height)


def serpentine(runs=5, run=20.0, h=1.0, pitch=4.0, height=5.0) -> Manifold:
    """A flat zig-zag spring: `runs` straight runs h thick along x, joined at alternate ends
    by square turns, between two end tabs."""
    parts = []
    for k in range(runs):
        parts.append(CrossSection.square([run, h]).translate([0, k * pitch]))
        if k < runs - 1:
            x = run - h if k % 2 == 0 else 0
            parts.append(CrossSection.square([h, pitch + h]).translate([x, k * pitch]))
    tab_a = CrossSection.square([4, 4]).translate([-4, -1.5])
    tab_b = CrossSection.square([4, 4]).translate([run if (runs - 1) % 2 == 0 else -4, (runs - 1) * pitch - 1.5])
    return CrossSection.batch_boolean(parts + [tab_a, tab_b], __import__("manifold3d").OpType.Add).extrude(height)


def torsion_rocker(round_bar=True, d=2.0, free=7.0) -> Manifold:
    """A rocker plate on a bar between two supports; the bar is free for `free` mm a side."""
    half = 3.0 + free
    if round_bar:
        bar = Manifold.cylinder(2 * half + 4, d / 2, d / 2, 64).rotate([0, 90, 0]).translate([-half - 2, 0, 5])
    else:
        bar = cube([-half - 2, -d / 2, 5 - d / 2], [2 * half + 4, d, d])
    sup = cube([-half - 5, -3, 0], [5, 6, 10]) + cube([half, -3, 0], [5, 6, 10])
    plate = cube([-3, -3, 4], [6, 12, 2])
    return sup + bar + plate


def boss() -> Manifold:
    """A solid round boss with a bead: a 'snap' with nothing to bend."""
    base = cube([-8, -8, -3], [16, 16, 3])
    post = Manifold.cylinder(4, 3, 3, 96)
    bead = Manifold.cylinder(1, 3.3, 3.3, 96).translate([0, 0, 2.5])
    return base + post + bead


def fin_in_ring(angle_deg=75.0, t=1.0, tip_r=3.8, ring=(6.0, 10.0), height=6.0) -> Manifold:
    """One grip fin standing in a ring: a 1 mm strip from a tip at (tip_r, 0) running
    `angle_deg` off the outward radial into the ring's inner wall, all `height` tall."""
    a = math.radians(angle_deg)
    u = (math.cos(a), math.sin(a))
    n = (-u[1], u[0])
    far = 2 * ring[0]
    strip = [
        (tip_r + n[0] * t / 2, n[1] * t / 2),
        (tip_r + n[0] * t / 2 + far * u[0], n[1] * t / 2 + far * u[1]),
        (tip_r - n[0] * t / 2 + far * u[0], -n[1] * t / 2 + far * u[1]),
        (tip_r - n[0] * t / 2, -n[1] * t / 2),
    ]
    outer = Manifold.cylinder(height, ring[1], ring[1], 180)
    inner = Manifold.cylinder(height + 2, ring[0], ring[0], 180).translate([0, 0, -1])
    fin = CrossSection([strip[::-1]]).extrude(height) ^ outer
    return (outer - inner) + fin
