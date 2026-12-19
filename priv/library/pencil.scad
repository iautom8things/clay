// title: Carpenter's pencil
// role: fixture
// description: A flat carpenter's pencil.
// notes: Lying on its broad face, length along X, sharpened to a chisel point at +X.

module pencil(
    // Length (7 in)
    length = 178,
    // Width of the broad face
    width = 13,
    // Thickness
    thickness = 7,
    // Lead width
    lead_width = 5,
    // Lead thickness
    lead_thickness = 2,
    // Length of the sharpened end; 0 = unsharpened
    sharpened = 22
) {
    ch = min(1.5, thickness / 3);
    section = [[-width / 2 + ch, -thickness / 2], [width / 2 - ch, -thickness / 2],
               [width / 2, -thickness / 2 + ch], [width / 2, thickness / 2 - ch],
               [width / 2 - ch, thickness / 2], [-width / 2 + ch, thickness / 2],
               [-width / 2, thickness / 2 - ch], [-width / 2, -thickness / 2 + ch]];
    translate([-length / 2, 0, thickness / 2]) {
        rotate([90, 0, 90]) linear_extrude(length - sharpened) polygon(section);
        if (sharpened > 0) hull() {
            translate([length - sharpened - 0.01, 0, 0]) rotate([90, 0, 90])
                linear_extrude(0.01) polygon(section);
            translate([length - 0.01, 0, 0]) rotate([90, 0, 90])
                linear_extrude(0.01) square([lead_width, lead_thickness], center = true);
        }
    }
}

pencil();
