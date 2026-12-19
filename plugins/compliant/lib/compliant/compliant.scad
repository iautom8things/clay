// Compliant joints for Clay: snap pins, clip connectors, hooks, beads, grip fins,
// crush ribs, detents, ratchets, living hinges, flat springs and print-in-place hinges
// measured by Clay's flex checks (docs/COMPLIANCE.md). Legacy defaults can warn;
// use the checked examples in guide.md and confirm retention with a printed coupon.
include <cut_key.scad>
//
//   include <BOSL2/std.scad>          // only for the flat web hinge (living_hinge_mask)
//   include <BOSL2/hinges.scad>       // and the print-in-place hinge (knuckle_hinge)
//   include <compliant/compliant.scad>
//   include <.clay/clay.scad>
//
// Conventions:
// - A spec function returns the feature's numbers as [[key, value], ...]; the modules
//   that draw each half take it, so a pin and its hole can't drift apart. cp_get(P, key)
//   reads one number.
// - Host features take `at` and `rot` in the part's frame (never wrap them in translate:
//   the anchors they publish wouldn't move). `at` may be a list of points; the anchors
//   are then <name>_1, <name>_2, ...
// - Clearances come from the measured fit: clay_fit("slip") between a connector and its
//   hole; 0.3 mm or more frees anything that must bend.
// - Repeated geometry (fins, ribs, teeth, spring turns) is one polygon, extruded once.

// ---------- helpers ----------

function cp_get(P, key) =
  let (v = [for (kv = P) if (kv[0] == key) kv[1]])
  assert(len(v) == 1, str("compliant: the spec has no ", key))
  v[0];

function _cp_fit(kind, dflt) = let (v = clay_fit(kind)) is_num(v) ? v : dflt;
function _cp_pts(at) = is_num(at[0]) ? [at] : at;
function _cp_rot(rot, i) = is_num(rot) ? [0, 0, rot] : is_num(rot[0]) ? rot : rot[i];
function _cp_circle(r, n = 48, a0 = 0) = [for (i = [0 : n - 1]) let (a = a0 + 360 * i / n) r * [cos(a), sin(a)]];
function _cp_arc(c, r, a0, a1, n) = [for (i = [0 : n]) let (a = a0 + (a1 - a0) * i / n) c + r * [cos(a), sin(a)]];
// OpenSCAD's rotate(r) as a matrix: about X, then Y, then Z
function _cp_rm(r) =
  let (x = r[0], y = r[1], z = r[2])
  [[cos(z), -sin(z), 0], [sin(z), cos(z), 0], [0, 0, 1]] *
  [[cos(y), 0, sin(y)], [0, 1, 0], [-sin(y), 0, cos(y)]] *
  [[1, 0, 0], [0, cos(x), -sin(x)], [0, sin(x), cos(x)]];

// Anchors <name>_1, ... at `offset` in each placed frame (a hinge line, a spring's middle)
module _cp_anchors_at(at, rot, name, offset) {
  pts = _cp_pts(at);
  for (i = [0 : len(pts) - 1]) clay_anchor(str(name, "_", i + 1), pts[i] + _cp_rm(_cp_rot(rot, i)) * offset, _cp_rot(rot, i));
}

// Places the feature at each point of `at` and publishes <name>_1, <name>_2, ...
module _cp_place(at, rot, name) {
  pts = _cp_pts(at);
  for (i = [0 : len(pts) - 1]) {
    if (name != "") clay_anchor(str(name, "_", i + 1), pts[i], _cp_rot(rot, i));
    translate(pts[i]) rotate(_cp_rot(rot, i)) children();
  }
}

// ---------- double-ended snap pin (the default connector) ----------
// A pin along Z, split by a slot at each end into two prongs with a bulb that clicks
// past the neck of its hole. The middle 2 mm is solid, where it crosses the joint
// between the two parts. Print it lying on a flat (print.rotate [0, 90, 0]): the prongs
// then bend along the bed. Both ends are full snaps.

function cp_snap_pin(d = 5, depth = 11, bend = 0.3, ret = 45, fit, seat_clear = 0.1) =
  assert(d >= 3, "cp_snap_pin: d must be at least 3 mm")
  assert(depth >= 2 * d && depth >= 8, "cp_snap_pin: depth must be at least 2 d and 8 mm")
  assert(ret > 0 && ret < 90 && seat_clear >= 0, "cp_snap_pin: use a finite return angle and nonnegative seating clearance")
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit,
       h = max(0.9, 0.28 * d))
  [["kind", "snap_pin"], ["d", d], ["depth", depth], ["bend", bend], ["ret", ret], ["fit", f],
   ["lip", f + bend], ["slot", d - 2 * h], ["flat", 0.35 * d], ["length", 2 * depth], ["seat_clear", seat_clear]];

module _cp_pin_section(r, flat) intersection() {
  polygon(_cp_circle(r, 48));
  square([2 * flat, 4 * r + 2], center = true);
}

