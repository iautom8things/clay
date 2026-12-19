"""The parts of a part's Bambu object (docs/ASSEMBLY.md 4.3): each piece of the part's mesh
(pieces.py) as its own normal part, so Bambu Studio lists the pieces to colour or move one by one
while Clay's plates keep them together; and the volumes other features put on the part, after them
(nothing adds volumes yet: the volume tools will).

It runs on the Bambu path only, after the export-extra hooks and before the package is zipped, so
it counts the pieces of the mesh the hooks left. print_extras paints a part's faces in a plain
mesh object and may wrap the object in components with its colour modifiers. This goes in three
steps: a plain object becomes components with its mesh the first, the way print_extras wraps one;
each piece takes the mesh's place, before any modifiers, since a modifier changes only the normal
parts listed before it; then the other volumes go last, in `order/1`'s order. Each triangle keeps
its attributes (print_extras' paint), and the vertices stay pre-transformed with an identity
`matrix`.
"""

import re
from pathlib import Path
from xml.sax.saxutils import quoteattr

import numpy as np
import trimesh

from clay_py import pieces
from clay_py.export3mf_bambu import mesh_xml

IDENTITY = "1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1"
MODEL = "3D/3dmodel.model"
SETTINGS = "Metadata/model_settings.config"
MAX_PIECES = 64  # a part of more pieces stays one part: Bambu Studio's parts list stops helping
RANK = {"normal_part": 0, "negative_part": 1, "modifier_part": 2, "support_blocker": 3, "support_enforcer": 3}
VERTEX = re.compile(r'<vertex x="([^"]+)" y="([^"]+)" z="([^"]+)"\s*/>')
TRIANGLE = re.compile(r'<triangle v1="(\d+)" v2="(\d+)" v3="(\d+)"([^>]*?)\s*/>')


def write(pkg, parts) -> dict[str, int]:
    """parts: [{"id", "oid", "name", "volumes": [{"id"?, "subtype", "name", "vertices", "faces",
    "metadata", "volume_mm3"}], "object_metadata"?: {key: value}}], a volume's vertices in the frame
    of the object's mesh. Returns how many pieces each part's mesh holds; one of more than
    MAX_PIECES stays one part."""
    model_path, settings_path = Path(pkg) / MODEL, Path(pkg) / SETTINGS
    model, settings = model_path.read_text(), settings_path.read_text()
    next_id = max(int(i) for i in re.findall(r'<object id="(\d+)"', model)) + 1
    found = {}
    for part in parts:
        model, settings, next_id, found[part["id"]] = _write_part(model, settings, next_id, part)
    model_path.write_text(model)
    settings_path.write_text(settings)
    return found


def order(volumes) -> list[dict]:
    """The order volumes go in after the pieces and print_extras' colour modifiers: Bambu Studio's
    order of subtypes, modifiers largest first (a smaller one inside a bigger one wins where they
    overlap), ties by id (or name)."""
    return sorted(volumes, key=lambda v: (RANK[v["subtype"]], -v.get("volume_mm3", 0), v.get("id") or v["name"]))


def _write_part(model, settings, next_id, part):
    oid, name = part["oid"], part["name"]
    obj_meta = part.get("object_metadata") or {}
    top = _object(model, oid)
    wrapped = re.search(r'<component objectid="(\d+)"', top)
    body = _object(model, wrapped.group(1)) if wrapped else top
    rows = TRIANGLE.findall(body)
    if len(rows) != body.count("<triangle "):
        if obj_meta:
            settings = _set_object_metadata(settings, oid, obj_meta)
        return model, settings, next_id, 1  # triangles written some other way: left whole
    index = np.array([r[:3] for r in rows], np.int64).reshape(-1, 3)
    vertices = np.array(VERTEX.findall(body), float).reshape(-1, 3)
    # As the part sits on its plate, so the pieces are numbered in reading order on the bed.
    labels = pieces.group_pieces(trimesh.Trimesh(vertices @ _turn(model, oid), index, process=False))
    found = int(labels.max()) + 1 if len(labels) else 1
    split = 1 < found <= MAX_PIECES
    volumes = order(part.get("volumes") or [])
    if not split and not volumes:
        if obj_meta:
            settings = _set_object_metadata(settings, oid, obj_meta)
        return model, settings, next_id, found

    # 1. A plain object becomes components, its mesh the first.
    if wrapped:
        body_id = int(wrapped.group(1))
    else:
        body_id, next_id = next_id, next_id + 1
        head = re.match(r"<object [^>]*>", top).group(0)
        body = re.sub(r"^<object [^>]*>", f'<object id="{body_id}" type="model">', top)
        top, old = f'{head}<components><component objectid="{body_id}"/></components></object>', top
        model = model.replace(old, body + top, 1)
        settings = _add_parts(settings, oid, _part(body_id, "normal_part", name, {}))

    # 2. Each piece takes the mesh's place.
    if split:
        ids, next_id = list(range(next_id, next_id + found)), next_id + found
        model = model.replace(body, "".join(_piece(i, v, t) for i, (v, t) in zip(ids, _split(body, rows, index, labels), strict=True)), 1)
        component = re.search(rf'<component objectid="{body_id}"([^>]*?)\s*/>', top)
        top, old = top.replace(component.group(0), "".join(f'<component objectid="{i}"{component.group(1)}/>' for i in ids), 1), top
        model = model.replace(old, top, 1)
        settings = _replace_part(settings, oid, body_id, "".join(_part(i, "normal_part", f"{name} {k}", {}) for k, i in enumerate(ids, 1)))

    # 3. Other volumes after them.
    if volumes:
        ids, next_id = list(range(next_id, next_id + len(volumes))), next_id + len(volumes)
        meshes = "".join(mesh_xml(i, trimesh.Trimesh(v["vertices"], v["faces"], process=False)) for i, v in zip(ids, volumes, strict=True))
        model = model.replace(top, meshes + top.replace("</components>", _components(ids) + "</components>", 1), 1)
        settings = _add_parts(settings, oid, "".join(_part(i, v["subtype"], v["name"], v.get("metadata") or {}) for i, v in zip(ids, volumes, strict=True)))

    # 4. Object-level metadata written after hooks (e.g. support_enforcer forcing enable_support).
    if obj_meta:
        settings = _set_object_metadata(settings, oid, obj_meta)
    return model, settings, next_id, found


