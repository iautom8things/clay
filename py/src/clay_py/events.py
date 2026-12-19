import json
import math
import sys

import numpy as np


class UserError(Exception):
    """A failure the caller can act on; its message goes out verbatim."""


def _sanitize(obj):
    if obj is None or isinstance(obj, (bool, str, int)):
        return obj
    if isinstance(obj, np.generic):
        obj = obj.item()
    if isinstance(obj, float):
        return obj if math.isfinite(obj) else None
    if isinstance(obj, np.ndarray):
        return _sanitize(obj.tolist())
    if isinstance(obj, dict):
        return {k: _sanitize(v) for k, v in obj.items()}
    if isinstance(obj, (list, tuple)):
        return [_sanitize(v) for v in obj]
    return _default(obj)


def _default(o):
    if isinstance(o, np.generic):
        item = o.item()
        if isinstance(item, float) and not math.isfinite(item):
            return None
        return item
    if isinstance(o, np.ndarray):
        return _sanitize(o.tolist())
    return str(o)


def emit(event: str, **fields) -> None:
    payload = _sanitize({"event": event, **fields})
    print(json.dumps(payload, default=_default, allow_nan=False), flush=True)


def progress(stage: str, fraction: float | None = None) -> None:
    fields = {"stage": stage}
    if fraction is not None and math.isfinite(fraction):
        fields["fraction"] = round(fraction, 3)
    emit("progress", **fields)


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)
