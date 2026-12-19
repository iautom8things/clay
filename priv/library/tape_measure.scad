// title: Tape measure
// role: fixture
// description: A 25 ft tape measure standing on its base.
// notes: Rounded case, blade mouth and end hook at the bottom front (+X), lock button on the front, belt clip on the +Y side. Centred on the case rather than the bounding box, so width, depth and height are exactly the pocket a holder wraps.

// Pose: standing on its base. X runs back to front (the blade exits toward +X),
// Y is the case thickness (clip on +Y), Z is up.

module tape_measure(
    // Case length along X, back to front
    width = 80,
    // Case height
    height = 85,
    // Case thickness along Y, without the belt clip
    depth = 40,
    // Radius of the case corners seen from the side
    corner_r = 16,
    // Rounding on the case's side edges
    edge_r = 5,
    // Blade width (1 1/8 in on a standard 25 ft tape)
    blade_width = 28.6,
    // How far the blade mouth and end hook stand out from the case front
    hook_reach = 9,
    // Height of the end hook tab
    hook_height = 16,
    // Belt clip on the +Y side: 1 = on, 0 = off
    clip = 1,
    // Clip length down the case side
    clip_length = 55,
    // Clip width
    clip_width = 26,
    // Gap between the clip and the case, where the belt goes
    clip_gap = 2.5,
    // Height of the lock button on the case front
    lock_height = 22
) {
    $fa = 6; $fs = 1;
    hw = width / 2;
    hd = depth / 2;
    r = min(corner_r, height / 2 - 1, hw - 1);
    e = min(edge_r, hd - 1, r - 1);
    mouth_w = blade_width + 6;

    // Case: the side profile extruded along Y. Hulling inset copies rounds the side edges.
    hull() for (a = [0 : 30 : 90])
        let (inset = e * (1 - sin(a)), half = hd - e * (1 - cos(a)))
            translate([0, half, 0]) rotate([90, 0, 0])
                linear_extrude(2 * half) offset(delta = -inset) tape_measure_profile(width, height, r);

    // Blade mouth at the bottom front
    translate([0, mouth_w / 2, 0]) rotate([90, 0, 0]) linear_extrude(mouth_w)
        polygon([[hw - 6, 0], [hw + hook_reach - 1.5, 0], [hw + hook_reach - 1.5, 6],
                 [hw + hook_reach - 5, 12], [hw - 6, 14]]);

    // End hook
    translate([hw + hook_reach - 2, -(blade_width / 2 + 1.5), 0])
        cube([2, blade_width + 3, hook_height]);

    // Lock button, just below where the case front starts to curve over
    translate([hw - 3, 7, height - r - lock_height]) rotate([90, 0, 0]) linear_extrude(14)
        offset(r = 2) offset(delta = -2) square([8, lock_height]);

    if (clip) {
        cx = -width * 0.08;
        top = height * 0.8;
        // mounting block, then the spring plate hanging down with a belt gap behind it
        translate([cx - clip_width / 2, hd - 1, top - 12]) cube([clip_width, clip_gap + 3, 12]);
        translate([0, hd + clip_gap + 2, 0]) rotate([90, 0, 0]) linear_extrude(2)
            translate([cx - clip_width / 2, top - clip_length])
                offset(r = 3) offset(delta = -3) square([clip_width, clip_length]);
    }
}

// Side profile in XZ: tight corner at the bottom front where the blade exits.
module tape_measure_profile(width, height, r) {
    hw = width / 2;
    rf = min(4, r);
    hull() {
        translate([-hw + r, r]) circle(r);
        translate([-hw + r, height - r]) circle(r);
        translate([hw - r, height - r]) circle(r);
        translate([hw - rf, rf]) circle(rf);
    }
}

tape_measure();
