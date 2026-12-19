"""Synthetic phone photos of thick tools lying on the Clay mat, for honest tracing numbers.

synth.py paints each tool flat onto the page, so its photos have no parallax. Here each tool is a
library mesh at its real thickness, resting on the mat the way it would settle, and the phone is
a perspective camera at a typical pose: 40-60 cm away, 1x or 2x zoom, tilted up to 20°. Every
point of the page shows what the ray from the lens to it meets first, so a tool's top lands on
the mat beyond its footprint and a round handle hides the paper under its flanks, as in a real
photo. Tools are shaded (Lambert, with a glint on steel) and cast soft shadows from an area light
and the room around it. That page then goes through synth.py's camera: the homography, blur,
noise and JPEG.

The truth is each tool's footprint, its mesh projected straight down onto the mat: what a pocket
has to hold. Each tool's silhouette as the lens sees it is kept too, so the tracer's own error and
parallax can be told apart.

    uv run --project py python -m clay_py.synth3d --out DIR [--count 25]   # accuracy study
"""

import argparse
import functools
import json
import math
import re
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np
import shapely
import trimesh
from PIL import Image
from scipy import ndimage, optimize
from shapely import affinity
from shapely.geometry import Polygon, box
from shapely.ops import unary_union

from clay_py import mat, mesh_input, synth, trace

S = synth.PAGE_PX_PER_MM
SHADE_PX_PER_MM = 4
KEY_SAMPLES = 48  # directions across the key light's disk, for its penumbra
SKY_SAMPLES = 32  # directions over the room, for the soft darkening round a tall tool
BOUNCE = 0.3  # light the paper throws back up onto a tool's underside
GAP_MM = 15.0  # a finger's width between tools, as the mat asks
EDGE_BAND_MM = 15.0  # a tool whose outline comes this close to where tracing stops is near the edge
MIDDLE_MM = 45.0  # a tool whose centre is this close to the page's is in the middle
INF = math.inf

FINISHES = {  # linear albedo, specular strength, shininess
    **{name: (rgb, 0.08, 20) for name, rgb in synth.PAINTS.items()},
    "steel": (synth.PAINTS["steel"], 0.5, 40),
    "dark steel": (synth.PAINTS["dark steel"], 0.35, 30),
    "brass": ((0.40, 0.28, 0.08), 0.45, 30),
}
CHOICES = {  # the finishes a part may get, picked per photo
    "handle": synth.HANDLES,
    "case": ["yellow", "black", "red", "orange"],
    "body": ["yellow", "red", "green", "blue"],
    "colour": ["red", "orange", "yellow", "blue", "green"],
    "ferrule": ["brass", "steel"],
    "dark": ["black", "dark steel"],
}


@dataclass(frozen=True)
class Tool:
    scad: str  # OpenSCAD that draws it in its library pose; the library's modules are in scope
    parts: tuple  # (finish, ((axis, lo, hi), ...)): the first whose ranges hold a triangle's centre paints it
    sides: str  # what tracing is told (trace.SIDES): "straight" or "round" if it's this thick all along, else "uneven"
    stand: bool = False  # the library pose stands it up, so turn it onto its side (+Y up)


def _below(axis, at):
    return ((axis, -INF, at),)


KIT = {
    "chisel": Tool(
        "chisel(blade_width = 19, blade_length = 60, handle_length = 95, handle_d = 22, ferrule_d = 16)",
        (("handle", _below("x", 2.5)), ("ferrule", _below("x", 14.5)), ("steel", ())),
        "uneven",
    ),
    "narrow chisel": Tool(
        "chisel(blade_width = 12, blade_length = 55, handle_length = 90, handle_d = 22, ferrule_d = 15)",
        (("handle", _below("x", 2.5)), ("ferrule", _below("x", 14.5)), ("steel", ())),
        "uneven",
    ),
    "screwdriver": Tool(
        "screwdriver(handle_length = 90, handle_d = 28, shaft_length = 80, shaft_d = 6)",
        (("handle", _below("x", 5)), ("steel", ())),
        "uneven",
    ),
    "tape measure": Tool(
        "tape_measure(depth = 45, clip = 0)",
        (("black", (("x", 34, INF), ("z", -INF, 16))), ("case", ())),
        "straight",
        stand=True,
    ),
    "drill": Tool(
        "cordless_drill(chuck_d = 34, chuck_length = 36, body_d = 46, body_length = 80, grip_width = 32, "
        "grip_depth = 42, grip_height = 70, battery_length = 80, battery_width = 58, battery_height = 36)",
        (("black", _below("z", 110)), ("black", (("x", 29.5, INF),)), ("body", ())),
        "uneven",
        stand=True,
    ),
    "pen": Tool(
        "rotate([0, 90, 0]) cylinder(d = 12, h = 140, center = true, $fn = 64)",
        (("black", (("x", 45, INF),)), ("colour", ())),
        "round",
    ),
    "block": Tool("translate([-30, -20, 0]) cube([60, 40, 40])", (("wood", ()),), "straight"),
    "knife": Tool("utility_knife()", (("black", (("y", 13, INF),)), ("case", ())), "straight"),
    "hex keys": Tool("hex_key_set(length = 90, height = 30, thickness = 28)", (("dark", ()),), "straight"),
    "pliers": Tool("pliers(length = 180, width = 44, thickness = 12)", (("handle", _below("x", -11)), ("dark steel", ())), "straight"),
    "ruler": Tool("steel_ruler(length = 150, width = 19, thickness = 0.8)", (("steel", ()),), "straight"),
    "pencil": Tool("pencil()", (("wood", (("x", 67, INF),)), ("colour", ())), "straight"),
}
SCENES = [  # the study's tool sets: what shares a page on the user's bench
    ["chisel", "narrow chisel", "screwdriver", "pen"],
    ["tape measure", "block", "pencil"],
    ["drill", "pen"],
    ["knife", "hex keys", "chisel", "ruler"],
    ["pliers", "tape measure", "narrow chisel"],
]


