Put snaps on small replaceable parts; hosts over 10 cm³ warn flex_on_big_part.

Include <compliant/compliant.scad> and <.clay/clay.scad>; BOSL2 for web/PIP hinges. Host at/rot publish anchors; no outer translate. Follow each example's relation directions and print.rotate. Never type flex sizes.

Development cuts: cp_cut_h_key(), cp_cut_h_pocket(), cp_cut_h_stock(), cp_cut_press_plug(), cp_cut_press_bore(). H key X=pull, Z=inward, Y=Z cross X. BOTH snaps use a=key, b=host, flex.body=key, beam +Y, insertion +Z. Hosts close first. Key exits before remnant cleanup and host separation. Tool/physical gates remain unproved. See docs/COMPLIANCE.md.

```openscad
// pin
P = cp_snap_pin(depth = 13, bend = 0.5, ret = 75, seat_clear = 0.4);  // d 5, print.rotate [0, 90, 0]
if (part == "pin") cp_snap_pin_part(P);
if (part == "a") difference() { cube([40, 20, 15]); cp_snap_pin_socket(P, at = [[10, 10, 15], [30, 10, 15]], rot = [180, 0, 0]); }
if (part == "b") difference() { cube([40, 20, 15]); cp_snap_pin_socket(P, at = [[10, 10, 0], [30, 10, 0]]); }
```
Snaps {a: pin_1, b: a} and {a: b, b: pin_1}, flex {body: pin_1, axis: [0,0,1]}; same for pin_2.

```openscad
// clip
P = cp_clip();  // parts 8 mm thick and up; clip print.rotate [90, 0, 0]
if (part == "clip") cp_clip_connector(P);
if (part == "a") difference() { cube([30, 8, 12]); cp_clip_slot(P, at = [15, 4, 12], rot = [180, 0, 0]); }
if (part == "b") difference() { cube([30, 8, 12]); cp_clip_slot(P, at = [15, 4, 0]); }
```
Joints as the pin.

```openscad
// hook
P = cp_hook();  // lid print.rotate [90, 0, 0]: on its side, hooks on the bed
if (part == "box") difference() { cube([44, 32, 20]); translate([2, 2, 2]) cube([40, 28, 20]);
  cp_hook_window(P, at = [[42, 5.2, 20], [2, 5.2, 20]], rot = [[180, 0, 0], [0, 180, 0]]); }
if (part == "lid") { translate([0, 2.2, 0]) cube([44, 27.6, 2]); cp_hook(P, at = [[42, 5.2, 0], [2, 5.2, 0]], rot = [[180, 0, 0], [0, 180, 0]]); }
```
Pin lid at hook_1 on window_1. Snap {a: lid, b: box, flex {body: lid, repeat: true}}. 1.1 % of 1.2 % reused; coupon advised for strain margin.

```openscad
// bead
P = cp_bead();  // d 60, cap wall 1.3; cap print.rotate [180, 0, 0]
if (part == "tube") { difference() { cylinder(d = 60, h = 30, $fn = 128); translate([0, 0, 2]) cylinder(d = 54, h = 30, $fn = 128); } cp_bead(P, at = [0, 0, 26]); }
if (part == "cap") difference() { translate([0, 0, -2.5]) cylinder(d = 63, h = 11, $fn = 128); cp_groove(P); }
```
Pin cap at groove_1 on bead_1. Snap, flex {body: cap, kind: annular}. 33 N in; weak_hold at loose tolerance, revise before use.

```openscad
// fins
if (part == "rod") { translate([0, 0, 1]) cylinder(d = 8, h = 19, $fn = 64); cylinder(d1 = 6, d2 = 8, h = 1, $fn = 64); }
if (part == "fins") difference() { cube([26, 26, 20]); cp_grip_fins(cp_grip_fins(), at = [13, 13, 0]); }
if (part == "ribs") difference() { cube(20); cp_crush_ribs(cp_crush_ribs(), at = [10, 10, 20], rot = [180, 0, 0]); }
```
Fins: mouth on the bed. Ribs: hole up. Press {a: rod, b: <block>, flex {body: <block>, kind: fins}}; crush ribs: kind crush_ribs, repeat false.

```openscad
// detent
P = cp_detent();  // print Z up
if (part == "track") difference() { cube([18, 45, 14.4]); translate([1.4, -1, 2]) cube([12.6, 47, 10.4]); cp_dimples(P, n = 3, at = [14, 10, 2]); }
if (part == "slider") cp_detent_beam(P, at = [14, 10, 2]) translate([1.8, 4, 2]) cube([12, 24, 10]);
```
Detent {id: clicks, a: slider, b: track, flex {body: slider}}, then slide {a: slider, b: track, axis: [0, 1, 0], travel: [0, 10], retained_by: clicks}.

```openscad
// ratchet
P = cp_ratchet();  // print Z up; moves +Y only
if (part == "track") { difference() { cube([18, 52, 12.4]); translate([1.4, -1, 2]) cube([16.6, 54, 8.4]); } cp_ratchet_rack(P, at = [14, 10, 2]); }
if (part == "slider") cp_pawl(P, at = [14, 10, 2]) translate([1.8, 4, 2]) cube([12, 25.5, 8]);
```
As the detent, travel [0, 20], flex {body: slider, repeat: false}: locks one way.

```openscad
// hinge
P = cp_living_hinge();  // PLA C-loop, 30°; print Z up
if (part == "case") cp_living_hinge(P, at = [30, 3, 0]) cube([60, 3, 8]);
```
Flexure {a: case, axis: [0, 0, 1], origin: the hinge_1 anchor, travel: [0, 30], flex {body: case, kind: living_hinge}}.

```openscad
// web
P = cp_living_hinge(travel = 45, style = "web", material = "petg");  // print flat
if (part == "case") cp_living_hinge(P, at = [20, 40, 0]) cube([40, 80, 3]);
```
As the hinge, axis [1, 0, 0], travel [0, 45], PETG.

```openscad
// spring
if (part == "housing") { cube([30, 4, 8]); cp_flat_spring(cp_flat_spring(), at = [15, 4, 0]); }
```
Flexure {a: housing, axis: [0, -1, 0], origin: the spring_1 anchor, travel: [0, 3], flex {body: housing, kind: spring}}.

```openscad
// pip
if (part == "hinge") cp_hinge_in_place(cp_hinge_in_place());  // two bodies; print flat
```


Caveats
- PLA hinges: loop to 30°, PETG web to 45°; further use cp_hinge_in_place.
- Annular snaps need d 60 or larger, or slit the skirt. This bead warns weak_hold.
- Bambu matte: print.material "pla_matte" on pins/hosts; omit flex.material. Lower sourced stiffness, frictionless retention bound; elastic strain/fatigue/creep/friction remain provisional. Data does not prove greater brittleness or lower friction.
- Keep connector/socket sizes in printed mm outside decorative scale. Snaps use at least 0.2 mm mating allowance for 0.4 mm lines; this is an assumption, not measured error. Fit slop cannot narrow it. Read loose_interference_mm and hold_n.
- Clicks and assembly order do not prove seating/retention. Keep seams off ramps; check elephant foot and sliced slots/ledges. Print matched-orientation coupons with the same spool/settings; target >=5 N without cracking, then verify the assembly. Say "predicted retention; print confirmation pending" until confirmed.
- Trophy coupon, source and instructions: priv/examples/snap_matte_pla.

After: check_assembly, then printability. Say what clicks into what.
