#!/usr/bin/env python3
import clay_plugin as cp


def main(req):
    obj = req["inputs"]["object"]
    out = {"summary": f"{obj['id']} is {' x '.join(f'{s:g}' for s in obj['bbox']['size'])} mm.",
           "data": {"size": obj["bbox"]["size"], "printer": req["context"]["printer"]["id"], "fit_slip": req["context"]["fit"]["slip"]}}
    if req["params"]["record"]:
        out["fit"] = {"printer": req["params"]["printer"], "material": obj["material"], "slip": 0.15, "note": "fixture"}
    return out


if __name__ == "__main__":
    cp.run(main)
