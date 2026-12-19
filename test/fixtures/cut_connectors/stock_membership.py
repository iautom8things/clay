"""Synthetic containment software data, never qualified connector or printer evidence.

Original hosts are 180 mm3 each. Required original stock is 48 mm3; its planned
4 mm3 cavity leaves 44 mm3 of required final stock and a 176 mm3 final host.
Expected missing volumes in tests are hand-calculated cuboid volumes.
"""

import copy
import importlib.util
import json
from pathlib import Path

import manifold3d as mf
import numpy as np
from scipy.spatial.transform import Rotation

from clay_py import cut_connectors as cc

spec = importlib.util.spec_from_file_location("stock_profile_fixture", Path(__file__).with_name("profile_load.py"))
profile_fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(profile_fixture)


def shapes():
    original = cc.box([-5, -3, 0], [0, 3, 6])
    required = cc.box([-4, -2, 1], [-1, 2, 5])
    cavity = cc.box([-3, -1, 3], [-2, 1, 5])
    return original, required, cavity


class Fixture(profile_fixture.Fixture):
    def development(self, *args, **kwargs):
        original, required, cavity = shapes()
        originals = [original, original.mirror([1, 0, 0])]
        hosts = [original - cavity, (original - cavity).mirror([1, 0, 0])]
        key = cc.box([-1, -.5, -.5], [1, .5, .5])
        solids = {"key": key, "compressed": key, "cavity": cavity + cavity.mirror([1, 0, 0]),
                  "stock": required + required.mirror([1, 0, 0]), "exterior_flatten": mf.Manifold()}
        solids = {name: solid.transform(self.frame) for name, solid in solids.items()}
        data = {"joint": self.kind, "profile": "synthetic_analytic_software_fixture", "ready": False,
                "production_apply": False, "complete": False, "geometry_complete": False,
                "context": kwargs["context"].summary() if kwargs.get("context") else {"status": "unbound", "complete": False},
                "connections": [{"hosts": [0, 1], "registration": {"frame": self.frame.tolist()}}]}
        return cc.Development([s.transform(self.frame) for s in hosts], [solids["key"]], data, [solids],
                              [s.transform(self.frame) for s in originals])

    def mesh(self, name, solid):
        return self.artifact(name, cc.printable_mesh(solid).export(file_type="stl"))

    def make_row(self):
        row = super().make_row()
        row["errors_mm"] = {axis: [0., 0.] for axis in cc.STOCK_ERRORS}
        _, required, cavity = shapes()
        row["stock"] = []
        for side in range(2):
            original = required if side == 0 else required.mirror([1, 0, 0])
            final = required - cavity if side == 0 else (required - cavity).mirror([1, 0, 0])
            original_file = self.mesh(f"synthetic-original-{side}.stl", original)
            final_file = self.mesh(f"synthetic-final-{side}.stl", final)
            host = {"solid": original_file, "origin_mm": [0, 0, 0], "axes": np.eye(3).tolist(),
                    **{field: 1. for field in cc.STOCK_BOUNDS}}
            host["membership"] = {"units": "mm", "origin_mm": [0, 0, 0], "axes": np.eye(3).tolist(),
                                  "corners": [{"errors_mm": {axis: 0. for axis in cc.STOCK_ERRORS},
                                               "original": original_file, "final": final_file,
                                               "bounds": {field: {"minimum_mm": 1., "solid": final_file}
                                                          for field in cc.STOCK_BOUNDS}}]}
            row["stock"].append(host)
        return row

    def add_directional_corner(self):
        self.row["errors_mm"]["x"] = [0., .25]
        _, _, cavity = shapes()
        extended = cc.box([-4, -2, 1], [-.75, 2, 5])
        for side, host in enumerate(self.row["stock"]):
            original = extended if side == 0 else extended.mirror([1, 0, 0])
            final = extended - cavity if side == 0 else (extended - cavity).mirror([1, 0, 0])
            corner = copy.deepcopy(host["membership"]["corners"][0])
            corner["errors_mm"]["x"] = .25
            corner["original"] = self.mesh(f"synthetic-loose-original-{side}.stl", original)
            corner["final"] = self.mesh(f"synthetic-loose-final-{side}.stl", final)
            host["membership"]["corners"].append(corner)
        self.save()

    def assess_development(self, req, development):
        # Isolated exact containment controls keep their pre-export analytic inputs.
        # Actual-main tests exercise final-byte membership through the owned worker.
        load = cc._service_load(self.row, development, cc.load_context(req))
        development.data["profile_load"] = {"status": "passed" if load["passed"] else "refused", "load": load,
                                             "complete": False, "ready": False, "production_apply": False}
        return cc._assess_stock(self.row, development)


class ActualFixture(profile_fixture.Fixture):
    """Supply only synthetic table data; both mains still generate their actual solids."""

    def __init__(self, folder, kind, plan):
        self.table = cc.profile()
        super().__init__(folder, kind=kind)
        data = plan["data"]["connector_development"]
        self.row["family"] = data["profile"]
        geometry = cc.h_key() if kind == "snap" else cc.press_plug()
        self.row["geometry_sha256"] = cc.geometry_identity(geometry, self.frame)
        registration = np.asarray(data["connections"][0]["registration"]["frame"])
        emitted = cc.orient.rotation(plan["outputs"][2]["print"]["rotate"])
        self.row["orientations"]["connector"]["rotations_deg"] = [Rotation.from_matrix(emitted @ registration[:, :3]).as_euler("xyz", degrees=True).tolist()]
        self.row["errors_mm"] = {axis: [0., 0.] for axis in cc.STOCK_ERRORS}
        self.row["stock"] = []
        # These explicit floor boxes exercise containment, not physical stock minima.
        original = cc.box([-8, -1, 4], [-6, 1, 4.5]) if kind == "snap" else cc.box([-10, -.5, 2], [-9, .5, 2.25])
        final = cc.box([-7.75, -.75, 4.125], [-6.25, .75, 4.375]) if kind == "snap" else cc.box([-9.875, -.375, 2.0625], [-9.125, .375, 2.1875])
        for side in range(2):
            before = original if side == 0 else original.mirror([1, 0, 0])
            after = final if side == 0 else final.mirror([1, 0, 0])
            before_file = self.artifact(f"synthetic-caller-original-{side}.stl", cc.printable_mesh(before).export(file_type="stl"))
            after_file = self.artifact(f"synthetic-caller-final-{side}.stl", cc.printable_mesh(after).export(file_type="stl"))
            host = {"solid": before_file, "origin_mm": [0, 0, 0], "axes": np.eye(3).tolist(),
                    **{field: 1. for field in cc.STOCK_BOUNDS}}
            host["membership"] = {"units": "mm", "origin_mm": [0, 0, 0], "axes": np.eye(3).tolist(),
                                  "corners": [{"errors_mm": {axis: 0. for axis in cc.STOCK_ERRORS},
                                               "original": before_file, "final": after_file,
                                               "bounds": {field: {"minimum_mm": 1., "solid": after_file} for field in cc.STOCK_BOUNDS}}]}
            self.row["stock"].append(host)
            self.row["orientations"]["hosts"][side]["rotations_deg"] = [plan["outputs"][side]["print"]["rotate"]]
        self.save()

    def save(self):
        self.file.write_text(json.dumps({**self.table, "qualified_processes": [self.row]}))
