"""Scale to fit: shrink a model evenly until it fits a printer (docs/PLUGINS.md, kind transform)."""

import numpy as np
import trimesh

import clay_plugin as cp


def factor(extents, usable, margin):
    """The even scale that fits `extents` into `usable` less `margin` per side (1 when it already fits)."""
    room = np.array(usable, dtype=float) - [2 * margin, 2 * margin, margin]
    return float(min(1.0, *(room / np.asarray(extents, dtype=float))))


def scale(mesh: trimesh.Trimesh, f: float) -> trimesh.Trimesh:
    """Scaled by `f` about the middle of its footprint, its floor kept."""
    lo, hi = mesh.bounds
    pivot = [(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, lo[2]]
    m = trimesh.transformations.scale_matrix(f, pivot)
    out = mesh.copy()
    out.apply_transform(m)
    return out


def and_list(words):
    return words[0] if len(words) == 1 else f"{', '.join(words[:-1])} and {words[-1]}"


def volumes_refusal(obj):
    """Why a part with volumes can't be shrunk, or None: Clay carves each volume at
    its size, and its hole would shrink with the part."""
    names = [v["name"] for v in obj.get("volumes") or []]
    if not names:
        return None
    them = "it" if len(names) == 1 else "them"
    return (
        f"Shrinking the {obj['name']} to fit would shrink its {and_list(names)} too. "
        f'Split it to fit instead (plugins_search "split to fit"), or remove {them} first.'
    )


def main(req):
    obj = req["inputs"]["object"]
    printer = req["context"]["printer"]
    refusal = volumes_refusal(obj)
    if refusal:
        raise cp.UserError(refusal)
    holes = [h["id"] for h in obj["hardware"] if h["feature"]]
    if holes:
        raise cp.UserError(
            f"{obj['id']} has hardware in its holes ({', '.join(holes)}): shrinking it would shrink the holes too. "
            "Split it to fit instead (plugins_search \"split to fit\")."
        )

    mesh = trimesh.load(obj["stl"], force="mesh", process=False)
    f = factor(mesh.extents, printer["usable"], req["params"]["margin"])
    size = " x ".join(f"{s:g}" for s in np.round(mesh.extents, 1))
    if f >= 1.0:
        raise cp.UserError(f"{obj['id']} already fits the {printer['title']}: it is {size} mm.")

    cp.progress("Scaling", 0.5)
    out = scale(mesh, f)
    out.export(cp.out_path(req, f"{obj['id']}.stl"))

    new = " x ".join(f"{s:g}" for s in np.round(out.extents, 1))
    pct = round(f * 100)
    warnings = []
    if f < 0.5:
        warnings.append(f"At {pct}% every wall and detail is under half as thick: check printability.")
    return {
        "summary": f"Scaled {obj['id']} to {pct}%, {new} mm, to fit the {printer['title']}.",
        "outputs": [{"name": "mesh", "type": "mesh", "file": f"{obj['id']}.stl"}],
        "warnings": warnings,
        "data": {"factor": round(f, 4), "before_mm": [round(float(x), 2) for x in mesh.extents]},
    }


if __name__ == "__main__":
    cp.run(main)
