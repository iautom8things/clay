"""Fixed development cut connectors. Geometry is not a manufacturing release.

Both plugins use the same solids, actual-cap registration and finite search. These
plans deliberately cannot Apply until the later admission and printed gates exist.
"""

from __future__ import annotations

import hashlib
import copy
import itertools
import json
import math
import time
from dataclasses import dataclass, field
from datetime import date
from functools import lru_cache
from pathlib import Path

import manifold3d as mf
import numpy as np
import shapely

from clay_py import caps, orient
from clay_py.events import UserError
from clay_py.negative import hull, hull_volume, minkowski_sweep, to_trimesh
from clay_py.mechanics_world import load_bodies, load_exact_solid

PROFILE_FILE = Path(__file__).parent / "data/cut_connector_profiles/development-v1.json"
JOINTS = ("glue", "press", "snap", "none")
VOLUME_TOL = 1e-5
STOCK_ERRORS = ("x", "y", "z", "first_layer_x", "first_layer_y", "first_layer_z")
STOCK_BOUNDS = ("ledge_mm", "root_mm", "backing_mm", "receiver_mm", "window_ligament_mm", "free_edge_mm")


@dataclass
class Context:
    snapshot: dict
    bodies: dict
    source: mf.Manifold
    sha256: str

    def summary(self):
        return {"status": "bound", "sha256": self.sha256, "geometry_captured": True,
                "complete": False, "source": self.snapshot["source"],
                "participants": [{"id": b.id, "accuracy": b.accuracy, "triangles": b.local.num_tri(),
                                  "copies": [m.ravel().tolist() for m in b.copies]}
                                 for b in self.bodies.values()]}


def _context_require(condition, message):
    if not condition:
        raise UserError(f"Invalid cut context: {message}.")


def _context_matrix(values, label):
    try:
        a = np.asarray(values)
        _context_require(a.shape in ((16,), (4, 4)) and a.dtype.kind in "iuf", f"{label} needs 16 numbers")
        m = a.astype(np.float64).reshape(4, 4)
    except (ValueError, TypeError) as error:
        raise UserError(f"Invalid cut context: {label} needs 16 numbers.") from error
    _context_require(np.isfinite(m).all() and np.array_equal(m[3], [0, 0, 0, 1]), f"{label} is not finite affine")
    determinant = np.linalg.det(m[:3, :3])
    _context_require(np.isfinite(determinant) and determinant != 0, f"{label} is singular")
    return m


def load_context(req) -> Context | None:
    """Bind a host snapshot before geometry generation. Standalone requests stay unbound."""
    if "cut_connectors" not in req.get("context", {}):
        return None
    try:
        return _load_context(req)
    except UserError:
        raise
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError) as error:
        raise UserError(f"Invalid cut context: {error}.") from error


def _load_context(req):
    binding = req["context"]["cut_connectors"]
    path = Path(binding["path"]).resolve(strict=True)
    # Context and every mesh must belong to this run's in/, not the live cache.
    owned = Path(req["out_dir"]).resolve().parent / "in"
    _context_require(path.is_relative_to(owned.resolve()), "snapshot is outside run inputs")
    raw = path.read_bytes()
    sha = hashlib.sha256(raw).hexdigest()
    _context_require(sha == binding["sha256"], "snapshot hash changed")
    snapshot = json.loads(raw)
    obj = req["inputs"]["object"]
    _context_require(snapshot["schema_version"] == 1 and snapshot["complete"] is False, "unsupported snapshot")
    _context_require(snapshot["run_id"] == req["run_id"] and snapshot["plugin_id"] == req["plugin"]["id"], "run identity changed")
    _context_require(snapshot["params"] == req["params"], "cut request changed")
    source = snapshot["source"]
    _context_require(source["input"] == obj, "source input changed")
    _context_require(source["id"] == obj["id"] and source["sha256"] == obj["sha256"], "source identity changed")
    _context_require(source["input_matrix"] == obj["matrix"], "input transform changed")
    m = _context_matrix(source["matrix"], "source matrix")
    _context_require(np.allclose(m, _context_matrix(obj["matrix"], "input matrix"), atol=5.1e-7, rtol=0), "source transform changed")
    _context_require(isinstance(source["copies"], list) and len(source["copies"]) > 0, "source copies missing")
    for i, copy in enumerate(source["copies"]):
        _context_matrix(copy, f"source copy {i}")

    def geometry(row):
        mesh = Path(row["stl"]).resolve(strict=True)
        _context_require(mesh.is_relative_to(owned.resolve()), f"{row['id']} geometry is outside run inputs")
        _context_require(hashlib.sha256(mesh.read_bytes()).hexdigest() == row["sha256"], f"{row['id']} geometry hash changed")
        return mesh

    source_path = geometry(source)
    _context_require(source_path == Path(obj["stl"]).resolve(strict=True), "source path changed")
    setup = snapshot["setup"]
    _context_require(setup["fit"] == req["context"]["fit"], "fit setup changed")
    _context_require(all(setup["printer"].get(k) == v for k, v in req["context"]["printer"].items()), "printer setup changed")
    objects = snapshot["scene"]["objects"]
    by_id = {o["id"]: o for o in objects}
    _context_require(len(by_id) == len(objects) and source["id"] in by_id, "scene identity changed")
    jointed = {j.get(end) for j in snapshot["scene"]["joints"] for end in ("a", "b")}
    expected = {o["id"] for o in objects if (o["role"] in ("part", "hardware", "context") or
                o["role"] == "fixture" and o["id"] in jointed) and not (o.get("print") or {}).get("test", False)}
    spec = snapshot["mechanics"]
    rows = spec["bodies"]
    _context_require(len(rows) == len(expected) and {b["id"] for b in rows} == expected, "participant list changed")
    for body in rows:
        oid = body["id"]
        _context_require(body["object"] == by_id[oid] and body["role"] == by_id[oid]["role"], f"{oid} identity changed")
        _context_require(body["accuracy"] == "exact", f"{oid} is not exact")
        _context_require(body["material"] == (by_id[oid].get("print") or {}).get("material", "pla"), f"{oid} material changed")
        _context_require(isinstance(body["copies"], list) and len(body["copies"]) > 0, f"{oid} copies missing")
        for i, copy in enumerate(body["copies"]):
            _context_matrix(copy, f"{oid} copy {i}")
        if oid == source["id"]:
            _context_require(body["copies"] == source["copies"] and body["sha256"] == source["sha256"], "source body changed")
        if body["status"] == "captured":
            geometry(body)
    missing = [{"id": b["id"], "status": b["status"], "error": b.get("error")} for b in rows if b["status"] != "captured"]
    if missing or snapshot["geometry_captured"] is not True or snapshot["issues"]:
        raise caps.Refusal("cut_context_incomplete", "Cut context incomplete: " + ", ".join(f"{b['id']} ({b['status']})" for b in missing),
                           context={"status": "incomplete", "complete": False, "issues": missing})
    bodies = load_bodies(spec, {}, accuracy="exact")
    solid = bodies[source["id"]].local if source["id"] in bodies else load_exact_solid(source_path)
    return Context(snapshot, bodies, solid, sha)


def profile() -> dict:
    return json.loads(PROFILE_FILE.read_text())


class _ProfileUnavailable(Exception):
    def __init__(self, stage, field, value, bound):
        self.reason = {"stage": stage, "field": field, "value": _reported(value), "bound": _reported(bound)}


def _reported(value):
    if type(value) is int and not _number(value):
        return f"integer outside supported finite range ({value.bit_length()} bits)"
    if isinstance(value, float) and not math.isfinite(value):
        return str(value)
    if isinstance(value, list):
        return [_reported(v) for v in value]
    if isinstance(value, dict):
        return {k: _reported(v) for k, v in value.items()}
    return value


def _need(condition, stage, field, value, bound):
    if not condition:
        raise _ProfileUnavailable(stage, field, value, bound)


def _number(value):
    if type(value) not in (int, float):
        return False
    try:
        return math.isfinite(value)
    except OverflowError:
        return False


def _positive(value):
    return _number(value) and value > 0


def _vector(value, size=3):
    return isinstance(value, list) and len(value) == size and all(_number(v) for v in value)


def _interval(value):
    return _vector(value, 2) and value[0] <= value[1]


def _axes(value, field):
    _need(isinstance(value, list) and len(value) == 3 and all(_vector(row) for row in value),
          "profile", field, value, "3x3 finite numeric frame, without strings or booleans")
    matrix = np.asarray(value, float)
    _need(np.allclose(matrix.T @ matrix, np.eye(3), atol=1e-9),
          "profile", field, value, "orthonormal control frame")
    return matrix


def _finite_profile(value, field="row"):
    if type(value) in (int, float):
        _need(_number(value), "profile", field, value, "supported finite numeric value")
    elif isinstance(value, dict):
        for key, item in value.items():
            _finite_profile(item, key if field == "row" else f"{field}.{key}")
    elif isinstance(value, list):
        for i, item in enumerate(value):
            _finite_profile(item, f"{field}.{i}")


def _fields(record, allowed, field):
    _need(isinstance(record, dict), "profile", field, record, "finite profile record")
    for key in record:
        _need(key in allowed, "profile", f"{field}.{key}", record[key], {"supported_fields": sorted(allowed)})


def _text(value):
    return isinstance(value, str) and bool(value.strip())


def _sha256(value):
    return isinstance(value, str) and len(value) == 64 and all(c in "0123456789abcdef" for c in value)


def _artifact(record, field):
    _fields(record, {"file", "sha256"}, field)
    root = PROFILE_FILE.parent.resolve()
    filename, sha = record.get("file"), record.get("sha256")
    _need(_text(filename) and _sha256(sha), "profile", field, record, "file and SHA256")
    target = (root / filename).resolve()
    _need(target.is_relative_to(root) and target.is_file(), "profile", field, filename, "owned profile artifact")
    _need(hashlib.sha256(target.read_bytes()).hexdigest() == sha, "profile", field + ".sha256", sha, "actual artifact SHA256")
    return target


def geometry_identity(solids, frame):
    """Canonical geometry identity; installed/exported bytes have separate hashes."""
    m = np.eye(4)
    m[:3] = np.asarray(frame, float)
    inverse = np.linalg.inv(m)
    hashes = {}
    for name in ("key", "compressed", "cavity", "stock"):
        mesh = solids[name].to_mesh64()
        points = np.asarray(mesh.vert_properties[:, :3]) @ inverse[:3, :3].T + inverse[:3, 3]
        # Undoing a rigid placement may leave arithmetic noise below a picometre.
        points = np.round(points, 9) + 0.0
        hashes[name] = hashlib.sha256(np.asarray(points, "<f8").tobytes() +
                                      np.asarray(mesh.tri_verts, "<u8").tobytes()).hexdigest()
    return hashes


def _rotation_match(rotation, allowed, tolerance, frame=None):
    if not _vector(rotation) or not isinstance(allowed, list) or not allowed or not _vector(tolerance):
        return False
    if any(v < 0 or v > 2 for v in tolerance) or not all(_vector(r) for r in allowed):
        return False
    actual = orient.rotation(rotation)
    if frame is not None:
        actual = actual @ frame
    return any(np.all(np.degrees(np.arccos(np.clip(np.sum(actual * orient.rotation(r), axis=0), -1, 1)))
                      <= np.asarray(tolerance) + 1e-9) for r in allowed)


