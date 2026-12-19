"""The tolerance coupon's OpenSCAD sources (docs/PLUGINS.md, plugin `tolerance`).

Each function returns one self-contained .scad file. Repeated features are one
polygon each: a plate's holes are paths of one polygon extruded once, the
labels one extrusion of their text. Every piece lies flat as it prints, and
sits at its place in a shared layout so the pieces don't overlap.
"""

GAPS = [0.0, 0.05, 0.10, 0.15, 0.20, 0.25, 0.30, 0.40]
HINGE_GAPS = [0.2, 0.3, 0.4]
THREAD_SLOPS = [0.10, 0.15, 0.20]
FONT = "Liberation Sans:style=Bold"


def label(gap: float) -> str:
    """How a clearance is written on the coupon: 0, .05, .10 ... .40."""
    return "0" if gap == 0 else f"{gap:.2f}".lstrip("0")


def _scad_list(values) -> str:
    return "[" + ", ".join(f'"{v}"' if isinstance(v, str) else f"{v:g}" for v in values) + "]"


COMMON = f"""
// One polygon: a rounded rectangle with round holes as extra paths.
function _circle(c, r, n = 96) = [for (k = [0 : n - 1]) c + r * [cos(360 * k / n), sin(360 * k / n)]];
function _rounded(size, r, n = 12) = [
  for (q = [[size[0] - r, size[1] - r, 0], [r, size[1] - r, 90], [r, r, 180], [size[0] - r, r, 270]])
    for (k = [0 : n]) [q[0] + r * cos(q[2] + 90 * k / n), q[1] + r * sin(q[2] + 90 * k / n)]
];
// A circle with a 45 degree point up (+Y), as Clay cuts horizontal holes.
function _teardrop(c, r, n = 96) = concat(
  [c + [0, r * sqrt(2)]],
  [for (k = [0 : n]) let (a = 135 + 270 * k / n) c + r * [cos(a), sin(a)]]
);
module _plate(outline, holes) {{
  starts = [for (i = [0 : len(holes)]) len(outline) + (i == 0 ? 0 : len([for (j = [0 : i - 1]) each holes[j]]))];
  polygon(
    points = concat(outline, [for (h = holes) each h]),
    paths = concat([[for (k = [0 : len(outline) - 1]) k]],
                   [for (i = [0 : len(holes) - 1]) [for (k = [0 : len(holes[i]) - 1]) starts[i] + k]]));
}}
module _labels(texts, xs, y, size) {{
  for (i = [0 : len(texts) - 1])
    translate([xs[i], y]) text(texts[i], size = size, halign = "center", valign = "center", font = "{FONT}");
}}
"""


def holes_scad(nominal: float, tag: str) -> str:
    return f"""// Tolerance coupon, holes: round {nominal:g} mm holes at per-side clearances, upright
// in the plate and lying down (as teardrops, the way Clay cuts horizontal holes)
// through the wall behind it. The label under each pair is its clearance per side
// in mm. Push tolerance_pegs into each; the plugin's guide says how to read it.
nominal = {nominal:g}; // [3:0.5:12]
gaps = {_scad_list(GAPS)};
labels = {_scad_list([label(g) for g in GAPS])};
tag = "{tag}";
plate_h = 4; // [3:0.5:10]
wall_t = 4; // [3:0.5:10]
deboss = 0.6;
{COMMON}
n = len(gaps);
pitch = nominal + 2 * max(gaps) + 3;
len_x = n * pitch + 2;
hole_y = 2.5 + nominal / 2 + max(gaps);
label_y = hole_y + nominal / 2 + max(gaps) + 2.6;
wall_y = label_y + 2.6;
depth = wall_y + wall_t;
hole_z = plate_h + nominal / 2 + max(gaps) + 0.8;
wall_h = hole_z + (nominal / 2 + max(gaps)) * sqrt(2) + 1.6;
xs = [for (i = [0 : n - 1]) 1 + pitch * (i + 0.5)];

module holes_plate() {{
  // The plate runs into the wall, so only the wall makes the back face.
  outline = _rounded([len_x, wall_y + wall_t / 2], 2);
  difference() {{
    union() {{
      linear_extrude(plate_h) _plate(outline, [for (i = [0 : n - 1]) _circle([xs[i], hole_y], nominal / 2 + gaps[i])]);
      // The wall, drawn in XZ and stood up along Y.
      translate([0, wall_y + wall_t, 0]) rotate([90, 0, 0]) linear_extrude(wall_t)
        _plate([[0, 0], [len_x, 0], [len_x, wall_h], [0, wall_h]],
               [for (i = [0 : n - 1]) _teardrop([xs[i], hole_z], nominal / 2 + gaps[i])]);
    }}
    translate([0, 0, plate_h - deboss]) linear_extrude(deboss + 0.01) _labels(labels, xs, label_y, 3);
    translate([0, 0, wall_h - deboss]) linear_extrude(deboss + 0.01) _labels([tag], [len_x / 2], wall_y + wall_t / 2, 2.6);
  }}
}}

holes_plate();
"""


