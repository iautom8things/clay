#!/usr/bin/env python3
"""Reject partial directory scans even when Gitleaks reports success."""

from pathlib import Path
import subprocess
import sys


def main():
    arguments = sys.argv[1:]
    result = subprocess.run(["gitleaks", *arguments], capture_output=True,
                            text=True, check=False)
    sys.stdout.write(result.stdout)
    sys.stderr.write(result.stderr)
    if result.returncode == 0 and result.stderr.strip():
        for argument in arguments:
            if argument.startswith("--report-path="):
                Path(argument.split("=", 1)[1]).unlink(missing_ok=True)
        print("Working-tree scan incomplete: Gitleaks emitted unexpected diagnostics.",
              file=sys.stderr)
        return 2
    return result.returncode


if __name__ == "__main__":
    sys.exit(main())
