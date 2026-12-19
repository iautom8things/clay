// title: Plywood panel
// role: context
// description: A sheet of plywood standing upright like a wall, 3/4 in thick by default.
// notes: Width along X, height up Z, thickness along Y with the front face toward -Y. Defaults are 3/4 in (19.05 mm) plywood, 600 mm square. Echoes an anchor front at the middle of the front face.

module plywood_panel(
    // Width along X
    width = 600,
    // Height
    height = 600,
    // Thickness (3/4 in)
    thickness = 19.05
) {
    translate([-width / 2, -thickness / 2, 0]) cube([width, thickness, height]);
    echo(clay_anchor = ["front", [0, -thickness / 2, height / 2], [0, 0, 0]]);
}

plywood_panel();
