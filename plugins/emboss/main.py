"""Emboss: raised or sunk text, an SVG logo or a traced image on a face of a part,
flat or wrapped round a cylinder (docs/PLUGINS.md, kind transform).

The outline is extruded once into a thin shell that follows the surface (each
vertex is projected onto the part with a ray), then one manifold3d union or
difference makes the result.
"""

import math
import os

import manifold3d as m3d
import numpy as np
import trimesh

import clay_plugin as cp
import outline as ol

# Looking at the face from outside: normal, right (u) and up (v), u x v = normal.
SIDES = {
    "front": ((0, -1, 0), (1, 0, 0), (0, 0, 1)),
    "back": ((0, 1, 0), (-1, 0, 0), (0, 0, 1)),
    "left": ((-1, 0, 0), (0, -1, 0), (0, 0, 1)),
    "right": ((1, 0, 0), (0, 1, 0), (0, 0, 1)),
    "top": ((0, 0, 1), (1, 0, 0), (0, 1, 0)),
    "bottom": ((0, 0, -1), (1, 0, 0), (0, -1, 0)),
}
SINK = 0.3  # how far raised text reaches into the part, so the union is solid
OVER = 0.3  # how far a deboss cutter reaches above the surface
FLOOR = 0.8  # mm a deboss leaves behind it: two lines of a 0.4 mm nozzle
REFINE = 0.6  # mm between shell vertices on a curved surface


class Surface:
    """Where the outline lands: `points(uv)` returns surface points and the
    direction the shell grows along, one per (u, v) in mm."""

    def __init__(self, mesh, side, at):
        self.mesh = mesh
        n, u, v = (np.array(a, float) for a in SIDES[side])
        self.n, self.u, self.v = n, u, v
        lo, hi = mesh.bounds
        c = (lo + hi) / 2
        self.reach = float(np.linalg.norm(hi - lo)) + 10
        self.origin = c + u * at[0] + v * at[1]
        self.extent = (float(abs(np.dot(hi - lo, u))), float(abs(np.dot(hi - lo, v))))
        self.at = at
        self.cylinder = None

    def cast(self, origins, dirs):
        """Distance along each ray to its first hit, nan for a miss."""
        locs, ray_idx, _ = self.mesh.ray.intersects_location(origins, dirs, multiple_hits=False)
        d = np.full(len(origins), np.nan)
        if len(ray_idx):
            dist = np.einsum("ij,ij->i", locs - origins[ray_idx], dirs[ray_idx])
            d[ray_idx] = dist
        return d

    def planar(self, uv):
        o = self.origin + uv[:, :1] * self.u + uv[:, 1:2] * self.v + self.n * self.reach
        dirs = np.tile(-self.n, (len(uv), 1))
        d = self.cast(o, dirs)
        pts = o + dirs * d[:, None]
        return pts, np.tile(self.n, (len(uv), 1)), d

    def fit_cylinder(self, width):
        """A vertical axis fitted to the surface along the text's centre line, or None."""
        if abs(self.n[2]) > 0.1:
            return None
        us = np.linspace(-width / 2, width / 2, 25)
        pts, _, d = self.planar(np.stack([us, np.zeros_like(us)], -1))
        ok = ~np.isnan(d)
        if ok.sum() < 8:
            return None
        xy = pts[ok][:, :2]
        A = np.c_[2 * xy, np.ones(len(xy))]
        b = (xy ** 2).sum(1)
        (cx, cy, k), *_ = np.linalg.lstsq(A, b, rcond=None)
        r = math.sqrt(max(k + cx * cx + cy * cy, 0))
        resid = np.abs(np.hypot(xy[:, 0] - cx, xy[:, 1] - cy) - r).max()
        if r < 3 or r > 2000 or resid > max(0.05, 0.01 * r):
            return None
        # The middle of a round side is where it faces `side`, wherever a handle
        # stretches the box; `at` moves along the surface from there.
        return {"center": np.array([cx, cy]), "r": r,
                "theta": math.atan2(self.n[1], self.n[0]) + self.at[0] / r}

    def wrapped(self, uv):
        cyl = self.cylinder
        theta = cyl["theta"] + uv[:, 0] / cyl["r"]  # right, seen from outside, is +z x radial: +theta
        radial = np.stack([np.cos(theta), np.sin(theta), np.zeros_like(theta)], -1)
        z = self.origin[2] + uv[:, 1]
        far = cyl["r"] + self.reach
        o = np.c_[cyl["center"][0] + radial[:, 0] * far, cyl["center"][1] + radial[:, 1] * far, z]
        d = self.cast(o, -radial)
        return o - radial * d[:, None], radial, d

    def points(self, uv):
        return self.wrapped(uv) if self.cylinder else self.planar(uv)

    def wall(self, w, h):
        """The thinnest material behind a w x h mm patch of the face: from points over it,
        how far inward the part goes before its other side."""
        gu, gv = np.meshgrid(np.linspace(-w / 2, w / 2, 33), np.linspace(-h / 2, h / 2, 9))
        pts, dirs, d = self.points(np.stack([gu.ravel(), gv.ravel()], -1))
        ok = ~np.isnan(d)
        back = self.cast(pts[ok] - dirs[ok] * 1e-3, -dirs[ok])
        back = back[~np.isnan(back)]
        return float(back.min()) if len(back) else math.inf