def pegs_scad(nominal: float, tag: str, y: float) -> str:
    return f"""// Tolerance coupon, peg: a {nominal:g} mm peg on a handle. Push it into each hole of
// tolerance_holes, upright and through the wall; the plugin's guide says how to read it.
nominal = {nominal:g}; // [3:0.5:12]
peg_h = 8; // [5:20]
chamfer = 0.5;
tag = "{nominal:.2f}";
{COMMON}
module peg() {{
  // One profile, turned once: the peg with a chamfered tip.
  r = nominal / 2;
  rotate_extrude($fn = 128) polygon([[0, 0], [r, 0], [r, peg_h - chamfer], [r - chamfer, peg_h], [0, peg_h]]);
}}

translate([0, {y:g}, 0]) {{
  difference() {{
    linear_extrude(2.4) _plate(_rounded([30, nominal + 6], 3), []);
    translate([0, 0, 2.4 - 0.6]) linear_extrude(0.61) _labels([tag], [20], (nominal + 6) / 2, 3.2);
  }}
  translate([nominal / 2 + 3, (nominal + 6) / 2, 2.39]) peg();
}}
"""


def hinges_scad(tag: str, x: float, y: float) -> str:
    return f"""// Tolerance coupon, hinges: three print-in-place hinges with their gaps, per side in
// mm, on the left leaf. Break each loose and turn it; the tightest that turns freely
// is the free fit. Each knuckle pin is a 45 degree cone and each knuckle sits on a flat,
// so it prints without support.
gaps = {_scad_list(HINGE_GAPS)};
labels = {_scad_list([f"{g:.1f}" for g in HINGE_GAPS])};
tag = "{tag}";
R = 3.5;     // knuckle radius
zc = R * cos(45); // axis height: the knuckles are cut flat on the bed where their sides reach 45 degrees
rc = 2.2;    // cone radius at its base
k1 = 5;      // outer knuckles
k2 = 8;      // middle knuckle
leaf = 7;    // leaf width beyond the knuckle
t = 2;       // leaf thickness
pitch = 22;
{COMMON}
// Profiles in (r, x) for a rotate_extrude about the hinge axis.
function outer(g) = [[0, 0], [R, 0], [R, k1], [rc, k1], [0, k1 + rc]];
function outer2(g) = let (x0 = k1 + g + k2 + g) [[0, x0 - rc], [rc, x0], [R, x0], [R, x0 + k1], [0, x0 + k1]];
// The middle knuckle's cone sockets are the cones grown by g along their 45 degree normal.
function middle(g) = let (x0 = k1 + g, x1 = x0 + k2, c = rc + g * sqrt(2), d0 = c - g)
  [[d0, x0], [R, x0], [R, x1], [d0, x1], [0, x1 + g - c], [0, k1 + c]];

module knuckles(profile) {{
  // The profile turned about Z, then laid along X at the knuckle's height.
  translate([0, 0, zc]) rotate([0, 90, 0]) rotate_extrude($fn = 96) polygon(profile);
}}

module hinge(g, text) {{
  len_x = k1 + g + k2 + g + k1;
  intersection() {{
  translate([-1, -50, 0]) cube([len_x + 2, 100, 50]);
  difference() {{
    union() {{
      // Leaf A: the outer knuckles, with a notch where the middle one turns.
      knuckles(outer(g));
      knuckles(outer2(g));
      linear_extrude(t) polygon([[0, -R - leaf], [len_x, -R - leaf], [len_x, 0], [len_x - k1, 0],
                                 [len_x - k1, -R - g], [k1, -R - g], [k1, 0], [0, 0]]);
      // Leaf B: the middle knuckle, its tab, and the leaf clear of the outer knuckles.
      knuckles(middle(g));
      // The tab meets the knuckle's outside only, clear of the cone sockets inside it.
      ya = sqrt(R * R - (zc - t) * (zc - t)) - 0.6;
      linear_extrude(t) polygon([[0, R + g], [k1 + g, R + g], [k1 + g, ya], [k1 + g + k2, ya],
                                 [k1 + g + k2, R + g], [len_x, R + g], [len_x, R + leaf], [0, R + leaf]]);
    }}
    translate([0, 0, t - 0.6]) linear_extrude(0.61) _labels([text], [len_x / 2], -R - leaf / 2, 3);
  }}
  }}
}}

translate([{x:g}, {y:g}, 0]) for (i = [0 : len(gaps) - 1])
  translate([i * pitch, 0, 0]) hinge(gaps[i], labels[i]);
"""


