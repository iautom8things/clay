// A spice shelf too long for the A1 mini, the start of the split eval (docs/EVAL.md).

/* [Shelf] */
// Length (X)
len_x = 300; // [100:5:400]
// Depth front to back (Y)
depth = 80; // [40:1:150]
// Height (Z)
height = 40; // [20:1:80]
// Side and end wall thickness
wall = 10; // [4:0.5:20]
// Floor thickness
floor_t = 15; // [5:0.5:25]
// Rounding of the outside corners
corner_r = 4; // [0:0.5:10]

/* [Hidden] */
$fn = 32;

module rounded(size, r) {
  if (r <= 0) cube(size);
  else
    hull()
      for (x = [r, size[0] - r], y = [r, size[1] - r])
        translate([x, y, 0]) cylinder(r = r, h = size[2]);
}

difference() {
  rounded([len_x, depth, height], corner_r);
  translate([wall, wall, floor_t])
    rounded([len_x - 2 * wall, depth - 2 * wall, height], max(corner_r - wall / 2, 0));
}
