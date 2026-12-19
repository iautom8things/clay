// Tolerance coupon, peg: a 6 mm peg on a handle. Push it into each hole of
// tolerance_holes, upright and through the wall; the plugin's guide says how to read it.
nominal = 6; // [3:0.5:12]
peg_h = 8; // [5:20]
chamfer = 0.5;
tag = "6.00";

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

module peg() {
  // One profile, turned once: the peg with a chamfered tip.
  r = nominal / 2;
  rotate_extrude($fn = 128) polygon([[0, 0], [r, 0], [r, peg_h - chamfer], [r - chamfer, peg_h], [0, peg_h]]);
}

translate([0, 0, 0]) {
  difference() {
    linear_extrude(2.4) _plate(_rounded([30, nominal + 6], 3), []);
    translate([0, 0, 2.4 - 0.6]) linear_extrude(0.61) _labels([tag], [20], (nominal + 6) / 2, 3.2);
  }
  translate([nominal / 2 + 3, (nominal + 6) / 2, 2.39]) peg();
}