def thread_scad(tag: str, y: float) -> str:
    return f"""// Tolerance coupon, threads: three M8 x 1.25 tapped holes at BOSL2 $slop 0.10, 0.15
// and 0.20 (labelled). Screw tolerance_bolt into each; the tightest that turns by hand
// is the slop. BOSL2 widens an internal thread by 4 * $slop.
include <BOSL2/std.scad>
include <BOSL2/threading.scad>
slops = {_scad_list(THREAD_SLOPS)};
labels = {_scad_list([label(s) for s in THREAD_SLOPS])};
tag = "{tag}";
plate_h = 6;
pitch = 16;
{COMMON}
xs = [for (i = [0 : len(slops) - 1]) 9 + pitch * i];

translate([0, {y:g}, 0]) difference() {{
  linear_extrude(plate_h) _plate(_rounded([pitch * len(slops) + 2, 20], 2), []);
  // Three threads, each a single mesh: the "few holes" case.
  for (i = [0 : len(slops) - 1])
    translate([xs[i], 8, -0.01])
      threaded_rod(d = 8, l = plate_h + 0.02, pitch = 1.25, internal = true, bevel = true,
                   $slop = slops[i], $fn = 48, anchor = BOTTOM);
  translate([0, 0, plate_h - 0.6]) linear_extrude(0.61) _labels(labels, xs, 16.8, 3);
}}
"""


def bolt_scad(x: float, y: float) -> str:
    return f"""// Tolerance coupon, bolt: an M8 x 1.25 bolt, 10 mm of thread on a hex head, to try
// in tolerance_thread's three holes. It prints head down.
include <BOSL2/std.scad>
include <BOSL2/threading.scad>
head_s = 13;
head_h = 4;

translate([{x:g}, {y:g}, 0]) {{
  cylinder(d = head_s / cos(30), h = head_h, $fn = 6);
  translate([0, 0, head_h - 0.01])
    threaded_rod(d = 8, l = 10, pitch = 1.25, bevel = true, $fn = 48, anchor = BOTTOM);
}}
"""
