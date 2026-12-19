"""Hosted consumer boundaries, with real encoded files and decoder spies."""

import base64
import io
import json
import struct
import tarfile
from unittest.mock import Mock
import zipfile
import zlib

from PIL import Image
import pytest
import trimesh

from clay_py import _parser, _run
from clay_py.normalize import load_mesh
from clay_py.trace import read_photo
from clay_py.upload_validation import Rejected


@pytest.fixture(autouse=True)
def hosted_worker(monkeypatch):
    monkeypatch.setenv("CLAY_HOSTED", "true")
    monkeypatch.setenv("CLAY_ROLE", "worker")


def png(width, height):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    pixels = (b"\0" + b"\0" * ((width + 7) // 8)) * height
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 1, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


@pytest.mark.parametrize("suffix", [".zip", ".tar.gz", ".tar.bz2", ".bz2"])
def test_unsupported_cli_archives_never_reach_a_parser(tmp_path, monkeypatch, suffix):
    path = tmp_path / ("bomb" + suffix)
    payload = b"x" * 200_000
    if suffix == ".zip":
        with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as output:
            output.writestr("../escape.stl", payload)
    else:
        with tarfile.open(path, "w:gz" if suffix == ".tar.gz" else "w:bz2") as output:
            member = tarfile.TarInfo("../escape.stl")
            member.size = len(payload)
            output.addfile(member, io.BytesIO(payload))
    parser = Mock(side_effect=AssertionError("format parser reached"))
    monkeypatch.setattr(zipfile, "ZipFile", parser)
    monkeypatch.setattr(tarfile, "open", parser)
    monkeypatch.setattr(trimesh, "load", parser)
    args = _parser().parse_args([
        "analyze", "--mesh", str(path), "--out-json", str(tmp_path / "out.json"),
        "--out-dir", str(tmp_path / "analysis"),
    ])
    with pytest.raises(Rejected, match="unsupported hosted upload type"):
        _run(args)
    parser.assert_not_called()
    assert not (tmp_path / "analysis").exists()


@pytest.mark.parametrize("command,flag", [
    ("normalize", "--input"), ("analyze", "--mesh"), ("views", "--model"),
    ("views", "--ref"), ("plugin-check", "--stl"),
])
def test_every_direct_file_argument_rejects_unsupported_types(tmp_path, monkeypatch, command, flag):
    path = tmp_path / "input.zip"
    path.write_bytes(b"archive")
    parser = Mock(side_effect=AssertionError("geometry parser reached"))
    monkeypatch.setattr(trimesh, "load", parser)
    outputs = ["--out-stl", "out.stl", "--out-glb", "out.glb"] if command == "normalize" else []
    if command == "analyze":
        outputs = ["--out-json", "out.json", "--out-dir", "out"]
    elif command == "views":
        outputs = ["--out", "out.png"]
        if flag == "--ref":
            model = tmp_path / "model.stl"
            trimesh.creation.box().export(model)
            outputs += ["--model", str(model)]
    args = _parser().parse_args([command, flag, str(path), *outputs])
    with pytest.raises(Rejected, match="unsupported hosted upload type"):
        _run(args)
    parser.assert_not_called()


@pytest.mark.parametrize("suffix", [".stl", ".glb", ".jpg", ".png"])
@pytest.mark.parametrize("entrypoint", ["trace", "read_photo"])
def test_renamed_pixel_bomb_never_reaches_image_decoders(tmp_path, monkeypatch, suffix, entrypoint):
    path = tmp_path / ("bomb" + suffix)
    path.write_bytes(png(8200, 5000))
    decoder = Mock(side_effect=AssertionError("image decoder reached"))
    monkeypatch.setattr("clay_py.trace.cv2.imread", decoder)
    monkeypatch.setattr(Image, "open", decoder)
    with pytest.raises(Rejected):
        if entrypoint == "read_photo":
            read_photo(path)
        else:
            _run(_parser().parse_args(["trace", "--image", str(path), "--out-dir", str(tmp_path)]))
    decoder.assert_not_called()


def textured_mesh(tmp_path, kind, texture):
    scene = trimesh.Scene(trimesh.creation.box())
    if kind == "ply":
        (tmp_path / "texture.png").write_bytes(texture)
        path = tmp_path / "model.ply"
        path.write_text("ply\nformat ascii 1.0\ncomment TextureFile texture.png\n"
                        "element vertex 3\nproperty float x\nproperty float y\nproperty float z\n"
                        "property float texture_u\nproperty float texture_v\n"
                        "element face 1\nproperty list uchar int vertex_indices\nend_header\n"
                        "0 0 0 0 0\n1 0 0 1 0\n0 1 0 0 1\n3 0 1 2\n")
        return path
    if kind == "obj":
        (tmp_path / "texture.png").write_bytes(texture)
        (tmp_path / "material.mtl").write_text("newmtl paint\nmap_Kd texture.png\n")
        path = tmp_path / "model.obj"
        path.write_text("mtllib material.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\n"
                        "vt 0 0\nvt 1 0\nvt 0 1\nusemtl paint\nf 1/1 2/2 3/3\n")
        return path
    if kind == "glb":
        data = trimesh.exchange.gltf.export_glb(scene)
        length = struct.unpack_from("<I", data, 12)[0]
        header = json.loads(data[20:20 + length])
        binary = data[28 + length:]
        view = {"buffer": 0, "byteOffset": len(binary), "byteLength": len(texture)}
        header["images"] = [{"bufferView": len(header["bufferViews"]), "mimeType": "image/png"}]
        header["bufferViews"].append(view)
        binary += texture
        binary += b"\0" * (-len(binary) % 4)
        header["buffers"][0]["byteLength"] = len(binary)
    else:
        files = trimesh.exchange.gltf.export_gltf(scene)
        header = json.loads(files.pop("model.gltf"))
        for name, data in files.items():
            (tmp_path / name).write_bytes(data)
        if kind == "gltf-reference":
            (tmp_path / "texture.png").write_bytes(texture)
            uri = "texture.png"
        else:
            uri = "data:image/png;base64," + base64.b64encode(texture).decode()
        header["images"] = [{"uri": uri, "mimeType": "image/png"}]
    header["textures"] = [{"source": 0}]
    header["materials"] = [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}}}]
    header["meshes"][0]["primitives"][0]["material"] = 0
    path = tmp_path / ("model.glb" if kind == "glb" else "model.gltf")
    if kind == "glb":
        encoded = json.dumps(header).encode()
        encoded += b" " * (-len(encoded) % 4)
        path.write_bytes(struct.pack("<4sII", b"glTF", 2, 28 + len(encoded) + len(binary))
                         + struct.pack("<I4s", len(encoded), b"JSON") + encoded
                         + struct.pack("<I4s", len(binary), b"BIN\0") + binary)
    else:
        path.write_text(json.dumps(header))
    return path


