// title: Steel ruler
// role: fixture
// description: A flat steel rule with a hang hole, 24 in (600 mm) by default.
// notes: Lying on the bench, length along X, with the hang hole near the -X end.

module steel_ruler(
    // Overall length
    length = 610,
    // Width
    width = 30,
    // Thickness
    thickness = 1.2,
    // Hang hole diameter; 0 = no hole
    hole_d = 6,
    // Hang hole centre, measured from the end
    hole_inset = 10,
    // Corner radius
    corner_r = 2
) {
    $fa = 6; $fs = 0.5;
    linear_extrude(thickness) difference() {
        offset(r = corner_r) offset(delta = -corner_r) square([length, width], center = true);
        if (hole_d > 0) translate([-length / 2 + hole_inset, 0]) circle(d = hole_d);
    }
}

steel_ruler();
