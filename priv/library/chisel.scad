// title: Chisel
// role: fixture
// description: A bench chisel lying flat, 3/4 in by default.
// notes: Handle at -X resting on z = 0, ferrule and neck, then the blade along +X with its flat back down and the bevel up at the edge.

module chisel(
    // Blade width (3/4 in)
    blade_width = 19,
    // Blade thickness at the back
    blade_thickness = 4.5,
    // Blade length from the neck to the edge
    blade_length = 110,
    // Bevel angle at the edge
    bevel = 25,
    // Handle length
    handle_length = 115,
    // Handle diameter at its widest
    handle_d = 30,
    // Ferrule diameter
    ferrule_d = 22,
    // Ferrule length
    ferrule_length = 12
) {
    $fa = 6; $fs = 0.8;
    R = handle_d / 2;
    neck = 18;
    total = handle_length + ferrule_length + neck + blade_length;
    bev = blade_thickness / tan(bevel);
    t2 = blade_thickness / 2;
    translate([-total / 2, 0, R]) {
        rotate([0, 90, 0]) {
            // handle swells toward the back and narrows into the ferrule
            rotate_extrude() polygon([
                [0, 0], [R * 0.7, 0], [R * 0.95, 4], [R, 20], [R * 0.9, handle_length * 0.6],
                [ferrule_d / 2 + 1, handle_length - 4], [ferrule_d / 2, handle_length], [0, handle_length]]);
            translate([0, 0, handle_length - 0.5]) cylinder(d = ferrule_d, h = ferrule_length + 0.5);
            translate([0, 0, handle_length + ferrule_length - 0.5])
                cylinder(d1 = ferrule_d * 0.6, d2 = blade_thickness * 1.6, h = neck + 1);
        }
        translate([handle_length + ferrule_length + neck - 1, blade_width / 2, 0]) rotate([90, 0, 0])
            linear_extrude(blade_width) polygon([
                [0, -t2], [blade_length + 1, -t2], [blade_length + 1, -t2 + 0.3],
                [blade_length + 1 - bev, t2], [0, t2]]);
    }
}

chisel();
