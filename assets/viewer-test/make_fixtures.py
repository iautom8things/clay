"""Test meshes for the viewer page.

Legacy mode: rack.stl plus a fake vertex-coloured "scan" GLB derived from it.
Scene mode: a tape measure holder on a French cleat, with the tape (fixture, lifts
out along a motion path) and its belt clip (a sub-object that rides along, so both
it and its parent have frames), the wall and cleat (context), a scan (reference)
and a collision, written as fixtures/scene.json in the docs/SCENES.md manifest shape.
Heavy scene (?scene=heavy): a real 200k-triangle scan as the reference and three
real parts (110k, 61k and 49k triangles), written as fixtures/heavy.json, for
measuring frame time.
Plates scene (?scene=plates): four printed parts and a jig, as fixtures/plates.json,
and fixtures/plates-layout.json, the viewer:plates payload Print mode gets for them
(docs/SCENES.md), laid out by hand on two X1C plates.
Figure scene (?scene=figure): a chibi-like figure for Colors, as fixtures/figure.json. Its
mesh is a level set of capsules (manifold3d), so its triangles are even like an AI
figure's and every joint is a concave crease; a nose and feet make it symmetric left to
right only. It carries stored paint (fixtures/figure.paint.bin: the soles from another
rule, the head from Colors), and fixtures/figure-colors.json is the viewer:color payload
that reopens Colors on it.

Run: uv run --project py python assets/viewer-test/make_fixtures.py
"""
import json, math, os, re, shutil, struct, subprocess, tempfile
from pathlib import Path
import numpy as np

SRC = Path(os.environ.get("CLAY_WORKSPACE", "~/Clay")).expanduser()
OUT = Path(__file__).parent / "fixtures"
OPENSCAD = "/opt/homebrew/bin/openscad"
OUT.mkdir(exist_ok=True)


def read_stl(path):
    data = path.read_bytes()
    if data.startswith(b"solid") and b"facet" in data[:300]:
        nums = re.findall(rb"vertex\s+(\S+)\s+(\S+)\s+(\S+)", data)
        return np.array(nums, dtype=np.float32)
    n = struct.unpack("<I", data[80:84])[0]
    rec = np.frombuffer(data[84:84 + n * 50], dtype=np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]))
    return rec["v"].reshape(-1, 3).copy()


def write_glb(path, pos, col):
    blob = pos.tobytes() + col.tobytes()
    gltf = {
        "asset": {"version": "2.0"},
        "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "COLOR_0": 1}}]}],
        "buffers": [{"byteLength": len(blob)}],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": pos.nbytes},
            {"buffer": 0, "byteOffset": pos.nbytes, "byteLength": col.nbytes},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": len(pos), "type": "VEC3",
             "min": pos.min(0).tolist(), "max": pos.max(0).tolist()},
            {"bufferView": 1, "componentType": 5126, "count": len(col), "type": "VEC4"},
        ],
    }
    js = json.dumps(gltf).encode()
    js += b" " * (-len(js) % 4)
    blob += b"\0" * (-len(blob) % 4)
    glb = struct.pack("<III", 0x46546C67, 2, 12 + 8 + len(js) + 8 + len(blob))
    glb += struct.pack("<II", len(js), 0x4E4F534A) + js + struct.pack("<II", len(blob), 0x004E4942) + blob
    path.write_bytes(glb)


def fake_scan(stl, glb, seed=1):
    v = read_stl(stl)
    rng = np.random.default_rng(seed)
    v = v * 1.02 + rng.normal(0, 0.15, v.shape)
    z = (v[:, 2] - v[:, 2].min()) / np.ptp(v[:, 2])
    col = np.stack([0.35 + 0.4 * z, 0.45 + 0.2 * z, 0.55 - 0.3 * z, np.ones_like(z)], 1).astype(np.float32)
    write_glb(glb, v.astype(np.float32), col)
    return len(v) // 3


def legacy():
    for name, src in [("rack.stl", "measuring_tool_mount/rack.stl"), ("other.stl", "hydroponics/collar.stl")]:
        if not (OUT / name).exists():
            shutil.copy(SRC / src, OUT / name)
    fake_scan(OUT / "rack.stl", OUT / "scan.glb")


