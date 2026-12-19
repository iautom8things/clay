"""Writes index.json, Clay's hardware catalog, from the standards tables below.

The tables are the readable source; index.json is generated so it never drifts
by hand. The contract (fields, frames, feature types) is docs/ASSEMBLY.md,
section 2. Run from anywhere: python3 priv/hardware/build_index.py

Sizes are CAD sizes for an X1C with a 0.4 mm nozzle in PLA, holes printed
vertically: holes print 0.1 to 0.2 mm small, so clearances carry +0.1 mm.

Where to buy each item (or each stock length) is its `sources` (docs/ASSEMBLY.md
2.1): Bambu Maker's Supply codes from the BAMBU tables below, priced from
bambu_store.json (a snapshot of us.store.bambulab.com's product pages, with the
date it was checked), and the McMaster-Carr part numbers in MCMASTER. Amazon
links aren't stored: Clay builds a search link from the buy text.
"""

import json
import math
from pathlib import Path

HERE = Path(__file__).resolve().parent
STEEL = 7.85e-3  # g/mm^3
NEO = 7.5e-3

# Printed-specimen values (docs/COMPLIANCE.md 6.1). once and repeat follow Bayer's rule
# (amorphous resins to 70 % of yield strain once, 60 % of that for repeated use); z_frac is
# interlayer over in-plane strength. Matte uses a frictionless retention bound;
# other mu_low and mu_high values bound PLA-on-PLA style friction;
# uts_mpa feeds the fatigue curve; rest_strain is what a catch may hold at rest before creep.
MATERIALS = {
    "pla_matte": {
        "title": "Bambu PLA Matte",
        "e_mpa": 2110,
        "strain_once": 0.02,
        "strain_repeat": 0.012,
        "z_frac": 0.55,
        "mu": 0.35,
        "mu_low": 0,
        "mu_high": 0.5,
        "uts_mpa": 30,
        "rest_strain": 0.0025,
        "density": 1.31,
        "source": "https://store.bblcdn.eu/s8/default/82bab351a9494e318ab485f7c31a01b3/Bambu_PLA_Matte_Technical_Data_Sheet.pdf",
        "assumptions": "Matte bending modulus uses 2110 MPa, the lower end of 2360 +/- 250 MPa from annealed, solid Bambu specimens. mu_low=0 is a frictionless retention bound, not measured matte friction. Elastic strain, repeat/fatigue, creep and insertion friction remain provisional PLA assumptions; print a coupon before claiming retention."
    },
    "pla": {"title": "PLA", "e_mpa": 2750, "strain_once": 0.020, "strain_repeat": 0.012, "z_frac": 0.30, "mu": 0.35, "mu_low": 0.25, "mu_high": 0.50, "uts_mpa": 50, "rest_strain": 0.0025, "density": 1.24},
    "petg": {"title": "PETG", "e_mpa": 1800, "strain_once": 0.035, "strain_repeat": 0.021, "z_frac": 0.39, "mu": 0.30, "mu_low": 0.25, "mu_high": 0.50, "uts_mpa": 45, "rest_strain": 0.005, "density": 1.27},
    "abs": {"title": "ABS", "e_mpa": 2000, "strain_once": 0.025, "strain_repeat": 0.015, "z_frac": 0.35, "mu": 0.30, "mu_low": 0.35, "mu_high": 0.60, "uts_mpa": 40, "rest_strain": 0.005, "density": 1.04},
}

PRACTICE = [
    "Fewer parts and fasteners is better (Boothroyd's DFA): a piece earns its own part only when it moves, is a different material, must come apart for service, or can't print as one.",
    "Use printed features (snap fits, dovetails, pins, hooks) for light loads and few assemblies; use hardware for real loads, outdoor use, or parts that come apart often.",
    "Threading into plastic: tap into PLA for a few assemblies; heat-set inserts when it comes apart often or carries load; a nut trap when the far side is reachable.",
    "Engagement: at least 2 d into a tap hole, 2.5 d for a wood screw into PLA, the insert's full length, or a nut plus one pitch past it.",
    "Walls: at least 1.6 mm (four perimeters) around an insert, 1.2 mm around other holes. A boss around an insert is at least twice the insert's diameter.",
    "Holes print round when vertical. Horizontal holes get teardrops (Clay does this from print.rotate), or are drilled out after printing. Inserts and captive magnets go in from the top of the print.",
    "Layers are weakest in Z. Never let a screw's clamp pull layers apart; lay flexing beams flat, so the layers run along the beam.",
    "Printed fits per side: sliding 0.2 to 0.3 mm, free running 0.4, press 0.05 to 0.1; snap catches 0.1 to 0.2 beyond the undercut.",
    "Exact constraint: hold each part in all six directions, each once. Three points on a plane, two on a line, one on a point; two press fits fighting each other bind or crack.",
    "A slide is guided along at least 1.5 times its width, or it jams like a sticky drawer.",
    "Every moving part: how it moves, what stops it at both ends, and what holds it still when nobody is moving it.",
    "Assemble in one direction if you can, top down, with room for the tool.",
]

