// title: Cordless drill
// role: fixture
// description: A compact 18/20 V drill-driver standing on its battery.
// notes: Battery pack, foot, grip with trigger, motor housing along X and a keyless chuck pointing +X. Default sizes are a compact DeWalt or Milwaukee class drill with a 2 Ah pack.

module cordless_drill(
    // Chuck diameter (1/2 in keyless chuck)
    chuck_d = 44,
    // Chuck length
    chuck_length = 50,
    // Motor and gearbox housing diameter
    body_d = 58,
    // Motor and gearbox housing length
    body_length = 135,
    // Grip width, side to side (Y)
    grip_width = 36,
    // Grip depth, front to back (X)
    grip_depth = 52,
    // Grip height between the foot and the housing
    grip_height = 90,
    // Battery length, front to back
    battery_length = 115,
    // Battery width
    battery_width = 78,
    // Battery height
    battery_height = 60
) {
    $fa = 6; $fs = 1.5;
    foot_h = 20;
    zb = battery_height + foot_h + grip_height + body_d / 2 - 10;   // housing axis
    body_x0 = -grip_depth / 2 - 10;                                  // back of the housing
    bat_x = 15;                                                     // battery sits a little ahead of the grip
    collar = 16;
    chuck_x0 = body_x0 + body_length + collar - 1;
    x_lo = min(body_x0, bat_x - battery_length / 2);
    x_hi = chuck_x0 + chuck_length;

    translate([-(x_lo + x_hi) / 2, 0, 0]) {
        translate([bat_x, 0, 0]) cordless_drill_block(battery_length, battery_width, battery_height, 8);
        translate([bat_x - 3, 0, battery_height - 1])
            cordless_drill_block(battery_length - 10, battery_width - 16, foot_h + 1, 8);
        translate([0, 0, battery_height + foot_h - 1])
            cordless_drill_block(grip_depth, grip_width, grip_height + body_d / 2, 12);
        // trigger, in front of the grip just under the housing
        translate([grip_depth / 2 + 4, 0, zb - body_d / 2 - 30])
            cordless_drill_block(18, 12, 32, 4);

        translate([0, 0, zb]) {
            hull() {
                translate([body_x0 + body_d * 0.3, 0, 0]) scale([0.6, 1, 1]) sphere(d = body_d);
                translate([body_x0 + body_d * 0.3, 0, 0]) rotate([0, 90, 0])
                    cylinder(d = body_d, h = body_length - body_d * 0.3);
            }
            // clutch collar, then the chuck with its tapered nose
            translate([body_x0 + body_length - 1, 0, 0]) rotate([0, 90, 0])
                cylinder(d = body_d * 0.86, h = collar);
            translate([chuck_x0, 0, 0]) rotate([0, 90, 0]) {
                cylinder(d = chuck_d, h = chuck_length * 0.75);
                translate([0, 0, chuck_length * 0.75 - 0.01])
                    cylinder(d1 = chuck_d, d2 = chuck_d * 0.7, h = chuck_length * 0.25 + 0.01);
            }
        }
    }
}

// Block with rounded vertical edges, centred in XY, standing on z = 0.
module cordless_drill_block(l, w, h, r) {
    linear_extrude(h) offset(r = r) offset(delta = -r) square([l, w], center = true);
}

cordless_drill();
