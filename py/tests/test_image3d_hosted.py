import json
import os
import subprocess
import sys

import pytest

from clay_py import image3d
from clay_py.events import UserError


@pytest.mark.parametrize("provider", ["auto", "hunyuan", "trellis2", "trellis"])
def test_hosted_generation_never_uploads_or_creates_output(monkeypatch, tmp_path, provider):
    monkeypatch.setenv("CLAY_HOSTED", "true")
    monkeypatch.setattr(image3d, "Client", lambda *a, **kw: pytest.fail("photo uploaded"))
    out = tmp_path / "new" / "model.glb"

    with pytest.raises(UserError, match="^not available in hosted Clay$"):
        image3d.generate("private.png", str(out), provider)
    assert not out.parent.exists()


@pytest.mark.parametrize("call", [image3d.remove_background, image3d.hunyuan, image3d.trellis2, image3d.trellis])
def test_hosted_direct_space_calls_are_blocked(monkeypatch, call):
    monkeypatch.setenv("CLAY_HOSTED", "true")
    monkeypatch.setattr(image3d, "Client", lambda *a, **kw: pytest.fail("Space contacted"))
    with pytest.raises(UserError, match="^not available in hosted Clay$"):
        call("private.png")


def test_cli_reports_hosted_error(tmp_path):
    result = subprocess.run(
        [sys.executable, "-c", "from clay_py import main; main()", "image3d", "--image", "private.png", "--out", str(tmp_path / "mesh.glb")],
        env={**os.environ, "CLAY_HOSTED": "true"}, capture_output=True, text=True,
    )
    assert result.returncode == 1
    assert json.loads(result.stdout) == {"event": "error", "message": "not available in hosted Clay"}
    assert not (tmp_path / "mesh.glb").exists()


def test_local_mode_still_uses_space_client(monkeypatch):
    monkeypatch.setenv("CLAY_HOSTED", "false")
    client = object()
    monkeypatch.setattr(image3d, "Client", lambda *a, **kw: client)
    assert image3d._client("example/space") is client
