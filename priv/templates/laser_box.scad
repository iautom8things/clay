// title: Laser-cut box
// description: A finger-jointed box cut from flat sheet: a bottom, four walls and an optional lift-off lid, each a laser part, assembled in the view.
// notes: One laser part per panel, all from this file: <id>_bottom (the root, at the origin) and <id>_front, _back, _left, _right (and _lid with lid = 1), each made with defines {"panel": name} and pinned to the bottom's anchor of that name, so the walls follow every slider. Outer size width x depth x height, true size: Clay offsets the cuts for the kerf, and the fingers interlock exactly, so with a measured sheet (laser_materials) they press together; glue them. The walls glue to the bottom; the lid rests on the walls' top fingers and lifts off (check_assembly asks whether to glue it). A panel's own frame is the sheet lying flat with its outside face up, which is the face the laser engraves: lid_text goes on the lid, front_text on the front. lid is decided when the box is made: to add a lid later, add an object <id>_lid with source this file and defines {"panel": "lid"}, laser like the others, pinned to <id>_bottom at anchor lid, and set lid = 1. Frame: the box sits on z = 0, centred in X and Y, the front at -Y.
// laser: basswood_3
// panels: bottom; front@front glue bottom; back@back glue bottom; left@left glue bottom; right@right glue bottom; lid@lid rests front if lid
include <.clay/clay.scad>

/* [Size] */
// Outside width, along X
width = 120; // [30:1:600]
// Outside depth, along Y
depth = 80; // [30:1:400]
// Outside height
height = 60; // [20:1:400]

/* [Joints] */
// Finger width the edges aim for (each edge gets an odd number of them)
finger = 10; // [4:0.5:40]
// A lid that lifts off the walls' top fingers (1), or an open top (0)
lid = 1; // [0:1:1]

/* [Engraving] */
// Text engraved on the lid, centred
lid_text = "";
// Text engraved on the front, centred
front_text = "";
// Height of the engraved text
text_size = 14; // [4:1:60]

// Fixtures it carves: none
holds = [];

/* [Hidden] */
// Which panel this object is: Clay passes it with -D through the object's defines.
panel = "bottom";
$fs = 0.3;
$fa = 3;
t = clay_sheet();
// How much wider a notch is than the finger it takes: 0 for an exact press fit.
play = clay_slot("press") - t;

clay_anchor("front", [0, -depth / 2 + t, 0], [90, 0, 0]);
clay_anchor("back", [0, depth / 2 - t, 0], [90, 0, 180]);
clay_anchor("left", [-width / 2 + t, 0, 0], [90, 0, -90]);
clay_anchor("right", [width / 2 - t, 0, 0], [90, 0, 90]);
clay_anchor("lid", [0, 0, height - t], [0, 0, 0]);

// An odd number of fingers, so both ends of an edge belong to the same panel.
function fingers(l) = let (k = max(1, floor(l / finger))) k % 2 == 1 ? k : k - 1;

// The notches along an edge from [0, 0] to [l, 0], cut t deep into +Y: the segments this
// panel doesn't own. `ends` owns the even segments, both ends included.
module notches(l, ends) {
  n = fingers(l);
  s = l / n;
  e = 0.01;
  for (i = [0 : n - 1])
    if ((i % 2 == 0) != ends)
      translate([i * s - play / 2, -e]) square([s + play, t + e]);
}

// A w x h panel with its corner at the origin; each edge is "own" (owns its ends),
// "other" (the panel it meets owns them) or "plain" (no joint). Edges: bottom, right, top, left.
module panel_2d(w, h, edges) {
  difference() {
    square([w, h]);
    if (edges[0] != "plain") notches(w, edges[0] == "own");
    if (edges[1] != "plain") translate([w, 0]) rotate(90) notches(h, edges[1] == "own");
    if (edges[2] != "plain") translate([w, h]) rotate(180) notches(w, edges[2] == "own");
    if (edges[3] != "plain") translate([0, h]) rotate(-90) notches(h, edges[3] == "own");
  }
}

top = lid == 1 ? "own" : "plain";

// The corners belong to the front and back: they own both ends of every edge, the
// sides own the ends of their bottom and top edges, the bottom and lid own none.
if (panel == "bottom" || panel == "lid") {
  clay_cut() translate([-width / 2, -depth / 2]) panel_2d(width, depth, ["other", "other", "other", "other"]);
  if (panel == "lid" && lid_text != "")
    clay_engrave() text(lid_text, size = text_size, halign = "center", valign = "center");
} else if (panel == "front" || panel == "back") {
  clay_cut() translate([-width / 2, 0]) panel_2d(width, height, ["own", "own", top, "own"]);
  if (panel == "front" && front_text != "")
    clay_engrave() translate([0, height / 2]) text(front_text, size = text_size, halign = "center", valign = "center");
} else if (panel == "left" || panel == "right") {
  clay_cut() translate([-depth / 2, 0]) panel_2d(depth, height, ["own", "other", top, "other"]);
} else {
  echo(str("laser_box: no panel ", panel, " (bottom, front, back, left, right, lid)"));
}