# --- the tools --------------------------------------------------------------------


@functools.cache
def model(name: str) -> tuple[trimesh.Trimesh, np.ndarray, Polygon]:
    """A kit tool at rest on the mat, centred on its footprint: the mesh (mm, z up), each
    triangle's index into the tool's parts, and the footprint, the mesh projected straight down."""
    tool = KIT[name]
    with tempfile.TemporaryDirectory() as tmp:
        src, stl = Path(tmp) / "m.scad", Path(tmp) / "m.stl"
        uses = [f"use <{synth.LIBRARY / m}.scad>\n" for m in sorted(set(re.findall(r"(\w+)\s*\(", tool.scad))) if (synth.LIBRARY / f"{m}.scad").is_file()]
        src.write_text("".join(uses) + tool.scad + ";\n")
        subprocess.run(["openscad", "--backend=manifold", "-o", str(stl), str(src)], check=True, capture_output=True, stdin=subprocess.DEVNULL)
        mesh = mesh_input.load(stl, force="mesh")
    parts = _paint(mesh.triangles_center, tool.parts)
    if tool.stand:
        mesh.apply_transform(trimesh.transformations.rotation_matrix(math.pi / 2, [1, 0, 0]))
    mesh.apply_transform(_rest(mesh))
    top = _top_view(mesh)
    x0, y0, x1, y1 = top.bounds
    shift = np.array([-(x0 + x1) / 2, -(y0 + y1) / 2, -mesh.bounds[0, 2]])
    mesh.apply_translation(shift)
    return mesh, parts, affinity.translate(top, *shift[:2])


def _paint(centres, parts) -> np.ndarray:
    """Each triangle's part: the first of `parts` whose ranges hold its centre."""
    out = np.full(len(centres), len(parts) - 1)
    for k in reversed(range(len(parts))):
        hit = np.ones(len(centres), bool)
        for axis, lo, hi in parts[k][1]:
            c = centres[:, "xyz".index(axis)]
            hit &= (c >= lo) & (c < hi)
        out[hit] = k
    return out


def _rest(mesh) -> np.ndarray:
    """The smallest turn that lets a mesh settle from its pose: onto the stable pose whose down
    is nearest straight down, so a chisel lies on its handle and the tip of its blade."""
    poses, _ = trimesh.poses.compute_stable_poses(mesh)
    downs = np.array([T[:3, :3].T @ [0, 0, -1.0] for T in poses])
    down = downs[np.argmin(downs[:, 2])]
    axis = np.cross(down, [0, 0, -1.0])
    if np.linalg.norm(axis) < 1e-9:
        return np.eye(4)
    # trimesh.geometry.align_vectors would also spin it about the vertical
    return trimesh.transformations.rotation_matrix(math.acos(min(1.0, -down[2])), axis)


def _top_view(mesh) -> Polygon:
    """The union of the mesh's triangles projected onto the mat, like synth.top_view."""
    t = mesh.triangles[:, :, :2]
    twice = (t[:, 1, 0] - t[:, 0, 0]) * (t[:, 2, 1] - t[:, 0, 1]) - (t[:, 1, 1] - t[:, 0, 1]) * (t[:, 2, 0] - t[:, 0, 0])
    union = unary_union([Polygon(tri) for tri, a in zip(t, twice) if abs(a) > 1e-9])
    return union.buffer(0.01, join_style="mitre").buffer(-0.01, join_style="mitre")


@functools.cache
def _corner_normals(name: str, crease: float = 30.0) -> np.ndarray:
    return corner_normals(model(name)[0], crease)


def corner_normals(mesh, crease: float = 30.0) -> np.ndarray:
    """Each face corner's normal for smooth shading: the area-weighted mean of the faces round its
    vertex that turn less than `crease` degrees from the face's own, so a round handle shades
    smoothly and a block's edges stay sharp. In the mesh's own frame."""
    fn, area, vf = mesh.face_normals, mesh.area_faces, mesh.vertex_faces
    out = np.zeros((len(mesh.faces), 3, 3))
    for k in range(3):
        nb = vf[mesh.faces[:, k]]
        valid = nb >= 0
        nbn = fn[np.where(valid, nb, 0)]
        near = valid & (np.einsum("mvj,mj->mv", nbn, fn) > math.cos(math.radians(crease)))
        total = (nbn * (area[np.where(valid, nb, 0)] * near)[..., None]).sum(axis=1)
        out[:, k] = total / np.linalg.norm(total, axis=1, keepdims=True)
    return out


def posed(name, angle, x, y) -> tuple[np.ndarray, np.ndarray, Polygon]:
    """A tool turned `angle` degrees and moved to (x, y) in the scene frame: its vertices, its
    corner normals, and its footprint."""
    mesh, _, top = model(name)
    c, s = math.cos(math.radians(angle)), math.sin(math.radians(angle))
    R = np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]])
    return mesh.vertices @ R.T + [x, y, 0], _corner_normals(name) @ R.T, affinity.translate(affinity.rotate(top, angle, origin=(0, 0)), x, y)


