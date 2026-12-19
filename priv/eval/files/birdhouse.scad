// Farmhouse fence feeder, printed in pieces:
// frame, tray, roof_l, roof_r, mount (the fence plate).
// Assembly frame: back of the house at y = 0, room (front) at -Y, ground at z = 0.
include <.clay/clay.scad>

/* [House] */
// Outer width of the house between the side walls
width = 160; // [100:5:220]
// Depth from the back wall to the front posts
depth = 130; // [80:5:200]
// Height of the eaves (top of the side walls)
eave_h = 120; // [80:5:180]
// Roof pitch
pitch = 45; // [35:1:55]
// Side wall thickness
wall = 3; // [2:0.2:6]
// Back wall thickness
back_t = 4; // [2:0.2:8]

// Thickness of the front gable truss
truss_t = 5; // [3:0.5:8]

/* [Roof] */
// Roof panel thickness
roof_t = 4; // [3:0.2:8]
// Overhang past the side walls
over_side = 35; // [10:1:60]
// Overhang past the front posts
over_front = 50; // [10:1:80]
// Overhang behind the back wall (keep under the spine depth)
over_back = 8; // [0:1:9]

/* [Tray] */
// Tray height
tray_h = 37; // [25:1:80]
// Planks up the tray's sides
tray_planks = 2; // [1:1:4]
// How far the tray sticks out in front of the posts, as a perch
tray_lip = 15; // [0:1:40]
// Tray wall thickness
tray_wall = 2.4; // [1.2:0.2:4]
// Tray floor thickness
floor_t = 2; // [1.2:0.2:4]
// Drain hole diameter
drain_d = 2; // [1.2:0.1:4]
// Drain hole spacing
drain_pitch = 6; // [3:0.5:12]
// How far the landing deck sticks out in front of the tray
perch_d = 35; // [0:1:60]
// Landing deck width
perch_w = 120; // [40:1:150]
// Landing deck thickness at its front edge
perch_t = 4; // [3:0.5:8]
// Thickness of the grip rail on the deck's front edge
grip_d = 10; // [0:1:14]
// How far the grip rail stands above the deck
grip_rise = 3; // [0:0.5:6]
// Planks across the deck
deck_planks = 3; // [1:1:5]
// Height of the floor grid the tray sits on
ledge_z = 8; // [5:1:20]
// Spacing of the floor grid ribs
rib_pitch = 30; // [15:1:60]
// Detent bump height: raise for a firmer click, lower if it's too hard to push in
det_bump = 1.5; // [0.5:0.25:2.5]
// Detent blade width: wider is a stiffer spring
det_w = 4; // [2:0.5:8]

/* [Wood texture] */
// Roof board exposure (width of each lapped board)
roof_board = 24; // [12:1:40]
// Roof board lap step
lap = 1.2; // [0:0.1:2.5]
// Wood grain depth on the roof
grain = 0.3; // [0:0.05:0.8]
// Wall board width
wall_board = 22; // [12:1:40]
// Board groove depth on walls and tray
groove = 0.8; // [0:0.1:1.2]

/* [Fence mount] */
// Mount plate thickness
plate_t = 8; // [5:0.5:12]
// Mount plate width
plate_w = 70; // [50:1:100]
// Spine depth on the back of the house
spine_t = 10; // [8:0.5:16]
// Spine width
spine_w = 50; // [40:1:80]
// Dovetail width at the spine face
dove_w = 24; // [16:1:36]
// Dovetail depth
dove_d = 6; // [4:0.5:8]
// Length of the dovetail rail, also how far you lift the feeder to take it off
rail_len = 50; // [30:1:90]
// Sliding clearance
fit = 0.3; // [0.1:0.05:0.6]

/* [Hidden] */
part = "frame";
$fn = 32;
tp = tan(pitch);
peak = eave_h + width / 2 * tp;
band = 10;                      // roof bearing band, measured square to the roof
band_d = 12;                    // band depth on the back wall
raf_d = 10;                     // front rafter depth
post_o = 4;                     // posts and rails stand this far out of the side walls
sp_top = eave_h + 20;
ch_top = sp_top - 8;
sp_z0 = ch_top - rail_len - 4;
plate_h = sp_top + 20;
det_y = -depth + 20;            // steep face of the tray detent bump
det_root = 12;                  // width of the detent spring's root block
x_eave = -width / 2 - over_side;
roof_z0 = eave_h - over_side * tp;
roof_u0 = -x_eave / cos(pitch);
y_front = -depth - over_front;
screw_u = [for (f = [0.3, 0.75]) (over_side + f * width / 2) / cos(pitch)];
screw_y = [-band_d / 2, -depth + raf_d / 2];