def to_manifold(mesh):
    mm = m3d.Mesh(vert_properties=np.asarray(mesh.vertices, np.float32), tri_verts=np.asarray(mesh.faces, np.uint32))
    mm.merge()
    return m3d.Manifold(mm)


def to_trimesh(man):
    out = man.to_mesh()
    return trimesh.Trimesh(np.asarray(out.vert_properties)[:, :3], np.asarray(out.tri_verts), process=False)


def shell(cs, surface, lo, hi, refine):
    """The outline extruded and laid on the surface, from `lo` to `hi` mm along its normal."""
    slab = m3d.Manifold.extrude(cs, 1.0)
    if refine:
        slab = slab.refine_to_length(REFINE)
    state = {"miss": 0}

    def warp(p):
        uv = p[:, :2]
        key, inv = np.unique(np.round(uv, 6), axis=0, return_inverse=True)
        pts, dirs, d = surface.points(key)
        state["miss"] = int(np.isnan(d).sum())
        pts, dirs = pts[inv.ravel()], dirs[inv.ravel()]
        w = p[:, 2:3]
        return pts + dirs * (lo + w * (hi - lo))

    out = slab.warp_batch(warp)
    return out, state["miss"]


def stroke_share(cs, width=0.4):
    """Share of the outline's area in strokes thinner than `width`: what an opening
    by half that width removes."""
    a = cs.area()
    if a <= 0:
        return 0.0
    opened = cs.offset(-width / 2, m3d.JoinType.Round).offset(width / 2, m3d.JoinType.Round)
    return max(0.0, 1 - opened.area() / a)


def rot_matrix(rotate):
    rx, ry, rz = (math.radians(a) for a in rotate)
    X = np.array([[1, 0, 0], [0, math.cos(rx), -math.sin(rx)], [0, math.sin(rx), math.cos(rx)]])
    Y = np.array([[math.cos(ry), 0, math.sin(ry)], [0, 1, 0], [-math.sin(ry), 0, math.cos(ry)]])
    Z = np.array([[math.cos(rz), -math.sin(rz), 0], [math.sin(rz), math.cos(rz), 0], [0, 0, 1]])
    return Z @ Y @ X  # OpenSCAD's rotate([x, y, z])


def facing(normal, rotate):
    """Which way a face points as printed: up, down or sideways."""
    z = (rot_matrix(rotate or [0, 0, 0]) @ normal)[2]
    return "up" if z > 0.7 else "down" if z < -0.7 else "sideways"


VIEW_AZ = {"front": -90, "back": 90, "right": 0, "left": 180, "top": -90, "bottom": -90}


