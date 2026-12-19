"""Compliant joints: the strain limit, each kind's model, and the flex checks
(docs/COMPLIANCE.md 2, 4 and 6).

Clay measures every compliant feature from the meshes (`mechanics_measure`) and the
engagement sweep (`mechanics_catch.engage`); the joint's typed sizes are hints that are
compared with the measurement and used only when nothing could be measured.

    limit      ε_allow = base · ((1 - f) + f · z_frac) / (1.5 when the root is sharp)
               base = strain_once | strain_repeat | min(strain_repeat, ε_cyc(N))
               ε_cyc(N) = (0.1 · uts / E) · (2·10⁶ / N)^(1 / 5.5)          Ezeh and Susmel
    cantilever C = ∫ (L - s)² / (E I(s)) ds,  P = y / C,  ε = max P (L - s) c(s) / (E I(s))
    ramp       W = P (μ + tan α) / (1 - μ tan α)                            Bayer
    annular    ε = y / d,  P = y d E X                                      Bayer, X_N or X_W
    torsion    γ = r φ / l (round), φ t (β / α) / l (Roark rectangle),  γ ≤ 1.35 ε_allow
    hinge      ε = h θ / (2 L) per web, θ shared by the webs in series
    springs    cantilever 3 y c / L², fixed-guided 6 y c / L², spiral h θ / (2 L)
    bistable   ε ≈ 2π² h t / L²,  F ≈ 740 E I h / L³ over, 370 back       Qiu, Lang and Slocum

The strain is checked at the tight end of print tolerance (bend + tol) and the hold at the
loose end (bend - tol).
"""

import math

import numpy as np

from clay_py import mechanics_catch as catch
from clay_py import mechanics_measure as measure
from clay_py.mechanics_common import make_issue, rounded

SIDE_FORCE_N = 2.0
SPRING_G_MPA = 79_000
NU = 0.35
LAYER_MM = 0.2
XY_TOL_MM = 0.1
MIN_XY_BEAM_MM = 0.85
MIN_GAP_MM = 0.3
BIG_PART_MM3 = 10_000.0
UPRIGHT_DEG = 30.0
FLAT_DEG = 15.0
MISMATCH_MM = 0.1
MISMATCH_FRAC = 0.2
MISMATCH_DEG = 20.0
MAX_BEND_MM = 3.0
HOLD_MIN_N = 5.0
RIB_BAND_MM = (0.05, 0.4)
STUBBY = 4.0
MIN_SLENDER = 2.0  # a "beam" under twice as long as it is deep is solid material: nothing there bends
MARGIN = 0.85
DEFAULT_MATERIAL = {"e_mpa": 2750, "strain_once": 0.02, "strain_repeat": 0.01, "mu": 0.35}
PLA = {
    "title": "PLA",
    "e_mpa": 2750,
    "strain_once": 0.020,
    "strain_repeat": 0.012,
    "z_frac": 0.30,
    "mu": 0.35,
    "mu_low": 0.25,
    "mu_high": 0.50,
    "uts_mpa": 50,
    "rest_strain": 0.0025,
}
DEFAULT_CYCLES = {"detent": 10_000, "living_hinge": 1_000, "spring": 10_000, "ratchet_tooth": 100}
KINDS = {
    "snap": ("cantilever", "annular", "clip", "torsion"),
    "detent": ("cantilever", "annular", "torsion"),
    "press": ("fins", "crush_ribs"),
    "spring": ("spring",),
    "flexure": ("living_hinge", "spring", "bistable"),
}
BEAMS = ("cantilever", "clip", "fins")
# What a kind is called in a sentence ("Clay couldn't measure its grip fins")
FEATURE_WORDS = {"cantilever": "snap beam", "annular": "ring snap", "fins": "grip fins", "crush_ribs": "crush ribs", "torsion": "torsion bar"}
# Roark's torsion coefficients for a rectangle b x t (b ≥ t): τ = T / (α b t²), φ' = T / (β G b t³)
ROARK = [(1.0, 0.208, 0.141), (1.5, 0.231, 0.196), (2.0, 0.246, 0.229), (3.0, 0.267, 0.263), (4.0, 0.282, 0.281), (6.0, 0.299, 0.299), (10.0, 0.312, 0.312), (1e9, 0.333, 0.333)]


# --- materials and the limit --------------------------------------------------------


def material(materials: dict, key: str | None) -> dict:
    """The legacy lookup (old defaults under the catalog's values); `beam` uses it."""
    return {**DEFAULT_MATERIAL, **(materials.get(key or "pla") or {})}


def material_of(materials: dict, key: str | None) -> dict:
    """A catalog material with every field the compliance checks read (COMPLIANCE 6.1)."""
    m = {**PLA, **(materials.get(key or "pla") or {})}
    m.setdefault("mu_low", m["mu"])
    m.setdefault("mu_high", m["mu"])
    return m


def eps_cyc(mat: dict, cycles: float) -> float:
    """Ezeh and Susmel's FDM PLA design curve as a strain: 0.1 UTS at 2·10⁶ cycles, slope 1/5.5."""
    return 0.1 * float(mat["uts_mpa"]) / float(mat["e_mpa"]) * (2e6 / max(float(cycles), 1.0)) ** (1 / 5.5)


def orient_factor(mat: dict, f: float) -> float:
    """(1 - f) + f · z_frac: f is the share of the strain that crosses layers."""
    return (1 - f) + f * float(mat["z_frac"])


def layer_share(direction, up) -> float:
    """f = (s · up)² for a stress direction s."""
    s, u = _unit(direction), _unit(up)
    return float((s @ u) ** 2)


def strain_limit(mat: dict, repeat: bool, cycles: float | None, f: float = 0.0, sharp: bool = False) -> tuple[float, str]:
    """The allowed strain and its basis (`once`, `repeat` or `cycles N`)."""
    if cycles:
        base, basis = min(float(mat["strain_repeat"]), eps_cyc(mat, cycles)), f"cycles {int(cycles)}"
    elif repeat:
        base, basis = float(mat["strain_repeat"]), "repeat"
    else:
        base, basis = float(mat["strain_once"]), "once"
    limit = base * orient_factor(mat, f)
    return (limit / 1.5 if sharp else limit), basis


def tolerance(bend, up, fit: dict | None) -> float:
    """0.1 mm in XY, one layer when the bend runs along print Z, or the measured fit's slop."""
    if fit and fit.get("source") == "measured" and fit.get("slop") is not None:
        return float(fit["slop"])
    return LAYER_MM if abs(_unit(bend) @ _unit(up)) > math.cos(math.radians(45)) else XY_TOL_MM


def snap_tolerance(bend, up, fit: dict | None, limits: dict) -> float:
    """Uncalibrated mating allowance, at least half a line. Fit slop is not a snap calibration."""
    return max(tolerance(bend, up, None), tolerance(bend, up, fit), float(limits.get("line_width_mm", 0.4)) / 2)


# --- ramps --------------------------------------------------------------------------


def mating_force(p: float, mu: float, angle_deg: float) -> float | None:
    """Force along the mating direction to push a catch over a ramp; None when it can't be done
    (the face is steep enough to lock)."""
    if angle_deg >= 90:
        return None
    t = math.tan(math.radians(angle_deg))
    denom = 1 - mu * t
    return None if denom <= 1e-9 else p * (mu + t) / denom


def self_lock_deg(mu: float) -> float:
    return 90.0 if mu <= 0 else math.degrees(math.atan(1 / mu))


def hold_force(p: float, mu: float, angle_deg: float | None) -> float | None:
    """No surviving interference means no retention, including on a locking ramp."""
    if p <= 0:
        return 0.0
    return mating_force(p, mu, angle_deg) if angle_deg is not None else None


# --- the models ---------------------------------------------------------------------


def cantilever(sections, e_mpa: float) -> dict:
    """The numerical beam over measured sections `[[s, area, I, c, h, b], ...]` (s from the
    root): compliance at the catch, and strain and force per mm of bend."""
    sec = np.asarray(sections, float)
    s, i_mm4, c = sec[:, 0], sec[:, 2], sec[:, 3]
    length = float(s.max())
    arm = length - s
    compliance = float(np.trapezoid(arm**2 / (e_mpa * i_mm4), s)) if len(s) > 1 else length**3 / (3 * e_mpa * i_mm4[0])
    eps = arm * c / (e_mpa * i_mm4) / compliance
    k = int(np.argmax(eps))
    return {"strain_per_mm": float(eps[k]), "n_per_mm": 1 / compliance, "peak_at_mm": float(s[k]), "length_mm": length}


