#!/bin/sh
# Bundle the viewer test page with the same esbuild Phoenix uses.
# Usage: assets/viewer-test/build.sh && python3 assets/viewer-test/serve.py 8765
set -e
cd "$(dirname "$0")"
ESBUILD=../bin/esbuild.mjs
mkdir -p images
cp ../../priv/static/images/viewer-glyphs-*.svg images/
"$ESBUILD" test.js --bundle --format=esm --splitting --target=es2022 --outdir=build --sourcemap "$@"
"$ESBUILD" routed-nav.js --bundle --format=iife --target=es2022 --outfile=build/routed-nav.js "$@"
"$ESBUILD" ../js/viewer/mesh_worker.js --bundle --format=esm --target=es2022 --outfile=build/mesh_worker.js "$@"
"$ESBUILD" test.css --bundle --outfile=bundle.css --log-level=error