def _validate_profile(row, development, context, outputs, *, load_geometry=True):
    _finite_profile(row)
    kind = development.data["joint"]
    _need(type(row.get("schema")) is int, "profile", "schema", row.get("schema"), 1)
    for field, expected in (("schema", 1), ("status", "released"), ("joint", kind),
                            ("family", development.data["profile"])):
        _need(row.get(field) == expected, "profile", field, row.get(field), expected)
    _need(_text(row.get("revision")), "profile", "revision", row.get("revision"), "immutable revision")
    generator = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    _need(row.get("generator_sha256") == generator, "profile", "generator_sha256", row.get("generator_sha256"), generator)
    for i, (solids, connection) in enumerate(zip(development.solids, development.data["connections"], strict=True)):
        actual = geometry_identity(solids, connection["registration"]["frame"])
        _need(row.get("geometry_sha256") == actual, "profile", f"connections.{i}.geometry_sha256", actual, row.get("geometry_sha256"))

    materials = row["materials"]
    _need(isinstance(materials, dict) and bool(materials), "profile", "materials", materials, "named products and measured density upper bounds")
    for name, material in materials.items():
        _need(name != "pla" and _text(name) and _text(material.get("product")) and material["product"].lower() != "pla",
              "profile", f"materials.{name}.product", material.get("product"), "explicit material product, never generic pla")
        _need(_positive(material.get("density_upper_g_cm3")), "profile", f"materials.{name}.density_upper_g_cm3",
              material.get("density_upper_g_cm3"), "positive measured upper bound")
        _artifact(material.get("evidence"), f"materials.{name}.evidence")

    process = row["process"]
    for field in ("id", "machine", "process", "slicer_sha256", "recipe_sha256", "seam_rule", "support_rule", "roof_rule"):
        _need(_text(process.get(field)), "profile", "process." + field, process.get(field), "explicit tested recipe")
    for field in ("slicer_sha256", "recipe_sha256"):
        _need(_sha256(process.get(field)), "profile", "process." + field, process.get(field), "SHA256")
    for field in ("nozzle_mm", "layer_mm"):
        _need(_positive(process.get(field)), "profile", "process." + field, process.get(field), "positive mm")
    _need(process.get("infill_percent") == 100, "profile", "process.infill_percent", process.get("infill_percent"), 100)
    printer = context.snapshot["setup"]["printer"]
    for field, expected in process.items():
        _need(printer.get(field) == expected, "setup", "printer." + field, printer.get(field), expected)

    errors = row["errors_mm"]
    for axis in ("x", "y", "z", "first_layer_x", "first_layer_y", "first_layer_z"):
        _need(_interval(errors.get(axis)), "profile", "errors_mm." + axis, errors.get(axis), "measured finite [lower,upper] mm")
    _artifact(row.get("error_evidence"), "error_evidence")

    stock = row["stock"]
    _need(isinstance(stock, list) and len(stock) == 2, "profile", "stock", stock, "two qualified host stock records")
    for i, host in enumerate(stock):
        target = _artifact(host.get("solid"), f"stock.{i}.solid")
        if load_geometry:
            load_exact_solid(target)
        _need(_vector(host.get("origin_mm")), "profile", f"stock.{i}.origin_mm", host.get("origin_mm"), "control origin in canonical key mm")
        _axes(host.get("axes"), f"stock.{i}.axes")
        for field in ("ledge_mm", "root_mm", "window_ligament_mm", "free_edge_mm"):
            _need(_positive(host.get(field)), "profile", f"stock.{i}.{field}", host.get(field), "positive qualified minimum mm")
    tool = row["tool"]
    for field in ("id", "revision", "reaction_method"):
        _need(_text(tool.get(field)), "profile", "tool." + field, tool.get(field), "qualified tool and holding method")
    for field in ("mesh", "reaction_mesh", "window_mesh"):
        target = _artifact(tool.get(field), "tool." + field)
        if load_geometry:
            load_exact_solid(target)
    for field in ("reach_mm", "stroke_mm"):
        _need(_interval(tool.get(field)) and tool[field][0] >= 0 and tool[field][1] > 0,
              "profile", "tool." + field, tool.get(field), "measured nonnegative interval mm")
    for field in ("required_stroke_mm", "actuation_n_max", "reaction_n_max"):
        _need(_positive(tool.get(field)), "profile", "tool." + field, tool.get(field), "positive measured requirement/bound")
    _need(tool["stroke_mm"][0] >= tool["required_stroke_mm"], "profile", "tool.stroke_mm", tool["stroke_mm"], tool["required_stroke_mm"])
    _need(_vector(tool.get("window_origin_mm")), "profile", "tool.window_origin_mm", tool.get("window_origin_mm"), "canonical window origin mm")
    _axes(tool.get("window_axes"), "tool.window_axes")

    environment = row["environment"]
    for field in ("temperature_c", "moisture_percent"):
        _need(_interval(environment.get(field)), "profile", "environment." + field, environment.get(field), "measured closed interval")
        actual = context.snapshot["setup"].get("environment", {}).get(field)
        _need(_number(actual) and environment[field][0] <= actual <= environment[field][1], "setup", "environment." + field, actual, environment[field])
    _need(_positive(environment.get("dwell_hours")) and environment["dwell_hours"] >= 24, "profile", "environment.dwell_hours", environment.get("dwell_hours"), "measured seated dwell >=24 hours")
    _need(_text(environment.get("conditioning")), "profile", "environment.conditioning", environment.get("conditioning"), "measured conditioning")
    _need(context.snapshot["setup"].get("environment", {}).get("conditioning") == environment["conditioning"],
          "setup", "environment.conditioning", context.snapshot["setup"].get("environment", {}).get("conditioning"), environment["conditioning"])
    _need(_text(row["repair"].get("method")) and _text(row["repair"].get("revision")), "profile", "repair", row["repair"], "qualified method and revision")
    _artifact(row["repair"].get("evidence"), "repair.evidence")
    evidence = row["evidence"]
    for field in ("package", "record", "calibration"):
        _artifact(evidence.get(field), "evidence." + field)
    _need(isinstance(evidence.get("specimen_ids"), list) and bool(evidence["specimen_ids"]) and all(_text(v) for v in evidence["specimen_ids"]),
          "profile", "evidence.specimen_ids", evidence.get("specimen_ids"), "traceable specimens, including failures")
    for field in ("reviewer", "date"):
        _need(_text(evidence.get(field)), "profile", "evidence." + field, evidence.get(field), "qualification record")
    try:
        date.fromisoformat(evidence["date"])
    except ValueError:
        _need(False, "profile", "evidence.date", evidence["date"], "ISO calendar date")

    capacities = row["capacities"]
    _fields(capacities, {"basis", "insertion_n_max", "extraction_n_max", "catch_mode", "tight_strain",
                         "material_strain_limit", "predicted_insertion_n", "analytical_hold_n", "host_wear",
                         "evidence", "sections"}, "capacities")
    _need(capacities.get("basis") == "raw_measured", "profile", "capacities.basis", capacities.get("basis"), "raw_measured")
    if kind == "press" or "host_wear" in capacities:
        wear = capacities.get("host_wear")
        _fields(wear, {"maximum_mm", "limit_mm", "evidence"}, "capacities.host_wear")
        _need(_number(wear.get("maximum_mm")) and wear["maximum_mm"] >= 0 and _positive(wear.get("limit_mm")) and wear["maximum_mm"] <= wear["limit_mm"],
              "profile", "capacities.host_wear", wear, "independent measured Press wear within qualified bound")
        _artifact(wear.get("evidence"), "capacities.host_wear.evidence")
    for field in ("insertion_n_max", "extraction_n_max"):
        _need(_positive(capacities.get(field)), "profile", "capacities." + field, capacities.get(field), "positive measured N")
    _need(capacities["insertion_n_max"] <= 40, "capacity", "insertion_n_max", capacities["insertion_n_max"], 40)
    if kind == "snap":
        mode = capacities.get("catch_mode")
        _need(mode in ("finite_ramp", "printed_positive_catch"), "profile", "capacities.catch_mode", mode, "finite_ramp or printed_positive_catch")
        for field in ("tight_strain", "material_strain_limit", "predicted_insertion_n"):
            _need(_positive(capacities.get(field)), "profile", "capacities." + field, capacities.get(field), "finite analytical screen")
        material = materials.get(row.get("connector_material"), {})
        model = material.get("model_material")
        applicable = context.snapshot["mechanics"].get("materials", {}).get(model, {}).get("strain_once")
        _need(model == row.get("connector_material") and _positive(applicable) and capacities["material_strain_limit"] == applicable,
              "profile", "capacities.material_strain_limit", capacities["material_strain_limit"],
              {"model_material": model, "applicable_strain_once": applicable})
        _need(capacities["tight_strain"] <= .85 * capacities["material_strain_limit"], "capacity", "tight_strain", capacities["tight_strain"], .85 * capacities["material_strain_limit"])
        _need(capacities["predicted_insertion_n"] <= 40, "capacity", "predicted_insertion_n", capacities["predicted_insertion_n"], 40)
        _need((mode == "printed_positive_catch" and capacities.get("analytical_hold_n") is None) or _positive(capacities.get("analytical_hold_n")),
              "profile", "capacities.analytical_hold_n", capacities.get("analytical_hold_n"), "finite hold or explicitly unrated positive catch")
    _artifact(capacities.get("evidence"), "capacities.evidence")
    sections = capacities["sections"]
    expected = {"host_0", "host_1", "connector"} | ({"latch_0", "latch_1"} if kind == "snap" else set())
    _need(isinstance(sections, list) and {s["id"] for s in sections} == expected and len(sections) == len(expected),
          "profile", "capacities.sections", sections, sorted(expected))
    for section in sections:
        name = section["id"]
        _fields(section, {"id", "origin_mm", "axes", "force_n", "moment_nm", "hold_n", "combined"}, "sections." + name)
        _need(_vector(section.get("origin_mm")), "profile", "sections." + name + ".origin_mm", section.get("origin_mm"), "canonical control origin mm")
        _axes(section.get("axes"), "sections." + name + ".axes")
        if name.startswith("host_"):
            _need(section["origin_mm"] == stock[int(name[-1])]["origin_mm"], "profile", "sections." + name + ".origin_mm", section["origin_mm"], stock[int(name[-1])]["origin_mm"])
            _need(section["axes"] == stock[int(name[-1])]["axes"], "profile", "sections." + name + ".axes", section["axes"], stock[int(name[-1])]["axes"])
        for field in ("force_n", "moment_nm", "hold_n"):
            _need(_positive(section.get(field)), "profile", "sections." + name + "." + field, section.get(field), "raw directional lower bound")
        combined = section.get("combined", {})
        _fields(combined, {"kind", "force_n", "moment_nm", "evidence"}, "sections." + name + ".combined")
        _need(combined.get("kind") == "all_direction_combined_box", "profile", "sections." + name + ".combined", combined, "explicit measured all-direction combined box")
        for field in ("force_n", "moment_nm"):
            _need(_positive(combined.get(field)) and combined[field] <= section[field], "profile", "sections." + name + ".combined." + field, combined.get(field), section[field])
        _artifact(combined.get("evidence"), "sections." + name + ".combined.evidence")

    orientations = row["orientations"]
    host_products = row["host_materials"]
    _need(isinstance(host_products, list) and len(host_products) == 2, "profile", "host_materials", host_products, "two named products")
    actual_host = (context.snapshot["source"]["input"].get("print") or {}).get("material")
    _need(actual_host in materials and all(m == actual_host for m in host_products), "setup", "host_materials", actual_host, host_products)
    meshes = [o for o in outputs if o["type"] == "mesh"]
    _need(len(meshes) == len(development.hosts) + len(development.connectors), "setup", "outputs", len(meshes), "every final host and connector")
    for i, connection in enumerate(development.data["connections"]):
        for side, host in enumerate(connection["hosts"]):
            actual_material = (meshes[host].get("print") or {}).get("material", actual_host)
            _need(actual_material == host_products[side], "setup", f"hosts.{host}.material", actual_material, host_products[side])
            rotation = (meshes[host].get("print") or {}).get("rotate")
            setting = orientations["hosts"][side]
            _need(_rotation_match(rotation, setting["rotations_deg"], setting["axis_tolerance_deg"]), "setup", f"hosts.{host}.rotate", rotation, setting)
        output = meshes[len(development.hosts) + i]
        actual_material = (output.get("print") or {}).get("material")
        _need(actual_material in materials and actual_material == row["connector_material"], "setup", f"connectors.{i}.material", actual_material, row["connector_material"])
        rotation = (output.get("print") or {}).get("rotate")
        setting = orientations["connector"]
        frame = np.asarray(connection["registration"]["frame"])
        _need(_rotation_match(rotation, setting["rotations_deg"], setting["axis_tolerance_deg"], frame[:, :3]), "setup", f"connectors.{i}.rotate", rotation, setting)


def _component(context):
    snapshot = context.snapshot
    objects = {o["id"]: o for o in snapshot["scene"]["objects"]}
    tests = {oid for oid, obj in objects.items() if (obj.get("print") or {}).get("test") is True}
    graph = {oid: set() for oid in objects if oid not in tests}
    relations = []
    for joint in snapshot["scene"]["joints"]:
        _need(isinstance(joint, dict), "component", "relation", joint, "raw installed relation record")
        hardware = joint.get("hardware") or []
        endpoints = [joint.get("a"), joint.get("b"), *(hardware if isinstance(hardware, list) else [])]
        endpoints = [v for v in endpoints if _text(v) and v not in tests]
        # Keep the raw record even when an endpoint is missing. Component
        # validation must see what the graph cannot connect.
        relations.append((endpoints, joint))
        for oid in endpoints:
            graph.setdefault(oid, set()).update(v for v in endpoints if v != oid)
    grips = []
    for link in snapshot["mechanics"].get("links", []):
        _need(isinstance(link, dict), "component", "link", link, "captured installed link record")
        if link.get("joint") is None:
            a, b = link.get("a"), link.get("b")
            endpoints = [v for v in (a, b) if _text(v) and v not in tests]
            if (_text(a) and a in tests) or (_text(b) and b in tests):
                continue
            grips.append((endpoints, link))
            for oid in endpoints:
                graph.setdefault(oid, set()).update(v for v in endpoints if v != oid)
    component, todo = set(), [snapshot["source"]["id"]]
    while todo:
        oid = todo.pop()
        if oid not in component:
            component.add(oid)
            todo.extend(graph.get(oid, set()) - component)
    for endpoints, joint in relations:
        if component.intersection(endpoints):
            a, b = joint.get("a"), joint.get("b")
            if len(endpoints) < 2 and ((_text(a) and a in tests) or (_text(b) and b in tests)):
                continue
            field = "relation." + str(joint.get("id"))
            _need(joint.get("type") in ("glue", "screw", "press", "snap", "magnet", "thread", "rests"),
                  "component", field + ".type", joint.get("type"), "known static installed relation")
            _need(_text(a) and _text(b) and a != b and a in objects and b in objects,
                  "component", field + ".endpoints", {"a": a, "b": b}, "two distinct known endpoints")
            hardware = joint.get("hardware")
            _need(hardware is None or (isinstance(hardware, list) and all(_text(v) and v in objects for v in hardware)),
                  "component", field + ".hardware", hardware, "known installed hardware IDs")
    for endpoints, link in grips:
        if component.intersection(endpoints):
            a, b = link.get("a"), link.get("b")
            _need(_text(a) and _text(b) and a != b and a in objects and b in objects,
                  "component", "link.endpoints", {"a": a, "b": b}, "two distinct known installed endpoints")
    for oid in sorted(component):
        _need(oid in objects, "component", "body", oid, "known installed object")
        obj = objects[oid]
        if (obj.get("print") or {}).get("test") is True:
            continue
        _need(oid in context.bodies, "component", "body", oid, "exact captured installed body")
        chain, ancestor = set(), obj
        while ancestor:
            _need(ancestor["id"] not in chain, "component", "parent", ancestor["id"], "acyclic placement chain")
            chain.add(ancestor["id"])
            _need(not ancestor.get("motion"), "component", "motion", ancestor["id"], "supported bounded COM travel enclosure")
            parent = ancestor.get("parent")
            _need(parent is None or parent in objects, "component", "parent", parent, "known placement parent")
            ancestor = objects.get(parent)
    for issue in snapshot["mechanics"].get("issues", []):
        if issue.get("code") == "invalid_joint" and component.intersection(issue.get("objects", [])):
            _need(False, "component", "invalid_joint", issue, "valid installed connectivity")
    return sorted(oid for oid in component if not (objects[oid].get("print") or {}).get("test", False))


def _service_load(row, development, context):
    component = _component(context)
    source = context.snapshot["source"]["id"]
    materials = row["materials"]
    instances = []

    def add(oid, solid, copies, product):
        _need(product in materials, "load", oid + ".material", product, "profile product with measured density upper bound")
        density = materials[product]["density_upper_g_cm3"]
        for i, copy in enumerate(copies):
            placed = solid.transform(np.asarray(copy)[:3])
            volume = placed.volume()
            mesh = to_trimesh(placed)
            com = mesh.center_mass
            _need(placed.status() == mf.Error.NoError and mesh.is_watertight and _positive(volume) and np.isfinite(com).all(),
                  "load", f"{oid}.{i}.geometry", volume, "closed positive exact volume and finite volume COM")
            mass = volume / 1_000_000 * density
            _need(_positive(mass), "load", f"{oid}.{i}.mass_kg", mass, "positive supported finite mass in kg")
            instances.append({"object": oid, "copy": i, "material": product, "volume_mm3": volume,
                              "density_upper_g_cm3": density, "mass_kg": mass,
                              "com_mm": com.tolist()})

    for oid in component:
        if oid != source:
            body = context.bodies[oid]
            add(oid, body.local, body.copies, body.material)
    copies = context.bodies[source].copies
    product = context.snapshot["source"]["input"]["print"]["material"]
    for i, solid in enumerate(development.hosts):
        add(f"@host/{i}", solid, copies, product)
    for i, solid in enumerate(development.connectors):
        add(f"@connector/{i}", solid, copies, row["connector_material"])
    mass = _load_sum((item["mass_kg"] for item in instances), "mass_kg")
    demands = []
    for i, connection in enumerate(development.data["connections"]):
        frame = np.eye(4)
        frame[:3] = connection["registration"]["frame"]
        for copy_index, copy in enumerate(copies):
            for section in row["capacities"]["sections"]:
                origin = (copy @ frame @ np.r_[section["origin_mm"], 1])[:3]
                arms = [float(np.linalg.norm(np.asarray(item["com_mm"]) - origin)) / 1000 for item in instances]
                weighted = _load_sum((item["mass_kg"] * arm for item, arm in zip(instances, arms, strict=True)), "sum_mass_distance_kg_m")
                force, moment = 3 * 9.80665 * mass, 3 * 9.80665 * weighted
                _need(_number(force) and _number(moment), "load", "demand", [force, moment], "finite N and Nm")
                hold = max(5., force) if development.data["joint"] == "snap" else force
                combined = section["combined"]
                passed = force <= combined["force_n"] and moment <= combined["moment_nm"] and hold <= section["hold_n"]
                analytical = row["capacities"].get("analytical_hold_n")
                if development.data["joint"] == "snap" and row["capacities"]["catch_mode"] == "finite_ramp":
                    passed = passed and analytical >= hold
                demands.append({"connection": i, "copy": copy_index, "section": section["id"], "origin_mm": origin.tolist(),
                                "mass_kg": mass, "sum_mass_distance_kg_m": weighted, "force_n": force, "moment_nm": moment,
                                "retention_demand_n": hold, "lever_arms_m": arms, "raw_capacity": section, "passed": passed})
    return {"component": component, "instances": instances, "demands": demands, "safety_factor": 3, "gravity_m_s2": 9.80665,
            "passed": bool(demands) and all(d["passed"] for d in demands)}


def _load_sum(values, field):
    try:
        total = math.fsum(values)
    except OverflowError:
        _need(False, "load", field, "sum overflows supported finite calculation", "supported finite sum")
    _need(_number(total), "load", field, total, "supported finite sum")
    return total


def _stock_frame(connection):
    frame = connection["registration"]["frame"]
    _need(isinstance(frame, list) and len(frame) == 3 and all(_vector(v, 4) for v in frame),
          "stock", "registration.frame", frame, "finite numeric 3x4 actual cap frame")
    axes = _axes([v[:3] for v in frame], "registration.frame")
    return np.column_stack([axes, np.asarray(frame)[:, 3]])


def _stock_hash(solid):
    mesh = solid.to_mesh64()
    return hashlib.sha256(np.asarray(mesh.vert_properties[:, :3], "<f8").tobytes() +
                          np.asarray(mesh.tri_verts, "<u8").tobytes()).hexdigest()


def _stock_corners(host, errors, prefix):
    membership = host.get("membership")
    _fields(membership, {"units", "origin_mm", "axes", "corners"}, prefix + ".membership")
    _need(membership.get("units") == "mm", "stock", prefix + ".membership.units", membership.get("units"), "mm")
    _need(_vector(membership.get("origin_mm")), "stock", prefix + ".membership.origin_mm", membership.get("origin_mm"), "numeric control origin mm")
    _axes(membership.get("axes"), prefix + ".membership.axes")
    for field in ("origin_mm", "axes"):
        _need(membership.get(field) == host[field], "stock", prefix + ".membership." + field,
              membership.get(field), host[field])
    for name in STOCK_BOUNDS:
        _need(_positive(host.get(name)), "stock", prefix + "." + name, host.get(name), "qualified positive minimum mm")
    expected = set(itertools.product(*(sorted(set(errors[axis])) for axis in STOCK_ERRORS)))
    corners = membership.get("corners")
    _need(isinstance(corners, list) and len(corners) == len(expected), "stock", prefix + ".membership.corners",
          len(corners) if isinstance(corners, list) else corners, "every distinct directional/first-layer endpoint combination")
    seen = set()
    for index, corner in enumerate(corners):
        name = f"{prefix}.membership.corners.{index}"
        _fields(corner, {"errors_mm", "original", "final", "bounds"}, name)
        values = corner.get("errors_mm")
        _fields(values, set(STOCK_ERRORS), name + ".errors_mm")
        _need(set(values) == set(STOCK_ERRORS) and all(_number(values[a]) for a in STOCK_ERRORS),
              "stock", name + ".errors_mm", values, "six explicit finite directional error values")
        identity = tuple(values[a] for a in STOCK_ERRORS)
        _need(identity in expected and identity not in seen, "stock", name + ".errors_mm", values,
              "unique supported loose/tight corner from matched row")
        seen.add(identity)
        _fields(corner.get("bounds"), set(STOCK_BOUNDS), name + ".bounds")
        _need(set(corner["bounds"]) == set(STOCK_BOUNDS), "stock", name + ".bounds", list(corner["bounds"]), list(STOCK_BOUNDS))
        for field, bound in corner["bounds"].items():
            _fields(bound, {"minimum_mm", "solid"}, name + ".bounds." + field)
            _need(_number(bound.get("minimum_mm")) and bound["minimum_mm"] == host[field],
                  "stock", name + ".bounds." + field, bound.get("minimum_mm"), host[field])
        yield name, corner


