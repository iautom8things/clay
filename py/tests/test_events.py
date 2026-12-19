import json
import math

import numpy as np
import pytest

from clay_py import events


def _strict_loads(line: str):
    def _reject(token: str):
        raise ValueError(f"non-JSON constant: {token}")

    return json.loads(line, parse_constant=_reject)


def test_emit_replaces_non_finite_floats_and_arrays_with_null(capsys):
    events.emit(
        "done",
        nan_val=float("nan"),
        pos_inf=float("inf"),
        neg_inf=float("-inf"),
        np_nan=np.float64("nan"),
        np_inf=np.float32("-inf"),
        nested={"ok": 3.5, "bad": [1.0, math.nan, (math.inf, True, None)]},
        arr=np.array([1.25, np.nan, np.inf, -np.inf]),
    )
    out = capsys.readouterr().out.strip()
    assert "NaN" not in out
    assert "Infinity" not in out

    parsed = _strict_loads(out)
    assert parsed == {
        "event": "done",
        "nan_val": None,
        "pos_inf": None,
        "neg_inf": None,
        "np_nan": None,
        "np_inf": None,
        "nested": {"ok": 3.5, "bad": [1.0, None, [None, True, None]]},
        "arr": [1.25, None, None, None],
    }


def test_progress_drops_non_finite_fraction(capsys):
    events.progress("Slicing", float("nan"))
    events.progress("Packing", float("inf"))
    events.progress("Done", 0.5)
    lines = capsys.readouterr().out.strip().splitlines()
    assert [_strict_loads(line) for line in lines] == [
        {"event": "progress", "stage": "Slicing"},
        {"event": "progress", "stage": "Packing"},
        {"event": "progress", "stage": "Done", "fraction": 0.5},
    ]
