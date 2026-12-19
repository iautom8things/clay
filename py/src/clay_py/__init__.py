"""clay-py: mesh toolkit for Clay. See ARCHITECTURE.md for the CLI contract."""

import argparse
import json
import sys
import time
import traceback

from clay_py.events import UserError, emit, log


def _parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="clay-py")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("frames", help="extract the sharpest frames from a video")
    s.add_argument("--video", required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--max", type=int, default=60)

    s = sub.add_parser("normalize", help="load any mesh, convert to mm, Z-up, centered on z=0")
    s.add_argument("--input", required=True)
    s.add_argument("--out-stl", required=True)
    s.add_argument("--out-glb", required=True)
    scale = s.add_mutually_exclusive_group()
    scale.add_argument("--scale", type=float)
    scale.add_argument("--known-length", type=float, help="true length in mm along --axis")
    s.add_argument("--axis", choices=["x", "y", "z", "longest"], default="longest")
    s.add_argument("--up", choices=["y", "z"], help="source up axis (default: guess from format)")
    s.add_argument("--no-clean", action="store_true", help="keep small disconnected pieces")

    s = sub.add_parser("analyze", help="measure a mesh for an LLM that writes OpenSCAD")
    s.add_argument("--mesh", required=True)
    s.add_argument("--out-json", required=True)
    s.add_argument("--out-dir", required=True)

    s = sub.add_parser("views", help="2x2 render of model with reference ghost")
    s.add_argument("--model", required=True)
    s.add_argument("--ref")
    s.add_argument("--out", required=True)
    s.add_argument("--size", type=int, default=1200)

    s = sub.add_parser("compare", help="deviation between model and reference")
    s.add_argument("--model", required=True)
    s.add_argument("--ref", required=True)

    s = sub.add_parser("image3d", help="single photo to 3D mesh via Hugging Face Spaces")
    s.add_argument("--image", required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--provider", default="auto")
    s.add_argument("--no-cutout", action="store_true", help="skip background removal")

    s = sub.add_parser("sheet", help="dimensioned plan and side views, without a 3D render")
    s.add_argument("--spec", required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--root", help="the project folder the output must stay inside")

    # Scene commands; contracts in docs/SCENES.md.
    s = sub.add_parser("negative", help="fixture grown by clearance and swept along its poses")
    s.add_argument("--mesh", required=True)
    s.add_argument("--poses", required=True, help='JSON file {"matrices": [[16 row-major], ...]}')
    s.add_argument("--clearance", type=float, default=0.4)
    s.add_argument("--out", required=True)

    s = sub.add_parser("compose", help="a part's body with its carves cut out, and what each carve did")
    s.add_argument("--spec", required=True, help="the request as a JSON file")

    s = sub.add_parser("fit", help="interference and clearance between parts and the objects around them")
    s.add_argument("--spec", required=True)
    s.add_argument("--out-dir", required=True)

    s = sub.add_parser("look", help="render scene views with OpenSCAD for an agent to look at")
    s.add_argument("--spec", required=True)
    s.add_argument("--out", required=True)

    s = sub.add_parser("printability", help="overhangs, thin walls, islands and bed contact")
    s.add_argument("--mesh", required=True)
    s.add_argument("--out-dir", required=True)
    s.add_argument("--min-wall", type=float, default=1.2)
    s.add_argument("--max-overhang", type=float, default=45.0)
    s.add_argument("--on-bed", action="store_true", help="first move the mesh down so its lowest point is z = 0")
    s.add_argument("--rotate", default=None, help="JSON [rx, ry, rz]: rotate original STL facets in degrees")
    s.add_argument("--flex-boxes", default=None, help="JSON [[lo, hi], ...]: measured compliant features, whose thin walls are by design")

    # Clay mat tracing; contract in docs/TRACING.md.
    s = sub.add_parser("mat", help="printable Clay mat PDF with ArUco markers")
    s.add_argument("--out", required=True)
    s.add_argument("--paper", choices=["letter", "a4"], default="letter")

    s = sub.add_parser("trace", help="trace object outlines in mm from a photo on the Clay mat")
    s.add_argument("--image", required=True)
    s.add_argument("--out-dir", required=True)
    s.add_argument("--paper", choices=["auto", "letter", "a4"], default="auto")
    s.add_argument("--min-area", type=float, default=150.0)

    s = sub.add_parser("mat-check", help="check that a photo shows the Clay mat flat enough to measure on")
    s.add_argument("--image", required=True)
    s.add_argument("--paper", choices=["auto", "letter", "a4"], default="auto")

    s = sub.add_parser("fit-coupon", help="read which fit coupon holes hold a peg from a photo on the Clay mat")
    s.add_argument("--image", required=True)
    s.add_argument("--paper", choices=["auto", "letter", "a4"], default="auto")

    # Print export; contract in docs/ASSEMBLY.md section 4.
    s = sub.add_parser("orient", help="pick a part's print orientation")
    s.add_argument("--mesh", required=True)
    s.add_argument("--out-dir", required=True)
    s.add_argument("--spec", help='JSON {"flex": [{"axis"}], "holes": [{"axis", "feature"}]}, part frame')
    s.add_argument("--rotate", type=float, nargs=3, metavar=("RX", "RY", "RZ"), help="score this orientation only")
    s.add_argument("--image", action="store_true", help="also draw the chosen orientation's printability picture")

    s = sub.add_parser("export3mf", help="Bambu-ready 3MF with plates, STLs and plate pictures, sliced to check it")
    s.add_argument("--spec", required=True)
    s.add_argument("--out-dir", required=True)

    s = sub.add_parser("plates", help="export3mf's plates as JSON: parts oriented and laid out, nothing written or sliced")
    s.add_argument("--spec", required=True)
    s.add_argument("--out", required=True)

    # Hardware; contract in docs/ASSEMBLY.md section 2.4.
    s = sub.add_parser("fasteners", help="hardware against its holes: missing holes, grip, engagement, walls")
    s.add_argument("--spec", required=True)
    s.add_argument("--out-dir", required=True)

    # Assembly mechanics; contract in docs/ASSEMBLY.md section 3.
    s = sub.add_parser("mechanics", help="how each piece is held, moving joints, flex beams and assembly order")
    s.add_argument("--spec", required=True)
    s.add_argument("--out-dir", required=True)

    # The plugin gate's numbers; contract in docs/PLUGINS.md 4.3.
    s = sub.add_parser("plugin-check", help="triangles, box, closed, manifold and bodies of plugin outputs")
    s.add_argument("--stl", action="append", required=True)

    s = sub.add_parser("pictures", help="tool-result pictures as small JPEGs for the hosted model")
    s.add_argument("pictures", nargs="+")
    s.add_argument("--out-dir", required=True)

    # Laser parts; contract in docs/LASER.md.
    s = sub.add_parser("laser-part", help="a laser part's 2D layers to its flat 3D part and laser.json")
    s.add_argument("--spec", required=True)

    s = sub.add_parser("laser-check", help="what stops a laser part cutting or engraving well")
    s.add_argument("--spec", required=True)
    s.add_argument("--out-dir", required=True)

    s = sub.add_parser("laser-export", help="laser parts nested on sheets as SVG for xTool Studio")
    s.add_argument("--spec", required=True)
    s.add_argument("--out-dir", required=True)

    # Curve split's preview; contract in docs/PLUGINS.md 8.1.
    s = sub.add_parser("curve-split", help="a curve split's seam, cut surfaces and room for a plug, for the panel")
    s.add_argument("--spec", required=True, help="the request as a JSON file")

    s = sub.add_parser("cut-candidate", help="validate or copy exact retained cut bytes, Local only")
    s.add_argument("operation", choices=["lookup", "copy"])
    s.add_argument("--root", required=True)
    s.add_argument("--id", required=True)
    s.add_argument("--manifest-sha256", required=True)
    s.add_argument("--manifest-out", required=True)
    s.add_argument("--manifest-device", type=int)
    s.add_argument("--manifest-inode", type=int)
    s.add_argument("--manifest-owner", type=int)
    s.add_argument("--destination-root")
    s.add_argument("--remaining-ms", required=True, type=float)
    return p


def _run(args) -> dict:
    import os
    if args.cmd == "cut-candidate" and os.environ.get("CLAY_HOSTED") == "true":
        return {"ok": False, "code": "hosted", "reason": "not available in hosted Clay"}
    if os.environ.get("CLAY_HOSTED") == "true":
        if args.cmd in {"image3d", "frames", "sheet"}:
            raise UserError("not available in hosted Clay")
        from clay_py.upload_validation import validate, validate_image, validate_tree, worker_only
        if args.cmd != "mat":
            worker_only()
            for key in ("input", "mesh", "model", "ref", "stl"):
                value = getattr(args, key, None)
                for path in value if isinstance(value, list) else [value]:
                    if path is not None:
                        validate(path)
            if args.cmd in {"trace", "mat-check", "fit-coupon"}:
                validate_image(args.image)
            if getattr(args, "spec", None) and args.cmd != "compose":  # compose checks its own, to call it too_large
                with open(args.spec) as spec:
                    validate_tree(json.load(spec), existing_only=True)
    # Imports are per command so `frames` doesn't pay for matplotlib, etc.
    if args.cmd == "frames":
        from clay_py.frames import frames

        return frames(args.video, args.out, args.max)
    if args.cmd == "sheet":
        from clay_py.drawing import sheet

        return sheet(args.spec, args.out, args.root)
    if args.cmd == "normalize":
        from clay_py.normalize import normalize

        return normalize(
            args.input,
            args.out_stl,
            args.out_glb,
            scale=args.scale,
            known_length=args.known_length,
            axis=args.axis,
            up=args.up,
            clean=not args.no_clean,
        )
    if args.cmd == "analyze":
        from clay_py.analyze import analyze

        return analyze(args.mesh, args.out_json, args.out_dir)
    if args.cmd == "views":
        from clay_py.views import views

        return views(args.model, args.ref, args.out, args.size)
    if args.cmd == "compare":
        from clay_py.compare import compare

        return compare(args.model, args.ref)
    if args.cmd == "image3d":
        from clay_py.image3d import generate

        return generate(args.image, args.out, args.provider, log=log, cutout=not args.no_cutout)
    if args.cmd == "negative":
        from clay_py.negative import negative

        return negative(args.mesh, args.poses, args.clearance, args.out)
    if args.cmd == "compose":
        from clay_py.compose import run_cli

        return run_cli(args.spec)
    if args.cmd == "fit":
        from clay_py.fit import fit

        return fit(args.spec, args.out_dir)
    if args.cmd == "look":
        from clay_py.look import look

        return look(args.spec, args.out)
    if args.cmd == "printability":
        from clay_py.printability import printability

        flex_boxes = json.loads(args.flex_boxes) if args.flex_boxes else None
        return printability(args.mesh, args.out_dir, args.min_wall, args.max_overhang, on_bed=args.on_bed, flex_boxes=flex_boxes, rotate=json.loads(args.rotate) if args.rotate else None)
    if args.cmd == "mat":
        from clay_py.mat import mat

        return mat(args.out, args.paper)
    if args.cmd == "trace":
        from clay_py.trace import trace

        return trace(args.image, args.out_dir, args.paper, args.min_area)
    if args.cmd == "mat-check":
        from clay_py.trace import mat_check

        return mat_check(args.image, args.paper)
    if args.cmd == "fit-coupon":
        from clay_py.coupon import read

        try:
            return read(args.image, args.paper)
        except UserError as e:  # a reading in its own right: what to change, for the user to retake the photo
            return {"refused": str(e)}
    if args.cmd == "orient":
        from clay_py.orient import orient

        return orient(args.mesh, args.out_dir, args.spec, args.rotate, args.image)
    if args.cmd == "export3mf":
        from clay_py.export3mf import export3mf

        return export3mf(args.spec, args.out_dir)
    if args.cmd == "plates":
        from clay_py.export3mf import plates

        return plates(args.spec, args.out)
    if args.cmd == "fasteners":
        from clay_py.fasteners import run

        return run(args.spec, args.out_dir)
    if args.cmd == "mechanics":
        from clay_py.mechanics import mechanics

        return mechanics(args.spec, args.out_dir)
    if args.cmd == "plugin-check":
        from clay_py.plugin_check import plugin_check

        return plugin_check(args.stl)
    if args.cmd == "pictures":
        from clay_py.pictures import pictures

        return pictures(args.pictures, args.out_dir)
    if args.cmd == "laser-part":
        from clay_py.laser import part

        return part(args.spec)
    if args.cmd == "laser-check":
        from clay_py.laser import check

        return check(args.spec, args.out_dir)
    if args.cmd == "laser-export":
        from clay_py.laser import export

        return export(args.spec, args.out_dir)
    if args.cmd == "curve-split":
        from clay_py.curve_split import run_cli

        return run_cli(args.spec)
    if args.cmd == "cut-candidate":
        from clay_py.cut_candidate import run_cli

        return run_cli(args)
    raise ValueError(f"unknown command {args.cmd}")


def main() -> None:
    args = _parser().parse_args()
    started = time.monotonic()
    try:
        result = _run(args)
    except Exception as e:  # every failure must end in one error event
        traceback.print_exc(file=sys.stderr)
        fields = getattr(e, "fields", {}) if isinstance(e, UserError) else {}  # compose's code and numbers
        emit("error", **fields, message=str(e) if isinstance(e, UserError) else f"{type(e).__name__}: {e}")
        sys.exit(1)
    emit("done", **result, elapsed_s=round(time.monotonic() - started, 2))
