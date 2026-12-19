"""Record disposable real-plugin development packs. No service, DB or registry access.

uv run --project py python test/fixtures/cut_connectors/record.py --out /owned/empty/path
"""

import argparse
import hashlib
import importlib.util
import json
import sys
import time
from pathlib import Path

import figures
from clay_py import cut_connectors as cc
from clay_py.negative import to_trimesh

ROOT = Path(__file__).resolve().parents[3]
FIT = {"press": .05, "slip": .2, "free": .4, "hole": 0., "slop": .15, "source": "default"}
PRINTER = {"id": "x1c", "title": "Bambu Lab X1C", "bed": [256, 256, 250], "usable": [244, 244, 250]}


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def record(folder):
    folder = folder.resolve()
    if folder.exists() and any(folder.iterdir()):
        raise ValueError("The owned output directory must be empty.")
    folder.mkdir(parents=True, exist_ok=True)
    sys.path[:0] = [str(ROOT / "plugins/sdk"), str(ROOT / "plugins/split")]
    import clay_plugin as cp

    plugins = {}
    saved_picture = sys.modules.get("picture")
    try:
        for name in ("split", "curve_split"):
            sys.modules["picture"] = load("picture", ROOT / "plugins" / name / "picture.py")
            plugins[name] = load(f"record_{name}", ROOT / "plugins" / name / "main.py")
    finally:
        if saved_picture is None:
            sys.modules.pop("picture", None)
        else:
            sys.modules["picture"] = saved_picture
    report = {"synthetic": True, "status": "development", "physical_specimens": [], "released_profiles": [],
              "code": [], "cases": []}
    for filename in ["test/fixtures/cut_connectors/figures.py", "test/fixtures/cut_connectors/manifest.json",
                     "test/fixtures/cut_connectors/record.py",
                     "py/src/clay_py/cut_connectors.py", "py/src/clay_py/data/cut_connector_profiles/development-v1.json",
                     "plugins/curve_split/main.py", "plugins/split/main.py", "plugins/compliant/lib/compliant/cut_key.scad"]:
        report["code"].append({"file": filename, "sha256": hashlib.sha256((ROOT / filename).read_bytes()).hexdigest()})
    for case, plugin, solid, parameters in [
        ("shoulder22", "curve_split", figures.shoulder(22), figures.shoulder_request(22)),
        ("neck24", "split", figures.neck(24), {"cuts": [{"axis": "z", "at": 111}]}),
        ("arm5p5", "curve_split", figures.shoulder(5.5), figures.shoulder_request(5.5)),
        ("neck8", "split", figures.neck(8), {"cuts": [{"axis": "z", "at": 111}]}),
        ("two-contact", "split", cc.union(cc.box([-80, -20, 0], [80, 20, 25]),
                                          cc.box([-80, -20, -25], [-10, 20, 0]),
                                          cc.box([10, -20, -25], [80, 20, 0])), {"cuts": [{"axis": "z", "at": 0}]}),
        ("mixed-contact", "split", cc.union(cc.box([-80, -20, 0], [80, 20, 25]),
                                            cc.box([-80, -20, -25], [-10, 20, 0]),
                                            cc.box([10, -20, -25], [14, 20, 0])), {"cuts": [{"axis": "z", "at": 0}]}),
    ]:
        source = folder / f"{case}.stl"
        to_trimesh(solid).export(source)
        for kind in (("press",) if case.endswith("contact") else ("snap", "press")):
            owned = folder / f"{case}-{kind}"
            out = owned / "out"
            out.mkdir(parents=True)
            params = {"margin": 2, "dowel": "auto", "per_cut": 0, "fit": "press", "connector": "none",
                      **parameters, "joint": kind, "allow_exterior_changes": True}
            request = {"api_version": 1, "plugin": {"id": plugin, "version": "1.0.0", "dir": str(ROOT / "plugins" / plugin)},
                       "mode": "plan", "inputs": {"object": {"id": case, "name": case, "role": "part", "stl": str(source),
                                                                     "print": {}, "material": "pla", "hardware": [], "joints": []}},
                       "params": params, "out_dir": str(out), "work_dir": str(owned),
                       "context": {"printer": PRINTER, "fit": FIT, "catalog": str(ROOT / "priv/hardware/index.json")}}
            started = time.monotonic()
            row = {"id": f"{case}-{kind}", "plugin": plugin, "source": source.name,
                   "source_sha256": hashlib.sha256(source.read_bytes()).hexdigest(), "params": params,
                   "source_volume_mm3": solid.volume(), "source_bounds": list(solid.bounding_box())}
            try:
                result = plugins[plugin].main(request)
                row["result"] = result
            except cp.UserError as error:
                row["refusal"] = str(error)
                cause = error
                while cause is not None:
                    assessment = getattr(cause, "data", {}).get("assessment")
                    if assessment is not None:
                        row["assessment"] = assessment
                        break
                    cause = cause.__cause__
            row["elapsed_seconds"] = time.monotonic() - started
            row["artifacts"] = []
            for artifact in sorted(owned.rglob("*")):
                if artifact.is_file():
                    assert artifact.resolve().is_relative_to(folder)
                    row["artifacts"].append({"file": str(artifact.relative_to(folder)),
                                             "sha256": hashlib.sha256(artifact.read_bytes()).hexdigest()})
            report["cases"].append(row)
            (folder / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    fixed = cc.box([-30, -20, -20], [0, 20, 20])
    moving = cc.box([0, -20, -20], [30, 20, 20])
    triangles = cc.caps.Solid.of(fixed).triangles
    triangles = triangles[(abs(triangles[:, :, 0]) < 1e-8).all(axis=1)]
    cap = cc.CapSurface(triangles, [1, 0, 0])
    budget = cc.Budget(limits={**cc.profile()["placement"], "proposal_seconds": 0})
    try:
        cc.develop(fixed + moving, [fixed, moving], [cap], "press", budget=budget)
    except cc.caps.Refusal as error:
        report["proposal_timeout_control"] = error.as_dict()
    (folder / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    arguments = parser.parse_args()
    report = record(arguments.out)
    print(json.dumps({"report": str(arguments.out / "report.json"),
                      "cases": [{"id": row["id"], "refused": "refusal" in row} for row in report["cases"]]}, indent=2))
