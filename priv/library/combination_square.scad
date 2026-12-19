// title: Combination square
// role: fixture
// description: A 12 in combination square lying on the side of its head.
// notes: Lock nut up. The blade runs along X through the top of the head; the head's 90 degree face points +X and its 45 degree face is at the back. Sized like a Starrett or Irwin 12 in.

module combination_square(
    // Blade length (12 in)
    blade_length = 304.8,
    // Blade width
    blade_width = 25.4,
    // Blade thickness
    blade_thickness = 2,
    // Head length along the blade
    head_length = 100,
    // Head height, from the blade's top edge down
    head_height = 65,
    // Head thickness
    head_thickness = 25,
    // Where the head's 90 degree face sits, from the blade's -X end
    head_position = 110
) {
    $fa = 6; $fs = 0.8;
    top = blade_width;
    xf = head_position;
    low = top - head_height;
    bottom_run = head_length * 0.55;
    // 90 degree face at xf, bottom edge, 45 degree face, short square back at the top
    head = [[xf, top], [xf, low], [xf - bottom_run, low],
            [xf - head_length, low + (head_length - bottom_run)], [xf - head_length, top]];
    x_lo = min(0, xf - head_length);
    x_hi = max(blade_length, xf);

    translate([-(x_lo + x_hi) / 2, -(top + low) / 2, 0]) {
        linear_extrude(head_thickness) polygon(head);
        translate([0, 0, (head_thickness - blade_thickness) / 2])
            cube([blade_length, blade_width, blade_thickness]);
        // knurled lock nut on the head's upper side
        translate([xf - 25, top - 14, head_thickness - 0.5]) cylinder(d = 18, h = 7.5);
    }
}

combination_square();