def clamped(span_sections, at_mm: float, e_mpa: float) -> dict:
    """A beam held at both ends (`[[s, I, c], ...]` over its span, s from the root), loaded at
    `at_mm`: the far end's force and moment are the redundants that keep it from moving or
    turning (unit-load method on the cantilever from the root). Same keys as `cantilever`; c
    is the farther fibre either side, since the moment changes sign along the span."""
    sec = np.asarray(span_sections, float)
    s, i_mm4, c = sec[:, 0], sec[:, 1], sec[:, 2]
    span = float(s.max())
    f = 1.0 / (e_mpa * i_mm4)
    m = -np.clip(at_mm - s, 0.0, None)  # the unit load's moment on the cantilever
    arm = span - s

    def integral(y):
        return float(np.trapezoid(y * f, s))

    a = np.array([[integral(arm * arm), integral(arm)], [integral(arm), integral(np.ones_like(s))]])
    v, mb = np.linalg.solve(a, -np.array([integral(m * arm), integral(m)]))
    moment = m + v * arm + mb
    compliance = integral(moment * m)
    eps = np.abs(moment) * c * f / compliance
    k = int(np.argmax(eps))
    return {"strain_per_mm": float(eps[k]), "n_per_mm": 1 / compliance, "peak_at_mm": float(s[k]), "length_mm": float(at_mm)}


def rectangle_sections(length: float, h: float, b: float, n: int = 200) -> list[list[float]]:
    s = np.linspace(0, length, n)
    return [[float(x), h * b, b * h**3 / 12, h / 2, h, b] for x in s]


def side_play(length: float, i_side: float, e_mpa: float, force: float = SIDE_FORCE_N) -> float:
    """How far a sideways force moves the catch: δ = F L³ / (3 E I_side)."""
    return force * length**3 / (3 * e_mpa * i_side)


def x_hub(d: float, d_out: float) -> float:
    """Bayer's geometry factor X_N: an elastic hub on a rigid shaft."""
    k = d_out / d
    return 0.62 * ((k - 1) / (k + 1)) / ((k * k + 1) / (k * k - 1) + NU)


def x_shaft(d: float, d_in: float) -> float:
    """Bayer's geometry factor X_W: an elastic hollow shaft in a rigid hub."""
    k = d / d_in
    return 0.62 * ((k - 1) / (k + 1)) / ((k * k + 1) / (k * k - 1) - NU)


def annular(y: float, d: float, wall: float, e_mpa: float, contact: str, from_end: float | None) -> dict:
    """Hoop strain and transverse force of a ring snap with diametral undercut y at diameter d
    (the contact diameter); the other part rigid."""
    strain = y / d
    if contact == "inner":
        x = x_hub(d, d + 2 * wall)
    else:
        x = x_shaft(d, max(d - 2 * wall, 1e-3))
    p = y * d * e_mpa * x
    reach = 1.8 * math.sqrt(d * wall)
    factor = 1.0 if from_end is None or from_end <= reach else 1.0 + 2.0 * min(1.0, (from_end - reach) / reach)
    return {"strain": strain, "p_n": p * factor, "x": x, "end_factor": factor}


def roark(b: float, t: float) -> tuple[float, float]:
    r = max(b, t) / max(min(b, t), 1e-9)
    for (r0, a0, b0), (r1, a1, b1) in zip(ROARK, ROARK[1:]):
        if r <= r1:
            q = (r - r0) / (r1 - r0)
            return a0 + q * (a1 - a0), b0 + q * (b1 - b0)
    return 0.333, 0.333


def torsion(phi_rad: float, length: float, t: float, b: float, round_bar: bool, e_mpa: float, bars: int = 1) -> dict:
    """Peak shear strain of a torsion bar twisted φ over its free length, and the torque."""
    g = e_mpa / (2 * (1 + NU))
    if round_bar:
        r = t / 2
        gamma = r * phi_rad / length
        torque = g * (math.pi * r**4 / 2) * phi_rad / length
    else:
        thin, wide = min(t, b), max(t, b)
        alpha, beta = roark(wide, thin)
        gamma = phi_rad * thin * (beta / alpha) / length
        torque = beta * g * wide * thin**3 * phi_rad / length
    return {"gamma": gamma, "torque_nmm": torque * bars}


def living_hinge(h: float, theta_deg: float, length: float, webs: int = 1) -> float:
    """ε = h θ / (2 L), θ shared by the webs in series."""
    return h * math.radians(theta_deg) / max(webs, 1) / (2 * length)


def hinge_length(h: float, theta_deg: float, limit: float, webs: int = 1) -> float:
    """The web length that keeps a fold within the limit."""
    return h * math.radians(theta_deg) / max(webs, 1) / (2 * limit)


def flat_spring(layout: str, y: float, h: float, length: float, height: float, e_mpa: float, runs: int = 1, theta_deg: float = 0.0) -> dict:
    """Strain and rate of a printed spring (COMPLIANCE 6.3 beam table)."""
    c = h / 2
    i_mm4 = height * h**3 / 12
    if layout == "spiral":
        return {"strain": h * math.radians(theta_deg) / (2 * length), "rate": e_mpa * i_mm4 / length, "unit": "N·mm/rad"}
    if layout == "cantilever":
        return {"strain": 3 * y * c / length**2, "rate": 3 * e_mpa * i_mm4 / length**3, "unit": "N/mm"}
    if layout == "fixed_guided":
        return {"strain": 6 * y * c / length**2, "rate": 12 * e_mpa * i_mm4 / length**3, "unit": "N/mm"}
    y_run = y / max(runs, 1)
    return {"strain": 6 * y_run * c / length**2, "rate": 12 * e_mpa * i_mm4 / length**3 / max(runs, 1), "unit": "N/mm"}


def bistable(h_apex: float, t: float, span: float, width: float, e_mpa: float) -> dict:
    i_mm4 = width * t**3 / 12
    k = e_mpa * i_mm4 * h_apex / span**3
    return {"strain": 2 * math.pi**2 * h_apex * t / span**2, "snap_n": 740 * k, "back_n": 370 * k, "q": h_apex / t, "bistable": h_apex / t > 2.31}


# --- the legacy beam ----------------------------------------------------------------


def beam(flex: dict, mat: dict, print_up=None) -> dict:
    """The old constant-rectangle beam from typed sizes, kept for the old caller in
    mechanics_joints until it switches to `flex_checks` here."""
    length, h, b, y = (float(flex[k]) for k in ("length", "thickness", "width", "deflection"))
    e = float(mat["e_mpa"])
    mu = float(mat["mu"])
    repeat = bool(flex.get("repeat", True))
    strain = 1.5 * h * y / length**2
    p = e * b * h**3 * y / (4 * length**3)
    push = mating_force(p, mu, float(flex.get("lead_angle", 30)))
    pull = mating_force(p, mu, float(flex.get("return_angle", 90)))
    side = SIDE_FORCE_N * length**3 / (3 * e * h * b**3 / 12)
    limit = float(mat["strain_repeat"] if repeat else mat["strain_once"])
    across_layers = False
    if print_up is not None and flex.get("axis") is not None:
        a = np.asarray(flex["axis"], float)
        up = np.asarray(print_up, float)
        if np.linalg.norm(a) > 0 and np.linalg.norm(up) > 0:
            cos = abs(a @ up) / (np.linalg.norm(a) * np.linalg.norm(up))
            across_layers = cos > math.cos(math.radians(45))
    if across_layers:
        limit /= 2
    return {
        "strain": round(strain, 5),
        "limit": round(limit, 4),
        "force_n": round(p, 2),
        "push_n": None if push is None else round(push, 2),
        "pull_n": None if pull is None else round(pull, 2),
        "side_play_mm": round(side, 2),
        "across_layers": bool(across_layers),
        "repeat": repeat,
    }


def spring(params: dict, compressed: float) -> dict:
    """Rate and force of a catalog compression spring (k = G d⁴ / (8 D³ n)) at a compressed length."""
    od, wire, free, coils = (float(params[k]) for k in ("od", "wire", "free_length", "coils"))
    mean_d = od - wire
    k = SPRING_G_MPA * wire**4 / (8 * mean_d**3 * coils)
    solid = wire * (coils + 2)
    travel = free - compressed
    return {
        "rate_n_mm": round(k, 3),
        "solid_length": round(solid, 2),
        "compression_mm": round(travel, 2),
        "force_n": round(k * max(travel, 0), 2),
        "past_solid": compressed < solid,
    }


# --- helpers ------------------------------------------------------------------------


def _unit(v) -> np.ndarray:
    v = np.asarray(v, float)
    n = np.linalg.norm(v)
    return v / n if n > 1e-12 else v


def _angle(a, b) -> float:
    """Unsigned angle between two lines, degrees."""
    c = abs(float(_unit(a) @ _unit(b)))
    return math.degrees(math.acos(min(1.0, c)))


def _pct(x: float) -> str:
    return f"{x * 100:.1f} %"


