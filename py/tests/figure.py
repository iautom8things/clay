"""A procedural capsule figure for the curve split tests, with its analytic part labels.

It has what makes AI figures hard to cut apart: the right arm joins the torso at the shoulder,
touches it again at the elbow and its fist touches the right leg, so a loop drawn round the
shoulder leaves the arm attached in two more places. The left arm mirrors it. Built with
manifold3d and refined to about 65k faces; nothing is committed as an STL.

Every primitive is a capsule (or a sphere, a capsule of length 0) with a part name. A face's
analytic label is the part whose surface its centroid lies on.
"""

from dataclasses import dataclass

import manifold3d as mf
import numpy as np
import trimesh
from scipy.spatial import ConvexHull

SEGMENTS = 48
REFINE_MM = 0.9

# name, part, a, b, radius (mm). The figure stands on z = 0, facing -y.
CAPSULES = [
    ("torso", "torso", (0, 0, 40), (0, 0, 60), 11.0),
    ("neck", "head", (0, 0, 60), (0, 0, 80), 4.0),
    ("head", "head", (0, 0, 88), (0, 0, 88), 9.0),
    ("leg_r", "leg_r", (5.5, 0, 4), (5.5, 0, 44), 5.0),
    ("leg_l", "leg_l", (-5.5, 0, 4), (-5.5, 0, 44), 5.0),
    ("shoulder_r", "arm_r", (12, 0, 60), (16.5, 0, 52), 3.5),
    ("upper_r", "arm_r", (16.5, 0, 52), (14.2, 0, 43), 3.5),
    ("fore_r", "arm_r", (14.2, 0, 43), (15.0, 0, 32.5), 3.5),
    ("fist_r", "arm_r", (14.7, 0, 28), (14.7, 0, 28), 4.5),
    ("shoulder_l", "arm_l", (-12, 0, 60), (-16.5, 0, 52), 3.5),
    ("upper_l", "arm_l", (-16.5, 0, 52), (-14.2, 0, 43), 3.5),
    ("fore_l", "arm_l", (-14.2, 0, 43), (-15.0, 0, 32.5), 3.5),
    ("fist_l", "arm_l", (-14.7, 0, 28), (-14.7, 0, 28), 4.5),
]
PARTS = sorted({c[1] for c in CAPSULES})

# A point on the right forearm's outer surface, and a ring round the neck.
FOREARM = np.array([18.1, 0.0, 38.0])
NECK = [[4.0 * np.cos(a), 4.0 * np.sin(a), 75.0] for a in np.linspace(0, 2 * np.pi, 8, endpoint=False)]


@dataclass
class Figure:
    mesh: trimesh.Trimesh
    labels: np.ndarray  # each face's part name

    @property
    def triangles(self) -> np.ndarray:
        return np.asarray(self.mesh.vertices)[np.asarray(self.mesh.faces)]

    def part(self, name: str) -> np.ndarray:
        return self.labels == name


def build() -> Figure:
    solids = [_capsule(np.asarray(a, float), np.asarray(b, float), r) for _, _, a, b, r in CAPSULES]
    solid = mf.Manifold.batch_boolean(solids, mf.OpType.Add).refine_to_length(REFINE_MM)
    m = solid.to_mesh()
    mesh = trimesh.Trimesh(np.asarray(m.vert_properties[:, :3], np.float64), np.asarray(m.tri_verts, np.int64), process=False)
    return Figure(mesh, labels(mesh.triangles_center))


def _capsule(a, b, r) -> mf.Manifold:
    """The hull of two spheres by Qhull. Manifold's own hull of a capsule along z (the neck)
    folds through itself, which no cut can follow."""
    ball = mf.Manifold.sphere(r, SEGMENTS)
    if np.array_equal(a, b):
        return ball.translate(a)
    pts = np.asarray(ball.to_mesh().vert_properties[:, :3], np.float64)
    pts = np.vstack([pts + a, pts + b])
    hull = ConvexHull(pts)
    tri = hull.simplices.copy()
    out = np.einsum("ij,ij->i", np.cross(pts[tri[:, 1]] - pts[tri[:, 0]], pts[tri[:, 2]] - pts[tri[:, 0]]), hull.equations[:, :3]) < 0
    tri[out] = tri[out][:, ::-1]
    used, tri = np.unique(tri, return_inverse=True)
    return mf.Manifold(mf.Mesh64(pts[used], tri.reshape(-1, 3).astype(np.uint64)))


