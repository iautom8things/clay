// title: Track saw guide rail end
// role: fixture
// description: The end of a Festool or Makita style track saw guide rail.
// notes: Lying flat, rib up: one cross-section extruded along X. A typical profile (about 185 mm wide, 5 mm plate, guide rib 15 x 8) with the rubber splinter strip on the -Y edge. Approximate: the user's rail hasn't been measured, so measure it and set the params.

module track_saw_guide_rail_end(
    // Length of rail modelled from the end
    length = 200,
    // Rail width, not counting the splinter strip
    width = 185,
    // Base plate thickness, anti-slip strips included
    thickness = 5,
    // Guide rib width
    rib_width = 15,
    // Guide rib height above the plate
    rib_height = 8,
    // Guide rib centre, measured from the back (+Y) edge
    rib_offset = 60,
    // Splinter strip width past the front (-Y) edge
    splinter = 4
) {
    rc = width / 2 - rib_offset;
    t = thickness;
    profile = [[-width / 2 - splinter, 0], [width / 2, 0], [width / 2, t],
               [rc + rib_width / 2, t], [rc + rib_width / 2 - 1, t + rib_height],
               [rc - rib_width / 2 + 1, t + rib_height], [rc - rib_width / 2, t],
               [-width / 2, t], [-width / 2, 1.5], [-width / 2 - splinter, 1.5]];
    translate([-length / 2, splinter / 2, 0]) rotate([90, 0, 90]) linear_extrude(length) polygon(profile);
}

track_saw_guide_rail_end();