def _mm(x: float) -> str:
    return f"{x:.2f}".rstrip("0").rstrip(".") + " mm"


def _r(x, n=3):
    return None if x is None else round(float(x), n)


def _world_up(body) -> tuple[np.ndarray, bool]:
    """Print up in the world (copy 0's rotation of the body's print_up); False when unknown."""
    if body is None or body.print_up is None:
        return np.array([0.0, 0.0, 1.0]), False
    rot = np.asarray(body.copies[0], float)[:3, :3] if body.copies else np.eye(3)
    return _unit(rot @ np.asarray(body.print_up, float)), True


def _to_world(body, v) -> np.ndarray | None:
    if v is None:
        return None
    rot = np.asarray(body.copies[0], float)[:3, :3] if body is not None and body.copies else np.eye(3)
    return _unit(rot @ np.asarray(v, float))


def _union_box(boxes):
    boxes = [np.asarray(b, float) for b in boxes if b]
    if not boxes:
        return None
    lo = np.min([b[0] for b in boxes], axis=0)
    hi = np.max([b[1] for b in boxes], axis=0)
    return [[round(float(x), 2) for x in lo], [round(float(x), 2) for x in hi]]


def _engagements(engagements) -> dict:
    if isinstance(engagements, dict):
        return {k: v for k, v in engagements.items() if isinstance(v, dict)}
    if isinstance(engagements, list):
        return {e["joint"]: e for e in engagements if isinstance(e, dict) and e.get("joint")}
    return {}


def kind_of(j: dict) -> str:
    f = j.get("flex") or {}
    if f.get("kind"):
        return f["kind"]
    return {"snap": "cantilever", "detent": "cantilever", "spring": "spring"}.get(j["type"], "cantilever")


def connectors(joints: list[dict]) -> set[str]:
    """Parts that are the flex body of compliant joints to two or more other parts."""
    others: dict[str, set] = {}
    for j in joints:
        f = j.get("flex") or {}
        body = f.get("body")
        if body and j["type"] in ("snap", "detent", "press"):
            other = j["b"] if j["a"] == body else j["a"]
            others.setdefault(body, set()).add(other)
    return {b for b, o in others.items() if len(o) >= 2}


# --- per joint ----------------------------------------------------------------------


class _Joint:
    """What one compliant joint's check knows and finds."""

    def __init__(self, j, bodies, joints, materials, limits, eng, fits, of):
        self.j, self.f = j, j.get("flex") or {}
        self.id, self.type = j["id"], j["type"]
        self.kind = kind_of(j)
        self.name = self.f.get("body") or j["a"]
        self.body = bodies.get(self.name)
        self.mat_key = self.f.get("material") or (self.body.material if self.body else "pla")
        self.mat = material_of(materials, self.mat_key)
        self.e = float(self.mat["e_mpa"])
        self.up, self.up_known = _world_up(self.body)
        self.eng = eng
        self.fit = (fits or {}).get(self.mat_key)
        self.limits = limits
        self.bodies, self.joints = bodies, joints
        self.where = rounded(of[self.name].centroid) if self.name in of else None
        default_repeat = self.type in ("detent", "flexure", "spring")
        self.repeat = bool(self.f.get("repeat", default_repeat))
        self.cycles = self.f.get("cycles")
        self.end = None  # for a connector, the part this joint's end goes into
        self.issues: list[dict] = []
        self.notes: list[str] = []
        self.row: dict = {"kind": self.kind, "measured": False, "axis_from": (eng or {}).get("axis_from"), "catches": 0}
        if not self.up_known:
            self.notes.append(f"{self.name} has no print orientation; Clay assumes it prints as modelled.")
        if self.mat_key in ("petg", "abs") and (self.cycles or self.kind in ("living_hinge", "spring")):
            self.notes.append(f"The {self.mat['title']} fatigue limit reuses the PLA curve with its own strength: an estimate.")
        if self.mat.get("assumptions"):
            self.notes.append(self.mat["assumptions"])
        if self.type == "snap":
            self.notes.append("Snap tolerance includes an uncalibrated half-line allowance; fit slop does not certify snap accuracy. Seam blobs and elephant foot can prevent full seating. Confirm retention with a printed coupon.")

    def issue(self, code, severity, message, fix):
        # a connector has a joint per end, each measured on its own: say which end
        if self.end and message.startswith(f"{self.name}:"):
            message = f"{self.name} (its end in {self.end}):{message[len(self.name) + 1 :]}"
        self.issues.append(make_issue(code, severity, [self.name], message, fix, joint=self.id, where=self.where))

    def default_cycles(self, ratchet=False):
        if self.cycles:
            return float(self.cycles)
        if self.kind == "living_hinge":
            return DEFAULT_CYCLES["living_hinge"]
        if self.kind == "spring" or self.type == "spring":
            return DEFAULT_CYCLES["spring"]
        if self.type == "detent":
            return DEFAULT_CYCLES["ratchet_tooth"] if ratchet else DEFAULT_CYCLES["detent"]
        return None

    def what(self) -> str:
        return {"once": "takes once", "repeat": "takes when reused"}.get(self.row.get("basis", ""), f"takes for {int(self.default_cycles() or 0):,} flexes")

    # --- hints ---

    def declared(self) -> dict:
        keys = ("length", "thickness", "width", "deflection", "axis", "bend", "lead_angle", "return_angle")
        return {k: self.f[k] for k in keys if self.f.get(k) is not None}

    def mismatch(self, measured: dict):
        """Compare the hints with what was measured; one flex_mismatch naming each."""
        d = self.declared()
        out = []
        if "deflection" in d and measured.get("deflection") is not None and abs(float(d["deflection"]) - measured["deflection"]) > MISMATCH_MM:
            out.append(f"deflection {d['deflection']} mm, measured {measured['deflection']:.2f} mm")
        for k in ("length", "thickness", "width"):
            m = measured.get(k)
            if k in d and m and abs(float(d[k]) - m) > MISMATCH_FRAC * float(d[k]):
                out.append(f"{k} {d[k]} mm, measured {m:.2f} mm")
        for k, wk in (("axis", "axis_w"), ("bend", "bend_w")):
            m = measured.get(k)
            hint = self.f.get(wk) if self.f.get(wk) is not None else (_to_world(self.body, d[k]) if k in d else None)
            if hint is not None and m is not None and _angle(hint, m) > MISMATCH_DEG:
                out.append(f"{k} {list(d.get(k, hint))}, measured {[round(float(x), 2) for x in m]} ({_angle(hint, m):.0f}° off)")
        if out:
            self.issue(
                "flex_mismatch",
                "warning",
                f"{self.name}: the joint's flex hints don't match the mesh: {'; '.join(out)}.",
                "Drop the sizes from flex (Clay measures them), or change the part to match what you meant.",
            )

    # --- strain verdict ---

    def verdict(self, strain, limit, sharp, f, bend_tight, fix, subject="it bends"):
        what = self.what()
        if strain > limit:
            layers = " (it bends across layer lines as printed)" if f > 0.25 else ""
            sharp_words = " (its sharp root counts 1.5 times)" if sharp else ""
            self.issue(
                "overstrained",
                "error",
                f"{self.name}: {subject} {_mm(bend_tight)} at the tight end of print tolerance, {_pct(strain)} strain, over the {_pct(limit)} {self.mat['title']} {what}{layers}{sharp_words}.",
                fix,
            )
        elif strain > MARGIN * limit:
            self.notes.append(f"{_pct(strain)} is within 15 % of the {_pct(limit)} limit: offer a test coupon before printing the set.")


def _at_once(rows: list[dict], key: str) -> float | None:
    """A force over a joint's catches: catches engaged over the same stretch of the travel
    (a pin's prongs, a lid's hooks) add up; catches met one after another (a ratchet's
    teeth) don't, so it is the largest of those sums."""
    if any(r[key] is None for r in rows):
        return None

    def span(r):
        lo, hi = r["c"].get("span_mm") or [r["c"].get("at_mm") or 0.0] * 2
        return float(lo), float(hi)

    groups: list[list[dict]] = []
    for r in sorted(rows, key=lambda r: span(r)[0]):
        lo, hi = span(r)
        for g in groups:
            if any(_together((lo, hi), span(q)) for q in g):
                g.append(r)
                break
        else:
            groups.append([r])
    return _r(max(sum(q[key] for q in g) for g in groups), 1)


def _together(a: tuple[float, float], b: tuple[float, float]) -> bool:
    """Two catches are pushed past together when their engaged stretches overlap by at least
    half the shorter one."""
    shared = min(a[1], b[1]) - max(a[0], b[0])
    return shared >= 0.5 * min(a[1] - a[0], b[1] - b[0]) - 1e-9