def labels(points: np.ndarray) -> np.ndarray:
    """The part each point lies on: the capsule whose surface is nearest."""
    dist = np.stack([np.abs(_capsule_sdf(points, a, b, r)) for _, _, a, b, r in CAPSULES], axis=1)
    names = np.array([c[1] for c in CAPSULES])
    return names[np.argmin(dist, axis=1)]


def _capsule_sdf(p, a, b, r):
    a, b = np.asarray(a, float), np.asarray(b, float)
    ab = b - a
    t = np.clip((p - a) @ ab / max(ab @ ab, 1e-12), 0, 1) if ab @ ab > 0 else np.zeros(len(p))
    return np.linalg.norm(p - (a + t[:, None] * ab), axis=1) - r


def shoulder_curve(fig: Figure, n: int = 8) -> np.ndarray:
    """n points along the right shoulder's crease, in order round the arm: where arm faces meet
    torso faces above the elbow."""
    mesh = fig.mesh
    adj = mesh.face_adjacency
    la, lb = fig.labels[adj[:, 0]], fig.labels[adj[:, 1]]
    crease = ((la == "arm_r") & (lb == "torso")) | ((la == "torso") & (lb == "arm_r"))
    pts = mesh.vertices[np.unique(mesh.face_adjacency_edges[crease])]
    pts = pts[pts[:, 2] > 50]
    # Order by angle round the shoulder capsule's axis.
    a, b = np.array([12.0, 0, 60]), np.array([16.5, 0, 52])
    axis = (b - a) / np.linalg.norm(b - a)
    u = np.cross(axis, [0, 1.0, 0])
    u /= np.linalg.norm(u)
    v = np.cross(axis, u)
    rel = pts - pts.mean(axis=0)
    ang = np.arctan2(rel @ v, rel @ u)
    picks = []
    for k in range(n):
        target = -np.pi + (k + 0.5) * 2 * np.pi / n
        picks.append(pts[np.argmin(np.abs(np.angle(np.exp(1j * (ang - target)))))])
    return np.array(picks)


def noisy(fig: Figure, sigma: float = 0.1, seed: int = 0) -> Figure:
    """Every vertex moved along its normal by a lumpy field of RMS `sigma` mm, bumps 1.5 to 4 mm
    across: an AI mesh's uneven skin. (White noise per vertex would fold the slivers the unions
    leave, which no real scan has.)"""
    mesh = fig.mesh
    rng = np.random.default_rng(seed)
    k = 24
    direction = rng.normal(size=(k, 3))
    direction /= np.linalg.norm(direction, axis=1, keepdims=True)
    freq = 2 * np.pi / rng.uniform(1.5, 4.0, k)
    phase = rng.uniform(0, 2 * np.pi, k)
    field = np.sin(mesh.vertices @ (direction * freq[:, None]).T + phase).sum(axis=1) * sigma * np.sqrt(2.0 / k)
    v = mesh.vertices + mesh.vertex_normals * field[:, None]
    return Figure(trimesh.Trimesh(v, mesh.faces.copy(), process=False), fig.labels.copy())


def holed(fig: Figure, n: int = 12) -> Figure:
    """The figure with n faces round one vertex of the torso's back deleted."""
    mesh = fig.mesh
    c = mesh.triangles_center
    start = int(np.argmin(np.linalg.norm(c - [0, 11, 50], axis=1)))
    order = np.argsort(np.linalg.norm(c - c[start], axis=1), kind="stable")[:n]
    keep = np.ones(len(mesh.faces), bool)
    keep[order] = False
    out = trimesh.Trimesh(mesh.vertices.copy(), mesh.faces[keep], process=False)
    return Figure(out, fig.labels[keep])


def with_ball(fig: Figure) -> Figure:
    """The figure plus a separate ball beside it: a second body."""
    ball = trimesh.creation.icosphere(subdivisions=3, radius=4.0)
    ball.apply_translation([40, 0, 10])
    v = np.vstack([fig.mesh.vertices, ball.vertices])
    f = np.vstack([fig.mesh.faces, ball.faces + len(fig.mesh.vertices)])
    return Figure(trimesh.Trimesh(v, f, process=False), np.r_[fig.labels, np.full(len(ball.faces), "ball")])
