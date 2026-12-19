// title: Shadow board
// description: A flat board with a snug pocket for each tool it holds, sized around them, optionally hung on your French cleat wall.
// notes: Frame: the board lies face up, back on z = 0, front at z = plate_t, +Y is its top edge. Anchor pocket: the pocket floor at the origin, so traced tools pinned there with their centroid transforms keep the mat layout. With auto_size = 1 the plate wraps the held tools' boxes plus margin (from clay_box; the manual width and height until they have rendered). Pockets open straight up from each tool's lowest point, so tools need no motion; pockets closer than min_wall merge into one, since a thinner wall wouldn't print (hung, space a tool that rests above another farther apart). A pocket's floor is clay_box(id)[0][2] - clay_clearance(id) (magnet holes go under it). A finger notch points across its tool toward the side with more room (or along it when across has none), away from the edge and other tools, never down on a hung board (the pocket's lower wall holds the tool), and stays min_wall clear of the other pockets. With cleat = 1 a 45° hook and lock run along the back of the top edge and the anchor seat (the V at the wall) appears: pin it with `at` onto the french_cleat_rail's seat. Hung, the board stands vertical and a tool stays only while its pocket covers the middle of its thickness (check_fit can't tell), so every pocket is made at least `hold` of its tool's thickness deep and the plate thickens to match; a tool thicker than about 20 mm still wants magnets or a lip. An auto-sized board shorter than its hook grows downward. A hung board has no pose that is free of support for every layout: face down, every pocket floor is a ceiling; standing on its top edge (printability rotate [-90, 0, 0]), each pocket's lower wall is a ceiling as deep as the pocket, which bridges between the pocket's sides for a tool hung upright and needs support under a tool lying across. Try both with printability; face down has the stronger hook. The seat moves with the board's top edge; mated with `at`, the board stays on the rail as it grows.

// Pockets: each held tool's negative space, plus its outline carried straight up
// through the top face, so a tool thinner than pocket_depth still lifts out.
//
// The cleat hook is a common French cleat bracket profile,
// laid along the top edge of the back: a 45° wedge that drops into the rail's V,
// a pocket 19.05 + 0.45 mm deep for the wood, and the board carried up to just
// under the rail above as the lock. The hook sticks out of the back, so with
// cleat = 1 the board prints face down (the stronger hook, but every pocket floor
// needs support) or standing on its top edge (each pocket's lower wall becomes a
// ceiling as deep as the pocket: a short bridge for a tool hung upright, a
// cantilever that needs support for one lying across).

include <.clay/clay.scad>

holds = [];  // fixture ids this part carves negative space for

/* [Plate] */
// Size the plate around the held tools: 1 = on, 0 = use width and height
auto_size = 1; // [0:1:1]
// Border around the tools when auto-sizing
margin = 15; // [3:1:60]
// Plate width when not auto-sizing
width = 200; // [40:1:500]
// Plate height when not auto-sizing
height = 150; // [40:1:500]
// Plate thickness (at least pocket depth + 1 mm; a hung board thickens to deepen its pockets)
plate_t = 10; // [3:0.5:30]
// Corner radius
corner_r = 8; // [0:0.5:40]

/* [Pockets] */
// How deep the tools sit in the plate
pocket_depth = 6; // [0.5:0.5:28]
// Hung on the wall (cleat = 1): each pocket covers at least this share of its tool's thickness, so the tool can't tip out
hold = 0.6; // [0.5:0.05:1]
// Thinnest wall between two pockets: closer pockets merge into one
min_wall = 1.6; // [0.8:0.1:5]
// Finger notch beside each pocket: 1 = on, 0 = off
finger_notches = 1; // [0:1:1]
// Finger notch width
notch_w = 20; // [8:1:40]

