// Lids that fit on any printer, in any colour: Slant 3D's compliant lids for Clay
// (docs/COMPLIANCE.md, "Compliant lids and plugs"). A spec, the lid, and the box's mouth.
//
//   include <compliant/lids.scad>     // brings compliant.scad with it
//   include <.clay/clay.scad>
//
// Frame (the lid's, shared with the box's mouth): z = 0 is the rim, the lid's plate is
// z in [-plate, 0] and its plug goes +Z into the box. The lid prints as modelled, plate on
// the bed (print.rotate [0, 0, 0]), so every spring, fin and shoe bends in the layer plane.
// The box's mouth is cut with cp_lid_opening(L, at = <rim centre>, rot = [180, 0, 0]),
// which publishes lid_1 there; pin the lid at "seat" on it. cp_lid_box draws a whole box.
//
// Everything that flexes stands `gap` (0.4 mm, two 0.2 mm layers; Slant's 0.3 to 0.5) clear
// of the plate and rooted at one end (or both, for the plug's panels and a solid shoe), and
// its underside rises at 45° across its thickness, so it prints without support.
//
// Styles (rounded rectangle unless noted):
//   "plug"    thin skirt panels freed from the plate, a drafted nub in the middle of each,
//             and corner reliefs in the box: Slant's press-fit plug done right
//   "star"    the skirt folded into a four-point star: eight arms rooted at the middle of
//             each side, their tips pressing the wall near the corners
//   "fins"    grip fins all round the outside of a thin skirt
//   "springs" side springs: two leaf springs per side on a sprue, with nubs
//   "shoes"   U spring shoes, one per side; split = true cuts each into two thumbs
//   "latch"   internal spring latches: a latch head on a long leaf spring, ~2 mm of travel,
//             clicking into a catch in the box wall (long sides)
// Round styles (d, default 50):
//   "bayonet" nub and slide: two lugs turn a quarter turn in L channels, and a detent beam
//             in the skirt clicks its bump over a nub in the wall
//   "thread"  a cap on a threaded neck, BOSL2 45° trapezoidal threads; needs
//             include <BOSL2/std.scad> and <BOSL2/threading.scad> first
// Options: loop = true adds lid loops (lid and box), shed = true the water-shedding drip
// skirt and gutter (rectangular styles), star_depth sets how far the star's V sits in.

include <compliant/compliant.scad>

// ---------- spec ----------

function _cp_or(v, d) = is_undef(v) ? d : v;

function cp_lid(style = "fins", size = [60, 40], r = 4, d, depth = 12, wall, plate = 2, gap = 0.4,
                squeeze, t, split = false, loop = false, shed = false, star_depth = 6, fit) =
  assert(len([for (s = ["plug", "star", "fins", "springs", "shoes", "latch", "bayonet", "thread"]) if (s == style) s]) == 1,
         "cp_lid: style is plug, star, fins, springs, shoes, latch, bayonet or thread")
  let (round = style == "bayonet" || style == "thread", dd = _cp_or(d, 50))
  assert(round || size[0] >= size[1], "cp_lid: give size as [long, short]")
  assert(!(round && shed), "cp_lid: the water-shedding lip is for the rectangular styles")
  let (c = is_undef(fit) ? _cp_fit("free", 0.4) : fit,
       // per style: squeeze, feature thickness, box wall
       q = _cp_or(squeeze, style == "plug" ? 0.35 : style == "star" ? 0.5 : style == "fins" ? 0.3
                         : style == "springs" ? 0.35 : style == "shoes" ? (split ? 0.4 : 0.28)
                         : style == "latch" ? 1.8 : 0.25),
       th = _cp_or(t, style == "fins" ? 0.9 : style == "plug" ? 1.3 : style == "star" ? 1.6
                    : style == "springs" ? 1.2 : style == "shoes" ? (split ? 1.4 : 0.9) : 1.6),
       // how tall the flexing features stand, from the plug's free end toward the plate
       bd = style == "fins" ? 7 : style == "shoes" ? (split ? 7.5 : 8.5) : depth - gap,
       w = _cp_or(wall, style == "latch" || style == "bayonet" ? 3.6 : 2.4))
  [["kind", "lid"], ["style", style], ["W", round ? dd : size[0]], ["D", round ? dd : size[1]], ["r", round ? dd / 2 : r],
   ["round", round], ["depth", depth], ["loop", loop], ["shed", shed],
   ["wall", w], ["plate", plate], ["gap", gap], ["clear", c], ["squeeze", q], ["t", th], ["split", split],
   ["skirt", 1.6], ["chamfer", 0.5], ["lead", 15], ["k", 1.1], ["band", bd],
   // fins
   ["fin_l", 12], ["fin_angle", 65], ["fin_pitch", 5],
   // star: how far the V of each side sits in from the wall
   ["inset", star_depth],
   // springs: each leaf's free length; shoes: the shoe's length
   ["spring_l", 13], ["shoe_l", 30],
   // latch: the beam's free length and the head
   ["latch_l", 24], ["head_l", 5], ["latch_ret", 45], ["latch_lead", 30],
   // bayonet: lugs, the turn that locks them, the channel's depth in the wall
   ["lugs", 2], ["turn", 90], ["lug_z", 9], ["channel", 1.6],
   // thread: 45° flanks (BOSL2 trapezoidal), so neither part needs support
   ["pitch", 4], ["thread_depth", 1.4], ["thread_l", 8], ["slop", _cp_fit("slop", 0.15)],
   // the water-shedding lip: the box's gutter and the lid's drip skirt
   ["gutter", 3.6], ["gutter_depth", 7], ["drip", 5]];

