"""Frozen synthetic useful figures. No project files, probe imports or search inputs."""

import manifold3d as mf
import numpy as np


def neck(diameter=24):
    torso = mf.Manifold.sphere(1, 64).scale([27, 18, 50]).translate([0, 0, 50])
    stem = mf.Manifold.cylinder(28, diameter / 2, diameter / 2, 96).refine_to_length(2).translate([0, 0, 98])
    head = mf.Manifold.sphere(19, 64).translate([0, 0, 141])
    return torso + stem + head


def shoulder(diameter=22):
    torso = mf.Manifold.sphere(1, 64).scale([19, 16, 43]).translate([0, 0, 73])
    head = mf.Manifold.sphere(17, 64).translate([0, 0, 133])
    stem = mf.Manifold.cylinder(27, 8, 8, 64).translate([0, 0, 105])
    base = mf.Manifold.cylinder(40, 14, 14, 64)
    arm = mf.Manifold.cylinder(46, diameter / 2, diameter / 2, 96).rotate([0, 90, 0]).translate([12, 0, 95])
    hand = mf.Manifold.sphere(diameter / 2, 64).translate([58, 0, 95])
    return (torso + head + stem + base + arm + hand).refine_to_length(1.2)


def shoulder_request(diameter=22):
    angles = np.linspace(0, 2 * np.pi, 96, endpoint=False)
    # A third harmonic is nonplanar even on a circular cylinder.
    ring = [[36 + np.sin(3 * a), diameter / 2 * np.cos(a), 95 + diameter / 2 * np.sin(a)] for a in angles]
    return {"curve": [ring], "seeds": [{"at": [58 + diameter / 2, 0, 95]}], "fill": "planar"}
