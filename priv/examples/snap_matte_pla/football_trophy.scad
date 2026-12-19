// Football trophy, Lombardi style, sized for a Bambu A1 mini (180 mm cube).
// One file draws every piece; each scene object picks one with -D part="...".
// All dimensions in mm, drawn at full size, then scaled by trophy_size. The plaque
// artwork's height and the glue gaps stay true to size at any scale.
include <compliant/compliant.scad>
include <.clay/clay.scad>

/* [Size] */
// Overall size, percent of the full design (100 % is about 250 mm tall)
trophy_size = 50; // [25:5:100]

/* [Stand] */
// Stand height, to the tops of its corners
stand_h = 170; // [80:1:178]
// Width of each face at the bottom
stand_bottom = 100; // [60:1:140]
// Width of each face at the top
stand_top = 50; // [24:1:80]
// How far each face curves in, as a share of its width
concave = 0.07; // [0:0.005:0.12]
// Flat across each corner at the bottom
corner_flat = 4; // [0:0.5:10]
// Height of the foot
lip_h = 0; // [0:0.5:15]
// How far the foot sticks out
lip_out = 0; // [0:0.5:8]

/* [Football] */
// Football length, tip to tip
ball_len = 135; // [60:1:176]
// Football width as a share of its length
ball_ratio = 0.6; // [0.45:0.01:0.75]
// Fuller sides (lower) or pointier tips (higher)
ball_point = 0.9; // [0.5:0.05:1.2]
// Lean back from upright, degrees: the Lombardi's ball lies well back, laces up
lean = 55; // [0:1:75]
// How deep the football's belly sits in the stand's cradle
sink = 12; // [0:0.5:30]
// Laces length as a share of the ball
lace_frac = 0.42; // [0.25:0.01:0.6]
// Lace height
lace_h = 1.6; // [0.6:0.1:3]
// Number of lace stitches
lace_bars = 8; // [4:1:12]

/* [Snap pins] */
// Small printed snap pins join the football halves and hold the football on the
// stand, so a broken pin is the only piece to reprint. Sizes are as printed, mm.
// Pin diameter
snap_d = 5; // [3:0.5:7]
// How deep each end of a pin goes into its part
snap_depth = 13; // [10:0.5:16]

/* [Plaque] */
// Plaque bottom, height above the table
plaque_z = 14; // [6:1:60]
// Plaque length up the face
plaque_len = 100; // [50:1:150]
// Gap from the plaque to each corner of the stand
plaque_margin = 10.5; // [4:0.5:20]
// Plaque thickness, at full size
plaque_t = 3; // [2:0.2:6]
// Height of the raised colour artwork
art_h = 0.8; // [0.4:0.2:1.6]

/* [Plaque text] */
// Big word under the shield
title = "CHAMPION";
// League name
league = "FANTASY LEAGUE";
// Second line of the league name (leave empty for one line)
league2 = "";
// Season
season = "2026";
// Letters on the shield
shield_text = "FFL";
// Title letter size
title_size = 9; // [4:0.5:16]
// League name letter size
league_size = 4; // [3:0.5:10]
// Season letter size
season_size = 8; // [4:0.5:14]
// Shield letter size
shield_text_size = 8; // [4:0.5:14]
// Thickens thin letters so they print, mm per side at the printed size
text_bold = 0.1; // [0:0.05:0.3]

/* [Hidden] */
part = "stand";
$fn = 96;
k = trophy_size / 100;
// Sizes that stay true at any scale, in full-design units
art_hk = art_h / k;
bold = text_bold / k;
// White border round the plaque, never under 0.8 mm printed
border_w = max(1.2, 0.8 / k);
title_font = "Impact";
league_font = "Copperplate:style=Bold";
shield_h = 38;
shield_w = 32;
shield_ring = 1.6;
plaque_clear = 0.2 / k;
// Gap between the football and the cradle it sits in, for glue
ball_clear = 0.25 / k;
// Where the pins sit on the face between the halves: [x, z] in the top half's frame
// (full-design mm, clear of the stand pin's hole)
snap_pts = [[32, 0], [-32, 0]];
snap_bend = 0.5;
snap_return = 75;
snap_seat_clear = 0.4;
P = cp_snap_pin(d = snap_d, depth = snap_depth, bend = snap_bend,
                ret = snap_return, seat_clear = snap_seat_clear);