// ---------- helpers ----------

function _cp_lid_sides(L) =
  let (W = cp_get(L, "W"), D = cp_get(L, "D"), r = cp_get(L, "r"))
  // [rotation about Z, distance of the wall from the centre, half the straight part, long]
  [[0, D / 2, W / 2 - r, true], [180, D / 2, W / 2 - r, true], [-90, W / 2, D / 2 - r, false], [90, W / 2, D / 2 - r, false]];

// Children drawn once per side in the side's frame: x along the wall, +y out through it,
// the wall's inner face at y = 0. $a is half the straight part, $long whether it is a long side.
module _cp_on_sides(L, which = "all") {
  for (s = _cp_lid_sides(L))
    if (which == "all" || (which == "long") == s[3])
      rotate([0, 0, s[0]]) translate([0, s[1], 0]) { $a = s[2]; $long = s[3]; children(); }
}

module _cp_rr(W, D, r) offset(r = r, $fa = 3, $fs = 0.4) square([max(W - 2 * r, 0.01), max(D - 2 * r, 0.01)], center = true);

// The half-space above a plane that rises at slope k along the plan direction n from
// height z0 on the line n.p = n0: an underside at 45° or steeper prints without support.
module _cp_above(n, n0, z0, k, h = 200) {
  u = n / norm(n);
  multmatrix([[1, 0, 0, 0], [0, 1, 0, 0], [k * u[0], k * u[1], 1, z0 - k * n0], [0, 0, 0, 1]])
    translate([-300, -300, 0]) cube([600, 600, h]);
}

// A free feature: its plan (children) stood from z0 (default the gap) up to z1, its
// underside cut to the plane that starts at z0 on the line n.p = n0 and rises along n.
module _cp_free(L, n, n0, z1, z0) {
  g = _cp_or(z0, cp_get(L, "gap"));
  intersection() {
    translate([0, 0, g]) linear_extrude(z1 - g) children();
    _cp_above(n, n0, g, cp_get(L, "k"));
  }
}

// Round the concave corners of a plan (root fillets) by f
module _cp_fillet(f) offset(r = -f) offset(delta = f) children();

// A spring and its root: the spring's plan (children 0) filleted by f where it meets the
// root's plan (children 1), less a cut (children 2, a slit the fillet must not close),
// standing free from z0 to z1 with its underside rising along n from the line n.p = n0;
// the root stands on the plate from z = 0.
module _cp_sprung(L, n, n0, f, z0, z1) {
  _cp_free(L, n, n0, z1, z0) difference() {
    _cp_fillet(f) union() { children(0); children(1); }
    offset(delta = -0.01) children(1);
    if ($children > 2) children(2);
  }
  linear_extrude(z1) children(1);
}

// A low wide bump on a face y = y0 of the side frame, centred at x, reaching y = y1
module _cp_bump(x, y0, y1, w = 6) {
  h = y1 - y0;
  rb = (w * w / 4 + h * h) / (2 * h);
  intersection() {
    translate([x, y1 - rb]) circle(r = rb, $fn = 96);
    translate([x - w / 2 - 1, y0 - 0.01]) square([w + 2, h + 0.02]);
  }
}

// ---------- the lid ----------

// The whole lid in its own frame. Publishes `seat` at the rim plane's centre.
module cp_lid_part(L) {
  clay_anchor("seat");
  W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r");
  tp = cp_get(L, "plate"); ch = cp_get(L, "chamfer");
  o = _cp_lid_over(L);
  // the plate, flush with the box's outside, its first layer chamfered (it prints face down)
  hull() {
    translate([0, 0, -tp]) linear_extrude(0.01) _cp_rr(W + 2 * o - 2 * ch, D + 2 * o - 2 * ch, r + o - ch);
    translate([0, 0, -tp + ch]) linear_extrude(tp - ch) _cp_rr(W + 2 * o, D + 2 * o, r + o);
  }
  _cp_lid_plug(L);
  if (cp_get(L, "shed")) _cp_lid_drip(L);
  if (cp_get(L, "loop")) _cp_loop(L, [W / 2 + o, 0, -tp], tp);
}

// How far the plate reaches past the opening: over the wall, the threaded neck, or the gutter
function _cp_lid_over(L) =
  let (w = cp_get(L, "wall"))
  cp_get(L, "style") == "thread" ? w + cp_get(L, "thread_depth") + 0.5 + 2.4
  : cp_get(L, "shed") ? w + cp_get(L, "gutter") + 1.6 : w;

