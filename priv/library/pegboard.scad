// title: Pegboard
// role: context
// description: A pegboard panel with 1/4 in holes on 1 in centres.
// notes: Standing upright like a wall panel, front face toward -Y, the grid centred on the board. Echoes an anchor hole at the front of the hole nearest the centre.

module pegboard(
    // Width along X
    width = 600,
    // Height
    height = 600,
    // Board thickness (1/4 in hardboard)
    thickness = 6.35,
    // Hole diameter (1/4 in)
    hole_d = 6.35,
    // Hole spacing (1 in)
    pitch = 25.4,
    // Minimum distance from an edge to a hole centre
    margin = 12.7
) {
    nx = floor((width - 2 * margin) / pitch) + 1;
    nz = floor((height - 2 * margin) / pitch) + 1;
    x0 = -(nx - 1) * pitch / 2;
    z0 = (height - (nz - 1) * pitch) / 2;
    // Coarser holes on big boards keep a full sheet light; the polygon is drawn
    // around the true circle so a peg sized to the real hole never reads as a collision.
    seg = nx * nz > 1500 ? 8 : 16;
    r = hole_d / 2 / cos(180 / seg);
    ring = [for (k = [0 : seg - 1]) r * [cos(k * 360 / seg), sin(k * 360 / seg)]];
    centres = [for (i = [0 : nx - 1]) for (j = [0 : nz - 1]) [x0 + i * pitch, z0 + j * pitch]];
    // Every hole is a path of one polygon, so the whole board is a single extrusion
    points = concat([[-width / 2, 0], [width / 2, 0], [width / 2, height], [-width / 2, height]],
                    [for (c = centres) for (p = ring) c + p]);
    paths = concat([[0, 1, 2, 3]],
                   [for (k = [0 : len(centres) - 1]) [for (m = [0 : seg - 1]) 4 + k * seg + m]]);
    rotate([90, 0, 0]) linear_extrude(thickness, center = true) polygon(points, paths);

    ci = floor(nx / 2);
    cj = floor(nz / 2);
    echo(clay_anchor = ["hole", [x0 + ci * pitch, -thickness / 2, z0 + cj * pitch], [0, 0, 0]]);
}

pegboard();
