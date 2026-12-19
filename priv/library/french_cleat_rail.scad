// title: French cleat rail
// role: context
// description: A wooden French cleat rail like the ones on your shop wall, optionally with the next rail up.
// notes: Ripped from 3/4 in stock with a 45 degree bevel: flat bottom on z = 0, high edge toward the room (-Y), the V between bevel and wall at +Y. The optional next rail up sits at the spacing measured on the user's wall, so a hook's lock can be fit-checked against the gap. Echoes anchors seat (bottom of the V at the wall), top (the rail's top edge) and above (underside of the rail above). Pin a hanging part to seat: in that frame the wall is y = 0, the room is -Y, the bevel rises to the rail's top edge at [0, -19.05, 19.05], and the rail above starts at z = 52.5.

// Profile, as in common French cleat bracket designs (wood_rail and
// wood_rail_above): every rail has a flat underside and a bevel that falls
// toward the wall. The user measured 21 mm from the top of a hook seated on
// the rail to the underside of the rail above. That hook top sits 12.45 mm
// above the rail's top edge (hook_lip 12 + 0.45 pocket clearance), so the
// clear space between the two rails is 21 + 12.45 = 33.45 mm.
// To use it as the mating cleat on the back of a panel, set upper_rail = 0
// and rotate it [180, 0, 0].

module french_cleat_rail(
    // Rail length along X
    length = 600,
    // Stock thickness (3/4 in)
    thickness = 19.05,
    // Height of the room-side face, from the bottom to the top of the bevel
    rail_height = 88.9,
    // Bevel angle from horizontal
    bevel = 45,
    // Next rail up: 1 = on, 0 = off
    upper_rail = 1,
    // Gap from the top of a hook seated on this rail to the underside of the rail above (measured)
    gap = 21,
    // How far that hook's top sits above this rail's top edge
    hook_rise = 12.45
) {
    t = thickness;
    drop = t * tan(bevel);
    above = rail_height + hook_rise + gap;

    french_cleat_rail_board(length, t, rail_height, drop, 0);
    if (upper_rail) french_cleat_rail_board(length, t, rail_height, drop, above);

    echo(clay_anchor = ["seat", [0, t / 2, rail_height - drop], [0, 0, 0]]);
    echo(clay_anchor = ["top", [0, -t / 2, rail_height], [0, 0, 0]]);
    if (upper_rail) echo(clay_anchor = ["above", [0, t / 2, above], [0, 0, 0]]);
}

// One rail, profile in YZ extruded along X, its underside at z0.
module french_cleat_rail_board(length, t, h, drop, z0) {
    translate([-length / 2, 0, z0]) rotate([90, 0, 90]) linear_extrude(length)
        polygon([[-t / 2, 0], [t / 2, 0], [t / 2, h - drop], [-t / 2, h]]);
}

french_cleat_rail();
