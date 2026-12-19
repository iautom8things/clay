// Fixed development families. No printed capacity or tool qualification exists.
// X follows the host pull; Z points inward from the approved exterior mouth.

module _cp_cut_box(lo, hi) translate(lo) cube(hi-lo);

module _cp_cut_root() {
  _cp_cut_box([-7.4,-7,.2],[-4.7,-4.3,3.5]);
  difference() {
    _cp_cut_box([-6.2,-4.3,.2],[-5.6,-3.7,3.5]);
    translate([-5.6,-3.7,.2]) cylinder(h=3.3,r=.6,$fn=64);
  }
}

module _cp_cut_core() {
  _cp_cut_box([-5,-7,.2],[-2,7,3.5]);
  _cp_cut_box([2,-7,.2],[5,7,3.5]);
  _cp_cut_box([-2,-1.5,.2],[2,1.5,3.5]);
  _cp_cut_root();
  mirror([1,0,0]) _cp_cut_root();
}

module _cp_cut_latch() {
  _cp_cut_box([-7.4,-4.4,.2],[-6.2,5.6,3.5]);
  translate([0,5.6,0]) rotate([90,0,0]) linear_extrude(1.2)
    polygon([[-7.4,3.5],[-8.1,1.8],[-8.1,1.2],[-7.4,1.2]]);
  _cp_cut_box([-7.4,4.4,-1.5],[-6.2,5.6,.25]);
}

module _cp_cut_latch_pose(compressed=false) {
  if (compressed)
    multmatrix([[1,.09,0,.396],[0,1,0,0],[0,0,1,0],[0,0,0,1]]) _cp_cut_latch();
  else _cp_cut_latch();
}

// R1 w3p3, exactly. The shear is a CAD envelope, not an elastic solution.
module cp_cut_h_key(compressed=false) {
  _cp_cut_core();
  _cp_cut_latch_pose(compressed);
  mirror([1,0,0]) _cp_cut_latch_pose(compressed);
  _cp_cut_box([-.9,-1.5,-1.8],[.9,1.5,.25]);
}

module _cp_cut_core_pocket() {
  _cp_cut_box([-5.2,-7.2,-.1],[-1.8,7.2,3.7]);
  _cp_cut_box([1.8,-7.2,-.1],[5.2,7.2,3.7]);
  _cp_cut_box([-2.2,-1.7,-.1],[2.2,1.7,3.7]);
  _cp_cut_box([-7.6,-7.2,-.1],[-4.5,-6.1,3.7]);
}

module _cp_cut_latch_pocket() {
  _cp_cut_box([-7.6,-6.6,-2],[-5.1,5.9,3.7]);
  _cp_cut_box([-8.3,4.2,1.1],[-7.3,5.8,3.7]);
}

module cp_cut_h_pocket() {
  _cp_cut_core_pocket();
  mirror([1,0,0]) _cp_cut_core_pocket();
  _cp_cut_latch_pocket();
  mirror([1,0,0]) _cp_cut_latch_pocket();
}

module cp_cut_h_stock() _cp_cut_box([-9.5,-8.4,0],[9.5,8.4,4.9]);

// Independent sacrificial-rib experiment. Smooth bores remain in the hosts.
module cp_cut_press_plug(rib_height=.4) {
  assert(rib_height==.3 || rib_height==.4 || rib_height==.5);
  translate([0,2.2,0]) rotate([90,0,0]) linear_extrude(4.4)
    polygon([[-13,-.7],[-12,-1.2],[12,-1.2],[13,-.7],
             [13,.7],[12,1.2],[-12,1.2],[-13,.7]]);
  for (sign=[-1,1], center=[3,5.4,7.8,10.2]) let(x=sign*center)
    hull() {
      _cp_cut_box([x-.4,-2.2,-1.2],[x+.4,2.2,1.2]);
      _cp_cut_box([x-.2,-2.2-rib_height,-1.2-rib_height],
                  [x+.2,2.2+rib_height,1.2+rib_height]);
    }
}

module cp_cut_press_bore() _cp_cut_box([-13.2,-2.4,-1.4],[13.2,2.4,1.4]);