def _fin_bend(J: _Joint, c: dict, catches: list[dict], b: dict, y: float, rest: float) -> tuple[float, float]:
    """A grip fin's bend and its bend at rest: the shift along the fin's own bend that clears
    the rod near the catch. The catch's depth is the rod's least shift in any direction; a
    fin bends only across its face, so its tip moves further. Falls back to scaling by the
    angle between the two when the shift can't be measured."""
    other = J.j["a"] if J.name == J.j.get("b") else J.j.get("b")
    rod = J.bodies.get(other)
    u, w = _unit(b["bend_w"]), _unit(b["axis_w"])
    v = _unit(np.cross(w, u))
    width = float(b["sections"][0][5])
    clear = None
    if rod is not None and J.body is not None:
        clear = catch.shift_along(rod.solid, J.body.solid, c["point_w"], [u, v, w], [1.5, width / 2 + 0.5, 2.0], u)
    if not clear:  # nothing there to clear (or nothing clears): scale by the angle instead
        scale = 1.0 / max(abs(float(_unit(c["bend_w"]) @ u)), 0.3)
        return y * scale, rest * scale
    scale = clear / y if y > 0 else 1.0
    return clear, rest * scale


def _beam_joint(J: _Joint, catches: list[dict]) -> None:
    """cantilever, clip and fins: the numerical beam per catch."""
    rows = []
    solid: dict[tuple, dict | None] = {}  # catches on solid material, by where they sit
    kind = J.kind
    for c in catches:
        if c.get("ring"):
            continue
        b = None
        if J.body is not None:
            b = (measure.fin_at if kind == "fins" else measure.beam_at)(J.body.solid, J.eng["axis_w"], c["point_w"], c["bend_w"])
            if kind != "fins" and (b is None or b["length_mm"] < MIN_SLENDER * b["h_mm"]):
                # no beam along the way it goes on: a leaf spring lying across it (a lid's
                # side latch, a horizontal leaf-spring snap) carries the catch at its tip
                b = measure.beam_across(J.body.solid, J.eng["axis_w"], c["point_w"], c["bend_w"]) or b
        if b is None or b["length_mm"] < MIN_SLENDER * b["h_mm"]:
            solid.setdefault(tuple(rounded(c["point_w"])), b)
            continue
        both = b.get("fixed_both")
        model = clamped(both["sections"], b["length_mm"], J.e) if both else cantilever(b["sections"], J.e)
        y = float(c["deflection_mm"])
        bend = np.asarray(b["bend_w"], float)
        rest = float(c.get("rest_mm") or 0.0)
        if kind == "fins":
            # the rod pushes the fin out from the hole's axis by the catch's depth, but the
            # fin bends across its own face: measure the bend along that face's normal
            y, rest = _fin_bend(J, c, catches, b, y, rest)
        tol = snap_tolerance(bend, J.up, J.fit, J.limits) if J.type == "snap" else tolerance(bend, J.up, J.fit)
        f = layer_share(b["axis_w"], J.up)
        sharp = b["root_radius_mm"] < 0.5 * b["h_mm"] and not b["round_root"]
        ratchet = J.type == "detent" and c.get("return_deg") is not None and c["return_deg"] >= self_lock_deg(J.mat["mu_low"])
        cycles = J.default_cycles(ratchet) if (J.type == "detent" or J.cycles) else None
        limit, basis = strain_limit(J.mat, J.repeat, cycles, f, sharp)
        p_nom = model["n_per_mm"] * y
        lead, ret = c.get("lead_deg"), c.get("return_deg")
        push = mating_force(p_nom, J.mat["mu_high"], lead) if lead is not None else None
        pull = mating_force(p_nom, J.mat["mu_low"], ret) if ret is not None else None
        hold = hold_force(model["n_per_mm"] * max(y - tol, 0.0), J.mat["mu_low"], ret)
        if kind == "fins":
            grip = rest if rest > 0 else y
            pull = J.mat["mu_low"] * model["n_per_mm"] * grip
            hold = J.mat["mu_low"] * model["n_per_mm"] * max(grip - tol, 0.0)
        sec0 = b["sections"][0]
        rows.append(
            {
                "c": c,
                "b": b,
                "y": y,
                "tol": tol,
                "f": f,
                "sharp": sharp,
                "limit": limit,
                "basis": basis,
                "strain": model["strain_per_mm"] * (y + tol),
                "strain_nom": model["strain_per_mm"] * y,
                "rest_strain": model["strain_per_mm"] * rest,
                "per_mm": model["n_per_mm"],
                "push": push,
                "pull": pull,
                "hold": hold,
                "lead": lead,
                "ret": ret,
                "width": sec0[5],
                "side": side_play(b["length_mm"], b["i_side_mm4"], J.e),
                "peak_at": model["peak_at_mm"],
                "span": both["span_mm"] if both else None,
            }
        )
    if solid:
        # one issue for the joint: a ratchet's pawl meets every tooth at the same point
        where = list(solid)
        stub = next((b for b in solid.values() if b is not None), None)
        stub_words = "" if stub is None else f" (a {_mm(stub['length_mm'])} stub {_mm(stub['h_mm'])} deep)"
        at = f"the catch at {list(where[0])} sits" if len(where) == 1 else f"its {len(where)} catches (at {', '.join(str(list(w)) for w in where)}) sit"
        J.issue(
            "no_flex_found",
            "error",
            f"{J.name}: {at} on solid material; nothing there bends{stub_words}.",
            "Free each fin so only its root joins the part (no floor fused under it), at least 4 times longer than it is thick, or build them with the compliant library's cp_grip_fins."
            if kind == "fins"
            else "Cut a slot through the bulb so its halves can close, or give the hook a free beam at least 4 times longer than it is thick with room behind it and under it (a beam fused to the floor it stands on can't bend).",
        )
    if not rows:
        return
    J.row["measured"] = True
    J.row["catches"] = len(rows)
    worst = max(rows, key=lambda r: r["strain"] / r["limit"])
    b = worst["b"]
    J.row.update(
        {
            "length_mm": _r(b["length_mm"], 2),
            "thickness_mm": _r(b["h_mm"], 2),
            "width_mm": _r(worst["width"], 2),
            "deflection_mm": _r(max(r["y"] for r in rows), 3),
            "tol_mm": _r(worst["tol"], 2),
            "loose_interference_mm": _r(min(max(r["y"] - r["tol"], 0.0) for r in rows), 3),
            "mu_low": J.mat["mu_low"],
            "strain": _r(worst["strain"], 5),
            "limit": _r(worst["limit"], 5),
            "basis": worst["basis"],
            "orient": _r(orient_factor(J.mat, worst["f"]), 3),
            "across_layers": bool(worst["f"] > 0.25),
            "push_n": _at_once(rows, "push"),
            "pull_n": _at_once(rows, "pull"),
            "hold_n": _at_once(rows, "hold"),
            "lead_deg": _r(max((r["lead"] for r in rows if r["lead"] is not None), default=None), 1),
            "return_deg": _r(max((r["ret"] for r in rows if r["ret"] is not None), default=None), 1),
            "rest_strain": _r(max(r["rest_strain"] for r in rows), 5),
            "side_play_mm": _r(max(r["side"] for r in rows), 3),
            "root_radius_mm": _r(b["root_radius_mm"], 2),
            "slot_mm": b["slot_mm"],
            "room_mm": b["room_mm"],
            "region_w": _union_box(r["b"]["region_w"] for r in rows),
            "prongs": [
                {"length_mm": _r(r["b"]["length_mm"], 2), "deflection_mm": _r(r["y"], 3), "strain": _r(r["strain"], 5), "force_n": _r(r["per_mm"] * r["y"], 2), "axis_w": r["b"]["axis_w"], "bend_w": r["b"]["bend_w"]}
                | ({"span_mm": r["span"]} if r["span"] else {})
                for r in rows
            ],
        }
    )
    if worst["span"]:
        J.row["span_mm"] = worst["span"]
        J.notes.append(f"Held at both ends: measured as a beam fixed across its {worst['span']:.1f} mm span, loaded {b['length_mm']:.1f} mm from one end.")
    plural = len(rows) > 1
    lname = "fins" if kind == "fins" else ("prongs" if plural else "beam")
    subject = f"its {lname} bend" if plural else "its beam bends"
    # strain
    y_tight = worst["y"] + worst["tol"]
    ratio = worst["strain"] / worst["limit"]
    need_l = b["length_mm"] * math.sqrt(ratio)
    need_y = max(worst["limit"] / (worst["strain"] / y_tight) - worst["tol"], 0.0)
    shallower = f", make the catch {need_y:.2f} mm deep" if need_y >= worst["tol"] + 0.1 else ""
    fix = f"Lengthen the {lname} to {need_l:.1f} mm (the slot or the free beam){shallower}, or print it in PETG."
    if worst["f"] > 0.25:
        fix = "Print it so the beam lies in the layer plane, or move the catch to a snap pin printed flat; " + fix[0].lower() + fix[1:]
    J.verdict(worst["strain"], worst["limit"], worst["sharp"], worst["f"], y_tight, fix, subject)
    # orientation
    if max(abs(_unit(r["b"]["axis_w"]) @ J.up) for r in rows) > math.cos(math.radians(UPRIGHT_DEG)):
        full, _ = strain_limit(J.mat, J.repeat, None if worst["basis"] in ("once", "repeat") else J.default_cycles(), 0.0, worst["sharp"])
        words = f"its {lname} point along the print's Z, so they bend" if plural else "its beam points along the print's Z, so it bends"
        J.issue(
            "flex_upright",
            "warning",
            f"{J.name}: {words} across layer lines (limit {_pct(worst['limit'])} instead of {_pct(full)}).",
            "Print it on its side so the beams lie on the bed, or move the catch to a snap pin printed flat.",
        )
    # roots
    if worst["sharp"]:
        J.issue(
            "sharp_root",
            "warning",
            f"{J.name}: {'its ' + lname + ' meet' if plural else 'its beam meets'} the body with a {_mm(b['root_radius_mm'])} root radius, under half the {_mm(b['h_mm'])} beam, so the strain there counts 1.5 times.",
            f"Fillet the root to {b['h_mm'] / 2:.1f} mm, or end the slot in a round.",
        )
    if b["length_mm"] < STUBBY * b["h_mm"]:
        J.notes.append(f"The beam is short for its depth ({b['length_mm']:.1f} mm long, {b['h_mm']:.1f} mm deep): the beam model under-reads the root strain.")
    # printability of the beam and its gaps
    for r in rows:
        bb = r["b"]
        along_z = abs(_unit(bb["bend_w"]) @ J.up) > math.cos(math.radians(45))
        least = 2 * LAYER_MM if along_z else MIN_XY_BEAM_MM
        if bb["h_mm"] < least - 1e-6:
            J.issue(
                "too_thin_to_print",
                "error",
                f"{J.name}: its beam is {_mm(bb['h_mm'])} thick, under the {_mm(least)} a printer lays down {'as two layers' if along_z else 'as two lines'}.",
                f"Make the beam at least {_mm(least)} thick and lengthen it to keep the strain.",
            )
            break
    gaps = [g for r in rows for g in (r["b"]["slot_mm"], r["b"]["room_mm"]) if g is not None]
    if gaps and min(gaps) < MIN_GAP_MM:
        J.issue(
            "too_thin_to_print",
            "error",
            f"{J.name}: the gap the {lname} flex into is {_mm(min(gaps))}, under the {_mm(MIN_GAP_MM)} that stays open in a print.",
            f"Widen the gap to at least {_mm(MIN_GAP_MM)}.",
        )
    _slot_check(J, rows)
    # forces
    push = J.row["push_n"]
    if push is not None and push > J.limits.get("push_n", 40.0):
        J.issue(
            "stiff",
            "warning",
            f"{J.name}: it takes {push:.0f} N to push past its {len(rows)} catch{'es' if len(rows) > 1 else ''}, hard to do by hand.",
            "Lower the lead angle to 30°, or lengthen the beams.",
        )
    _hold_check(J, rows, worst)
    # side play
    if worst["side"] > worst["width"] / 2:
        J.issue(
            "flex_lateral",
            "warning",
            f"{J.name}: the beam is {_mm(b['h_mm'])} by {_mm(worst['width'])} over {_mm(b['length_mm'])}, so 2 N sideways moves its catch {worst['side']:.1f} mm, more than half its width.",
            "Guide the tip between two walls, or widen the beam.",
        )
    # rest
    rest = max(r["rest_strain"] for r in rows)
    if kind == "fins":
        J.notes.append("Grip fins hold by staying bent: PLA creeps, so the grip fades over weeks, faster when warm.")
        if rest > worst["limit"]:
            J.issue("preloaded", "warning", f"{J.name}: its fins rest bent to {_pct(rest)} strain, over the {_pct(worst['limit'])} limit, so they creep and lose their grip.", "Shrink the fins' interference or lengthen them.")
    elif rest > float(J.mat["rest_strain"]):
        J.issue(
            "preloaded",
            "warning",
            f"{J.name}: its catch is still bent when seated, {_pct(rest)} strain at rest, over the {_pct(float(J.mat['rest_strain']))} {J.mat['title']} holds without creeping; the grip fades, faster when warm.",
            f"Give the catch {max(r['c'].get('rest_mm') or 0 for r in rows):.2f} mm more room to spring back into.",
        )
    # shallow
    if kind != "fins":
        shallow = min(r["y"] - r["tol"] for r in rows)
        if shallow < 0.1:
            J.issue(
                "catch_shallow",
                "warning",
                f"{J.name}: its catch overlaps {_mm(min(r['y'] for r in rows))}, only {_mm(max(shallow, 0))} past print tolerance, so it may not click on another printer.",
                f"Deepen the catch to {min(r['tol'] for r in rows) + 0.15:.2f} mm.",
            )
    J.mismatch(
        {
            "deflection": J.row["deflection_mm"],
            "length": b["length_mm"],
            "thickness": b["h_mm"],
            "width": worst["width"],
            "axis": b["axis_w"],
            "bend": b["bend_w"],
        }
    )