// The stand pin enters sloped surfaces: its holes carry on this far past them, as printed mm
snap_mouth = 5;

// ---------- stand geometry ----------
function s_at(z) = stand_bottom + (stand_top - stand_bottom) * z / stand_h;
// Distance from the axis to the middle of the front face (it curves in)
function face_y(z) = -s_at(z) * (1 / (2 * sqrt(3)) - concave);
face_lean = atan((face_y(stand_h) - face_y(0)) / stand_h);

// Three concave sides, one facing the front (-Y), corners cut flat
function section_pts(s, n = 30) = let(
  rc = s / sqrt(3),
  c = concave * s,
  t0 = corner_flat / stand_bottom,
  cs = [for (a = [330, 90, 210]) rc * [cos(a), sin(a)]]
) [for (k = [0 : 2]) let(p0 = cs[k], p1 = cs[(k + 1) % 3], mid = (p0 + p1) / 2, nin = -mid / norm(mid))
     for (i = [0 : n]) let(t = t0 + (1 - 2 * t0) * i / n) p0 + (p1 - p0) * t + nin * c * 4 * t * (1 - t)];

module section(s) polygon(section_pts(s));

// ---------- football geometry ----------
ball_a = ball_len / 2;
ball_r = ball_len * ball_ratio / 2;
function ball_r0(x) = ball_r * pow(max(0, 1 - pow(x / ball_a, 2)), ball_point);

// Ball frame: long axis on X, the cut between the halves on z = 0, laces on the +y edge.
// On the stand it leans back with the laces to the front and the halves left and right.
ball_rot = [90, lean - 90, 90];
// Lowest point of the ball below its centre, and the depth of its underside straight below the centre
ball_low = -min([for (i = [0 : 400]) let(x = -ball_a + 2 * ball_a * i / 400) cos(lean) * x - sin(lean) * ball_r0(x)]);
ball_under = max([for (i = [0 : 600]) let(t = ball_a * i / 600) if (sin(lean) * t <= ball_r0(-cos(lean) * t)) t]);
// Centred over the stand, its belly `sink` below the stand's top
ball_pos = [0, 0, stand_h - sink + ball_low];

// Plaque frame: back face on z = 0, +z out of the stand, +y up the face
plaque_rot = [90 - face_lean, 0, 0];
plaque_pos = [0, face_y(plaque_z), plaque_z] + plaque_t * [0, cos(face_lean), -sin(face_lean)];

function smooth01(e) = let(t = min(1, max(0, e))) t * t * (3 - 2 * t);
// 1 inside |d| < half, 0 outside, soft over `soft` mm
function band(d, half, soft) = smooth01((half - abs(d)) / soft + 0.5);

// Radial offset of the skin: laces on the cut edge at lace_q, a panel seam on top,
// and a chamfer along the cut that reads as the seam between panels
function ball_skin(x, q, r0, lace_q) = let(
  dl = r0 * (q - lace_q) * PI / 180,
  ds = r0 * (q - 90) * PI / 180,
  de = r0 * min(q, 180 - q) * PI / 180,
  lh = ball_len * lace_frac / 2,
  pitch = 2 * lh / lace_bars,
  k = floor((x + lh) / pitch),
  xc = -lh + (k + 0.5) * pitch,
  strip = 0.7 * band(dl, 1.6, 0.6) * band(x, lh, 0.8),
  bar = (k >= 0 && k < lace_bars) ? band(x - xc, 1.3, 0.5) * band(dl, 7, 0.8) : 0,
  lace = lace_h * max(strip, bar),
  seam = -0.6 * band(ds, 0.5, 0.6),
  edge = -0.6 * (1 - smooth01(de / 1.2))
) lace > 0.01 ? lace : seam + edge;