# Metric machine screws. size: pitch, core d (minor, for the thread core),
# SHCS head d x h + key, button head d x h + key, flat head d + key,
# clearance (ISO 273 medium + 0.1), close (fine + 0.1), tap in PLA, SHCS counterbore d.
METRIC = {
    "M2":   dict(d=2.0, pitch=0.40, core=1.6, shcs=(3.8, 2.0, 1.5), button=(3.5, 1.3, 1.3), flat=(4.4, 1.3), clear=2.5, close=2.3, tap=1.7, cbore=4.4),
    "M2.5": dict(d=2.5, pitch=0.45, core=2.0, shcs=(4.5, 2.5, 2.0), button=(4.7, 1.5, 1.5), flat=(5.5, 1.5), clear=3.0, close=2.8, tap=2.1, cbore=5.5),
    "M3":   dict(d=3.0, pitch=0.50, core=2.4, shcs=(5.5, 3.0, 2.5), button=(5.7, 1.65, 2.0), flat=(6.72, 2.0), clear=3.5, close=3.3, tap=2.5, cbore=6.5),
    "M4":   dict(d=4.0, pitch=0.70, core=3.2, shcs=(7.0, 4.0, 3.0), button=(7.6, 2.2, 2.5), flat=(8.96, 2.5), clear=4.6, close=4.4, tap=3.4, cbore=8.0),
    "M5":   dict(d=5.0, pitch=0.80, core=4.1, shcs=(8.5, 5.0, 4.0), button=(9.5, 2.75, 3.0), flat=(11.2, 3.0), clear=5.6, close=5.4, tap=4.3, cbore=10.0),
    "M6":   dict(d=6.0, pitch=1.00, core=4.9, shcs=(10.0, 6.0, 5.0), button=(10.5, 3.3, 4.0), flat=(13.44, 4.0), clear=6.7, close=6.5, tap=5.1, cbore=11.0),
    "M8":   dict(d=8.0, pitch=1.25, core=6.5, shcs=(13.0, 8.0, 6.0), button=(14.0, 4.4, 5.0), flat=(17.92, 5.0), clear=9.1, close=8.5, tap=6.7, cbore=14.5),
    "M10":  dict(d=10.0, pitch=1.50, core=8.2, shcs=(16.0, 10.0, 8.0), button=(17.5, 5.5, 6.0), flat=(22.4, 6.0), clear=11.1, close=10.6, tap=8.4, cbore=17.5),
    "M12":  dict(d=12.0, pitch=1.75, core=9.9, shcs=(18.0, 12.0, 10.0), button=(21.0, 6.6, 8.0), flat=(26.88, 8.0), clear=13.6, close=13.1, tap=10.1, cbore=19.5),
}
# Sizes that get a modelled `thread` feature (cut with BOSL2, docs/ASSEMBLY.md 2.3).
THREADED = {"M3", "M4", "M5", "M6", "M8", "M10", "M12"}
LENGTHS = {
    "M2": [4, 5, 6, 8, 10, 12, 16, 20],
    "M2.5": [4, 5, 6, 8, 10, 12, 16, 20, 25],
    "M3": [4, 5, 6, 8, 10, 12, 14, 16, 20, 25, 30, 35, 40],
    "M4": [6, 8, 10, 12, 16, 20, 25, 30, 35, 40],
    "M5": [8, 10, 12, 16, 20, 25, 30, 35, 40, 50],
    "M6": [10, 12, 16, 20, 25, 30, 35, 40, 50, 60],
    "M8": [12, 16, 20, 25, 30, 35, 40, 45, 50, 60, 70, 80],
    "M10": [16, 20, 25, 30, 35, 40, 50, 60, 70, 80],
    "M12": [20, 25, 30, 35, 40, 50, 60, 70, 80, 100],
}
DEFAULT_LENGTH = {"M2": 8, "M2.5": 10, "M3": 12, "M4": 16, "M5": 20, "M6": 25, "M8": 30, "M10": 35, "M12": 40}

