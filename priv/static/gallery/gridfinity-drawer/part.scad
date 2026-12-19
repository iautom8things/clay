$fn = 32;
columns = 5;
rows = 4;
pitch = 42;
// One printable tile of a 9 by 7 drawer grid, split for a 256 mm bed.
difference() {
  cube([columns*pitch, rows*pitch, 5]);
  for (x=[0:columns-1], y=[0:rows-1])
    translate([x*pitch+3, y*pitch+3, 1])
      linear_extrude(5) offset(r=2) square([32,32]);
}

columns=5;rows=4;
