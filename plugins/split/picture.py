"""The plan picture: the pieces pulled apart with their dowels or pins between them, each cut
numbered, drawn with clay_py.look so it matches Clay's other pictures."""

from __future__ import annotations

import os

import numpy as np
import trimesh

import connectors as cn
import splitter as sp
from clay_py import look

EXPLODE = 0.6
PIN_COLOUR = "#64748b"


def draw(meshes, files: list[str], contacts, planes, ids, work_dir: str, out: str) -> str:
    centres = [np.mean(sp.bounds(m), axis=0) for m in meshes]
    middle = np.mean(sp.bounds_all(meshes), axis=0)
    shift = [(c - middle) * EXPLODE for c in centres]
    specs = []
    for i, f in enumerate(files):
        specs.append({"id": ids[i], "label": ids[i], "stl": f, "matrix": _move(shift[i]).ravel().tolist(),
                      "color": look.PALETTE[i % len(look.PALETTE)]})
    markers, notes, pins = [], [], {}
    for c in contacts:
        between = (shift[c.a] + shift[c.b]) / 2
        u, v, n = c.plane.basis()
        for pin in (p for p in c.connectors if isinstance(p, cn.Pin)):
            frame = np.eye(4)
            frame[:3, :3] = np.column_stack([u, v, n])
            frame[:3, 3] = c.plane.to_object(*pin.xy) + between
            rod = trimesh.creation.cylinder(radius=pin.hole_d / 2 - 0.05, height=pin.length, sections=24)
            rod.apply_transform(frame)
            pins.setdefault(_pin_label(pin), []).append(rod)
        for mag in (m for m in c.connectors if isinstance(m, cn.Magnet)):
            frame = np.eye(4)
            frame[:3, :3] = np.column_stack([u, v, n])
            frame[:3, 3] = c.plane.to_object(*mag.xy) + between
            disc = trimesh.creation.cylinder(radius=mag.diameter / 2, height=2 * mag.depth, sections=24)
            disc.apply_transform(frame)
            pins.setdefault(f"{mag.diameter:g} x {mag.depth:g} mm magnet pair", []).append(disc)
        region = c.region.centroid
        markers.append({"at": (c.plane.to_object(region.x, region.y) + between).tolist(), "label": str(c.cut + 1), "color": "#111827"})
    for k, (label, rods) in enumerate(sorted(pins.items())):
        path = os.path.join(work_dir, f"plan_pins_{k}.stl")
        trimesh.util.concatenate(rods).export(path)
        specs.append({"id": f"pins_{k}", "label": f"{len(rods)} x {label}", "stl": path, "color": PIN_COLOUR})
    for k, plane in enumerate(planes):
        mine = [c for c in contacts if c.cut == k]
        what = sorted({_joins(c) for c in mine})
        notes.append(f"Cut {k + 1} at {plane.label()}: {'; '.join(what) or 'glue'}.")
    objs = look.load_objects(specs)
    look.render(objs, look._views([{"title": "Plan", "azimuth": -60, "elevation": 30}]), out, size=(1000, 1000), markers=markers, notes=notes)
    return out


def _move(t) -> np.ndarray:
    m = np.eye(4)
    m[:3, 3] = t
    return m


def _pin_label(pin) -> str:
    if pin.item == cn.PIN:
        return f"filament pin {pin.length:g} mm"
    return f"{pin.item.split('_')[1]} x {pin.length:g} mm dowel"


def _joins(c) -> str:
    pins = [p for p in c.connectors if isinstance(p, cn.Pin)]
    keys = [k for k in c.connectors if isinstance(k, cn.Key)]
    mags = [m for m in c.connectors if isinstance(m, cn.Magnet)]
    pegs = [p for p in c.connectors if isinstance(p, cn.Pentagon)]
    if pins:
        return f"{len(pins)} x {_pin_label(pins[0])}"
    if mags:
        m = mags[0]
        return f"{len(mags)} x {m.diameter:g}x{m.depth:g} mm magnet pair{'s' * (len(mags) > 1)}"
    if pegs:
        return f"{len(pegs)} keyed pentagonal peg{'s' * (len(pegs) > 1)}"
    if keys:
        return f"{len(keys)} {'dovetail key' if keys[0].kind == 'dovetail' else 'jigsaw tab'}{'s' * (len(keys) > 1)}"
    return "glue"
