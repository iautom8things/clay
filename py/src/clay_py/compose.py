"""`clay-py compose`: a part's body with its adds joined and its carves cut out, and what each
volume did.

One fresh process per part. The spec is a JSON file; matrices are row-major 4x4, in the part's frame:

    {"body": "/p/.clay/out/objects/stand.body.stl",
     "carve": [{"id": "stand_hole", "stl": "/p/.clay/out/objects/stand_hole.stl", "matrix": [16],
                "exact": {"shape": "cylinder", "d": 6, "h": 3.2}}],
     "add": [{"id": "stand_block", "stl": "/p/.clay/out/objects/stand_block.stl", "matrix": [16]}],
     "protect": [{"id": "tape", "stl": "/p/.clay/out/negative/tape__ab12.stl", "matrix": [16]},
                 {"id": "clay_holes()", "stl": "/p/.clay/out/objects/stand.holes.stl", "matrix": [16]}],
     "holes": null,
     "out": "/p/.clay/out/objects/stand.stl.83412.tmp.stl"}

    A' = [add - union(protect) for each add]     no add fills a pocket or a hole the code cut
    U  = union([body] + A')
    F  = U - union(carves)                        carves win, so the order of volumes never matters

`protect` is R, what the part's own code cut (its clay_negative pockets and its clay_holes()), and
it only trims adds: whatever the code put back inside a pocket, a detent or a lip, stays. This
build doesn't cut catalog `holes` yet, so it refuses them. A fit carve's STL is its cutter, grown
by the fit; its `exact` is the nominal shape ({"shape": "box", "size": [x, y, z]}, cylinder `d` and
`h`, or sphere `d`), built as OpenSCAD builds Clay's primitives, and it only says whether the body
already has that hole (`already`).

The result is one line (ARCHITECTURE.md's CLI contract) of raw numbers, which Clay words:

    {"event": "done", "triangles": 5120, "volume_mm3": 31240.5,
     "pieces": {"body": 1, "U": 1, "F": 1}, "hollows": 0,
     "repaired": {"loops": 3, "widest_mm": 2.1, "flipped": false},
     "effects": {"stand_hole": {"removed_mm3": 84.4, "sealed": false, "already": false},
                 "stand_block": {"added_mm3": 1460.0, "trimmed_by": ["tape"], "floats": false}}}

    {"event": "error", "code": "not_closed", "open_edges": 14, "message": "..."}

- Error codes: not_closed (with `open_edges`), inverted, empty, unreadable (with `id` when it is a
  volume's or a protected cut's STL), self_intersecting, and too_large (hosted, with the body's
  `mb`). A failure writes nothing.
- `repaired` is null when there is nothing to say: a closed body that was right side out, or one
  that only needed a duplicate face dropped. `already` is there for fit carves only.
- An add's `added_mm3` is what it adds to the body, `trimmed_by` the protected cuts it reaches by
  more than 1 mm³, and `floats` whether a piece of it sits in a piece of U with none of the body:
  a contact test, since a block standing on a face joins it and one 0.3 mm above it doesn't.
- `pieces` counts decompose()'s positive shells, and again by clay_py.pieces' 1 mm rule when the
  carves raise F's count.
- trimesh, whose import costs half a second, loads only for an ASCII STL, an open body, or a carve
  that splits the part.
"""

import json
import math
import os
from pathlib import Path
from typing import NamedTuple

import numpy as np
from manifold3d import Error, Manifold, Mesh64, OpType

from clay_py.events import UserError

STL = np.dtype([("normal", "<f4", 3), ("v", "<f4", (3, 3)), ("attr", "<u2")])
SEALED = 0.005  # a carve with less than this share of itself outside the body reaches no face
ALREADY = 0.02  # a nominal hole finding less than this share of itself in material is there already
TRIMS = 1.0  # mm3: an add that reaches a protected cut by more than this stops at it
TOUCH = 1e-3  # mm3: a piece of U with less of the body or an add than this holds none
FA, FS = 3.0, 0.5  # OpenSCAD's $fa and $fs in Clay's primitives (Sources.primitive/3)