/* [Cleat hook] */
// Hook along the back of the top edge for the French cleat wall: 1 = on, 0 = off
cleat = 0; // [0:1:1]
// Thickness of the wood the rails are ripped from (3/4 in)
wood_t = 19.05; // [12:0.05:30]
// Extra pocket depth beyond the wood, so the 45° faces fully mate
cleat_clearance = 0.45; // [0:0.05:2]
// Solid band above the 45° wedge
hook_lip = 12; // [6:0.5:25]
// Carry the board up to just under the rail above so it can't lift off: 1 = on, 0 = off
lock = 1; // [0:1:1]
// Measured gap from the top of a standard hook to the underside of the rail above
gap_above = 21; // [5:0.5:60]
// Room left under the rail above, so it still slides
lock_clearance = 0.5; // [0.2:0.1:3]

/* [Hidden] */
$fa = 6;
$fs = 0.5;

boxes = [for (id = holds) clay_box(id)];
known = [for (b = boxes) if (!is_undef(b)) b];

// Hung, the board stands vertical: a tool rests on its pocket's lower wall, and it
// tips out once its middle is past that wall's edge. Thickness is a box's height,
// which doesn't move with the pocket anchor, so the anchor may depend on it.
thickest = max(concat([0], [for (b = known) b[1][2] - b[0][2]]));
depth = cleat ? max(pocket_depth, hold * thickest) : pocket_depth;
plate = plate_t + depth - pocket_depth;  // the floor under the pockets stays as thick
floor_z = plate - depth;
assert(floor_z >= 1, "pocket_depth leaves less than 1 mm of floor: thicken the plate");

// The plate: around the held tools' boxes, or width x height about the origin.
auto = auto_size == 1 && len(known) > 0;
lo0 = auto ? [min([for (b = known) b[0][0]]), min([for (b = known) b[0][1]])] - [margin, margin]
           : [-width / 2, -height / 2];
hi = auto ? [max([for (b = known) b[1][0]]), max([for (b = known) b[1][1]])] + [margin, margin]
          : [width / 2, height / 2];

// gap_above is measured from a hook top 12.45 mm above the rail's top edge (the
// user's bracket: hook_lip 12 + 0.45 clearance), same as the library rail.
hook_rise = 12.45;
// Flat cut off the wedge's tip, so it never bottoms out in the V before the faces mate.
v_relief = 1;
cd = wood_t + cleat_clearance;               // the board's back stands this far off the wall
hook_top = cd + hook_lip;                    // top of the hook above the V
rail_above = wood_t + hook_rise + gap_above; // underside of the rail above, above the V
top = lock ? rail_above - lock_clearance : hook_top;
assert(!cleat || hook_top < rail_above - lock_clearance,
       "hook_lip is too tall: the hook would hit the rail above");
// An auto-sized board shorter than its hook grows downward: the seat hangs from its
// top edge and the pocket anchor stays put, so neither the tools nor the mate move.
lo = cleat && auto ? [lo0[0], min(lo0[1], hi[1] - top - margin)] : lo0;
assert(!cleat || hi[1] - lo[1] > top, "the board is shorter than its hook: make it taller");
r = max(0.01, min(corner_r, (hi[0] - lo[0]) / 2 - 0.01, (hi[1] - lo[1]) / 2 - 0.01));

clay_anchor("pocket", [0, 0, floor_z]);
// The seat frame (wall y = 0, room -Y, up +Z) turned to lie on the board's back.
if (cleat) clay_anchor("seat", [(lo[0] + hi[0]) / 2, hi[1] - top, -cd], [-90, 0, 0]);

module outline() {
    hull() for (x = [lo[0] + r, hi[0] - r], y = [lo[1] + r, hi[1] - r]) translate([x, y]) circle(r);
}

// Wedge and band in the seat frame (y from the wall toward the room, z up from
// the V), reaching 1 mm into the board for a clean union.
function hook_profile() =
    [[0, v_relief], [0, top], [-cd - 1, top], [-cd - 1, cd], [-cd, cd], [-v_relief, v_relief]];

