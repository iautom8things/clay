// title: Folding hex key set
// role: fixture
// description: A fold-up hex key set with the keys folded in.
// notes: Lying on one side plate. A stadium-shaped handle along X: two side plates, the key pack between them, pivot screws at both ends and the short legs of the keys stepping up in size along the spine (+Y).

module hex_key_set(
    // Handle length
    length = 110,
    // Handle height, belly to spine
    height = 30,
    // Handle thickness, plate to plate
    thickness = 28,
    // Side plate thickness
    plate = 3,
    // Number of keys
    key_count = 8
) {
    $fa = 6; $fs = 0.8;
    r = height / 2;
    head = 1.2;           // pivot screw heads stand this proud of each plate
    px = length / 2 - r;
    inner = thickness - 2 * plate;
    pitch = inner / key_count;
    function z0(i) = plate + (i + 0.1) * pitch;
    function z1(i) = plate + (i + 0.9) * pitch;
    function rise(i) = 1.5 + 5 * i / max(1, key_count - 1);
    // key legs as one stepped outline in (Y, Z), extruded along X
    legs = concat([[r - 4, plate]],
                  [for (i = [0 : key_count - 1]) each [
                      [r - 2, z0(i)], [r + rise(i), z0(i)], [r + rise(i), z1(i)], [r - 2, z1(i)]]],
                  [[r - 4, thickness - plate]]);

    // the key legs stick up past the spine; shift so the bounding box is centred
    translate([0, -rise(key_count - 1) / 2, 0]) {
        translate([0, 0, head]) {
            linear_extrude(plate) hex_key_set_plan(px, r, 0);
            translate([0, 0, thickness - plate]) linear_extrude(plate) hex_key_set_plan(px, r, 0);
            translate([0, 0, plate - 0.5]) linear_extrude(inner + 1) hex_key_set_plan(px, r, 1.5);
            translate([px - 6, 0, 0]) rotate([90, 0, 90]) linear_extrude(8) polygon(legs);
        }
        for (x = [-px, px]) translate([x, 0, 0]) cylinder(d = 9, h = thickness + 2 * head);
    }
}

module hex_key_set_plan(px, r, inset) {
    offset(delta = -inset) hull() {
        translate([-px, 0]) circle(r);
        translate([px, 0]) circle(r);
    }
}

hex_key_set();