# --- the phone and the light --------------------------------------------------------------


def phone(paper, rng, distance, tilt, f35, portrait=True, sensor=(3024, 4032)):
    """A phone `distance` mm from the point on the page it aims at, tilted `tilt` degrees from
    straight down: the homography from page mm to photo px, where the lens was (scene frame), and
    the photo's size, `sensor` (short side, long side) turned as held. None when no aim keeps the
    whole page in the frame."""
    size = tuple(sensor) if portrait else tuple(reversed(sensor))
    w, h = size
    w_mm, h_mm = mat.page_size(paper)
    f = f35 / 43.27 * math.hypot(w, h)
    K = np.array([[f, 0, (w - 1) / 2], [0, f, (h - 1) / 2], [0, 0, 1]])
    to_scene = np.array([[1, 0, -w_mm / 2], [0, -1, h_mm / 2], [0, 0, 1]])
    corners = np.array([[0, 0], [w_mm, 0], [w_mm, h_mm], [0, h_mm]], float)
    t = math.radians(tilt)
    for _ in range(60):
        aim = np.append(rng.normal(0, 8, 2), 0.0)
        a = rng.uniform(0, 2 * math.pi)
        spin = math.radians(rng.normal(0, 4)) + (0 if portrait else math.pi / 2)
        eye = aim + distance * np.array([math.sin(t) * math.cos(a), math.sin(t) * math.sin(a), math.cos(t)])
        fwd = (aim - eye) / distance
        hint = np.array([math.cos(spin), math.sin(spin), 0.0])  # the photo's +x, on the mat
        right = hint - (hint @ fwd) * fwd
        right /= np.linalg.norm(right)
        R = np.array([right, np.cross(fwd, right), fwd])
        H = K @ np.column_stack([R[:, 0], R[:, 1], -R @ eye]) @ to_scene
        p = cv2.perspectiveTransform(corners[None], H)[0]
        if (p > 0.02 * np.array([w, h])).all() and (p < 0.98 * np.array([w, h])).all():
            return H, eye, size
    return None


def _basis(d):
    u = np.cross(d, [1.0, 0, 0] if abs(d[0]) < 0.9 else [0, 1.0, 0])
    u /= np.linalg.norm(u)
    return u, np.cross(d, u)


def lights(rng) -> dict:
    """A soft key light from near overhead and the room round it, as directions toward the light
    sampled over the lamp's disk and over the sky, with the key's share of the light on open paper."""
    zen, az = math.radians(rng.uniform(5, 35)), rng.uniform(0, 2 * math.pi)
    key = np.array([math.sin(zen) * math.cos(az), math.sin(zen) * math.sin(az), math.cos(zen)])
    u, v = _basis(key)
    # an even sunflower over the lamp's disk: random samples would leave steps in the penumbra
    i = np.arange(KEY_SAMPLES)
    r = np.tan(math.radians(rng.uniform(4, 12)) * np.sqrt((i + 0.5) / KEY_SAMPLES))
    phi = i * math.pi * (3 - math.sqrt(5)) + rng.uniform(0, 2 * math.pi)
    disk = key + r[:, None] * (np.cos(phi)[:, None] * u + np.sin(phi)[:, None] * v)
    # the room: cosine-weighted over the sky, stratified, up to 80 degrees from the zenith
    i = np.arange(SKY_SAMPLES)
    rho = math.sin(math.radians(80)) * np.sqrt((i + rng.uniform(0, 1, SKY_SAMPLES)) / SKY_SAMPLES)
    ang = i * math.pi * (3 - math.sqrt(5)) + rng.uniform(0, 2 * math.pi)
    sky = np.column_stack([rho * np.cos(ang), rho * np.sin(ang), np.sqrt(1 - rho**2)])
    return {
        "key": key,
        "key_samples": disk / np.linalg.norm(disk, axis=1, keepdims=True),
        "sky_samples": sky,
        "key_share": rng.uniform(0.55, 0.8),
    }


def _occlusion(tools, directions, paper) -> np.ndarray:
    """The share of `directions` that each mat point (at SHADE_PX_PER_MM) can't see past the
    tools: each tool's triangles cast along each direction onto the mat."""
    k = SHADE_PX_PER_MM
    w, h = mat.page_size(paper)
    acc = np.zeros((round(h * k), round(w * k)), np.float32)
    hit = np.zeros(acc.shape, np.uint8)
    for d in directions:
        hit[:] = 0
        for V, F in tools:
            p = V[:, :2] - d[:2] * (V[:, 2:3] / d[2])
            px = np.round(np.column_stack([(p[:, 0] + w / 2) * k - 0.5, (h / 2 - p[:, 1]) * k - 0.5]) * 16).astype(np.int32)
            for tri in px[F]:
                cv2.fillConvexPoly(hit, tri, 1, cv2.LINE_8, 4)
        acc += hit
    return acc / len(directions)


# --- drawing the page as the phone sees it ------------------------------------------------


def _draw(lit, name, pose, finishes, eye, light, paper) -> Polygon:
    mesh, parts, _ = model(name)
    V, normals, _ = posed(name, *pose)
    return draw(lit, V, mesh.faces, normals, parts, finishes, eye, light, paper)


