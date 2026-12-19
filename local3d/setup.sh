#!/bin/zsh
# Fetch Hunyuan3D-2 (pinned) and install the local single-photo 3D worker.
# Model weights (~1 GB) download on first use into ~/.cache/huggingface.
set -euo pipefail
cd ${0:A:h}
REV=f8db63096c8282cb27354314d896feba5ba6ff8a
if [[ ! -d vendor/Hunyuan3D-2 ]]; then
  git clone -q https://github.com/Tencent/Hunyuan3D-2.git vendor/Hunyuan3D-2
fi
git -C vendor/Hunyuan3D-2 fetch -q --depth 1 origin $REV 2>/dev/null || true
git -C vendor/Hunyuan3D-2 checkout -q $REV
uv sync
echo "local3d ready. First photo downloads ~1 GB of weights."
