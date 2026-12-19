// title: Screwdriver
// role: fixture
// description: A flat-blade screwdriver lying on the bench.
// notes: Handle at -X resting on z = 0, shaft and tip along +X on the handle's axis.

module screwdriver(
    // Handle length
    handle_length = 100,
    // Handle diameter
    handle_d = 32,
    // Shaft length out of the handle, tip included
    shaft_length = 100,
    // Shaft diameter
    shaft_d = 6,
    // Width of the flat tip
    tip_width = 6.5
) {
    $fa = 6; $fs = 0.8;
    R = handle_d / 2;
    L = handle_length;
    total = L + shaft_length;
    tip = min(12, shaft_length / 3);
    translate([-total / 2, 0, R]) rotate([0, 90, 0]) {
        rotate_extrude() polygon([
            [0, 0], [R * 0.55, 0], [R * 0.85, 2], [R, 8], [R, L - 28], [R * 0.8, L - 14],
            [R * 0.55, L - 4], [R * 0.45, L], [0, L]]);
        translate([0, 0, L - 1]) cylinder(d = shaft_d, h = shaft_length - tip + 1.01);
        // blade flattens from the round shaft to the tip, wide across Y
        hull() {
            translate([0, 0, total - tip]) cylinder(d = shaft_d, h = 0.01);
            translate([0, 0, total - 0.4]) cube([0.8, tip_width, 0.8], center = true);
        }
    }
}

screwdriver();