def draw(lit, V, F, normals, parts, finishes, eye, light, paper) -> Polygon:
    """Lay one mesh over `lit` (the page in linear light at S px/mm) as the lens at `eye` sees
    it: vertices `V` and corner `normals` in the scene frame, each face's index into `finishes`
    in `parts`. Returns its silhouette on the mat (page mm): the region its outline should trace."""
    w_mm, h_mm = mat.page_size(paper)
    q = eye[:2] + (V[:, :2] - eye[:2]) * (eye[2] / (eye[2] - V[:, 2:3]))  # each vertex, seen from the lens, on the mat
    uv = np.column_stack([q[:, 0] + w_mm / 2, h_mm / 2 - q[:, 1]])  # page mm
    face_n = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
    face_n /= np.maximum(np.linalg.norm(face_n, axis=1, keepdims=True), 1e-12)
    front = np.nonzero(np.einsum("ij,ij->i", face_n, eye - V[F[:, 0]]) > 0)[0]
    t = uv[F[front]]
    twice = (t[:, 1, 0] - t[:, 0, 0]) * (t[:, 2, 1] - t[:, 0, 1]) - (t[:, 1, 1] - t[:, 0, 1]) * (t[:, 2, 0] - t[:, 0, 0])
    silhouette = unary_union([Polygon(tri) for tri, a in zip(t, twice) if abs(a) > 1e-9])
    silhouette = silhouette.buffer(0.005, join_style="mitre").buffer(-0.005, join_style="mitre")
    alpha, (r0, c0) = synth._coverage(silhouette, S)

    # Colours: the front faces in the painter's order, lowest first, into a face-id buffer. On a
    # mesh this simple a ray rarely meets two front faces; the outline itself comes from `alpha`.
    ids = np.full(alpha.shape, -1, np.int32)
    px = np.round((uv * S - 0.5 - [c0, r0]) * 16).astype(np.int32)
    for f in front[np.argsort(V[F[front]][:, :, 2].max(axis=1))]:
        cv2.fillConvexPoly(ids, px[F[f]], int(f), cv2.LINE_8, 4)
    rows, cols = np.nonzero(ids >= 0)
    f = ids[rows, cols]
    ground = np.column_stack([(cols + c0 + 0.5) / S - w_mm / 2, h_mm / 2 - (rows + r0 + 0.5) / S, np.zeros(len(f))])
    n = face_n[f]
    a0 = V[F[f, 0]]
    s = np.einsum("ij,ij->i", n, a0 - eye) / np.einsum("ij,ij->i", n, ground - eye)
    P = eye + s[:, None] * (ground - eye)  # where the ray meets the face
    e1, e2, d = V[F[f, 1]] - a0, V[F[f, 2]] - a0, P - a0
    d00, d01, d11 = (e1 * e1).sum(1), (e1 * e2).sum(1), (e2 * e2).sum(1)
    d20, d21 = (d * e1).sum(1), (d * e2).sum(1)
    den = np.maximum(d00 * d11 - d01**2, 1e-12)
    b1 = np.clip((d11 * d20 - d01 * d21) / den, 0, 1)
    b2 = np.clip((d00 * d21 - d01 * d20) / den, 0, 1)
    b0 = np.clip(1 - b1 - b2, 0, 1)
    nrm = b0[:, None] * normals[f, 0] + b1[:, None] * normals[f, 1] + b2[:, None] * normals[f, 2]
    nrm /= np.maximum(np.linalg.norm(nrm, axis=1, keepdims=True), 1e-12)

    albedo, ks, shine = (np.asarray(v)[parts[f]] for v in zip(*finishes))
    key = light["key"]
    e_key, e_sky = light["key_share"] / key[2], 1 - light["key_share"]
    ndl = nrm @ key
    diffuse = e_key * np.maximum(ndl, 0) + e_sky * (1 + nrm[:, 2]) / 2 + BOUNCE * (1 - nrm[:, 2]) / 2
    view = eye - P
    half = view / np.linalg.norm(view, axis=1, keepdims=True) + key
    half /= np.linalg.norm(half, axis=1, keepdims=True)
    glint = ks * e_key * (ndl > 0) * np.maximum((nrm * half).sum(1), 0) ** shine
    colour = np.zeros(alpha.shape + (3,), np.float32)
    colour[rows, cols] = albedo * diffuse[:, None] + glint[:, None]
    # Edge pixels no face centre reached take their neighbour's colour; `alpha` blends them.
    if (missing := (alpha > 0) & (ids < 0)).any():
        _, (ir, ic) = ndimage.distance_transform_edt(ids < 0, return_indices=True)
        colour[missing] = colour[ir[missing], ic[missing]]

    patch = lit[r0 : r0 + alpha.shape[0], c0 : c0 + alpha.shape[1]]
    a = alpha[: patch.shape[0], : patch.shape[1], None]
    patch *= 1 - a
    patch += a * colour[: patch.shape[0], : patch.shape[1]]
    return silhouette


def page(paper, laid, eye, light, rng) -> tuple[np.ndarray, list[Polygon]]:
    """The page as the phone at `eye` sees it, in linear light at S px/mm: the printed mat under
    the tools' soft shadows, the tools drawn over it in perspective, and uneven light over all.
    `laid` is [(name, (angle, x, y), finishes)]. Also returns each tool's silhouette on the mat
    (page mm), what a perfect tracer would find."""
    bodies = []
    for name, pose, finishes in laid:
        mesh, parts, _ = model(name)
        V, normals, _ = posed(name, *pose)
        bodies.append((V, mesh.faces, normals, parts, finishes))
    return lit_page(paper, bodies, eye, light, rng)


