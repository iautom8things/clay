$fn = 32;
full_part = 1;
clearance = 0.3;
length = full_part ? 80 : 30;
module tray() {
  difference() {
    cube([length, 45, 14]);
    translate([2, 2, 2]) cube([length-4, 41, 14]);
    translate([length-3, 17, 8]) cube([4, 11, 4]);
  }
}
tray();
translate([0, 52, 0]) {
  cube([length, 45, 2]);
  translate([length-14, 17+clearance, 2]) cube([12, 10-2*clearance, 2]);
  translate([length-3, 17+clearance, 2])
    rotate([90,0,0]) linear_extrude(10-2*clearance)
      polygon([[0,0],[3,0],[0,3]]);
}

full_part=1;clearance=0.3;