module _cp_pin_slice(z, dy, r, flat) translate([0, dy, z]) linear_extrude(0.01) _cp_pin_section(r, flat);

// One end along +Z from the middle: prongs either side of y = 0, bulbs shifted out by
// the lip so every point of a bulb catches the same amount behind the neck.
module _cp_pin_end(P) {
  r = cp_get(P, "d") / 2;
  L = cp_get(P, "depth");
  lip = cp_get(P, "lip");
  slot = cp_get(P, "slot");
  flat = cp_get(P, "flat");
  uc = L - 1.8 - lip / tan(cp_get(P, "ret"));
  difference() {
    union() {
      translate([0, 0, -0.01]) linear_extrude(uc + 0.02) _cp_pin_section(r, flat);
      for (sg = [-1, 1]) intersection() {
        hull() {
          _cp_pin_slice(uc, 0, r, flat);
          _cp_pin_slice(L - 1.8, sg * lip, r, flat);
          _cp_pin_slice(L - 1.2, sg * lip, r, flat);
          _cp_pin_slice(L - 0.01, 0, r - 0.3, flat);
        }
        translate([-2 * r, sg > 0 ? 0 : -4 * r, uc - 1]) cube([4 * r, 4 * r, L + 2]);
      }
    }
    // The slot, with a round root 1 mm from the middle
    hull() {
      translate([0, 0, 1 + slot / 2]) rotate([0, 90, 0]) cylinder(d = slot, h = 4 * r, center = true, $fn = 24);
      translate([0, 0, L + 1]) cube([4 * r, slot, 0.01], center = true);
    }
  }
}

module cp_snap_pin_part(P) {
  clay_anchor("seat");
  _cp_pin_end(P);
  mirror([0, 0, 1]) _cp_pin_end(P);
}

// One end's hole, +Z into the part from its face at z = 0: a chamfered mouth, a neck the
// bulb squeezes through, a ledge with seat_clear past the return face, and a chamber the
// bulb springs open in.
module _cp_pin_hole(P, mouth) {
  r = cp_get(P, "d") / 2;
  L = cp_get(P, "depth");
  f = cp_get(P, "fit");
  lip = cp_get(P, "lip");
  ret = cp_get(P, "ret");
  uc = L - 1.8 - lip / tan(ret);
  g = 1 / cos(180 / 48);
  neck = (r + f) * g;
  room = (r + lip + f) * g;
  un = uc + f / tan(ret) - cp_get(P, "seat_clear");
  rotate_extrude($fn = 48)
    polygon([[0, -0.01 - mouth], [neck + 0.5, -0.01 - mouth], [neck + 0.5, -0.01], [neck, 0.49],
             [neck, un], [room, un], [room, L + 0.4], [0, L + 0.4]]);
}

// Subtract from the host. Its anchors <name>_1, ... sit on the face with +Z into the hole:
// pin a snap pin there with at: "seat". `mouth` carries the hole out past z = 0 for a
// face that is curved there.
module cp_snap_pin_socket(P, at = [0, 0, 0], rot = [0, 0, 0], name = "pin", mouth = 0)
  _cp_place(at, rot, name) _cp_pin_hole(P, mouth);

// ---------- double-sided clip connector (Slant 3D's C clamp) ----------
// A flat bar with a split, barbed end each way along Z, the +Z end into its seat: the
// snap pin's ends on a flat clip, for parts too thin for a pin (from 2 x the clip's
// thickness). The prongs bend along X in the clip's plane: print it lying flat,
// print.rotate [90, 0, 0]. A slot in each part takes one end; the clip can't turn.

function cp_clip(depth = 11, thickness = 4, prong = 1.4, slot = 1.6, bend = 0.3, ret = 45, fit) =
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit)
  [["kind", "clip"], ["depth", depth], ["thickness", thickness], ["prong", prong], ["slot", slot],
   ["bend", bend], ["ret", ret], ["fit", f], ["lip", f + bend], ["width", 2 * prong + slot]];

// One end's outline in XZ, from (w/2, 0) round to (-w/2, 0)
function _cp_clip_end(P) =
  let (L = cp_get(P, "depth"), w = cp_get(P, "width") / 2, s = cp_get(P, "slot") / 2, lip = cp_get(P, "lip"),
       ret = cp_get(P, "ret"), uc = L - 1.8 - lip / tan(ret), zc = 1 + s,
       right = [[w, 0], [w, uc], [w + lip, uc + lip / tan(ret)], [w + lip, L - 1.2], [w - 0.3, L], [s, L]])
  concat(right, _cp_arc([0, zc], s, 0, -180, 12), [for (i = [len(right) - 1 : -1 : 0]) [-right[i][0], right[i][1]]]);

module cp_clip_connector(P) {
  clay_anchor("seat");
  e = _cp_clip_end(P);
  rotate([90, 0, 0]) linear_extrude(cp_get(P, "thickness"), center = true) polygon(concat(e, [for (p = e) -p]));
}

