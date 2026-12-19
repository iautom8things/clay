"""Local image acceptance. Writes artifacts and timings only under /work."""

import argparse
import json
import os
import platform
import subprocess
import tempfile
import time
import zipfile
from pathlib import Path

ROOT = Path("/opt/clay")
WORK = Path("/work/benchmark")
UV = ["uv", "run", "--quiet", "--frozen", "--no-sync", "--project", str(ROOT / "py")]
RESULTS = []


def run(name, command):
    started = time.monotonic()
    result = subprocess.run(command, text=True, capture_output=True, timeout=600)
    (WORK / f"{name}.log").write_text(result.stdout + result.stderr)
    if result.returncode:
        raise RuntimeError(
            f"{name} exited {result.returncode}: {result.stderr[-2000:]} {result.stdout[-2000:]}"
        )
    RESULTS.append(
        {
            "operation": name,
            "seconds": round(time.monotonic() - started, 3),
            "command": command,
        }
    )
    print(f"{name}: passed", flush=True)
    return result.stdout


def spec(name, value):
    path = WORK / f"{name}.json"
    path.write_text(json.dumps(value))
    return str(path)


def events(output):
    return [json.loads(line) for line in output.splitlines() if line.startswith("{")]


def fixture():
    source = WORK / "box.scad"
    source.write_text("""$fn=64;
module rounded(w,d,h,r) { linear_extrude(h) offset(r=r) square([w-2*r,d-2*r],center=true); }
difference() { rounded(60,40,20,3); translate([0,0,2]) rounded(55.2,35.2,20,1); }
""")
    run(
        "box_render",
        [
            "openscad",
            "--backend=manifold",
            "--export-format=binstl",
            "-o",
            str(WORK / "box.stl"),
            str(source),
        ],
    )
    return str(WORK / "box.stl")


def libraries():
    includes = []
    for name in ("bosl2", "compliant", "gridfinity", "threadlib", "threads_scad"):
        manifest = json.loads((ROOT / "plugins" / name / "manifest.json").read_text())
        includes.extend(manifest["library"]["includes"])
        for path in manifest["library"]["paths"]:
            assert str(ROOT / "plugins" / name / path) in os.environ[
                "OPENSCADPATH"
            ].split(":")
    path = WORK / "libraries.scad"
    path.write_text(
        "\n".join(f"use <{include}>" for include in includes)
        + '\necho("libraries-loaded");\n'
    )
    run(
        "libraries",
        [
            "openscad",
            "--export-format=echo",
            "-o",
            str(WORK / "libraries.echo"),
            str(path),
        ],
    )
    assert "libraries-loaded" in (WORK / "libraries.echo").read_text()
    assert "Can't open" not in (WORK / "libraries.log").read_text()
    for name, expression in [
        (
            "repair",
            "import pymeshlab as p; m=p.MeshSet(); m.create_cube(); m.compute_selection_by_self_intersections_per_face()",
        ),
        ("step_import", "from build123d import Box; assert Box(1,2,3).volume > 0"),
        ("gridfinity_label", "import gflabel.cli"),
    ]:
        run(
            name + "_environment",
            [
                "uv",
                "run",
                "--frozen",
                "--no-sync",
                "--project",
                str(ROOT / "plugins" / name),
                "python",
                "-c",
                expression,
            ],
        )


