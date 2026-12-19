// title: Utility knife
// role: fixture
// description: A retractable utility knife, stored with the blade in.
// notes: Lying on its side: wedge-shaped body along X with the nose at +X, thumb slider on the spine (+Y). blade_out shows the blade extended.

module utility_knife(
    // Body length
    length = 160,
    // Body height, belly to spine
    height = 38,
    // Body thickness
    thickness = 19,
    // Blade sticking out of the nose; 0 = retracted
    blade_out = 0
) {
    sx = length / 160;
    sy = height / 38;
    body = [[-80, 12], [-70, 18], [-30, 20], [30, 18], [62, 12], [74, 8], [80, 5], [80, -6],
            [70, -10], [40, -13], [0, -16], [-40, -18], [-66, -15], [-78, -8], [-80, 0]];
    x_lo = -80 * sx;
    x_hi = 80 * sx + blade_out;
    y_lo = -18 * sy;
    y_hi = 20 * sy + 4;
    translate([-(x_lo + x_hi) / 2, -(y_lo + y_hi) / 2, 0]) {
        linear_extrude(thickness) offset(r = 2) offset(delta = -2) scale([sx, sy]) polygon(body);
        // thumb slider riding on the spine
        translate([0, 0, thickness / 2 - 5]) linear_extrude(10) offset(r = 2) offset(delta = -2)
            polygon([[-10 * sx, 16 * sy], [16 * sx, 16 * sy], [16 * sx, y_hi], [-10 * sx, y_hi]]);
        if (blade_out > 0)
            translate([80 * sx - 2, 0, thickness / 2 - 0.3]) linear_extrude(0.6)
                polygon([[0, 4 * sy], [2, 4 * sy], [2 + blade_out, -6 * sy], [0, -6 * sy]]);
    }
}

utility_knife();