def lit_page(paper, bodies, eye, light, rng) -> tuple[np.ndarray, list[Polygon]]:
    """`page` for meshes already in the scene frame: `bodies` is [(V, F, normals, parts,
    finishes)], drawn in order, so a later one lies over an earlier one."""
    w_mm, h_mm = mat.page_size(paper)
    rows, cols = round(h_mm * S), round(w_mm * S)
    printed = np.asarray(mat.render(paper)[0])
    ink = cv2.resize(printed, (cols, rows), interpolation=cv2.INTER_NEAREST_EXACT) < 128
    tint = synth.PAPER * rng.uniform(0.97, 1.03, 3)
    lit = np.empty((rows, cols, 3), np.float32)
    lit[:] = tint
    lit[ink] = synth.INK

    tools = [(V, F) for V, F, *_ in bodies]
    share = light["key_share"]
    shade = share * (1 - _occlusion(tools, light["key_samples"], paper)) + (1 - share) * (1 - _occlusion(tools, light["sky_samples"], paper))
    lit *= cv2.resize(shade, (cols, rows), interpolation=cv2.INTER_LINEAR)[..., None]
    seen = [draw(lit, *body, eye, light, paper) for body in bodies]

    k = SHADE_PX_PER_MM
    yy, xx = np.mgrid[0 : round(h_mm * k), 0 : round(w_mm * k)] / k
    d = rng.uniform(0, 2 * math.pi)
    ramp = ((xx - w_mm / 2) * math.cos(d) + (yy - h_mm / 2) * math.sin(d)) / math.hypot(w_mm, h_mm)
    falloff = (1 + rng.uniform(0.2, 0.4) * ramp) * (1 - 0.12 * (((xx - w_mm / 2) / w_mm) ** 2 + ((yy - h_mm / 2) / h_mm) ** 2))
    falloff = cv2.resize(falloff.astype(np.float32), (cols, rows), interpolation=cv2.INTER_LINEAR)
    cast = np.array([1.0, rng.uniform(0.94, 1.0), rng.uniform(0.84, 0.97)]) if rng.random() < 0.6 else np.array([rng.uniform(0.9, 0.97), rng.uniform(0.95, 1.0), 1.0])
    return lit * falloff[..., None] * cast.astype(np.float32), seen


# --- laying tools on the page --------------------------------------------------------------


def traceable(paper) -> Polygon:
    """Where a traced outline can lie without touching anything tracing masks, in the scene frame."""
    w, h = mat.page_size(paper)
    inset = trace.EDGE_INSET_MM + 2
    region = box(inset, inset, w - inset, h - inset)
    m = trace.PRINT_MARGIN_MM + 2
    for c in mat.markers(paper).values():
        region = region.difference(box(*(c.min(axis=0) - m), *(c.max(axis=0) + m)))
    for x0, y0, x1, y1 in mat.printed_boxes(paper).values():
        region = region.difference(box(x0 - m, y0 - m, x1 + m, y1 + m))
    return affinity.affine_transform(region, [1, 0, 0, -1, -w / 2, h / 2])


def place(names, paper, eye, rng, spot="mixed") -> list[tuple[str, tuple]]:
    """Scene-frame poses (angle, x, y) for the tools, in order, a finger's width apart, each where
    its outline, seen from the lens at `eye`, stays clear of what tracing masks. `spot` asks for
    them in the middle (the first one; the rest anywhere), near the edges, or alternating ("mixed").
    A tool that can't be placed is left out."""
    region = traceable(paper)
    edge = region.boundary
    placed = []
    for k, name in enumerate(names):
        mesh, _, top = model(name)
        grow = eye[2] / (eye[2] - mesh.bounds[1, 2])
        want = spot if spot != "mixed" else ("middle" if k % 2 == 0 else "edge")
        if want == "middle" and k > 0 and spot == "middle":
            want = None
        for attempt in range(600):
            if attempt == 300:
                want = None
            angle = rng.normal(90, 6) if rng.random() < 0.8 else rng.uniform(0, 180)
            shape = affinity.rotate(top, angle, origin=(0, 0))
            bx0, by0, bx1, by1 = shape.bounds
            ax0, ay0, ax1, ay1 = region.bounds
            if bx1 - bx0 >= ax1 - ax0 or by1 - by0 >= ay1 - ay0:
                continue
            x, y = rng.uniform(ax0 - bx0, ax1 - bx1), rng.uniform(ay0 - by0, ay1 - by1)
            here = affinity.translate(shape, x, y)
            # what the phone traces lies between the footprint and its top pushed out from the nadir
            seen = here.union(affinity.scale(here, grow, grow, origin=(eye[0], eye[1]))).convex_hull
            if not region.contains(seen) or any(here.distance(o) < GAP_MM or seen.distance(s) < 4 for o, s, *_ in placed):
                continue
            if want == "edge" and edge.distance(seen) > EDGE_BAND_MM:
                continue
            if want == "middle" and math.hypot(*here.centroid.coords[0]) > MIDDLE_MM:
                continue
            placed.append((here, seen, name, (angle, x, y), want or "anywhere"))
            break
    return [(name, pose, where) for _, _, name, pose, where in placed]


# --- the photo -------------------------------------------------------------------------------