def close_up(surface, obj, side, w, h):
    """A raking look at the letters, 30 degrees off the face's normal, framed on them:
    head on, flat shading hides a 0.6 mm relief."""
    mid, _, _ = surface.points(np.zeros((1, 2)))
    m = np.array(obj.get("matrix") or np.eye(4).ravel(), float).reshape(4, 4)
    centre = (m @ np.r_[np.nan_to_num(mid[0]), 1])[:3]
    el = {"top": 60, "bottom": -60}.get(side, 25)
    return {"title": f"{side.capitalize()}, close", "azimuth": VIEW_AZ[side] + 30, "elevation": el,
            "center": [round(float(c), 2) for c in centre], "size": round(max(w, h) * 1.8 + 6, 1), "ortho": False}


def shape_of(req, work_dir):
    p, inputs = req["params"], req["inputs"]
    openscad = req["context"].get("openscad") or "openscad"
    if inputs.get("file"):
        return ol.svg_outline(openscad, work_dir, inputs["file"]["path"], p["size"]), "the logo"
    if inputs.get("image"):
        return ol.image_outline(inputs["image"]["path"], p["size"]), "the logo"
    if p["text"].strip():
        font = p["font"]
        return ol.text_outline(openscad, work_dir, p["text"].replace("\\n", "\n"), font, p["size"]), repr(p["text"])
    raise cp.UserError("Give emboss some text, an SVG file or a logo image.")


