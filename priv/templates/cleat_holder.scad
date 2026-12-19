// title: French cleat holder
// description: Hangs on your 3/4 in French cleat wall and holds tools in a block on its front.
// hold_motion: lift
// notes: Frame: the wall is y = 0, the room is -Y, the back plate's bottom is on z = 0. Anchors: seat (the bottom of the cleat's V at the wall; pin it with `at` onto the french_cleat_rail's seat) and pocket (the block's floor, centred in the block; pin the held tool there and give it a lift motion; the phone does both). The block grows around the held tools' boxes (clay_box) to leave `wall` on every side and in front, and the back plate and hook widen with it. The hook and lock follow a common French cleat bracket profile, with a 6 mm front wall where that bracket has 12 (plate_t); a 100 mm wide holder still has about twice the section of one such bracket. With lock = 1 it can't lift off, so it slides on from a rail end. Standing, as modelled, the hook's tip starts in mid-air and needs one small support. On its side (printability rotate [0, -90, 0]) the hook needs none, but a held tool's pocket turns into a ceiling as wide as the tool, which bridges only for narrow tools. Mated with `at`, it stays on the rail when plate_drop moves the seat within this frame.

// The hook is a common French cleat bracket profile: a 45°
// wedge that drops into the V between the rail's bevel and the wall, a pocket
// 19.05 + 0.45 mm deep for the wood, a 12 mm band above the wedge, and a lock
// tongue as deep as the wood reaching up to just under the rail above.
//
// Standing, as modelled, the pocket prints clean but the hook's tip starts in
// mid-air at the V and needs a small support. On its side (lay the -X face on the
// bed) the hook needs no support and its layers run through it, the strongest
// way, but the pocket's far wall becomes a ceiling as wide as the tool: fine for
// a narrow tool, too long a bridge for a tape measure.

include <.clay/clay.scad>

holds = [];  // fixture ids this part carves negative space for

/* [Holder block] */
// Block width along the rail (also the back plate's); it grows to fit what it holds
block_w = 100; // [20:1:250]
// Block depth, out from the back plate; it grows to fit what it holds
block_d = 50; // [10:1:150]
// Block height, from the bottom of the back plate
block_h = 45; // [5:1:200]
// Floor left under the held tool
floor_t = 3; // [0:0.2:20]
// Rounding of the block's front corners
corner_r = 4; // [0:0.5:20]
// Least wall left beside and in front of a held tool's pocket: the block grows to keep it
wall = 3; // [1.2:0.2:10]

/* [Back plate] */
// How far the back plate reaches below the cleat's V (longer holds steadier)
plate_drop = 45; // [10:1:200]
// Back plate thickness
plate_t = 6; // [3:0.5:15]

/* [Cleat] */
// Thickness of the wood the rails are ripped from (3/4 in)
wood_t = 19.05; // [12:0.05:30]
// Extra pocket depth beyond the wood, so the 45° faces fully mate
cleat_clearance = 0.45; // [0:0.05:2]
// Solid band above the 45° wedge
hook_lip = 12; // [6:0.5:25]
// Lock tongue up to the rail above: 1 = on (slide it on from a rail end), 0 = off
lock = 1; // [0:1:1]
// Measured gap from the top of a standard hook to the underside of the rail above
gap_above = 21; // [5:0.5:60]
// Room left under the rail above, so it still slides
lock_clearance = 0.5; // [0.2:0.1:3]

/* [Hidden] */
$fa = 6;
$fs = 0.5;

// gap_above is measured from a hook top 12.45 mm above the rail's top edge (the
// user's bracket: hook_lip 12 + 0.45 clearance), same as the library rail.
hook_rise = 12.45;
// Flat cut off the wedge's tip, so it never bottoms out in the V before the faces mate.
v_relief = 1;

cd = wood_t + cleat_clearance;               // the plate's back face stands this far off the wall
hook_top = cd + hook_lip;                    // top of the hook above the V
rail_above = wood_t + hook_rise + gap_above; // underside of the rail above, above the V
top = lock ? rail_above - lock_clearance : hook_top;
plate_back = -cd;
plate_front = -cd - plate_t;
pocket_y = plate_front - block_d / 2;

// The block around the held tools: at least block_w x block_d, grown to leave `wall`
// beside and in front of every pocket (a held box grown by its clearance). The pocket
// anchor stays where block_d puts it: an anchor must not come from the box of what's
// pinned to it.
pockets = [for (id = holds) let (b = clay_box(id), c = clay_clearance(id))
           if (!is_undef(b)) [b[0] - [1, 1, 1] * (is_undef(c) ? 0 : c), b[1] + [1, 1, 1] * (is_undef(c) ? 0 : c)]];
x0 = min(concat([-block_w / 2], [for (p = pockets) p[0][0] - wall]));
x1 = max(concat([block_w / 2], [for (p = pockets) p[1][0] + wall]));
front = min(concat([plate_front - block_d], [for (p = pockets) p[0][1] - wall]));

assert(hook_top < rail_above - lock_clearance,
       "hook_lip is too tall: the hook would hit the rail above");

// Seat: the bottom of the V at the wall, the library rail's seat convention.
clay_anchor("seat", [0, 0, plate_drop]);
clay_anchor("pocket", [0, pocket_y, floor_t]);

// Side profile in the seat frame: y from the wall (0) toward the room (-Y), z up
// from the V. Wedge, band, lock, then down the plate and back up to the wedge.
function cleat_profile() = concat(
    [[0, v_relief], [0, top]],
    lock ? [[-wood_t, top], [-wood_t, hook_top]] : [],
    [[plate_front, hook_top], [plate_front, -plate_drop], [plate_back, -plate_drop],
     [plate_back, cd], [-v_relief, v_relief]]);

module hanger() {
    translate([(x0 + x1) / 2, 0, plate_drop]) rotate([90, 0, 90])
        linear_extrude(x1 - x0, center = true) polygon(cleat_profile());
}

// Round front corners; the back edge sinks 1 mm into the plate for a clean union.
module block() {
    r = max(0.01, min(corner_r, (x1 - x0) / 2 - 0.01, (plate_front - front) / 2 - 0.01));
    linear_extrude(block_h) hull() {
        for (x = [x0 + r, x1 - r]) translate([x, front + r]) circle(r);
        translate([x0, plate_front - 0.01]) square([x1 - x0, 1]);
    }
}

difference() {
    union() {
        hanger();
        block();
    }
    for (id = holds) clay_negative(id);
}
