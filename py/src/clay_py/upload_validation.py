"""Hosted worker preflight. No geometry libraries or image decoders are imported."""

import io
import os
from pathlib import Path, PurePosixPath
import stat
import struct
import sys
import zipfile
import zlib

IMAGE_BYTES = 25_000_000
MESH_BYTES = 50_000_000
STEP_BYTES = 100_000_000
PIXELS = 40_000_000
EXPANDED_BYTES = 1_000_000_000
ENTRIES = 1_000
RATIO = 100
IMAGES = {".png", ".jpg", ".jpeg", ".webp", ".heic", ".heif"}
MESHES = {".stl", ".obj", ".ply", ".glb", ".gltf", ".off", ".usd", ".usdz", ".3mf"}
ARCHIVES = {".usdz", ".3mf"}
STEPS = {".step", ".stp"}


class Rejected(ValueError):
    pass


def worker_only():
    if os.environ.get("CLAY_ROLE") != "worker":
        raise Rejected("File processing requires the Clay worker")


def byte_limit(suffix):
    if suffix in IMAGES:
        return IMAGE_BYTES
    if suffix in MESHES:
        return MESH_BYTES
    if suffix in STEPS:
        return STEP_BYTES
    raise Rejected("unsupported hosted upload type")


def validate(path, name=None):
    if os.environ.get("CLAY_HOSTED") != "true":
        return
    worker_only()
    path = Path(path)
    suffix = Path(name or path).suffix.lower()
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= byte_limit(suffix):
        raise Rejected("upload byte limit or non-regular file")
    with path.open("rb") as stream:
        magic = stream.read(4)
        stream.seek(0)
        if suffix in ARCHIVES:
            archive(stream, info.st_size)
        elif magic.startswith(b"PK"):
            raise Rejected("archive disguised as another format")
        elif suffix in IMAGES:
            image(stream, info.st_size, suffix)


def validate_tree(value, existing_only=False):
    if isinstance(value, dict):
        for item in value.values():
            validate_tree(item, existing_only=existing_only)
    elif isinstance(value, (list, tuple)):
        for item in value:
            validate_tree(item, existing_only=existing_only)
    elif isinstance(value, str) and Path(value).suffix.lower() in IMAGES | MESHES | STEPS:
        if not existing_only or Path(value).exists():
            validate(value)


def validate_image(path):
    if os.environ.get("CLAY_HOSTED") != "true":
        return
    worker_only()
    if Path(path).suffix.lower() not in IMAGES:
        raise Rejected("unsupported hosted image type")
    validate(path)


def dimensions(width, height):
    if width <= 0 or height <= 0 or width * height > PIXELS:
        raise Rejected("decoded pixel limit")


def read(stream, size):
    data = stream.read(size)
    if len(data) != size:
        raise Rejected("truncated image header")
    return data