# Heat-set inserts (ruthex / CNC Kitchen): hole d, insert length.
INSERTS = {"M2": (3.2, 4.0), "M2.5": (3.6, 5.7), "M3": (4.0, 5.7), "M4": (5.6, 8.1), "M5": (6.4, 9.5)}

# ISO 4032 nuts s x m, printed trap s x m, ISO 7089 washers id / od x t.
NUTS = {
    "M2": ((4.0, 1.6), (4.3, 1.9), (2.2, 5.0, 0.3)),
    "M2.5": ((5.0, 2.0), (5.3, 2.3), (2.7, 6.0, 0.5)),
    "M3": ((5.5, 2.4), (5.8, 2.7), (3.2, 7.0, 0.5)),
    "M4": ((7.0, 3.2), (7.3, 3.5), (4.3, 9.0, 0.8)),
    "M5": ((8.0, 4.7), (8.3, 5.0), (5.3, 10.0, 1.0)),
    "M6": ((10.0, 5.2), (10.3, 5.5), (6.4, 12.0, 1.6)),
    "M8": ((13.0, 6.8), (13.3, 7.1), (8.4, 16.0, 1.6)),
    "M10": ((16.0, 8.4), (16.3, 8.7), (10.5, 20.0, 2.0)),
    "M12": ((18.0, 10.8), (18.3, 11.1), (13.0, 24.0, 2.5)),
}

# Wood screws: major d, core d, flat head d (82°), pan head d x h, pilot in PLA, clearance, lengths in inches.
WOOD = {
    "6": dict(d=3.5, core=2.4, flat=6.9, pan=(6.7, 2.4), pilot=2.6, clear=3.9,
              lengths=["1/2", "5/8", "3/4", "1", "1-1/4", "1-1/2"], default="3/4"),
    "8": dict(d=4.2, core=2.9, flat=8.2, pan=(8.0, 3.0), pilot=3.2, clear=4.6,
              lengths=["5/8", "3/4", "1", "1-1/4", "1-1/2", "2"], default="1-1/4"),
}

# Neodymium discs: d x t, pull at contact (N).
MAGNETS = {"6x2": (6, 2, 6), "6x3": (6, 3, 8), "8x3": (8, 3, 12), "10x2": (10, 2, 13), "10x3": (10, 3, 19), "12x3": (12, 3, 25)}

# Bearings: od x id x width.
BEARINGS = {"608": (22, 8, 7), "625": (16, 5, 5), "623": (10, 3, 4), "688": (16, 8, 5)}

DOWEL_LENGTHS = [8, 10, 12, 16, 20, 25, 30, 40]

# Bambu's own heat-set inserts (Maker's Supply spec sheet): OD x length. Not ruthex geometry, so
# their own items. Bambu publishes no hole size: the hole is OD - 0.6 like the ruthex ones, a guess
# to prove with a test print. The M2 one's store title says OD 3.5, its spec sheet 4.0.
BAMBU_INSERTS = {"M2": (4.0, 4.0, "AB009"), "M2.5": (4.0, 4.0, "AB011"), "M3": (5.0, 4.0, "AB012"), "M4": (6.0, 6.0, "AB016")}

# Bambu Maker's Supply part codes (the product ID MakerWorld's BOM picker takes). Per stock length
# "mm:code ..." for screws and dowels, else one code per item. Stainless where Bambu has it, since
# the catalog's screws are A2; AA001 (M5x12) is left out because its head type is unclear.
BAMBU = {
    "m2_shcs": "4:AA149 5:AA150 6:AA022 8:AA023 10:AA151 12:AA024 16:AA025 20:AA026",
    "m2_button": "4:AA162 5:AA163 6:AA043 8:AA044 10:AA164 12:AA045 16:AA046 20:AA047",
    "m2_flat": "4:AA178 5:AA179 6:AA009 8:AA011 10:AA007 12:AA015 16:AA074 20:AA075",
    "m2_5_shcs": "5:AA154 6:AA029 8:AA030 10:AA005 12:AA031 16:AA032 20:AA033 25:AA034",
    "m2_5_button": "5:AA167 6:AA013 8:AA051 10:AA168 12:AA052 16:AA053 20:AA054 25:AA055",
    "m2_5_flat": "5:AA183 6:AA078 8:AA079 10:AA184 12:AA080 16:AA081 20:AA082 25:AA083",
    "m3_shcs": "5:AA158 6:AA036 8:AA037 10:AA159 12:AA038 14:AA160 16:AA039 20:AA040 25:AA041 30:AA042",
    "m3_button": "5:AA171 6:AA057 8:AA058 10:AA172 12:AA059 14:AA173 16:AA060 20:AA061 25:AA062 30:AA063",
    "m3_flat": "5:AA187 6:AA085 8:AA086 10:AA188 12:AA087 14:AA189 16:AA088 20:AA089 25:AA090 30:AA091",
    "m4_button": "6:AA064 8:AA065 10:AA175 12:AA066 16:AA067 20:AA068 25:AA069 30:AA070",
    "m6_shcs": "35:AA225",
    "dowel_3": "8:DA017 10:DA038 12:DA018 16:DA019 20:DA020 25:DA021 30:DA022 40:DA024",
    "dowel_5": "10:DA028 12:DA029 16:DA030 20:DA031 25:DA032 30:DA033 40:DA035",
    "m2_nut": "AB003", "m2_5_nut": "AB001", "m3_nut": "AB005", "m4_nut": "AB028",
    "m2_washer": "AC002", "m2_5_washer": "AC001", "m3_washer": "AC004", "m6_washer": "AC005",
    "magnet_6x2": "CA004", "magnet_6x3": "CA007", "magnet_8x3": "CA008",
    "magnet_10x2": "CA016", "magnet_10x3": "CA009", "magnet_12x3": "CA010",
    "bearing_623": "EA008", "bearing_625": "EA016", "bearing_688": "EA026", "bearing_608": "EA027",
    **{f"{size.lower().replace('.', '_')}_bambu_insert": code for size, (_, _, code) in BAMBU_INSERTS.items()},
}

