// Tolerance coupon, holes: round 6 mm holes at per-side clearances, upright
// in the plate and lying down (as teardrops, the way Clay cuts horizontal holes)
// through the wall behind it. The label under each pair is its clearance per side
// in mm. Push tolerance_pegs into each; the plugin's guide says how to read it.
nominal = 6; // [3:0.5:12]
gaps = [0, 0.05, 0.1, 0.15, 0.2, 0.25, 0.3, 0.4];
labels = ["0", ".05", ".10", ".15", ".20", ".25", ".30", ".40"];
tag = "PLA";
plate_h = 4; // [3:0.5:10]
wall_t = 4; // [3:0.5:10]
deboss = 0.6;

// One polygon: a rounded rectangle with round holes as extra paths.
function _circle(c, r, n = 96) = [for (k = [0 : n - 1]) c + r * [cos(360 * k / n), sin(360 * k / n)]];
function _rounded(size, r, n = 12) = [
  for (q = [[size[0] - r, size[1] - r, 0], [r, size[1] - r, 90], [r, r, 180], [size[0] - r, r, 270]])
    for (k = [0 : n]) [q[0] + r * cos(q[2] + 90 * k / n), q[1] + r * sin(q[2] + 90 * k / n)]
];
// A circle with a 45 degree point up (+Y), as Clay cuts horizontal holes.
function _teardrop(c, r, n = 96) = concat(
  [c + [0, r * sqrt(2)]],
  [for (k = [0 : n]) let (a = 135 + 270 * k / n) c + r * [cos(a), sin(a)]]
);
module _plate(outline, holes) {
  starts = [for (i = [0 : len(holes)]) len(outline) + (i == 0 ? 0 : len([for (j = [0 : i - 1]) each holes[j]]))];
  polygon(
    points = concat(outline, [for (h = holes) each h]),
    paths = concat([[for (k = [0 : len(outline) - 1]) k]],
                   [for (i = [0 : len(holes) - 1]) [for (k = [0 : len(holes[i]) - 1]) starts[i] + k]]));
}
module _labels(texts, xs, y, size) {
  for (i = [0 : len(texts) - 1])
    translate([xs[i], y]) text(texts[i], size = size, halign = "center", valign = "center", font = "Liberation Sans:style=Bold");
}

n = len(gaps);
pitch = nominal + 2 * max(gaps) + 3;
len_x = n * pitch + 2;
hole_y = 2.5 + nominal / 2 + max(gaps);
label_y = hole_y + nominal / 2 + max(gaps) + 2.6;
wall_y = label_y + 2.6;
depth = wall_y + wall_t;
hole_z = plate_h + nominal / 2 + max(gaps) + 0.8;
wall_h = hole_z + (nominal / 2 + max(gaps)) * sqrt(2) + 1.6;
xs = [for (i = [0 : n - 1]) 1 + pitch * (i + 0.5)];

module holes_plate() {
  // The plate runs into the wall, so only the wall makes the back face.
  outline = _rounded([len_x, wall_y + wall_t / 2], 2);
  difference() {
    union() {
      linear_extrude(plate_h) _plate(outline, [for (i = [0 : n - 1]) _circle([xs[i], hole_y], nominal / 2 + gaps[i])]);
      // The wall, drawn in XZ and stood up along Y.
      translate([0, wall_y + wall_t, 0]) rotate([90, 0, 0]) linear_extrude(wall_t)
        _plate([[0, 0], [len_x, 0], [len_x, wall_h], [0, wall_h]],
               [for (i = [0 : n - 1]) _teardrop([xs[i], hole_z], nominal / 2 + gaps[i])]);
    }
    translate([0, 0, plate_h - deboss]) linear_extrude(deboss + 0.01) _labels(labels, xs, label_y, 3);
    translate([0, 0, wall_h - deboss]) linear_extrude(deboss + 0.01) _labels([tag], [len_x / 2], wall_y + wall_t / 2, 2.6);
  }
}

holes_plate();
