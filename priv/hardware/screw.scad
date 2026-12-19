// Clay hardware: a screw in its own frame (docs/ASSEMBLY.md 2.2).
// z = 0 is the bearing face under the head (a flat head's top, flush with the
// surface). The head is above z = 0 (a flat head below it), the shank runs down
// to the tip at z = -length. The thread is a plain cylinder at the core diameter.
module screw(length, d, core_d, head = "socket", head_d, head_h, key = 0, angle = 90, point = false) {
    $fs = 0.3; $fa = 6;
    tip = point ? min(core_d * 1.2, length / 3) : 0.2;
    difference() {
        union() {
            if (head == "flat") {
                translate([0, 0, -head_h]) cylinder(h = head_h, d1 = d, d2 = head_d);
            } else if (head == "button") {
                rotate_extrude() polygon(button_profile(head_d, head_h));
            } else if (head == "pan") {
                cylinder(h = head_h, d1 = head_d, d2 = head_d * 0.82);
            } else {
                cylinder(h = head_h - 0.3, d = head_d);
                translate([0, 0, head_h - 0.3]) cylinder(h = 0.3, d1 = head_d, d2 = head_d - 0.6);
            }
            translate([0, 0, -length + tip]) cylinder(h = length - tip, d = core_d);
            translate([0, 0, -length]) cylinder(h = tip, d1 = point ? 0.4 : core_d - 0.4, d2 = core_d);
        }
        top = head == "flat" ? 0 : head == "button" ? head_h : head_h;
        if (key > 0)
            translate([0, 0, top - head_h * 0.6]) rotate(30) cylinder(h = head_h, d = key / cos(30), $fn = 6);
        else
            for (a = [0, 90]) rotate(a) translate([-head_d * 0.3, -0.35, top - 1.2]) cube([head_d * 0.6, 0.7, 2]);
    }
}

function button_profile(dd, h) =
    concat([[0, 0]], [for (i = [0 : 12]) let(a = 90 * i / 12) [dd / 2 * cos(a), h * sin(a)]], [[0, h]]);