# McMaster-Carr part numbers the research confirmed: (item, length mm or None) -> (part number, material).
MCMASTER = {
    ("m3_shcs", 5): ("91292A110", "18-8 stainless steel"),
    ("m3_shcs", 8): ("91292A112", "18-8 stainless steel"),
    ("m3_flat", 10): ("92125A130", "18-8 stainless steel"),
    ("m3_insert", None): ("94459A140", "brass"),
}

# What the catalog's own buy text asks for, by kind: a source in another material says so.
WANTED_MATERIAL = {"screw": "A2 stainless", "nut": "A2 stainless", "washer": "A2 stainless", "pin": "hardened steel", "bearing": "2RS rubber seals"}

STORE = json.loads((HERE / "bambu_store.json").read_text())


def num(x):
    x = round(x, 3)
    return int(x) if float(x).is_integer() else x


def inches(label):
    """'1-1/4' -> 31.75 (mm)."""
    total = 0.0
    for part in label.split("-"):
        a, _, b = part.partition("/")
        total += int(a) / int(b) if b else float(a)
    return total * 25.4


def mm_lengths(mms):
    return [{"mm": m, "label": f"{num(m)} mm"} for m in mms]


def rod_mass(d):
    return num(math.pi * (d / 2) ** 2 * STEEL)


def through(d, note):
    return {"type": "through", "d": num(d), "note": note}


def metric_screws():
    forms = {
        "shcs": ("socket head cap screw", "ISO 4762 / DIN 912", "SHCS", "socket"),
        "button": ("button head screw", "ISO 7380", "button head", "button"),
        "flat": ("flat head countersunk screw", "ISO 10642 / DIN 7991", "flat head", "flat"),
    }
    for size, s in METRIC.items():
        for form, (title, standard, short, head) in forms.items():
            if form == "flat":
                head_d, key = s["flat"]
                head_h = (head_d - s["d"]) / 2  # 90°: depth = (D - d) / 2
            else:
                head_d, head_h, key = s[form]
            features = {
                "clearance": through(s["clear"], "passes freely (ISO 273 medium + 0.1 for printing)"),
                "close": through(s["close"], "locates the part, little play"),
                "relief": {"type": "blind", "d": num(s["clear"]), "extra": 1.0,
                           "note": "a clearance hole that stops 1 mm past the tip: below an insert, or a part the screw only passes into"},
                "tap": {"type": "blind", "d": num(s["tap"]), "extra": 1.0, "min_engage": num(2 * s["d"]),
                        "note": "threads straight into PLA; fine for a few assemblies"},
            }
            if size in THREADED:
                features["thread"] = {"type": "thread", "d": s["d"], "pitch": s["pitch"], "extra": 1.0, "min_engage": num(1.5 * s["d"]),
                                      "note": "a modelled thread for this screw, cut with BOSL2; best from M5 up"}
            if form == "flat":
                features["countersink"] = {"type": "countersink", "d": num(s["clear"]), "head_d": num(head_d + 0.4), "angle": 90,
                                           "note": "head flush with the surface; anchor the screw at the surface"}
                default = ["countersink", "tap"]
            else:
                cb = s["cbore"] if form == "shcs" else head_d + 1.0
                features["counterbore"] = {"type": "counterbore", "d": num(s["clear"]), "head_d": num(cb),
                                           "note": "head sits below the surface; anchor the screw at the counterbore floor"}
                default = ["counterbore", "tap"]
            sid = size.lower().replace(".", "_")
            yield {
                "id": f"{sid}_{form}",
                "kind": "screw",
                "title": f"{size} {title}",
                "short": f"{size} {short}",
                "standard": standard,
                "size": size,
                "d": s["d"],
                "lengths": mm_lengths(LENGTHS[size]),
                "length_default": DEFAULT_LENGTH[size],
                "dims": {"head_d": num(head_d), "head_h": num(head_h), "core_d": s["core"], "pitch": s["pitch"], "key": key},
                "mass_g_per_mm": rod_mass(s["d"]),
                "buy": f"{size} x {{label}} {title}, {standard}, A2 stainless",
                "tool": {"name": f"{num(key)} mm hex key", "d": num(head_d + 1.0), "length": 80},
                "color": "#cbd5e1",
                "render": {"module": "screw", "params": {"d": s["d"], "core_d": s["core"], "head": head, "head_d": num(head_d),
                                                          "head_h": num(head_h), "key": key}},
                "features": features,
                "default_holes": default,
            }