SCAD = {
    # Open-top pocket for an 80 x 40 tape with a back plate that hangs on the cleat.
    "holder": """
difference() {
  union() {
    translate([-50, -30, 0]) cube([100, 60, 70]);
    translate([-50, -38, 0]) cube([100, 8, 110]);
  }
  translate([-41, -22, 8]) cube([82, 44, 70]);
  translate([0, 0, -1]) cylinder(d = 22, h = 10, $fn = 48);
}""",
    "tape": """
hull() for (x = [-30, 30]) for (z = [10, 75])
  translate([x, 0, z]) rotate([90, 0, 0]) cylinder(r = 10, h = 40, center = true, $fn = 48);
translate([-12, -21, 50]) cube([24, 2, 30]);""",
    "wall": "translate([-180, -9, 0]) cube([360, 18, 260]);",
    "cleat": """
hull() {
  translate([-150, 0, 0]) cube([300, 19, 50]);
  translate([-150, 0, 50]) cube([300, 0.01, 19]);
}""",
    "collision": "cube([10, 40, 6]);",
    "clip": "translate([-8, 0, 0]) cube([16, 4, 34]);",
}


def openscad(name, code):
    with tempfile.NamedTemporaryFile("w", suffix=".scad", delete=False) as f:
        f.write(code)
    out = OUT / f"{name}.stl"
    subprocess.run([OPENSCAD, "--backend=manifold", "-o", str(out), f.name], check=True, capture_output=True)
    return out


def T(x=0, y=0, z=0):
    m = np.eye(4)
    m[:3, 3] = [x, y, z]
    return m


def Rz(deg):
    c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
    m = np.eye(4)
    m[:2, :2] = [[c, -s], [s, c]]
    return m


def row_major(m):
    return [round(float(v), 6) for v in m.reshape(-1)]


def bbox(path):
    v = read_stl(path)
    lo, hi = v.min(0), v.max(0)
    return {"min": lo.round(3).tolist(), "max": hi.round(3).tolist(), "size": (hi - lo).round(3).tolist()}


def scene():
    stls = {name: openscad(name, code) for name, code in SCAD.items()}
    tris = fake_scan(stls["tape"], OUT / "tape_scan.glb", seed=7)

    # Turned to face the default front camera (-Y), which also exercises rotated parents.
    wall = Rz(180) @ T(0, -9, 0)
    cleat = wall @ T(0, 9, 170)
    holder = cleat @ T(0, 57, -50)
    pocket = T(0, 0, 8)
    tape = holder @ pocket
    frames = [tape @ T(0, 0, 90 * i / 24) for i in range(25)]
    clip = T(0, 20, 40)

    def obj(id, name, role, matrix, parent=None, **extra):
        return {"id": id, "name": name, "role": role, "visible": True, "parent": parent,
                "url": f"fixtures/{id}.stl?v=1", "matrix": row_major(matrix), "bbox": bbox(stls[id]), **extra}

    manifest = {
        "version": 1,
        "objects": [
            obj("wall", "Plywood wall", "context", wall, color="#a8a29e"),
            obj("cleat", "French cleat rail", "context", cleat, parent="wall"),
            obj("holder", "Tape measure holder", "part", holder, parent="cleat", color="#f59e0b",
                anchors={"pocket": row_major(pocket)}),
            obj("tape", "25 ft tape measure", "fixture", tape, parent="holder", color="#60a5fa",
                frames=[row_major(f) for f in frames]),
            obj("clip", "Belt clip", "fixture", tape @ clip, parent="tape", color="#93c5fd",
                frames=[row_major(f @ clip) for f in frames]),
            {"id": "reference", "name": "Tape scan", "role": "reference", "visible": True, "parent": None,
             "url": "fixtures/tape_scan.glb?v=1", "matrix": row_major(T(150, -110, 0) @ Rz(30)), "bbox": bbox(stls["tape"])},
        ],
        "collisions": [{"id": "tape__holder", "url": "fixtures/collision.stl?v=1",
                        "label": "tape hits holder: 120 mm³ at t = 0.4"}],
    }
    # The collision STL is in the world frame: the tape's lower right corner inside the pocket floor.
    v = read_stl(stls["collision"]) + np.array([-40, -77, 125], dtype=np.float32)
    write_binary_stl(stls["collision"], v)
    (OUT / "scene.json").write_text(json.dumps(manifest, indent=1))
    return tris


HEAVY_PARTS = [
    ("feeder", "Bird feeder", "bird_feeder/.clay/out/model.stl"),
    ("vase", "Chat video part", "chat_video/.clay/out/objects/main.stl"),
    ("bowl", "Spillway bowl", "spillway_bowl/.clay/out/model.stl"),
]
HEAVY_REF = "mug_test/.clay/reference"