def image(stream, size, suffix):
    if suffix == ".png":
        if read(stream, 8) != b"\x89PNG\r\n\x1a\n":
            raise Rejected("invalid PNG header")
        length, kind = struct.unpack(">I4s", read(stream, 8))
        if length != 13 or kind != b"IHDR":
            raise Rejected("invalid PNG dimensions")
        width, height = struct.unpack(">II", read(stream, 8))
        dimensions(width, height)
        stream.seek(33)
        while stream.tell() < size:
            length, kind = struct.unpack(">I4s", read(stream, 8))
            if kind == b"acTL":
                raise Rejected("animated images are not supported")
            if stream.tell() + length + 4 > size:
                raise Rejected("invalid PNG chunk")
            stream.seek(length + 4, 1)
            if kind == b"IEND":
                return
        raise Rejected("missing PNG end")
    if suffix in {".jpg", ".jpeg"}:
        if read(stream, 2) != b"\xff\xd8":
            raise Rejected("invalid JPEG header")
        found = False
        while stream.tell() < size:
            if read(stream, 1) != b"\xff":
                raise Rejected("invalid JPEG marker")
            marker = read(stream, 1)[0]
            while marker == 0xFF:
                marker = read(stream, 1)[0]
            if marker in {0xD9, 0xDA}:
                if found:
                    return
                raise Rejected("missing JPEG dimensions")
            if marker in {0xD8, 0x01} or 0xD0 <= marker <= 0xD7:
                continue
            length = struct.unpack(">H", read(stream, 2))[0]
            end = stream.tell() + length - 2
            if length < 2 or end > size:
                raise Rejected("invalid JPEG segment")
            if marker in {0xC0, 0xC1, 0xC2}:
                if length < 8:
                    raise Rejected("invalid JPEG dimensions")
                _, height, width = struct.unpack(">BHH", read(stream, 5))
                dimensions(width, height)
                found = True
            stream.seek(end)
        raise Rejected("missing JPEG data")
    if suffix == ".webp":
        header = read(stream, 12)
        if header[:4] != b"RIFF" or header[8:] != b"WEBP" or int.from_bytes(header[4:8], "little") + 8 != size:
            raise Rejected("invalid WebP header")
        found = False
        while stream.tell() < size:
            kind, length = struct.unpack("<4sI", read(stream, 8))
            stop = stream.tell() + length + (length & 1)
            if stop > size:
                raise Rejected("invalid WebP chunk")
            if kind == b"VP8X":
                if length != 10:
                    raise Rejected("invalid WebP dimensions")
                data = read(stream, 10)
                if data[0] & 0x02:
                    raise Rejected("animated images are not supported")
                dimensions(1 + int.from_bytes(data[4:7], "little"), 1 + int.from_bytes(data[7:10], "little"))
                found = True
            elif kind == b"VP8L":
                if length < 5:
                    raise Rejected("invalid WebP dimensions")
                data = read(stream, 5)
                if data[0] != 0x2F:
                    raise Rejected("invalid WebP dimensions")
                bits = int.from_bytes(data[1:], "little")
                dimensions(1 + (bits & 0x3FFF), 1 + ((bits >> 14) & 0x3FFF))
                found = True
            elif kind == b"VP8 ":
                if length < 10:
                    raise Rejected("invalid WebP dimensions")
                data = read(stream, 10)
                if data[3:6] != b"\x9d\x01\x2a":
                    raise Rejected("invalid WebP dimensions")
                width, height = struct.unpack("<HH", data[6:10])
                dimensions(width & 0x3FFF, height & 0x3FFF)
                found = True
            elif kind in {b"ANIM", b"ANMF"}:
                raise Rejected("animated images are not supported")
            stream.seek(stop)
        if not found:
            raise Rejected("missing WebP dimensions")
        return
    if suffix in {".heic", ".heif"}:
        pixels = _heif_boxes(stream, size)
        if not 0 < pixels <= PIXELS:
            raise Rejected("decoded pixel limit or missing HEIF dimensions")
        return
    raise Rejected("unsupported image header")


def _heif_boxes(stream, end, depth=0):
    if depth > 8:
        raise Rejected("HEIF nesting limit")
    pixels = 0
    while stream.tell() < end:
        start = stream.tell()
        length, kind = struct.unpack(">I4s", read(stream, 8))
        header = 8
        if length == 1:
            length = struct.unpack(">Q", read(stream, 8))[0]
            header = 16
        if length == 0:
            length = end - start
        stop = start + length
        if length < header or stop > end:
            raise Rejected("invalid HEIF box")
        if kind == b"ispe":
            if length != header + 12:
                raise Rejected("invalid HEIF dimensions")
            _, width, height = struct.unpack(">III", read(stream, 12))
            dimensions(width, height)
            pixels += width * height
        elif kind in {b"meta", b"iprp", b"ipco"}:
            if kind == b"meta":
                read(stream, 4)
            pixels += _heif_boxes(stream, stop, depth + 1)
        if pixels > PIXELS:
            raise Rejected("decoded pixel limit")
        stream.seek(stop)
    return pixels