def wood_screws():
    for gauge, w in WOOD.items():
        lengths = [{"mm": num(inches(l)), "label": f"{l} in"} for l in w["lengths"]]
        for form in ("flat", "pan"):
            if form == "flat":
                head_d = w["flat"]
                head_h = (head_d - w["d"]) / 2 / math.tan(math.radians(41))
                seat = {"countersink": {"type": "countersink", "d": num(w["clear"]), "head_d": num(head_d + 0.4), "angle": 82,
                                        "note": "head flush with the surface; anchor the screw at the surface"}}
                default = ["countersink", "pilot"]
                title = "flat head wood screw"
            else:
                head_d, head_h = w["pan"]
                seat = {"counterbore": {"type": "counterbore", "d": num(w["clear"]), "head_d": num(head_d + 1.0),
                                        "note": "head sits below the surface; anchor the screw at the counterbore floor"}}
                default = ["counterbore", "pilot"]
                title = "pan head wood screw"
            yield {
                "id": f"wood{gauge}_{form}",
                "kind": "wood_screw",
                "title": f"#{gauge} {title}",
                "short": f"#{gauge} {form} wood screw",
                "standard": "ASME B18.6.1",
                "size": f"#{gauge}",
                "d": w["d"],
                "lengths": lengths,
                "length_default": num(inches(w["default"])),
                "dims": {"head_d": num(head_d), "head_h": num(head_h), "core_d": w["core"], "pitch": num(25.4 / (14 if gauge == "6" else 12))},
                "mass_g_per_mm": rod_mass(w["d"]),
                "buy": f"#{gauge} x {{label}} {title}",
                "tool": {"name": "#2 Phillips screwdriver", "d": 7, "length": 100},
                "color": "#a8a29e",
                "render": {"module": "screw", "params": {"d": w["d"], "core_d": w["core"], "head": "flat" if form == "flat" else "pan",
                                                          "head_d": num(head_d), "head_h": num(head_h), "key": 0, "angle": 82, "point": True}},
                "features": {
                    "clearance": through(w["clear"], "passes freely"),
                    "relief": {"type": "blind", "d": num(w["clear"]), "extra": 1.0, "note": "a clearance hole that stops 1 mm past the tip"},
                    "pilot": {"type": "blind", "d": w["pilot"], "extra": 1.0, "min_engage": num(2.5 * w["d"]),
                              "note": "the screw cuts its own thread in PLA; into the user's wood it needs no hole"},
                    **seat,
                },
                "default_holes": default,
            }


def inserts():
    for size, (hole, length) in INSERTS.items():
        sid = size.lower().replace(".", "_")
        od = hole + 0.6
        yield {
            "id": f"{sid}_insert",
            "kind": "insert",
            "title": f"{size} heat-set insert",
            "short": f"{size} insert",
            "standard": "ruthex / CNC Kitchen",
            "size": size,
            "d": METRIC[size]["d"],
            "dims": {"hole_d": hole, "length": length, "od": num(od), "pitch": METRIC[size]["pitch"]},
            "mass_g": num(math.pi * ((od / 2) ** 2 - (METRIC[size]["d"] / 2) ** 2) * length * 8.5e-3),
            "buy": f"{size} heat-set insert, {num(length)} mm long, for a {hole:.1f} mm hole (check the bag)",
            "tool": {"name": "soldering iron with an insert tip", "d": 12, "length": 120},
            "install": "Soldering iron at about 220 °C for PLA; press it in square and flush, let it cool for a minute.",
            "color": "#c8a24a",
            "render": {"module": "insert", "params": {"length": length, "d": METRIC[size]["d"], "od": num(od), "core_d": METRIC[size]["core"]}},
            "features": {
                "insert": {"type": "insert", "d": hole, "depth": num(length + 1.0),
                           "note": "goes in from the top of the print with a soldering iron; 1 mm extra depth for melt; 1.6 mm wall around it"},
            },
            "default_holes": ["insert"],
        }