def heavy():
    """Parts side by side on the bed with 20 mm gaps, the scan behind them."""
    objects, x = [], 0.0
    for id, name, src in HEAVY_PARTS:
        shutil.copy(SRC / src, OUT / f"heavy_{id}.stl")
        box = bbox(OUT / f"heavy_{id}.stl")
        (x0, y0, z0), (x1, y1, _) = box["min"], box["max"]
        matrix = T(x - x0, -(y0 + y1) / 2, -z0)
        x += x1 - x0 + 20
        objects.append({"id": id, "name": name, "role": "part", "color": "#f59e0b", "visible": True, "parent": None,
                        "url": f"fixtures/heavy_{id}.stl?v=1", "matrix": row_major(matrix), "bbox": box})
    shutil.copy(SRC / f"{HEAVY_REF}.glb", OUT / "heavy_ref.glb")
    box = bbox(SRC / f"{HEAVY_REF}.stl")
    objects.append({"id": "reference", "name": "Mug scan", "role": "reference", "color": "#a78bfa", "visible": True,
                    "parent": None, "url": "fixtures/heavy_ref.glb?v=1",
                    "matrix": row_major(T(x / 2 - 10, 140, 0)), "bbox": box})
    (OUT / "heavy.json").write_text(json.dumps({"version": 1, "objects": objects, "collisions": []}, indent=1))
    return len(read_stl(SRC / f"{HEAVY_REF}.stl")) // 3


PLATE_PARTS = {
    # id: (name, OpenSCAD, footprint outline in its placed frame, height, plate, at)
    "base": ("Base", "cube([60, 40, 10]);", [[-30, -20], [30, -20], [30, 20], [-30, 20]], 10, 1, [70, 60]),
    "lid": ("Lid", "cube([50, 30, 6]);", [[-25, -15], [25, -15], [25, 15], [-25, 15]], 6, 1, [160, 60]),
    "peg": ("Peg", "cylinder(d = 12, h = 20, $fn = 16);", [[round(6 * math.cos(math.pi * k / 8), 3), round(6 * math.sin(math.pi * k / 8), 3)] for k in range(16)], 20, 2, [60, 200]),
    "clip": ("Clip", "cube([20, 8, 5]);", [[-10, -4], [10, -4], [10, 4], [-10, 4]], 5, 2, [120, 200]),
}


def plates():
    objects, layout_parts, x = [], {}, -120.0
    for id, (name, code, outline, h, _, _) in PLATE_PARTS.items():
        stl = openscad(f"plates_{id}", code)
        box = bbox(stl)
        (x0, y0, z0), (x1, y1, _) = box["min"], box["max"]
        objects.append({"id": id, "name": name, "role": "part", "color": "#f59e0b", "visible": True, "parent": None,
                        "url": f"fixtures/plates_{id}.stl?v=1", "matrix": row_major(T(x - x0, -y0, -z0)), "bbox": box})
        x += x1 - x0 + 15
        # The planner's matrix takes the STL to its placed frame: centred over the origin, on the bed.
        layout_parts[id] = {"name": name, "matrix": row_major(T(-(x0 + x1) / 2, -(y0 + y1) / 2, -z0)), "size": [x1 - x0, y1 - y0, h],
                            "pad": 0, "material": "pla", "color": "#f59e0b", "footprint": [{"outer": outline, "holes": []}]}
    jig = openscad("plates_jig", "cube([30, 30, 30]);")
    objects.append({"id": "jig", "name": "Glue jig", "role": "fixture", "color": "#60a5fa", "visible": True, "parent": None,
                    "url": "fixtures/plates_jig.stl?v=1", "matrix": row_major(T(x, 0, 0)), "bbox": bbox(jig)})
    (OUT / "plates.json").write_text(json.dumps({"version": 1, "objects": objects, "collisions": []}, indent=1))

    def plate(n, name, kind, **extra):
        on = [(id, p) for id, p in PLATE_PARTS.items() if p[4] == n]
        return {"n": n, "name": name, "kind": kind, "fill": 0.05, "moved": [],
                "objects": [{"id": id, "at": p[5], "turn_z": 0, "custom": False} for id, p in on], **extra}

    payload = {
        "on": True, "busy": False, "read_only": False, "plate": 1, "custom": False,
        "printer": {"id": "x1c", "title": "Bambu Lab X1C"},
        "bed": {"size": [256, 256], "height": 250, "margin": 6, "usable": [6, 6, 250, 250], "exclude": [[0, 0, 18, 28]]},
        "spacing": 8, "tower_gap": 5,
        "plates": [plate(1, "Lids and bases", "named"), plate(2, "Peg, Clip", "packed", tower=[195, 195, 240, 240])],
        "parts": layout_parts,
    }
    (OUT / "plates-layout.json").write_text(json.dumps(payload, indent=1))
    return len(objects)


def write_binary_stl(path, v):
    tri = v.reshape(-1, 3, 3)
    normals = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    normals /= np.linalg.norm(normals, axis=1, keepdims=True) + 1e-12
    rec = np.zeros(len(tri), dtype=np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]))
    rec["n"], rec["v"] = normals, tri
    path.write_bytes(b"\0" * 80 + struct.pack("<I", len(tri)) + rec.tobytes())


