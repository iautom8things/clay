// title: Gridfinity bin
// description: A standard gridfinity bin, solid with a snug pocket for each tool it holds, or an open bin when it holds nothing.
// notes: Frame: feet on z = 0, the pocket anchor over the origin. units_x = 0 and units_y = 0 (the default) size it to the smallest whole units that hold its tools' boxes with their clearance, min_wall to the stacking lip and room for each finger scoop, and centre it on them; the render says the size it picked, and 1 x 1 when it holds nothing yet. With units set, it is centred on the origin. Anchors: pocket (at the origin, the pocket floor: pocket_depth below the top surface or deeper for a taller tool; pin held tools there, traced tools keep their layout around it) and top (the top surface centre). fill = auto makes it solid with pockets when holds lists something and an open bin otherwise. Pockets open straight up from each tool's lowest point, so tools need no motion. Pockets closer than min_wall merge into one, since a thinner wall wouldn't print. Pockets are as deep as the tallest held tool (less proud) when that's deeper than pocket_depth, and the bin grows past height_units when it must, so no tool stands above the top surface unless proud allows it; the render says when it grew. Finger scoops point away from the other tools and stay min_wall clear of their pockets. Prints as modelled with no support: printability notes the short bridge between neighbouring feet, part of the standard gridfinity foot, which prints fine.

// Dimensions follow the gridfinity spec as gridfinity-rebuilt-openscad implements
// it (github.com/kennetek/gridfinity-rebuilt-openscad, src/core/standard.scad,
// after https://gridfinity.xyz/specification/):
// - 42 mm grid; a bin is 0.5 mm smaller (41.5 mm per unit) with 3.75 mm corners.
// - Height units of 7 mm, from the bottom of the feet to the top of the wall;
//   the stacking lip adds 4.4 mm above that.
// - Foot profile, bottom up: 0.8 mm at 45°, 1.8 mm straight, 2.15 mm at 45°
//   (4.75 mm), then a 2.25 mm bridge ties the feet together: a 7 mm base.
// - Stacking lip, up from its inner edge: 0.7 mm at 45°, 1.8 mm straight, 1.9 mm
//   at 45° to the outer wall, with a 1.2 mm straight support below the edge.
// - Magnets: 6 x 2 mm in 6.5 x 2.4 mm holes, 26 mm apart in each cell.

include <.clay/clay.scad>

holds = [];  // fixture ids this part carves negative space for

/* [Size] */
// Width in 42 mm grid units; 0 makes it the smallest that fits the tools it holds
units_x = 0; // [0:1:10]
// Depth in 42 mm grid units; 0 makes it the smallest that fits the tools it holds
units_y = 0; // [0:1:10]
// Height in 7 mm units, from the bottom of the feet to the top of the wall; the bin grows taller when a held tool needs it
height_units = 3; // [2:1:20]

/* [Bin] */
// Stacking lip: 1 = on, 0 = off
lip = 1; // [0:1:1]
// Holes for 6 x 2 mm magnets under each cell: 1 = on, 0 = off
magnets = 0; // [0:1:1]
// auto: solid with pockets when it holds something, else an open bin
fill = "auto"; // [auto, solid, open]
// Wall thickness of an open bin
wall_t = 1.2; // [0.8:0.1:2.6]

/* [Pockets] */
// How deep held tools sit below the top surface; deeper when a tool is taller (see proud)
pocket_depth = 10; // [1:0.5:130]
// How far a held tool may stand above the top surface; 0 keeps every tool inside the bin
proud = 0; // [0:1:100]
// Thinnest wall between two pockets: closer pockets merge into one
min_wall = 1.6; // [0.8:0.1:5]
// Finger scoop beside each pocket: 1 = on, 0 = off
finger_scoops = 1; // [0:1:1]
// Finger scoop width
scoop_w = 20; // [8:1:40]

/* [Hidden] */
$fa = 6;
$fs = 0.5;

pitch = 42;
unit_h = 7;
outer_r = 3.75;
// The foot as [z, corner radius] rings around corners 17 mm from the cell's centre,
// tapering 0.5 mm into the body so the union has no coincident faces.
foot = [[0, 0.8], [0.8, 1.6], [2.6, 1.6], [4.75, 3.75], [5.25, 3.25]];
foot_top = 4.75;
base_h = 7;
floor_t = 1.2;  // under a pocket, above the feet
magnet_d = 6.5;
magnet_h = 2.4;
magnet_spacing = 26;

boxes = [for (id = holds) clay_box(id)];
// A box's height doesn't move with the pocket anchor, so the anchor may depend on it.
heights = [for (b = boxes) is_undef(b) ? 0 : b[1][2] - b[0][2]];
tallest = max(concat([0], heights));

solid = fill == "solid" || (fill == "auto" && len(holds) > 0);

