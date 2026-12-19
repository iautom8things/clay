"""Pictures for the hosted model. Codex resends every picture in a thread, so
the worker sends each one as a JPEG whose long side is at most SIDE pixels:
about a third of a drawn PNG's bytes.

Each picture gets its own answer: the JPEG, or None to send the PNG as it
was, when it already fits SIDE and is no bigger than its JPEG (flat line art
stays sharp) or when it can't be read. Hosted runs check each input with
validate_image; one that fails is kept as it was, and the rest still shrink."""

from pathlib import Path

from PIL import Image

from clay_py.upload_validation import validate_image

SIDE = 768
QUALITY = 70


def pictures(paths: list[str], out_dir: str) -> dict:
    # Never its parent: the worker may have removed that already.
    out = Path(out_dir)
    out.mkdir(exist_ok=True)
    return {"pictures": [_picture(Path(path), out / f"{n}.jpg") for n, path in enumerate(paths)]}


def _picture(path: Path, target: Path) -> dict | None:
    try:
        validate_image(str(path))
        with Image.open(path) as image:
            fits = max(image.size) <= SIDE
            image.thumbnail((SIDE, SIDE), Image.Resampling.LANCZOS)
            _opaque(image).save(target, "JPEG", quality=QUALITY, optimize=True)
            if fits and path.stat().st_size <= target.stat().st_size:
                return None
            return {"path": str(target), "width": image.width, "height": image.height}
    except Exception:  # PIL raises most anything for a broken file
        return None


# JPEG has no alpha: transparent pixels go on white, as the viewer shows them.
def _opaque(image: Image.Image) -> Image.Image:
    if image.mode == "RGB":
        return image
    rgba = image.convert("RGBA")
    flat = Image.new("RGB", rgba.size, "white")
    flat.paste(rgba, mask=rgba.getchannel("A"))
    return flat
