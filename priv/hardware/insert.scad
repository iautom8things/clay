// Clay hardware: a heat-set insert. z = 0 is its top face, flush with the
// part's surface; the insert is at z in [-length, 0]. The knurl is drawn as two
// plain bands.
module insert(length, d, od, core_d) {
    $fs = 0.3; $fa = 6;
    difference() {
        union() {
            translate([0, 0, -length]) cylinder(h = length, d = od - 0.4);
            for (z = [-length * 0.85, -length * 0.4])
                translate([0, 0, z]) cylinder(h = length * 0.3, d = od);
        }
        translate([0, 0, -length - 1]) cylinder(h = length + 2, d = d);
    }
}