// Auto size: the span along axis k of every held tool with its clearance, plus
// scoop_w / 2 past its + side across it when it gets a finger scoop. The bin
// leaves min_wall from that to the stacking lip's inner edge, 2.6 mm in, and
// centres on it, so it wraps its tools as tightly as whole units allow.
clearances = [for (id = holds) let (c = clay_clearance(id)) is_undef(c) ? 0 : c];
function across(b) = b[1][0] - b[0][0] >= b[1][1] - b[0][1] ? 1 : 0;
function span(k) = let (r = [for (i = [0 : 1 : len(boxes) - 1]) if (!is_undef(boxes[i]))
        let (b = boxes[i], c = clearances[i], s = solid && finger_scoops == 1 && k == across(b) ? scoop_w / 2 : 0)
            [b[0][k] - c, b[1][k] + c + s]])
    len(r) == 0 ? undef : [min([for (x = r) x[0]]), max([for (x = r) x[1]])];
spans = [span(0), span(1)];
units = [for (k = [0, 1]) let (u = k == 0 ? units_x : units_y)
    u > 0 ? u : is_undef(spans[k]) ? 1 : max(1, ceil((spans[k][1] - spans[k][0] + 2 * (min_wall + 2.6) + 0.5) / pitch - 1e-6))];
centre = [for (k = [0, 1]) (k == 0 ? units_x : units_y) > 0 || is_undef(spans[k]) ? 0 : (spans[k][0] + spans[k][1]) / 2];
if (units_x == 0 || units_y == 0)
    echo(str("Sized to ", units[0], " x ", units[1], " units (", units[0] * pitch - 0.5, " x ", units[1] * pitch - 0.5,
             " mm) for what it holds", max(units) > 5 ? ": wider than 5 units doesn't fit the X1C's bed" :
             max(units) > 4 ? ": wider than 4 units doesn't fit the A1 mini's bed" : "", "."));
size = units * pitch - [0.5, 0.5];
depth = max(pocket_depth, tallest - proud);
// The shortest bin that keeps its tallest tool within proud of the top: sunk in a pocket
// over the floor on the feet, or standing on an open bin's floor below its wall's top.
need = solid ? foot_top + floor_t + tallest - proud + (lip ? 1.2 : 0) : base_h + tallest - proud;
grown = max(height_units, ceil(need / unit_h - 1e-6));
if (grown > height_units)
    echo(str("Grew to ", grown, " height units (", grown * unit_h, " mm): height_units = ", height_units,
             " is too short for ", holds[search(tallest, heights)[0]], ", ", tallest,
             " mm tall. proud lets tools stand above the top instead."));

wall_top = grown * unit_h;
lip_top = wall_top + 4.4 - 0.4;  // the lip's knife edge cut to a 0.4 mm flat
top_z = !solid ? base_h : lip ? wall_top - 1.2 : wall_top;
floor_z = solid ? max(top_z - depth, foot_top + floor_t) : base_h;

clay_anchor("pocket", [0, 0, floor_z]);
clay_anchor("top", [centre[0], centre[1], top_z]);

cells = [for (i = [0 : units[0] - 1], j = [0 : units[1] - 1])
    [(i - (units[0] - 1) / 2) * pitch, (j - (units[1] - 1) / 2) * pitch]];
corner = size / 2 - [outer_r, outer_r];

// A rounded-rectangle ring at height z: arcs of radius r centred at c ± h.
function ring(c, h, r, z, k = 6) = [for (q = [0 : 3])
    let (sx = q == 0 || q == 3 ? 1 : -1, sy = q < 2 ? 1 : -1)
    for (i = [0 : k]) let (a = q * 90 + i * 90 / k)
        [c[0] + sx * h[0] + r * cos(a), c[1] + sy * h[1] + r * sin(a), z]];

// One closed shell per centre, through rings `levels` ([z, r]) around corners c ± h.
// All of them are one polyhedron, so N cells cost one CSG operation.
module stacks(centres, h, levels, k = 6) {
    n = 4 * (k + 1);
    nl = len(levels);
    pts = [for (c = centres) for (l = levels) each ring(c, h, l[1], l[0], k)];
    faces = [for (s = [0 : len(centres) - 1]) let (b = s * nl * n) each concat(
        [[for (i = [0 : n - 1]) b + i]],
        [for (l = [0 : nl - 2]) for (i = [0 : n - 1]) let (o = b + l * n, u = o + n)
            [o + i, u + i, u + (i + 1) % n, o + (i + 1) % n]],
        [[for (i = [n - 1 : -1 : 0]) b + (nl - 1) * n + i]])];
    polyhedron(pts, faces, convexity = 4);
}

// The inside, as [z, inset from the outer wall] rings: the lip's profile and, in an
// open bin, the wall and the 45° support under the lip. Ends above the top.
function cavity() = concat(
    solid ? [[top_z, 2.6]] :
        lip ? [[base_h, wall_t], [wall_top - 1.2 - (2.6 - wall_t), wall_t], [wall_top - 1.2, 2.6]]
            : [[base_h, wall_t]],
    lip ? [[wall_top, 2.6], [wall_top + 0.7, 1.9], [wall_top + 2.5, 1.9], [wall_top + 5, -0.6]]
        : [[wall_top + 1, wall_t]]);