def _slot_check(J: _Joint, rows: list[dict]) -> None:
    for r in rows:
        b = r["b"]
        y = r["y"] + r["tol"]
        if b["slot_mm"] is not None:
            reach = b["slot_mm"] + 2 * b["h_mm"] + 1.0
            mates = [q for q in rows if q is not r and q["b"]["slot_mm"] is not None and np.linalg.norm(np.asarray(q["b"]["root_w"]) - np.asarray(b["root_w"])) <= reach]
            total = y + sum(q["y"] + q["tol"] for q in mates[:1])
            if total > b["slot_mm"]:
                J.issue(
                    "slot_closes",
                    "error",
                    f"{J.name}: its prongs close {_mm(total)} to pass the catch but the slot between them is {_mm(b['slot_mm'])}.",
                    f"Widen the slot to {total + MIN_GAP_MM:.1f} mm, or make the catch shallower.",
                )
                return
        elif b["room_mm"] is not None and y > b["room_mm"]:
            J.issue(
                "slot_closes",
                "error",
                f"{J.name}: its hook must bend {_mm(y)} to pass the catch but there is {_mm(b['room_mm'])} of room behind it.",
                f"Open {y + MIN_GAP_MM:.1f} mm of room behind the hook, or make the catch shallower.",
            )
            return


def _carried_n(J: _Joint) -> float:
    a = J.bodies.get(J.j["a"])
    return 9.81e-3 * float(a.mass_g) if a is not None else 0.0


def _hold_check(J: _Joint, rows, worst) -> None:
    lock_low = self_lock_deg(J.mat["mu_low"])
    if any(r["ret"] is None and r["y"] > r["tol"] for r in rows) and J.kind != "fins":
        J.issue("hold_unmeasured", "warning", f"{J.name}: its return angle could not be measured, so retention is unknown.", "Model a measurable return face and test a printed coupon; typed angles do not prove retention.")
    locked = [r for r in rows if r["ret"] is not None and r["ret"] >= lock_low and r["y"] > r["tol"]]
    if locked and J.kind != "fins":
        if J.type == "detent":
            J.issue("permanent_catch", "warning" if J.repeat else "info", f"{J.name}: its return face is {max(r['ret'] for r in locked):.0f}°, past the {lock_low:.0f}° that locks, so it locks one way.", "Leave it if one way is meant; for a detent that goes both ways, make the return face 45°.")
        else:
            J.issue(
                "permanent_catch",
                "warning" if J.repeat else "info",
                f"{J.name}: its return face is {max(r['ret'] for r in locked):.0f}°, past the {lock_low:.0f}° that locks. The ramp model cannot rate its pull-out strength; release needs {'prying the ring open' if J.row.get('kind') == 'annular' else 'squeezing the catch free'} or breaking it. Verify a printed coupon.",
                "Make the return face 45° if it should come apart, or set repeat false if it snaps once.",
            )
        return
    hold = J.row.get("hold_n")
    if hold is None:
        return
    need = J.limits.get("hold_n", 2.0) if J.type == "detent" else max(HOLD_MIN_N, 3 * _carried_n(J))
    if hold < need:
        J.issue(
            "weak_hold",
            "warning",
            f"{J.name}: at the loose end of print tolerance {hold:.1f} N pulls it past its catch{'es' if len(rows) > 1 else ''}, under the {need:.0f} N it should hold.",
            f"Deepen the catch to {worst['y'] + 0.1:.2f} mm or steepen the return face to 45 to 60°.",
        )