// Across the whole top edge, trimmed to the board's outline so its ends follow the corners.
module cleat_hook() {
    intersection() {
        translate([(lo[0] + hi[0]) / 2, hi[1] - top, -cd]) rotate([-90, 0, 0]) rotate([90, 0, 90])
            linear_extrude(hi[0] - lo[0] + 2, center = true) polygon(hook_profile());
        translate([0, 0, -cd - 1]) linear_extrude(cd + 2) outline();
    }
}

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
    for (z = levels) if (z < plate)
        translate([0, 0, z]) linear_extrude(plate - z + 1)
            offset(r = -merge_gap / 2) offset(delta = merge_gap / 2 + 0.01)
                for (i = [0 : 1 : len(holds) - 1]) if (floors[i] < z + 0.001) projection() clay_negative(holds[i]);
}

// Room beside tool i toward [[+x, -x], [+y, -y]]: to the plate's edge, or to another
// held tool's box standing where a notch that way would go.
function room(i) = let (b = boxes[i], c = (b[0] + b[1]) / 2)
    [for (k = [0, 1]) [for (s = [1, -1]) min(concat(
        [s > 0 ? hi[k] - b[1][k] : b[0][k] - lo[k]],
        [for (j = [0 : 1 : len(boxes) - 1]) let (o = boxes[j])
            if (j != i && !is_undef(o) && abs((o[0][1 - k] + o[1][1 - k]) / 2 - c[1 - k]) < (o[1][1 - k] - o[0][1 - k] + notch_w) / 2
                && (s > 0 ? o[1][k] > b[1][k] : o[0][k] < b[0][k]))
                s > 0 ? o[0][k] - b[1][k] : b[0][k] - o[1][k]]))]];

// Where tool i's notch runs, from inside its outline to past its edge: across the tool
// (along Y for a tool longer in X) toward the side with more room, or along it when
// that has more room and across has under 3 mm. Never down on a hung board, where the
// pocket's lower wall holds the tool. A tool narrower than the notch gets it moved off
// its far side.
function notch_ends(i) = let (
    b = boxes[i], c = [(b[0][0] + b[1][0]) / 2, (b[0][1] + b[1][1]) / 2], r = room(i),
    across = b[1][0] - b[0][0] >= b[1][1] - b[0][1] ? 1 : 0,
    side = [for (k = [0, 1]) cleat && k == 1 || r[k][0] >= r[k][1] ? 1 : -1],
    free = [for (k = [0, 1]) r[k][side[k] > 0 ? 0 : 1]],
    k = free[across] >= 3 || free[across] >= free[1 - across] ? across : 1 - across,
    dir = (k == 1 ? [0, 1] : [1, 0]) * side[k],
    half = (b[1][k] - b[0][k]) / 2, inset = max(0, notch_w / 2 - half))
    [c + dir * inset, c + dir * max(half, inset)];

// A scoop down to the tool's lowest point.
module finger_notch(i) {
    depth = max(1, plate - boxes[i][0][2]);
    hull() for (p = notch_ends(i))
        translate([p[0], p[1], plate]) scale([notch_w / 2, notch_w / 2, depth]) sphere(1, $fn = 24);
}

// merge_gap clear of the other tools' outlines and the notches before it, so a notch
// leaves no sliver against another pocket.
module notch_room(i) {
    difference() {
        outline();
        offset(delta = merge_gap) {
            for (j = [0 : 1 : len(holds) - 1]) if (j != i) projection() clay_negative(holds[j]);
            for (j = [0 : 1 : i - 1]) if (!is_undef(boxes[j]))
                hull() for (p = notch_ends(j)) translate(p) circle(notch_w / 2);
        }
    }
}

difference() {
    union() {
        linear_extrude(plate) outline();
        if (cleat) cleat_hook();
    }
    for (id = holds) clay_negative(id);
    outlines();
    if (finger_notches == 1) for (i = [0 : 1 : len(holds) - 1]) if (!is_undef(boxes[i]))
        intersection() {
            finger_notch(i);
            translate([0, 0, -1]) linear_extrude(plate + 2) notch_room(i);
        }
}