module _cp_lid_plug(L) {
  st = cp_get(L, "style");
  if (st == "plug") _cp_lid_style_plug(L);
  else if (st == "star") _cp_lid_style_star(L);
  else if (st == "fins") _cp_lid_style_fins(L);
  else if (st == "springs") _cp_lid_style_springs(L);
  else if (st == "shoes") _cp_lid_style_shoes(L);
  else if (st == "latch") _cp_lid_style_latch(L);
  else if (st == "bayonet") _cp_lid_style_bayonet(L);
  else if (st == "thread") _cp_lid_style_thread(L);
}

// A rigid skirt ring whose outer face sits `back` inside the wall
module _cp_lid_skirt(L, back, which = "all") {
  W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r"); ts = cp_get(L, "skirt");
  linear_extrude(cp_get(L, "depth"))
    difference() {
      _cp_rr(W - 2 * back, D - 2 * back, max(r - back, 0.5));
      _cp_rr(W - 2 * back - 2 * ts, D - 2 * back - 2 * ts, max(r - back - ts, 0.3));
    }
}

// plug: the skirt itself flexes. Its corners stand on the plate, filleted into a gusset;
// each straight panel is freed from the plate by the gap, so it springs like a beam held at
// both ends, and carries a low nub in its middle that presses the wall, ramped at `lead`
// toward the free end so the lid starts loose and wedges home. Slant: round every edge,
// chamfer the first layer, thin walls, reduced contact, corner reliefs in the box.
module _cp_lid_style_plug(L) {
  W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r"); c = cp_get(L, "clear");
  t = cp_get(L, "t"); hs = cp_get(L, "depth"); q = cp_get(L, "squeeze"); gs = 2.5;
  // corners, rooted on the plate
  linear_extrude(hs) difference() {
    _cp_rr(W - 2 * c, D - 2 * c, r - c);
    _cp_rr(W - 2 * c - 2 * t, D - 2 * c - 2 * t, max(r - c - t, 0.3));
    square([W - 2 * r, 2 * D], center = true);
    square([2 * W, D - 2 * r], center = true);
  }
  _cp_on_sides(L) {
    _cp_sprung(L, [0, 1], -c - t, t, cp_get(L, "gap"), hs) {
      translate([-$a - 0.01, -c - t]) square([2 * $a + 0.02, t]);
      for (sg = [-1, 1]) translate([sg > 0 ? $a : -$a - gs, -c - t - gs]) square([gs, gs + 0.01]);
    }
    // the nub, ramped at `lead` toward the free end: z <= hs - (y + c) / tan(lead)
    intersection() {
      _cp_free(L, [0, 1], -c - t, hs) _cp_bump(0, -c, q);
      mirror([0, 0, 1]) _cp_above([0, 1], -c, -hs, 1 / tan(cp_get(L, "lead")));
    }
  }
}

// star: the skirt folded into a four-point star. Each side's V stands on the plate at its
// middle, `inset` in from the wall; its two arms run out to the wall near the corners, the
// round end of each pressing it. A star whose points were closed would be a stiff truss, so
// each point is split: eight arms, each a spring of its own.
module _cp_lid_style_star(L) {
  t = cp_get(L, "t"); hs = cp_get(L, "depth"); q = cp_get(L, "squeeze"); dv = cp_get(L, "inset");
  rb = 3;
  _cp_on_sides(L) {
    p0 = [0, -dv];
    for (sg = [-1, 1]) {
      p1 = [sg * ($a - 1.5), q - t / 2];
      u = (p1 - p0) / norm(p1 - p0);
      n = [-u[1], u[0]] * sg;     // the arm's outward normal (+y side)
      _cp_sprung(L, n, n * p0 - t / 2, t, cp_get(L, "gap"), hs) {
        hull() { translate(p0) circle(d = t, $fn = 24); translate(p1) circle(d = t, $fn = 24); }
        translate(p0) circle(r = rb, $fn = 48);
      }
    }
  }
}

// fins: a thin skirt with grip fins all round its outside, leaning `fin_angle` off the
// wall's normal, the outer corner of each tip `squeeze` past the wall. The fins stand in
// the plug's deepest `band`, free of the plate, each one's underside rising at 45° across
// its thickness and its roots filleted; all the fins of a side are one polyhedron.
module _cp_lid_style_fins(L) {
  t = cp_get(L, "t"); hs = cp_get(L, "depth"); q = cp_get(L, "squeeze");
  l = cp_get(L, "fin_l"); b = cp_get(L, "fin_angle"); p = cp_get(L, "fin_pitch");
  back = _cp_fin_back(L);
  _cp_lid_skirt(L, back);
  _cp_on_sides(L) {
    nf = max(1, floor((2 * $a - l * sin(b) - t - 1) / p) + 1);
    x0 = -(nf - 1) * p / 2 - l * sin(b) / 2;
    // the fins stand in the deepest `band` of the plug, clear of the box's lead-in
    _cp_polyhedra([for (i = [0 : nf - 1]) _cp_lifted(_cp_fin_plan(L, [x0 + i * p, -back]), [cos(b), -sin(b)],
                                                    hs - cp_get(L, "band"), cp_get(L, "k"), hs)]);
  }
}

