// title: Drawer insert
// description: A tray for a drawer with a snug pocket for each tool it holds, low walls, and each tool's name on the floor.
// notes: Frame: centred on the origin, bottom on z = 0, the floor (where pockets start) at z = base_t. Anchor pocket: the pocket floor at the origin, so traced tools pinned there with their centroid transforms keep the mat layout. inner_w and inner_d are the inside of the walls; the outside is 2 x wall_t more. Pockets open straight up from each tool's lowest point, so tools need no motion. Pockets closer than min_wall merge into one, since a thinner wall wouldn't print. A finger notch points across its tool toward the side with more room (or along it when across has none), away from walls and other tools, and stays min_wall clear of the other pockets. Labels are the held ids with underscores as spaces, raised on the other side of each pocket from its notch (below it when the notch points along X), and on the side with room when only one side has it. Letter strokes thinner than min_wall are thickened. Prints as modelled with no support.

// Pockets: each held tool's negative space, plus its outline carried straight up
// through the floor, so a tool thinner than pocket_depth still lifts out.

include <.clay/clay.scad>

holds = [];  // fixture ids this part carves negative space for

/* [Tray] */
// Inside width, between the walls
inner_w = 200; // [30:1:500]
// Inside depth, between the walls
inner_d = 120; // [30:1:500]
// Wall thickness
wall_t = 2; // [0.8:0.2:6]
// Wall height above the floor
wall_h = 12; // [0:0.5:80]
// Outside corner radius
corner_r = 6; // [0:0.5:40]

/* [Pockets] */
// Floor thickness, where the pockets are cut
base_t = 8; // [1.5:0.5:40]
// How deep held tools sit below the floor
pocket_depth = 5; // [0.5:0.5:38]
// Thinnest wall between two pockets, and the thinnest letter stroke: closer pockets merge into one
min_wall = 1.6; // [0.8:0.1:5]
// Finger notch beside each pocket: 1 = on, 0 = off
finger_notches = 1; // [0:1:1]
// Finger notch width
notch_w = 20; // [8:1:40]

/* [Labels] */
// Each held tool's name raised on the floor beside its pocket, away from its finger notch: 1 = on, 0 = off
labels = 1; // [0:1:1]
// Letter height; strokes thinner than min_wall are thickened, so small letters run bold
label_size = 10; // [4:0.5:20]
// How far the letters stand up
label_h = 0.6; // [0.2:0.1:2]

/* [Hidden] */
$fa = 6;
$fs = 0.5;

outer = [inner_w, inner_d] + 2 * [wall_t, wall_t];
r_out = max(0.01, min(corner_r, outer[0] / 2 - 0.01, outer[1] / 2 - 0.01));
r_in = max(0.01, r_out - wall_t);
floor_z = base_t - pocket_depth;
assert(floor_z >= 1, "pocket_depth leaves less than 1 mm under the pockets: thicken base_t");
top = base_t + wall_h;

clay_anchor("pocket", [0, 0, floor_z]);

boxes = [for (id = holds) clay_box(id)];

module rounded_rect(size, r) {
    offset(r = r) square(size - 2 * [r, r], center = true);
}

module tray() {
    difference() {
        linear_extrude(top) rounded_rect(outer, r_out);
        if (wall_h > 0) translate([0, 0, base_t]) linear_extrude(wall_h + 1) rounded_rect([inner_w, inner_d], r_in);
    }
}

// "chisel_2" reads "chisel 2".
function spaced(s) = chr([for (c = s) c == "_" ? 32 : ord(c)]);

// Pockets closer than this merge, and notches keep this far from other pockets: min_wall,
// and 0.1 mm to spare where the facets of curved tools meet.
merge_gap = min_wall + 0.1;

// Each tool's pocket floor (its lowest point), and those floors once each.
floors = [for (b = boxes) is_undef(b) ? floor_z : b[0][2]];
levels = [for (i = [0 : 1 : len(floors) - 1])
    if (len([for (j = [0 : 1 : i - 1]) if (abs(floors[j] - floors[i]) < 0.001) j]) == 0) floors[i]];

// Each tool's outline carried straight up from its floor, so it lifts out with no
// motion. A wall under min_wall between two outlines, or inside one (between a pair of
// pliers' handles), wouldn't print, so it goes: they merge into one pocket, down to the
// shallower floor. The outline stands 0.01 mm proud of the negative, since faces the
// two shared would leave pinch edges.
module outlines() {
    for (z = levels) if (z < top)
        translate([0, 0, z]) linear_extrude(top - z + 1)
            offset(r = -merge_gap / 2) offset(delta = merge_gap / 2 + 0.01)
                for (i = [0 : 1 : len(holds) - 1]) if (floors[i] < z + 0.001) projection() clay_negative(holds[i]);
}