// Subtract from the host: a slot from the face at z = 0, +Z into the part, the clip's
// flat sides facing ±Y. Anchors <name>_1, ...: pin a clip there with at: "seat".
module cp_clip_slot(P, at = [0, 0, 0], rot = [0, 0, 0], name = "clip")
  _cp_place(at, rot, name) {
    L = cp_get(P, "depth");
    f = cp_get(P, "fit");
    lip = cp_get(P, "lip");
    ret = cp_get(P, "ret");
    neck = cp_get(P, "width") / 2 + f;
    room = cp_get(P, "width") / 2 + lip + f;
    un = L - 1.8 - lip / tan(ret) + f / tan(ret) - 0.1;
    half = [[neck + 0.5, -0.01], [neck, 0.49], [neck, un], [room, un], [room, L + 0.4]];
    rotate([90, 0, 0]) linear_extrude(cp_get(P, "thickness") + 2 * f, center = true)
      polygon(concat(half, [for (i = [len(half) - 1 : -1 : 0]) [-half[i][0], half[i][1]]]));
  }

// ---------- cantilever hook and its window ----------
// Frame (shared by the hook and its window when it is shut): the wall's inner face is
// x = 0, the wall is x > 0. The hook's beam rises from the part's surface at z = 0 along
// +Z, `fit` inside the wall; its barb reaches `bend` into the wall and drops into the
// window. The part moves +Z to go on. The hook bends in XZ: print the part so the hook's
// local +Y is up (on its side). A hook makes its part the flex body: keep it on a small
// part, or use the clip connector.

function cp_hook(length = 10, thickness = 1.2, width = 6, bend = 0.5, lead = 30, ret = 45, fit) =
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit)
  [["kind", "hook"], ["length", length], ["thickness", thickness], ["width", width], ["bend", bend],
   ["lead", lead], ["ret", ret], ["fit", f]];

// The hook's outline in XZ: root fillets, beam, barb with its return face and lead ramp
function _cp_hook_pts(P) =
  let (L = cp_get(P, "length"), h = cp_get(P, "thickness"), b = cp_get(P, "bend"), f = cp_get(P, "fit"),
       xo = -f, xi = -f - h, rf = 0.6 * h, rise = b + f,
       z1 = L + rise / tan(cp_get(P, "ret")), z2 = z1 + 0.5, z3 = z2 + rise / tan(cp_get(P, "lead")))
  concat([[xi - rf, -0.01], [xo + rf, -0.01]],
         _cp_arc([xo + rf, rf], rf, 270, 180, 6),
         [[xo, L], [b, z1], [b, z2], [xo, z3], [xo, z3 + 0.6], [xi, z3 + 0.6]],
         _cp_arc([xi - rf, rf], rf, 0, -90, 6));

function _cp_hook_tip(P) =
  let (b = cp_get(P, "bend"), f = cp_get(P, "fit"), rise = b + f)
  cp_get(P, "length") + rise / tan(cp_get(P, "ret")) + 0.5 + rise / tan(cp_get(P, "lead")) + 0.6;

module cp_hook(P, at = [0, 0, 0], rot = [0, 0, 0], name = "hook")
  _cp_place(at, rot, name)
    rotate([90, 0, 0]) linear_extrude(cp_get(P, "width"), center = true) polygon(_cp_hook_pts(P));

// Subtract from the wall: a window `through` deep from the inner face, where the barb
// rests with 0.1 mm of play behind its return face.
module cp_hook_window(P, at = [0, 0, 0], rot = [0, 0, 0], name = "window", through = 5)
  _cp_place(at, rot, name) {
    f = cp_get(P, "fit");
    zw = cp_get(P, "length") + f / tan(cp_get(P, "ret")) - 0.1;
    w = cp_get(P, "width") + 2 * f;
    translate([-0.01, -w / 2, zw]) cube([through + 0.02, w, _cp_hook_tip(P) + 0.5 - zw]);
    // a 45° relief on the rim, clear of the hook's root fillet
    c = 0.6 * cp_get(P, "thickness") + 0.15;
    rotate([90, 0, 0]) linear_extrude(w, center = true) polygon([[-0.01, -0.01], [c, -0.01], [-0.01, c]]);
  }

// ---------- annular bead and groove ----------
// A ring bead round a tube (axis Z) and the groove in a cap that clicks over it; the cap
// moves -Z to go on and its skirt stretches. Bead centre at z = 0; the cap's mouth sits
// `mouth` below it, close to the open end so the skirt can stretch. PLA rings are stiff:
// the push grows with wall² / d, so keep the cap's wall 1.3 mm at d 60 (about 30 N), and
// the strain with bend / d. Print the cap with its axis up (rings lie in the layers).