def design(mesh):
    libraries()
    knob = WORK / "knob.scad"
    knob.write_text("""include <BOSL2/std.scad>
include <BOSL2/threading.scad>
$fn=64;
union() { threaded_rod(d=8,l=16,pitch=1.25,anchor=BOTTOM); translate([0,0,16]) difference() {
 cylinder(d=28,h=8); for(a=[0:15:345]) rotate([0,0,a]) translate([14,0,-1]) cylinder(d=2,h=10,$fn=8); } }
""")
    run(
        "threaded_textured_knob_render",
        ["openscad", "--export-format=binstl", "-o", str(WORK / "knob.stl"), str(knob)],
    )
    matrix = [[1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]]
    objects = [{"id": "box", "stl": mesh, "matrix": matrix, "color": "#f59e0b"}]
    for name, size, views in [
        ("four_view_look", [1200, 1200], None),
        ("preview", [320, 240], [{"azimuth": -60, "elevation": 30}]),
        ("card", [640, 640], [{"azimuth": -60, "elevation": 30}]),
    ]:
        value = {"objects": objects, "size": size}
        if views is not None:
            value["views"] = views
        run(
            name,
            UV
            + [
                "clay-py",
                "look",
                "--spec",
                spec(name, value),
                "--out",
                str(WORK / f"{name}.png"),
            ],
        )
        from PIL import Image

        with Image.open(WORK / f"{name}.png") as image:
            assert (
                image.width == size[0]
                and abs(image.height - size[1]) <= 1
                and image.getbbox()
            )
    shifted = [[1, 0, 0, 65], [0, 1, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]]
    fit = {
        "objects": [
            {"id": "a", "stl": mesh, "frames": [matrix]},
            {"id": "b", "stl": mesh, "frames": [shifted]},
        ],
        "pairs": [["a", "b"]],
    }
    output = run(
        "stationary_pair_fit",
        UV
        + [
            "clay-py",
            "fit",
            "--spec",
            spec("fit", fit),
            "--out-dir",
            str(WORK / "fit"),
        ],
    )
    pair = events(output)[-1]["pairs"][0]
    assert pair["status"] == "ok"
    assert pair["max_interference_mm3"] == 0
    assert abs(pair["min_clearance_mm"] - 5) < 0.01
    run(
        "printability",
        UV
        + [
            "clay-py",
            "printability",
            "--mesh",
            mesh,
            "--out-dir",
            str(WORK / "printability"),
        ],
    )
    for name, params in [
        (
            "texture_200k",
            {"pattern": "knurl", "resolution": 0.6, "max_triangles": 200000},
        ),
        ("texture_default", {"pattern": "knurl"}),
    ]:
        run(
            name,
            UV
            + [
                "python",
                str(ROOT / "plugins/sdk/clay_plugin.py"),
                "run",
                str(ROOT / "plugins/texture"),
                "--object",
                f"object={mesh}",
                "--params",
                json.dumps(params),
                "--out",
                str(WORK / name),
            ],
        )
        assert list((WORK / name).rglob("*.stl"))
    for tool in ("chromium", "ffmpeg", "bambu-studio"):
        import shutil

        assert shutil.which(tool) is None, tool


def export(mesh):
    value = {
        "root": str(WORK),
        "title": "Benchmark box",
        "file": str(WORK / "export/box.3mf"),
        "parts": [{"id": "box", "name": "Box", "stl": mesh, "rotate": [0, 0, 0]}],
        "slice": True,
        "bambu_cli": os.environ["CLAY_BAMBU_CLI"],
        "bambu_profiles_root": os.environ["CLAY_BAMBU_PROFILES_ROOT"],
        "bambu_version": os.environ["CLAY_BAMBU_VERSION"],
    }
    output = run(
        "sliced_3mf",
        UV
        + [
            "clay-py",
            "export3mf",
            "--spec",
            spec("export", value),
            "--out-dir",
            str(WORK / "export"),
        ],
    )
    report = events(output)[-1]
    assert report["sliced"] is True and not report["issues"], report
    with zipfile.ZipFile(WORK / "export/box.3mf") as package:
        assert package.testzip() is None and "3D/3dmodel.model" in package.namelist()
    html = WORK / "guide.html"
    html.write_text(
        "<!doctype html><html><body><h1>Clay guide</h1><p>Benchmark box.</p></body></html>"
    )
    pdf = WORK / "guide.tmp.pdf"
    pdf.unlink(missing_ok=True)
    with tempfile.TemporaryDirectory(
        prefix="clay-chrome-", dir=os.environ["TMPDIR"]
    ) as profile:
        # Keep these caller flags in sync with Clay.Guide.Page.pdf/2.
        run(
            "guide_pdf",
            [
                os.environ["CLAY_CHROME"],
                "--headless=new",
                "--disable-gpu",
                "--no-pdf-header-footer",
                "--no-first-run",
                "--no-default-browser-check",
                f"--user-data-dir={profile}",
                f"--print-to-pdf={pdf}",
                html.as_uri(),
            ],
        )
    assert pdf.read_bytes().startswith(b"%PDF")
    pdf.replace(WORK / "guide.pdf")
    run(
        "ffmpeg",
        [
            "ffmpeg",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=c=blue:s=64x64:d=1",
            "-y",
            str(WORK / "video.mp4"),
        ],
    )
    run(
        "ffprobe",
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "json",
            str(WORK / "video.mp4"),
        ],
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("image", choices=["design", "export"])
    args = parser.parse_args()
    WORK.mkdir(parents=True, exist_ok=True)
    assert os.getuid() == 10001
    assert platform.machine() == "x86_64"
    for path in (
        ROOT,
        ROOT / "py",
        ROOT / "py/.venv",
        ROOT / "plugins",
        Path("/opt/openscad"),
    ):
        assert not os.access(path, os.W_OK), path
    from clay_py.fonts import font

    assert font(16).path == os.environ["CLAY_FONT"]
    mesh = fixture()
    (design if args.image == "design" else export)(mesh)
    (WORK / "results.json").write_text(
        json.dumps({"image": args.image, "operations": RESULTS}, indent=2) + "\n"
    )


if __name__ == "__main__":
    main()
