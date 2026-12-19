"""Writing files that a stopped run must not leave half written."""

import os
from pathlib import Path


def replace(out: Path, write) -> Path:
    """Calls write(tmp) beside `out` and renames tmp over it, so a run stopped at its
    deadline leaves the last `out` whole."""
    out = Path(out)
    tmp = out.with_name(f".{out.stem}.{os.getpid()}.tmp{out.suffix}")
    try:
        write(tmp)
        os.replace(tmp, out)
    finally:
        tmp.unlink(missing_ok=True)
    return out
