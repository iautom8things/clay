#!/usr/bin/env python3
import clay_plugin as cp


def main(req):
    ids = [o["id"] for o in req["inputs"]["objects"]]
    return {"summary": f"Tagged {', '.join(ids)}.", "extras": {i: {"note": req["params"]["note"]} for i in ids}}


if __name__ == "__main__":
    cp.run(main)
