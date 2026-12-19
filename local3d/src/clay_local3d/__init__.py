"""Single photo to 3D mesh on this Mac, using Hunyuan3D-2's shape model on the Apple GPU.

Speaks the same JSON-lines protocol as clay-py: progress events on stdout, one final
{"event": "done", ...} or {"event": "error", ...} line, logs on stderr.
"""

import argparse
import json
import os
import sys
import time
from pathlib import Path

VENDOR = Path(__file__).resolve().parents[2] / "vendor" / "Hunyuan3D-2"

# name -> (repo, subfolder, inference steps, turbo decoder)
MODELS = {
    "mini-turbo": ("tencent/Hunyuan3D-2mini", "hunyuan3d-dit-v2-mini-turbo", 5, True),
    "mini": ("tencent/Hunyuan3D-2mini", "hunyuan3d-dit-v2-mini", 30, False),
    "turbo": ("tencent/Hunyuan3D-2", "hunyuan3d-dit-v2-0-turbo", 5, True),
    "full": ("tencent/Hunyuan3D-2", "hunyuan3d-dit-v2-0", 30, False),
}


def emit(event, **fields):
    print(json.dumps({"event": event, **fields}), flush=True)


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def device():
    import torch

    if torch.backends.mps.is_available():
        return "mps"
    return "cuda" if torch.cuda.is_available() else "cpu"


_rembg_session = None


def cutout(image):
    """Hunyuan expects the object alone on a transparent background."""
    global _rembg_session
    if image.mode == "RGBA" and image.getextrema()[3][0] < 250:
        return image
    from rembg import new_session, remove

    # rembg now defaults to a much larger model (~20 s per photo here); isnet takes ~2 s.
    _rembg_session = _rembg_session or new_session("isnet-general-use")
    return remove(image.convert("RGB"), session=_rembg_session)


# Loading takes ~40 s (the network is built before weights are read), so --serve keeps them.
_pipelines = {}


def pipeline_for(model):
    if model not in _pipelines:
        sys.path.insert(0, str(VENDOR))
        import torch
        from hy3dgen.shapegen import Hunyuan3DDiTFlowMatchingPipeline

        repo, subfolder, _steps, turbo = MODELS[model]
        emit("progress", stage=f"loading the {model} model (first photo only)", fraction=0.15)
        pipeline = Hunyuan3DDiTFlowMatchingPipeline.from_pretrained(
            repo, subfolder=subfolder, use_safetensors=True, device=device(), dtype=torch.float16
        )
        if turbo:
            pipeline.enable_flashvdm(topk_mode="merge")
        _pipelines[model] = pipeline
    return _pipelines[model]


def generate(image_path, out, model="mini-turbo", octree=256, seed=12345):
    import torch
    from PIL import Image

    _repo, _subfolder, steps, _turbo = MODELS[model]
    started = time.time()

    emit("progress", stage="removing background", fraction=0.05)
    image = cutout(Image.open(image_path))
    pipeline = pipeline_for(model)
    loaded = time.time()
    log(f"prep {loaded - started:.1f}s")

    emit("progress", stage="generating shape", fraction=0.3)
    mesh = pipeline(
        image=image,
        num_inference_steps=steps,
        octree_resolution=octree,
        num_chunks=20000,
        generator=torch.manual_seed(seed),
        output_type="trimesh",
    )[0]

    Path(out).parent.mkdir(parents=True, exist_ok=True)
    mesh.export(out)
    return {
        "output": str(Path(out).resolve()),
        "provider": f"local:{model}",
        "device": device(),
        "triangles": int(len(mesh.faces)),
        "load_s": round(loaded - started, 1),
        "seconds": round(time.time() - loaded, 1),
    }


def serve():
    """One JSON request per stdin line: {"image", "out", "model"?, "octree"?, "seed"?}."""
    for line in sys.stdin:
        if not line.strip():
            continue
        try:
            request = json.loads(line)
            emit("done", **generate(request["image"], request["out"], **{k: request[k] for k in ("model", "octree", "seed") if k in request}))
        except Exception as e:
            import traceback

            traceback.print_exc()
            emit("error", message=f"{type(e).__name__}: {e}")


def main():
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    parser = argparse.ArgumentParser(prog="clay-local3d")
    parser.add_argument("--serve", action="store_true", help="keep models loaded; read JSON requests from stdin")
    parser.add_argument("--image")
    parser.add_argument("--out")
    parser.add_argument("--model", choices=MODELS, default="mini-turbo")
    parser.add_argument("--octree", type=int, default=256, help="marching cubes grid; higher is finer and slower")
    parser.add_argument("--seed", type=int, default=12345)
    args = parser.parse_args()
    if args.serve:
        return serve()
    if not (args.image and args.out):
        parser.error("--image and --out are required without --serve")

    try:
        emit("done", **generate(args.image, args.out, args.model, args.octree, args.seed))
    except Exception as e:  # report every failure as a protocol error
        import traceback

        traceback.print_exc()
        emit("error", message=f"{type(e).__name__}: {e}")
        sys.exit(1)
