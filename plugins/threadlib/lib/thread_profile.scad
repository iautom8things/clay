// straight_thread() for threadlib, written for Clay (BSD-3-Clause, like threadlib).
//
// threadlib calls straight_thread() from a thread_profile.scad on the include
// path. The original (MisterHW/IoP-satellite) and the skin() it needs
// (openscad/list-comprehension-demos) carry no licence, so Clay ships this
// version of the same interface instead: one polyhedron, no other libraries.
//
// section_profile: [[radial, axial], ...] in mm, swept along a helix of radius r
// (negative for internal threads) rising `pitch` per turn. The first and last
// higbee_arc degrees taper the profile to nothing, so the thread starts and
// ends clean.

module straight_thread(section_profile, pitch = 4, turns = 3, r = 10, higbee_arc = 45, fn = 120) {
    steps = round(turns * fn);
    n = len(section_profile);
    ramp = higbee_arc / 360 / turns;
    function taper(f) = ramp <= 0 ? 1 : min(1, f / ramp, (1 - f) / ramp);
    points = [
        for (i = [0 : steps])
            let (a = 360 * i / fn, s = 0.01 + 0.99 * taper(i / steps), z = pitch * i / fn)
            for (p = section_profile)
                let (rad = r + s * p[0])
                [rad * cos(a), rad * sin(a), z + p[1]]
    ];
    sides = [
        for (i = [0 : steps - 1], j = [0 : n - 1])
            let (a = i * n + j, b = i * n + (j + 1) % n)
            each [[a, a + n, b + n], [a, b + n, b]]
    ];
    polyhedron(
        points = points,
        faces = concat([[for (j = [0 : n - 1]) j]], sides, [[for (j = [n - 1 : -1 : 0]) steps * n + j]]),
        convexity = 2
    );
}