// Where the fins' skirt sits inside the wall, so each tip's outer corner reaches `squeeze` past it
function _cp_fin_back(L) =
  let (t = cp_get(L, "t"), l = cp_get(L, "fin_l"), b = cp_get(L, "fin_angle"))
  l * cos(b) + t / 2 * sin(b) - cp_get(L, "squeeze");

// One fin's plan (CCW): root sunk 0.6 into the skirt face y = rt.y, both root corners filleted
function _cp_fin_plan(L, rt) =
  let (t = cp_get(L, "t"), l = cp_get(L, "fin_l"), b = cp_get(L, "fin_angle"), rho = 0.6 * t,
       u = [sin(b), cos(b)], nv = [cos(b), -sin(b)],
       sa = t / 2 * tan(b),
       ca = rt + nv * t / 2 + sa * u,    // acute root corner (toward +x)
       cb = rt - nv * t / 2 - sa * u,    // obtuse root corner
       fa = _cp_corner_fillet(ca, [1, 0], u, rho),
       fb = _cp_corner_fillet(cb, u, [-1, 0], rho))
  concat([[fb[len(fb) - 1][0], rt[1] - 0.6], [fa[0][0], rt[1] - 0.6]], fa,
         [rt + nv * t / 2 + l * u, rt - nv * t / 2 + l * u], fb);

// A fillet of radius rho in the corner c between rays along a and then b (unit vectors),
// as points from the tangent on a to the tangent on b
function _cp_corner_fillet(c, a, b, rho, n = 8) =
  let (th = acos(a * b), d = rho / tan(th / 2), m = (a + b) / norm(a + b), o = c + m * rho / sin(th / 2),
       p0 = c + a * d - o, p1 = c + b * d - o,
       a0 = atan2(p0[1], p0[0]), a1 = atan2(p1[1], p1[0]),
       da = (a1 - a0 + 540) % 360 - 180)
  [for (i = [0 : n]) o + rho * [cos(a0 + da * i / n), sin(a0 + da * i / n)]];

// A prism over a CCW plan: its top at zt, its underside the plane that starts at height g
// at the plan's most inward point along n and rises at slope k along n. [points, faces]
function _cp_lifted(plan, n, g, k, zt) =
  let (m = len(plan), n0 = min([for (q = plan) q * n]))
  [concat([for (q = plan) [q[0], q[1], g + k * (q * n - n0)]], [for (q = plan) [q[0], q[1], zt]]),
   concat([[for (i = [0 : m - 1]) i]], [[for (i = [m - 1 : -1 : 0]) m + i]],
          [for (i = [0 : m - 1]) let (j = (i + 1) % m) [i, m + i, m + j, j]])];

// Disjoint prisms from _cp_lifted as one polyhedron
module _cp_polyhedra(list) {
  offs = [for (i = 0, o = 0; i < len(list); o = o + len(list[i][0]), i = i + 1) o];
  polyhedron(points = [for (v = list) each v[0]],
             faces = [for (i = [0 : len(list) - 1]) each [for (f = list[i][1]) [for (x = f) x + offs[i]]]],
             convexity = 4);
}

// springs: on each side a sprue from the skirt carries two leaf springs along the wall,
// each with a low nub near its tip that presses the wall.
module _cp_lid_style_springs(L) {
  t = cp_get(L, "t"); hs = cp_get(L, "depth"); q = cp_get(L, "squeeze"); ls = cp_get(L, "spring_l");
  ws = 3; face = -0.6; back = -face + t + 1.6;
  _cp_lid_skirt(L, back);
  _cp_on_sides(L) {
    _cp_sprung(L, [0, 1], face - t, t, hs - cp_get(L, "band"), hs) {
      union() {
        translate([-ws / 2 - ls, face - t]) square([2 * ls + ws, t]);
        for (sg = [-1, 1]) _cp_bump(sg * (ws / 2 + ls - 3), face, q, 5);
      }
      translate([-ws / 2, -back - 0.5]) square([ws, back + face - t + 0.5]);
    }
  }
}