def archive(stream, size):
    stream.seek(max(0, size - 65557))
    tail = stream.read()
    offset = tail.rfind(b"PK\x05\x06")
    if offset < 0 or len(tail) < offset + 22:
        raise Rejected("invalid ZIP directory")
    _, disk, directory_disk, disk_entries, entries, directory_size, directory_offset, comment_size = struct.unpack(
        "<4s4H2IH", tail[offset:offset + 22]
    )
    if entries > ENTRIES:
        raise Rejected("archive entry limit")
    if disk or directory_disk or disk_entries != entries or directory_size > 1_000_000:
        raise Rejected("unsupported ZIP directory")
    if directory_offset + directory_size != size - len(tail) + offset or offset + 22 + comment_size != len(tail):
        raise Rejected("invalid ZIP directory bounds")
    stream.seek(0)
    with zipfile.ZipFile(stream) as zipped:
        files = zipped.infolist()
        if len(files) != entries:
            raise Rejected("archive entry count mismatch")
        total = 0
        names = set()
        for item in files:
            name = item.orig_filename.replace("\\", "/")
            parts = PurePosixPath(name).parts
            if not name or "\x00" in name or name.startswith("/") or ".." in parts or ":" in name:
                raise Rejected("archive absolute path or traversal")
            normalized = PurePosixPath(name).as_posix()
            if normalized in names:
                raise Rejected("duplicate archive entry")
            names.add(normalized)
            mode = stat.S_IFMT(item.external_attr >> 16)
            if mode not in {0, stat.S_IFREG, stat.S_IFDIR}:
                raise Rejected("archive link or special file")
            if item.flag_bits & 1 or item.compress_type not in {zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED}:
                raise Rejected("unsupported ZIP encoding")
            extra = item.extra
            while extra:
                if len(extra) < 4:
                    raise Rejected("invalid ZIP extra field")
                field, length = struct.unpack("<HH", extra[:4])
                if len(extra) < 4 + length or field not in {0x5455, 0x7875, 0x1986}:
                    raise Rejected("unsupported ZIP extra field")
                extra = extra[4 + length:]
            total += item.file_size
            if total > EXPANDED_BYTES:
                raise Rejected("archive expanded byte limit")
            if item.file_size > max(item.compress_size, 1) * RATIO:
                raise Rejected("archive expansion ratio")
            if Path(name).suffix.lower() in IMAGES and item.file_size > IMAGE_BYTES:
                raise Rejected("archive image byte limit")
        intervals = []
        for item in files:
            stream.seek(item.header_offset)
            header = read(stream, 30)
            signature, _, flags, method, _, _, crc, compressed, expanded, name_size, extra_size = struct.unpack(
                "<4s5H3I2H", header
            )
            if signature != b"PK\x03\x04" or flags != item.flag_bits or method != item.compress_type:
                raise Rejected("ZIP local header mismatch")
            local_name = read(stream, name_size).decode("utf-8" if flags & 0x800 else "cp437")
            if local_name != item.orig_filename:
                raise Rejected("ZIP local path mismatch")
            if not flags & 8 and (crc, compressed, expanded) != (item.CRC, item.compress_size, item.file_size):
                raise Rejected("ZIP local size mismatch")
            extra = read(stream, extra_size)
            while extra:
                if len(extra) < 4:
                    raise Rejected("invalid ZIP extra field")
                field, length = struct.unpack("<HH", extra[:4])
                if len(extra) < 4 + length or field not in {0x5455, 0x7875, 0x1986}:
                    raise Rejected("unsupported ZIP extra field")
                extra = extra[4 + length:]
            data_start = stream.tell()
            data_end = data_start + item.compress_size
            if data_end > directory_offset or item.header_offset < 0:
                raise Rejected("ZIP data outside archive")
            intervals.append((item.header_offset, data_end))
            inspect_member(stream, item)
        previous_end = 0
        for start, end in sorted(intervals):
            if start < previous_end:
                raise Rejected("overlapping ZIP entries")
            previous_end = end


def inspect_member(stream, item):
    suffix = Path(item.filename).suffix.lower()
    inflater = zlib.decompressobj(-15) if item.compress_type == zipfile.ZIP_DEFLATED else None
    remaining = item.compress_size
    count = crc = 0
    chunks = []
    prefix = b""
    while remaining:
        compressed = read(stream, min(65536, remaining))
        remaining -= len(compressed)
        pending = compressed
        while pending:
            chunk = inflater.decompress(pending, 65536) if inflater else pending
            pending = inflater.unconsumed_tail if inflater else b""
            count += len(chunk)
            if count > item.file_size or count > EXPANDED_BYTES:
                raise Rejected("archive expanded byte limit")
            crc = zlib.crc32(chunk, crc)
            if len(prefix) < 4:
                prefix += chunk[:4 - len(prefix)]
                if prefix.startswith(b"PK"):
                    raise Rejected("nested archive")
            if suffix in IMAGES:
                chunks.append(chunk)
    if inflater and (not inflater.eof or inflater.unused_data):
        raise Rejected("invalid archive compression stream")
    if count != item.file_size or crc != item.CRC:
        raise Rejected("archive size or checksum mismatch")
    if suffix in IMAGES:
        image(io.BytesIO(b"".join(chunks)), count, suffix)


if __name__ == "__main__":
    try:
        validate(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else None)
    except Exception as error:
        print(str(error))
        sys.exit(1)
