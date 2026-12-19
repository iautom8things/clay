// Clay hardware: a hex nut. z = 0 is the face that bears on the part; the
// nut is at z in [-m, 0], with a flat facing +X.
module nut(d, s, m) {
    difference() {
        translate([0, 0, -m]) rotate(30) cylinder(h = m, d = s / cos(30), $fn = 6);
        translate([0, 0, -m - 1]) cylinder(h = m + 2, d = d, $fs = 0.3, $fa = 6);
    }
}