// shoes: on each side a U: two legs standing on the plate and a shoe across their ends,
// `clear` off the wall, with a low pad that presses it. Solid, the shoe is a beam held at
// both ends with the pad in its middle; split, it is cut there into two thumbs, each with
// half the pad at its tip: softer, with more travel.
module _cp_lid_style_shoes(L) {
  t = cp_get(L, "t"); hs = cp_get(L, "depth"); q = cp_get(L, "squeeze"); b = cp_get(L, "shoe_l");
  c = cp_get(L, "clear"); split = cp_get(L, "split"); tl = 2.4; slit = 1.2; back = c + t + 1.6;
  _cp_lid_skirt(L, back);
  _cp_on_sides(L) {
    _cp_sprung(L, [0, 1], -c - t, t, hs - cp_get(L, "band"), hs) {
      union() {
        translate([-b / 2, -c - t]) square([b, t]);
        _cp_bump(0, -c, q, split ? 10 : 6);
      }
      for (sg = [-1, 1]) translate([sg * (b / 2 - tl / 2) - tl / 2, -back - 0.5]) square([tl, back - c - t + 0.5]);
      // split: the slit, and each half pad stopped short of it so the thumbs touch apart
      if (split) union() {
        translate([-slit / 2, -c - t - 0.01]) square([slit, t + c + q + 0.02]);
        translate([-slit / 2 - 0.5, -c]) square([slit + 1, q + 0.02]);
      }
    }
  }
}

// latch: on each long side a leaf spring rooted at one end on a post, carrying a latch head
// at its tip whose nose reaches `squeeze` (1.8 mm) past the wall into a catch cut in the
// box: Slant's internal spring latch, with almost 2 mm of travel. The head's entry face is
// a `latch_lead` ramp and its return face about 45°, so the lid pulls off. The short sides
// carry a plain skirt that locates the lid.
module _cp_lid_style_latch(L) {
  c = cp_get(L, "clear"); t = cp_get(L, "t"); hs = cp_get(L, "depth");
  ll = cp_get(L, "latch_l"); hl = cp_get(L, "head_l"); g = cp_get(L, "gap");
  W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r"); ts = cp_get(L, "skirt");
  // locating skirt on the short sides and round the corners
  linear_extrude(hs) difference() {
    _cp_rr(W - 2 * c, D - 2 * c, r - c);
    _cp_rr(W - 2 * c - 2 * ts, D - 2 * c - 2 * ts, max(r - c - ts, 0.3));
    square([W - 2 * r, 2 * D], center = true);
  }
  _cp_on_sides(L, "long") {
    x0 = -ll / 2 - 1;  // root
    y0 = -c - t;
    _cp_sprung(L, [0, 1], y0, t, g, hs) {
      translate([x0 - 0.01, y0]) square([ll + 0.01, t]);
      translate([x0 - 4, y0 - 2.5]) square([4, t + 2.5]);
    }
    // the head: nose past the wall, return face toward the plate, lead ramp toward the
    // free end
    translate([x0 + ll - hl, 0, 0]) rotate([90, 0, 90]) linear_extrude(hl) _cp_latch_head(L, y0);
  }
}

// The head's section in (y, z): from the beam's inner face out to the nose
function _cp_latch_head_pts(L, y0) =
  let (c = cp_get(L, "clear"), p = cp_get(L, "squeeze"), g = cp_get(L, "gap"), hs = cp_get(L, "depth"),
       ret = cp_get(L, "latch_ret"), lead = cp_get(L, "latch_lead"), k = cp_get(L, "k"),
       // underside rises at 45° (slope k) from the beam's inner face to the nose
       z_nose = g + k * (p - y0),
       z_top = hs - (p + c) / tan(lead))
  [[y0, g], [p, z_nose], [p, z_top], [-c, hs], [y0, hs]];

module _cp_latch_head(L, y0) polygon(_cp_latch_head_pts(L, y0));

// bayonet ("nub and slide"): lugs on the plug run down a slot in the wall, then a quarter
// turn carries them along a channel; both are pyramids in section (45° flanks, under 2 mm
// deep), so jar and lid print without support. Two detent beams cut in the plug's skirt
// carry a bump each that climbs a nub in the wall and drops past it: the lid clicks shut.
// At rest the lugs sit against the channel's end. Unlock by turning +Z (the lid's frame)
// by `turn`, then lift.
module _cp_lid_style_bayonet(L) {
  d = cp_get(L, "W"); c = cp_get(L, "clear"); t = cp_get(L, "skirt"); hs = cp_get(L, "depth");
  g = cp_get(L, "gap"); k = cp_get(L, "k"); n = cp_get(L, "lugs");
  ro = d / 2 - c; ri = ro - t;
  bs = _cp_bay_beam(L);   // [start, end] angles of the detent beam, its bump, its band
  difference() {
    linear_extrude(hs) difference() { circle(r = ro, $fn = 192); circle(r = ri, $fn = 192); }
    // free each detent beam: the slit at its tip, and the gap under it
    for (i = [0 : n - 1]) rotate([0, 0, 360 * i / n]) {
      rotate([0, 0, bs[1]]) rotate_extrude(angle = 3, $fn = 192) translate([ri - 0.1, -0.01]) square([t + 0.2, hs + 0.02]);
      rotate([0, 0, bs[0]]) rotate_extrude(angle = bs[1] - bs[0] + 0.01, $fn = 192)
        polygon([[ri - 0.1, -0.01], [ro + 0.1, -0.01], [ro + 0.1, g + k * (t + 0.1)], [ri - 0.1, g]]);
    }
  }
  for (i = [0 : n - 1]) rotate([0, 0, 360 * i / n]) {
    _cp_bay_lug(L);
    // the beam's root: a pad inside the skirt on the plate, and a round from it onto the
    // free beam, so the bend isn't at a sharp corner
    rotate([0, 0, bs[0] - 6]) rotate_extrude(angle = 6.01, $fn = 192) translate([ri - 2.4, 0]) square([2.41, hs]);
    rotate([0, 0, bs[0]]) translate([ri - 2.4, 0, g])
      linear_extrude(hs - g) difference() { square([2.41, 2.4]); translate([0, 2.4]) circle(r = 2.4, $fn = 48); }
    // the bump at the beam's tip, its underside on the beam's cone, only as tall as the
    // counterbore it rides in
    zt = _cp_bay_cb(L) - 0.5;
    rotate([0, 0, bs[1] - bs[2]]) intersection() {
      rotate_extrude(angle = bs[2], $fn = 192) polygon([[ri, g], [ro + bs[3], g + k * (t + bs[3])], [ro + bs[3], zt], [ri, zt]]);
      _cp_bay_bump_plan(L);
    }
  }
}

