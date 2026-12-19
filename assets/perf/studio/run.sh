#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
exec node assets/perf/studio/harness.js "$@"