class Failed(UserError):
    """A part compose can't make. `fields` holds the code, and the numbers Clay words it with."""

    def __init__(self, code: str, message: str, **fields):
        super().__init__(message)
        self.fields = {"code": code, **fields}


class Placed(NamedTuple):
    id: str
    solid: Manifold  # a carve's cutter, an add or a protected cut, placed in the part's frame
    exact: Manifold | None = None  # a fit carve's nominal shape, placed


def run_cli(spec_path) -> dict:
    try:
        raw = json.loads(Path(spec_path).read_text())
    except (OSError, ValueError) as e:
        raise UserError(f"can't read the compose spec: {e}") from e
    if isinstance(raw, dict) and raw.get("zones") is not None and not raw.get("out"):
        body, zones = _measure_spec(raw)
        if os.environ.get("CLAY_HOSTED") == "true":
            _hosted(raw, body)
        return measure_zones(body, zones)
    body, out, carves, adds, protect = _spec(raw)
    if os.environ.get("CLAY_HOSTED") == "true":
        _hosted(raw, body)
    return compose(body, carves, out, adds, protect)


def measure_zones(body_path: str, zones: list[dict]) -> dict:
    """Measure how much of each zone overlaps `body_path`, writing no STL."""
    body, _repaired = _body(body_path)
    placed = [_placed(z, "zone") for z in zones]
    effects = {z.id: {"covers_mm3": round((body ^ z.solid).volume(), 3)} for z in placed}
    return {"effects": effects}


def compose(body_path: str, carves: list[dict], out: str, adds: list[dict], protect: list[dict]) -> dict:
    name = Path(body_path).name
    body, repaired = _body(body_path)
    cuts = [_placed(c, "carve") for c in carves]
    joins = [_placed(a, "add") for a in adds]
    # R only ever trims adds, so a part without one never reads its protected cuts.
    kept = [_placed(p, "protected cut") for p in protect] if joins else []
    R = Manifold.batch_boolean([p.solid for p in kept], OpType.Add)
    trimmed = {a.id: a.solid - R for a in joins}
    U = Manifold.batch_boolean([body, *trimmed.values()], OpType.Add) if joins else body
    F = U - Manifold.batch_boolean([c.solid for c in cuts], OpType.Add)
    if F.is_empty():
        raise Failed("empty", f"the carves take away all of {name}")
    removed = {c.id: (U ^ c.solid).volume() for c in cuts}
    _sane(body, U, F, cuts, removed, name)

    effects = {}
    for c in cuts:
        size = c.solid.volume()
        effect = {"removed_mm3": round(removed[c.id], 3), "sealed": size - removed[c.id] < SEALED * size}
        if c.exact is not None:
            effect["already"] = (body ^ c.exact).volume() < ALREADY * c.exact.volume()
        effects[c.id] = effect
    shells_U = U.decompose()
    floats = _floats(body, shells_U, trimmed)
    for a in joins:
        effects[a.id] = {
            "added_mm3": round((trimmed[a.id] - body).volume(), 3),
            "trimmed_by": [p.id for p in kept if (a.solid ^ p.solid).volume() > TRIMS],
            "floats": floats[a.id],
        }
    pieces, hollows = _pieces(body, U, F, shells_U)
    _write(F, out)
    return {
        "triangles": F.num_tri(),
        "volume_mm3": round(F.volume(), 3),
        "pieces": pieces,
        "hollows": hollows,
        "repaired": repaired,
        "effects": effects,
    }


# --- the spec ------------------------------------------------------------------