@pytest.mark.parametrize("kind", ["gltf-data", "gltf-reference", "glb", "obj", "ply"])
@pytest.mark.parametrize("entrypoint", ["load_mesh", "normalize"])
def test_hosted_mesh_imports_never_decode_texture_bombs(tmp_path, monkeypatch, kind, entrypoint):
    path = textured_mesh(tmp_path, kind, png(8200, 5000))
    decoder = Mock(side_effect=AssertionError("texture decoder reached"))
    monkeypatch.setattr(Image, "open", decoder)
    if entrypoint == "load_mesh":
        mesh = load_mesh(str(path))
        assert len(mesh.faces) == (1 if kind in {"obj", "ply"} else 12)
    else:
        result = _run(_parser().parse_args([
            "normalize", "--input", str(path), "--out-stl", str(tmp_path / "out.stl"),
            "--out-glb", str(tmp_path / "out.glb"), "--no-clean",
        ]))
        assert result["triangles"] == (1 if kind in {"obj", "ply"} else 12)
        assert (tmp_path / "out.glb").is_file()
    decoder.assert_not_called()


@pytest.mark.parametrize("kind", ["gltf-data", "gltf-reference", "glb", "obj", "ply"])
def test_local_mesh_imports_keep_loading_texture_materials(tmp_path, monkeypatch, kind):
    monkeypatch.setenv("CLAY_HOSTED", "false")
    path = textured_mesh(tmp_path, kind, png(20, 20))
    decoder = Mock(wraps=Image.open)
    monkeypatch.setattr(Image, "open", decoder)
    mesh = load_mesh(str(path))
    assert len(mesh.faces) == (1 if kind in {"obj", "ply"} else 12)
    assert decoder.call_count == 1
    assert mesh.visual.kind == "texture"
