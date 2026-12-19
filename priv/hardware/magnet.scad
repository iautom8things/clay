// Clay hardware: a disc magnet. z = 0 is the face toward the mating part;
// the magnet is at z in [-t, 0].
module magnet(d, t) {
    translate([0, 0, -t]) cylinder(h = t, d = d, $fs = 0.3, $fa = 6);
}
