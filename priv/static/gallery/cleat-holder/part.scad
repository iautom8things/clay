$fn = 48;
width = 64;
chuck = 44;
rail = 19.05;
module cleat_holder() {
  difference() {
    union() {
      cube([width, 6, 80]);
      translate([0, 0, 52]) rotate([0, 90, 0])
        linear_extrude(width) polygon([[0, 0], [0, rail], [rail, 0]]);
      translate([0, -55, 0]) cube([width, 55, 8]);
    }
    translate([width/2, -32, -1]) cylinder(d=chuck+2, h=10);
    translate([width/2-14, -56, -1]) cube([28, 24, 10]);
  }
}
cleat_holder();

width=68;rail=19.05;chuck=44;