clay_anchor("tray", [0, 0, ledge_z]);
clay_anchor("truss", [0, -depth, 0], [90, 0, 0]);
clay_anchor("detent", [0, 0, 2]);
clay_anchor("roof_l", [x_eave, 0, roof_z0], [0, -pitch, 0]);
clay_anchor("roof_r", [-x_eave, 0, roof_z0], [0, pitch, 0]);
clay_anchor("mount", [0, spine_t + fit + plate_t, 0], [90, 0, 0]);

// 2D profile in XZ, extruded along -Y from y = y0 for len
module xz(y0, len) {
    translate([0, y0, 0]) rotate([90, 0, 0]) linear_extrude(len) children();
}

// 2D profile in YZ, extruded along X, centred on x = 0
module yz(len) {
    rotate([90, 0, 90]) linear_extrude(len, center = true) children();
}

function roof_z(x) = eave_h + (width / 2 - abs(x)) * tp;

module gable_band() {
    dz = band / cos(pitch);
    polygon([[-width / 2, eave_h - dz], [0, peak - dz], [width / 2, eave_h - dz],
             [width / 2, eave_h], [0, peak], [-width / 2, eave_h]]);
}

module side_relief() {
    y0 = -depth + 10; y1 = -10; z0 = 10; z1 = eave_h - 12;
    s = 4 / sin(atan((z1 - z0) / (y1 - y0)));
    intersection() {
        translate([y0, z0]) square([y1 - y0, z1 - z0]);
        union() {
            polygon([[y0 - s, z0], [y0 + s, z0], [y1 + s, z1], [y1 - s, z1]]);
            polygon([[y1 - s, z0], [y1 + s, z0], [y0 + s, z1], [y0 - s, z1]]);
        }
    }
}

// vertical board grooves, one 2D outline extruded once
module board_grooves(a0, a1, bw, h) {
    n = max(1, round((a1 - a0) / bw));
    linear_extrude(h) for (k = [1:n - 1])
        translate([a0 + k * (a1 - a0) / n - 0.75, 0]) square([1.5, groove + 1]);
}

// rectangle a0..a1 by 0..h with V grooves in both vertical edges at heights zs
function notched(a0, a1, h, zs, d) = concat(
    [[a0, 0], [a1, 0]],
    [for (z = zs) each [[a1, z - d], [a1 - d, z], [a1, z + d]]],
    [[a1, h], [a0, h]],
    [for (i = [len(zs) - 1:-1:0]) each [[a0, zs[i] + d], [a0 + d, zs[i]], [a0, zs[i] - d]]]);

module side_wall() {
    difference() {
        translate([width / 2 - wall, -depth, 0]) cube([wall, depth, eave_h]);
        translate([width / 2 + 1, 0, 0]) rotate([0, 0, 90])
            board_grooves(-depth + 10, -10, wall_board, eave_h);
    }
    // posts and bottom rail
    for (y = [-depth, -10]) translate([width / 2, y, 0]) cube([post_o, 10, eave_h]);
    translate([width / 2, -depth, 0]) cube([post_o, depth, 10]);
    // top rail, chamfered underneath
    xz(0, depth) polygon([[width / 2, eave_h - 16], [width / 2 + post_o, eave_h - 12],
                          [width / 2 + post_o, eave_h], [width / 2, eave_h]]);
    translate([width / 2 + post_o / 2, 0, 0]) yz(post_o) side_relief();
    // hold-down rail over the tray rim, so weight on the porch can't tip the tray up at the back
    rz = ledge_z + tray_h + 0.1;
    xz(-back_t + 0.01, depth - back_t) polygon([[width / 2 - wall + 0.01, rz],
        [width / 2 - wall + 0.01, rz + 6], [width / 2 - wall - 6, rz + 6]]);
    // knee brace at the front post
    xz(-depth + raf_d, raf_d) polygon([[width / 2 - wall, eave_h - 22],
                                       [width / 2 - wall, eave_h], [width / 2 - wall - 22, eave_h]]);
}

