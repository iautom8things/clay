"""STL helpers for Clay's fixture plugins: standard library only."""

import struct


def read(path):
    """Triangles [[(x, y, z)] * 3] of a binary or ASCII STL."""
    data = open(path, "rb").read()
    if len(data) >= 84 and 84 + 50 * struct.unpack_from("<I", data, 80)[0] == len(data):
        n = struct.unpack_from("<I", data, 80)[0]
        return [[struct.unpack_from("<3f", data, 84 + 50 * i + 12 + 12 * k) for k in range(3)] for i in range(n)]
    pts = [tuple(float(v) for v in line.split()[1:4]) for line in data.decode("ascii", "replace").splitlines()
           if line.strip().startswith("vertex")]
    return [pts[i:i + 3] for i in range(0, len(pts) - 2, 3)]


def write(path, tris):
    with open(path, "wb") as f:
        f.write(b"\0" * 80 + struct.pack("<I", len(tris)))
        for t in tris:
            f.write(struct.pack("<3f", 0, 0, 0))
            for v in t:
                f.write(struct.pack("<3f", *v))
            f.write(b"\0\0")


def bbox(tris):
    pts = [v for t in tris for v in t]
    return [min(p[i] for p in pts) for i in range(3)], [max(p[i] for p in pts) for i in range(3)]


def box(lo, hi):
    """A closed box from lo to hi, outward facing."""
    x0, y0, z0 = lo
    x1, y1, z1 = hi
    v = [(x0, y0, z0), (x1, y0, z0), (x1, y1, z0), (x0, y1, z0), (x0, y0, z1), (x1, y0, z1), (x1, y1, z1), (x0, y1, z1)]
    quads = [(0, 3, 2, 1), (4, 5, 6, 7), (0, 1, 5, 4), (1, 2, 6, 5), (2, 3, 7, 6), (3, 0, 4, 7)]
    return [t for a, b, c, d in quads for t in ([v[a], v[b], v[c]], [v[a], v[c], v[d]])]
