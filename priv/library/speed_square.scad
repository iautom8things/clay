// title: Speed square
// role: fixture
// description: A 7 in rafter square standing on its fence.
// notes: The fence lies on z = 0 along X; the triangular plate stands up in the XZ plane with its right angle at -X. Fence size is measured from the user's square; plate thickness is assumed. Hang it by the fence by rotating it [180, 0, 0].

module speed_square(
    // Leg length (7 in)
    leg = 177.8,
    // Plate thickness (not measured on the user's square)
    thickness = 4,
    // Fence width across the plate (measured)
    fence_width = 29.5,
    // Fence thickness (measured)
    fence_thickness = 4.5,
    // Frame left around the triangular window; 0 = solid plate
    window_frame = 32
) {
    tri = [[-leg / 2, 0], [leg / 2, 0], [-leg / 2, leg]];
    translate([-leg / 2, -fence_width / 2, 0]) cube([leg, fence_width, fence_thickness]);
    rotate([90, 0, 0]) linear_extrude(thickness, center = true) difference() {
        polygon(tri);
        if (window_frame > 0) offset(delta = -window_frame) polygon(tri);
    }
}

speed_square();