function cp_bead(d = 60, bend = 0.2, lead = 15, ret = 45, mouth = 2.5, inside = 6, fit) =
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit)
  [["kind", "bead"], ["d", d], ["bend", bend], ["lead", lead], ["ret", ret], ["mouth", mouth],
   ["inside", inside], ["fit", f]];

// The bead's (r, z) outline: return face below, flat, lead ramp above
function _cp_bead_pts(P, grow = 0) =
  let (r0 = cp_get(P, "d") / 2, f = cp_get(P, "fit"), rise = cp_get(P, "bend") + f,
       zb = -rise / tan(cp_get(P, "ret")), zt = 0.4 + rise / tan(cp_get(P, "lead")))
  [[r0 - 0.6, zb - grow], [r0 + grow, zb - grow], [r0 + rise + grow, 0], [r0 + rise + grow, 0.4],
   [r0 + grow, zt + grow], [r0 - 0.6, zt + grow]];

module cp_bead(P, at = [0, 0, 0], rot = [0, 0, 0], name = "bead")
  _cp_place(at, rot, name) rotate_extrude($fn = 128) polygon(_cp_bead_pts(P));

// Subtract from the cap: its bore (`fit` over the tube) from the mouth up `inside` past
// the bead, a chamfered mouth, and the groove the bead clicks into, 0.05 mm round it.
module cp_groove(P, at = [0, 0, 0], rot = [0, 0, 0], name = "groove")
  _cp_place(at, rot, name) {
    r = cp_get(P, "d") / 2 + cp_get(P, "fit");
    m = cp_get(P, "mouth");
    rotate_extrude($fn = 128) {
      polygon([[0, -m - 0.01], [r + 0.5, -m - 0.01], [r, -m + 0.49], [r, cp_get(P, "inside")], [0, cp_get(P, "inside")]]);
      polygon(_cp_bead_pts(P, 0.05));
    }
  }

// ---------- grip fins ----------
// Slant 3D's grip fins: a ring of thin fins round the mouth of a hole that bend aside as
// a plain rod goes in and hold it whatever the print's exact size. The fins are one
// polygon standing in a band at the hole's mouth, joined to the host only at their
// roots; past the band a `gap` frees them, and the hole closes back in at 45°, so the
// host prints with the mouth on the bed (fins first, then the 45° roof) and no support.
// The mouth is chamfered at 15° over the fin tips, so the rod starts and the push stays low. Subtract from the host: +Z into the hole
// from its mouth at z = 0. Print the host with the mouth down on the bed, so the fins
// bend in the layers.

function cp_grip_fins(d = 8, n = 6, squeeze = 0.24, fin_t = 1.0, fin_l = 8, angle = 75, height = 9, depth = 16, fit) =
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit)
  [["kind", "fins"], ["d", d], ["n", n], ["squeeze", squeeze], ["fin_t", fin_t], ["fin_l", fin_l],
   ["angle", angle], ["height", height], ["depth", depth], ["gap", 0.3], ["fit", f]];

// Where a ray from p along u meets the circle of radius r (the far root, s > 0)
function _cp_ray_circle(p, u, r) = let (b = p * u, c = p * p - r * r) -b + sqrt(b * b - c);
// Where the line through p along u meets the circle of radius r nearest p, or the
// line's point nearest the centre when it passes outside the circle
function _cp_line_circle(p, u, r) =
  let (b = p * u, c = p * p - r * r, q = b * b - c)
  q < 0 ? p - b * u
        : let (s1 = -b + sqrt(q), s2 = -b - sqrt(q)) p + (abs(s1) < abs(s2) ? s1 : s2) * u;

// The pocket round the rod with the fins left standing in it, as one polygon
function _cp_fin_pts(P) =
  let (n = cp_get(P, "n"), t = cp_get(P, "fin_t"), l = cp_get(P, "fin_l"), beta = cp_get(P, "angle"),
       rt = cp_get(P, "d") / 2 - cp_get(P, "squeeze"),
       // the fin's direction from tip to root, `beta` off the outward radial
       u = [cos(beta), sin(beta)], nv = [-sin(beta), cos(beta)],
       tip = [rt, 0],
       rp = norm(tip + l * u),
       // each side runs from the tip circle (so both tip corners bite `squeeze`, not a
       // sharp corner deeper) to the root circle
       sides = [for (sg = [1, -1]) let (p0 = tip + sg * nv * t / 2) [_cp_line_circle(p0, u, rt), p0 + _cp_ray_circle(p0, u, rp) * u]],
       a_hi = atan2(sides[0][1][1], sides[0][1][0]), a_lo = atan2(sides[1][1][1], sides[1][1][0]),
       gap = 360 / n - (a_hi - a_lo), m = max(2, ceil(gap / 4)))
  assert(gap > 4, "cp_grip_fins: the fins overlap; use fewer or thinner fins")
  [for (i = [0 : n - 1]) let (a = 360 * i / n, R = [[cos(a), -sin(a)], [sin(a), cos(a)]]) each concat(
     [R * sides[1][1], R * sides[1][0], R * sides[0][0], R * sides[0][1]],
     [for (k = [1 : m - 1]) let (b = a + a_hi + gap * k / m) rp * [cos(b), sin(b)]])];

