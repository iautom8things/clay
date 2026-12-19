"""Tool-result pictures for the hosted model: small JPEGs, never enlarged."""

import random

from PIL import Image

from clay_py import _parser, _run


def picture(path, size, mode="RGB"):
    Image.new(mode, size, (40, 90, 160, 0) if mode == "RGBA" else (40, 90, 160)).save(path)
    return str(path)


def noise(path, size):
    random.seed(1)
    Image.frombytes("RGB", size, random.randbytes(size[0] * size[1] * 3)).save(path)
    return str(path)


def run(*argv):
    return _run(_parser().parse_args(["pictures", *argv]))


def test_pictures_become_jpegs_with_a_768_pixel_long_side(tmp_path):
    paths = [
        picture(tmp_path / "check.png", (1000, 750)),
        picture(tmp_path / "look.png", (1200, 1200), "RGBA"),
        noise(tmp_path / "small.png", (300, 200)),
    ]

    made = run("--out-dir", str(tmp_path / "out"), *paths)["pictures"]

    assert [(p["width"], p["height"]) for p in made] == [(768, 576), (768, 768), (300, 200)]
    for p in made:
        with Image.open(p["path"]) as image:
            assert image.format == "JPEG"
            assert image.mode == "RGB"
            assert image.size == (p["width"], p["height"])

    # Transparent pixels go on white.
    with Image.open(made[1]["path"]) as image:
        assert min(image.getpixel((384, 384))) > 245


def test_a_picture_that_fits_stays_a_png_when_its_jpeg_is_no_smaller(tmp_path):
    flat = picture(tmp_path / "flat.png", (768, 400))
    large_flat = picture(tmp_path / "large-flat.png", (1000, 750))

    made = run("--out-dir", str(tmp_path / "out"), flat, large_flat)["pictures"]

    assert made[0] is None
    assert (made[1]["width"], made[1]["height"]) == (768, 576)


def test_hosted_runs_keep_a_picture_they_refuse_as_it_was(tmp_path, monkeypatch):
    monkeypatch.setenv("CLAY_HOSTED", "true")
    monkeypatch.setenv("CLAY_ROLE", "worker")
    mesh = tmp_path / "part.stl"
    mesh.write_text("solid part\nendsolid part\n")
    broken = tmp_path / "broken.png"
    broken.write_bytes(b"\x89PNG\r\n\x1a\nnot a picture")

    made = run(
        "--out-dir", str(tmp_path / "out"),
        str(mesh), str(broken), picture(tmp_path / "check.png", (1000, 750)),
    )["pictures"]

    assert made[:2] == [None, None]
    assert (made[2]["width"], made[2]["height"]) == (768, 576)
