"""Preflight fixtures and parser ordering, using only small or sparse files."""

import argparse
import io
import os
from pathlib import Path
import stat
import struct
import sys
import types
import zipfile
import zlib

import pytest

from clay_py import _run
from clay_py import upload_validation as validation


@pytest.fixture(autouse=True)
def hosted_worker(monkeypatch):
    monkeypatch.setenv("CLAY_HOSTED", "true")
    monkeypatch.setenv("CLAY_ROLE", "worker")


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def png(width, height):
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + chunk(b"IEND", b"")


def archive(tmp_path, entries, name="input.3mf", compression=zipfile.ZIP_STORED):
    path = tmp_path / name
    with zipfile.ZipFile(path, "w", compression=compression) as output:
        for key, value in entries:
            output.writestr(key, value)
    return path


def patch_directory(path, offset, value):
    data = bytearray(path.read_bytes())
    start = data.index(b"PK\x01\x02")
    struct.pack_into("<I", data, start + offset, value)
    path.write_bytes(data)


@pytest.mark.parametrize("name,limit", [("photo.png", 25_000_000), ("scan.stl", 50_000_000), ("part.step", 100_000_000)])
def test_byte_limit_before_inspection(tmp_path, monkeypatch, name, limit):
    path = tmp_path / name
    with path.open("wb") as output:
        output.seek(limit)
        output.write(b"x")
    monkeypatch.setattr(validation, "image", lambda *args: pytest.fail("image parser ran"))
    monkeypatch.setattr(validation, "archive", lambda *args: pytest.fail("archive inspector ran"))
    with pytest.raises(validation.Rejected, match="byte limit"):
        validation.validate(path)


@pytest.mark.parametrize("name", ["image.png", "scan.3mf", "scan.usdz"])
@pytest.mark.parametrize("role", ["control", "gateway", "unknown", ""])
def test_trusted_roles_do_not_read_or_inspect_user_files(tmp_path, monkeypatch, name, role):
    monkeypatch.setenv("CLAY_ROLE", role)
    monkeypatch.setattr(validation, "image", lambda *args: pytest.fail("image decoder called"))
    monkeypatch.setattr(zipfile, "ZipFile", lambda *args: pytest.fail("archive decoder called"))
    monkeypatch.setattr(Path, "lstat", lambda *args: pytest.fail("user file read"))
    with pytest.raises(validation.Rejected, match="requires the Clay worker"):
        validation.validate(tmp_path / name)
    args = argparse.Namespace(cmd="trace", image=str(tmp_path / name), out_dir=str(tmp_path))
    with pytest.raises(validation.Rejected, match="requires the Clay worker"):
        _run(args)


@pytest.mark.parametrize("width,height,accepted", [(8000, 5000, True), (8001, 5000, False), (0, 1, False)])
def test_decoded_pixel_boundary(tmp_path, width, height, accepted):
    path = tmp_path / "image.png"
    path.write_bytes(png(width, height))
    if accepted:
        validation.validate(path)
    else:
        with pytest.raises(validation.Rejected, match="pixel limit"):
            validation.validate(path)


@pytest.mark.parametrize("name", ["../escape", "/escape", "a/../../escape", "C:\\escape", "a\\..\\escape", "\\\\server\\share"])
def test_unsafe_archive_paths(tmp_path, name):
    path = archive(tmp_path, [(name, b"input")])
    with pytest.raises(validation.Rejected, match="absolute path or traversal"):
        validation.validate(path)


@pytest.mark.parametrize("file_type", [stat.S_IFLNK, stat.S_IFIFO, stat.S_IFCHR, stat.S_IFSOCK])
def test_archive_links_and_special_files(tmp_path, file_type):
    item = zipfile.ZipInfo("link")
    item.create_system = 3
    item.external_attr = (file_type | 0o777) << 16
    path = archive(tmp_path, [(item, b"target")])
    with pytest.raises(validation.Rejected, match="link or special file"):
        validation.validate(path)


def test_archive_hard_link_extra_field(tmp_path):
    item = zipfile.ZipInfo("link")
    item.extra = struct.pack("<HH", 0x000D, 6) + b"target"
    path = archive(tmp_path, [(item, b"content")])
    with pytest.raises(validation.Rejected, match="extra field"):
        validation.validate(path)


def test_archive_entries_boundary(tmp_path):
    path = archive(tmp_path, [(f"entry{i}", b"") for i in range(1000)])
    validation.validate(path)
    path = archive(tmp_path, [(f"entry{i}", b"") for i in range(1001)])
    with pytest.raises(validation.Rejected, match="entry limit"):
        validation.validate(path)


def test_archive_expanded_size_before_inflation(tmp_path, monkeypatch):
    path = archive(tmp_path, [("model", b"x")])
    patch_directory(path, 24, 1_000_000_001)
    monkeypatch.setattr(validation, "inspect_member", lambda *args: pytest.fail("archive inflated"))
    with pytest.raises(validation.Rejected, match="expanded byte limit"):
        validation.validate(path)


