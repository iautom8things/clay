"""print_extras at export (docs/PLUGINS.md 4.10): writes each part's entry into the unpacked 3MF.

- seams: seam_position on the object, paint_seam 4/8 on preferred/avoided triangles
- settings: <metadata key value> on the object in Metadata/model_settings.config
- fuzzy skin: the object's fuzzy_skin settings (mode "object"), or paint_fuzzy_skin on its
  triangles with the object's thickness and point distance (mode "painted")
- paint: paint_color on its triangles, Bambu's whole-triangle code for the slot's extruder; a
  colour volume (emboss makes them) becomes a modifier part of the object with the slot's
  extruder, so the object turns into components: its own mesh, then each volume. Erasers
  (paint in the part's own colour) write nothing: the other entries' faces already leave
  out what they took off. Neither does paint kept under later paint with no faces (count 0)

Face sets were saved at plugin_run in the part's own frame. The export turns and moves each
part (and may drop or reorder faces), so faces are found again by their centroids, carried
through the part's export matrix, among the 3MF object's triangles.
"""

import re
from pathlib import Path
from xml.sax.saxutils import quoteattr

import numpy as np
import trimesh
from scipy.spatial import cKDTree

import clay_plugin as cp
from face_sets import open_face_set

MODEL = "3D/3dmodel.model"
SETTINGS = "Metadata/model_settings.config"
TOLERANCE = 0.01  # mm: the 3MF stores vertices to 4 decimals
VERTEX = re.compile(r'<vertex x="([^"]+)" y="([^"]+)" z="([^"]+)"\s*/>')
TRIANGLE = re.compile(r'<triangle v1="(\d+)" v2="(\d+)" v3="(\d+)"([^>]*?)\s*/>')


def paint_code(state: int) -> str:
    """Bambu's (and PrusaSlicer's TriangleSelector) code for a whole, unsplit triangle in `state`:
    the bits are two for "not split", then the state in two bits (1, 2) or 0b11 and four more
    (3 and up), read four at a time, last nibble first. Extruder 1 is "4", 2 "8", 3 "0C", 4 "1C"."""
    if not 1 <= state <= 18:
        raise ValueError(f"no paint code for state {state}")
    if state < 3:
        return "%X" % (state << 2)
    return "%XC" % (state - 3)


class Mesh:
    """One <object> of the 3MF model: its vertices, triangles and their extra attributes."""

    def __init__(self, text: str):
        self.text = text
        self.vertices = np.array(VERTEX.findall(text), dtype=float).reshape(-1, 3)
        rows = TRIANGLE.findall(text)
        self.faces = np.array([r[:3] for r in rows], dtype=np.int64).reshape(-1, 3)
        self.attrs = [dict(re.findall(r'(\w+)="([^"]*)"', r[3])) for r in rows]
        self._tree = None

    def find(self, centroids: np.ndarray) -> np.ndarray:
        """Indices of this mesh's triangles at `centroids` (-1 where none is)."""
        if self._tree is None:
            self._tree = cKDTree(self.vertices[self.faces].mean(axis=1))
        if len(centroids) == 0:
            return np.zeros(0, dtype=np.int64)
        # Sliver triangles can share a centroid to within TOLERANCE, so one nearest lookup
        # would hand two faces the same triangle. Each face takes its nearest free one.
        k = min(8, len(self.faces))
        dist, idx = self._tree.query(centroids, k=k, distance_upper_bound=TOLERANCE)
        dist, idx = dist.reshape(len(centroids), k), idx.reshape(len(centroids), k)
        out, taken = np.full(len(centroids), -1, dtype=np.int64), set()
        for row, (ds, ids) in enumerate(zip(dist, idx)):
            for d, i in zip(ds, ids):
                if np.isfinite(d) and int(i) not in taken:
                    taken.add(int(i))
                    out[row] = i
                    break
        return out

    def paint(self, idx, attr, code):
        for i in idx:
            self.attrs[i][attr] = code

    def xml(self) -> str:
        tris = "".join(
            f'<triangle v1="{a}" v2="{b}" v3="{c}"' + "".join(f' {k}="{v}"' for k, v in self.attrs[i].items()) + "/>" for i, (a, b, c) in enumerate(self.faces)
        )
        return re.sub(r"<triangles>.*</triangles>", lambda _: f"<triangles>{tris}</triangles>", self.text, count=1, flags=re.S)


def object_block(model: str, oid) -> tuple[int, int]:
    m = re.search(rf'<object id="{oid}"[^>]*>.*?</object>', model, re.S)
    if not m:
        raise cp.UserError(f"The 3MF has no object {oid}.")
    return m.span()


