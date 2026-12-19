"""Mesh imports with hosted preflight and no unchecked material images."""

import os
from pathlib import Path, PurePosixPath
import xml.etree.ElementTree as ET
import zipfile

import numpy as np
import trimesh

from clay_py.events import UserError
from clay_py.upload_validation import validate

_THREEMF_UNITS_MM = {
    "micron": 0.001,
    "millimeter": 1.0,
    "centimeter": 10.0,
    "inch": 25.4,
    "foot": 304.8,
    "meter": 1000.0,
}


def _local_tag(tag: str) -> str:
    return tag.rsplit("}", 1)[-1] if "}" in tag else tag


def _parse_transform(raw: str | None) -> np.ndarray:
    if not raw:
        return np.eye(4, dtype=np.float64)
    vals = [float(v) for v in raw.split()]
    if len(vals) != 12:
        return np.eye(4, dtype=np.float64)
    # 3MF stores a 4x3 affine matrix in row-major order for row vectors [x, y, z, 1].
    mat = np.eye(4, dtype=np.float64)
    mat[0, :3] = vals[0:3]
    mat[1, :3] = vals[3:6]
    mat[2, :3] = vals[6:9]
    mat[3, :3] = vals[9:12]
    return mat


def _apply_row_transform(verts: np.ndarray, mat: np.ndarray) -> np.ndarray:
    if len(verts) == 0:
        return verts
    return verts @ mat[:3, :3] + mat[3, :3]


def _normalize_zip_member(raw_path: str) -> str:
    cleaned = raw_path.lstrip("/")
    norm = PurePosixPath(cleaned)
    if ".." in norm.parts:
        raise UserError(f"unsafe 3MF internal path: {raw_path}")
    return norm.as_posix()


def _parse_3mf_model(zf: zipfile.ZipFile, member: str, cache: dict) -> tuple[float, dict, list]:
    if member in cache:
        return cache[member]
    with zf.open(member) as fh:
        root = ET.parse(fh).getroot()
    unit_scale = _THREEMF_UNITS_MM.get((root.attrib.get("unit") or "millimeter").lower(), 1.0)
    objects: dict[str, dict] = {}
    build_items: list[tuple[str, np.ndarray]] = []

    for child in root:
        tag = _local_tag(child.tag)
        if tag == "resources":
            for res in child:
                if _local_tag(res.tag) != "object":
                    continue
                oid = res.attrib.get("id")
                if not oid:
                    continue
                mesh_data = None
                components = []
                for sub in res:
                    sub_tag = _local_tag(sub.tag)
                    if sub_tag == "mesh":
                        verts = []
                        faces = []
                        for mchild in sub:
                            mtag = _local_tag(mchild.tag)
                            if mtag == "vertices":
                                for v in mchild:
                                    if _local_tag(v.tag) == "vertex":
                                        verts.append((
                                            float(v.attrib["x"]),
                                            float(v.attrib["y"]),
                                            float(v.attrib["z"]),
                                        ))
                            elif mtag == "triangles":
                                for t in mchild:
                                    if _local_tag(t.tag) == "triangle":
                                        faces.append((
                                            int(t.attrib["v1"]),
                                            int(t.attrib["v2"]),
                                            int(t.attrib["v3"]),
                                        ))
                        if verts and faces:
                            mesh_data = (
                                np.asarray(verts, dtype=np.float64),
                                np.asarray(faces, dtype=np.int64),
                            )
                    elif sub_tag == "components":
                        for comp in sub:
                            if _local_tag(comp.tag) != "component":
                                continue
                            cid = comp.attrib.get("objectid")
                            if not cid:
                                continue
                            # 3MF production extension stores external model path in {ns}path.
                            ext_path = None
                            for k, v in comp.attrib.items():
                                if _local_tag(k) == "path":
                                    ext_path = v
                                    break
                            components.append((
                                ext_path,
                                cid,
                                _parse_transform(comp.attrib.get("transform")),
                            ))
                objects[oid] = {"mesh": mesh_data, "components": components}
        elif tag == "build":
            for item in child:
                if _local_tag(item.tag) == "item":
                    oid = item.attrib.get("objectid")
                    if oid:
                        build_items.append((oid, _parse_transform(item.attrib.get("transform"))))

    result = (unit_scale, objects, build_items)
    cache[member] = result
    return result


def _load_3mf(path: str) -> trimesh.Trimesh:
    cache: dict = {}
    meshes: list[trimesh.Trimesh] = []

    with zipfile.ZipFile(path, "r") as zf:
        names = set(zf.namelist())
        root_member = next(
            (n for n in zf.namelist() if n.lower() == "3d/3dmodel.model"),
            next((n for n in zf.namelist() if n.lower().endswith(".model")), None),
        )
        if not root_member:
            raise UserError(f"{path} has no 3MF model entry")

        root_scale, root_objects, build_items = _parse_3mf_model(zf, root_member, cache)

        def collect(member: str, oid: str, transform: np.ndarray, depth: int = 0) -> None:
            if depth > 32:
                return
            scale, objects, _ = _parse_3mf_model(zf, member, cache)
            obj = objects.get(oid)
            if not obj:
                return
            if obj["mesh"] is not None:
                verts, faces = obj["mesh"]
                world_verts = _apply_row_transform(verts * scale, transform)
                meshes.append(trimesh.Trimesh(vertices=world_verts, faces=faces, process=False))
            for ext_path, cid, comp_t in obj["components"]:
                target_member = member
                if ext_path:
                    norm_ext = _normalize_zip_member(ext_path)
                    if norm_ext in names:
                        target_member = norm_ext
                    else:
                        continue
                collect(target_member, cid, comp_t @ transform, depth + 1)

        if build_items:
            for oid, item_t in build_items:
                collect(root_member, oid, item_t)
        else:
            for oid in root_objects:
                collect(root_member, oid, np.eye(4, dtype=np.float64))

        # Fallback: scan any remaining .model files if root build referenced none.
        if not meshes:
            for member in sorted(n for n in names if n.lower().endswith(".model")):
                scale, objects, _ = _parse_3mf_model(zf, member, cache)
                for obj in objects.values():
                    if obj["mesh"] is not None:
                        verts, faces = obj["mesh"]
                        meshes.append(
                            trimesh.Trimesh(vertices=verts * scale, faces=faces, process=False)
                        )

    if not meshes:
        raise UserError(f"{path} contains no triangles")
    if len(meshes) == 1:
        return meshes[0]
    return trimesh.util.concatenate(meshes)


def load(path, **kwargs):
    validate(path)
    if Path(path).suffix.lower() == ".3mf":
        return _load_3mf(path)
    if os.environ.get("CLAY_HOSTED") == "true":
        kwargs["skip_materials"] = True
    return trimesh.load(path, **kwargs)