// Half a football, cut along its length, flat face on z = 0, long axis on X
module ball_half(lace_q) {
  nt = 320;
  nq = 160;
  pts = concat(
    [[-ball_a, 0, 0]],
    [for (i = [1 : nt - 1]) let(x = -ball_a * cos(180 * i / nt), r0 = ball_r0(x))
       for (j = [0 : nq]) let(q = 180 * j / nq, r = max(0.05, r0 + ball_skin(x, q, r0, lace_q) * min(1, r0 / 6)))
         [x, r * cos(q), r * sin(q)]],
    [[ball_a, 0, 0]]
  );
  last = len(pts) - 1;
  function P(i, j) = 1 + (i - 1) * (nq + 1) + j;
  faces = concat(
    [for (j = [0 : nq - 1]) [0, P(1, j), P(1, j + 1)]],
    [for (i = [1 : nt - 2]) for (j = [0 : nq - 1]) each [
      [P(i, j), P(i + 1, j), P(i + 1, j + 1)],
      [P(i, j), P(i + 1, j + 1), P(i, j + 1)]
    ]],
    [for (j = [0 : nq - 1]) [P(nt - 1, j), last, P(nt - 1, j + 1)]],
    [concat([0], [for (i = [1 : nt - 1]) P(i, nq)], [last], [for (i = [nt - 1 : -1 : 1]) P(i, 0)])]
  );
  polyhedron(points = pts, faces = faces, convexity = 6);
}

// The football splits along its side seams into a top half, laces up, and a bottom half.
// side 1: top half, drawn at the stand's "ball" anchor, its flat face on y = 0, dome +y.
// side -1: bottom half, turned 180° about X from the top half, so in its own frame it is
// drawn the same way. Both print flat face down.
module ball_piece(side) rotate([-90, 0, 0]) ball_half(side > 0 ? 90 : -999);

// Pin holes from the face between the halves, along +y, as printed mm. In the bottom
// half's frame z is flipped.
module ball_sockets(side)
  cp_snap_pin_socket(P, at = [for (p = snap_pts) [p[0], 0, side * p[1]] * k], rot = [-90, 0, 0]);

// ---------- stand pin ----------
// A snap pin upright on the stand's axis, its middle where it enters the football's
// underside: half clicks down into the stand, half up into the bottom half
pin_at = ball_pos - [0, 0, ball_under];

function rx(a) = [[1, 0, 0], [0, cos(a), -sin(a)], [0, sin(a), cos(a)]];
function ry(a) = [[cos(a), 0, sin(a)], [0, 1, 0], [-sin(a), 0, cos(a)]];
function rz(a) = [[cos(a), -sin(a), 0], [sin(a), cos(a), 0], [0, 0, 1]];
function transpose3(m) = [for (j = [0 : 2]) [for (i = [0 : 2]) m[i][j]]];
// rotate([x, y, z]) angles back out of a rotation matrix; at y = ±90° z is taken as 0
function m_rot(m) = abs(m[2][0]) > 0.9999
  ? [atan2(-m[2][0] * m[0][1], m[1][1]), -90 * m[2][0], 0]
  : [atan2(m[2][1], m[2][2]), -asin(m[2][0]), atan2(m[1][0], m[0][0])];

// World to the bottom half's own frame: the top half sits at the stand's "ball" anchor
// and the bottom half is turned 180° about X from it
to_bottom = rx(180) * transpose3(rz(ball_rot[2]) * ry(ball_rot[1]) * rx(ball_rot[0]));
pin_in_ball_at = to_bottom * (pin_at - ball_pos) * k;
pin_in_ball_rot = m_rot(to_bottom);

