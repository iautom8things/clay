"""Mesh imports keep their texture materials."""

import base64
import json
import struct
from unittest.mock import Mock
import zlib

from PIL import Image
import pytest
import trimesh

from clay_py.normalize import load_mesh


def png(width, height):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    pixels = (b"\0" + b"\0" * ((width + 7) // 8)) * height
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 1, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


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
def test_mesh_imports_load_texture_materials(tmp_path, monkeypatch, kind):
    path = textured_mesh(tmp_path, kind, png(20, 20))
    decoder = Mock(wraps=Image.open)
    monkeypatch.setattr(Image, "open", decoder)
    mesh = load_mesh(str(path))
    assert len(mesh.faces) == (1 if kind in {"obj", "ply"} else 12)
    assert decoder.call_count == 1
    assert mesh.visual.kind == "texture"