def photo(out, seed, paper="letter", tools=None, distance=None, zoom=None, tilt=None, spot="mixed", exif=True, min_area=150.0) -> dict:
    """Write a synthetic photo of thick tools to `out` and return its ground truth: each tool's
    footprint (scene frame), thickness, the `sides` tracing should be told, and the true camera.
    The phone is `distance` mm from where it aims (40-60 cm), at 1x or 2x `zoom`, tilted `tilt`°.
    Holes under `min_area` mm² (a ruler's hanging hole) are left out of the truth, as tracing
    leaves them out."""
    rng = np.random.default_rng(seed)
    tools = list(tools or SCENES[seed % len(SCENES)])
    zoom = int(zoom or rng.choice([1, 2]))
    distance = float(distance or rng.uniform(480 if zoom == 2 else 400, 600))
    tilt = float(rng.uniform(0, 20) if tilt is None else tilt)
    f35 = float(rng.choice([24, 26])) * zoom
    cam = phone(paper, rng, distance, tilt, f35, portrait=rng.random() < 0.8)
    if cam is None:
        raise ValueError(f"the page doesn't fit a {zoom}x photo from {distance:.0f} mm")
    H, eye, size = cam
    laid, truth = [], []
    # Steel ranges from dull grey to a blade that catches the lamp almost paper-white.
    bright = rng.uniform(0, 1)
    steel = (np.asarray(FINISHES["steel"][0]) * (0.4 + 0.6 * bright), 0.15 + 0.35 * bright, 40)
    for name, pose, where in place(tools, paper, eye, rng, spot):
        tool = KIT[name]
        finishes = []
        for finish, _ in tool.parts:
            pick = str(rng.choice(CHOICES[finish])) if finish in CHOICES else finish
            albedo, ks, shine = steel if pick == "steel" else FINISHES[pick]
            finishes.append((np.asarray(albedo, np.float32), ks, shine))
        laid.append((name, pose, finishes))
        mesh = model(name)[0]
        truth.append({
            "name": name, "polygon": _big_holes(posed(name, *pose)[2], min_area), "thickness": round(float(mesh.bounds[1, 2]), 2),
            "sides": tool.sides, "angle": pose[0], "where": where,
        })
    light = lights(rng)
    lit, seen = page(paper, laid, eye, light, rng)
    w_mm, h_mm = mat.page_size(paper)
    for t, s in zip(truth, seen):
        t["seen"] = _big_holes(affinity.affine_transform(s, [1, 0, 0, -1, -w_mm / 2, h_mm / 2]), min_area)

    photo_px_per_mm = shoot(out, lit, paper, H, size, f35, exif, rng)
    camera = {
        "height_mm": float(eye[2]), "nadir": [float(eye[0]), float(eye[1])], "tilt_deg": tilt, "zoom": zoom,
        "f35": f35, "distance_mm": distance, "px_per_mm": photo_px_per_mm, "size": list(size),
    }
    result = {"paper": paper, "photo": str(out), "objects": truth, "camera": camera, "exif": exif}
    saved = [{**t, "polygon": _rings(t["polygon"]), "seen": _rings(t["seen"])} for t in truth]
    Path(out).with_suffix(".json").write_text(json.dumps({**result, "objects": saved}))
    return result