// The hole carried on past a sloped surface, so the pin's middle clears it
module socket_mouth(at, rot)
  translate(at) rotate(rot) translate([0, 0, -snap_mouth])
    cylinder(r = snap_d / 2 + 0.5, h = snap_mouth + 0.02, $fn = 48);

// A cropped, print-oriented sample of the football's stand socket and curved mouth.
module trophy_stand_socket_sample(pin, at = [4, 6, 18], size = [16, 12, 22], name = "") {
  turn = m_rot(rx(90) * rz(pin_in_ball_rot[2]) * ry(pin_in_ball_rot[1]) * rx(pin_in_ball_rot[0]));
  difference() {
    union() {
      cube([size[0], size[1], 3.8]);
      intersection() {
        cube(size);
        translate(at) rotate([90, 0, 0]) translate(-pin_in_ball_at) scale(k) ball_piece(-1);
      }
    }
    cp_snap_pin_socket(pin, at = at, rot = turn, name = name);
    socket_mouth(at, turn);
  }
}

// Whole smooth ball, grown by g, swept straight up: the cradle it sits in lifts off upward
module ball_cradle(g) {
  n = 120;
  hull() for (dz = [0, 120]) translate(ball_pos + [0, 0, dz]) rotate(ball_rot) rotate([0, 90, 0])
    rotate_extrude($fn = 96)
      polygon(concat([[0, -ball_a - g]],
                     [for (i = [1 : n - 1]) let(x = -ball_a * cos(180 * i / n)) [ball_r0(x) + g, x]],
                     [[0, ball_a + g]]));
}

// ---------- plaque artwork, drawn as seen from the front ----------
function plaque_hw(v) = s_at(plaque_z + v * cos(face_lean)) / 2 - plaque_margin;

module plaque_shape()
  offset(r = 5) offset(delta = -5)
    polygon([[-plaque_hw(0), 0], [plaque_hw(0), 0], [plaque_hw(plaque_len), plaque_len], [-plaque_hw(plaque_len), plaque_len]]);

function star_pts(r) = [for (i = [0 : 9]) let(a = 90 + 36 * i, rr = i % 2 == 0 ? r : r * 0.42) rr * [cos(a), sin(a)]];
module star(r) polygon(star_pts(r));

module football_icon(l, w) {
  n = 24;
  polygon(concat([for (i = [0 : n]) let(x = -l / 2 + l * i / n) [x, w / 2 * pow(max(0, 1 - pow(2 * x / l, 2)), 0.75)]],
                 [for (i = [n - 1 : -1 : 1]) let(x = -l / 2 + l * i / n) [x, -w / 2 * pow(max(0, 1 - pow(2 * x / l, 2)), 0.75)]]));
}

function shield_pts() = let(w = shield_w / 2, h = shield_h, y0 = h * 0.5, n = 24) concat(
  [for (i = [0 : n]) let(u = -w + 2 * w * i / n) [u, h - 2 * (1 - pow(u / w, 2))]],
  [for (i = [0 : n]) let(y = y0 * (1 - i / n)) [w * (1 - pow(1 - y / y0, 2)), y]],
  [for (i = [n - 1 : -1 : 1]) let(y = y0 * (1 - i / n)) [-w * (1 - pow(1 - y / y0, 2)), y]]
);

shield_y0 = plaque_len - 5 - shield_h;
shield_div = shield_h * 0.66;
band_mid = (shield_div + shield_h - 2 - shield_ring) / 2;

module shield_shape() polygon(shield_pts());
module shield_inner() offset(delta = -shield_ring) shield_shape();
module shield_field() intersection() { shield_inner(); translate([-50, -1]) square([100, shield_div - 1.4 + 1]); }
module shield_letters()
  translate([0, (shield_div - 1.4) * 0.55])
    bold_text(shield_text, shield_text_size, title_font);