// [root angle, tip angle, the bump's angular width, its height past the skirt]
function _cp_bay_beam(L) = [15, 78, 6, cp_get(L, "clear") + cp_get(L, "squeeze")];

// How deep the counterbore the bumps ride in reaches: down to just above the channels
function _cp_bay_cb(L) = cp_get(L, "lug_z") - cp_get(L, "channel") - 0.3 - 1;

// The bump in plan: a ramp up at 40° from the tip, a short top, a ramp down (degrees about Z)
module _cp_bay_bump_plan(L) {
  d = cp_get(L, "W"); ro = d / 2 - cp_get(L, "clear"); b = _cp_bay_beam(L); w = b[2]; h = b[3];
  linear_extrude(cp_get(L, "depth") + 1, convexity = 4)
    polygon([[0, 0], for (a = [0 : 0.5 : w]) let (u = min(a, w - a) * PI / 180 * ro, rr = ro + min(h, u * tan(40)) + 0.01) rr * [cos(a), sin(a)]]);
}

// One lug at angle 0: the channel's section shrunk by 0.3 mm, carried into the skirt
module _cp_bay_lug(L) {
  d = cp_get(L, "W"); c = cp_get(L, "clear"); t = cp_get(L, "skirt"); cd = cp_get(L, "channel"); zl = cp_get(L, "lug_z");
  hc = cd + 0.3; rin = d / 2 - c - t + 0.6; rt = d / 2 + cd - 0.3;
  hl = function (r) hc - (r - d / 2) - 0.42;
  rotate_extrude(angle = _cp_lug_angle(L), $fn = 192)
    polygon([[rin, zl - hl(rin)], [rt, zl - hl(rt)], [rt, zl + hl(rt)], [rin, zl + hl(rin)]]);
}

function _cp_lug_angle(L) = 3.5 / (cp_get(L, "W") / 2) * 180 / PI;

// thread: a cap over the box's threaded neck (BOSL2 trapezoidal threads with 45° flanks, the
// cap's cut 4 slop wider), so the neck prints upright and the cap face down, both without
// support. Needs include <BOSL2/std.scad> and <BOSL2/threading.scad>.
module _cp_lid_style_thread(L) {
  dm = _cp_thread_d(L); tl = cp_get(L, "thread_l");
  difference() {
    translate([0, 0, -0.01]) cylinder(d = dm + 2 * 2.4, h = tl, $fn = 192);
    translate([0, 0, tl / 2 - 0.5]) _cp_thread(L, tl + 1.2, true);
  }
}

// The thread's major diameter: the neck's wall plus the thread's depth
function _cp_thread_d(L) = cp_get(L, "W") + 2 * cp_get(L, "wall") + 2 * cp_get(L, "thread_depth");

module _cp_thread(L, l, internal) {
  $slop = cp_get(L, "slop");
  trapezoidal_threaded_rod(d = _cp_thread_d(L), l = l, pitch = cp_get(L, "pitch"), thread_angle = 90,
                           thread_depth = cp_get(L, "thread_depth"), internal = internal, bevel = false, blunt_start = true,
                           $fa = 2, $fs = 0.5);
}

// A lid loop (Slant's "lid loops"): a ring in the layer plane at the edge of the face that
// lies on the bed (the lid's plate, the box's floor), so it prints as one continuous loop
// with no support; a cord through the lid's loop and the box's tethers the lid. `at` is the
// edge, z the face on the bed.
module _cp_loop(L, at, th) {
  translate(at) linear_extrude(th) _cp_loop_plan(5, 2.5, 6);
}

// The loop's plan: a ring `reach` out from the edge at x = 0, its neck sunk 2 mm into the part
module _cp_loop_plan(ro, ri, reach) difference() {
  union() { translate([reach, 0]) circle(r = ro, $fn = 64); translate([-2, -ro]) square([2.01 + reach, 2 * ro]); }
  translate([reach, 0]) circle(r = ri, $fn = 48);
}

