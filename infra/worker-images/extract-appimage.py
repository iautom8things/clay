"""Extract a type-2 AppImage without executing its architecture-specific runtime."""

import mmap
import struct
import subprocess
import sys
from pathlib import Path

with (
    Path(sys.argv[1]).open("rb") as source,
    mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data,
):
    offset = data.find(b"hsqs")
    while offset >= 0:
        if len(data) >= offset + 96 and struct.unpack_from(
            "<HH", data, offset + 28
        ) == (4, 0):
            subprocess.run(
                [
                    "unsquashfs",
                    "-no-progress",
                    "-processors",
                    "1",
                    "-offset",
                    str(offset),
                    "-dest",
                    sys.argv[2],
                    sys.argv[1],
                ],
                check=True,
            )
            break
        offset = data.find(b"hsqs", offset + 4)
    else:
        raise ValueError("AppImage contains no SquashFS v4 filesystem")