function _cp_fin_root(P) =
  let (rt = cp_get(P, "d") / 2 - cp_get(P, "squeeze"), l = cp_get(P, "fin_l"), beta = cp_get(P, "angle"))
  norm([rt, 0] + l * [cos(beta), sin(beta)]);

module cp_grip_fins(P, at = [0, 0, 0], rot = [0, 0, 0], name = "fins")
  _cp_place(at, rot, name) {
    r = cp_get(P, "d") / 2;
    hf = cp_get(P, "height");
    rp = _cp_fin_root(P) + 0.01;
    rt = r - cp_get(P, "squeeze");
    // rounding the pocket's outer corners fillets each fin's root (0.6 of its thickness)
    translate([0, 0, -0.01]) linear_extrude(hf + 0.02)
      offset(r = 0.6 * cp_get(P, "fin_t")) offset(delta = -0.6 * cp_get(P, "fin_t")) polygon(_cp_fin_pts(P));
    // past the fins `gap` of free space over their whole length, then a 45° roof back
    // in to the bore, which prints over the fins without support
    translate([0, 0, hf - 0.01]) cylinder(r = rp + cp_get(P, "gap"), h = cp_get(P, "gap") + 0.01, $fn = 96);
    translate([0, 0, hf + cp_get(P, "gap") - 0.01])
      cylinder(r1 = rp + cp_get(P, "gap"), r2 = r + cp_get(P, "fit"), h = rp + cp_get(P, "gap") - r - cp_get(P, "fit") + 0.01, $fn = 96);
    translate([0, 0, hf]) cylinder(r = r + cp_get(P, "fit"), h = cp_get(P, "depth") - hf, $fn = 96);
    // a 15° lead over the fin tips keeps the push near 30 N
    translate([0, 0, -0.01]) cylinder(r1 = r + 0.6, r2 = rt - 0.2, h = (r + 0.8 - rt) / tan(15), $fn = 96);
  }

// ---------- crush ribs ----------
// Ribs round a hole that crush once as a rod is pressed in: a press fit that tolerates
// the print. One polygon. Subtract from the host: +Z into the hole from z = 0.

function cp_crush_ribs(d = 8, n = 6, squeeze = 0.25, rib_w = 1.2, depth = 12, fit) =
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit)
  [["kind", "crush_ribs"], ["d", d], ["n", n], ["squeeze", squeeze], ["rib_w", rib_w], ["depth", depth], ["fit", f]];

function _cp_rib_pts(P) =
  let (n = cp_get(P, "n"), rb = cp_get(P, "d") / 2 + cp_get(P, "fit"), rr = cp_get(P, "d") / 2 - cp_get(P, "squeeze"),
       hw = cp_get(P, "rib_w") / 2 / rb * 180 / PI, m = 8)
  [for (i = [0 : n - 1]) let (a = 360 * i / n) each concat(
     [rr * [cos(a), sin(a)]],
     [for (k = [0 : m]) let (b = a + hw + (360 / n - 2 * hw) * k / m) rb * [cos(b), sin(b)]])];

module cp_crush_ribs(P, at = [0, 0, 0], rot = [0, 0, 0], name = "ribs")
  _cp_place(at, rot, name) {
    r = cp_get(P, "d") / 2;
    rr = r - cp_get(P, "squeeze");
    translate([0, 0, -0.01]) linear_extrude(cp_get(P, "depth") + 0.01) polygon(_cp_rib_pts(P));
    translate([0, 0, -0.01]) cylinder(r1 = r + cp_get(P, "fit") + 0.5, r2 = rr - 0.1, h = r + cp_get(P, "fit") + 0.6 - rr, $fn = 96);
  }

// ---------- detent beam and dimples ----------
// A beam cut from the side of a slider by a slot with a round root, with a bump near
// its tip that clicks into dimples as the slider moves along +Y. Frame (shared when the
// bump sits in the first dimple): the track's face is x = 0, the track is x > 0; the
// slider's side runs `fit` off it at x = -fit and its front face is at y = length + 2;
// the beam runs from y = 0 to that face. Print with the local Z up (it bends in XY).
// Wrap the slider: cp_detent_beam(P) slider();

function cp_detent(length = 16, thickness = 1.4, height = 10, bend = 0.35, flank = 50, pitch = 5, fit) =
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit)
  [["kind", "detent"], ["length", length], ["thickness", thickness], ["height", height], ["bend", bend],
   ["flank", flank], ["pitch", pitch], ["fit", f], ["room", bend + 0.4]];

