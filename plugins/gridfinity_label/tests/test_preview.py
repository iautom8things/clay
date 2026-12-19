"""Preview strings stay data even when project paths contain SCAD syntax."""

import importlib.util
import json
import shutil
import struct
import subprocess
from pathlib import Path
from types import SimpleNamespace

import pytest


spec = importlib.util.spec_from_file_location("label_preview", Path(__file__).parents[1] / "main.py")
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)


def test_preview_encodes_paths_and_colors(tmp_path, monkeypatch):
    project = tmp_path / 'project"; echo("injected"); //\\folder'
    out = project / "out"
    work = project / "work"
    out.mkdir(parents=True)
    work.mkdir()
    req = {"project": {"dir": str(project)}, "out_dir": str(out),
           "work_dir": str(work), "context": {"openscad": "openscad"}}
    colors = {"base_color": '#fff"; echo("color"); //', "text_color": "#123456"}
    volume = 'paint"\\name.stl'
    outputs = [{"file": 'body"\\name.stl', "transform": {"translate": [0, 1, 2]},
                "extras": {"print_extras": {"paint": [{"volume": volume}]}}}]
    imports = []

    def render(args, **kwargs):
        source = Path(args[-1]).read_text()
        decoder = json.JSONDecoder()
        for line in source.splitlines():
            if "import(" in line:
                value, end = decoder.raw_decode(line.split("import(", 1)[1])
                assert line.split("import(", 1)[1][end:] == ");"
                imports.append(value)
            if "color(" in line:
                value, end = decoder.raw_decode(line.split("color(", 1)[1])
                assert value in colors.values()
                assert line.split("color(", 1)[1][end:].startswith(")")
        Path(args[args.index("-o") + 1]).write_bytes(b"preview")
        return SimpleNamespace(returncode=0, stderr="")

    monkeypatch.setattr("subprocess.run", render)
    assert main.picture(req, outputs, colors, True)
    assert imports == [str(out / outputs[0]["file"]), str(project / volume)]


def test_openscad_imports_unicode_quotes_and_backslashes(tmp_path):
    openscad = shutil.which("openscad")
    if openscad is None:
        pytest.skip("OpenSCAD isn't installed")

    project = tmp_path / 'project😀"\\folder'
    out = project / "out"
    work = project / "work"
    out.mkdir(parents=True)
    work.mkdir()
    body = out / 'body😀"\\mesh.stl'
    paint = out / 'paint😀"\\mesh.stl'
    cube = tmp_path / "cube.scad"
    cube.write_text("cube(3);\n")
    subprocess.run([openscad, "-o", str(body), str(cube)],
                   capture_output=True, text=True, check=True, timeout=120)
    shutil.copyfile(body, paint)
    req = {"project": {"dir": str(project)}, "out_dir": str(out),
           "work_dir": str(work), "context": {"openscad": openscad}}
    outputs = [{"file": body.name, "transform": {"translate": [0, 1, 2]},
                "extras": {"print_extras": {"paint": [
                    {"volume": str(paint.relative_to(project))}
                ]}}}]
    assert main.picture(req, outputs, {"base_color": "#ffffff", "text_color": "#123456"}, True)
    rendered = tmp_path / "rendered.stl"
    subprocess.run([openscad, "--export-format", "binstl", "-o", str(rendered),
                    str(work / "labels.scad")],
                   capture_output=True, text=True, check=True, timeout=120)
    assert struct.unpack_from("<I", rendered.read_bytes(), 80)[0] > 0