module roof_clip() {
    xz(60, depth + 120) polygon([[-width, -1], [width, -1], [width, roof_z(width)],
                                 [0, peak], [-width, roof_z(width)]]);
}

// screw holes square to the roof, in the left roof panel's frame
module roof_holes(d, v0, v1) {
    for (side = [0, 1]) mirror([side, 0, 0])
        translate([x_eave, 0, roof_z0]) rotate([0, -pitch, 0])
            for (u = screw_u, y = screw_y) translate([u, y, v0]) cylinder(d = d, h = v1 - v0);
}

// front gable truss: tie beam, king post and two struts up to the rafters
truss_pegs = [[width / 2 - 8, eave_h - 5], [-width / 2 + 8, eave_h - 5], [0, peak - 8]];

// peg outline, pointed underneath so the pegs print sticking out of the upright frame
module teardrop(r) {
    circle(r = r, $fn = 24);
    polygon([[-r * cos(45), -r * sin(45)], [0, -r * sqrt(2)], [r * cos(45), -r * sin(45)]]);
}

module truss_2d() {
    sx = width / 4;
    sz = roof_z(sx);
    s = 3.5 / sin(atan((sz - eave_h) / sx));
    intersection() {
        polygon([[-width / 2, eave_h - 10], [width / 2, eave_h - 10], [width / 2, eave_h],
                 [0, peak], [-width / 2, eave_h]]);
        union() {
            gable_band();
            translate([-width / 2, eave_h - 10]) square([width, 10]);
            translate([-4, eave_h - 10]) square([8, peak - eave_h + 10]);
            for (m = [0, 1]) mirror([m, 0])
                polygon([[-s, eave_h], [s, eave_h], [sx + s, sz], [sx - s, sz]]);
        }
    }
}

// truss lying flat as printed: back face on the bed, peg holes through
module truss() {
    linear_extrude(truss_t) difference() {
        truss_2d();
        for (p = truss_pegs) translate(p) teardrop(2.1);
    }
}

module floor_grid() {
    xi = width / 2 - wall + 0.01;
    n = max(1, round(2 * xi / rib_pitch));
    translate([-xi, -depth]) square([2 * xi, 8]);
    translate([-xi, -back_t - 8]) square([2 * xi, 8.01]);
    for (k = [1:n - 1]) translate([-xi + k * 2 * xi / n - 1.5, -depth]) square([3, depth - back_t]);
}

module frame() {
    difference() {
        intersection() {
            union() {
                difference() {
                    xz(0, back_t) polygon([[-width / 2, 0], [width / 2, 0], [width / 2, eave_h],
                                           [0, peak], [-width / 2, eave_h]]);
                    translate([0, -back_t - 1, 0])
                        board_grooves(-width / 2 + wall, width / 2 - wall, wall_board, peak);
                }
                xz(0, band_d) gable_band();
                xz(-depth + raf_d, raf_d) gable_band();
                side_wall();
                mirror([1, 0, 0]) side_wall();
                // spine carrying the dovetail channel
                yz(spine_w) polygon([[0, sp_z0 - spine_t], [spine_t, sp_z0],
                                     [spine_t, sp_top], [0, sp_top]]);
                // open floor grid the tray sits on; it ties the side walls together and lets water through
                linear_extrude(ledge_z) floor_grid();
                // pegs that locate the front truss; glue it on over them
                for (p = truss_pegs) xz(-depth + 3, 3 + truss_t - 1) translate(p) teardrop(1.9);
                // bumper that rests on the mount plate
                translate([-spine_w / 2, 0, 0]) cube([spine_w, spine_t, 15]);
            }
            roof_clip();
        }
        // pocket in the back floor beam for the swappable detent spring's root
        translate([-det_root / 2 - 0.2, -back_t - 8 - 0.01, 2]) cube([det_root + 0.4, 8.02, ledge_z]);
        // dovetail channel, its closed top sloped 45° so it prints without a flat ceiling
        intersection() {
            translate([0, 0, -1]) linear_extrude(ch_top + dove_d + 2)
                polygon([[-dove_w / 2, spine_t + 1], [dove_w / 2, spine_t + 1], [dove_w / 2, spine_t],
                         [dove_w / 2 + dove_d, spine_t - dove_d], [-dove_w / 2 - dove_d, spine_t - dove_d],
                         [-dove_w / 2, spine_t]]);
            yz(dove_w + 2 * dove_d + 2) polygon([[spine_t - dove_d - 1, -2], [spine_t + 2, -2],
                [spine_t + 2, ch_top + dove_d + 2], [spine_t - dove_d - 1, ch_top - 1]]);
        }
        roof_holes(2.5, -14, 0.1);
    }
}