def _turn(model, oid) -> np.ndarray:
    """The rotation of object `oid`'s build item, for vertices as rows (3MF's convention)."""
    m = re.search(rf'<item objectid="{oid}" transform="([^"]+)"', model)
    return np.array(m.group(1).split()[:9], float).reshape(3, 3) if m else np.eye(3)


def _split(body, rows, index, labels):
    """Each piece's <vertex> and <triangle> XML: its triangles in their order with their own
    attributes, and only the vertices they use, renumbered."""
    vertices = re.findall(r"<vertex [^>]*/>", body)
    for k in range(int(labels.max()) + 1):
        mine = np.flatnonzero(labels == k)
        used = np.unique(index[mine])
        remap = np.full(len(vertices), -1)
        remap[used] = np.arange(len(used))
        tris = "".join(f'<triangle v1="{a}" v2="{b}" v3="{c}"{rows[i][3]}/>' for i, (a, b, c) in zip(mine.tolist(), remap[index[mine]].tolist(), strict=True))
        yield "".join(vertices[i] for i in used.tolist()), tris


def _components(ids) -> str:
    return "".join(f'<component objectid="{i}"/>' for i in ids)


def _piece(oid, vertices, triangles) -> str:
    return f'<object id="{oid}" type="model"><mesh><vertices>{vertices}</vertices><triangles>{triangles}</triangles></mesh></object>'


def _part(pid, subtype, name, metadata) -> str:
    meta = "".join(f"<metadata key={quoteattr(k)} value={quoteattr(str(v))}/>" for k, v in metadata.items())
    return f'<part id="{pid}" subtype="{subtype}"><metadata key="name" value={quoteattr(name)}/><metadata key="matrix" value="{IDENTITY}"/>{meta}</part>'


def _object(text, oid) -> str:
    m = re.search(rf'<object id="{oid}"[^>]*>.*?</object>', text, re.S)
    if not m:
        raise ValueError(f"the 3MF has no object {oid}")
    return m.group(0)


def _add_parts(settings, oid, parts) -> str:
    if not parts:
        return settings
    m = re.search(rf'<object id="{oid}">.*?(</object>)', settings, re.S)
    return settings[: m.start(1)] + parts + settings[m.start(1) :]


def _replace_part(settings, oid, pid, parts) -> str:
    m = re.search(rf'<object id="{oid}">.*?</object>', settings, re.S)
    block = re.sub(rf'<part id="{pid}" subtype="normal_part">.*?</part>', lambda _: parts, m.group(0), count=1, flags=re.S)
    return settings[: m.start()] + block + settings[m.end() :]


def _set_object_metadata(settings, oid, metadata) -> str:
    """Replace or insert object-level <metadata> tags on <object id="{oid}">, never touching <part> tags."""
    m = re.search(rf'(<object id="{oid}">)(.*?)(</object>)', settings, re.S)
    if not m:
        return settings
    inner = m.group(2)
    part_pos = inner.find("<part ")
    head, tail = (inner[:part_pos], inner[part_pos:]) if part_pos != -1 else (inner, "")
    for key, value in metadata.items():
        tag = f"<metadata key={quoteattr(str(key))} value={quoteattr(str(value))}/>"
        pat = re.compile(rf'<metadata key="{re.escape(str(key))}" value="[^"]*"\s*/>')
        if pat.search(head):
            head = pat.sub(lambda _: tag, head, count=1)
        else:
            head += tag
    return settings[: m.start(2)] + head + tail + settings[m.end(2) :]