// The slot that frees a beam `h` thick behind the face x = -f, out through the front
// face at y = end, from a keyhole root at y = 0 whose radius is the beam's thickness
// (so the root isn't sharp)
module _cp_free_slot(f, h, room, end, height) {
  x0 = -f - h - room;
  translate([x0, h, -0.01]) cube([room, end - h + 1, height + 0.02]);
  translate([-f - 2 * h, h, -0.01]) cylinder(r = h, h = height + 0.02, $fn = 32);
}

module cp_detent_beam(P, at = [0, 0, 0], rot = [0, 0, 0], name = "detent") {
  L = cp_get(P, "length");
  f = cp_get(P, "fit");
  b = cp_get(P, "bend");
  run = (b + f) / tan(cp_get(P, "flank"));
  difference() {
    children();
    _cp_place(at, rot, "") _cp_free_slot(f, cp_get(P, "thickness"), cp_get(P, "room"), L + 2, cp_get(P, "height"));
  }
  _cp_place(at, rot, name)
    linear_extrude(cp_get(P, "height"))
      polygon([[-f - 0.3, L - 0.2 - run], [-f, L - 0.2 - run], [b, L - 0.2], [b, L + 0.2], [-f, L + 0.2 + run], [-f - 0.3, L + 0.2 + run]]);
}

// Subtract from the track: `n` dimples along +Y, the first where the bump sits.
module cp_dimples(P, n = 3, at = [0, 0, 0], rot = [0, 0, 0], name = "dimples")
  _cp_place(at, rot, name) {
    L = cp_get(P, "length");
    f = cp_get(P, "fit");
    b = cp_get(P, "bend");
    p = cp_get(P, "pitch");
    run = (b + f) / tan(cp_get(P, "flank"));
    pts = concat([[-0.5, L - p / 2]],
                 [for (k = [0 : n - 1]) each [[-0.01, L + k * p - 0.2 - f - run], [b + f, L + k * p - 0.2 - f],
                                              [b + f, L + k * p + 0.2 + f], [-0.01, L + k * p + 0.2 + f + run]]],
                 [[-0.5, L + (n - 0.5) * p]]);
    translate([0, 0, -0.01]) linear_extrude(cp_get(P, "height") + 0.02) polygon(pts);
  }

// ---------- ratchet rack and pawl ----------
// A sawtooth rack and a pawl that climbs its gentle flanks one way and locks on the
// square faces the other. Frame (shared when the pawl sits behind the first face): the
// teeth's tips are x = 0, the rack is x > 0; the pawl is cut from the side of its part
// (x = -fit, front face at y = length + pitch + 1), like the detent beam, and may move +Y
// only, one tooth per `pitch`. Print both with the local Z up.
// Wrap the part that carries the pawl: cp_pawl(P) slider();

function cp_ratchet(length = 16, thickness = 1.2, height = 8, tooth = 0.8, pitch = 2.5, n = 10, fit) =
  let (f = is_undef(fit) ? _cp_fit("slip", 0.2) : fit)
  assert(pitch >= 2 * tooth, "cp_ratchet: pitch must be at least twice the tooth")
  [["kind", "ratchet"], ["length", length], ["thickness", thickness], ["height", height], ["tooth", tooth],
   ["pitch", pitch], ["n", n], ["fit", f], ["room", tooth + 0.4]];

// The rack: `n` teeth, each rising gently along +Y to its tip and dropping square at
// y = length + k pitch.
module cp_ratchet_rack(P, at = [0, 0, 0], rot = [0, 0, 0], name = "rack", back = 3)
  _cp_place(at, rot, name) {
    L = cp_get(P, "length");
    t = cp_get(P, "tooth");
    p = cp_get(P, "pitch");
    n = cp_get(P, "n");
    pts = concat([[t + back, L - p], [t, L - p]],
                 [for (k = [0 : n - 1]) each [[0, L + k * p], [t, L + k * p + 0.01]]],
                 [[t + back, L + (n - 1) * p + 0.01]]);
    linear_extrude(cp_get(P, "height")) polygon(pts);
  }

// The pawl's tooth: a square face `fit` past the rack's first face and a back that
// follows the rack's slope `fit` off it.
module cp_pawl(P, at = [0, 0, 0], rot = [0, 0, 0], name = "pawl") {
  L = cp_get(P, "length");
  f = cp_get(P, "fit");
  t = cp_get(P, "tooth");
  p = cp_get(P, "pitch");
  top = t - f - t * f / p;
  difference() {
    children();
    _cp_place(at, rot, "") _cp_free_slot(f, cp_get(P, "thickness"), cp_get(P, "room"), L + p + 1, cp_get(P, "height"));
  }
  _cp_place(at, rot, name)
    linear_extrude(cp_get(P, "height")) polygon([[-f - 0.3, L + f], [top, L + f], [-f, L + p], [-f - 0.3, L + p]]);
}