def _hosted(raw, body):
    """Hosted Clay's checks on every mesh the spec names, as the CLI makes them for any spec, but
    failing as too_large: the 50 MB mesh cap is what a body runs into."""
    from clay_py.upload_validation import Rejected, validate_tree

    try:
        validate_tree(raw, existing_only=True)
    except Rejected as e:
        mb = round(Path(body).stat().st_size / 1e6, 1)
        raise Failed("too_large", f"{Path(body).name} is too big to carve in hosted Clay ({e})", mb=mb) from e


def _measure_spec(raw) -> tuple[str, list[dict]]:
    if not isinstance(raw, dict) or not (isinstance(raw.get("body"), str) and raw["body"]):
        raise UserError('the compose measure spec needs a "body" path')
    zones = _entries(raw, "zones", "zone")
    ids = [e["id"] for e in zones]
    twice = next((i for i in ids if ids.count(i) > 1), None)
    if twice is not None:
        raise UserError(f"two zones are called {twice}")
    return raw["body"], zones


def _spec(raw) -> tuple[str, str, list[dict], list[dict], list[dict]]:
    if not isinstance(raw, dict) or not all(isinstance(raw.get(k), str) and raw[k] for k in ("body", "out")):
        raise UserError('the compose spec needs "body" and "out" paths')
    if raw.get("holes"):
        raise UserError('this clay-py can\'t cut catalog "holes" yet')
    carves, adds = _entries(raw, "carve", "carve"), _entries(raw, "add", "add")
    protect = _entries(raw, "protect", "protected cut")
    for entries, what in ((carves + adds, "volumes"), (protect, "protected cuts")):
        ids = [e["id"] for e in entries]
        twice = next((i for i in ids if ids.count(i) > 1), None)
        if twice is not None:
            raise UserError(f"two {what} are called {twice}")
    return raw["body"], raw["out"], carves, adds, protect


def _entries(raw, key, label) -> list[dict]:
    """The spec's `key` list: each entry an id, an STL, and a row-major 4x4 that places it."""
    entries = raw.get(key) or []
    if not isinstance(entries, list):
        raise UserError(f'"{key}" must be a list')
    for i, e in enumerate(entries):
        if not isinstance(e, dict) or not isinstance(e.get("id"), str) or not isinstance(e.get("stl"), str):
            raise UserError(f"{label} {i} needs an id and an stl")
        m = np.asarray(e.get("matrix"), dtype=np.float64) if isinstance(e.get("matrix"), list) else None
        if m is None or m.shape != (16,) or not np.isfinite(m).all():
            raise UserError(f"{label} {e['id']}'s matrix must be 16 finite numbers (a row-major 4x4)")
    return entries


# --- reading ---------------------------------------------------------------------


def _read(path) -> tuple[np.ndarray, np.ndarray]:
    """An STL's vertices and faces, welded only where corners are bit for bit the same point."""
    name = Path(path).name
    try:
        data = Path(path).read_bytes()
    except OSError as e:
        raise Failed("unreadable", f"can't read {name}: {e.strerror}") from e
    n = int.from_bytes(data[80:84], "little")
    if len(data) == 84 + 50 * n:
        tri = np.frombuffer(data, STL, count=n, offset=84)["v"]
    else:
        tri = _ascii(path)  # a `solid` header, and a size that isn't the binary count's
    if len(tri) == 0 or not np.isfinite(tri).all():
        raise Failed("unreadable", f"{name} has no triangles, or a corner that isn't a number")
    points = tri.reshape(-1, 3).copy()
    points[points == 0] = 0  # -0.0 is the same point as 0.0
    keys = points.view(np.uint32).view(np.dtype((np.void, 12))).ravel()
    unique, faces = np.unique(keys, return_inverse=True)
    return unique.view(np.float32).reshape(-1, 3), faces.reshape(-1, 3)


