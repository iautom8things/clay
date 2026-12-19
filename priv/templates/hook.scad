// title: Cleat hook
// description: A hook for your French cleat wall that holds cords, clamps and anything you hang.
// hold_motion: lift
// notes: Frame: the wall is y = 0, the room is -Y, the bottom of the back plate and arm is on z = 0. Anchors: seat (the bottom of the cleat's V at the wall; pin it with `at` onto the french_cleat_rail's seat) and pocket (the middle of the saddle on the arm, where hung things rest). The back is the same hook and lock as the cleat holder, with the bracket's 12 mm front wall (hook_beam); with lock = 1 it slides on from a rail end. Print it on its side (printability rotate [0, -90, 0]): no support at all. Standing, as modelled, the hook's tip starts in mid-air and needs one small support. Mated with `at`, it stays on the rail when plate_drop moves the seat within this frame.

// The back is a common French cleat bracket profile: a 45°
// wedge that drops into the V between the rail's bevel and the wall, a pocket
// 19.05 + 0.45 mm deep for the wood, a 12 mm band, a 12 mm wall in front of the
// wood (hook_beam), and a lock tongue up to just under the rail above. The
// arm leaves the bottom of the back plate.
//
// Print it on its side (lay the -X face on the bed): the whole profile then
// needs no support and every layer runs through the arm and the hook.
// Standing, as modelled, the hook's tip needs a small support.

include <.clay/clay.scad>

holds = [];  // fixture ids this part carves negative space for

/* [Hook] */
// How far the arm reaches out from the back plate, inside the tip
reach = 40; // [10:1:150]
// How far the tip rises above the arm: the depth of the cradle
hook_depth = 15; // [3:1:80]
// Width along the rail
hook_w = 25; // [8:1:120]
// Thickness of the arm and the tip
arm_t = 8; // [4:0.5:20]

/* [Back plate] */
// How far the back plate reaches below the cleat's V (longer holds steadier)
plate_drop = 50; // [10:1:200]
// Back plate thickness, the wall in front of the wood: 12 like your bracket's hook_beam
plate_t = 12; // [3:0.5:20]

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
// Fillets in the saddle, and the rounding of the tip and the arm's outer corner.
saddle_r = min(6, reach / 3, hook_depth / 2);
tip_r = arm_t / 2 - 0.01;

cd = wood_t + cleat_clearance;               // the plate's back face stands this far off the wall
hook_top = cd + hook_lip;                    // top of the hook above the V
rail_above = wood_t + hook_rise + gap_above; // underside of the rail above, above the V
top = lock ? rail_above - lock_clearance : hook_top;
plate_back = -cd;
plate_front = -cd - plate_t;

assert(hook_top < rail_above - lock_clearance,
       "hook_lip is too tall: the hook would hit the rail above");
assert(arm_t + hook_depth < plate_drop + hook_top, "the tip rises above the back plate");

// Seat: the bottom of the V at the wall, the library rail's seat convention.
clay_anchor("seat", [0, 0, plate_drop]);
clay_anchor("pocket", [0, plate_front - reach / 2, arm_t]);

// Side profile in the seat frame: y from the wall (0) toward the room (-Y), z up
// from the V. Wedge, band, lock, then down the plate and back up to the wedge.
function cleat_profile() = concat(
    [[0, v_relief], [0, top]],
    lock ? [[-wood_t, top], [-wood_t, hook_top]] : [],
    [[plate_front, hook_top], [plate_front, -plate_drop], [plate_back, -plate_drop],
     [plate_back, cd], [-v_relief, v_relief]]);

// Arm and tip, with a stub of the plate so the saddle's inner corner rounds too.
function arm_profile() =
    let (zb = -plate_drop, arm_top = zb + arm_t, tip_in = plate_front - reach,
         tip_top = arm_top + hook_depth, stub = min(hook_top, tip_top + 2 * saddle_r + 1))
    [[plate_back, zb], [plate_back, stub], [plate_front, stub], [plate_front, arm_top],
     [tip_in, arm_top], [tip_in, tip_top], [tip_in - arm_t, tip_top], [tip_in - arm_t, zb]];

// Rounds convex corners by `ro` and concave ones by `ri`.
module rounded(ro, ri) {
    offset(r = ro) offset(delta = -ro) offset(r = -ri) offset(delta = ri) children();
}

difference() {
    translate([0, 0, plate_drop]) rotate([90, 0, 90]) linear_extrude(hook_w, center = true) {
        polygon(cleat_profile());
        rounded(tip_r, saddle_r) polygon(arm_profile());
    }
    for (id = holds) clay_negative(id);
}