def nuts_and_washers():
    for size, ((s, m), (ts, tm), (wid, wod, wt)) in NUTS.items():
        sid = size.lower().replace(".", "_")
        yield {
            "id": f"{sid}_nut",
            "kind": "nut",
            "title": f"{size} hex nut",
            "short": f"{size} nut",
            "standard": "ISO 4032 / DIN 934",
            "size": size,
            "d": METRIC[size]["d"],
            "dims": {"s": s, "m": m, "pitch": METRIC[size]["pitch"], "core_d": METRIC[size]["core"]},
            "mass_g": num((3 * math.sqrt(3) / 2 * (s / math.sqrt(3)) ** 2 - math.pi * (METRIC[size]["d"] / 2) ** 2) * m * STEEL),
            "buy": f"{size} hex nut, ISO 4032 / DIN 934, A2 stainless",
            "tool": None,
            "install": "Drop it in its trap; pull it home by tightening the screw.",
            "color": "#cbd5e1",
            "render": {"module": "nut", "params": {"d": METRIC[size]["d"], "s": s, "m": m}},
            "features": {
                "trap": {"type": "trap", "s": ts, "h": tm, "note": "hex pocket open on the far side; the nut bears on its roof"},
                "slot": {"type": "slot", "s": ts, "h": tm, "note": "the nut slides in from the side (+X of the nut's frame)"},
            },
            "default_holes": ["trap"],
        }
        yield {
            "id": f"{sid}_washer",
            "kind": "washer",
            "title": f"{size} washer",
            "short": f"{size} washer",
            "standard": "ISO 7089 / DIN 125",
            "size": size,
            "d": METRIC[size]["d"],
            "dims": {"id": wid, "od": wod, "t": wt},
            "mass_g": num(math.pi * ((wod / 2) ** 2 - (wid / 2) ** 2) * wt * STEEL),
            "buy": f"{size} flat washer, ISO 7089 / DIN 125, A2 stainless",
            "tool": None,
            "color": "#cbd5e1",
            "render": {"module": "washer", "params": {"id": wid, "od": wod, "t": wt}},
            "features": {
                "pocket": {"type": "pocket", "d": num(wod + 0.4), "depth": 0, "note": "a seat for the washer, flush with its face"},
            },
            "default_holes": [],
        }


def magnets():
    for name, (d, t, pull) in MAGNETS.items():
        yield {
            "id": f"magnet_{name}",
            "kind": "magnet",
            "title": f"{d} x {t} mm disc magnet",
            "short": f"{d}x{t} magnet",
            "standard": "N35 neodymium, axially magnetized",
            "size": f"{d}x{t}",
            "d": d,
            "dims": {"d": d, "t": t, "cover": 0.6},
            "pull_n": pull,
            "mass_g": num(math.pi * (d / 2) ** 2 * t * NEO),
            "buy": f"{d} x {t} mm neodymium disc magnet, N35, axially magnetized",
            "tool": None,
            "install": "Mark the face that attracts its partner before you glue or press it; two that attract go in with opposite faces up.",
            "color": "#6b7280",
            "render": {"module": "magnet", "params": {"d": d, "t": t}},
            "features": {
                "glue": {"type": "pocket", "d": num(d + 0.2), "depth": num(t + 0.2), "note": "glued in with a drop of CA"},
                "press": {"type": "pocket", "d": num(d + 0.05), "depth": num(t + 0.1), "note": "pressed in; holds without glue in PLA"},
                "captive": {"type": "captive", "d": num(d + 0.3), "depth": num(t + 0.2),
                            "note": "sealed in by printing over it: place the magnet's face 0.6 mm below the surface; the export pauses the print above its pocket"},
            },
            "default_holes": ["glue"],
        }