def _assess_stock(row, development):
    """Check frozen per-host envelopes. No scalar minimum invents a qualified shape."""
    result = {"status": "unavailable", "complete": False, "ready": False, "production_apply": False,
              "profile_revision": row["revision"], "reasons": [], "checks": [],
              "unresolved": ["exact-world sequence collision", "coupled play", "complete actual-tool repair", "physical qualification"]}
    connection_index, host_index = None, None
    try:
        originals = development.original_hosts
        _need(len(originals) == len(development.hosts) and bool(originals), "stock", "original_hosts", len(originals),
              "distinct captured original for every final host")
        for host_index, host in enumerate(development.hosts):
            # Decomposition also returns negative-volume shells of enclosed voids.
            connected = host.status() == mf.Error.NoError and host.volume() > 0 and sum(s.volume() > 0 for s in host.decompose()) == 1
            if not connected:
                result["reasons"].append({"stage": "stock", "host": host_index, "connection": None,
                                           "field": "final_connectivity", "value": False, "bound": "one positive connected final host"})
        host_index = None
        loaded = {}

        def solid(record, field):
            target = _artifact(record, field)
            identity = (str(target), record["sha256"])
            if identity not in loaded:
                loaded[identity] = load_exact_solid(target)
            return loaded[identity]

        def missing_volume(required, actual, field, placement=None):
            if placement is not None:
                registered = required.transform(placement)
                points = np.asarray(registered.to_mesh64().vert_properties)[:, :3]
                before, after = float(required.volume()), float(registered.volume())
                _need(registered.status() == mf.Error.NoError and _positive(after) and
                      np.isfinite(points).all() and np.all(np.ptp(points, axis=0) > 0) and abs(after - before) <= VOLUME_TOL,
                      "stock", field, {"local_mm3": before, "registered_mm3": after}, "representable volume-preserving rigid stock frame")
                required = registered
            difference = required - actual
            value = float(difference.volume())
            _need(difference.status() == mf.Error.NoError and _number(value), "stock", field, value, "finite exact missing volume mm3")
            return max(0., value)

        for connection_index, connection in enumerate(development.data["connections"]):
            host_index = None
            hosts = connection["hosts"]
            _need(isinstance(hosts, list) and len(hosts) == 2 and len(set(hosts)) == 2 and
                  all(type(i) is int and 0 <= i < len(originals) for i in hosts),
                  "stock", "connection.hosts", hosts, "two distinct actual host indices")
            frame = _stock_frame(connection)
            for side, host_index in enumerate(hosts):
                host = row["stock"][side]
                prefix = f"stock.{side}"
                host_hashes = {"original_host_sha256": _stock_hash(originals[host_index]),
                               "final_host_sha256": _stock_hash(development.hosts[host_index])}
                axes = np.asarray(host["axes"])
                origin = np.asarray(host["origin_mm"])
                placement = np.column_stack([frame[:, :3] @ axes, frame[:, :3] @ origin + frame[:, 3]])
                for name, corner in _stock_corners(host, row["errors_mm"], prefix):
                    original = solid(corner.get("original"), name + ".original")
                    final = solid(corner.get("final"), name + ".final")
                    original_missing = missing_volume(original, originals[host_index], name + ".original", placement)
                    final_missing = missing_volume(final, development.hosts[host_index], name + ".final", placement)
                    bounds = {}
                    for field, bound in corner["bounds"].items():
                        bound_name = name + ".bounds." + field
                        required = solid(bound.get("solid"), bound_name + ".solid")
                        outside = missing_volume(required, final, bound_name)
                        _need(outside <= VOLUME_TOL, "stock", bound_name,
                              outside, "bound shape contained by its prescribed retained envelope")
                        bound_missing = missing_volume(required, development.hosts[host_index], bound_name, placement)
                        bounds[field] = {"minimum_mm": bound["minimum_mm"], "solid": bound["solid"],
                                         "envelope_missing_mm3": outside, "final_missing_mm3": bound_missing,
                                         "missing_volume_units": "mm3", "tolerance_mm3": VOLUME_TOL}
                        if bound_missing > VOLUME_TOL:
                            result["reasons"].append({"stage": "stock", "connection": connection_index, "host": host_index,
                                                       "field": bound_name + ".final_missing_mm3", "value": bound_missing, "bound": VOLUME_TOL})
                    check = {**host_hashes, "connection": connection_index, "host": host_index, "side": side, "units": "mm",
                             "errors_mm": corner["errors_mm"], "registration": connection["registration"],
                             "control_frame": placement.tolist(), "original": corner["original"], "final": corner["final"],
                             "bounds": bounds, "original_missing_mm3": original_missing, "final_missing_mm3": final_missing}
                    result["checks"].append(check)
                    for field, missing in (("original_missing_mm3", original_missing), ("final_missing_mm3", final_missing)):
                        if missing > VOLUME_TOL:
                            result["reasons"].append({"stage": "stock", "connection": connection_index, "host": host_index,
                                                       "field": name + "." + field, "value": missing, "bound": VOLUME_TOL})
        _need(bool(result["checks"]), "stock", "connections", development.data["connections"], "every required host connection")
        result["status"] = "refused" if result["reasons"] else "passed"
    except _ProfileUnavailable as error:
        result["reasons"].append({**error.reason, "stage": "stock", "connection": connection_index, "host": host_index})
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, UserError) as error:
        result["reasons"].append({"stage": "stock", "connection": connection_index, "host": host_index,
                                   "field": "membership", "value": str(error), "bound": "complete finite per-host stock data"})
    return result


def _world_result(status, field=None, value=None, bound=None):
    return {"status": status, "ready": False, "production_apply": False, "complete": False,
            "geometric_subset_passed": False, "checks": [],
            "reasons": [] if field is None else [{"stage": "world", "field": field,
                                                   "value": _reported(value), "bound": _reported(bound)}],
            "unavailable_stages": ["actual_tool_contact_actuation_and_reaction", "broken_grip_or_fin",
                                   "connected_root_and_jagged_fragments", "runtime_fragment_removal",
                                   "physical_qualification", "coupled_play"]}


def _play_result(kind):
    gaps = [("coupled_enclosure", "reviewed coupled enclosure of both complete hosts and the free complete key"),
            ("normal_key_float_mm", "full seated normal-float interval and conservative coverage between its extremes"),
            ("retained_contacts", "owned opposing H lobes/shoulders, side faces, both latch lips and floors with non-collinear retained spans"),
            ("directional_error_contacts", "feature-specific contact changes over all loose directional/first-layer corners and intervening intervals"),
            ("seam_center", "shared complete-seam reference from the actual cut, including rotational lever-arm displacement"),
            ("loaded_displacement", "displacement at admitted static load; strength capacity does not establish stiffness"),
            ("repaired_contacts", "retained-contact preservation, wear and displacement after actual repair")]
    if kind == "press":
        gaps = [("press_certificate", "independent Press play proof; the H-key enclosure cannot apply")] + gaps[-3:]
    return {"status": "unavailable", "ready": False, "production_apply": False, "complete": False,
            "exact_inputs_bound": False, "required_instances": None, "input_instances": 0, "connections": [],
            "bounds": {name: {"value": None, "limit": limit, "units": units}
                       for name, limit, units in (("yaw", 2., "degrees"), ("pitch", 2., "degrees"),
                                                  ("roll", 2., "degrees"), ("seam_lateral", .3, "mm"))},
            "axis_convention": {"X": "unchanged cut pull", "Y": "Z cross X", "Z": "exterior entry",
                                "relative_rotation": "R_host0.T @ R_host1 = Rz(yaw) @ Ry(pitch) @ Rx(roll) in the registered frame",
                                "lateral_axes": ["Y", "Z"], "seam_center_mm": None},
            "normal_key_float_mm": None, "retained_contact_spans_mm": None,
            "proof_assumptions": [], "limiting_poses": [],
            "states": [{"load": load, "repair": repair, "status": "unavailable"}
                       for load in ("unloaded", "admitted_static") for repair in ("before", "after")],
            "reasons": [{"stage": "play", "field": field, "value": None, "bound": bound} for field, bound in gaps]}


def _play_inputs(spec, bodies, connection_index, copy, deadline):
    """Bind diagnostics to the already loaded complete solids, without claiming an enclosure."""
    connection = spec["connections"][connection_index]
    ids = [spec["hosts"][i] for i in connection["hosts"]] + [spec["keys"][connection_index]]
    records = {b["id"]: b for b in spec["bodies"]}
    inputs = []
    for bid in ids:
        if time.monotonic() >= deadline:
            raise TimeoutError("fixed witness deadline exhausted")
        body = bodies[bid]
        inputs.append({"id": bid, "sha256": records[bid]["sha256"], "accuracy": body.accuracy,
                       "local_geometry_sha256": _stock_hash(body.local), "triangles": body.local.num_tri(),
                       "volume_mm3": float(body.local.volume()), "world_matrix": body.copies[copy].ravel().tolist()})
    frame = np.eye(4)
    frame[:3] = _stock_frame(connection)
    installed = bodies[ids[-1]].copies[copy] @ frame
    return {"connection": connection_index, "copy": copy, "bodies": inputs,
            "registration": connection["registration"], "installed_key_frame": installed.tolist(),
            "actual_cap_sha256": connection.get("actual_cap_sha256"),
            "paired_footprint_sha256": connection.get("paired_footprint_sha256")}


def assess_coupled_play(row, development, context, world, stock, load, outputs):
    """Publish bound exact inputs and proof gaps. No reviewed numeric certificate exists."""
    result = _play_result(development.data["joint"])
    result["inputs"] = {"profile_revision": row["revision"], "context_sha256": context.sha256,
                        "source_sha256": context.snapshot["source"]["sha256"], "errors_mm": _reported(row["errors_mm"]),
                        "stock_status": stock["status"], "load_passed": load["passed"], "world_status": world["status"],
                        "print_rotations": _reported([(o.get("print") or {}).get("rotate") for o in outputs if o["type"] == "mesh"])}
    try:
        connections = development.data["connections"]
        copies = context.snapshot["source"]["copies"]
        expected = set(itertools.product(range(len(connections)), range(len(copies))))
        result["required_connections"] = len(connections)
        result["required_instances"] = len(expected)
        _need(bool(expected), "play", "connections", len(expected), "every required connection and installed copy")
        if world["status"] == "incomplete":
            result["status"] = "incomplete"
        _need(world.get("context_sha256") == context.sha256 and
              world.get("source_sha256") == context.snapshot["source"]["sha256"],
              "play", "exact_world", world.get("reasons"), "same bound final-byte world completed within its deadline")
        evidence = world.get("bodies", [])
        _need(isinstance(evidence, list) and all(isinstance(b, dict) and _text(b.get("id")) for b in evidence),
              "play", "bodies", None, "unique exact final-body identities")
        bodies = {b["id"]: b for b in evidence}
        _need(len(bodies) == len(evidence), "play", "bodies", None, "unique exact final-body identities")
        seen = set()
        for stage in world.get("checks", []):
            metadata = stage.get("play_inputs")
            if metadata is None:
                continue
            _finite_profile(stage)
            ci, copy = metadata.get("connection"), metadata.get("copy")
            identity = (ci, copy)
            _need(type(ci) is int and type(copy) is int and identity in expected and identity not in seen,
                  "play", "instance", [ci, copy], "one seated-key record per required connection and copy")
            connection = connections[ci]
            key = f"@cut-world/key/{ci}"
            ids = [f"@cut-world/host/{h}" for h in connection["hosts"]] + [key]
            _need(stage.get("stage") == "seated" and stage.get("moving") == key and stage.get("copy") == copy,
                  "play", "seated_key", [stage.get("stage"), stage.get("moving"), stage.get("copy")], ["seated", key, copy])
            _need(metadata.get("registration") == connection["registration"], "play", "registration", None, "same actual-cap registration")
            frame = metadata.get("installed_key_frame")
            registered = np.eye(4)
            registered[:3] = _stock_frame(connection)
            installed = np.asarray(copies[copy]).reshape(4, 4) @ registered
            _need(isinstance(frame, list) and len(frame) == 4 and all(_vector(r, 4) for r in frame) and
                  np.array_equal(frame, installed), "play", "installed_key_frame", frame,
                  "source copy composed once with actual registration")
            _need(all(metadata.get(field) == connection.get(field) for field in ("actual_cap_sha256", "paired_footprint_sha256")),
                  "play", "actual_cap", None, "same complete-cap and paired-footprint identities")
            records = metadata.get("bodies")
            _need(isinstance(records, list) and [b.get("id") for b in records] == ids,
                  "play", "host_key_pair", None, ids)
            for record in records:
                bid = record["id"]
                bound = bodies.get(bid, {})
                _need(_sha256(record.get("sha256")) and record["sha256"] == bound.get("sha256") and
                      record.get("accuracy") == bound.get("accuracy") == "exact" and
                      bound.get("copies") == copies and record.get("world_matrix") == copies[copy] and
                      record.get("triangles") == bound.get("triangles") and _positive(record.get("volume_mm3")) and
                      _sha256(record.get("local_geometry_sha256")),
                      "play", "solid_identity", bid, "same exact complete final solid and installed copy")
            host_checks = {(c.get("obstacle"), c.get("obstacle_copy")) for c in stage.get("checks", [])}
            _need(all((host, copy) in host_checks for host in ids[:2]),
                  "play", "seated_host_checks", list(ids[:2]), "complete key checked against both complete named hosts")
            _need(type(stage.get("passed")) is bool, "play", "seated_collision", stage.get("passed"), "explicit seated collision result")
            result["connections"].append({**metadata, "status": "unavailable", "seated_collision_passed": stage["passed"]})
            seen.add(identity)
            result["input_instances"] = len(seen)
        _need(seen == expected, "play", "instances", sorted(seen), "every required connection/copy seated-key record")
        result["exact_inputs_bound"] = True
        for field, value, bound in (("stock", stock["status"], "passed"), ("load", load["passed"], True),
                                    ("world_geometry", world.get("geometric_subset_passed"), True)):
            if value != bound:
                result["reasons"].append({"stage": "play", "field": field, "value": _reported(value), "bound": bound})
    except _ProfileUnavailable as error:
        result["reasons"].append({**error.reason, "stage": "play"})
    except (ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError) as error:
        result["reasons"].append({"stage": "play", "field": "inputs", "value": str(error), "bound": "complete finite exact-world metadata"})
    return result


def _world_inputs(development, context, outputs, out_dir):
    source = context.snapshot["source"]
    _need(development.data.get("source_sha256") == source["sha256"], "world", "source_sha256",
          development.data.get("source_sha256"), source["sha256"])
    root = Path(out_dir).resolve(strict=True)
    meshes = [o for o in outputs if o["type"] == "mesh"]
    bound = development.data.get("outputs")
    _need(isinstance(bound, list) and len(bound) == len(meshes) == len(development.hosts) + len(development.connectors),
          "world", "outputs", bound, "every bound emitted host and installed key")

    def emitted(record):
        target = (root / record["file"]).resolve(strict=True)
        _need(target.is_relative_to(root) and target.is_file(), "world", "file", record["file"], "owned emitted mesh")
        _need(_sha256(record.get("sha256")) and hashlib.sha256(target.read_bytes()).hexdigest() == record["sha256"],
              "world", "sha256", record, "unchanged emitted bytes")
        return str(target)

    rows, physical, auxiliary = [], [], []
    for obj in context.snapshot["scene"]["objects"]:
        if obj["id"] in context.bodies:
            _need(not obj.get("motion"), "world", "participant_motion", obj["id"], "fixed captured assembly pose")
    for b in context.snapshot["mechanics"]["bodies"]:
        if b["id"] != source["id"]:
            _need(b["status"] == "captured" and b["accuracy"] == "exact", "world", "participant", b["id"], "captured exact body")
            rows.append(dict(b))
            physical.append(b["id"])
    copies = source["copies"]
    ids, roles = [], {}
    for i, (output, record) in enumerate(zip(meshes, bound, strict=True)):
        role = "host" if i < len(development.hosts) else "key"
        index = i if role == "host" else i - len(development.hosts)
        _need(output["file"] == record["file"] and output["name"] == record["role"] == ("piece" if role == "host" else "connector"),
              "world", "output_identity", record, "ordered actual host/key output")
        bid = f"@cut-world/{role}/{index}"
        rows.append({"id": bid, "role": "part", "stl": emitted(record), "sha256": record["sha256"],
                     "copies": copies, "accuracy": "exact", "mass_g": 0})
        physical.append(bid)
        ids.append(bid)
        roles[bid] = {"role": role, "index": index}
    hosts, keys = ids[:len(development.hosts)], ids[len(development.hosts):]
    _need(len(development.data["connections"]) == len(keys) and bool(keys), "world", "connections", len(keys), "one installed key per required connection")
    variants = []
    for i, connection in enumerate(development.data["connections"]):
        pair = connection["hosts"]
        _need(isinstance(pair, list) and len(pair) == 2 and len(set(pair)) == 2 and
              all(type(h) is int and 0 <= h < len(hosts) for h in pair), "world", "hosts", pair, "two actual final hosts")
        _stock_frame(connection)
        variant = {}
        for name in ("compressed", "cavity"):
            record = connection["artifacts"][name]
            bid = f"@cut-world/{name}/{i}"
            rows.append({"id": bid, "role": "context", "stl": emitted(record), "sha256": record["sha256"],
                         "copies": copies, "accuracy": "exact", "mass_g": 0})
            auxiliary.append(bid)
            variant[name] = bid
        variants.append(variant)
    _need(len({b["id"] for b in rows}) == len(rows), "world", "body_ids", [b["id"] for b in rows], "unique collision and auxiliary identities")
    spec = {"bodies": rows, "joints": [], "links": [], "ground": [], "physical": physical,
            "hosts": hosts, "keys": keys, "variants": variants, "connections": development.data["connections"],
            "joint": development.data["joint"]}
    bodies = load_bodies(spec, {}, accuracy="exact")
    for bid, body in bodies.items():
        for copy, transform in enumerate(body.copies):
            placed = body.local.transform(transform[:3])
            points = np.asarray(placed.to_mesh64().vert_properties)[:, :3]
            _need(placed.status() == mf.Error.NoError and _positive(placed.volume()) and np.isfinite(points).all(),
                  "world", "instance_geometry", [bid, copy], "representable positive exact instance")
    evidence = [{"id": b["id"], "role": b.get("role", "part"), "sha256": b["sha256"], "file": b["stl"], "accuracy": bodies[b["id"]].accuracy,
                 "triangles": bodies[b["id"]].local.num_tri(), "copies": [m.ravel().tolist() for m in bodies[b["id"]].copies],
                 "witness_only": b["id"] in auxiliary, **roles.get(b["id"], {})} for b in rows]
    return spec, bodies, evidence


