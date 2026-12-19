// Clay hardware: a ball bearing. z = 0 is the face that seats on the pocket
// floor, centred on the bore; the bearing is at z in [0, w].
module bearing(od, id, w) {
    $fs = 0.3; $fa = 4;
    ring = (od - id) / 2;
    difference() {
        cylinder(h = w, d = od);
        translate([0, 0, -1]) cylinder(h = w + 2, d = id);
        // shields, recessed between the rings
        for (z = [-0.01, w - 0.3])
            translate([0, 0, z]) difference() {
                cylinder(h = 0.31, d = od - ring * 0.5);
                translate([0, 0, -1]) cylinder(h = 2.31, d = id + ring * 0.5);
            }
    }
}
