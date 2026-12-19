// Clay hardware: a flat washer. z = 0 is the face against the part; the
// washer is at z in [0, t].
module washer(id, od, t) {
    $fs = 0.3; $fa = 6;
    difference() {
        cylinder(h = t, d = od);
        translate([0, 0, -1]) cylinder(h = t + 2, d = id);
    }
}