def _world_jobs(spec, bodies):
    """One fixed script. Offsets are source-local; copies already carry scene placement."""
    physical, hosts, keys = spec["physical"], spec["hosts"], spec["keys"]
    instances = [(bid, i) for bid in physical for i in range(len(bodies[bid].copies))]
    jobs = []

    def stage(name, ci, copy, moving, start, delta, absent=(), offsets=None, variants=None, contacts=False):
        identity = (moving, copy)
        jobs.append({"stage": name, "connection": ci, "moving": identity, "start": list(start), "delta": list(delta),
                     "obstacles": [p for p in instances if p != identity and p not in absent],
                     "offsets": offsets or {}, "variants": variants or {}, "contacts": contacts})

    zero = np.zeros(3)
    for bid, copy in instances:
        if bid in hosts or bid in keys:
            stage("seated", None, copy, bid, zero, zero, contacts=True)
            if bid in keys:
                jobs[-1]["play_connection"] = keys.index(bid)
    for copy in range(len(bodies[hosts[0]].copies)):
        own_keys = [(key, copy) for key in keys]
        if spec["joint"] == "snap":
            opened = {}
            for ci, connection in enumerate(spec["connections"]):
                frame = _stock_frame(connection)
                pull = frame[:, 0]
                pair = [hosts[h] for h in connection["hosts"]]
                span = np.ptp(np.concatenate([caps.Solid.of(bodies[h].local).vertices @ pull for h in hosts])) + 2
                offset = pull * span
                identity = (pair[1], copy)
                _need(identity not in opened or np.array_equal(opened[identity], offset.tolist()),
                      "world", "scripted_host_motion", pair[1], "one consistent unchanged pull per moved host")
                opened[identity] = offset.tolist()
            for identity, offset in list(opened.items()):
                ci = next(i for i, c in enumerate(spec["connections"]) if hosts[c["hosts"][1]] == identity[0])
                stage("hosts_close", ci, copy, identity[0], offset, -np.asarray(offset), own_keys, dict(opened))
                del opened[identity]
            for ci, connection in enumerate(spec["connections"]):
                entry = -8 * _stock_frame(connection)[:, 2]
                absent = own_keys[ci + 1:]
                stage("compressed_key_entry", ci, copy, keys[ci], entry, -entry, absent,
                      variants={(keys[ci], copy): spec["variants"][ci]["compressed"]})
                stage("both_latch_seats", ci, copy, keys[ci], zero, zero, absent, contacts=True)
        else:
            for ci, connection in enumerate(spec["connections"]):
                first, second = (hosts[h] for h in connection["hosts"])
                pull = _stock_frame(connection)[:, 0]
                core = spec["variants"][ci]["compressed"]
                projections = {h: caps.Solid.of(bodies[h].local).vertices @ pull for h in hosts}
                ends = caps.Solid.of(bodies[core].local).vertices @ pull
                low, high = float(ends.min()), float(ends.max())
                stationary = [h for h in hosts if h != second]
                entry = max(high - low + 2, float(projections[first].max()) - low + 2)
                span = np.ptp(np.concatenate(list(projections.values())))
                travel = max(span + high - low + 2, entry + high - float(projections[second].min()) + 2,
                             entry + max(float(projections[h].max()) for h in stationary) - low + 2)
                core_variant = {(keys[ci], copy): core}
                absent = own_keys[ci + 1:]
                opened = {(second, copy): (travel * pull).tolist()}
                stage("press_first_core_seat", ci, copy, keys[ci], entry * pull, -entry * pull, absent, opened, core_variant)
                stage("press_second_host_closure", ci, copy, second, travel * pull, -travel * pull, absent, variants=core_variant)
                stage("press_first_retained_separation", ci, copy, second, zero, travel * pull, absent, variants=core_variant)
                stage("press_first_retained_core_extraction", ci, copy, keys[ci], zero, entry * pull, absent, opened, core_variant)
                stage("press_second_retained_core_separation", ci, copy, keys[ci], zero, travel * pull,
                      [*absent, (second, copy)], variants=core_variant)
                stage("press_second_retained_core_extraction", ci, copy, keys[ci], travel * pull, -entry * pull,
                      absent, opened, core_variant)
    if spec["joint"] == "snap":
        # This independent branch assumes every key removed. It cannot establish repair.
        removed_keys = [(key, copy) for key in keys for copy in range(len(bodies[key].copies))]
        separated = {}
        for copy in range(len(bodies[hosts[0]].copies)):
            for ci, connection in enumerate(spec["connections"]):
                pull = _stock_frame(connection)[:, 0]
                span = np.ptp(np.concatenate([caps.Solid.of(bodies[h].local).vertices @ pull for h in hosts])) + 2
                moving = hosts[connection["hosts"][1]]
                identity = (moving, copy)
                start = np.asarray(separated.get(identity, zero))
                target = span * pull
                stage("host_separation_if_all_keys_removed", ci, copy, moving, start, target - start,
                      removed_keys, dict(separated))
                separated[identity] = target.tolist()
    return jobs


def _exact_intersection(a: mf.Manifold, b: mf.Manifold) -> mf.Manifold:
    """Exact boolean intersection, clipping large solids to their shared AABB (+0.1 mm) first."""
    if a.is_empty() or b.is_empty():
        return mf.Manifold()
    ax0, ay0, az0, ax1, ay1, az1 = a.bounding_box()
    bx0, by0, bz0, bx1, by1, bz1 = b.bounding_box()
    if ax1 < bx0 or bx1 < ax0 or ay1 < by0 or by1 < ay0 or az1 < bz0 or bz1 < az0:
        return mf.Manifold()
    if a.num_tri() + b.num_tri() > 2000:
        lo = [max(ax0, bx0) - 0.1, max(ay0, by0) - 0.1, max(az0, bz0) - 0.1]
        hi = [min(ax1, bx1) + 0.1, min(ay1, by1) + 0.1, min(az1, bz1) + 0.1]
        clip = None
        if ax0 < lo[0] or ay0 < lo[1] or az0 < lo[2] or ax1 > hi[0] or ay1 > hi[1] or az1 > hi[2]:
            clip = box(lo, hi)
            a = a ^ clip
        if bx0 < lo[0] or by0 < lo[1] or bz0 < lo[2] or bx1 > hi[0] or by1 > hi[1] or bz1 > hi[2]:
            clip = clip if clip is not None else box(lo, hi)
            b = b ^ clip
    return a ^ b


def _exact_difference(a: mf.Manifold, b: mf.Manifold) -> mf.Manifold:
    """Exact boolean difference a - b, clipping a large subtrahend to a's padded AABB first."""
    if a.is_empty() or b.is_empty():
        return a
    ax0, ay0, az0, ax1, ay1, az1 = a.bounding_box()
    bx0, by0, bz0, bx1, by1, bz1 = b.bounding_box()
    if ax1 < bx0 or bx1 < ax0 or ay1 < by0 or by1 < ay0 or az1 < bz0 or bz1 < az0:
        return a
    if b.num_tri() > 2000:
        lo = [ax0 - 0.1, ay0 - 0.1, az0 - 0.1]
        hi = [ax1 + 0.1, ay1 + 0.1, az1 + 0.1]
        if bx0 < lo[0] or by0 < lo[1] or bz0 < lo[2] or bx1 > hi[0] or by1 > hi[1] or bz1 > hi[2]:
            b = b ^ box(lo, hi)
    return a - b


def _exact_swept_intersection(solid: mf.Manifold, delta, obstacle: mf.Manifold) -> mf.Manifold:
    """Exact intersection of `exact_translation(solid, delta)` with `obstacle`.

    Any point p of `solid` whose sweep segment [p, p + delta] meets `obstacle` lies inside
    the preimage AABB of `obstacle` under [0, delta], so clipping a large `solid` to that
    padded box before sweeping is mathematically identical.
    """
    if solid.is_empty() or obstacle.is_empty():
        return mf.Manifold()
    delta = np.asarray(delta, np.float64)
    if not np.any(delta):
        return _exact_intersection(solid, obstacle)
    ax0, ay0, az0, ax1, ay1, az1 = solid.bounding_box()
    bx0, by0, bz0, bx1, by1, bz1 = obstacle.bounding_box()
    dx, dy, dz = float(delta[0]), float(delta[1]), float(delta[2])
    if (ax1 + max(dx, 0.0) < bx0 or bx1 < ax0 + min(dx, 0.0) or
            ay1 + max(dy, 0.0) < by0 or by1 < ay0 + min(dy, 0.0) or
            az1 + max(dz, 0.0) < bz0 or bz1 < az0 + min(dz, 0.0)):
        return mf.Manifold()
    if solid.num_tri() > 2000:
        lo = [bx0 - max(dx, 0.0) - 0.1, by0 - max(dy, 0.0) - 0.1, bz0 - max(dz, 0.0) - 0.1]
        hi = [bx1 - min(dx, 0.0) + 0.1, by1 - min(dy, 0.0) + 0.1, bz1 - min(dz, 0.0) + 0.1]
        if ax0 < lo[0] or ay0 < lo[1] or az0 < lo[2] or ax1 > hi[0] or ay1 > hi[1] or az1 > hi[2]:
            solid = solid ^ box(lo, hi)
            if solid.is_empty():
                return mf.Manifold()
    return _exact_intersection(exact_translation(solid, delta), obstacle)


def evaluate_world_stage(spec, bodies, job, deadline):
    """Shared by serial calls and real workers. No pose sampling decides clearance."""
    if time.monotonic() >= deadline:
        raise TimeoutError("fixed witness deadline exhausted")
    bid, copy = job["moving"]
    variant = job["variants"].get((bid, copy), bid)
    local = bodies[variant].local.translate(job["start"])
    transform = bodies[bid].copies[copy]
    has_delta = any(job["delta"])
    large_sweep = has_delta and local.num_tri() > 2000
    if large_sweep:
        world_moving = local.transform(transform[:3])
        world_delta = np.asarray(transform[:3, :3], np.float64) @ np.asarray(job["delta"], np.float64)
        _need(world_moving.status() == mf.Error.NoError and np.isfinite(world_moving.volume()) and np.all(np.isfinite(world_delta)),
              "world", "sweep", bid, "finite exact continuous solid")
        swept = None
    else:
        swept = exact_translation(local, job["delta"]) if has_delta else local
        swept = swept.transform(transform[:3])
        _need(swept.status() == mf.Error.NoError and np.isfinite(swept.volume()), "world", "sweep", bid, "finite exact continuous solid")
    checks = []
    for other, other_copy in job["obstacles"]:
        if time.monotonic() >= deadline:
            raise TimeoutError("fixed witness deadline exhausted")
        obstacle_variant = job["variants"].get((other, other_copy), other)
        obstacle = bodies[obstacle_variant].local.translate(job["offsets"].get((other, other_copy), [0, 0, 0]))
        obstacle = obstacle.transform(bodies[other].copies[other_copy][:3])
        overlap = _exact_swept_intersection(world_moving, world_delta, obstacle) if large_sweep else _exact_intersection(swept, obstacle)
        raw, allowed = float(overlap.volume()), 0.
        if job["contacts"] and spec["joint"] == "press" and copy == other_copy:
            for ci, key in enumerate(spec["keys"]):
                pair = [spec["hosts"][h] for h in spec["connections"][ci]["hosts"]]
                if (bid == key and other in pair) or (other == key and bid in pair):
                    aux = spec["variants"][ci]
                    ribs = bodies[key].local - bodies[aux["compressed"]].local - bodies[aux["cavity"]].local
                    permitted = ribs.transform(bodies[key].copies[copy][:3])
                    overlap = overlap - permitted
                    allowed = raw - float(overlap.volume())
        value = float(overlap.volume())
        _need(overlap.status() == mf.Error.NoError and _number(value) and _number(raw), "world", "overlap", value, "finite exact mm3")
        checks.append({"obstacle": other, "obstacle_copy": other_copy, "raw_overlap_mm3": max(0., raw),
                       "obstacle_variant": obstacle_variant,
                       "obstacle_world_matrix": bodies[other].copies[other_copy].ravel().tolist(),
                       "obstacle_source_local_offset_mm": job["offsets"].get((other, other_copy), [0,0,0]),
                       "declared_rib_overlap_mm3": max(0., allowed), "overlap_mm3": max(0., value),
                       "bound_mm3": VOLUME_TOL, "passed": value <= VOLUME_TOL})
    if time.monotonic() >= deadline:
        raise TimeoutError("fixed witness deadline exhausted")
    result = {"stage": job["stage"], "connection": job["connection"], "moving": bid, "copy": copy,
              "variant": variant, "source_local_start_mm": job["start"], "source_local_delta_mm": job["delta"],
              "world_matrix": transform.ravel().tolist(), "checks": checks, "passed": all(c["passed"] for c in checks)}
    if "play_connection" in job:
        ci = job["play_connection"]
        _need(job["stage"] == "seated" and type(ci) is int and 0 <= ci < len(spec["keys"]) and bid == spec["keys"][ci],
              "world", "play_connection", ci, "explicit cut seated-key diagnostic job")
        result["play_inputs"] = _play_inputs(spec, bodies, ci, copy, deadline)
    if time.monotonic() >= deadline:
        raise TimeoutError("fixed witness deadline exhausted")
    return result


def assess_world(row, development, context, outputs, out_dir, budget):
    result = _world_result("unavailable")
    if out_dir is None or budget is None:
        return _world_result("unavailable", "emitted_bytes", None, "owned outputs and shared request budget")
    started = time.monotonic()
    deadline = min(budget.started + budget.limits["request_seconds"],
                   budget.witness_deadline or started + budget.limits["individual_seconds"])
    try:
        if time.monotonic() >= deadline:
            raise TimeoutError("fixed witness deadline exhausted")
        from clay_py import mechanics_pool

        prepared = mechanics_pool.prepare_cut_witness(development, context, outputs, out_dir, deadline)
        result.update(context_sha256=context.sha256, source_sha256=context.snapshot["source"]["sha256"],
                      replaced_source=context.snapshot["source"]["id"], bodies=prepared["evidence"],
                      ordinary_issues=_reported(context.snapshot["mechanics"].get("issues", [])),
                      profile_revision=row["revision"], required_connections=len(development.data["connections"]),
                      required_stages=prepared["stages"], transport=prepared["transport"],
                      launcher_pid=prepared["launcher_pid"], start_method=prepared["start_method"], initializer=prepared["initializer"])
        result["lifetime_guard_pid"] = prepared.get("lifetime_guard_pid")
        if "assessment" in prepared:
            result["_assessment"] = prepared["assessment"]
        checks, workers, pids = prepared["checks"], prepared["workers"], prepared["worker_pids"]
        result.update(checks=checks, workers=workers, worker_pids=pids)
        for stage in checks:
            for check in stage.get("checks", []):
                if check.get("passed") is False:
                    result["reasons"].append({"stage": "world", "connection": stage.get("connection"), "copy": stage.get("copy"),
                                               "field": stage.get("stage"), "moving": stage.get("moving"), **check})
        if "failure" in prepared:
            failure = prepared["failure"]
            if failure["timeout"]:
                raise TimeoutError(failure["error"])
            raise RuntimeError(failure["error"])
        if time.monotonic() >= deadline:
            raise TimeoutError("fixed witness completed after its deadline")
        if not checks or len(checks) != prepared["stages"]:
            raise RuntimeError("fixed witness returned unassessed stages")
        result.update(checks=checks, workers=workers, worker_pids=pids, geometric_subset_passed=all(c["passed"] for c in checks))
        result["status"] = "unavailable" if result["geometric_subset_passed"] else "refused"
        result["geometry_status"] = "modeled_paths_clear" if result["geometric_subset_passed"] else "collision"
        result["unavailable_stages"] += (["surviving_key_withdrawal", "latch_deformation_and_release"] if development.data["joint"] == "snap" else
                                         ["press_rib_deformation", "press_wear_and_retained_host_choice"])
        if development.data["joint"] == "press" and len(development.data["connections"]) > 1:
            result["unavailable_stages"].append("multi_connection_press_retention_coupling")
    except TimeoutError as error:
        result.update(status="incomplete", geometric_subset_passed=False)
        result["reasons"].insert(0, {"stage": "world", "field": "deadline", "value": str(error), "bound": "shared request/individual deadline"})
    except RuntimeError as error:
        result.update(status="incomplete", geometric_subset_passed=False)
        result["reasons"].insert(0, {"stage": "world", "field": "worker", "value": str(error), "bound": "completed exact fixed witness"})
    except _ProfileUnavailable as error:
        result["reasons"].append({**error.reason, "stage": "world"})
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, UserError) as error:
        result["reasons"].append({"stage": "world", "field": "final_witness", "value": str(error), "bound": "complete exact emitted-world script"})
    result["elapsed_seconds"] = time.monotonic() - started
    result["request_elapsed_seconds"] = time.monotonic() - budget.started
    if "search" in development.data:
        development.data["search"]["elapsed_seconds"] = result["request_elapsed_seconds"]
    return result


