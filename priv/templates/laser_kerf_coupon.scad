// title: Laser kerf and fit coupon
// description: A 100 mm strip with seven labelled test slots and a tab: measure it and try the slots to tune laser-cut joints.
// notes: A laser test cut from the sheet the design uses (laser test: true, cut first). Ask the user to measure the sheet with calipers first and record it (laser_materials thickness), so the slots are cut around the real thickness. Then they measure the strip's length with calipers (laser_materials length: the kerf comes from it) and push the tab into each slot: the narrowest slot it goes into with a firm push is press, the first it slides into by hand is slip, the first loose one is free. Each slot is engraved with the mm it adds to the thickness; record those offsets (laser_materials press, slip, free). Frame: the strip lies along X from x = 0 to 100, its slots open upward; the tab lies below it.
// laser: basswood_3
include <.clay/clay.scad>

/* [Coupon] */
// How deep each test slot reaches into the strip
slot_depth = 10; // [6:1:16]
// Height of the slot labels
label_size = 3; // [2.5:0.5:5]

// Fixtures it carves: none
holds = [];

/* [Hidden] */
$fs = 0.2;
$fa = 2;
strip_l = 100;
strip_h = slot_depth + 12;
offsets = [-0.15, -0.1, -0.05, 0, 0.05, 0.1, 0.2];
t = clay_sheet();
tab = [40, 12];
gap = 6;

function slot_x(i) = strip_l * (i + 1) / (len(offsets) + 1);

clay_cut() {
  difference() {
    square([strip_l, strip_h]);
    for (i = [0 : len(offsets) - 1])
      translate([slot_x(i) - (t + offsets[i]) / 2, strip_h - slot_depth])
        square([t + offsets[i], slot_depth + 1]);
  }
  translate([(strip_l - tab[0]) / 2, -gap - tab[1]]) square(tab);
}

clay_engrave() {
  for (i = [0 : len(offsets) - 1])
    translate([slot_x(i), strip_h - slot_depth - 1.5])
      text(offsets[i] == 0 ? "0" : str(offsets[i] > 0 ? "+" : "", offsets[i]), size = label_size,
           halign = "center", valign = "top");
  translate([3, 2]) text(str("t ", t), size = label_size * 0.9, valign = "bottom");
  translate([strip_l / 2, -gap - tab[1] / 2])
    text("TAB", size = label_size, halign = "center", valign = "center");
}
