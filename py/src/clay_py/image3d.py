"""Single photo -> 3D mesh (.glb) via free Hugging Face Spaces.

Every space here runs on ZeroGPU. Anonymous callers share a tiny daily GPU
quota per IP; set HF_TOKEN (a free account) for real quota and queue priority.
"""

import os
import shutil
import tempfile
import sys
import time
from pathlib import Path

import cv2
import numpy as np
from PIL import Image
from gradio_client import Client, handle_file

from clay_py import mesh_input
from clay_py.events import UserError


def print_to_stderr(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def _client(space: str) -> Client:
    _require_local()
    return Client(space, token=os.environ.get("HF_TOKEN"), verbose=False)


def _require_local() -> None:
    if os.environ.get("CLAY_HOSTED") == "true":
        raise UserError("not available in hosted Clay")


def _file(value) -> str:
    # Gradio returns either a path or an update dict like {"value": path, ...}.
    return value["value"] if isinstance(value, dict) else value


def remove_background(image: str) -> str:
    """Background removal via TRELLIS's CPU preprocessing (no GPU quota used).

    Spaces' own rembg tends to keep tabletops, which then show up as a large flat
    plane fused to the object. TRELLIS returns the object on flat black with the
    alpha dropped, so rebuild the alpha: sizable regions of pure black (the
    outside, the gap inside a handle) are background; small ones are dark paint.
    """
    c = _client("trellis-community/TRELLIS")
    c.predict(api_name="/start_session")
    rgb = np.asarray(Image.open(c.predict(image=handle_file(image), api_name="/preprocess_image")).convert("RGB"))
    black = (rgb.max(axis=2) <= 2).astype(np.uint8)
    _, labels, stats, _ = cv2.connectedComponentsWithStats(black, connectivity=4)
    big = stats[:, cv2.CC_STAT_AREA] > 0.002 * black.size
    big[0] = False  # label 0 is every non-black pixel
    alpha = np.where(big[labels], 0, 255).astype(np.uint8)
    out = Path(tempfile.mkdtemp()) / "cutout.png"
    Image.fromarray(np.dstack([rgb, alpha]), "RGBA").save(out)
    return str(out)


def hunyuan(image: str) -> str:
    c = _client("tencent/Hunyuan3D-2.1")
    # RGBA input with rembg off keeps our cutout; fixed seed makes reruns comparable
    rgba = Image.open(image).mode == "RGBA"
    result = c.predict(
        image=handle_file(image),
        check_box_rembg=not rgba,
        randomize_seed=False,
        seed=1234,
        api_name="/shape_generation",
    )
    return _file(result[0])


def trellis2(image: str) -> str:
    c = _client("microsoft/TRELLIS.2")
    c.predict(api_name="/start_session")
    c.predict(image=handle_file(image), api_name="/image_to_3d")
    return _file(c.predict(api_name="/extract_glb")[1])


def trellis(image: str) -> str:
    c = _client("trellis-community/TRELLIS")
    c.predict(api_name="/start_session")
    result = c.predict(image=handle_file(image), multiimages=[], api_name="/generate_and_extract_glb")
    return _file(result[1])


# Ordered for "auto": verified-and-cheap first. Each takes a cutout image path
# and returns a local mesh path. GPU seconds each requests per call:
# hunyuan 60, trellis2 60 (+ export), trellis 120.
PROVIDERS = {
    "hunyuan": hunyuan,
    "trellis2": trellis2,
    "trellis": trellis,
}


def _save_glb(src: str, out: Path) -> None:
    if Path(src).suffix.lower() == ".glb":
        shutil.copyfile(src, out)
    else:
        mesh_input.load(src, force="mesh").export(out)


def generate(image: str, out: str, provider: str = "auto", log=print_to_stderr, cutout: bool = True) -> dict:
    _require_local()
    if provider != "auto" and provider not in PROVIDERS:
        raise UserError(f"unknown provider {provider!r}; choose from auto, {', '.join(PROVIDERS)}")

    out_path = Path(out).expanduser().resolve()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    names = list(PROVIDERS) if provider == "auto" else [provider]

    if not os.environ.get("HF_TOKEN"):
        log("HF_TOKEN not set: using the anonymous ZeroGPU quota (very small, resets daily)")

    source = image
    if cutout:
        log("removing background...")
        try:
            source = remove_background(image)
        except Exception as e:
            log(f"background removal failed ({e}); using the original image")

    errors = []
    for name in names:
        log(f"{name}: generating...")
        start = time.monotonic()
        try:
            mesh = PROVIDERS[name](source)
            _save_glb(mesh, out_path)
        except Exception as e:
            errors.append(f"{name}: {e}")
            log(f"{name}: failed after {time.monotonic() - start:.0f}s: {e}")
            continue
        seconds = round(time.monotonic() - start, 1)
        log(f"{name}: done in {seconds}s -> {out_path}")
        return {"output": str(out_path), "provider": name, "seconds": seconds}

    hint = "" if os.environ.get("HF_TOKEN") else "\nSet HF_TOKEN (free Hugging Face account) for real ZeroGPU quota."
    raise UserError("all image-to-3D providers failed:\n" + "\n".join(errors) + hint)