def _encoded(value, deadline=None):
    encoder = json.JSONEncoder(sort_keys=True, separators=(",", ":"), allow_nan=False)
    for index, chunk in enumerate(encoder.iterencode(value)):
        if index % 256 == 0 and deadline is not None and time.monotonic() >= deadline:
            raise TimeoutError("fixed assessment transport deadline exhausted")
        yield chunk
    if deadline is not None and time.monotonic() >= deadline:
        raise TimeoutError("fixed assessment transport deadline exhausted")


def encode_cut_request(value, deadline):
    return "".join(_encoded(value, deadline))


def _digest(value, deadline=None):
    digest = hashlib.sha256()
    for chunk in _encoded(value, deadline):
        digest.update(chunk.encode())
    return digest.hexdigest()


@dataclass(frozen=True)
class _ValidatedRow:
    text: str

    def read(self):
        return json.loads(self.text)


def _assessment_identity(row, development, context, outputs, deadline=None):
    identity = {"row_sha256": _digest(row, deadline), "profile_revision": row["revision"],
                "context_sha256": context.sha256, "snapshot_sha256": _digest(context.snapshot, deadline),
                "source_sha256": context.snapshot["source"]["sha256"],
                "connections_sha256": _digest(development.data["connections"], deadline),
                "outputs_sha256": _digest([o for o in outputs if o["type"] == "mesh"], deadline),
                "artifacts_sha256": _digest(development.data["outputs"], deadline),
                "table_sha256": hashlib.sha256(PROFILE_FILE.read_bytes()).hexdigest(),
                "profile_file": str(PROFILE_FILE.resolve()),
                "originals_sha256": _digest(development.original_meshes, deadline)}
    return {**identity, "sha256": _digest(identity, deadline)}


def assess_final_bodies(spec, bodies, request, deadline):
    """Run final-body load and stock in the same owned worker as the exact world."""
    global PROFILE_FILE

    previous = PROFILE_FILE
    PROFILE_FILE = Path(request["identity"]["profile_file"])
    try:
        return _assess_final_bodies(spec, bodies, request, deadline)
    finally:
        PROFILE_FILE = previous


def _assess_final_bodies(spec, bodies, request, deadline):
    from types import SimpleNamespace

    identity = request["identity"]
    row, snapshot = json.loads(request["row"]), request["snapshot"]
    _need(_digest(row) == identity["row_sha256"] and _digest(snapshot) == identity["snapshot_sha256"] and
          _digest(request["originals"]) == identity["originals_sha256"] and
          hashlib.sha256(PROFILE_FILE.read_bytes()).hexdigest() == identity["table_sha256"],
          "admission", "worker_identity", None, "one immutable row, original context and distinct originals")

    def remaining():
        if time.monotonic() >= deadline:
            raise TimeoutError("fixed witness deadline exhausted")

    remaining()
    final_bodies = [{"id": bid, "sha256": next(r["sha256"] for r in spec["bodies"] if r["id"] == bid),
                     "local_geometry_sha256": _stock_hash(bodies[bid].local)} for bid in spec["hosts"] + spec["keys"]]
    source = snapshot["source"]
    context_bodies = {bid: body for bid, body in bodies.items() if bid in {r["id"] for r in snapshot["mechanics"]["bodies"]}}
    context_bodies[source["id"]] = SimpleNamespace(copies=[np.asarray(c).reshape(4, 4) for c in source["copies"]])
    context = SimpleNamespace(snapshot=snapshot, bodies=context_bodies)
    development = SimpleNamespace(hosts=[bodies[bid].local for bid in spec["hosts"]],
                                  connectors=[bodies[bid].local for bid in spec["keys"]],
                                  data={"joint": spec["joint"], "connections": spec["connections"]})
    answer = {"identity": identity, "bodies": final_bodies}
    try:
        # Validation of qualified meshes also belongs to the cancellable native boundary.
        for i, host in enumerate(row["stock"]):
            remaining()
            load_exact_solid(_artifact(host["solid"], f"stock.{i}.solid"))
        for name in ("mesh", "reaction_mesh", "window_mesh"):
            remaining()
            load_exact_solid(_artifact(row["tool"][name], "tool." + name))
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, UserError, _ProfileUnavailable) as error:
        answer["profile_reason"] = getattr(error, "reason", {"stage": "profile", "field": "geometry", "value": str(error), "bound": "valid qualified meshes"})
        return answer
    try:
        remaining()
        answer["load"] = _service_load(row, development, context)
        remaining()
    except _ProfileUnavailable as error:
        answer["load"] = {"status": "unavailable", "passed": None, "reasons": [error.reason]}
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, UserError) as error:
        answer["load"] = {"status": "unavailable", "passed": None, "reasons": [{"stage": "load", "field": "geometry", "value": str(error), "bound": "complete finite final bodies"}]}
    try:
        originals = request["originals"]
        _need(len(originals) == len(spec["hosts"]), "stock", "original_hosts", len(originals), "one retained original per final host")
        development.original_hosts = []
        for i, mesh in enumerate(originals):
            remaining()
            _need(isinstance(mesh, dict), "stock", "original_hosts", i, "retained float64 cut arrays")
            vertices, faces = np.asarray(mesh["vertices"]), np.asarray(mesh["faces"])
            _need(vertices.ndim == 2 and vertices.shape[1] == 3 and vertices.dtype.kind in "iuf" and
                  len(vertices) > 0 and np.isfinite(vertices).all() and faces.ndim == 2 and faces.shape[1] == 3 and
                  faces.dtype.kind in "iu" and len(faces) > 0 and faces.min() >= 0 and faces.max() < len(vertices),
                  "stock", "original_hosts", i, "finite float64 vertices and valid integer triangle indices")
            original = mf.Manifold(mf.Mesh64(vertices.astype(np.float64), faces.astype(np.uint64)))
            _need(original.status() == mf.Error.NoError and _positive(original.volume()), "stock", "original_hosts", i, "closed positive distinct original")
            development.original_hosts.append(original)
        answer["stock"] = _assess_stock(row, development)
        remaining()
    except _ProfileUnavailable as error:
        answer["stock"] = {"status": "unavailable", "checks": [], "reasons": [error.reason], "ready": False, "production_apply": False, "complete": False}
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, UserError) as error:
        answer["stock"] = {"status": "unavailable", "checks": [], "reasons": [{"stage": "stock", "field": "original_hosts", "value": str(error), "bound": "distinct original cut arrays"}], "ready": False, "production_apply": False, "complete": False}
    for scope in ("load", "stock"):
        answer[scope]["assessment_identity"] = identity
        answer[scope]["final_bodies"] = final_bodies
    return answer


def _admission_result():
    return {"status": "unavailable", "ready": False, "production_apply": False, "complete": False,
            "scoped_software_passed": False, "reasons": [], "retry_connections": [],
            "unresolved": ["full actual-tool approach/contact/actuation/reaction", "broken grips/fins and adverse remnants",
                           "coupled unloaded/loaded and repaired play", "Press deformation/wear", "physical qualification"]}


def _compose_admission(development, context, outputs, identity, deadline=None):
    result = _admission_result()
    result["assessment_identity"] = identity
    result["ordinary_issues"] = _reported(context.snapshot["mechanics"].get("issues", []))
    ordinary_errors = ([issue for issue in result["ordinary_issues"] if isinstance(issue, dict) and issue.get("severity") == "error"]
                       if isinstance(result["ordinary_issues"], list) else [])
    result["reasons"].extend({"stage": "ordinary", "field": "finding", "value": issue, "bound": "no existing error"} for issue in ordinary_errors)
    retry = set()
    observed_statuses = [scope.get("status") for name in ("profile_load", "stock_membership", "exact_world", "coupled_play")
                         if isinstance((scope := development.data.get(name)), dict)]
    world = development.data.get("exact_world", {})
    world_reasons = world.get("reasons") if isinstance(world, dict) else None
    if isinstance(world_reasons, list) and any(reason.get("passed") is False for reason in world_reasons if isinstance(reason, dict)):
        observed_statuses.append("refused")
        result["reasons"].extend(copy.deepcopy(world_reasons))
    if ordinary_errors:
        observed_statuses.append("refused")
    try:
        _need(isinstance(result["ordinary_issues"], list) and all(isinstance(issue, dict) for issue in result["ordinary_issues"]),
              "admission", "ordinary_issues", None, "preserved ordinary finding records")
        row = development.validated_row.read()
        _need(_assessment_identity(row, development, context, outputs, deadline) == identity,
              "admission", "stale_attempt", None, "same frozen candidate identity")
        scopes = {name: development.data[key] for name, key in (("profile", "profile_load"), ("stock", "stock_membership"),
                                                                  ("world", "exact_world"), ("play", "coupled_play"))}
        for name, scope in scopes.items():
            _need(isinstance(scope, dict), "admission", name, None, "required scoped result")
            _finite_profile(scope)
            _need(scope.get("assessment_identity") == identity, "admission", name + ".identity", None, "same complete final attempt")
            _need(scope.get("status") in ("passed", "refused", "unavailable", "incomplete"), "admission", name + ".status", scope.get("status"), "explicit scoped status")
            _need(all(scope.get(flag) is False for flag in ("ready", "production_apply", "complete")), "admission", name + ".readiness", None, "development flags remain false")
            reasons = scope.get("reasons")
            _need(isinstance(reasons, list) and all(isinstance(r, dict) for r in reasons), "admission", name + ".reasons", None, "explicit reason records")
            result["reasons"].extend(copy.deepcopy(reasons))
            if scope["status"] != "passed":
                result["reasons"].append({"stage": name, "field": "status", "value": scope["status"], "bound": "passed"})
        connections = development.data["connections"]
        load = scopes["profile"].get("load")
        _need(scopes["profile"]["status"] not in ("passed", "refused") or isinstance(load, dict),
              "admission", "load", None, "required load result")
        if load is not None:
            _need(load.get("assessment_identity") == identity and type(load.get("passed")) is bool,
                  "admission", "load", None, "same complete finite load assessment")
            expected = set(itertools.product(range(len(connections)), range(len(context.snapshot["source"]["copies"])),
                                             (s["id"] for s in row["capacities"]["sections"])))
            demands = load.get("demands")
            _need(isinstance(demands, list) and len(demands) == len(expected) and
                  {(d.get("connection"), d.get("copy"), d.get("section")) for d in demands} == expected,
                  "admission", "load.instances", None, "every required connection and copy")
            for demand in demands:
                _need(type(demand.get("passed")) is bool, "admission", "load.passed", None, "explicit demand decision")
                if not demand["passed"]:
                    retry.add(demand["connection"])
                    result["reasons"].append({"stage": "load", "connection": demand["connection"], "copy": demand["copy"], "field": "combined_demand", "value": {k: demand[k] for k in ("force_n", "moment_nm", "retention_demand_n")}, "bound": demand["raw_capacity"]})
            _need(load["passed"] == all(d["passed"] for d in demands), "admission", "load.decision", None, "all governing demands agree with the scoped decision")
        stock = scopes["stock"]
        for reason in stock["reasons"]:
            if stock["status"] == "refused":
                ci = reason.get("connection")
                if type(ci) is int:
                    retry.add(ci)
                elif type(reason.get("host")) is int:
                    retry.update(i for i, c in enumerate(connections) if reason["host"] in c["hosts"])
        world = scopes["world"]
        if load is not None:
            final = load.get("final_bodies")
            ids = [f"@cut-world/host/{i}" for i in range(len(development.hosts))] + [f"@cut-world/key/{i}" for i in range(len(connections))]
            _need(isinstance(final, list) and [b.get("id") for b in final] == ids and stock.get("final_bodies") == final,
                  "admission", "final_bodies", None, "same complete final-body records for load and stock")
            evidence = {b["id"]: b for b in world.get("bodies", [])}
            for body in final:
                _need(_sha256(body.get("local_geometry_sha256")) and body.get("sha256") == evidence.get(body["id"], {}).get("sha256"),
                      "admission", "body_identity", body, "same exact emitted bytes and loaded geometry")
            if stock["status"] == "passed":
                stock_checks = stock.get("checks")
                _need(isinstance(stock_checks, list) and {c.get("connection") for c in stock_checks} == set(range(len(connections))),
                      "admission", "stock.connections", None, "every required connection and both original/final hosts")
                by_id = {b["id"]: b for b in final}
                for ci, connection in enumerate(connections):
                    _need({c.get("host") for c in stock_checks if c.get("connection") == ci} == set(connection["hosts"]),
                          "admission", "stock.hosts", ci, "both complete named hosts")
                required_corners = {(ci, host, _digest(corner["errors_mm"])) for ci, connection in enumerate(connections)
                                    for side, host in enumerate(connection["hosts"]) for corner in row["stock"][side]["membership"]["corners"]}
                _need(len(stock_checks) == len(required_corners) and
                      {(c.get("connection"), c.get("host"), _digest(c.get("errors_mm"))) for c in stock_checks} == required_corners,
                      "admission", "stock.corners", None, "every matched directional/first-layer corner")
                for check in stock_checks:
                    _need(check.get("final_host_sha256") == by_id[f"@cut-world/host/{check['host']}"]["local_geometry_sha256"],
                          "admission", "stock.geometry", check.get("host"), "same loaded final host")
            if scopes["play"].get("exact_inputs_bound") is True:
                by_id = {b["id"]: b for b in final}
                for connection in scopes["play"]["connections"]:
                    for body in connection["bodies"]:
                        _need(body.get("local_geometry_sha256") == by_id[body["id"]]["local_geometry_sha256"],
                              "admission", "play.geometry", body["id"], "same loaded complete host/key")
        _need(scopes["play"]["status"] in ("unavailable", "incomplete"), "admission", "play.proof", None,
              "no reviewed numerical coupled-play certificate exists")
        checks = world.get("checks")
        _need(isinstance(checks, list), "admission", "world.checks", None, "explicit world stages")
        if "required_stages" in world and world["status"] != "incomplete":
            _need(bool(checks) and len(checks) == world["required_stages"],
                  "admission", "world.stages", None, "every required fixed stage")
        if world.get("geometric_subset_passed") is True:
            _need(bool(checks) and len(checks) == world.get("required_stages") and all(c.get("passed") is True for c in checks),
                  "admission", "world.stages", None, "all required fixed stages assessed")
        for stage in checks:
            _need(type(stage.get("passed")) is bool and isinstance(stage.get("checks"), list), "admission", "world.stage", None, "typed complete stage")
            _need(stage["passed"] == all(c.get("passed") is True for c in stage["checks"]),
                  "admission", "world.stage_decision", None, "consistent complete-stage decision")
            for check in stage["checks"]:
                _need(type(check.get("passed")) is bool and _number(check.get("overlap_mm3")) and _number(check.get("bound_mm3")) and
                      check["passed"] == (check["overlap_mm3"] <= check["bound_mm3"]), "admission", "world.overlap", None, "consistent finite collision decision")
                if not check["passed"]:
                    ci = stage.get("connection")
                    if type(ci) is int:
                        retry.add(ci)
                    else:
                        moving = stage.get("moving", "")
                        retry.update(i for i, c in enumerate(connections) if moving == f"@cut-world/key/{i}" or moving in {f"@cut-world/host/{h}" for h in c["hosts"]})
                    result["reasons"].append({"stage": "world", "connection": ci, "copy": stage.get("copy"), "field": stage.get("stage"), "moving": stage.get("moving"), **check})
        statuses = [scope["status"] for scope in scopes.values()]
        result["status"] = "refused" if "refused" in observed_statuses else ("incomplete" if "incomplete" in statuses else "unavailable")
        result["scoped_software_passed"] = all(s == "passed" for s in statuses) and not ordinary_errors
        result["retry_connections"] = sorted(i for i in retry if type(i) is int and 0 <= i < len(connections))
    except TimeoutError as error:
        result["status"] = "refused" if "refused" in observed_statuses else "incomplete"
        result["reasons"].append({"stage": "admission", "field": "deadline", "value": str(error), "bound": "shared absolute request/individual deadline"})
    except _ProfileUnavailable as error:
        result["reasons"].append({**error.reason, "stage": "admission"})
        result["status"] = "refused" if "refused" in observed_statuses else ("incomplete" if "incomplete" in observed_statuses else "unavailable")
    except (ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError) as error:
        result["reasons"].append({"stage": "admission", "field": "subresults", "value": str(error), "bound": "complete coherent finite results"})
        result["status"] = "refused" if "refused" in observed_statuses else ("incomplete" if "incomplete" in observed_statuses else "unavailable")
    return _reported(result)