// The same rings as the feet, so their outer edges meet the body's exactly.
module body() {
    stacks([[0, 0]], corner, [[foot_top, outer_r], [lip ? lip_top : wall_top, outer_r]]);
    stacks(cells, [17, 17], foot);
}

function circle_path(c, r, n = 24) = [for (i = [0 : n - 1]) let (a = i * 360 / n)
    c + r / cos(180 / n) * [cos(a), sin(a)]];

// Every magnet hole in one multi-path extrusion.
module magnet_holes() {
    cs = [for (c = cells, sx = [-1, 1], sy = [-1, 1]) c + [sx, sy] * magnet_spacing / 2];
    translate([0, 0, -0.01]) linear_extrude(magnet_h + 0.01)
        polygon([for (c = cs) each circle_path(c, magnet_d / 2)],
                [for (k = [0 : len(cs) - 1]) [for (v = [0 : 23]) k * 24 + v]]);
}

// Inside the stacking lip's narrowest point, 2.6 mm in from the outer wall.
lip_inset = 2.6;
inner = size - 2 * [lip_inset, lip_inset];

module inside() {
    offset(r = outer_r - lip_inset) square(size - 2 * [outer_r, outer_r], center = true);
}

// Pockets closer than this merge, and scoops keep this far from other pockets: min_wall,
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
module outlines(below, top) {
    for (z = levels) if (z < below)
        translate([0, 0, z]) linear_extrude(top - z)
            offset(r = -merge_gap / 2) offset(delta = merge_gap / 2 + 0.01)
                for (i = [0 : 1 : len(holds) - 1]) if (floors[i] < z + 0.001) projection() clay_negative(holds[i]);
}

// Room beside tool i toward [[+x, -x], [+y, -y]]: to the lip's inner edge, or to another
// held tool's box standing where a scoop that way would go.
function room(i) = let (b = boxes[i], c = (b[0] + b[1]) / 2)
    [for (k = [0, 1]) [for (s = [1, -1]) min(concat(
        [inner[k] / 2 - s * ((s > 0 ? b[1][k] : b[0][k]) - centre[k])],
        [for (j = [0 : 1 : len(boxes) - 1]) let (o = boxes[j])
            if (j != i && !is_undef(o) && abs((o[0][1 - k] + o[1][1 - k]) / 2 - c[1 - k]) < (o[1][1 - k] - o[0][1 - k] + scoop_w) / 2
                && (s > 0 ? o[1][k] > b[1][k] : o[0][k] < b[0][k]))
                s > 0 ? o[0][k] - b[1][k] : b[0][k] - o[1][k]]))]];

// Where tool i's scoop runs, from inside its outline to past its edge: across the tool
// (along Y for a tool longer in X) toward the side with more room, or along it when
// that has more room and across has under 3 mm. A tool narrower than the scoop gets it
// moved off its far side.
function scoop_ends(i) = let (
    b = boxes[i], c = [(b[0][0] + b[1][0]) / 2, (b[0][1] + b[1][1]) / 2], r = room(i),
    across = b[1][0] - b[0][0] >= b[1][1] - b[0][1] ? 1 : 0,
    k = max(r[across]) >= 3 || max(r[across]) >= max(r[1 - across]) ? across : 1 - across,
    dir = (k == 1 ? [0, 1] : [1, 0]) * (r[k][0] >= r[k][1] ? 1 : -1),
    half = (b[1][k] - b[0][k]) / 2, inset = max(0, scoop_w / 2 - half))
    [c + dir * inset, c + dir * max(half, inset)];

// Down to the tool's lowest point.
module finger_scoop(i) {
    depth = max(1, top_z - boxes[i][0][2]);
    hull() for (p = scoop_ends(i))
        translate([p[0], p[1], top_z]) scale([scoop_w / 2, scoop_w / 2, depth]) sphere(1, $fn = 24);
}

// Inside the lip, so a scoop never opens the wall or the stacking lip, and merge_gap
// clear of the other tools' outlines and the scoops before it, so it leaves no sliver.
module scoop_room(i) {
    difference() {
        translate(centre) inside();
        offset(delta = merge_gap) {
            for (j = [0 : 1 : len(holds) - 1]) if (j != i) projection() clay_negative(holds[j]);
            for (j = [0 : 1 : i - 1]) if (!is_undef(boxes[j]))
                hull() for (p = scoop_ends(j)) translate(p) circle(scoop_w / 2);
        }
    }
}

difference() {
    translate(centre) body();
    translate(centre) if (!solid || lip) stacks([[0, 0]], corner, [for (l = cavity()) [l[0], outer_r - l[1]]]);
    translate(centre) if (magnets == 1) magnet_holes();
    for (id = holds) clay_negative(id);
    outlines(top_z, lip_top + 1);
    if (solid && finger_scoops == 1) for (i = [0 : 1 : len(holds) - 1]) if (!is_undef(boxes[i]))
        intersection() {
            finger_scoop(i);
            translate([0, 0, base_h]) linear_extrude(lip_top) scoop_room(i);
        }
}
