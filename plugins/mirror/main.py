"""Mirror: the mirror image of an object in its own box (docs/PLUGINS.md, kind transform)."""

import numpy as np
import trimesh

import clay_plugin as cp


def mirror(mesh: trimesh.Trimesh, axis: str) -> trimesh.Trimesh:
    """The mirror image across the middle of the box, so it stays where it was."""
    i = "xyz".index(axis)
    lo, hi = mesh.bounds
    m = np.eye(4)
    m[i, i] = -1
    m[i, 3] = lo[i] + hi[i]
    out = mesh.copy()
    out.apply_transform(m)  # trimesh turns the faces back outward when the matrix mirrors
    return out


def moved_holes(hardware, axis, lo, hi, tol=0.01):
    """Hardware whose holes the mirror would move: a copy whose mirrored frame
    (position and axis) matches no copy of the same hardware. A hole on the
    mirror plane, or a symmetric pair, stays put."""
    i = "xyz".index(axis)
    moved = []
    for h in hardware:
        if not h["feature"]:
            continue
        frames = [np.array(c, dtype=float).reshape(4, 4) for c in h["copies"]]
        spots = [(f[:3, 3], f[:3, 2]) for f in frames]
        for p, a in spots:
            p2, a2 = p.copy(), a.copy()
            p2[i] = lo[i] + hi[i] - p[i]
            a2[i] = -a[i]
            if not any(np.allclose(p2, q, atol=tol) and np.allclose(a2, b, atol=1e-3) for q, b in spots):
                moved.append(h["id"])
                break
    return moved


def and_list(words):
    return words[0] if len(words) == 1 else f"{', '.join(words[:-1])} and {words[-1]}"


def volumes_refusal(obj):
    """Why a part with volumes can't be mirrored, or None: Clay carves each volume
    where it sits on the part, so the mirror image would carry its hole off that spot."""
    names = [v["name"] for v in obj.get("volumes") or []]
    if not names:
        return None
    they, sit, them = ("it", "sits", "it") if len(names) == 1 else ("they", "sit", "them")
    return (
        f"Mirroring the {obj['name']} would move its {and_list(names)} off where {they} {sit}. "
        f"Remove {them}, or ask in the chat to write {them} into the code first."
    )


def main(req):
    obj = req["inputs"]["object"]
    axis = req["params"]["axis"]

    refusal = volumes_refusal(obj)
    if refusal:
        raise cp.UserError(refusal)

    cp.progress("Loading", 0.1)
    mesh = trimesh.load(obj["stl"], force="mesh", process=False)
    lo, hi = mesh.bounds
    moved = moved_holes(obj["hardware"], axis, lo, hi)
    if moved:
        raise cp.UserError(
            f"Mirroring {obj['id']} would move the holes of {', '.join(moved)} off their hardware. "
            f"Mirror its .scad instead: wrap the body in mirror([{int(axis == 'x')}, {int(axis == 'y')}, {int(axis == 'z')}])."
        )
    cp.progress("Mirroring", 0.5)
    out = mirror(mesh, axis)
    out.export(cp.out_path(req, f"{obj['id']}.stl"))

    size = " x ".join(f"{s:g}" for s in np.round(out.extents, 1))
    sides = {"x": "left to right", "y": "front to back", "z": "top to bottom"}[axis]
    return {
        "summary": f"Mirrored {obj['id']} {sides}; it is {size} mm and sits where it was.",
        "outputs": [{"name": "mesh", "type": "mesh", "file": f"{obj['id']}.stl"}],
        "data": {"axis": axis, "triangles": int(len(out.faces))},
    }


if __name__ == "__main__":
    cp.run(main)