def assess_profile_load(development, context, outputs, *, out_dir=None, budget=None):
    """A scoped software assessment. It never grants production admission."""
    result = {"status": "unavailable", "complete": False, "ready": False, "production_apply": False,
              "reasons": [], "unresolved": ["qualified stock containment", "exact-world sequence collision", "coupled play",
                                             "complete actual-tool repair", "physical qualification"]}
    mesh_outputs = [o for o in outputs if o["type"] == "mesh"]
    rotations = [(o.get("print") or {}).get("rotate") for o in mesh_outputs]
    result["print_rotations"] = _reported({"hosts": rotations[:len(development.hosts)], "connectors": rotations[len(development.hosts):]})
    development.data["profile_load"] = result
    development.data["admission"] = _admission_result()
    development.validated_row = None
    development.assessment = None
    identity = None
    deadline = (min(budget.started + budget.limits["request_seconds"],
                    budget.witness_deadline or time.monotonic() + budget.limits["individual_seconds"])
                if budget is not None else None)
    development.data["coupled_play"] = _play_result(development.data["joint"])
    development.data["coupled_play"]["reasons"].append({"stage": "play", "field": "validated_profile", "value": None,
                                                        "bound": "matched finite row, stock, load and bound exact world"})
    development.data["exact_world"] = _world_result("unavailable", "validated_profile", None,
                                                  "matched finite row and bound exact context")
    development.data["stock_membership"] = {"status": "unavailable", "complete": False, "ready": False, "production_apply": False,
                                             "reasons": [{"stage": "stock", "connection": None, "host": None, "field": "validated_profile", "value": None,
                                                          "bound": "matched finite row and bound exact context"}]}
    if context is None:
        result["reasons"].append({"stage": "context", "field": "context", "value": None, "bound": "bound exact context"})
        development.data["admission"]["reasons"] = copy.deepcopy(result["reasons"])
        return result
    try:
        rows = profile().get("qualified_processes")
    except (OSError, ValueError, AttributeError) as error:
        result["reasons"].append({"stage": "profile", "field": "qualified_processes", "value": str(error), "bound": "finite checked-in table"})
        development.data["admission"]["reasons"] = copy.deepcopy(result["reasons"])
        return result
    if not isinstance(rows, list):
        result["reasons"].append({"stage": "profile", "field": "qualified_processes", "value": _reported(rows), "bound": "finite row list"})
        development.data["admission"]["reasons"] = copy.deepcopy(result["reasons"])
        return result
    if not rows:
        result["reasons"].append({"stage": "profile", "field": "qualified_processes", "value": [], "bound": "released measured row"})
    for row in rows:
        try:
            if deadline is not None and time.monotonic() >= deadline:
                raise TimeoutError("fixed assessment deadline exhausted")
            _validate_profile(row, development, context, outputs, load_geometry=False)
            development.validated_row = _ValidatedRow(json.dumps(row, sort_keys=True, allow_nan=False))
            row = development.validated_row.read()
            _component(context)
            identity = _assessment_identity(row, development, context, outputs, deadline)
            development.assessment = {"row": development.validated_row.text, "identity": identity,
                                      "originals": development.original_meshes, "snapshot": context.snapshot}
            world = assess_world(row, development, context, outputs, out_dir, budget)
            development.data["exact_world"] = world
            worker = world.pop("_assessment", {})
            _need(worker.get("identity") == identity, "admission", "worker_identity", None, "same exact-final-body assessment")
            expired = None
            try:
                _need(_assessment_identity(row, development, context, outputs, deadline) == identity, "admission", "stale_attempt", None, "unchanged row/context/registration/pose/outputs/originals")
                for record in development.data["outputs"]:
                    _need(hashlib.sha256((Path(out_dir) / record["file"]).read_bytes()).hexdigest() == record["sha256"],
                          "admission", "emitted_bytes", record, "unchanged final emitted bytes")
            except TimeoutError as error:
                expired = error
            if "profile_reason" in worker:
                raise _ProfileUnavailable(**worker["profile_reason"])
            load, stock = worker["load"], worker["stock"]
            _need(load.get("assessment_identity") == stock.get("assessment_identity") == identity,
                  "admission", "scope_identity", None, "one validated row and exact final bodies")
            world["assessment_identity"] = identity
            development.data["stock_membership"] = stock
            if stock["status"] == "passed":
                result["unresolved"].remove("qualified stock containment")
            if result["reasons"]:
                result["rejected_profiles"] = result["reasons"]
                result["reasons"] = []
            result.update(assessment_identity=identity, profile_revision=row["revision"])
            if type(load.get("passed")) is bool:
                result.update(status="passed" if load["passed"] else "refused", load=load)
            else:
                result["reasons"].extend(load.get("reasons", []))
            if load.get("passed") is False:
                result["reasons"].append({"stage": "load", "field": "combined_demand", "value": "outside measured envelope", "bound": row["capacities"]["sections"]})
            if expired is not None:
                raise expired
            development.data["coupled_play"] = assess_coupled_play(row, development, context, world, stock, load, outputs)
            development.data["coupled_play"]["assessment_identity"] = identity
            development.data["admission"] = _compose_admission(development, context, outputs, identity, deadline)
            return result
        except TimeoutError as error:
            result["status"] = "refused" if result["status"] == "refused" else "incomplete"
            result["reasons"].append({"stage": "admission", "field": "deadline", "value": str(error), "bound": "shared absolute request/individual deadline"})
            development.data["exact_world"].update(status="incomplete", geometric_subset_passed=False)
            development.data["coupled_play"]["status"] = "incomplete"
            break
        except _ProfileUnavailable as error:
            result["reasons"].append(error.reason)
        except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, UserError) as error:
            result["reasons"].append({"stage": "profile", "field": "row", "value": str(error), "bound": "complete finite measured row"})
        # Once selected, one immutable row governs this attempt, even if a later scope fails.
        if development.validated_row is not None:
            break
    if identity is not None:
        development.data["admission"] = _compose_admission(development, context, outputs, identity, deadline)
    elif result["status"] == "incomplete":
        development.data["admission"]["status"] = "incomplete"
    development.data["admission"]["reasons"] = copy.deepcopy(result["reasons"]) + development.data["admission"]["reasons"]
    return result


def choice(raw: dict, *, plane=False) -> str:
    """Keep omitted plane joint and connector:none glue semantics intact."""
    joint = raw.get("joint")
    if joint is None:
        return "legacy" if plane else "glue"
    if joint not in JOINTS:
        raise UserError("joint must be glue, press, snap or none.")
    connector = raw.get("connector")
    if joint != "glue" and connector not in (None, "none"):
        raise UserError(f"joint:{joint} conflicts with connector:{connector}; use connector:none.")
    return joint


def require_plan(kind: str, mode: str | None):
    if kind in ("snap", "press") and mode != "plan":
        raise UserError(f"{kind.title()} is development geometry, not a released profile. Production Apply is unavailable.")


def box(lo, hi) -> mf.Manifold:
    return mf.Manifold.cube(tuple(np.asarray(hi) - lo)).translate(lo)


def union(*solids) -> mf.Manifold:
    result = solids[0]
    for solid in solids[1:]:
        result = result + solid
    return result


@lru_cache(maxsize=1)
def h_key() -> dict[str, mf.Manifold]:
    """Canonical R1 w3p3 CSG, including its real root fillets and leading ramps."""
    left = box([-5, -7, .2], [-2, 7, 3.5])
    right = box([2, -7, .2], [5, 7, 3.5])
    waist = box([-2, -1.5, .2], [2, 1.5, 3.5])
    root = box([-7.4, -7, .2], [-4.7, -4.3, 3.5])
    fillet = (box([-6.2, -4.3, .2], [-5.6, -3.7, 3.5])
              - mf.Manifold.cylinder(3.3, .6, .6, 64).translate([-5.6, -3.7, .2]))
    core = union(left, right, waist, root, root.mirror([1, 0, 0]), fillet, fillet.mirror([1, 0, 0]))
    beam = box([-7.4, -4.4, .2], [-6.2, 5.6, 3.5])
    head = (mf.CrossSection([np.array([[-7.4, 3.5], [-8.1, 1.8], [-8.1, 1.2], [-7.4, 1.2]])])
            .extrude(1.2).rotate([90, 0, 0]).translate([0, 5.6, 0]))
    fin = box([-7.4, 4.4, -1.5], [-6.2, 5.6, .25])
    grip = box([-.9, -1.5, -1.8], [.9, 1.5, .25])
    latch = union(beam, head, fin)
    compressed = latch.transform(np.array([[1, .09, 0, .396], [0, 1, 0, 0], [0, 0, 1, 0]]))
    key = union(core, union(latch, latch.mirror([1, 0, 0])), grip)
    compressed_key = union(core, union(compressed, compressed.mirror([1, 0, 0])), grip)
    core_pocket = union(box([-5.2, -7.2, -.1], [-1.8, 7.2, 3.7]),
                        box([1.8, -7.2, -.1], [5.2, 7.2, 3.7]),
                        box([-2.2, -1.7, -.1], [2.2, 1.7, 3.7]),
                        box([-7.6, -7.2, -.1], [-4.5, -6.1, 3.7]))
    channel = box([-7.6, -6.6, -2], [-5.1, 5.9, 3.7])
    bay = box([-8.3, 4.2, 1.1], [-7.3, 5.8, 3.7])
    cavity = union(core_pocket, core_pocket.mirror([1, 0, 0]), channel, channel.mirror([1, 0, 0]), bay, bay.mirror([1, 0, 0]))
    return {"key": key, "compressed": compressed_key, "cavity": cavity, "core": core,
            "head": head, "latch": latch, "compressed_latch": compressed,
            "grip": grip, "stock": box([-9.5, -8.4, 0], [9.5, 8.4, 4.9])}


def press_plug(rib_height=.4) -> dict[str, mf.Manifold]:
    """Independent sacrificial ribs, never the compliant library's host-crushing fins."""
    if rib_height not in (.3, .4, .5):
        raise UserError("Press development rib height must be 0.30, 0.40 or 0.50 mm.")
    # Extrude the XZ lead profile across Y. The final millimeter tapers to the tip.
    core = (mf.CrossSection([np.array([[-13, -.7], [-12, -1.2], [12, -1.2], [13, -.7],
                                      [13, .7], [12, 1.2], [-12, 1.2], [-13, .7]])])
            .extrude(4.4).rotate([90, 0, 0]).translate([0, 2.2, 0]))
    collars = []
    for sign in (-1, 1):
        for center in (3., 5.4, 7.8, 10.2):
            x = sign * center
            inner = box([x - .4, -2.2, -1.2], [x + .4, 2.2, 1.2])
            outer = box([x - .2, -2.2 - rib_height, -1.2 - rib_height],
                        [x + .2, 2.2 + rib_height, 1.2 + rib_height])
            collars.append(mf.Manifold.batch_hull([inner, outer]))
    return {"key": union(core, *collars), "compressed": core,
            "cavity": box([-13.2, -2.4, -1.4], [13.2, 2.4, 1.4]),
            "stock": box([-14.5, -3.6, -2.6], [14.5, 3.6, 2.6])}


def proposal_basis(pull):
    d = np.asarray(pull, float)
    d = d / np.linalg.norm(d)
    u = np.array([1., 0, 0]) - d * d[0]
    if np.linalg.norm(u) < 1e-9:
        u = np.array([0., 1, 0]) - d * d[1]
    u /= np.linalg.norm(u)
    return d, u, np.cross(d, u)


def best_fit_plane(triangles) -> dict:
    points = np.unique(np.asarray(triangles).reshape(-1, 3), axis=0)
    centered = points - points.mean(axis=0)
    _, _, axes = np.linalg.svd(centered, full_matrices=False)
    residual = centered @ axes[-1]
    return {"max_residual_mm": float(np.max(np.abs(residual))),
            "rms_residual_mm": float(np.sqrt(np.mean(residual ** 2)))}


@dataclass
class CapSurface:
    triangles: np.ndarray
    pull: np.ndarray
    hosts: tuple[int, int] = (0, 1)
    index: int = 0
    paired_triangles: np.ndarray | None = field(default=None, repr=False)

    def __post_init__(self):
        self.triangles = np.asarray(self.triangles, float)
        self.pull, self.u, self.v = proposal_basis(self.pull)
        self.uv = np.stack([self.triangles @ self.u, self.triangles @ self.v], axis=-1)
        self.footprint = shapely.union_all([shapely.Polygon(t) for t in self.uv])
        if self.paired_triangles is not None:
            self.paired_triangles = np.asarray(self.paired_triangles, float)
            paired_uv = np.stack([self.paired_triangles @ self.u, self.paired_triangles @ self.v], axis=-1)
            paired_footprint = shapely.union_all([shapely.Polygon(t) for t in paired_uv])
            self.footprint = self.footprint.intersection(paired_footprint)
        self.edge0 = self.uv[:, 0] - self.uv[:, 2]
        self.edge1 = self.uv[:, 1] - self.uv[:, 2]
        self.det = self.edge0[:, 0] * self.edge1[:, 1] - self.edge0[:, 1] * self.edge1[:, 0]

    def register(self, uv):
        if not self.footprint.covers(shapely.Point(uv)):
            return None
        q = np.asarray(uv) - self.uv[:, 2]
        with np.errstate(divide="ignore", invalid="ignore"):
            a = (q[:, 0] * self.edge1[:, 1] - q[:, 1] * self.edge1[:, 0]) / self.det
            b = (self.edge0[:, 0] * q[:, 1] - self.edge0[:, 1] * q[:, 0]) / self.det
        w = np.stack([a, b, 1 - a - b], axis=1)
        matches = np.flatnonzero((abs(self.det) > 1e-12) & np.all(w >= -1e-8, axis=1))
        if not len(matches):
            return None
        i = int(matches[0])
        return i, w[i], w[i] @ self.triangles[i]

    def centers(self, fractions):
        if self.footprint.is_empty or self.footprint.area <= 1e-9:
            return
        origin = np.asarray(self.footprint.centroid.coords[0])
        if not self.footprint.contains(shapely.Point(origin)):
            # The maximum-inset field cell is a deterministic fallback, bounded to 4096 samples.
            lo_x, lo_y, hi_x, hi_y = self.footprint.bounds
            points = np.array([[x, y] for x in np.linspace(lo_x, hi_x, 64)
                               for y in np.linspace(lo_y, hi_y, 64)])
            interior = points[shapely.contains_xy(self.footprint, points[:, 0], points[:, 1])]
            if not len(interior):
                return
            distances = shapely.distance(shapely.points(interior), self.footprint.boundary)
            origin = interior[np.argmax(distances)]
        extent = max(self.footprint.bounds[2] - self.footprint.bounds[0], self.footprint.bounds[3] - self.footprint.bounds[1]) * 2
        for k in range(8):
            direction = np.array([math.cos(k * math.pi / 4), math.sin(k * math.pi / 4)])
            ray = shapely.LineString([origin, origin + extent * direction])
            hit = ray.intersection(self.footprint.boundary)
            pts = shapely.get_coordinates(hit)
            if not len(pts):
                continue
            distances = (pts - origin) @ direction
            forward = distances[distances > 1e-8]
            if not len(forward):
                continue
            boundary = origin + min(forward) * direction
            for fraction in fractions:
                found = self.register(origin + (boundary - origin) * fraction)
                if found is not None:
                    yield found


@dataclass
class Budget:
    started: float = field(default_factory=time.monotonic)
    proposal_seconds: float = 0
    exact_checks: int = 0
    witnesses: int = 0
    centers: int = 0
    witness_deadline: float | None = None
    limits: dict = field(default_factory=lambda: profile()["placement"])

    def expired(self):
        return time.monotonic() - self.started >= self.limits["request_seconds"]


@dataclass
class Development:
    hosts: list[mf.Manifold]
    connectors: list[mf.Manifold]
    data: dict
    solids: list[dict[str, mf.Manifold]]
    original_hosts: list[mf.Manifold] = field(default_factory=list)
    original_meshes: list[dict] = field(default_factory=list)
    validated_row: _ValidatedRow | None = None
    assessment: dict | None = None
    continuation: object = None


def _frame(surface, found, inward):
    triangle, barycentric, p = found
    transform = np.column_stack([surface.pull, np.cross(inward, surface.pull), inward, p])
    return transform, {"cap": surface.index, "triangle": triangle, "barycentric": barycentric.tolist(),
                       "triangle_vertices": surface.triangles[triangle].tolist(), "point": p.tolist(),
                       "frame": transform.tolist(), "pull": surface.pull.tolist()}


def _proposals(source, surface, family, budget, centers):
    started = time.monotonic()
    geometry = h_key() if family == "snap" else press_plug()
    lo, hi = np.asarray(geometry["stock"].bounding_box()).reshape(2, 3)
    corners = np.array([[x, y, z] for x in (lo[0], hi[0]) for y in (lo[1], hi[1]) for z in (lo[2], hi[2])])
    solid = caps.Solid.of(source)
    candidates = []
    for i, found in enumerate(centers):
        for j, inward in enumerate((surface.u, surface.v, -surface.u, -surface.v)):
            if budget.expired() or budget.proposal_seconds + time.monotonic() - started >= budget.limits["proposal_seconds"]:
                budget.proposal_seconds += time.monotonic() - started
                return candidates, len(centers), True
            transform, registration = _frame(surface, found, inward)
            pts = corners @ transform[:, :3].T + transform[:, 3]
            # Ray membership ranks/discards proposals only. Exact solids decide every pass.
            if not np.all(solid.inside(pts)):
                continue
            if family == "snap":
                outside = found[2] - inward * 4.001
                if solid.inside([outside])[0]:
                    continue
                mouth = np.array([[x, y, 0] for x in np.linspace(-9.5, 9.5, 5)
                                  for y in np.linspace(-8.4, 8.4, 5)]) @ transform[:, :3].T + transform[:, 3]
                rays = solid.depth(mouth, -inward)
                removed = float(rays.sum())
            else:
                removed = 0.
            margin = float(shapely.Point(found[2] @ surface.u, found[2] @ surface.v).distance(surface.footprint.boundary))
            candidates.append(((round(removed, 6), -round(margin, 6), i, j), transform, registration))
    budget.proposal_seconds += time.monotonic() - started
    exhausted = budget.expired() or budget.proposal_seconds >= budget.limits["proposal_seconds"]
    return sorted(candidates, key=lambda c: c[0]), len(centers), exhausted


