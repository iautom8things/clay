"""Isolated software fixtures. These boxes/rows are never mechanical or printed evidence.

The two coincident hosts are separate installed identities. Their combined 0.100 kg
at 0.050 m plus the 0.020 kg connector at 0.010 m gives the independent light oracle.
The heavy hosts combine to 0.200 kg at 0.100 m. No admission helper computes expected
force or moment. Caller tests replace only development generation with these boxes.
"""

import copy
import hashlib
import importlib.util
import itertools
import json
from pathlib import Path

import manifold3d as mf
import numpy as np

from clay_py import cut_connectors as cc

LIGHT = (3.530394, .15298374)
HEAVY = (6.472389, .59428299)
PRODUCT = "synthetic_measured_product"

spec = importlib.util.spec_from_file_location("profile_context_fixture", Path(__file__).with_name("context.py"))
context_fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(context_fixture)


class Fixture:
    def __init__(self, folder, *, kind="snap", heavy=False):
        self.folder = Path(folder)
        self.folder.mkdir(parents=True, exist_ok=True)
        self.kind, self.heavy = kind, heavy
        self.placement = dict(cc.profile()["placement"])
        self.file = self.folder / "synthetic-profile.json"
        self.frame = np.column_stack([np.eye(3), np.zeros(3)])
        self.row = json.loads(json.dumps(self.make_row()))
        self.save()

    def development(self, *args, **kwargs):
        # This explicit seam supplies analytic bodies, not a passing geometry witness.
        lo, hi = ([80, -25, -25], [120, 25, 25]) if self.heavy else ([40, -25, -25], [60, 25, 25])
        hosts = [cc.box(lo, hi), cc.box(lo, hi)]
        key = cc.box([0, -10, -25], [20, 10, 25])
        solids = {"key": key, "compressed": key, "cavity": key, "stock": key, "exterior_flatten": mf.Manifold()}
        data = {"joint": self.kind, "profile": "synthetic_analytic_software_fixture", "ready": False,
                "production_apply": False, "complete": False, "geometry_complete": False,
                "context": kwargs["context"].summary() if kwargs.get("context") else {"status": "unbound", "complete": False},
                "connections": [{"hosts": [0, 1], "registration": {"frame": self.frame.tolist()}}]}
        originals = [{"vertices": np.asarray(s.to_mesh64().vert_properties)[:, :3].tolist(),
                      "faces": np.asarray(s.to_mesh64().tri_verts).tolist()} for s in hosts]
        return cc.Development(hosts, [key], data, [solids], original_meshes=originals)

    def artifact(self, filename, data):
        target = self.folder / filename
        target.write_bytes(data)
        return {"file": filename, "sha256": hashlib.sha256(data).hexdigest()}

    def make_row(self):
        record = self.artifact("software-record.txt", b"SYNTHETIC SOFTWARE DATA. No printer, physical specimen or qualification.\n")
        stock_mesh = self.artifact("software-box.stl", cc.printable_mesh(cc.box([-1, -1, -1], [1, 1, 1])).export(file_type="stl"))
        rotations = [list(r) for r in itertools.product((0, 90, 180, 270), repeat=3)]
        orientation = {"rotations_deg": rotations, "axis_tolerance_deg": [.001, .001, .001]}
        section_ids = ["host_0", "host_1", "connector"] + (["latch_0", "latch_1"] if self.kind == "snap" else [])
        sections = [{"id": name, "origin_mm": [0, 0, 0], "axes": np.eye(3).tolist(), "force_n": 6., "moment_nm": .20,
                     "hold_n": 6., "combined": {"kind": "all_direction_combined_box", "force_n": 6., "moment_nm": .20,
                                                "evidence": record}} for name in section_ids]
        return {"schema": 1, "revision": "synthetic-only-v1", "status": "released", "joint": self.kind,
                "family": "synthetic_analytic_software_fixture", "generator_sha256": hashlib.sha256(Path(cc.__file__).read_bytes()).hexdigest(),
                "geometry_sha256": cc.geometry_identity(self.development().solids[0], self.frame),
                "materials": {PRODUCT: {"product": "Synthetic measured polymer", "model_material": PRODUCT,
                                        "density_upper_g_cm3": 1., "evidence": record}},
                "host_materials": [PRODUCT, PRODUCT], "connector_material": PRODUCT,
                "process": {"id": "x1c", "machine": "SYNTHETIC machine", "process": "SYNTHETIC process", "nozzle_mm": .4,
                            "layer_mm": .2, "slicer_sha256": "a" * 64, "recipe_sha256": "b" * 64, "infill_percent": 100,
                            "seam_rule": "SYNTHETIC excluded precision faces", "support_rule": "SYNTHETIC no trapped support", "roof_rule": "SYNTHETIC tested roofs"},
                "orientations": {"hosts": [copy.deepcopy(orientation), copy.deepcopy(orientation)], "connector": copy.deepcopy(orientation)},
                "errors_mm": {axis: [-.05, .05] for axis in ("x", "y", "z", "first_layer_x", "first_layer_y", "first_layer_z")},
                "error_evidence": record,
                "stock": [{"solid": stock_mesh, "origin_mm": [0, 0, 0], "axes": np.eye(3).tolist(),
                           "ledge_mm": 1., "root_mm": 1., "window_ligament_mm": 1., "free_edge_mm": 1.} for _ in range(2)],
                "tool": {"id": "synthetic_tool", "revision": "synthetic-v1", "reaction_method": "SYNTHETIC holding fixture",
                         "mesh": stock_mesh, "reaction_mesh": stock_mesh, "window_mesh": stock_mesh,
                         "reach_mm": [0., 4.], "stroke_mm": [1., 2.], "required_stroke_mm": .9,
                         "actuation_n_max": 10., "reaction_n_max": 10., "window_origin_mm": [0, 0, 0], "window_axes": np.eye(3).tolist()},
                "environment": {"temperature_c": [18., 25.], "moisture_percent": [0., 1.], "dwell_hours": 24., "conditioning": "synthetic-dry"},
                "repair": {"method": "SYNTHETIC no physical method", "revision": "synthetic-v1", "evidence": record},
                "evidence": {"package": record, "record": record, "calibration": record,
                             "specimen_ids": ["SYNTHETIC-NOT-A-SPECIMEN"], "reviewer": "synthetic test", "date": "2026-10-21"},
                "capacities": {"basis": "raw_measured", "insertion_n_max": 10., "extraction_n_max": 10., "catch_mode": "printed_positive_catch",
                               "tight_strain": .01, "material_strain_limit": .02, "predicted_insertion_n": 10., "analytical_hold_n": None,
                               "host_wear": {"maximum_mm": .01, "limit_mm": .05, "evidence": record}, "evidence": record, "sections": sections}}

    def save(self):
        self.file.write_text(json.dumps({"qualified_processes": [self.row], "placement": self.placement}))

    def bind(self, req, *, copies=None, participants=(), joints=()):
        req["inputs"]["object"]["print"]["material"] = PRODUCT
        req["inputs"]["object"]["material"] = PRODUCT
        req["context"]["printer"] = {**req["context"]["printer"], **self.row["process"]}
        snapshot = context_fixture.bind(req, copies=copies, participants=participants, joints=joints)
        snapshot["mechanics"]["materials"] = {PRODUCT: {"strain_once": .02}}
        snapshot["setup"].update(connector_material=PRODUCT,
                                  environment={"temperature_c": 20., "moisture_percent": .5, "conditioning": "synthetic-dry"})
        context_fixture.save(req, snapshot)
        return snapshot

    def request(self):
        source = self.folder / "original.stl"
        # If counted alongside replacement bodies this distinct source invalidates the oracle.
        cc.export_solid(cc.box([-50, -50, -50], [50, 50, 50]), source)
        return {"inputs": {"object": {"id": "source", "stl": str(source), "print": {}}}, "run_id": "synthetic",
                "plugin": {"id": "split"}, "params": {"joint": self.kind}, "out_dir": str(self.folder / "out"),
                "context": {"printer": {"id": "x1c"}, "fit": {}}}

    def assess(self, req):
        context = cc.load_context(req)
        development = self.development(context=context)
        folder = Path(req["out_dir"])
        folder.mkdir(parents=True, exist_ok=True)
        outputs = []
        for i, host in enumerate(development.hosts):
            filename = f"piece_{i + 1}.stl"
            cc.export_solid(host, folder / filename)
            outputs.append({"type": "mesh", "name": "piece", "file": filename, "print": {"rotate": [0, 0, 0]}})
        if not development.original_meshes:
            development.original_meshes = [{"vertices": np.asarray(s.to_mesh64().vert_properties)[:, :3].tolist(),
                                           "faces": np.asarray(s.to_mesh64().tri_verts).tolist()} for s in development.original_hosts]
        outputs += cc.write_development(development, folder, context=context)
        cc.bind_artifacts(development, outputs, folder, req["inputs"]["object"]["stl"])
        return cc.assess_profile_load(development, context, outputs, out_dir=folder,
                                      budget=cc.Budget(limits=dict(self.placement))), development, outputs
