// A feeder base with a seed tray that slides out the front, the start of
// the feeder_tray_detent eval (docs/EVAL.md).
include <.clay/clay.scad>

// Which part to render
part = "frame"; // [frame, tray]

/* [Tray] */
// Tray width (X)
tray_w = 120; // [60:1:200]
// Tray depth (Y)
tray_d = 110; // [60:1:200]
// Tray height
tray_h = 14; // [8:1:40]
// Tray wall and floor
tray_wall = 2; // [1.2:0.2:4]

/* [Frame] */
// Floor thickness
floor_t = 4; // [2:0.5:8]
// Side and back wall thickness
wall = 4; // [2:0.5:8]
// How far the lips reach over the tray's side walls
lip = 4; // [2:0.5:8]
// Lip thickness
lip_t = 3; // [2:0.5:6]
// Gap around the tray
gap = 0.4; // [0.2:0.05:1]

/* [Hidden] */
in_w = tray_w + 2 * gap;
frame_w = in_w + 2 * wall;
frame_d = tray_d + gap + wall;
wall_h = floor_t + tray_h + gap + lip_t;

if (part == "frame") clay_anchor("tray", [0, -frame_d / 2 + tray_d / 2, floor_t]);

module frame() {
  translate([-frame_w / 2, -frame_d / 2, 0]) cube([frame_w, frame_d, floor_t]);
  for (s = [-1, 1]) {
    // side wall, then the lip over the tray's edge
    translate([s > 0 ? in_w / 2 : -frame_w / 2, -frame_d / 2, 0]) cube([wall, frame_d, wall_h]);
    translate([s > 0 ? in_w / 2 - lip : -in_w / 2, -frame_d / 2, wall_h - lip_t])
      cube([lip, frame_d, lip_t]);
  }
  translate([-frame_w / 2, frame_d / 2 - wall, 0]) cube([frame_w, wall, wall_h]);
}

module tray() {
  difference() {
    translate([-tray_w / 2, -tray_d / 2, 0]) cube([tray_w, tray_d, tray_h]);
    translate([-tray_w / 2 + tray_wall, -tray_d / 2 + tray_wall, tray_wall])
      cube([tray_w - 2 * tray_wall, tray_d - 2 * tray_wall, tray_h]);
  }
}

if (part == "frame") frame();
else tray();
