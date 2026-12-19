"""Pick the sharpest frames, spread evenly across a video."""

import json
import shutil
import subprocess
import tempfile
from pathlib import Path

import cv2

from clay_py.events import UserError, log, progress

# Candidates decoded per output frame; the sharpest of each group wins.
OVERSAMPLE = 4
# Mean absolute pixel difference (0-255, on a 64px grayscale thumbnail) below which
# a frame counts as the same view as the last kept one. Photogrammetry fails on
# near-duplicate views, which a pause in a walk-around video produces.
SAME_VIEW = 4.0


def _duration(video: str) -> float:
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "json", video],
        capture_output=True,
        text=True,
    )
    if out.returncode != 0:
        raise UserError(f"ffprobe could not read {video}: {out.stderr.strip()}")
    return float(json.loads(out.stdout)["format"]["duration"])


def sharpness(path: Path) -> float:
    img = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE)
    scale = 640 / max(img.shape)
    if scale < 1:
        img = cv2.resize(img, None, fx=scale, fy=scale, interpolation=cv2.INTER_AREA)
    return float(cv2.Laplacian(img, cv2.CV_64F).var())


def thumb(path: Path):
    img = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE)
    return cv2.resize(img, (64, 64), interpolation=cv2.INTER_AREA).astype("float32")


def frames(video: str, out: str, max_frames: int = 60) -> dict:
    if not Path(video).is_file():
        raise UserError(f"video not found: {video}")
    out_dir = Path(out).expanduser().resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    duration = _duration(video)
    fps = max_frames * OVERSAMPLE / duration
    log(f"{duration:.1f}s video, sampling at {fps:.2f} fps")

    with tempfile.TemporaryDirectory() as tmp:
        # ffmpeg applies the rotation metadata of phone video when decoding,
        # so portrait clips come out upright.
        cmd = [
            "ffmpeg", "-v", "error", "-i", video,
            "-vf", f"fps={fps:.5f}", "-q:v", "2", f"{tmp}/c_%05d.jpg",
        ]  # fmt: skip
        progress("decoding")
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise UserError(f"ffmpeg failed: {res.stderr.strip()[-500:]}")

        candidates = sorted(Path(tmp).glob("c_*.jpg"))
        if not candidates:
            raise UserError("ffmpeg produced no frames")
        progress("scoring", 0.5)
        scores = [sharpness(c) for c in candidates]

        n = min(max_frames, len(candidates))
        picked, last, skipped = [], None, 0
        for i in range(n):
            lo, hi = i * len(candidates) // n, (i + 1) * len(candidates) // n
            best = max(range(lo, hi), key=scores.__getitem__)
            view = thumb(candidates[best])
            if last is not None and float(abs(view - last).mean()) < SAME_VIEW:
                skipped += 1
                continue
            last = view
            dest = out_dir / f"frame_{len(picked) + 1:04d}.jpg"
            shutil.move(candidates[best], dest)
            picked.append(str(dest))
        log(f"kept {len(picked)} frames, skipped {skipped} near-duplicates")

    return {"frames": picked, "count": len(picked), "skipped_duplicates": skipped}