# name, a, b, radius, y squash. The figure stands on z = 0 and faces -y.
FIGURE = [
    ((0, 0, 81), (0, 0, 81), 13.0, 1.0),  # head
    ((0, -12.2, 80), (0, -12.2, 80), 2.6, 1.0),  # nose
    ((0, 0, 62), (0, 0, 70), 4.5, 1.0),  # neck
    ((0, 0, 38), (0, 0, 55), 11.0, 0.75),  # torso
] + [
    piece
    for s in (-1, 1)
    for piece in [
        ((s * 9.5, 0, 57), (s * 19, 0, 37), 3.6, 1.0),  # arm
        ((s * 5.5, 0, 6), (s * 5.5, 0, 36), 4.8, 1.0),  # leg
        ((s * 5.5, -1, 3.2), (s * 5.5, -9, 3.2), 3.4, 1.0),  # foot
    ]
]


def capsule(p, a, b, r, sy):
    x, y, z = p[0] - a[0], (p[1] - a[1]) / sy, p[2] - a[2]
    bx, by, bz = b[0] - a[0], (b[1] - a[1]) / sy, b[2] - a[2]
    bb = bx * bx + by * by + bz * bz
    t = 0.0 if bb == 0 else min(1.0, max(0.0, (x * bx + y * by + z * bz) / bb))
    dx, dy, dz = x - t * bx, y - t * by, z - t * bz
    return (math.sqrt(dx * dx + dy * dy + dz * dz) - r) * min(1.0, sy)


def figure():
    import manifold3d as mf
    from clay_py import parts

    solid = mf.Manifold.level_set(lambda x, y, z: -min(capsule((x, y, z), *c) for c in FIGURE), [-30, -20, -2, 30, 20, 96], 1.0)
    mesh = solid.to_mesh()
    v = np.asarray(mesh.vert_properties)[:, :3].astype(np.float32)
    tri = v[np.asarray(mesh.tri_verts)]
    stl = OUT / "figure.stl"
    write_binary_stl(stl, tri.reshape(-1, 3))
    stand = openscad("figure_stand", "translate([-12, -12, 0]) cube([24, 24, 6]);")

    # Stored paint: label 1 is the soles (a rule Colors can't edit, so locked), label 2 the
    # head, a part rule Colors made, its faces as print_extras paints them (refined). The
    # payload reopens Colors with the head as its stroke.
    tree = parts.prepare(read_stl(stl).reshape(-1, 3, 3).astype(np.float64))
    centroids = tri.mean(axis=1)
    head = int(np.argmin(np.linalg.norm(centroids - [0, -13, 86], axis=1)))
    node = parts.natural(tree, head)
    labels = np.zeros(len(tri), dtype=np.uint8)
    labels[centroids[:, 2] < 2.0] = 1
    labels[parts.refine(tree, node, keep=[head])] = 2
    (OUT / "figure.paint.bin").write_bytes(labels.tobytes())
    rule = parts.describe(tree, node, head, centroids[head].tolist())

    beige = {"color": "#f7e6de", "material": "pla", "name": "PLA Basic Beige"}
    manifest = {
        "version": 1,
        "objects": [
            {"id": "figure", "name": "Figure", "role": "part", "color": "#e8e8e8", "visible": True, "parent": None,
             "url": "fixtures/figure.stl?v=1", "matrix": row_major(np.eye(4)), "bbox": bbox(stl),
             "paint": {"url": "fixtures/figure.paint.bin?v=1", "colors": ["#3b3b3b", beige["color"]]}},
            {"id": "stand", "name": "Stand", "role": "fixture", "color": "#60a5fa", "visible": True, "parent": None,
             "url": "fixtures/figure_stand.stl?v=1", "matrix": row_major(T(48, 0, 0)), "bbox": bbox(stand)},
        ],
        "collisions": [],
    }
    (OUT / "figure.json").write_text(json.dumps(manifest, indent=1))
    payload = {"on": True, "object": "figure", "base": {"color": "#e8e8e8", "material": "pla"},
               "current": {"color": "#1d4ed8", "material": "pla", "name": "PLA Basic Blue"},
               "strokes": [{**beige, "erase": False, "part": rule}], "locked": [1], "show": True, "busy": False, "command": None}
    (OUT / "figure-colors.json").write_text(json.dumps(payload, indent=1))
    return len(tri)


if __name__ == "__main__":
    legacy()
    print("ok scene, scan tris:", scene())
    print("ok heavy, reference tris:", heavy())
    print("ok plates, objects:", plates())
    print("ok figure, tris:", figure())