def translation(solid, delta, growth=.01):
    return minkowski_sweep(solid, [np.zeros(3), np.asarray(delta, float)], growth)


_PRISM_FACES = np.array([
    [0, 2, 1], [3, 4, 5],
    [0, 1, 4], [0, 4, 3],
    [1, 2, 5], [1, 5, 4],
    [2, 0, 3], [2, 3, 5],
], dtype=np.uint64)


def _triangle_prism(tri_verts: np.ndarray, delta: np.ndarray) -> mf.Manifold:
    return mf.Manifold(mf.Mesh64(np.vstack([tri_verts, tri_verts + delta]), _PRISM_FACES))


def exact_translation(solid, delta):
    """Complete ungrown translation sweep preserving exact float64 boundaries.

    Along any ray parallel to `delta`, `solid` is a union of intervals [a_i, b_i] whose
    exit points b_i lie on forward-facing triangles (n . delta > 0). Sweeping `solid`
    produces union_i ([a_i, b_i] U [b_i, b_i + |delta|]), which equals `solid` unioned
    with the extruded forward-facing surface. Each connected forward-facing patch whose
    2D projection along `delta` is a verified simple polygon extrudes directly as one
    closed 2-manifold shell; any overlapping patch falls back to exact triangle prisms.
    """
    from scipy.sparse import csr_matrix
    from scipy.sparse.csgraph import connected_components

    delta = np.asarray(delta, np.float64)
    norm_d = float(np.linalg.norm(delta))
    if norm_d == 0.0:
        return solid
    d_hat = delta / norm_d
    ref = np.array([1.0, 0.0, 0.0]) if abs(d_hat[0]) < 0.9 else np.array([0.0, 1.0, 0.0])
    u = np.cross(d_hat, ref)
    u /= np.linalg.norm(u)
    v = np.cross(d_hat, u)

    mesh = solid.to_mesh64()
    verts = np.asarray(mesh.vert_properties, np.float64)[:, :3]
    faces = np.asarray(mesh.tri_verts, np.int64)
    if len(faces) == 0:
        return solid

    v0, v1, v2 = verts[faces[:, 0]], verts[faces[:, 1]], verts[faces[:, 2]]
    cross = np.cross(v1 - v0, v2 - v0)
    signed_vol = 0.5 * (cross @ delta)
    pos_idx = np.flatnonzero(signed_vol > 1e-10)
    if len(pos_idx) == 0:
        return solid + solid.translate(delta)

    pos_faces = faces[pos_idx]
    nf = len(pos_faces)
    all_dir_edges = np.vstack([pos_faces[:, [0, 1]], pos_faces[:, [1, 2]], pos_faces[:, [2, 0]]])
    edge_face = np.tile(np.arange(nf), 3)
    sorted_edges = np.sort(all_dir_edges, axis=1)
    keys = sorted_edges[:, 0] * (len(verts) + 1) + sorted_edges[:, 1]
    order = np.argsort(keys, kind="mergesort")
    sk = keys[order]
    same = np.flatnonzero(sk[:-1] == sk[1:])
    adj = csr_matrix((np.ones(len(same), dtype=np.int8),
                      (edge_face[order[same]], edge_face[order[same + 1]])), shape=(nf, nf))
    n_comp, labels = connected_components(adj, directed=False)

    is_bnd = np.ones(len(sk), dtype=bool)
    is_bnd[same] = False
    is_bnd[same + 1] = False
    bnd_idx = order[is_bnd]
    bnd_edges = all_dir_edges[bnd_idx]
    bnd_comp = labels[edge_face[bnd_idx]]

    pieces = [solid, solid.translate(delta)]
    face_order = np.argsort(labels, kind="mergesort")
    face_splits = np.searchsorted(labels[face_order], np.arange(n_comp + 1))
    bnd_order = np.argsort(bnd_comp, kind="mergesort")
    bnd_splits = np.searchsorted(bnd_comp[bnd_order], np.arange(n_comp + 1))

    for c in range(n_comp):
        cf_idx = face_order[face_splits[c]:face_splits[c + 1]]
        cf = pos_faces[cf_idx]
        be = bnd_edges[bnd_order[bnd_splits[c]:bnd_splits[c + 1]]]
        ok_shell = False
        if len(be) >= 3:
            out_u, out_c = np.unique(be[:, 0], return_counts=True)
            in_u, in_c = np.unique(be[:, 1], return_counts=True)
            if (len(out_u) == len(in_u) and np.all(out_c == 1) and np.all(in_c == 1)
                    and np.array_equal(out_u, in_u)):
                nxt = dict(zip(be[:, 0].tolist(), be[:, 1].tolist()))
                loops = []
                while nxt:
                    start = next(iter(nxt))
                    loop = [start]
                    cur = nxt.pop(start)
                    while cur != start:
                        loop.append(cur)
                        cur = nxt.pop(cur)
                    loops.append(loop)
                rings_2d = [np.column_stack([verts[lp] @ u, verts[lp] @ v]) for lp in loops]
                signed_areas = [
                    0.5 * float(np.sum(r[:, 0] * np.roll(r[:, 1], -1) - np.roll(r[:, 0], -1) * r[:, 1]))
                    for r in rings_2d
                ]
                outers = [r for r, a in zip(rings_2d, signed_areas) if a > 0]
                holes = [r for r, a in zip(rings_2d, signed_areas) if a < 0]
                if len(outers) == 1:
                    poly = shapely.Polygon(outers[0], holes)
                    expected_vol = float(signed_vol[pos_idx[cf_idx]].sum())
                    tri_2d_area = expected_vol / norm_d
                    if poly.is_valid and abs(poly.area - tri_2d_area) <= 1e-6 * max(1.0, tri_2d_area):
                        used_v, inv = np.unique(cf, return_inverse=True)
                        local_f = inv.reshape(-1, 3)
                        n_v = len(used_v)
                        v_bot = verts[used_v]
                        shell_v = np.vstack([v_bot, v_bot + delta])
                        be_local = np.searchsorted(used_v, be)
                        a, b = be_local[:, 0], be_local[:, 1]
                        shell_f = np.vstack([
                            local_f[:, ::-1],
                            local_f + n_v,
                            np.column_stack([a, b, b + n_v]),
                            np.column_stack([a, b + n_v, a + n_v]),
                        ]).astype(np.uint64)
                        shell = mf.Manifold(mf.Mesh64(shell_v, shell_f))
                        if (shell.status() == mf.Error.NoError
                                and abs(shell.volume() - expected_vol) <= 1e-6 * max(1.0, expected_vol)):
                            pieces.append(shell)
                            ok_shell = True
        if not ok_shell:
            for tri in verts[cf]:
                pieces.append(_triangle_prism(tri, delta))
    return mf.Manifold.batch_boolean(pieces, mf.OpType.Add)


@lru_cache(maxsize=1)
def _key_paths():
    g = h_key()
    left, head = g["latch"], g["head"]
    right = g["compressed_latch"].mirror([1, 0, 0])
    fragment = left ^ box([-9, -4.3, -2], [-5, 6, 4])
    headless = union(g["core"], left - head, right, g["grip"])
    latchless = union((g["core"] + left) - fragment, right, g["grip"])
    return {"insert_withdraw": translation(g["compressed"], [0, 0, -8]),
            "unreleased_withdraw": translation(g["key"], [0, 0, -8]),
            "left_release": translation(left, [.9, 0, 0]),
            "right_release": translation(left.mirror([1, 0, 0]), [-.9, 0, 0]),
            "headless_withdraw": translation(headless, [0, 0, -8]),
            "latchless_withdraw": translation(latchless, [0, 0, -8]),
            "head_inward": translation(head, [.9, 0, 0]),
            "head_outward": translation(head.translate([.9, 0, 0]), [0, 0, -8]),
            "fragment_inward": translation(fragment, [.9, 0, 0]),
            "fragment_outward": translation(fragment.translate([.9, 0, 0]), [0, 0, -8]),
            "head_first_control": float((exact_translation(head, [.9, 0, 0]) ^ (g["key"] - head)).volume()),
            "headless_fragment_overlap": float((exact_translation(headless, [0, 0, -8]) ^ head).volume()),
            "latchless_fragment_overlap": float((exact_translation(latchless, [0, 0, -8]) ^ fragment).volume())}


def _exact(source, hosts, surface, family, candidate, previous=(), original_hosts=None):
    _, transform, registration = candidate
    g = h_key() if family == "snap" else press_plug()
    world = {k: s.transform(transform) for k, s in g.items()}
    missing = float(_exact_difference(world["stock"], source).volume())
    checks = {"stock_missing_mm3": missing}
    if missing > VOLUME_TOL:
        return None, checks
    original_hosts = hosts if original_hosts is None else original_hosts
    original_pair = union(*(original_hosts[i] for i in surface.hosts))
    checks["paired_stock_missing_mm3"] = float(_exact_difference(world["stock"], original_pair).volume())
    if checks["paired_stock_missing_mm3"] > VOLUME_TOL:
        return None, checks
    if family == "snap":
        local_bounds = caps.Solid.of(source).vertices @ transform[:, :3] - transform[:, 3] @ transform[:, :3]
        low = min(-4.001, float(local_bounds[:, 2].min()) - 1)
        farther = box([-9.5, -8.4, low], [9.5, 8.4, -4]).transform(transform)
        flatten = box([-9.5, -8.4, -4], [9.5, 8.4, 0]).transform(transform)
        checks["buried_exterior_mm3"] = float(_exact_intersection(farther, source).volume())
        checks["exterior_removed_mm3"] = float(_exact_intersection(flatten, source).volume())
        if checks["buried_exterior_mm3"] > VOLUME_TOL:
            return None, checks
    else:
        flatten = mf.Manifold()
    edited = [h - world["cavity"] - flatten if i in surface.hosts else h for i, h in enumerate(hosts)]
    if any(h.status() != mf.Error.NoError or h.volume() <= 0 or len(h.decompose()) != 1 for h in edited):
        checks["host_connectivity"] = False
        return None, checks
    closed = union(*edited)
    checks["bore_removed_by_host_mm3"] = {str(i): float(_exact_intersection(hosts[i], world["cavity"]).volume()) for i in surface.hosts}
    if any(removed <= VOLUME_TOL for removed in checks["bore_removed_by_host_mm3"].values()):
        return None, checks
    residuals = [(world["stock"] - world["cavity"] - flatten)] + [
        p["stock"] - p["cavity"] - p["exterior_flatten"] for p in previous]
    checks["residual_stock_missing_mm3"] = sum(float(_exact_difference(stock, closed).volume()) for stock in residuals)
    checks["connector_connector_overlap_mm3"] = sum(float(_exact_intersection(world["key"], p["key"]).volume()) for p in previous)
    checks["seated_key_host_overlap_mm3"] = float(_exact_intersection(world["key"], closed).volume())
    checks["host_host_overlap_mm3"] = sum(float(_exact_intersection(a, b).volume()) for i, a in enumerate(edited) for b in edited[i + 1:])
    checks["removed_total_mm3"] = sum(h.volume() for h in hosts) - sum(h.volume() for h in edited)
    if family == "snap" and checks["seated_key_host_overlap_mm3"] > VOLUME_TOL:
        return None, checks
    if family == "press":
        checks["rigid_core_host_overlap_mm3"] = float(_exact_intersection(world["compressed"], closed).volume())
        checks["unrelated_key_host_overlap_mm3"] = sum(float(_exact_intersection(world["key"], host).volume())
                                                     for i, host in enumerate(edited) if i not in surface.hosts)
        allowed = _exact_intersection(world["key"] - world["compressed"] - world["cavity"], original_pair)
        checks["unauthorized_press_interference_mm3"] = float((_exact_intersection(world["key"], closed) - allowed).volume())
        if any(checks[name] > VOLUME_TOL for name in ("rigid_core_host_overlap_mm3", "unrelated_key_host_overlap_mm3",
                                                     "unauthorized_press_interference_mm3")):
            return None, checks
    if checks["host_host_overlap_mm3"] > VOLUME_TOL:
        return None, checks
    if checks["residual_stock_missing_mm3"] > VOLUME_TOL or checks["connector_connector_overlap_mm3"] > VOLUME_TOL:
        return None, checks
    world["exterior_flatten"] = flatten
    return (edited, world, registration), checks


def _press_witness(edited, world, surface):
    """Check rigid core space only. Rib motion and actual repair stay unmeasured."""
    first, second = surface.hosts
    pull = surface.pull
    core = world["compressed"]
    projections = [caps.Solid.of(host).vertices @ pull for host in edited]
    core_bounds = caps.Solid.of(core).vertices @ pull
    core_low, core_high = float(core_bounds.min()), float(core_bounds.max())
    stationary = [i for i in range(len(edited)) if i != second]
    stationary_high = max(float(projections[i].max()) for i in stationary)
    second_low = float(projections[second].min())
    span = max(float(p.max()) for p in projections) - min(float(p.min()) for p in projections)
    entry = max(core_high - core_low + 2, float(projections[first].max()) - core_low + 2)
    # Leave room for both the first insertion and extraction back toward the
    # first host if the second host carries the plug away during separation.
    travel = max(span + core_high - core_low + 2,
                 entry + core_high - second_low + 2,
                 entry + stationary_high - core_low + 2)
    opened = [host.translate(travel * pull) if i == second else host for i, host in enumerate(edited)]

    def overlaps(solid, hosts, indices):
        return {str(i): float(_exact_intersection(solid, hosts[i]).volume()) for i in indices}

    def plug_paths(plug):
        entry_path = exact_translation(plug, entry * pull)
        carried_path = exact_translation(plug, travel * pull)
        carried_overlaps = overlaps(carried_path, edited, stationary)
        carried_overlaps[str(second)] = float(_exact_intersection(plug, edited[second]).volume())
        return {
            "seated": overlaps(plug, edited, range(len(edited))),
            "first_seat_with_second_host_open": overlaps(entry_path, opened, range(len(edited))),
            "second_host_closure_over_plug": {
                str(second): float(_exact_intersection(exact_translation(plug, -travel * pull), edited[second]).volume())},
            "first_host_retained_extraction": overlaps(entry_path, opened, range(len(edited))),
            "second_host_retained_separation": carried_overlaps,
            "second_host_retained_extraction": overlaps(
                exact_translation(plug, -entry * pull).translate(travel * pull), opened, range(len(edited)))}

    stages = plug_paths(core)
    stages["complete_second_host_closure_and_separation"] = {
        str(i): float(_exact_swept_intersection(edited[second], travel * pull, edited[i]).volume())
        for i in stationary
    }
    core_clear = all(value <= VOLUME_TOL for stage in stages.values() for value in stage.values())
    return {"status": "partial_core_clearance" if core_clear else "cad_core_collision",
            "geometry_status": "rigid_core_paths_clear" if core_clear else "rigid_core_collision",
            "core_clearance_pass": core_clear, "complete": False,
            "first_host": first, "second_host": second, "pull": pull.tolist(),
            "path_bounds_mm": {"all_host_axial_span": span, "plug_entry_and_extraction": entry,
                               "second_host_open_translation": travel,
                               "first_seat_gap_to_open_second_host": second_low + travel - core_high - entry,
                               "second_retained_extraction_gap_to_stationary_hosts": core_low + travel - entry - stationary_high},
            "core_overlaps_mm3": stages,
            "undeformed_rib_controls_mm3": plug_paths(world["key"]),
            "sequence": ["open_second_host_along_original_pull", "seat_plug_core_in_first_host",
                         "close_second_host_along_original_pull"],
            "retained_host_branches": [
                {"retained_host": first, "sequence": ["separate_second_host_along_original_pull",
                                                       "extract_plug_along_original_pull"]},
                {"retained_host": second, "sequence": ["carry_plug_with_second_host_along_original_pull",
                                                        "extract_plug_against_original_pull"]}],
            "retention_n": None, "insertion_n": None, "extraction_n": None,
            "rib_deformation": None, "host_wear": None, "full_actual_tool": None,
            "grip": None, "holding_reaction": None, "first_seat_positioning": None,
            "actual_retained_host": None, "fracture_remnant_recovery": None}


def _witness(edited, world, surface, family, registration):
    if family == "press":
        return _press_witness(edited, world, surface)
    transform = np.asarray(registration["frame"])
    closed = union(*edited)
    paths = _key_paths()
    overlaps = {k + "_host_overlap_mm3": float(_exact_intersection(s.transform(transform), closed).volume())
                for k, s in paths.items() if isinstance(s, mf.Manifold)}
    overlaps.update({k + "_mm3": v for k, v in paths.items() if not isinstance(v, mf.Manifold)})
    fixed, moving = (edited[i] for i in surface.hosts)
    bounds = np.concatenate([caps.Solid.of(h).vertices for h in edited]) @ surface.pull
    travel = float(np.ptp(bounds)) + 2
    overlaps["full_host_closure_and_separation_mm3"] = float(_exact_swept_intersection(moving, travel * surface.pull, fixed).volume())
    # Relative motion of the small key is equivalent to moving the entire host
    # in the opposite direction, and retains every face of that complete host.
    overlaps["installed_host_separation_control_mm3"] = float(_exact_swept_intersection(world["key"], -surface.pull, moving).volume())
    passing = [v for k, v in overlaps.items() if "unreleased" not in k and "control" not in k]
    return {"status": "cad_clearance" if max(passing) <= VOLUME_TOL else "cad_collision",
            "complete": False, "clearance_pass": max(passing) <= VOLUME_TOL,
            "sequence": ["close_hosts_along_original_pull", "insert_compressed_key_from_exterior",
                         "seat_both_latches", "release_surviving_latch", "withdraw_surviving_key_first",
                         "move_remnant_into_empty_channel", "remove_remnant_outward", "separate_hosts_along_original_pull"],
            "overlaps": overlaps, "full_actual_tool": None, "reaction_force": None,
            "jagged_fragments": None, "broken_grip_fin": None,
            "release_elastic_validity": None}


