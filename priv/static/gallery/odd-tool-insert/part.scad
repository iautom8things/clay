length = 250;
width = 190;
height = 14;
module insert() {
  difference() {
    cube([length, width, height]);
    translate([8, 10, 3]) linear_extrude(height)
      polygon([[0,0],[200,0],[200,34],[82,34],[82,52],[0,52]]);
    translate([8, 78, 3]) cube([166, 36, height]);
    translate([8, 136, 3]) cube([208, 36, height]);
  }
}
insert();

height=14;
