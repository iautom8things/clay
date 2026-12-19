#!/usr/bin/env bash
# Builds clay-capture in release mode and copies it to native/capture/bin/.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
mkdir -p bin
cp "$(swift build -c release --show-bin-path)/clay-capture" bin/clay-capture
echo "built $(pwd)/bin/clay-capture" >&2
