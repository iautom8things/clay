include <compliant/compliant.scad>
include <.clay/clay.scad>
use <football_trophy.scad>

// Rows A/B/C: legacy control, intermediate return, revised trophy.
// Each row has U/D/S sockets and three identical pins lying on their flats.
part = "plate";
variant = 2;
orientation = "up";
$fn = 64;
function coupon_pin(v) = v == 0 ? cp_snap_pin() :
  cp_snap_pin(depth = 13, bend = 0.5, ret = v == 1 ? 65 : 75, seat_clear = 0.4);

module socket(v, direction) {
  P = coupon_pin(v);
  height = cp_get(P, "depth") + 2;
  name = part == "socket" ? "socket" : "";
  if (direction == "sloped") trophy_stand_socket_sample(P, name = name);
  else difference() {
    cube([16, 12, height]);
    cp_snap_pin_socket(P, at = [8, 6, direction == "up" ? height : 0],
                       rot = direction == "up" ? [180, 0, 0] : [0, 0, 0], name = name);
  }
  translate([1, 0.05, 1]) rotate([90, 0, 0]) linear_extrude(0.45)
    text(str(["A", "B", "C"][v], direction == "up" ? "U" : direction == "down" ? "D" : "S"), size = 2.4);
}

if (part == "pin") cp_snap_pin_part(coupon_pin(variant));
else if (part == "socket") socket(variant, orientation);
else for (v = [0 : 2]) {
  for (i = [0 : 2]) {
    translate([i * 20, v * 28, 0]) socket(v, ["up", "down", "sloped"][i]);
    translate([76, v * 28 + 3.5 + i * 8, 1.75]) rotate([0, 90, 0]) cp_snap_pin_part(coupon_pin(v));
  }
}
