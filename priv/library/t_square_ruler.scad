// title: T-square ruler
// role: fixture
// description: Your T-square ruler, lying flat.
// notes: The blade runs along +X; the crossbar head at -X stands proud of the blade's back. Defaults are the user's measured T ruler (head 98 x 30.5, blade 38 x 3, head 10 mm proud of the blade); the blade length is nominal.

module t_square_ruler(
    // Blade length beyond the head (nominal 10 in, not measured)
    blade_length = 254,
    // Blade width (measured)
    blade_width = 38,
    // Blade thickness (measured)
    blade_thickness = 3,
    // Head width across the blade (measured)
    head_width = 98,
    // Head length along the blade (measured)
    head_height = 30.5,
    // Head thickness: 3 mm blade plus 10 mm rear projection (the user measured 12 overall; the larger is used)
    head_depth = 13,
    // Hang hole near the blade's end; 0 = none
    hole_d = 0
) {
    $fa = 6; $fs = 0.5;
    total = head_height + blade_length;
    translate([-total / 2, 0, 0]) {
        linear_extrude(head_depth)
            offset(r = 3) offset(delta = -3)
                translate([0, -head_width / 2]) square([head_height, head_width]);
        linear_extrude(blade_thickness) difference() {
            offset(r = 1.5) offset(delta = -1.5)
                translate([head_height / 2, -blade_width / 2]) square([total - head_height / 2, blade_width]);
            if (hole_d > 0) translate([total - hole_d - 6, 0]) circle(d = hole_d);
        }
    }
}

t_square_ruler();
