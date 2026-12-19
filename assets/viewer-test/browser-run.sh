#!/bin/sh
# Runs one harness script (nav-check.js or a *-check.js) in a named playwright-cli session
# against the viewer test page and prints what the script returned, as JSON. It serves
# <dir> (a viewer-test directory) on NAV_PORT or a free port, and closes the session and
# stops the server on the way out, however the run ends. It fails, printing the browser's
# output, when the server doesn't come up, the browser doesn't open or the script returns
# nothing.
#
#   browser-run.sh <dir> <script.js> <config.json> <session> [query]
set -eu
dir=$1 script=$2 config=$3 session=$4 query=${5:-}
# macOS caps a unix socket path at 104 bytes, and playwright-cli puts the session name in
# its socket's path. Past the cap the open fails after the browser has started, and close
# can't reach it, so the browser is left running. Refuse long names before opening.
if [ ${#session} -gt 16 ]; then
  echo "session name '$session' is over 16 characters; pick a shorter NAV_SESSION" >&2
  exit 2
fi
port=${NAV_PORT:-}
[ -n "$port" ] || port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("", 0)); print(s.getsockname()[1])')
raw=$(mktemp)
python3 "$dir/serve.py" "$port" > /dev/null 2>&1 &
server=$!
trap 'playwright-cli -s="$session" close > /dev/null 2>&1; kill $server 2> /dev/null; rm -f "$raw"' EXIT
trap 'exit 130' INT TERM
ready=
for i in $(seq 50); do
  curl -sf -o /dev/null "http://localhost:$port/" && ready=1 && break
  sleep 0.2
done
if [ -z "$ready" ] || ! kill -0 $server 2> /dev/null; then
  echo "serve.py did not come up on port $port" >&2
  exit 1
fi
playwright-cli -s="$session" open --config="$dir/$config" "http://localhost:$port/$query" > "$raw" 2>&1 || { cat "$raw" >&2; exit 1; }
playwright-cli -s="$session" run-code "$(cat "$script")" > "$raw" 2>&1 || { cat "$raw" >&2; exit 1; }
sed -n '/^### Result/{n;p;}' "$raw" | grep . || { cat "$raw" >&2; exit 1; }
