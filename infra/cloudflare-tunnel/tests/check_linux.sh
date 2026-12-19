#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
image=${LINUX_CHECK_IMAGE:-clay-tunnel-check:local}
binary=${LINUX_CLOUDFLARED_BIN:-$root/.terraform/tools/cloudflared-linux-arm64}
test -x "$binary"

docker run --rm --pull=never --network=none \
  -v "$root:/work:ro" -v "$binary:/usr/bin/cloudflared:ro" \
  "$image" systemd-analyze verify /work/systemd/clay-cloudflared.service
printf '%s\n' 'PASS: systemd unit verifies with real Linux cloudflared executable'
docker run --rm --pull=never --network=none --cap-add=NET_ADMIN \
  -v "$root:/work:ro" "$image" python3 /work/tests/linux_firewall.py