def shoot(out, lit, paper, H, size, f35, exif, rng) -> float:
    """The phone's photo of `lit` (the page in linear light at S px/mm) through `H` (page mm to
    photo px): blur, the table round the page, vignetting, noise and JPEG, written to `out`.
    Returns the photo's px/mm at the page's centre."""
    w_mm, h_mm = mat.page_size(paper)
    # The page is drawn finer than a far-off phone sees it: blur it first, as a sensor pixel would.
    w, h = size
    centre = cv2.perspectiveTransform(np.array([[[w_mm / 2, h_mm / 2], [w_mm / 2 + 1, h_mm / 2]]]), H)[0]
    photo_px_per_mm = float(np.linalg.norm(centre[1] - centre[0]))
    if (ratio := S / photo_px_per_mm) > 1.2:
        lit = cv2.GaussianBlur(lit, (0, 0), 0.5 * math.sqrt(ratio**2 - 1))
    warp = H @ np.array([[1 / S, 0, 0.5 / S], [0, 1 / S, 0.5 / S], [0, 0, 1]])
    img = cv2.warpPerspective(lit, warp, size, flags=cv2.INTER_LINEAR)
    cover = cv2.warpPerspective(np.ones(lit.shape[:2], np.float32), warp, size, flags=cv2.INTER_LINEAR)
    del lit
    table = np.array(rng.choice([(0.22, 0.12, 0.05), (0.06, 0.06, 0.065), (0.35, 0.33, 0.3)]), np.float32)
    grain = cv2.resize(rng.uniform(0.8, 1.2, (h // 64, w // 64)).astype(np.float32), size, interpolation=cv2.INTER_CUBIC)
    img += (1 - cover)[..., None] * table * grain[..., None]
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    r2 = ((xx - w / 2) ** 2 + (yy - h / 2) ** 2) / ((w / 2) ** 2 + (h / 2) ** 2)
    img *= (1 - rng.uniform(0.1, 0.3) * r2)[..., None] * rng.uniform(0.92, 1.05)
    img = cv2.GaussianBlur(img, (0, 0), rng.uniform(0.6, 1.2))
    srgb = synth.encode(img) * 255 + rng.normal(0, rng.uniform(1.5, 3.5), img.shape) + rng.normal(0, 1.0, img.shape[:2] + (1,))
    rgb = np.clip(np.round(srgb), 0, 255).astype(np.uint8)
    out = Path(out)
    out.parent.mkdir(parents=True, exist_ok=True)
    meta = Image.Exif()
    meta[0x010F] = "Clay synth3d"
    if exif:
        meta[0x8769] = {0xA405: int(f35)}
    Image.fromarray(rgb).save(out, "JPEG", quality=int(rng.integers(80, 93)), exif=meta)
    return photo_px_per_mm


def _big_holes(poly, min_area) -> Polygon:
    poly = max(getattr(poly, "geoms", [poly]), key=lambda g: g.area)
    return Polygon(poly.exterior, [r for r in poly.interiors if Polygon(r).area >= min_area])


def _rings(poly) -> list:
    poly = max(getattr(poly, "geoms", [poly]), key=lambda g: g.area)
    return [list(poly.exterior.coords), *[list(r.coords) for r in poly.interiors]]


def load(path) -> dict:
    """The ground truth `photo` wrote beside a photo (its .json), with its shapes as polygons."""
    truth = json.loads(Path(path).read_text())
    for t in truth["objects"]:
        t["polygon"], t["seen"] = (Polygon(t[k][0], t[k][1:]) for k in ("polygon", "seen"))
    return truth


# --- measuring a trace against the footprints -------------------------------------------------


def _sdf(poly: Polygon, bounds, res) -> tuple[np.ndarray, tuple]:
    """Signed distance to a polygon's boundary on a grid (mm, positive outside), and the grid's origin."""
    x0, y0, x1, y1 = bounds
    shape = (math.ceil((y1 - y0) / res) + 1, math.ceil((x1 - x0) / res) + 1)
    inside = np.zeros(shape, np.uint8)
    parts = getattr(poly, "geoms", [poly])
    rings = [np.round(((np.asarray(r.coords) - [x0, y0]) / res) * 16).astype(np.int32) for p in parts for r in (p.exterior, *p.interiors)]
    cv2.fillPoly(inside, rings, 1, cv2.LINE_8, 4)  # even-odd: the holes stay empty
    out = cv2.distanceTransform(1 - inside, cv2.DIST_L2, cv2.DIST_MASK_PRECISE)
    into = cv2.distanceTransform(inside, cv2.DIST_L2, cv2.DIST_MASK_PRECISE)
    return (out - into) * res, (x0, y0)


def pocket_fit(tool: Polygon, pocket: Polygon, res=0.1) -> dict:
    """Slide the tool to its best place in a pocket cut exactly to `pocket` (no clearance): `tight`
    is how far it still sticks out there (0 when it goes in; a pocket's 0.5 mm clearance takes up
    to 0.5), `loose` the widest gap round it, and `slide` how far it moved from where it lay."""
    reach = 12.0
    x0, y0, x1, y1 = pocket.bounds
    sdf, (ox, oy) = _sdf(pocket, (x0 - reach, y0 - reach, x1 + reach, y1 + reach), res)
    edge = shapely.get_coordinates(shapely.segmentize(tool.boundary, 0.2))

    def worst(v):
        c = (edge + v - [ox, oy]) / res
        return float(ndimage.map_coordinates(sdf, [c[:, 1], c[:, 0]], order=1, mode="nearest").max())

    steps = np.arange(-8, 8.01, 0.5)
    grid = min(((worst((dx, dy)), (dx, dy)) for dx in steps for dy in steps))
    best = optimize.minimize(worst, grid[1], method="Nelder-Mead", options={"xatol": 0.01, "fatol": 0.005, "initial_simplex": [grid[1], np.add(grid[1], [0.3, 0]), np.add(grid[1], [0, 0.3])]})
    v = best.x if best.fun < grid[0] else np.asarray(grid[1])
    moved = affinity.translate(tool, *v)
    rim = shapely.points(shapely.get_coordinates(shapely.segmentize(pocket.boundary, 0.2)))
    return {"tight": max(0.0, min(best.fun, grid[0])), "loose": float(shapely.distance(rim, moved.boundary).max()), "slide": float(np.hypot(*v))}


def _along(poly, angle):
    """Length and width of a polygon along a tool's own axes (its long axis at `angle` degrees)."""
    x0, y0, x1, y1 = affinity.rotate(poly, -angle, origin=(0, 0)).bounds
    return x1 - x0, y1 - y0


def apart(got: Polygon, truth: Polygon) -> dict:
    """How far apart two outlines lie, in mm: `hausdorff` between their boundaries, `over` (how far
    `got` reaches past `truth`) and `under` (how far `truth` reaches past `got`)."""
    a = shapely.points(shapely.get_coordinates(shapely.segmentize(got.boundary, 0.1)))
    b = shapely.points(shapely.get_coordinates(shapely.segmentize(truth.boundary, 0.1)))
    return {
        "hausdorff": float(synth.hausdorff(got, truth)),
        "over": float(shapely.distance(a, truth).max()),
        "under": float(shapely.distance(b, got).max()),
    }


def errors(truth: Polygon, got: Polygon, angle: float) -> dict:
    """How an outline differs from a tool's footprint (`apart`), with its `length` and `width`
    along the tool's axes, traced minus true, and the fit of a pocket cut to it."""
    (tl, tw), (gl, gw) = _along(truth, angle), _along(got, angle)
    return {**apart(got, truth), "length": gl - tl, "width": gw - tw, **pocket_fit(truth, got)}


def compare(truth, outlines, rules=None) -> list[dict]:
    """Each tool's footprint against the traced outline that overlaps it most: as traced, and after
    each of `rules` (name -> fn(outline, camera, thickness, sides)) with the trace's own camera
    estimate and with the true camera."""
    rules = rules or {}
    traced = [(o, synth.traced_polygon(o)) for o in outlines["objects"]]
    est = outlines["camera"]
    true = {"height_mm": truth["camera"]["height_mm"], "nadir": truth["camera"]["nadir"]}
    rows = []
    for t in truth["objects"]:
        want = t["polygon"]
        o, got = max(traced, key=lambda og: og[1].intersection(want).area, default=(None, None))
        row = {k: t[k] for k in ("name", "thickness", "sides", "where")}
        if o is None or got.intersection(want).area < 0.5 * want.area:
            rows.append({**row, "found": False})
            continue
        centre = np.asarray(want.centroid.coords[0])
        row |= {
            "found": True, "id": o["id"], "touches_edge": o["touches_edge"], "incomplete": bool(o.get("incomplete")),
            "reach_mm": float(np.linalg.norm(np.asarray(want.exterior.coords) - true["nadir"], axis=1).max()),
            "off_nadir_mm": float(np.linalg.norm(centre - true["nadir"])),
            "seen": apart(got, t["seen"]),  # the tracer's own error, parallax aside
            "traced": errors(want, got, t["angle"]),
        }
        for rule, fix in rules.items():
            for label, cam in (("est", est), ("true", true)):
                row[f"{rule}/{label}"] = errors(want, fix(got, cam, t["thickness"], t["sides"]), t["angle"])
        rows.append(row)
    return rows


# --- the study ------------------------------------------------------------------------------------


POSES = [(1, 400), (1, 500), (1, 600), (2, 500), (2, 600)]  # (zoom, distance mm)


def study(out_dir, count=25, first_seed=3000, rules=None) -> dict:
    """Render `count` photos over the typical poses (each of POSES with each of SCENES, tilt 0-20°,
    tools in the middle and near the edges), trace them, and measure every tool's footprint error."""
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    rules = rules if rules is not None else {"fixed": trace.footprint}
    rows, photos = [], []
    for k in range(count):
        seed = first_seed + k
        zoom, distance = POSES[(k // len(SCENES)) % len(POSES)]
        spot = ["middle", "edge", "mixed"][k % 3]
        t0 = time.monotonic()
        truth = photo(out / f"{seed}.jpg", seed, tools=SCENES[k % len(SCENES)], zoom=zoom, distance=distance, spot=spot)
        t1 = time.monotonic()
        done = trace.trace(truth["photo"], out / str(seed), "auto", 150.0)
        t2 = time.monotonic()
        outlines = json.loads(Path(done["outlines"]).read_text())
        found = compare(truth, outlines, rules)
        cam = truth["camera"]
        pose = {"seed": seed, "zoom": zoom, "distance_mm": distance, "tilt_deg": round(cam["tilt_deg"], 1),
                "height_mm": round(cam["height_mm"], 1), "px_per_mm": round(cam["px_per_mm"], 2), "spot": spot}
        rows += [{**r, **pose} for r in found]
        est = outlines["camera"]
        photos.append({
            **pose, "tools": len(truth["objects"]), "traced": done["count"],
            "camera_err": {"height_mm": round(est["height_mm"] - cam["height_mm"], 2),
                           "nadir_mm": round(float(np.hypot(*np.subtract(est["nadir"], cam["nadir"]))), 2)},
            "synth_s": round(t1 - t0, 1), "trace_s": round(t2 - t1, 1), "warnings": done["warnings"],
        })
        print(json.dumps({key: v for key, v in photos[-1].items() if key != "warnings"}), flush=True)
    summary = summarise(rows, list(rules))
    (out / "study.json").write_text(json.dumps({"summary": summary, "photos": photos, "objects": rows}, indent=1, default=str))
    return summary


def summarise(rows, rules) -> dict:
    """Mean and worst errors by tool: the tracer's own against the silhouette (`seen`), and the
    footprint's as traced and after each rule, with the trace's camera and the true one."""
    found = [r for r in rows if r.get("found")]
    table = {}
    for name in sorted({r["name"] for r in found}):
        mine = [r for r in found if r["name"] == name]
        entry = {"n": len(mine), "thickness": mine[0]["thickness"], "sides": mine[0]["sides"]}
        entry["seen"] = {key: {"mean": round(float(np.mean([r["seen"][key] for r in mine])), 2),
                               "worst": round(float(max(r["seen"][key] for r in mine)), 2)} for key in ("over", "under")}
        for variant in ["traced"] + [f"{rule}/{cam}" for rule in rules for cam in ("est", "true")]:
            got = [r[variant] for r in mine if variant in r]
            if got:
                entry[variant] = {
                    key: {"mean": round(float(np.mean([g[key] for g in got])), 2), "worst": round(float(max(g[key] for g in got)), 2)}
                    for key in ("hausdorff", "over", "under", "tight", "loose")
                } | {"fits": f"{sum(g['tight'] <= 0.5 for g in got)}/{len(got)}"}
        table[name] = entry
    return {"objects": len(rows), "missed": len(rows) - len(found), "by_tool": table}


if __name__ == "__main__":
    p = argparse.ArgumentParser(description="trace synthetic photos of thick tools on the Clay mat and report the footprint errors")
    p.add_argument("--out", required=True)
    p.add_argument("--count", type=int, default=25)
    p.add_argument("--seed", type=int, default=3000)
    a = p.parse_args()
    print(json.dumps(study(a.out, a.count, a.seed), indent=1, default=str))
