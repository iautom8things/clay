// A plain box and its lid, the start of the assembly evals (docs/EVAL.md).
include <.clay/clay.scad>

// Which part to render
part = "box"; // [box, lid]

/* [Box] */
// Outside width (X)
box_w = 80; // [40:1:200]
// Outside depth (Y)
box_d = 60; // [40:1:200]
// Outside height of the box body (Z)
box_h = 40; // [20:1:150]
// Wall thickness
wall = 2.4; // [1.2:0.2:6]
// Floor thickness
floor_t = 2; // [1:0.2:5]

/* [Lid] */
// Lid thickness
lid_t = 3; // [2:0.2:8]

/* [Hidden] */
$fn = 48;

if (part == "box") clay_anchor("lid", [0, 0, box_h]);

module box() {
  difference() {
    translate([-box_w / 2, -box_d / 2, 0]) cube([box_w, box_d, box_h]);
    translate([-box_w / 2 + wall, -box_d / 2 + wall, floor_t])
      cube([box_w - 2 * wall, box_d - 2 * wall, box_h]);
  }
}

module lid() {
  translate([-box_w / 2, -box_d / 2, 0]) cube([box_w, box_d, lid_t]);
}

if (part == "box") box();
else lid();
