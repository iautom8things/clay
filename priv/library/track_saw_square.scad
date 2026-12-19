// title: Track saw square (GOINGMAKE)
// role: fixture
// description: Your GOINGMAKE track saw rail square.
// notes: Lying face down. The black T-shaped head plate is on z = 0 at the -X end, the silver rail bar sits behind it and stands out 20 mm past each side, and the blade runs along +X behind the plate. Head, bar and the 19.51 mm rail depth are caliper readings. Blade width, length and hang hole come from the long ruler in measuring_tool_mount, which matches this tool. The blade is a stepped extrusion, modelled as a solid bar at its thickest; the shoulder shape and neck length are illustrative.

// Along the blade, x = 0 is the head's top edge and the wing's underside (the
// edge the blade hangs from when it's mounted) is at x = head_height.

module track_saw_square(
    // Overall length, head top edge to blade tip (measured 621.1)
    blade_length = 621,
    // Blade width (measured)
    blade_width = 56.55,
    // Blade thickness behind the head plate: the measured 19.51 rail depth minus the 8.42 plate (its thin edge is 6.26)
    blade_thickness = 11.09,
    // Hang hole near the blade tip; 0 = none (measured about 9)
    hole_d = 9,
    // Head plate width (measured)
    head_width = 110,
    // Head wing height along the blade (measured)
    head_height = 31.56,
    // Head plate thickness (measured)
    head_thickness = 8.42,
    // How far the head plate runs down the blade below the wings (not measured)
    neck_length = 45,
    // Silver bar length (measured)
    bar_length = 150,
    // Silver bar height (measured)
    bar_height = 11.52,
    // Silver bar depth behind the head plate (17.30 head envelope minus the plate)
    bar_depth = 8.88,
    // Silver bar underside, measured up from the wing's underside
    bar_offset = 16.93
) {
    $fa = 6; $fs = 0.8;
    hh = head_height;
    hw = head_width / 2;
    nw = blade_width / 2;
    blade_x0 = hh - bar_offset;   // the blade stops just under the silver bar
    head = [[0, -hw], [0, hw], [hh, hw], [hh, nw + 12], [hh + 10, nw], [hh + neck_length, nw],
            [hh + neck_length, -nw], [hh + 10, -nw], [hh, -nw - 12], [hh, -hw]];

    translate([-blade_length / 2, 0, 0]) {
        linear_extrude(head_thickness) offset(r = 2) offset(delta = -2) polygon(head);
        translate([0, 0, head_thickness - 0.01]) {
            linear_extrude(blade_thickness + 0.01) difference() {
                translate([blade_x0, -nw]) square([blade_length - blade_x0, blade_width]);
                if (hole_d > 0) translate([blade_length - hole_d - 12, 0]) circle(d = hole_d);
            }
            translate([hh - bar_offset - bar_height, -bar_length / 2, 0])
                cube([bar_height, bar_length, bar_depth + 0.01]);
        }
    }
}

track_saw_square();