def _ascii(path) -> np.ndarray:
    from clay_py import mesh_input

    try:
        mesh = mesh_input.load(path, file_type="stl", force="mesh", process=False)
        return np.asarray(mesh.vertices, np.float32)[np.asarray(mesh.faces, np.int64)]
    except Exception as e:  # whatever trimesh makes of a file that is no STL
        raise Failed("unreadable", f"can't read {Path(path).name} as an STL: {e}") from e


def _manifold(vertices, faces) -> Manifold:
    return Manifold(Mesh64(np.asarray(vertices, np.float64), np.asarray(faces, np.uint64)))


def _body(path) -> tuple[Manifold, dict | None]:
    """The body as a solid, right side out, repaired only if it isn't closed."""
    name = Path(path).name
    vertices, faces = _read(path)
    solid = _manifold(vertices, faces)
    repaired = None
    if solid.status() != Error.NoError:  # NotManifold: read and weld rule out every other status
        import trimesh

        from clay_py import mesh_repair

        closed = mesh_repair.close(trimesh.Trimesh(vertices, faces, process=False))
        open_edges = _open_edges(faces)
        vertices, faces = np.asarray(closed.mesh.vertices), np.asarray(closed.mesh.faces)
        solid = _manifold(vertices, faces)
        if solid.status() != Error.NoError:
            raise Failed("not_closed", f"{name} has gaps the repair couldn't close", open_edges=open_edges)
        if closed.loops:
            repaired = {"loops": closed.loops, "widest_mm": round(closed.widest_mm, 2), "flipped": False}
    if solid.volume() < 0:
        solid = _manifold(vertices, faces[:, ::-1])
        repaired = {**(repaired or {"loops": 0, "widest_mm": 0.0}), "flipped": True}
    if not solid.volume() > _eps(0):  # half of it inside out cancels to about nothing either way up
        raise Failed("inverted", f"{name} is inside out")
    return solid, repaired


def _open_edges(faces) -> int:
    edges = np.sort(faces[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2), axis=1)
    return int((np.unique(edges, axis=0, return_counts=True)[1] == 1).sum())


def _placed(e: dict, kind: str) -> Placed:
    """A spec entry's solid, placed by its matrix; for a fit carve, its nominal shape too."""
    try:
        solid = _manifold(*_read(e["stl"]))
    except Failed as err:
        raise Failed("unreadable", str(err), id=e["id"]) from err
    if solid.status() != Error.NoError or not solid.volume() > 0:
        raise Failed("unreadable", f"{kind} {e['id']} isn't a closed solid", id=e["id"])
    m = np.asarray(e["matrix"], np.float64).reshape(4, 4)[:3]
    exact = None
    if kind == "carve" and e.get("exact") is not None:
        try:
            exact = _primitive(e["exact"])
        except (KeyError, TypeError, ValueError) as err:
            raise UserError(f"carve {e['id']}'s exact shape must be a box size, cylinder d and h, or sphere d") from err
        exact = exact.transform(m)
    return Placed(e["id"], solid.transform(m), exact)


def _primitive(p: dict) -> Manifold:
    """A primitive as Clay's OpenSCAD makes it: a box or a cylinder standing on z = 0, centred in
    XY, and a sphere centred on the origin, with OpenSCAD's polygons for $fa = 3, $fs = 0.5."""
    shape = p["shape"]
    if shape == "box":
        x, y, z = (float(v) for v in p["size"])
        solid = Manifold.cube([x, y, z]).translate([-x / 2, -y / 2, 0])
    elif shape == "cylinder":
        r = float(p["d"]) / 2
        solid = Manifold.cylinder(float(p["h"]), r, r, _fragments(r))
    elif shape == "sphere":
        r = float(p["d"]) / 2
        n = _fragments(r)
        rings = (n + 1) // 2
        phi = np.radians(180 * (np.arange(rings) + 0.5) / rings)[:, None]
        theta = np.radians(360 * np.arange(n) / n)[None, :]
        ring = r * np.sin(phi)
        z = np.broadcast_to(r * np.cos(phi), (rings, n))
        solid = Manifold.hull_points(np.stack([ring * np.cos(theta), ring * np.sin(theta), z], axis=-1).reshape(-1, 3))
    else:
        raise ValueError(shape)
    if solid.is_empty():
        raise ValueError("no volume")
    return solid