def main(req):
    p = req["params"]
    obj = req["inputs"]["object"]
    oid = obj["id"]
    warnings = []

    cp.progress("Drawing the outline", 0.05)
    try:
        (contours, notes), what = shape_of(req, req["work_dir"])
    except ol.OutlineError as e:
        raise cp.UserError(str(e)) from e
    warnings += notes

    cs = m3d.CrossSection(contours, m3d.FillRule.EvenOdd)
    if p["rotation"]:
        cs = cs.rotate(p["rotation"])
    (x0, y0), (x1, y1) = (np.array(b) for b in np.array(cs.bounds()).reshape(2, 2))
    cs = cs.translate((-(x0 + x1) / 2, -(y0 + y1) / 2))
    w, h = x1 - x0, y1 - y0

    cp.progress("Finding the face", 0.2)
    mesh = trimesh.load(obj["stl"], force="mesh", process=True)
    surface = Surface(mesh, p["side"], p["at"])

    wrap = p["wrap"]
    if wrap in ("auto", "cylinder"):
        surface.cylinder = surface.fit_cylinder(max(w, 6.0))
        if wrap == "cylinder" and surface.cylinder is None:
            raise cp.UserError(f"The {p['side']} of {oid} isn't round about a vertical axis there; use wrap planar.")
        if wrap == "auto" and surface.cylinder and surface.cylinder["r"] > 40 * max(w, 1):
            surface.cylinder = None  # all but flat: planar is the same and simpler

    room_u = math.pi * surface.cylinder["r"] * 0.9 if surface.cylinder else surface.extent[0] * 0.9
    room_v = surface.extent[1] * 0.9
    shrink = min(1.0, room_u / w, room_v / h)
    if shrink < 1:
        cs = cs.scale((shrink, shrink))
        w, h = w * shrink, h * shrink
        warnings.append(f"{what} didn't fit the {p['side']} of {oid}, so it is {shrink:.0%} of the size asked: "
                        f"{w:.1f} x {h:.1f} mm.")

    # Is the face flat under the outline? A curved one needs a finer shell.
    gu, gv = np.meshgrid(np.linspace(-w / 2, w / 2, 9), np.linspace(-h / 2, h / 2, 5))
    _, _, d = surface.points(np.stack([gu.ravel(), gv.ravel()], -1))
    if np.isnan(d).any():
        raise cp.UserError(f"{what} runs off the {p['side']} of {oid} or over a hole there: "
                           "make it smaller (size) or move it (at).")
    spread = float(np.nanmax(d) - np.nanmin(d))
    if spread > p["depth"] + 1.0:
        warnings.append(f"The {p['side']} of {oid} isn't smooth under {what} (it steps {spread:.1f} mm); "
                        "the letters follow the steps.")

    depth, mode = p["depth"], p["mode"]
    if mode == "deboss":
        wall = surface.wall(w, h)
        if wall < depth + FLOOR:
            room = wall - FLOOR
            how = f"sink it {room:.1f} mm at most, or raise it (emboss)" if room >= 0.2 else "raise it (emboss) instead"
            raise cp.UserError(f"Sinking {what} {depth:g} mm would cut through {oid}'s {wall:.1f} mm wall there: {how}.")
    lo, hi = (-SINK, depth) if mode == "emboss" else (-depth, OVER)
    refine = bool(surface.cylinder) or spread > 0.02
    cp.progress("Laying it on the surface", 0.4)
    cutter, missed = shell(cs, surface, lo, hi, refine)
    if missed:
        raise cp.UserError(f"{what} runs off the {p['side']} of {oid}: make it smaller (size) or move it (at).")

    color = p["color"]
    cp.progress("Joining", 0.65)
    body = to_manifold(mesh)
    if body.status() != m3d.Error.NoError:
        raise cp.UserError(f"{oid} isn't a closed solid ({body.status().name}); run repair on it first.")
    if mode == "emboss":
        result = body + cutter
    elif color:
        result = body  # inlaid flush: the colour fills the letters to the surface
    else:
        result = body - cutter
    out = to_trimesh(result)
    out.export(cp.out_path(req, f"{oid}.stl"))

    share = stroke_share(cs)
    if share > 0.1:
        warnings.append(f"{share:.0%} of {what} is in strokes under 0.4 mm, thinner than the nozzle prints: "
                        "make it bigger or use a bolder font.")
    if p["size"] * shrink < 5 and not (req["inputs"].get("file") or req["inputs"].get("image")):
        warnings.append(f"Capitals {p['size'] * shrink:.1f} mm tall blur on an FDM print; 5 mm or more reads cleanly "
                        "(shorter text, two lines, or a bigger face).")
    way = facing(surface.n, (obj.get("print") or {}).get("rotate"))
    if way == "down" and mode == "emboss":
        warnings.append(f"The {p['side']} faces the bed as {oid} prints, so raised text would lift it off the bed: "
                        "deboss it, or turn the part.")
    elif way == "down":
        warnings.append(f"The {p['side']} faces the bed as {oid} prints; the letters print as bridges, rougher than on a side.")

    output = {"name": "mesh", "type": "mesh", "file": f"{oid}.stl"}
    data = {"mode": mode, "wrap": "cylinder" if surface.cylinder else "planar", "size_mm": [round(w, 2), round(h, 2)],
            "faces_as_printed": way, "triangles": int(len(out.faces))}
    if surface.cylinder:
        data["cylinder_radius_mm"] = round(surface.cylinder["r"], 2)
    if color:
        cp.progress("Making the colour volume", 0.85)
        plo, phi = (-0.05, depth + 0.05) if mode == "emboss" else (-depth, 0.05)
        paint, _ = shell(cs, surface, plo, phi, refine)
        name = f"{oid}_paint.stl"
        to_trimesh(paint).export(cp.out_path(req, name))
        rel = os.path.relpath(cp.out_path(req, name), req["project"]["dir"])
        material = obj.get("material") or "pla"
        output["extras"] = {"print_extras": {
            "paint": [{"color": color, "material": material, "volume": rel}],
            "filaments": [{"color": color, "material": material}],
        }}
        data["paint_volume"] = rel

    where = f"{p['side']} of {oid}" + (f", wrapped round its {2 * surface.cylinder['r']:.0f} mm diameter"
                                       if surface.cylinder else "")
    verb = {"emboss": "Raised", "deboss": "Sank"}[mode]
    colour = f" in {color} (an AMS filament of its own)" if color else ""
    inlay = ", filled flush" if color and mode == "deboss" else ""
    summary = f"{verb} {what} {depth:g} mm on the {where}{colour}{inlay}, {w:.1f} x {h:.1f} mm."
    return {
        "summary": summary,
        "outputs": [output],
        "warnings": warnings,
        "data": data,
        "preview": {"views": [close_up(surface, obj, p["side"], w, h), "iso"]},
    }


if __name__ == "__main__":
    cp.run(main)