def develop(source, hosts, surfaces, kind, *, allow_exterior_changes=False, budget=None, fractions=None, context=None, original_meshes=None) -> Development:
    continuation = _develop_candidates(source, hosts, surfaces, kind, allow_exterior_changes=allow_exterior_changes,
                                       budget=budget, fractions=fractions, context=context)
    development = next(continuation)
    development.continuation = continuation
    development.original_meshes = original_meshes or []
    return development


def advance_candidate(development, outputs, out_dir):
    """Resume the same ranked pools after an attributed final-placement refusal."""
    continuation = development.continuation
    admission = development.data.get("admission", {})
    retries = admission.get("retry_connections", [])
    if continuation is None:
        return None
    if not retries:
        continuation.close()
        development.continuation = None
        return None
    try:
        following = continuation.send(retries)
    except caps.Refusal as error:
        terminal = error.data.get("assessment", {})
        development.data["search"] = terminal.get("search", development.data.get("search", {}))
        admission["continuation"] = {"code": error.code, "connections": terminal.get("connections", []),
                                     "search": terminal.get("search", {})}
        admission["search_status"] = ("incomplete" if any(c.get("status") == "budget_exhausted" for c in terminal.get("connections", []))
                                      else "finite_pool_miss")
        admission["reasons"].append({"stage": "admission", "field": "continuation", "value": admission["search_status"],
                                    "bound": "remaining existing ranked candidates within the shared budget"})
        admission["retry_connections"] = []
        development.continuation = None
        return None
    history = development.data.get("rejected_attempts", []) + [{"assessment_identity": admission.get("assessment_identity"),
               "status": admission.get("status"), "reasons": copy.deepcopy(admission.get("reasons", [])),
               "search": copy.deepcopy(development.data.get("search", {}))}]
    following.data["rejected_attempts"] = history
    following.continuation = continuation
    following.original_meshes = development.original_meshes
    root = Path(out_dir).resolve(strict=True)
    files = [o["file"] for o in outputs if o["type"] == "mesh"]
    files += [a["file"] for c in development.data["connections"] for a in c.get("artifacts", {}).values()]
    for filename in set(files):
        target = (root / filename).resolve()
        _need(target.is_relative_to(root), "admission", "discarded_artifact", filename, "owned rejected-attempt file")
        target.unlink(missing_ok=True)
    return following


def _develop_candidates(source, hosts, surfaces, kind, *, allow_exterior_changes=False, budget=None, fractions=None, context=None):
    if kind not in ("snap", "press"):
        raise UserError("Development geometry needs joint:snap or joint:press.")
    if not isinstance(allow_exterior_changes, bool):
        raise UserError("allow_exterior_changes must be true or false.")
    if kind == "snap" and not allow_exterior_changes:
        raise caps.Refusal("exterior_changes_off", "Snap needs Allow exterior changes. It is OFF; no key candidate is available.")
    budget = budget or Budget()
    fractions = fractions if fractions is not None else profile()["placement"]["radial_fractions"]

    def expired():
        return budget.expired() or (budget.witness_deadline is not None and time.monotonic() >= budget.witness_deadline)

    # S1a generates geometry only. Never confuse this result with an admitted candidate.
    data = {"joint": kind, "status": "development", "ready": False, "production_apply": False, "complete": False,
            "host_editing": "subtraction_only",
            "context": context.summary() if context is not None else {"status": "unbound", "complete": False},
            "profile": profile()[kind]["family"], "profile_revision": "development-v1",
            "profile_sha256": hashlib.sha256(PROFILE_FILE.read_bytes()).hexdigest(),
            "physical_capacity": None, "connections": [], "unresolved": [
                "S1b exact-world admission, load and complete-host play", "full actual tool and holding/reaction",
                "jagged fragments and broken grip/fins", "S1c nominal printed first separation",
                "S4 printed Basic/Matte qualification"], "search": {"limits": dict(budget.limits)}}
    pools = []
    center_pools = [[] for _ in surfaces]
    iterators = [iter(surface.centers(fractions)) for surface in surfaces]
    active = list(range(len(surfaces)))
    started = time.monotonic()
    while (active and budget.centers < budget.limits["centers"] and not budget.expired()
           and budget.proposal_seconds + time.monotonic() - started < budget.limits["proposal_seconds"]):
        for i in list(active):
            if budget.centers >= budget.limits["centers"]:
                break
            found = next(iterators[i], None)
            if found is None:
                active.remove(i)
            else:
                center_pools[i].append(found)
                budget.centers += 1
    budget.proposal_seconds += time.monotonic() - started
    for i, surface in enumerate(surfaces):
        candidates, centers, exhausted = _proposals(source, surface, kind, budget, center_pools[i])
        pools.append(candidates)
        data["connections"].append({"cap": surface.index, "hosts": list(surface.hosts),
                                    "actual_cap": best_fit_plane(surface.triangles), "center_count": centers,
                                    "actual_cap_triangles": len(surface.triangles),
                                    "actual_cap_sha256": hashlib.sha256(np.ascontiguousarray(surface.triangles, "<f8").tobytes()).hexdigest(),
                                    "paired_footprint_sha256": hashlib.sha256(surface.footprint.wkb).hexdigest(),
                                    "paired_footprint_area_mm2": surface.footprint.area,
                                    "proposal_count": centers * 4, "ranked_candidates": len(candidates),
                                    "proposal_exhausted": exhausted,
                                    "status": "budget_exhausted" if exhausted else "unassessed", "failures": []})
    pending = [i for i, row in enumerate(data["connections"]) if not row["proposal_exhausted"]]
    working, connectors, solids = list(hosts), [], []
    accepted = {}
    accepted_order, before, accepted_candidates = [], {}, {}
    while True:
        while pending and not expired() and budget.exact_checks < budget.limits["exact_checks"]:
            # One attempt per connection per round. No connection receives a private budget.
            for i in list(pending):
                row, surface = data["connections"][i], surfaces[i]
                if not pools[i]:
                    row["status"] = "exact_placement_failed" if row["failures"] else "no_candidate_in_finite_pool"
                    pending.remove(i)
                    continue
                if expired() or budget.exact_checks >= budget.limits["exact_checks"]:
                    break
                candidate = pools[i].pop(0)
                budget.exact_checks += 1
                started = time.monotonic()
                result, checks = _exact(source, working, surface, kind, candidate, tuple(accepted.values()), hosts)
                if expired() or time.monotonic() - started >= budget.limits["individual_seconds"]:
                    row["status"] = "budget_exhausted"
                    break
                if result is None:
                    row["failures"].append({"registration": candidate[2], "checks": checks})
                    continue
                if budget.witnesses >= budget.limits["witnesses"]:
                    row["status"] = "budget_exhausted"
                    break
                budget.witnesses += 1
                edited, world, registration = result
                witness = _witness(edited, world, surface, kind, registration)
                if expired() or time.monotonic() - started >= budget.limits["individual_seconds"]:
                    row["status"] = "budget_exhausted"
                    break
                clearance = witness["clearance_pass"] if kind == "snap" else witness["core_clearance_pass"]
                if not clearance:
                    row["failures"].append({"registration": registration, "checks": checks, "witness": witness})
                    continue
                row.update(status="geometry_generated", registration=registration, checks=checks, witness=witness)
                deadline = started + budget.limits["individual_seconds"]
                budget.witness_deadline = min(budget.witness_deadline or deadline, deadline)
                before[i] = list(working)
                accepted_candidates[i] = candidate
                accepted_order.append(i)
                accepted[i] = world
                working = edited
                pending.remove(i)
        for i in pending:
            data["connections"][i]["status"] = "budget_exhausted"
        data["search"].update(exact_checks=budget.exact_checks, witnesses=budget.witnesses,
                              centers=budget.centers, proposals=budget.centers * 4,
                              proposal_seconds=budget.proposal_seconds, elapsed_seconds=time.monotonic() - budget.started)
        deadline_expired = expired()
        if deadline_expired:
            for row in data["connections"]:
                row["status"] = "budget_exhausted"
        if not surfaces or len(accepted) != len(surfaces) or deadline_expired:
            data["geometry_complete"] = False
            reason = ", ".join(r["status"] for r in data["connections"]) or "no contacts"
            raise caps.Refusal("connector_unavailable", f"{kind.title()} development placement unavailable: {reason}. The finite pool does not prove universal impossibility.", assessment=data)
        connectors, solids = [], []
        for i in range(len(surfaces)):
            world = accepted[i]
            connectors.append(world["key"])
            solids.append(world)
        data["geometry_complete"] = True
        data["relation_coordinate_frame"] = "exported_object; registration.frame records the canonical key frame"
        data["relations"] = []
        if kind == "snap":
            data["measured_geometry"] = {"source": "canonical R1 w3p3 mechanics, retained by solid parity",
                                         "beam_length_mm": 9.62, "beam_thickness_mm": 1.2,
                                         "beam_width_mm": 3.3, "root_radius_mm": .6}
            for i, surface in enumerate(surfaces):
                frame = np.asarray(data["connections"][i]["registration"]["frame"])
                for side, host in enumerate(surface.hosts):
                    data["relations"].append({"id": f"key_{i + 1}_to_host_{host + 1}", "type": "snap",
                                              "a": f"key_{i + 1}", "b": f"host_{host + 1}", "axis": frame[:, 2].tolist(),
                                              "flex": {"body": f"key_{i + 1}", "kind": "cantilever", "axis": frame[:, 1].tolist(),
                                                       "bend": ((1 if side == 0 else -1) * frame[:, 0]).tolist(), "repeat": False}})
        decision = yield Development(working, connectors, copy.deepcopy(data), solids, list(hosts))
        if not decision:
            return
        first = next((i for i in accepted_order if i in decision), None)
        if first is None:
            return
        rolled_back = accepted_order[accepted_order.index(first):]
        working = list(before[first])
        for i in rolled_back:
            row = data["connections"][i]
            if i == first:
                row["failures"].append({"registration": row["registration"], "stage": "final_admission", "candidate_rejected": True})
            else:
                pools[i].insert(0, accepted_candidates[i])
            for name in ("registration", "checks", "witness", "artifacts"):
                row.pop(name, None)
            row["status"] = "unassessed"
            del accepted[i], before[i], accepted_candidates[i]
        accepted_order = accepted_order[:accepted_order.index(first)]
        pending = sorted(rolled_back)


def write_development(development: Development, out_dir, *, context=None) -> list[dict]:
    """Keep final hosts in the normal piece outputs; these are the separate wear parts."""
    outputs = []
    for i, solid in enumerate(development.connectors):
        filename = f"connector_{i + 1}.stl"
        export_solid(solid, Path(out_dir) / filename)
        frame = np.asarray(development.data["connections"][i]["registration"]["frame"])
        rotate = orient.euler(frame[:, :3].T)
        printing = {"rotate": rotate}
        material = context.snapshot["setup"].get("connector_material") if context is not None else None
        if material is not None:
            printing["material"] = material
        outputs.append({"name": "connector", "type": "mesh", "file": filename, "print": printing})
    for i, solids in enumerate(development.solids):
        row = development.data["connections"][i]
        row["artifacts"] = {}
        for name in ("key", "compressed", "cavity", "stock", "exterior_flatten"):
            if solids[name].is_empty():
                continue
            filename = f"development_{i + 1}_{name}.stl"
            target = Path(out_dir) / filename
            export_solid(solids[name], target)
            row["artifacts"][name] = {"file": filename, "sha256": hashlib.sha256(target.read_bytes()).hexdigest(),
                                      "volume_mm3": solids[name].volume()}
    return outputs


def printable_mesh(solid):
    # STL uses float32 coordinates. Remove microscopic CSG slivers before its
    # rounding can collapse edges and turn a closed key into an open mesh.
    return to_trimesh(solid.as_original().simplify(1e-5))


def export_solid(solid, filename):
    printable_mesh(solid).export(filename)


def retain_geometry(out_dir, originals, surfaces, *, development=None, source=None, deadline=None):
    """Record actual arrays and exterior patches after final admission finishes.

    These float64 arrays preserve the producer's geometry without applying the STL
    simplification used for printing. Empty patches have explicit empty arrays.
    """
    from clay_py import cut_candidate

    root = Path(out_dir)
    budget = cut_candidate._Budget(deadline, None)
    files = []

    def array(name, values, dtype, role):
        budget.check()
        values = np.ascontiguousarray(values, dtype=dtype)
        if values.dtype.kind == "f" and not np.isfinite(values).all():
            raise cut_candidate.CandidateError("invalid_record", "non-finite actual geometry")
        filename = f"candidate_{name}.bin"
        with cut_candidate._root(root) as (fd, _), cut_candidate._file(fd, filename, create=True) as target:
            cut_candidate._write(target, memoryview(values).cast("B") if values.nbytes else b"", budget)
        files.append({"file": filename, "role": role})
        return {"file": filename, "dtype": dtype, "shape": list(values.shape)}

    def mesh(name, vertices, faces, role):
        return {"vertices": array(name + "_vertices", vertices, "<f8", role),
                "faces": array(name + "_faces", faces, "<u8", role)}

    original_records = [mesh(f"original_{i + 1}", original["vertices"], original["faces"], "original-cut-arrays")
                        if original is not None else {"status": "unavailable", "reason": "original arrays unavailable"}
                        for i, original in enumerate(originals)]
    cap_records = []
    for i, surface in enumerate(surfaces):
        cap_records.append({"index": surface.index, "hosts": list(surface.hosts),
                            "pull": surface.pull.tolist(), "u": surface.u.tolist(), "v": surface.v.tolist(),
                            "triangles": array(f"cap_{i + 1}", surface.triangles, "<f8", "actual-cap"),
                            "paired_triangles": None if surface.paired_triangles is None else array(
                                f"paired_cap_{i + 1}", surface.paired_triangles, "<f8", "actual-paired-cap"),
                            "footprint_wkb": surface.footprint.wkb.hex()})
    patches = {"status": "unavailable", "reason": "no development exterior-patch operation"}
    if development is not None and source is not None:
        patches = {"status": "captured", "connections": []}
        for i, solids in enumerate(development.solids):
            budget.check()
            removed = _exact_intersection(solids["exterior_flatten"], source)
            hosts = development.data["connections"][i]["hosts"]
            host_difference = union(*(development.hosts[host] for host in hosts)) - source
            subtractive = development.data.get("host_editing") == "subtraction_only"
            connector_added = _exact_difference(solids["key"], source)
            row = {"connection": i, "removed_basis": "source intersect exterior_flatten",
                   "host_added_basis": "raw final paired hosts minus source, including numerical CSG remnants",
                   "host_construction": "subtraction_only" if subtractive else "unverified",
                   "connector_added_basis": "final connector minus source"}
            for name, solid in (("removed", removed), ("host_added", host_difference), ("connector_added", connector_added)):
                budget.check()
                actual = solid.to_mesh64()
                row[name] = {"empty": bool(solid.is_empty()), "volume_mm3": float(solid.volume()),
                             **mesh(f"exterior_{i + 1}_{name}", actual.vert_properties[:, :3], actual.tri_verts,
                                    "actual-exterior-" + name)}
            patches["connections"].append(row)
    record = {"originals": original_records, "caps": cap_records, "exterior_patches": patches}
    if development is not None and development.validated_row is not None:
        record["profile_row"] = development.validated_row.read()
    return {"record": record, "files": files}


def plain_record(value):
    """Convert producer NumPy values as the SDK does, without its string fallback."""
    if isinstance(value, np.ndarray):
        return value.tolist()
    if isinstance(value, np.generic):
        return value.item()
    if isinstance(value, dict):
        return {key: plain_record(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [plain_record(item) for item in value]
    return value


def draw_plan(outputs, out_dir, filename, summary):
    from clay_py import look

    specs = [{"id": f"development_{i}", "label": output["file"],
              "stl": str(Path(out_dir) / output["file"]), "color": look.PALETTE[i % len(look.PALETTE)]}
             for i, output in enumerate(outputs) if output["type"] == "mesh"]
    look.render(look.load_objects(specs), look._views([{"title": "Development geometry", "azimuth": -60, "elevation": 30}]),
                filename, size=(1000, 1000), notes=[summary])


def bind_artifacts(development, outputs, out_dir, source_file):
    development.data["source_sha256"] = hashlib.sha256(Path(source_file).read_bytes()).hexdigest()
    development.data["generator_sha256"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    development.data["outputs"] = [{"file": output["file"], "role": output["name"],
                                    "sha256": hashlib.sha256((Path(out_dir) / output["file"]).read_bytes()).hexdigest()}
                                   for output in outputs if output["type"] == "mesh"]
