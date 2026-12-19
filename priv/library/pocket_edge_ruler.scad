// title: Pocket edge ruler
// role: fixture
// description: Your small L-shaped pocket edge ruler.
// notes: Lying on its blade with the bent foot standing up at -X. Envelope 70 x 40 x 40 and the 3.25 mm blade are measured; the foot thickness is assumed equal to the blade.

module pocket_edge_ruler(
    // Blade length, foot included (measured)
    length = 70,
    // Width (measured)
    width = 40,
    // Foot height (measured)
    foot_height = 40,
    // Blade thickness (measured)
    thickness = 3.25,
    // Foot thickness (not measured)
    foot_thickness = 3.25
) {
    translate([-length / 2, -width / 2, 0]) {
        cube([length, width, thickness]);
        cube([foot_thickness, width, foot_height]);
    }
}

pocket_edge_ruler();