module shield_white() {
  difference() { shield_shape(); shield_inner(); }
  intersection() { shield_inner(); translate([-50, shield_div - 1.4]) square([100, 1.4]); }
  for (sx = [-1, 1]) translate([sx * shield_w * 0.3, band_mid]) star(2.6);
  translate([0, band_mid]) football_icon(9, 5);
  shield_letters();
}

title_y = shield_y0 - 5 - title_size / 2;
season_y = 9 + season_size / 2;
// Halfway between the title and the season, where the plaque is wider
league_y = (title_y - title_size / 2 + season_y + season_size / 2) / 2 + (league2 != "" ? league_size * 0.8 : 0);

module bold_text(t, size, font)
  offset(delta = bold) text(t, size = size, font = font, halign = "center", valign = "center");

module plaque_white_2d() {
  difference() { offset(r = -2) plaque_shape(); offset(r = -2 - border_w) plaque_shape(); }
  translate([0, shield_y0]) shield_white();
  translate([0, title_y]) bold_text(title, title_size, title_font);
  translate([0, league_y]) bold_text(league, league_size, league_font);
  if (league2 != "")
    translate([0, league_y - league_size * 1.6]) bold_text(league2, league_size, league_font);
  translate([0, season_y]) bold_text(season, season_size, title_font);
  for (sx = [-1, 1]) translate([sx * (season_size * 0.45 * len(season) / 2 + 7), season_y]) star(3);
}

module plaque_red_2d() translate([0, shield_y0]) difference() { shield_field(); shield_letters(); }

// ---------- anchors ----------
if (part == "stand") {
  clay_anchor("ball", ball_pos * k, ball_rot);
  clay_anchor("plaque", plaque_pos * k, plaque_rot);
}

// ---------- parts ----------
// The plaque's pocket, swept straight out the front with a 45° top so it prints
module plaque_slab(g)
  translate(plaque_pos) rotate(plaque_rot) translate([0, 0, -0.01]) linear_extrude(plaque_t + 1) offset(delta = g) plaque_shape();

module stand() {
  s0 = stand_bottom + 2 * sqrt(3) * lip_out;
  band_h = lip_h * 0.4;
  difference() {
    union() {
      linear_extrude(stand_h, scale = stand_top / stand_bottom) section(stand_bottom);
      if (lip_h > 0) {
        linear_extrude(band_h) section(s0);
        translate([0, 0, band_h]) linear_extrude(lip_h - band_h, scale = s_at(lip_h) / s0) section(s0);
      }
    }
    hull() {
      plaque_slab(plaque_clear);
      translate([0, -30, 0]) plaque_slab(plaque_clear);
      translate([0, -30, 30]) plaque_slab(plaque_clear);
    }
    ball_cradle(ball_clear);
  }
}

// Snap pin holes are cut as printed mm, outside the scale, so their anchors land true
if (part == "stand") difference() {
  scale(k) stand();
  cp_snap_pin_socket(P, at = pin_at * k, rot = [180, 0, 0]);
  socket_mouth(pin_at * k, [180, 0, 0]);
}
else if (part == "ball_right") difference() {
  scale(k) ball_piece(1);
  ball_sockets(1);
}
else if (part == "ball_left") difference() {
  scale(k) ball_piece(-1);
  ball_sockets(-1);
  cp_snap_pin_socket(P, at = pin_in_ball_at, rot = pin_in_ball_rot, name = "stand_pin");
  socket_mouth(pin_in_ball_at, pin_in_ball_rot);
}
else if (part == "snap_pin") cp_snap_pin_part(P);

scale(k) {
  if (part == "plaque") linear_extrude(plaque_t) plaque_shape();
  else if (part == "plaque_white") translate([0, 0, plaque_t]) linear_extrude(art_hk) plaque_white_2d();
  else if (part == "plaque_red") translate([0, 0, plaque_t]) linear_extrude(art_hk) plaque_red_2d();
}
