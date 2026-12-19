#!/usr/bin/env python3
import subprocess
import time

import clay_plugin as cp


def main(req):
    cp.progress("Waiting", 0.1)
    # A child of its own, as a plugin that shells out to OpenSCAD has: a stop must take it too.
    child = subprocess.Popen(["sleep", str(req["params"]["seconds"])])
    with open("child.pid", "w") as f:
        f.write(str(child.pid))
    child.wait()
    return {"summary": "Waited."}


if __name__ == "__main__":
    cp.run(main)