module drain_holes(w, d) {
    nx = floor((w - 8) / drain_pitch);
    ny = floor((d - 8) / drain_pitch);
    r = drain_d / 2 / cos(22.5);
    pts = [for (i = [0:nx], j = [0:ny], k = [0:7])
        [(i - nx / 2) * drain_pitch + r * cos(k * 45 + 22.5),
         (j - ny / 2) * drain_pitch + r * sin(k * 45 + 22.5)]];
    polygon(pts, [for (n = [0:(nx + 1) * (ny + 1) - 1]) [for (k = [0:7]) n * 8 + k]]);
}

module tray() {
    x = width / 2 - wall - 0.5;
    y0 = -depth - tray_lip;
    y1 = -back_t - 0.5;
    zs = [for (k = [1:tray_planks - 1]) k * tray_h / tray_planks];
    difference() {
        // lapped planks: V grooves all the way round
        intersection() {
            yz(2 * x) polygon(notched(y0, y1, tray_h, zs, groove));
            xz(y1, y1 - y0) polygon(notched(-x, x, tray_h, zs, groove));
        }
        translate([-x + tray_wall, y0 + tray_wall, floor_t])
            cube([2 * x - 2 * tray_wall, y1 - y0 - 2 * tray_wall, tray_h]);
        translate([0, (y0 + y1) / 2, -1]) linear_extrude(floor_t + 2)
            drain_holes(2 * x - 2 * tray_wall, y1 - y0 - 2 * tray_wall);
        // socket for the frame's detent bump
        translate([-det_w / 2 - 1, det_y - 5.3, -1]) cube([det_w + 2, 5.6, floor_t + 2]);
    }
    if (perch_d > 0) landing_deck(y0);
}

// Swappable snap detent, printed as it sits in the frame (z = 0 is 2 mm above the frame's base).
// A sprung blade, free at the front; its bump clicks into the tray floor. The root drops into
// a pocket in the back floor beam. Once the click feels right, glue the root in with the tray
// home, so the bump in its socket lines the blade up; reprint it to change the click.
// Pull the blade down from underneath to release the tray.
module detent() {
    top = ledge_z - 2;
    translate([-det_root / 2, -back_t - 7.8, 0]) cube([det_root, 7.6, top]);
    translate([-det_w / 2, -depth + 10, 0]) cube([det_w, depth - back_t - 17.79, top]);
    yz(det_w) polygon([[det_y - 5, top - 0.01], [det_y - 2, top + det_bump],
                       [det_y, top + det_bump], [det_y, top - 0.01]]);
}

// plank porch flush with the tray rim, on a 45° wedge so it prints without support,
// edged with a hewn eight-sided rail for toes to wrap around
module landing_deck(y0) {
    r = grip_d / 2;
    c = [y0 - perch_d, tray_h + grip_rise - r];
    // the wedge runs along the rail's lower front face
    t = grip_d > 0 ? c + r * [-cos(45), -sin(45)] : [y0 - perch_d, tray_h - perch_t];
    front = y0 - perch_d + r;
    difference() {
        yz(perch_w) {
            // on a short tray the wedge reaches the bed
            intersection() {
                polygon([[y0 + 0.01, t[1] - (y0 - t[0])], [y0 + 0.01, tray_h],
                         [y0 - perch_d, tray_h], t]);
                translate([y0 - perch_d - grip_d, 0]) square([perch_d + grip_d + 1, tray_h + 1]);
            }
            if (grip_d > 0) translate(c) rotate(22.5) circle(r = r / cos(22.5), $fn = 8);
        }
        for (k = [1:deck_planks - 1])
            translate([-perch_w / 2 - 1, y0 - k * (y0 - front) / deck_planks - 0.75, tray_h - groove])
                cube([perch_w + 2, 1.5, groove + 1]);
    }
}