def bearings():
    for name, (od, bore, w) in BEARINGS.items():
        yield {
            "id": f"bearing_{name}",
            "kind": "bearing",
            "title": f"{name} ball bearing",
            "short": f"{name} bearing",
            "standard": "ISO 15 deep groove ball bearing",
            "size": name,
            "d": od,
            "dims": {"od": od, "id": bore, "w": w},
            "mass_g": num(math.pi * ((od / 2) ** 2 - (bore / 2) ** 2) * w * STEEL * 0.6),
            "buy": f"{name}-2RS ball bearing, {bore} x {od} x {w} mm",
            "tool": None,
            "install": "Press it in square with a flat block, not by the inner ring.",
            "color": "#94a3b8",
            "render": {"module": "bearing", "params": {"od": od, "id": bore, "w": w}},
            "features": {
                "press": {"type": "pocket", "d": num(od + 0.1), "depth": 0, "note": "housing press fit; the bearing seats on the pocket floor"},
                "slip": {"type": "pocket", "d": num(od + 0.25), "depth": 0, "note": "slip fit: drops in, held by a shoulder or cap"},
            },
            "default_holes": ["press"],
        }


def pins():
    for d in (3, 4, 5, 6):
        yield {
            "id": f"dowel_{d}",
            "kind": "pin",
            "title": f"{d} mm dowel pin",
            "short": f"{d} mm dowel",
            "standard": "ISO 8734 hardened",
            "size": f"{d} mm",
            "d": d,
            "lengths": mm_lengths([l for l in DOWEL_LENGTHS if l >= 2 * d]),
            "length_default": 4 * d if 4 * d in DOWEL_LENGTHS else 16,
            "dims": {"d": d},
            "mass_g_per_mm": rod_mass(d),
            "buy": f"{d} x {{label}} dowel pin, ISO 8734, hardened steel",
            "tool": None,
            "install": "Press it in with a vise or a mallet; it seats halfway.",
            "color": "#cbd5e1",
            "render": {"module": "pin", "params": {"d": d}},
            "features": {
                "press": {"type": "bore", "d": num(d + 0.05), "extra": 0.5, "note": "press fit: the pin stays in this part"},
                "slip": {"type": "bore", "d": num(d + 0.25), "extra": 0.5, "note": "slip fit: the part slides or turns on the pin"},
            },
            "default_holes": ["press", "slip"],
        }
    yield {
        "id": "filament_pin",
        "kind": "pin",
        "title": "1.75 mm filament pin",
        "short": "filament pin",
        "standard": "a length of 1.75 mm filament",
        "size": "1.75 mm",
        "d": 1.75,
        "lengths": mm_lengths([10, 15, 20, 25, 30, 40, 50, 60]),
        "length_default": 20,
        "dims": {"d": 1.75},
        "mass_g_per_mm": num(math.pi * 0.875 ** 2 * 1.24e-3),
        "buy": "1.75 mm filament, cut to {label} (costs nothing)",
        "tool": None,
        "install": "Cut it square, push it through, and melt or bend the ends so it can't walk out.",
        "color": "#e5e7eb",
        "render": {"module": "pin", "params": {"d": 1.75}},
        "features": {
            "press": {"type": "bore", "d": 1.8, "extra": 0.5, "note": "tight: the pin stays put"},
            "free": {"type": "bore", "d": 2.0, "extra": 0.5, "note": "the part turns on the pin: a hinge"},
        },
        "default_holes": ["press", "free"],
    }


def springs():
    yield {
        "id": "spring_compression",
        "kind": "spring",
        "title": "compression spring",
        "short": "spring",
        "standard": "music wire, closed and ground ends",
        "size": None,
        "d": None,
        "params": {
            "od": {"default": 6, "description": "outside diameter, mm"},
            "wire": {"default": 0.6, "description": "wire diameter, mm"},
            "free_length": {"default": 15, "description": "length unloaded, mm"},
            "coils": {"default": 6, "description": "active coils"},
        },
        "dims": {},
        "mass_g": 0.5,
        "buy": "compression spring, {od} mm OD x {wire} mm wire x {free_length} mm free length, about {coils} active coils",
        "tool": None,
        "color": "#9ca3af",
        "render": {"module": "spring", "params": {}},
        "features": {
            "pocket": {"type": "pocket", "d": {"param": "od", "add": 0.6}, "depth": 0,
                       "note": "the spring's seat and guide bore; the spring stands on its floor"},
        },
        "default_holes": ["pocket"],
    }


