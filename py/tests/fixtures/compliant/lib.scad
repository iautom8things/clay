// Split snap pin and its hole, from the football trophy (true mm), parametrized.
// Set pin_d, pin_depth, pin_lip, pin_fit before including; slot_w (the slot between the
// prongs) is optional, 0 draws a solid pin with nothing to bend.
$fn = 48;
pin_slot = is_undef(slot_w) ? 0.36 * pin_d : slot_w;
pin_catch = pin_depth - 1.8 - pin_lip;

module pin_section(rr) intersection() {
  circle(r = rr, $fn = 48);
  square([1.4 * pin_d / 2, 4 * pin_d], center = true);
}
module pin_slice(z, dy, rr) translate([0, dy, z]) linear_extrude(0.01) pin_section(rr);

// One snap end along -Z from z = 0: two prongs split by a slot across y, bulbs shifted out by the lip.
module snap_end() {
  r = pin_d / 2; L = pin_depth;
  difference() {
    union() {
      translate([0, 0, -pin_catch]) linear_extrude(pin_catch + 0.01) pin_section(r);
      for (sg = [-1, 1]) intersection() {
        hull() {
          pin_slice(-pin_catch, 0, r);
          pin_slice(-L + 1.8, sg * pin_lip, r);
          pin_slice(-L + 1.2, sg * pin_lip, r);
          pin_slice(-L, 0, r - 0.3);
        }
        translate([-2 * r, sg > 0 ? 0 : -4 * r, -L - 1]) cube([4 * r, 4 * r, L + 2]);
      }
    }
    if (pin_slot > 0) hull() {
      translate([0, 0, -(1 + pin_slot / 2)]) rotate([0, 90, 0]) cylinder(d = pin_slot, h = 4 * r, center = true, $fn = 24);
      translate([0, 0, -(L + 1)]) cube([4 * r, pin_slot, 0.01], center = true);
    }
  }
}
module double_pin() { snap_end(); mirror([0, 0, 1]) snap_end(); }
module headed_pin() { cylinder(d = pin_d + 3, h = 2); snap_end(); }

// The hole from z = 0 into +z: a neck, then a wider chamber.
module snap_hole(mouth = 0) {
  r = pin_d / 2;
  neck = (r + pin_fit) / cos(180 / 48);
  room = (r + pin_lip + 0.15) / cos(180 / 48);
  rotate_extrude($fn = 48)
    polygon([[0, -0.01 - mouth], [neck + 0.3, -0.01 - mouth], [neck + 0.3, -0.01], [neck, 0.3], [neck, pin_catch - 0.1],
             [room, pin_catch - 0.1], [room, pin_depth + 0.4], [0, pin_depth + 0.4]]);
}