def set_metadata(config: str, oid, values: dict) -> str:
    """Sets <metadata key value> on object `oid` in model_settings.config, replacing a key it has."""
    m = re.search(rf'<object id="{oid}">(.*?)</object>', config, re.S)
    if not m:
        raise cp.UserError(f"model_settings.config has no object {oid}.")
    body = m.group(1)
    for k, v in values.items():
        tag = f"<metadata key={quoteattr(k)} value={quoteattr(str(v))}/>"
        pattern = rf'<metadata key="{re.escape(k)}" value="[^"]*"\s*/>'
        body = re.sub(pattern, lambda _, t=tag: t, body, count=1) if re.search(pattern, body) else body + tag
    return config[: m.start(1)] + body + config[m.end(1) :]


IDENTITY = "1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1"


def mesh_xml(oid, vertices, faces) -> str:
    v = "".join(f'<vertex x="{x:.4f}" y="{y:.4f}" z="{z:.4f}"/>' for x, y, z in vertices)
    t = "".join(f'<triangle v1="{a}" v2="{b}" v3="{c}"/>' for a, b, c in faces)
    return f'<object id="{oid}" type="model"><mesh><vertices>{v}</vertices><triangles>{t}</triangles></mesh></object>'


def with_volumes(block, oid, first_id, volumes) -> tuple[str, list[int]]:
    """Object `oid` as components: its mesh moved to object `first_id`, each volume after it. Returns the
    new XML and the ids, body first. volumes: [(vertices, faces)] in the 3MF mesh's frame."""
    head = re.match(r"<object [^>]*>", block).group(0)
    body = block[len(head) :]
    ids = [first_id + k for k in range(len(volumes) + 1)]
    parts = [f'<object id="{ids[0]}" type="model">{body}']
    parts += [mesh_xml(i, v, f) for i, (v, f) in zip(ids[1:], volumes, strict=True)]
    comps = "".join(f'<component objectid="{i}"/>' for i in ids)
    head = re.sub(r'id="[^"]*"', f'id="{oid}"', head, count=1)
    return "".join(parts) + f"{head}<components>{comps}</components></object>", ids


def part_settings(name, ids, slots) -> str:
    """model_settings.config's <part> entries: the body, then a modifier per colour volume with its extruder."""
    out = f'<part id="{ids[0]}" subtype="normal_part"><metadata key="name" value={quoteattr(name)}/><metadata key="matrix" value="{IDENTITY}"/></part>'
    for i, (slot, label) in zip(ids[1:], slots, strict=True):
        out += (
            f'<part id="{i}" subtype="modifier_part"><metadata key="name" value={quoteattr(label)}/>'
            f'<metadata key="matrix" value="{IDENTITY}"/><metadata key="extruder" value="{slot}"/></part>'
        )
    return out


def add_parts(config: str, oid, parts: str) -> str:
    m = re.search(rf'<object id="{oid}">.*?(</object>)', config, re.S)
    if not m:
        raise cp.UserError(f"model_settings.config has no object {oid}.")
    return config[: m.start(1)] + parts + config[m.start(1) :]


def transform(matrix, points) -> np.ndarray:
    m = np.asarray(matrix, dtype=float).reshape(4, 4)
    return points @ m[:3, :3].T + m[:3, 3]


def face_set(project_dir, ref) -> np.ndarray:
    with open_face_set(project_dir, ref["faces"]) as stream, np.load(stream) as z:
        return z[ref["key"] + "_c"].astype(float)