def _annular_joint(J: _Joint, catches: list[dict]) -> None:
    rows = []
    for c in catches:
        host = J.bodies.get(J.eng.get("host") or (J.j["b"] if J.name == J.j["a"] else J.j["a"]))
        ring = measure.ring_at(J.body.solid, J.eng["axis_w"], c["point_w"], host.solid if host is not None else None) if J.body is not None else None
        if ring is None:
            J.issue("no_flex_found", "error", f"{J.name}: the ring catch at {rounded(c['point_w'])} sits on a solid section; nothing there stretches.", "Hollow the part under the bead into a tube, or slit it into fingers.")
            continue
        y_r = float(c["deflection_mm"])
        bend = np.asarray(c.get("bend_w") or [1, 0, 0], float)
        tol = snap_tolerance(bend, J.up, J.fit, J.limits) if J.type == "snap" else tolerance(bend, J.up, J.fit)
        d = ring["d_in_mm"] if ring["contact"] == "inner" else ring["d_out_mm"]
        tight = annular(2 * (y_r + tol), d, ring["wall_mm"], J.e, ring["contact"], ring["from_end_mm"])
        nom = annular(2 * y_r, d, ring["wall_mm"], J.e, ring["contact"], ring["from_end_mm"])
        loose = annular(2 * max(y_r - tol, 0.0), d, ring["wall_mm"], J.e, ring["contact"], ring["from_end_mm"])
        axis = np.asarray(J.eng["axis_w"], float)
        f = max(0.0, 1.0 - float((_unit(axis) @ J.up) ** 2))
        limit, basis = strain_limit(J.mat, J.repeat, J.default_cycles() if (J.type == "detent" or J.cycles) else None, f, False)
        lead, ret = c.get("lead_deg"), c.get("return_deg")
        rows.append(
            {
                "c": c,
                "ring": ring,
                "y": y_r,
                "tol": tol,
                "f": f,
                "limit": limit,
                "basis": basis,
                "strain": tight["strain"],
                "strain_nom": nom["strain"],
                "push": mating_force(nom["p_n"], J.mat["mu_high"], lead) if lead is not None else None,
                "pull": mating_force(nom["p_n"], J.mat["mu_low"], ret) if ret is not None else None,
                "hold": hold_force(loose["p_n"], J.mat["mu_low"], ret),
                "lead": lead,
                "ret": ret,
                "rest_strain": 2 * float(c.get("rest_mm") or 0) / d,
                "end_factor": nom["end_factor"],
            }
        )
    if not rows:
        return
    worst = max(rows, key=lambda r: r["strain"] / r["limit"])
    ring = worst["ring"]
    J.row.update(
        {
            "kind": "annular",
            "measured": True,
            "catches": len(rows),
            "d_mm": _r(ring["d_in_mm"] if ring["contact"] == "inner" else ring["d_out_mm"], 2),
            "wall_mm": _r(ring["wall_mm"], 2),
            "from_end_mm": ring["from_end_mm"],
            "length_mm": None,
            "thickness_mm": _r(ring["wall_mm"], 2),
            "width_mm": None,
            "deflection_mm": _r(worst["y"], 3),
            "tol_mm": _r(worst["tol"], 2),
            "loose_interference_mm": _r(min(max(r["y"] - r["tol"], 0.0) for r in rows), 3),
            "mu_low": J.mat["mu_low"],
            "strain": _r(worst["strain"], 5),
            "strain_nominal": _r(worst["strain_nom"], 5),
            "limit": _r(worst["limit"], 5),
            "basis": worst["basis"],
            "orient": _r(orient_factor(J.mat, worst["f"]), 3),
            "across_layers": bool(worst["f"] > 0.25),
            "push_n": None if any(r["push"] is None for r in rows) else _r(max(r["push"] for r in rows), 1),
            "pull_n": None if any(r["pull"] is None for r in rows) else _r(max(r["pull"] for r in rows), 1),
            "hold_n": None if any(r["hold"] is None for r in rows) else _r(max(r["hold"] for r in rows), 1),
            "lead_deg": _r(worst["lead"], 1),
            "return_deg": _r(worst["ret"], 1),
            "rest_strain": _r(max(r["rest_strain"] for r in rows), 5),
            "side_play_mm": None,
            "region_w": _union_box(r["ring"]["region_w"] for r in rows),
        }
    )
    y_tight = 2 * (worst["y"] + worst["tol"])
    need = max(worst["limit"] * J.row["d_mm"] / 2 - worst["tol"], 0.0)
    J.verdict(
        worst["strain"],
        worst["limit"],
        False,
        worst["f"],
        y_tight,
        f"Slit the skirt into 4 or more fingers so each bends as a cantilever, or shrink the bead to {need:.2f} mm a side, or print it in PETG.",
        "its ring stretches",
    )
    if worst["end_factor"] > 1.0:
        J.notes.append(f"The bead sits {ring['from_end_mm']:.1f} mm from the open end, past 1.8√(d t); the ring is stiffer there (forces x{worst['end_factor']:.1f}).")
    if worst["f"] > 0.25:
        J.issue("flex_upright", "warning", f"{J.name}: its ring lies on its side as printed, so the hoop strain crosses layer lines (limit {_pct(worst['limit'])}).", "Print the ring with its axis upright, so the hoop runs in the layer plane.")
    _hold_check(J, rows, worst)
    if J.row["push_n"] is not None and J.row["push_n"] > J.limits.get("push_n", 40.0):
        J.issue("stiff", "warning", f"{J.name}: it takes {J.row['push_n']:.0f} N to push the ring over its bead, hard to do by hand.", "Lower the lead angle to 30°, or slit the skirt into fingers.")
    if J.row["rest_strain"] > float(J.mat["rest_strain"]):
        J.issue("preloaded", "warning", f"{J.name}: the ring is still stretched when seated, {_pct(J.row['rest_strain'])} strain at rest; PLA creeps and the grip fades.", "Give the bead a groove deep enough to spring back into.")
    J.mismatch({"deflection": worst["y"]})


def _torsion_joint(J: _Joint, catches: list[dict]) -> None:
    axis = J.f.get("axis_w")
    origin = J.j.get("origin_w") or J.f.get("origin_w")
    if axis is None or origin is None or J.body is None:
        J.notes.append("A torsion snap needs the bar's axis (flex.axis) and the joint's origin to be measured.")
        return
    bar = measure.bar_at(J.body.solid, axis, origin)
    if bar is None:
        J.issue("no_flex_found", "error", f"{J.name}: no torsion bar runs along the declared axis through the origin.", "Put the joint's origin on the bar and its flex axis along it.")
        return
    a, o = _unit(axis), np.asarray(origin, float)
    rows = []
    for c in catches:
        p = np.asarray(c["point_w"], float) - o
        arm = float(np.linalg.norm(p - (p @ a) * a))
        y = float(c["deflection_mm"])
        bend = np.asarray(c.get("bend_w") or [1, 0, 0], float)
        tol = snap_tolerance(bend, J.up, J.fit, J.limits) if J.type == "snap" else tolerance(bend, J.up, J.fit)
        phi = math.asin(min(1.0, (y + tol) / max(arm, 1e-6)))
        phi_nom = math.asin(min(1.0, y / max(arm, 1e-6)))
        t = torsion(phi, bar["length_mm"], bar["t_mm"], bar["b_mm"], bar["round"], J.e, bar["bars"])
        n = torsion(phi_nom, bar["length_mm"], bar["t_mm"], bar["b_mm"], bar["round"], J.e, bar["bars"])
        phi_loose = math.asin(min(1.0, max(y - tol, 0.0) / max(arm, 1e-6)))
        loose = torsion(phi_loose, bar["length_mm"], bar["t_mm"], bar["b_mm"], bar["round"], J.e, bar["bars"])
        ret = c.get("return_deg")
        rows.append({"y": y, "tol": tol, "gamma": t["gamma"], "p": n["torque_nmm"] / max(arm, 1e-6), "c": c, "arm": arm, "ret": ret, "hold": hold_force(loose["torque_nmm"] / max(arm, 1e-6), J.mat["mu_low"], ret)})
    if not rows:
        return
    f = layer_share(axis, J.up)
    limit, basis = strain_limit(J.mat, J.repeat, J.default_cycles() if (J.type == "detent" or J.cycles) else None, f, False)
    worst = max(rows, key=lambda r: r["gamma"])
    lead, ret = worst["c"].get("lead_deg"), worst["c"].get("return_deg")
    J.row.update(
        {
            "measured": True,
            "catches": len(rows),
            "length_mm": _r(bar["length_mm"], 2),
            "thickness_mm": _r(min(bar["t_mm"], bar["b_mm"]), 2),
            "width_mm": _r(max(bar["t_mm"], bar["b_mm"]), 2),
            "bars": bar["bars"],
            "deflection_mm": _r(worst["y"], 3),
            "tol_mm": _r(worst["tol"], 2),
            "strain": _r(worst["gamma"], 5),
            "limit": _r(1.35 * limit, 5),
            "basis": basis,
            "shear": True,
            "hold_n": _at_once(rows, "hold"),
            "loose_interference_mm": _r(min(max(r["y"] - r["tol"], 0.0) for r in rows), 3),
            "mu_low": J.mat["mu_low"],
            "orient": _r(orient_factor(J.mat, f), 3),
            "across_layers": bool(f > 0.25),
            "push_n": _r(mating_force(worst["p"], J.mat["mu_high"], lead), 1) if lead is not None else None,
            "pull_n": _r(mating_force(worst["p"], J.mat["mu_low"], ret), 1) if ret is not None else None,
            "lead_deg": lead,
            "return_deg": ret,
            "rest_strain": 0.0,
            "side_play_mm": None,
            "region_w": bar["region_w"],
        }
    )
    _hold_check(J, rows, worst)
    if worst["gamma"] > 1.35 * limit:
        need = bar["length_mm"] * worst["gamma"] / (1.35 * limit)
        J.issue(
            "overstrained",
            "error",
            f"{J.name}: its torsion bar twists to {_pct(worst['gamma'])} shear at the tight end of print tolerance, over the {_pct(1.35 * limit)} {J.mat['title']} {J.what()}.",
            f"Lengthen the bar to {need:.1f} mm a side, thin it, or move the catch farther from the bar.",
        )
    if f > math.cos(math.radians(UPRIGHT_DEG)) ** 2:
        J.issue("flex_upright", "warning", f"{J.name}: its torsion bar stands along the print's Z, so it twists across layer lines.", "Print the part with the bar lying on the bed.")