// Room beside tool i toward [[+x, -x], [+y, -y]], in a lane w wide through its middle:
// to the wall, or to another held tool's box in that lane.
function room(i, w) = let (b = boxes[i], c = (b[0] + b[1]) / 2, half = [inner_w, inner_d] / 2)
    [for (k = [0, 1]) [for (s = [1, -1]) min(concat(
        [half[k] - s * (s > 0 ? b[1][k] : b[0][k])],
        [for (j = [0 : 1 : len(boxes) - 1]) let (o = boxes[j])
            if (j != i && !is_undef(o) && abs((o[0][1 - k] + o[1][1 - k]) / 2 - c[1 - k]) < (o[1][1 - k] - o[0][1 - k] + w) / 2
                && (s > 0 ? o[1][k] > b[1][k] : o[0][k] < b[0][k]))
                s > 0 ? o[0][k] - b[1][k] : b[0][k] - o[1][k]]))]];

// Whether tool i's label has room [above, below] its pocket. A bold letter is about 0.65
// of its height wide.
function label_fits(i) = [for (r = room(i, len(holds[i]) * label_size * 0.65)[1]) r >= label_size + 2 + merge_gap];

// Which way tool i's finger notch points: across the tool (along Y for a tool longer in
// X) toward the side with more room, or along it when that has more room and across
// has under 3 mm. A label takes the other side from a notch above or below it, so when
// only one of those has room for the label, the label gets it.
function notch_dir(i) = let (
    b = boxes[i], r = room(i, notch_w), f = label_fits(i),
    across = b[1][0] - b[0][0] >= b[1][1] - b[0][1] ? 1 : 0,
    side = [for (k = [0, 1]) labels == 1 && k == 1 && f[0] != f[1] ? (f[1] ? 1 : -1) : r[k][0] >= r[k][1] ? 1 : -1],
    free = [for (k = [0, 1]) r[k][side[k] > 0 ? 0 : 1]],
    k = free[across] >= 3 || free[across] >= free[1 - across] ? across : 1 - across)
    (k == 1 ? [0, 1] : [1, 0]) * side[k];

// A label goes on the other side of its pocket from the notch; when the notch takes
// neither side, below, or above when only above has room.
function label_above(i) = let (d = notch_dir(i), f = label_fits(i))
    finger_notches == 1 && d[1] != 0 ? d[1] < 0 : f[0] && !f[1];

// Where tool i's notch runs, from inside its outline to past its edge. A tool narrower
// than the notch gets it moved off its far side.
function notch_ends(i) = let (
    b = boxes[i], c = [(b[0][0] + b[1][0]) / 2, (b[0][1] + b[1][1]) / 2], dir = notch_dir(i),
    half = abs(dir[1]) > 0 ? (b[1][1] - b[0][1]) / 2 : (b[1][0] - b[0][0]) / 2,
    inset = max(0, notch_w / 2 - half))
    [c + dir * inset, c + dir * max(half, inset)];

// Names beside their pockets (label_above), kept inside the walls. A bold stroke is
// about 0.12 of the letter height wide; thinner than min_wall, it grows to it.
module tool_labels() {
    translate([0, 0, base_t - 0.01]) linear_extrude(label_h + 0.01) intersection() {
        rounded_rect([inner_w, inner_d], r_in);
        offset(delta = max(0, min_wall - 0.12 * label_size) / 2)
            for (i = [0 : 1 : len(holds) - 1]) if (!is_undef(boxes[i])) {
                above = label_above(i);
                translate([(boxes[i][0][0] + boxes[i][1][0]) / 2, above ? boxes[i][1][1] + 2 : boxes[i][0][1] - 2])
                    text(spaced(holds[i]), size = label_size, font = "Liberation Sans:style=Bold",
                         halign = "center", valign = above ? "bottom" : "top");
            }
    }
}

// A scoop down to the tool's lowest point.
module finger_notch(i) {
    depth = max(1, base_t - boxes[i][0][2]);
    hull() for (p = notch_ends(i))
        translate([p[0], p[1], base_t]) scale([notch_w / 2, notch_w / 2, depth]) sphere(1, $fn = 24);
}

// Inside the walls, so a notch never cuts through one, and merge_gap clear of the other
// tools' outlines and the notches before it, so it leaves no sliver.
module notch_room(i) {
    difference() {
        rounded_rect([inner_w, inner_d], r_in);
        offset(delta = merge_gap) {
            for (j = [0 : 1 : len(holds) - 1]) if (j != i) projection() clay_negative(holds[j]);
            for (j = [0 : 1 : i - 1]) if (!is_undef(boxes[j]))
                hull() for (p = notch_ends(j)) translate(p) circle(notch_w / 2);
        }
    }
}

difference() {
    union() {
        tray();
        if (labels == 1 && len(holds) > 0) tool_labels();
    }
    for (id = holds) clay_negative(id);
    outlines();
    if (finger_notches == 1) for (i = [0 : 1 : len(holds) - 1]) if (!is_undef(boxes[i]))
        intersection() {
            finger_notch(i);
            translate([0, 0, -1]) linear_extrude(top + 2) notch_room(i);
        }
}