// The lid's drip skirt for the water-shedding lip: a wall from the plate down into the
// middle of the box's gutter, clear of both its sides
module _cp_lid_drip(L) {
  W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r"); w = cp_get(L, "wall"); gw = cp_get(L, "gutter");
  o1 = w + gw / 2 - 0.6; o2 = w + gw / 2 + 0.6;
  linear_extrude(cp_get(L, "drip")) difference() {
    _cp_rr(W + 2 * o2, D + 2 * o2, r + o2);
    _cp_rr(W + 2 * o1, D + 2 * o1, r + o1);
  }
}

// ---------- the box's mouth ----------

// Subtract from the box: the opening (to `depth`, default the plug's depth plus 2 mm), a
// 15° lead-in round the mouth, and what the style needs in the wall: corner reliefs for the
// plug, the catches for the latch. +Z goes into the box from the rim at z = 0: place it at
// the rim's centre with rot = [180, 0, 0] (the box's +Z up). Publishes <name>_1 there.
module cp_lid_opening(L, at = [0, 0, 0], rot = [180, 0, 0], name = "lid", depth)
  _cp_place(at, rot, name) {
    W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r"); st = cp_get(L, "style");
    hs = cp_get(L, "depth"); dd = _cp_or(depth, hs + 2);
    e = (st == "latch" ? 0.4 : cp_get(L, "squeeze")) + 0.6;
    translate([0, 0, -0.01]) linear_extrude(dd + 0.01) _cp_rr(W, D, r);
    hull() {
      translate([0, 0, -0.01]) linear_extrude(0.01) _cp_rr(W + 2 * e, D + 2 * e, r + e);
      translate([0, 0, e / tan(cp_get(L, "lead"))]) linear_extrude(0.01) _cp_rr(W, D, r);
    }
    if (st == "plug")  // corner reliefs: a 1 mm scallop in each corner, so the lid's corners never touch
      for (sx = [-1, 1], sy = [-1, 1])
        translate([sx * (W / 2 - r + r * cos(45)), sy * (D / 2 - r + r * sin(45)), -0.01]) cylinder(r = 1, h = dd + 0.01, $fn = 24);
    if (st == "latch") _cp_on_sides(L, "long") _cp_latch_catch(L);
    if (st == "bayonet") _cp_bay_channels(L);
  }

// The bayonet's slots, channels and the counterbore the detent bumps ride in, with the nub
// each bump climbs past to lock
module _cp_bay_channels(L) {
  d = cp_get(L, "W"); cd = cp_get(L, "channel"); zl = cp_get(L, "lug_z"); n = cp_get(L, "lugs");
  tr = cp_get(L, "turn"); la = _cp_lug_angle(L); m = 3; hc = cd + 0.3;
  b = _cp_bay_beam(L); rb = d / 2 - cp_get(L, "clear") + b[3]; rcb = rb + 0.3;
  zb = _cp_bay_cb(L);   // the counterbore reaches down to here
  for (i = [0 : n - 1]) rotate([0, 0, 360 * i / n]) {
    // the channel the lug turns in (from its rest against the end), and the slot it enters by
    rotate([0, 0, -0.3]) rotate_extrude(angle = tr + la + m, $fn = 192)
      polygon([[d / 2 - 0.01, zl - hc - 0.01], [d / 2 + cd, zl - 0.3], [d / 2 + cd, zl + 0.3], [d / 2 - 0.01, zl + hc + 0.01]]);
    rotate([0, 0, tr - m / 2]) rotate_extrude(angle = la + m, $fn = 192)
      polygon([[d / 2 - 0.01, -0.01], [d / 2 + cd, -0.01], [d / 2 + cd, zl + 0.3], [d / 2 - 0.01, zl + hc + 0.01]]);
  }
  // the counterbore, less the nubs the bumps climb
  difference() {
    translate([0, 0, -0.01]) cylinder(r = rcb, h = zb + 0.01, $fn = 192);
    for (i = [0 : n - 1]) rotate([0, 0, 360 * i / n + b[1] + 0.6]) _cp_bay_nub(L, zb);
  }
}

// The wall's nub: from the counterbore in to the bore, ramped 40° each way, just past where
// the bump rests, so the bump climbs it going either way
module _cp_bay_nub(L, zb) {
  d = cp_get(L, "W"); rcb = d / 2 - cp_get(L, "clear") + _cp_bay_beam(L)[3] + 0.3; h = rcb - d / 2;
  run = h / tan(40); w = 2 * run + 0.6;
  linear_extrude(zb + 0.1, convexity = 4)
    polygon(concat([[d / 2 - 1, 0], [rcb + 0.5, 0]],
                   [for (a = [0 : 0.25 : w / rcb * 180 / PI]) let (u = a * PI / 180 * rcb, rr = rcb - min(h, min(u, w - u) * tan(40))) rr * [cos(a), sin(a)]],
                   [(rcb + 0.5) * [cos(w / rcb * 180 / PI), sin(w / rcb * 180 / PI)], (d / 2 - 1) * [cos(w / rcb * 180 / PI), sin(w / rcb * 180 / PI)]]));
}

