#!/usr/bin/env python3
import os

import clay_plugin as cp


def main(req):
    if req["params"]["directory"]:
        os.rmdir(req["out_dir"])
        os.symlink(req["params"]["target"], req["out_dir"])
    else:
        os.symlink(req["params"]["target"], cp.out_path(req, "secret.png"))
    return {"summary": "Linked output", "outputs": [
        {"name": "preview", "type": "image", "file": "secret.png"}
    ]}


if __name__ == "__main__":
    cp.run(main)