// ---------- living hinge ----------
// "loop" (the default, PLA or PETG): Slant 3D's circular hinge, a C-shaped strip that
// spreads the bend over its whole length and springs back. Its axis is local Z: print
// with the local Z up, so the strip bends in the layers. The leaves meet at x = 0, their
// faces on y = 0 (the leaves are y < 0, `t` thick); the loop stands in +Y.
// "web" (PETG only): a thin flat web cut by BOSL2's living_hinge_mask in a plate lying in
// XY (bottom z = 0, `t` thick), the hinge line along X; print it flat. Needs BOSL2.
// Both are sized from `travel` (degrees) and `cycles` so the strain stays in the
// material's limit with 20 % to spare. Clay measures a web within 10 mm of the hinge
// line: a web up to 45° in PETG, a loop up to 30° in PLA. Fold further with the
// print-in-place hinge. Wrap the part: cp_living_hinge(P) leaves();

// Strain limit (Clay's flex check, COMPLIANCE 6.2) for a part folded `cycles` times
function _cp_hinge_limit(material, cycles) =
  let (m = material == "petg" ? [1800, 45, 0.021] : material == "abs" ? [2000, 40, 0.015] : [2750, 50, 0.012])
  min(m[2], 0.1 * m[1] / m[0] * pow(2e6 / cycles, 1 / 5.5));

function cp_living_hinge(travel = 30, style = "loop", material = "pla", cycles = 1000, t = 3, height = 8) =
  assert(style == "loop" || style == "web", "cp_living_hinge: style is loop or web")
  assert(style == "loop" || material == "petg", "cp_living_hinge: a flat web hinge needs PETG; use style loop")
  let (h = style == "web" ? 0.4 : 0.9,
       lim = 0.8 * _cp_hinge_limit(material, cycles),
       L = ceil(h * travel * PI / 180 / (2 * lim)),
       arc = 300,
       R = L / (arc * PI / 180))
  [["kind", "living_hinge"], ["style", style], ["travel", travel], ["material", material], ["cycles", cycles],
   ["h", h], ["web_l", L], ["R", R], ["arc", arc], ["t", t], ["height", height]];

// Its anchor <name>_1 is the joint's origin: on the hinge line, halfway up it. The hinge
// axis is the anchor's Z for a loop and its X for a web.
module cp_living_hinge(P, at = [0, 0, 0], rot = [0, 0, 0], name = "hinge") {
  h = cp_get(P, "h");
  R = cp_get(P, "R");
  a = (360 - cp_get(P, "arc")) / 2;
  yc = R * cos(a);
  xf = R * sin(a);
  if (cp_get(P, "style") == "web") {
    _cp_anchors_at(at, rot, name, [0, 0, h / 2]);
    difference() {
      children();
      _cp_place(at, rot, "")
        living_hinge_mask(l = 1000, thick = cp_get(P, "t"), foldangle = 180 - cp_get(P, "travel"),
                          hingegap = cp_get(P, "web_l"), $slop = 0);
    }
  } else {
    _cp_anchors_at(at, rot, name, [0, yc, cp_get(P, "height") / 2]);
    difference() {
      children();
      _cp_place(at, rot, "")
        translate([-xf + h, -cp_get(P, "t") - 0.01, -0.01]) cube([2 * (xf - h), cp_get(P, "t") + 0.02, cp_get(P, "height") + 0.02]);
    }
    _cp_place(at, rot, "") {
      n = 72;
      outer = [for (i = [0 : n]) let (b = -90 + a + (360 - 2 * a) * i / n) [0, yc] + (R + h / 2) * [cos(b), sin(b)]];
      inner = [for (i = [n : -1 : 0]) let (b = -90 + a + (360 - 2 * a) * i / n) [0, yc] + (R - h / 2) * [cos(b), sin(b)]];
      // the loop's feet carried down into the leaves
      linear_extrude(cp_get(P, "height"))
        polygon(concat([[outer[0][0], -0.6]], outer, [[outer[n][0], -0.6], [inner[0][0], -0.6]], inner, [[inner[n][0], -0.6]]));
    }
  }
}

// ---------- flat serpentine spring ----------
// A zig-zag spring printed flat (local Z up): runs along X joined by round turns, from a
// root pad at y < 0 (sink it in the part) to an end pad that pushes on the other part.
// It shortens along -Y. Runs are at least 1 mm (Slant 3D's floor).

function cp_flat_spring(width = 20, turns = 8, run = 1.0, gap = 1.5, height = 8, travel = 3) =
  assert(run >= 1, "cp_flat_spring: runs must be at least 1 mm")
  let (rho = (run + gap) / 2)
  [["kind", "spring"], ["width", width], ["turns", turns], ["run", run], ["gap", gap], ["height", height],
   ["travel", travel], ["rho", rho], ["free_len", 2 * rho * (turns + 1)]];

