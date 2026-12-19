// Clay hardware: a compression spring with closed ends, as ONE polyhedron (a
// round wire swept along the helix). z = 0 is the seated end; the spring is at
// z in [0, length], where length is free_length unless a joint compresses it.
module spring(od, wire, free_length, coils, length = undef) {
    h = is_undef(length) ? free_length : length;
    turns = coils + 2;            // one closed turn at each end
    seg = 36;                     // steps per turn
    k = 8;                        // points around the wire
    n = turns * seg;
    rr = (od - wire) / 2;
    r = wire / 2;
    rise = h - wire;              // the centreline runs from r to h - r
    active = max(rise - 2 * wire, 0) / coils;
    // centreline height after u turns: the end turns close up, the rest pitch evenly
    function zc(u) = r + (u <= 1 ? u * wire
                        : u >= turns - 1 ? wire + coils * active + (u - turns + 1) * wire
                        : wire + (u - 1) * active);
    pts = [for (i = [0 : n]) let(u = i / seg, a = 360 * u, z = zc(u))
           for (j = [0 : k - 1]) let(p = 360 * j / k)
           [(rr + r * cos(p)) * cos(a), (rr + r * cos(p)) * sin(a), z + r * sin(p)]];
    sides = [for (i = [0 : n - 1]) for (j = [0 : k - 1]) let(a = i * k + j, b = i * k + (j + 1) % k)
             [a, b, b + k, a + k]];
    caps = [[for (j = [k - 1 : -1 : 0]) j], [for (j = [0 : k - 1]) n * k + j]];
    polyhedron(points = pts, faces = concat(sides, caps), convexity = 4);
}