def _ribs_joint(J: _Joint, catches: list[dict]) -> None:
    lo, hi = RIB_BAND_MM
    ys = [float(c["deflection_mm"]) for c in catches]
    if not ys:
        return
    J.row.update({"measured": True, "catches": len(ys), "deflection_mm": _r(max(ys), 3), "strain": None, "limit": None, "basis": "once", "push_n": None, "pull_n": None, "rest_strain": None, "region_w": None})
    if min(ys) < lo:
        J.issue("catch_shallow", "warning", f"{J.name}: its crush ribs overlap the other part by {_mm(min(ys))}, under the {_mm(lo)} they need to grip.", f"Make each rib interfere {lo + 0.1:.2f} to {hi - 0.1:.2f} mm.")
    if max(ys) > hi:
        J.issue("stiff", "warning", f"{J.name}: its crush ribs overlap the other part by {_mm(max(ys))}, over the {_mm(hi)} that crushes cleanly; the press gets hard and the wall may split.", f"Make each rib interfere {lo + 0.1:.2f} to {hi - 0.1:.2f} mm.")
    if J.repeat:
        J.issue("weak_hold", "warning", f"{J.name}: crush ribs deform the first time they go in, so a refit holds less.", "Use grip fins for a fit that comes apart, or set repeat false.")


def _hinge_joint(J: _Joint) -> None:
    axis, origin = J.j.get("axis_w"), J.j.get("origin_w")
    travel = J.j.get("travel") or [0, 0]
    theta = abs(float(travel[1]) - float(travel[0]))
    w = measure.web(J.body.solid, axis, origin, J.up) if (J.body is not None and axis is not None and origin is not None) else None
    if w is None:
        J.issue("no_flex_found", "error", f"{J.name}: no thin web runs along the hinge line within 10 mm of its origin.", "Put the joint's origin and axis on the hinge, or thin the hinge to a 0.4 to 0.8 mm web.")
        return
    h, length, webs = w["thickness_mm"], w["length_mm"], max(w["webs"], 1)
    up = J.up
    a = _unit(axis)
    up_in_plane = up - (up @ a) * a
    f = layer_share(w["across_w"], up)
    if w["curved"]:
        f = max(f, float(up_in_plane @ up_in_plane))
    sheet_flat = abs(_unit(w["normal_w"]) @ up) > math.cos(math.radians(45))
    h_print = math.ceil(h / LAYER_MM - 0.25) * LAYER_MM if sheet_flat else h
    cycles = J.default_cycles()
    limit, basis = strain_limit(J.mat, True, cycles, 0.0, False)
    strain = living_hinge(max(h, h_print), theta, length, webs)
    across = f > math.sin(math.radians(FLAT_DEG)) ** 2
    J.row.update(
        {
            "measured": True,
            "catches": 0,
            "length_mm": _r(length, 2),
            "thickness_mm": _r(h, 3),
            "width_mm": None,
            "deflection_mm": None,
            "tol_mm": _r(h_print - h, 2) if sheet_flat else 0.0,
            "strain": _r(strain, 5),
            "limit": _r(limit, 5),
            "basis": basis,
            "orient": 1.0,
            "across_layers": bool(across),
            "push_n": None,
            "pull_n": None,
            "lead_deg": None,
            "return_deg": None,
            "rest_strain": 0.0,
            "side_play_mm": None,
            "region_w": w["region_w"],
            "angle_deg": _r(theta, 1),
            "webs": webs,
            "cycles": int(cycles),
            "normal_w": w["normal_w"],
        }
    )
    if across:
        J.issue(
            "across_layers",
            "error",
            f"{J.name}: its living hinge bends across layer lines as printed, so it splits along a layer on the first folds.",
            "Print the part flat with the hinge web on the bed, or turn it so the hinge line stands upright.",
        )
    need = hinge_length(max(h, h_print), theta, limit, webs)
    floor = 2 * LAYER_MM if sheet_flat else MIN_XY_BEAM_MM
    thinner = f", thin it to {_mm(floor)}" if h > floor + 0.05 else ""
    J.verdict(strain, limit, False, 0.0, max(h, h_print), f"Lengthen the web to {need:.0f} mm across the hinge (a C-loop or several webs in series){thinner}, or print it in PETG.")
    if J.issues and J.issues[-1]["code"] == "overstrained":
        J.issues[-1]["message"] = f"{J.name}: its {_mm(h)} by {_mm(length)} hinge web folds {theta:.0f}°{f' over {webs} webs' if webs > 1 else ''}, {_pct(strain)} strain, over the {_pct(limit)} {J.mat['title']} takes for {int(cycles):,} folds."
    least = 2 * LAYER_MM if sheet_flat else MIN_XY_BEAM_MM
    if h < least - 0.03:
        J.issue("too_thin_to_print", "error", f"{J.name}: its hinge web is {_mm(h)} thick, under the {_mm(least)} a printer lays down {'as two layers' if sheet_flat else 'as two lines'}.", f"Make the web {_mm(least)} thick and lengthen it to keep the strain.")


def _spring_joint(J: _Joint) -> None:
    region = None
    if J.j.get("origin_w") is not None:
        o = np.asarray(J.j["origin_w"], float)
        region = [list(o - 15.0), list(o + 15.0)]
    s = measure.strip(J.body.solid, J.up, region, J.j.get("axis_w")) if J.body is not None else None
    if s is None:
        J.issue("no_flex_found", "error", f"{J.name}: no flat spring was found in the part.", "Build the spring from the compliant library's cp_flat_spring.")
        return
    layout = J.f.get("layout") or "serpentine"
    travel = J.j.get("travel") or [0, 0]
    y = abs(float(travel[1]) - float(travel[0])) or float(J.f.get("deflection") or 0.0)
    h = s["thickness_mm"]
    runs, run_len = 1, s["run_length_mm"]
    if layout == "serpentine" and s.get("runs"):
        runs, run_len = s["runs"], s["run_span_mm"]
    model = flat_spring(layout, y, h, run_len, s["height_mm"], J.e, runs, float(J.f.get("theta") or 0))
    cycles = J.default_cycles()
    limit, basis = strain_limit(J.mat, True, cycles, 0.0, bool(J.f.get("sharp_turns")))
    J.row.update(
        {
            "measured": True,
            "catches": 0,
            "length_mm": _r(run_len, 2),
            "run_length_mm": s["run_length_mm"],
            "runs": runs,
            "layout": layout,
            "thickness_mm": _r(h, 3),
            "width_mm": _r(s["height_mm"], 2),
            "deflection_mm": _r(y, 3),
            "tol_mm": 0.0,
            "strain": _r(model["strain"], 5),
            "limit": _r(limit, 5),
            "basis": basis,
            "orient": 1.0,
            "across_layers": layout == "coil",
            "push_n": _r(model["rate"] * y, 2) if model["unit"] == "N/mm" else None,
            "pull_n": None,
            "rate_n_mm": _r(model["rate"], 3),
            "rest_strain": 0.0,
            "side_play_mm": None,
            "region_w": s["region_w"],
        }
    )
    J.notes.append("Clay takes the spring's layout from the hint (serpentine unless flex.layout says otherwise) and assumes it lies in the layer plane.")
    if layout == "coil":
        J.issue("across_layers", "error", f"{J.name}: a coil spring printed upright bends across layer lines everywhere and splits.", "Flatten it into a serpentine spring printed on the bed (cp_flat_spring).")
    J.verdict(model["strain"], limit, bool(J.f.get("sharp_turns")), 0.0, y, f"Lengthen the runs to {run_len * math.sqrt(model['strain'] / limit):.1f} mm, add runs, or round the turns.")
    if h < MIN_XY_BEAM_MM - 0.03:
        J.issue("too_thin_to_print", "error", f"{J.name}: its spring runs are {_mm(h)} thick, under the {_mm(MIN_XY_BEAM_MM)} a printer lays down as two lines.", "Make the runs at least 1 mm thick.")