def test_archive_ratio_before_inflation(tmp_path, monkeypatch):
    path = archive(tmp_path, [("model", b"x" * 200_000)], compression=zipfile.ZIP_DEFLATED)
    monkeypatch.setattr(validation, "inspect_member", lambda *args: pytest.fail("archive inflated"))
    with pytest.raises(validation.Rejected, match="expansion ratio"):
        validation.validate(path)


def test_forged_sizes_do_not_hide_expansion(tmp_path):
    path = archive(tmp_path, [("model", b"x" * 200_000)], compression=zipfile.ZIP_DEFLATED)
    data = bytearray(path.read_bytes())
    start = data.index(b"PK\x01\x02")
    # Both headers agree on a false size and checksum. Validate actual inflation.
    struct.pack_into("<I", data, start + 24, 10)
    struct.pack_into("<I", data, start + 16, zlib.crc32(b"x" * 10))
    struct.pack_into("<I", data, 22, 10)
    struct.pack_into("<I", data, 14, zlib.crc32(b"x" * 10))
    path.write_bytes(data)
    with pytest.raises(validation.Rejected, match="expanded byte limit"):
        validation.validate(path)


def test_embedded_image_pixel_limit(tmp_path):
    path = archive(tmp_path, [("thumbnail.png", png(10000, 10000))])
    with pytest.raises(validation.Rejected, match="pixel limit"):
        validation.validate(path)


def test_nested_archive_rejected(tmp_path):
    nested = io.BytesIO()
    with zipfile.ZipFile(nested, "w") as output:
        output.writestr("data", b"data")
    path = archive(tmp_path, [("nested.bin", nested.getvalue())])
    with pytest.raises(validation.Rejected, match="nested archive"):
        validation.validate(path)


@pytest.mark.parametrize("kind", ["pixels", "ratio", "traversal"])
def test_rejected_files_do_not_reach_format_parser(tmp_path, monkeypatch, kind):
    fake = types.ModuleType("clay_py.normalize")
    fake.normalize = lambda *args, **kwargs: pytest.fail("geometry parser ran")
    monkeypatch.setitem(sys.modules, "clay_py.normalize", fake)
    if kind == "pixels":
        path = tmp_path / "image.png"
        path.write_bytes(png(10000, 10000))
    else:
        path = archive(tmp_path, [("../escape" if kind == "traversal" else "data", b"x" * 200_000)], compression=zipfile.ZIP_DEFLATED if kind == "ratio" else zipfile.ZIP_STORED)
    args = argparse.Namespace(cmd="normalize", input=str(path))
    with pytest.raises(validation.Rejected):
        _run(args)


@pytest.mark.parametrize("name", ["empty.3mf", "bad.png", "bad.jpg", "bad.webp", "bad.heic"])
def test_malformed_files_fail_closed(tmp_path, name):
    path = tmp_path / name
    path.write_bytes(b"invalid")
    with pytest.raises((validation.Rejected, zipfile.BadZipFile)):
        validation.validate(path)


def test_safe_deflated_archive_with_image(tmp_path):
    path = archive(tmp_path, [("3D/model.model", b"<model/>"), ("thumbnail.png", png(20, 20))], compression=zipfile.ZIP_DEFLATED)
    validation.validate(path)


def test_jpeg_webp_heif_dimensions(tmp_path):
    # Header fixtures require no image decoder to produce or validate them.
    jpeg = b"\xff\xd8\xff\xc0" + struct.pack(">HBHHB", 8, 8, 100, 100, 0) + b"\xff\xda"
    webp = b"RIFF" + struct.pack("<I", 22) + b"WEBPVP8X" + struct.pack("<I", 10) + b"\x00" * 4 + (99).to_bytes(3, "little") * 2
    ispe = struct.pack(">I4sIII", 20, b"ispe", 0, 100, 100)
    heif = struct.pack(">I4s", 8 + len(ispe), b"ipco") + ispe
    for name, data in [("image.jpg", jpeg), ("image.webp", webp), ("image.heic", heif)]:
        path = tmp_path / name
        path.write_bytes(data)
        validation.validate(path)


def test_local_limits_unchanged(tmp_path, monkeypatch):
    monkeypatch.setenv("CLAY_HOSTED", "false")
    monkeypatch.setenv("CLAY_ROLE", "control")
    validation.validate(tmp_path / "missing.mp4")


def test_webp_small_canvas_cannot_hide_oversized_bitstream(tmp_path):
    canvas = b"VP8X" + struct.pack("<I", 10) + b"\x00" * 4 + (99).to_bytes(3, "little") * 2
    image = b"VP8 " + struct.pack("<I", 10) + b"\x00" * 3 + b"\x9d\x01\x2a" + struct.pack("<HH", 10000, 10000)
    body = b"WEBP" + canvas + image
    path = tmp_path / "image.webp"
    path.write_bytes(b"RIFF" + struct.pack("<I", len(body)) + body)
    with pytest.raises(validation.Rejected, match="pixel limit"):
        validation.validate(path)
