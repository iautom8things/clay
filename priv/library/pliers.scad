// title: Pliers
// role: fixture
// description: Slip-joint pliers, closed and lying flat, 8 in by default.
// notes: One extruded outline with the jaw tip at +X and the two handles at -X, with the gap between the handles kept open.

module pliers(
    // Overall length
    length = 200,
    // Overall width across the handle ends, closed
    width = 48,
    // Thickness
    thickness = 12
) {
    // Upper half of a 200 x 48 outline, tip on the axis round to the throat between the handles
    half = [[100, 0], [100, 3.5], [88, 6], [72, 10], [58, 15], [48, 18.5], [38, 19.5], [26, 18.5],
            [16, 14.5], [6, 12.5], [-30, 15], [-70, 20], [-92, 24], [-100, 23],
            [-100, 8], [-60, 5], [-24, 2.5], [-8, 0]];
    outline = concat(half, [for (i = [len(half) - 2 : -1 : 1]) [half[i][0], -half[i][1]]]);
    linear_extrude(thickness) offset(r = 1.5) offset(delta = -1.5)
        scale([length / 200, width / 48]) polygon(outline);
}

pliers();
