// Clay hardware: a dowel pin. z = 0 is the middle of the pin, usually the
// joint plane; the pin is at z in [-length/2, length/2], ends chamfered.
module pin(length, d) {
    c = min(0.3, d / 6);
    $fs = 0.3; $fa = 6;
    translate([0, 0, -length / 2]) {
        cylinder(h = c, d1 = d - 2 * c, d2 = d);
        translate([0, 0, c]) cylinder(h = length - 2 * c, d = d);
        translate([0, 0, length - c]) cylinder(h = c, d1 = d, d2 = d - 2 * c);
    }
}