// top of the roof: lapped boards, butt edges facing the eave, with wavy grain
function roof_top(u, y) =
    let(k = floor(u / roof_board), f = u / roof_board - k)
    roof_t + lap * (1 - f)
    + grain * sin(360 * (u + 1.5 * sin(y * 4.5 + 97 * k)) / 3);

// left roof panel, lying flat as printed: u across the slope, v up. One polyhedron.
module roof_left() {
    du = roof_board / 32;
    dy = 3;
    nu = ceil(roof_u0 / du);
    ny = ceil((over_back - y_front) / dy);
    us = [for (i = [0:nu]) min(i * du, roof_u0)];
    ys = [for (j = [0:ny]) min(y_front + j * dy, over_back)];
    m = ny + 1;
    N = (nu + 1) * m;
    // ridge column leans out along the miter so the halves meet on a vertical plane
    pts = concat(
        [for (i = [0:nu], j = [0:ny]) [us[i], ys[j], 0]],
        [for (i = [0:nu], j = [0:ny]) let(h = roof_top(us[i], ys[j]))
            [i == nu ? roof_u0 + h * tp : us[i], ys[j], h]]);
    b = function(i, j) i * m + j;
    t = function(i, j) N + i * m + j;
    faces = concat(
        [for (i = [0:nu - 1], j = [0:ny - 1]) each [
            [t(i, j), t(i, j + 1), t(i + 1, j + 1)], [t(i, j), t(i + 1, j + 1), t(i + 1, j)],
            [b(i, j), b(i + 1, j), b(i + 1, j + 1)], [b(i, j), b(i + 1, j + 1), b(i, j + 1)]]],
        [for (i = [0:nu - 1]) each [
            [b(i, 0), t(i, 0), t(i + 1, 0), b(i + 1, 0)],
            [b(i, ny), b(i + 1, ny), t(i + 1, ny), t(i, ny)]]],
        [for (j = [0:ny - 1]) each [
            [b(0, j), b(0, j + 1), t(0, j + 1), t(0, j)],
            [b(nu, j), t(nu, j), t(nu, j + 1), b(nu, j + 1)]]]);
    difference() {
        polyhedron(pts, faces, convexity = 4);
        for (u = screw_u, y = screw_y) translate([u, y, -1]) cylinder(d = 3.4, h = roof_t + lap + 3);
    }
}

// fence plate lying flat as printed: fence side on the bed, rail up
module mount() {
    a0 = dove_w / 2 - 2.5 * fit;
    rh = dove_d - fit;
    difference() {
        union() {
            translate([-plate_w / 2, 0, 0]) cube([plate_w, plate_h, plate_t]);
            translate([0, ch_top - fit - rail_len, 0]) rotate([-90, 0, 0]) linear_extrude(rail_len)
                polygon([[-a0, -plate_t + 0.01], [a0, -plate_t + 0.01],
                         [a0 + rh, -plate_t - rh], [-a0 - rh, -plate_t - rh]]);
        }
        for (p = [[0, 8], [-15, plate_h - 8], [15, plate_h - 8]]) translate([p[0], p[1], -1]) {
            cylinder(d = 4.5, h = plate_t + 2);
            translate([0, 0, plate_t + 1 - 2.2]) cylinder(d1 = 4.5, d2 = 9, h = 2.2);
        }
    }
}

// Test coupons: slices of the real parts, set on the bed, to check the fits before the full print
module coupon(lo, hi) {
    translate([0, 0, -lo[2]]) intersection() {
        children();
        translate(lo) cube(hi - lo);
    }
}

if (part == "test_dove_frame")
    coupon([-spine_w / 2 - 5, -back_t - 1, sp_z0 - spine_t - 3], [spine_w / 2 + 5, spine_t + 1, sp_top + 1]) frame();
else if (part == "test_dove_plate")
    translate([0, -(ch_top - fit - rail_len - 6), 0])
        intersection() {
            mount();
            translate([-plate_w, ch_top - fit - rail_len - 6, -1]) cube([2 * plate_w, rail_len + 12, 30]);
        }
else if (part == "frame") frame();
else if (part == "tray") tray();
else if (part == "detent") detent();
else if (part == "truss") truss();
else if (part == "roof_l") roof_left();
else if (part == "roof_r") mirror([1, 0, 0]) roof_left();
else if (part == "mount") mount();