def apply(o, entry, mesh, slots, project_dir, warnings) -> tuple[dict, list[str], list]:
    """One part: the object metadata to set, what was done in words, and its colour volumes
    [(slot, vertices, faces, label)] in the 3MF mesh's frame. Paints `mesh` in place."""
    meta = dict(entry.get("settings") or {})
    done = [", ".join(f"{k} {v}" for k, v in sorted(meta.items()))] if meta else []
    seam = entry.get("seam") or {}
    if seam and entry.get("mesh_sha256") != o.get("source_sha256"):
        raise cp.UserError(f"{o['id']} changed since its seam plan was set: run print_extras again before exporting.")
    if entry.get("mesh_sha256") and o.get("source_sha256") and entry["mesh_sha256"] != o["source_sha256"]:
        warnings.append(f"{o['id']} changed since print_extras ran: run print_extras on it again so its paint and fuzzy skin follow the new shape.")

    def mapped(ref, what, strict=False):
        centroids = face_set(project_dir, ref)
        if strict and len(centroids) != ref["count"]:
            raise cp.UserError(f"{o['id']}: the {what} face set is incomplete: run print_extras again.")
        idx = mesh.find(transform(o["matrix"], centroids))
        found = idx[idx >= 0]
        if strict and (len(found) != len(idx) or not len(found) or len(np.unique(found)) != len(found)):
            raise cp.UserError(f"{o['id']}: the {what} face set is incomplete in the export: run print_extras again.")
        if len(found) < len(idx):
            warnings.append(f"{o['id']}: {len(idx) - len(found)} of the {len(idx)} faces for {what} weren't found in the export, so they print without it.")
        return found

    if seam:
        meta["seam_position"] = seam["position"]
        for kind, state in (("avoid", 2), ("enforce", 1)):
            if seam.get(kind):
                mesh.paint(mapped(seam[kind], f"seam {kind}", strict=True), "paint_seam", paint_code(state))
        done.append(f"{seam['position']} seams: {seam['note']}")
    position = meta.get("seam_position")
    if position in ("random", "nearest"):
        warnings.append(f"{o['id']}: {position} seams can scatter or move across visible walls. Look from the normal viewing angles and prefer a hidden painted line for display parts.")
    fuzzy = entry.get("fuzzy_skin") or {}
    if fuzzy:
        meta["fuzzy_skin_thickness"] = fuzzy["thickness"]
        meta["fuzzy_skin_point_distance"] = fuzzy["point_distance"]
        if fuzzy.get("mode") == "painted":
            found = mapped(fuzzy, "fuzzy skin")
            mesh.paint(found, "paint_fuzzy_skin", paint_code(1))
            done.append(f"fuzzy skin painted on {len(found)} faces")
        else:
            meta["fuzzy_skin"] = "external"
            done.append("fuzzy skin on its outer walls")

    volumes = []
    for x in entry.get("paint") or []:
        if x.get("erase") or x.get("count") == 0:
            continue  # an eraser's work is already in the other entries' face sets; paint under later paint shows nowhere
        slot = slots.get((x["material"], x["color"].lower()))
        if slot is None:
            raise cp.UserError(f"The export has no filament slot for {x['color']} {x['material'].upper()}, the paint on {o['id']}.")
        if x.get("volume"):
            path = Path(project_dir) / x["volume"]
            if not path.is_file():
                raise cp.UserError(f"{o['id']}'s colour volume {x['volume']} is gone: run the plugin that made it again.")
            vol = trimesh.load(path, force="mesh")
            volumes.append((slot, transform(o["matrix"], np.asarray(vol.vertices, dtype=float)), np.asarray(vol.faces), f"{x['color']} paint"))
            done.append(f"{x['color']} (filament {slot}) inside a colour volume")
            continue
        found = mapped(x, f"{x['color']} paint")
        mesh.paint(found, "paint_color", paint_code(slot))
        done.append(f"{x['color']} paint (filament {slot}) on {len(found)} faces")
    return meta, done, volumes


def main(req):
    pkg = Path(req["package_dir"])
    project_dir = req.get("project", {}).get("dir") or "."
    slots = {(f["material"], f["color"].lower()): f["slot"] for f in req["filaments"]}
    model_path, settings_path = pkg / MODEL, pkg / SETTINGS
    model, config = model_path.read_text(), settings_path.read_text()
    warnings, lines, seams = [], [], []
    next_id = max(int(i) for i in re.findall(r'<object id="(\d+)"', model)) + 1
    for i, o in enumerate(req["objects"]):
        cp.progress(f"Print extras for {o['id']}", (i + 0.5) / max(len(req["objects"]), 1))
        start, end = object_block(model, o["object_id"])
        mesh = Mesh(model[start:end])
        meta, done, volumes = apply(o, o.get("extras") or {}, mesh, slots, project_dir, warnings)
        block = mesh.xml() if any("paint_color" in a or "paint_fuzzy_skin" in a or "paint_seam" in a for a in mesh.attrs) else model[start:end]
        if meta:
            config = set_metadata(config, o["object_id"], meta)
        if volumes:
            block, ids = with_volumes(block, o["object_id"], next_id, [(v, f) for _, v, f, _ in volumes])
            next_id += len(ids)
            config = add_parts(config, o["object_id"], part_settings(o.get("name") or o["id"], ids, [(s, label) for s, _, _, label in volumes]))
        model = model[:start] + block + model[end:]
        seam = (o.get("extras") or {}).get("seam")
        position = seam["position"] if seam else meta.get("seam_position")
        if position:
            seams.append({"object": o["id"], "name": o.get("name") or o["id"], "position": position,
                          "note": seam["note"] if seam else "No viewing-angle reason recorded.",
                          "enforced_faces": (seam.get("enforce") or {}).get("count", 0) if seam else 0,
                          "avoided_faces": (seam.get("avoid") or {}).get("count", 0) if seam else 0})
        if done:
            lines.append(f"{o['id']}: " + "; ".join(done))
    model_path.write_text(model)
    settings_path.write_text(config)
    return {"summary": ". ".join(line.rstrip(".") for line in lines) + "." if lines else "No print extras to write.", "warnings": warnings, "seams": seams}


if __name__ == "__main__":
    cp.run(main)