def _bistable_joint(J: _Joint) -> None:
    s = measure.strip(J.body.solid, J.up, None) if J.body is not None else None
    h_apex = J.f.get("deflection")
    if s is None or h_apex is None:
        J.issue("flex_unmeasured", "warning", f"{J.name}: the bistable beam could not be measured{'' if h_apex is not None else ' and its apex rise (flex.deflection) is missing'}.", "Declare flex.deflection as the beam's apex rise, or build it from the compliant library.")
        return
    t, span = s["thickness_mm"], s["run_length_mm"]
    m = bistable(float(h_apex), t, span, s["height_mm"], J.e)
    limit, basis = strain_limit(J.mat, True, J.default_cycles(), 0.0, False)
    J.row.update(
        {
            "measured": True,
            "catches": 0,
            "length_mm": _r(span, 2),
            "thickness_mm": _r(t, 3),
            "width_mm": _r(s["height_mm"], 2),
            "deflection_mm": None,
            "apex_mm": _r(h_apex, 3),
            "tol_mm": 0.0,
            "strain": _r(m["strain"], 5),
            "limit": _r(limit, 5),
            "basis": basis,
            "orient": 1.0,
            "across_layers": False,
            "push_n": _r(m["snap_n"], 2),
            "pull_n": _r(m["back_n"], 2),
            "rest_strain": 0.0,
            "side_play_mm": None,
            "region_w": s["region_w"],
        }
    )
    J.notes.append(f"Bistable estimate (Qiu, Lang and Slocum): apex rise over thickness {m['q']:.2f}{'' if m['bistable'] else ', at or under 2.31, so it springs back instead of staying'}; print a test piece first.")
    J.verdict(m["strain"], limit, False, 0.0, float(h_apex), f"Lengthen the beam to {span * math.sqrt(m['strain'] / limit):.0f} mm or thin it.")


def _hints_joint(J: _Joint) -> None:
    """Nothing measured: the hints with a constant rectangle, marked unmeasured."""
    d = J.declared()
    need = ("length", "thickness", "width", "deflection")
    J.issue(
        "flex_unmeasured",
        "warning",
        f"{J.name}: Clay couldn't measure its {FEATURE_WORDS.get(J.kind, J.kind.replace('_', ' '))} from the meshes{', so it used the typed sizes' if all(k in d for k in need) else ''}.",
        "Declare the joint's axis, or build the feature from the compliant library.",
    )
    if not all(k in d for k in need) or J.kind not in BEAMS:
        return
    length, h, b, y = (float(d[k]) for k in need)
    model = cantilever(rectangle_sections(length, h, b), J.e)
    axis = J.f.get("axis_w") if J.f.get("axis_w") is not None else _to_world(J.body, d.get("axis"))
    f = layer_share(axis, J.up) if axis is not None else 0.0
    tol = max(XY_TOL_MM, float(J.limits.get("line_width_mm", 0.4)) / 2) if J.type == "snap" else XY_TOL_MM
    limit, basis = strain_limit(J.mat, J.repeat, J.default_cycles() if (J.type == "detent" or J.cycles) else None, f, False)
    p = model["n_per_mm"] * y
    lead, ret = d.get("lead_angle"), d.get("return_angle")
    J.row.update(
        {
            "measured": False,
            "length_mm": length,
            "thickness_mm": h,
            "width_mm": b,
            "deflection_mm": y,
            "tol_mm": tol,
            "strain": _r(model["strain_per_mm"] * (y + tol), 5),
            "limit": _r(limit, 5),
            "basis": basis,
            "orient": _r(orient_factor(J.mat, f), 3),
            "across_layers": bool(f > 0.25),
            "push_n": _r(mating_force(p, J.mat["mu_high"], float(lead)), 1) if lead is not None and mating_force(p, J.mat["mu_high"], float(lead)) is not None else None,
            "pull_n": _r(mating_force(p, J.mat["mu_low"], float(ret)), 1) if ret is not None and mating_force(p, J.mat["mu_low"], float(ret)) is not None else None,
            "lead_deg": lead,
            "return_deg": ret,
            "rest_strain": 0.0,
            "side_play_mm": _r(side_play(length, h * b**3 / 12, J.e), 2),
            "region_w": None,
        }
    )
    J.verdict(J.row["strain"], limit, False, f, y + tol, f"Lengthen the beam to {length * math.sqrt(J.row['strain'] / limit):.1f} mm, make the catch shallower, or print it in PETG.")


def _unrooted(J: _Joint, of: dict) -> None:
    # A beam printed in one piece with ground, or with a piece a joint moves (a tongue in
    # the tray), is rooted in it; one that is only what another piece clicks against (the
    # bird feeder's detent) is not.
    if J.type not in ("snap", "detent"):
        return
    held = any(k["a"] == J.name and k["type"] != "detent" for k in J.joints)
    if J.name in of and len(of[J.name].objects) == 1 and not of[J.name].ground and not held:
        J.issue(
            "flex_unrooted",
            "error",
            f"{J.name}: it is meant to flex, but its root isn't fixed to anything, so the whole piece moves instead of bending.",
            "Fix its root with a glue, screw or press joint, or print it as one piece with what it springs from.",
        )


def _big_part(J: _Joint, conns: set[str]) -> None:
    # grip fins and crush ribs grip rather than catch, and live in the host's hole by nature
    if J.body is None or J.name in conns or J.body.role != "part" or J.type == "press":
        return
    vol = float(J.body.solid.volume())
    if vol > BIG_PART_MM3:
        J.issue(
            "flex_on_big_part",
            "warning",
            f"{J.name} carries the bending catch and is a {vol / 1000:.0f} cm³ print: a broken catch means reprinting it.",
            "Move the catch to a snap pin or clip from the compliant library, so a break costs a few minutes' reprint.",
        )


def flex_checks(groups, bodies, joints, materials, limits, engagements=None, fits=None) -> tuple[dict, list[dict]]:
    """Measure and check every compliant joint (COMPLIANCE 6). `engagements` is
    `mechanics_catch.engage`'s output, a dict by joint id or a list; `fits` the spec's
    {material: {slop, slip, source}}. Returns ({joint id: flex row}, issues)."""
    numbers, issues = {}, []
    of = {o: g for g in groups for o in g.objects}
    engs = _engagements(engagements)
    conns = connectors(joints)
    for j in joints:
        f = j.get("flex")
        if not f or j["type"] not in KINDS:
            continue
        J = _Joint(j, bodies, joints, materials, limits, engs.get(j["id"]), fits, of)
        if J.name in conns:
            J.end = j["b"] if j["a"] == J.name else j["a"]
        catches = [c for c in (J.eng or {}).get("catches") or [] if c.get("deflection_mm") is not None]
        if J.kind == "living_hinge":
            _hinge_joint(J)
        elif J.kind == "bistable":
            _bistable_joint(J)
        elif J.kind == "spring":
            _spring_joint(J)
        elif not catches or J.eng.get("axis_w") is None:
            _hints_joint(J)
        elif J.kind == "crush_ribs":
            _ribs_joint(J, catches)
        elif J.kind == "torsion":
            _torsion_joint(J, catches)
        else:
            rings = [c for c in catches if c.get("ring")]
            if J.kind == "annular" or rings:
                _annular_joint(J, catches if J.kind == "annular" else rings)
            if J.kind != "annular" and len(rings) < len(catches):
                _beam_joint(J, catches)
        if J.kind in BEAMS + ("annular", "torsion") and j["type"] in ("snap", "detent", "press"):
            _big_part(J, conns)
        _unrooted(J, of)
        row = {**J.row, "declared": J.declared(), "notes": J.notes}
        numbers[j["id"]] = row
        issues += J.issues
    return numbers, issues