def bambu_inserts():
    for size, (od, length, code) in BAMBU_INSERTS.items():
        sid = size.lower().replace(".", "_")
        hole = num(od - 0.6)
        yield {
            "id": f"{sid}_bambu_insert",
            "kind": "insert",
            "title": f"{size} Bambu heat-set insert",
            "short": f"{size} Bambu insert",
            "standard": "Bambu Lab Maker's Supply round threaded brass insert",
            "size": size,
            "d": METRIC[size]["d"],
            "dims": {"hole_d": hole, "length": length, "od": od, "pitch": METRIC[size]["pitch"]},
            "hole_tested": False,
            "mass_g": num(math.pi * ((od / 2) ** 2 - (METRIC[size]["d"] / 2) ** 2) * length * 8.5e-3),
            "buy": f"{size} heat-set insert, Bambu Lab {code}, {num(od)} mm OD x {num(length)} mm long",
            "tool": {"name": "soldering iron with an insert tip", "d": 12, "length": 120},
            "install": "Soldering iron at about 220 °C for PLA; press it in square and flush, let it cool for a minute.",
            "color": "#c8a24a",
            "render": {"module": "insert", "params": {"length": length, "d": METRIC[size]["d"], "od": od, "core_d": METRIC[size]["core"]}},
            "features": {
                "insert": {"type": "insert", "d": hole, "depth": num(length + 1.0),
                           "note": f"Bambu gives no hole size: {hole} mm (OD - 0.6) is untested, so print a test coupon first; 1 mm extra depth for melt"},
            },
            "default_holes": ["insert"],
        }


def bambu_source(item, code):
    """One Bambu Maker's Supply source: the store snapshot's pack, price and material, the product page
    with the variant preselected, and how well it matches the catalog item."""
    s = STORE["codes"][code]
    differs = []
    wanted = WANTED_MATERIAL.get(item["kind"])
    if item["kind"] == "bearing":
        differs.append("ZZ metal shields, not 2RS rubber seals")
    elif item["kind"] == "pin" and "stainless" in s["material"]:
        differs.append("stainless steel, not hardened steel")
    elif wanted and "stainless" not in s["material"]:
        differs.append(f"{s['material']}, not {wanted}")
    if item["kind"] == "washer":
        od = float(s["title"].split("x")[1])
        if abs(od - item["dims"]["od"]) > 0.05:
            differs.append(f"{num(od)} mm across, not {num(item['dims']['od'])}")
    out = {
        "vendor": "bambu",
        "code": code,
        "title": s["title"],
        "url": f"https://us.store.bambulab.com/products/{s['handle']}?id={s['variant']}",
        "pack": s["pack"],
        "price_usd": s["price_usd"],
        "material": s["material"],
        "fit": "close" if differs else "exact",
        "checked": STORE["checked"],
    }
    if differs:
        out["differs"] = "; ".join(differs)
    if not s["in_stock"]:
        out["in_stock"] = False
    return out


def mcmaster_source(pn, material):
    return {"vendor": "mcmaster", "code": pn, "url": f"https://www.mcmaster.com/{pn}/", "pack": None, "material": material, "fit": "exact", "checked": "2026-10-03"}


def add_sources(item):
    """Sets `sources` on each stock length (screws, dowels) or on the item."""
    table = BAMBU.get(item["id"], "")
    if item.get("lengths"):
        codes = dict(pair.split(":") for pair in table.split())
        for length in item["lengths"]:
            sources = [bambu_source(item, codes[str(length["mm"])])] if str(length["mm"]) in codes else []
            if (item["id"], length["mm"]) in MCMASTER:
                sources.append(mcmaster_source(*MCMASTER[item["id"], length["mm"]]))
            length["sources"] = sources
    else:
        sources = [bambu_source(item, table)] if table else []
        if (item["id"], None) in MCMASTER:
            sources.append(mcmaster_source(*MCMASTER[item["id"], None]))
        item["sources"] = sources
    return item


def main():
    items = [*metric_screws(), *wood_screws(), *inserts(), *bambu_inserts(), *nuts_and_washers(), *magnets(), *bearings(), *pins(), *springs()]
    items = [add_sources(i) for i in items]
    used = {code for v in BAMBU.values() for code in (c.split(":")[-1] for c in v.split())}
    assert used <= set(STORE["codes"]), sorted(used - set(STORE["codes"]))
    ids = [i["id"] for i in items]
    assert len(ids) == len(set(ids)), "duplicate ids"
    for i in items:
        for name in i["default_holes"]:
            assert name in i["features"], (i["id"], name)
    catalog = {"version": 1, "materials": MATERIALS, "practice": PRACTICE, "items": items}
    (HERE / "index.json").write_text(json.dumps(catalog, indent=1, ensure_ascii=False) + "\n")
    print(f"index.json: {len(items)} items")


if __name__ == "__main__":
    main()