// The catch the latch head clicks into: the head's nose and return face with 0.1 mm of
// play, opening at the lead ramp's top so the head springs out fully.
module _cp_latch_catch(L) {
  c = cp_get(L, "clear"); t = cp_get(L, "t"); p = cp_get(L, "squeeze"); g = cp_get(L, "gap");
  ll = cp_get(L, "latch_l"); hl = cp_get(L, "head_l"); hs = cp_get(L, "depth"); k = cp_get(L, "k");
  y0 = -c - t; x0 = -ll / 2 - 1;
  z_nose = g + k * (p - y0);
  pl = 0.1;
  translate([x0 + ll - hl - 0.3, 0, 0]) rotate([90, 0, 90]) linear_extrude(hl + 0.6)
    polygon([[-0.01, z_nose - pl - k * (p + pl + 0.01)], [p + pl, z_nose - pl], [p + pl, hs + 1], [-0.01, hs + 1]]);
}

// A whole box for the lid: walls `wall` thick (the spec's), rounded, its first layer
// chamfered, its floor `floor` thick, `height` tall, the mouth cut for the style.
module cp_lid_box(L, height = 30, floor = 2, name = "lid") {
  W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r"); w = cp_get(L, "wall"); ch = cp_get(L, "chamfer");
  thread = cp_get(L, "style") == "thread"; tl = cp_get(L, "thread_l");
  // a threaded jar's body stands proud of the thread, under a shoulder at the neck's foot
  wb = thread ? cp_get(L, "wall") + cp_get(L, "thread_depth") + 0.5 : w;
  hb = thread ? height - tl - 0.6 : height;
  difference() {
    union() {
      hull() {
        linear_extrude(0.01) _cp_rr(W + 2 * wb - 2 * ch, D + 2 * wb - 2 * ch, r + wb - ch);
        translate([0, 0, ch]) linear_extrude(hb - ch) _cp_rr(W + 2 * wb, D + 2 * wb, r + wb);
      }
      if (thread) translate([0, 0, height - tl / 2 - 0.3]) intersection() {
        _cp_thread(L, tl + 0.6, false);
        // the rod is centred: all of its lower half, its top turn chamfered into the rim
        union() {
          translate([0, 0, -tl]) cylinder(d = _cp_thread_d(L) + tl, h = tl + 0.01, $fn = 192);
          cylinder(d1 = _cp_thread_d(L) + tl, d2 = W + 2 * w, h = tl / 2 + 0.3, $fn = 192);
        }
      }
      if (cp_get(L, "shed")) _cp_box_gutter(L, height);
      if (cp_get(L, "loop")) _cp_loop(L, [W / 2 + wb, 0, 0], 2.4);
    }
    translate([0, 0, floor]) linear_extrude(height) _cp_rr(W, D, r);
    cp_lid_opening(L, at = [0, 0, height], rot = [180, 0, 0], name = name);
  }
}

// The water-shedding lip (Slant's "box that keeps out water without a seal"): a gutter round
// the outside of the wall below the rim, with an outer lip lower than the rim. Rain that runs
// off the lid drips from its drip skirt into the gutter, can't climb the wall to the rim, and
// drains out at notches in the lip at each corner. The gutter's floor sits on a 45° slope,
// so the box prints upright without support.
module _cp_box_gutter(L, height) {
  W = cp_get(L, "W"); D = cp_get(L, "D"); r = cp_get(L, "r"); w = cp_get(L, "wall");
  gw = cp_get(L, "gutter"); gd = cp_get(L, "gutter_depth"); lip = 1.6; o = w + gw + lip;
  zf = height - gd; zl = height - 1.5;
  difference() {
    union() {
      // the floor's 45° support and the lip
      hull() {
        translate([0, 0, zf - (gw + lip)]) linear_extrude(0.01) _cp_rr(W + 2 * w, D + 2 * w, r + w);
        translate([0, 0, zf]) linear_extrude(0.01) _cp_rr(W + 2 * o, D + 2 * o, r + o);
      }
      translate([0, 0, zf]) linear_extrude(zl - zf) _cp_rr(W + 2 * o, D + 2 * o, r + o);
    }
    // the gutter
    translate([0, 0, zf + 1.2]) linear_extrude(gd) _cp_rr(W + 2 * (w + gw), D + 2 * (w + gw), r + w + gw);
    // drain notches through the lip at the corners, down to the gutter's floor
    for (sx = [-1, 1], sy = [-1, 1])
      translate([sx * (W / 2 - r), sy * (D / 2 - r), zf + 1.2]) rotate([0, 0, atan2(sy, sx)])
        translate([r + w + gw / 2, -1.5, 0]) cube([gw / 2 + lip + 1, 3, gd]);
  }
}
