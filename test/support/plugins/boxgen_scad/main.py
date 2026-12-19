#!/usr/bin/env python3
import clay_plugin as cp


def main(req):
    x, y, z = req["params"]["size"]
    body = "cube([w, d, h]);" if not req["params"]["broken"] else "cube([w, d, h]"
    scad = f"include <.clay/clay.scad>\nw = {x}; // [1:200]\nd = {y}; // [1:200]\nh = {z}; // [1:200]\n{body}\n"
    with open(cp.out_path(req, "box.scad"), "w") as f:
        f.write(scad)
    return {"summary": f"Made a {x} x {y} x {z} mm box.",
            "outputs": [{"name": "box", "type": "scad", "file": "box.scad", "id": "box", "label": "Box"}]}


if __name__ == "__main__":
    cp.run(main)