def _fragments(r: float) -> int:
    """OpenSCAD's fragment count for a circle of radius r (get_fragments_from_r, $fn = 0)."""
    if r < 2**-20:
        return 3
    return math.ceil(max(min(360 / FA, r * 2 * math.pi / FS), 5))


# --- checks and counts -------------------------------------------------------------


def _eps(volume: float) -> float:
    return 0.001 * abs(volume) + 0.01


def _sane(body, U, F, cuts, removed, name):
    """A body that crosses itself (a repair cap through a wall, two shells overlapping) is a valid
    Manifold whose booleans count material twice or take it away twice. The volumes show it."""
    ok = U.volume() >= body.volume() - _eps(body.volume()) and F.volume() <= U.volume() + _eps(U.volume())
    for c in cuts:
        size = c.solid.volume()
        ok = ok and -_eps(size) <= removed[c.id] <= size + _eps(size)
    if not ok:
        raise Failed("self_intersecting", f"{name} crosses itself, so carving it can't be trusted")


def _floats(body, shells_U, trimmed) -> dict[str, bool]:
    """Whether some of each trimmed add sits in a piece of U that holds none of the body, so it
    would print loose. Manifold joins solids that touch, so this is a contact test: a block standing
    on a face joins the body, and one 0.3 mm above it floats, though the 1 mm piece rule would call
    them one piece."""
    solids = [s for s in shells_U if s.volume() > 0]
    if not trimmed or len(solids) == 1:
        return {i: False for i in trimmed}
    loose = [s for s in solids if (s ^ body).volume() < TOUCH]
    return {i: any((s ^ add).volume() >= TOUCH for s in loose) for i, add in trimmed.items()}


def _pieces(body, U, F, shells_U) -> tuple[dict, int]:
    """Pieces of the body, U and F, counting decompose()'s positive shells only: a sealed hollow is
    a shell of its own, facing in. When the carves raise the count, all three are counted again by
    clay_py.pieces' 1 mm rule, so pieces a print-in-place gap keeps together stay one. Hollows are
    F's inward shells beyond U's."""
    shells = {
        "body": shells_U if U is body else body.decompose(),
        "U": shells_U,
        "F": F.decompose(),
    }
    volumes = {k: [s.volume() for s in v] for k, v in shells.items()}
    counts = {k: sum(v > 0 for v in vs) for k, vs in volumes.items()}
    if counts["F"] > counts["U"]:
        from clay_py.pieces import count

        u = count(_trimesh(U))
        counts = {"body": u if U is body else count(_trimesh(body)), "U": u, "F": count(_trimesh(F))}
    hollows = max(0, sum(v < 0 for v in volumes["F"]) - sum(v < 0 for v in volumes["U"]))
    return counts, hollows


def _trimesh(solid: Manifold):
    import trimesh

    m = solid.to_mesh64()
    return trimesh.Trimesh(np.array(m.vert_properties[:, :3]), np.array(m.tri_verts, dtype=np.int64), process=False)


def _write(solid: Manifold, path):
    m = solid.to_mesh64()
    tri = np.asarray(m.vert_properties)[:, :3][np.asarray(m.tri_verts, dtype=np.int64)]
    normal = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    length = np.linalg.norm(normal, axis=1, keepdims=True)
    records = np.zeros(len(tri), STL)
    records["normal"] = np.divide(normal, length, out=np.zeros_like(normal), where=length > 0)
    records["v"] = tri
    with open(path, "wb") as out:
        out.write(b"clay-py compose".ljust(80, b" "))
        out.write(len(tri).to_bytes(4, "little"))
        out.write(records.tobytes())