function _cp_spring_path(P) =
  let (w = cp_get(P, "width"), n = cp_get(P, "turns"), rho = cp_get(P, "rho"), xe = w / 2 - rho, m = 12)
  concat([[0, 0]],
         [for (k = [0 : n - 1]) let (y = rho + 2 * rho * k, s = k % 2 == 0 ? 1 : -1) each concat(
            [[k == 0 ? 0 : -s * xe, y], [s * xe, y]],
            [for (i = [1 : m - 1]) let (a = -90 + 180 * i / m) [s * xe + s * rho * cos(a), y + rho + rho * sin(a)]])],
         [let (y = rho + 2 * rho * n) [-(n % 2 == 0 ? 1 : -1) * xe, y], [0, rho + 2 * rho * n], [0, 2 * rho * (n + 1)]]);

// The path drawn `w` wide as one polygon: each vertex pushed out both ways along its
// mitred normal
function _cp_normal(d) = [-d[1], d[0]] / norm(d);
function _cp_side(path, w, sg) =
  let (n = len(path))
  [for (i = [0 : n - 1])
     let (n0 = _cp_normal(path[max(i, 1)] - path[max(i, 1) - 1]),
          n1 = _cp_normal(path[min(i, n - 2) + 1] - path[min(i, n - 2)]),
          m = (n0 + n1) / norm(n0 + n1))
     path[i] + sg * m * (w / 2) / (m * n1)];

// Its anchor <name>_1 is the spring's middle: the flexure joint's origin.
module cp_flat_spring(P, at = [0, 0, 0], rot = [0, 0, 0], name = "spring") {
  _cp_anchors_at(at, rot, name, [0, cp_get(P, "free_len") / 2, cp_get(P, "height") / 2]);
  _cp_place(at, rot, "") {
    path = _cp_spring_path(P);
    w = cp_get(P, "run");
    yl = cp_get(P, "free_len");
    linear_extrude(cp_get(P, "height")) union() {
      polygon(concat(_cp_side(path, w, 1), [for (q = [len(path) - 1 : -1 : 0]) _cp_side(path, w, -1)[q]]));
      translate([-3, -2]) square([6, 2.01]);
      translate([-3, yl - 0.01]) square([6, 2]);
    }
  }
}

// ---------- print-in-place hinge ----------
// BOSL2's knuckle_hinge(in_place = true) between two leaves, with the knuckle rules of
// the bosl2 guide: 0.4 mm between leaves, 0.3 mm between knuckles, knuckle 2x the leaf
// thickness, pin cones 2.5 mm under the knuckle. Each knuckle's 45° arm reaches over the
// gap to within 0.1 mm of the other leaf's top edge, close enough to fuse, so each leaf's
// inner top edge is chamfered `edge` mm clear of it. Draws both leaves; the hinge axis
// runs along Y. One part, two bodies: print it flat, leaves down. Needs include
// <BOSL2/hinges.scad>.

function cp_hinge_in_place(leaf = [30, 40], t = 3, segs = 7) =
  [["kind", "hinge_in_place"], ["leaf", leaf], ["t", t], ["segs", segs], ["leaf_gap", 0.4], ["seg_gap", 0.3], ["edge", 0.5]];

module _cp_knuckles(P, inner) {
  t = cp_get(P, "t");
  kd = 2 * t;
  knuckle_hinge(length = cp_get(P, "leaf")[1], segs = cp_get(P, "segs"), offset = kd / 2 + 1.2, inner = inner,
                in_place = true, knuckle_diam = kd, pin_diam = kd - 2.5, clearance = cp_get(P, "leaf_gap") / 2,
                gap = cp_get(P, "seg_gap"), seg_ratio = 1 / 3, round_bot = 0.5, $fa = 4, $fs = 0.4);
}

module cp_hinge_in_place(P, at = [0, 0, 0], rot = [0, 0, 0], name = "hinge")
  _cp_place(at, rot, name) {
    lw = cp_get(P, "leaf")[0];
    ll = cp_get(P, "leaf")[1];
    t = cp_get(P, "t");
    gap = cp_get(P, "leaf_gap");
    e = cp_get(P, "edge");
    for (sg = [-1, 1]) {
      // The leaf with its inner top edge (x = sg gap / 2, z = t) cut back at 45° where the
      // other leaf's knuckles pass, and kept under its own, so its arms stay supported.
      difference() {
        translate([sg * gap / 2, 0, 0])
          cuboid([lw, ll, t], rounding = min(3, t), edges = [[sg, -1, 0], [sg, 1, 0]], anchor = BOT + [-sg, 0, 0], $fa = 4, $fs = 0.4);
        difference() {
          translate([sg * gap / 2, 0, t]) rotate([90, 0, 0])
            linear_extrude(ll + 2, center = true) polygon([[-sg * 0.01, 0.01], [sg * e, 0.01], [-sg * 0.01, -e - 0.02]]);
          translate([sg * gap / 2, 0, t - e - 0.05]) zrot(sg * 90) _cp_knuckles(P, sg > 0);
        }
      }
      translate([sg * gap / 2, 0, t]) zrot(sg * 90) _cp_knuckles(P, sg > 0);
    }
  }
