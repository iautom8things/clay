"""Every part of every guide snippet renders closed and manifold, quickly, with the bodies
and anchors the guide relies on."""

import pytest

import compliant_rig as rig
from clay_py.plugin_check import measure

SNIPPETS = rig.snippets()
CASES = [(name, part) for name, code in SNIPPETS.items() for part in rig.parts_of(code)]

# Anchors a snippet's part must publish: connectors their seat, hosts one per feature.
ANCHORS = {
    ("pin", "pin"): {"seat"},
    ("pin", "a"): {"pin_1", "pin_2"},
    ("pin", "b"): {"pin_1", "pin_2"},
    ("clip", "clip"): {"seat"},
    ("clip", "a"): {"clip_1"},
    ("hook", "box"): {"window_1", "window_2"},
    ("hook", "lid"): {"hook_1", "hook_2"},
    ("bead", "tube"): {"bead_1"},
    ("bead", "cap"): {"groove_1"},
    ("fins", "fins"): {"fins_1"},
    ("fins", "ribs"): {"ribs_1"},
    ("detent", "track"): {"dimples_1"},
    ("detent", "slider"): {"detent_1"},
    ("ratchet", "track"): {"rack_1"},
    ("ratchet", "slider"): {"pawl_1"},
    ("hinge", "case"): {"hinge_1"},
    ("web", "case"): {"hinge_1"},
    ("spring", "housing"): {"spring_1"},
    ("pip", "hinge"): {"hinge_1"},
}


def test_the_guide_has_a_snippet_for_every_feature_and_stays_short():
    assert set(SNIPPETS) == {"pin", "clip", "hook", "bead", "fins", "detent", "ratchet", "hinge", "web", "spring", "pip"}
    assert len(rig.GUIDE.read_text()) < 6000


@pytest.mark.parametrize("name,part", CASES)
def test_snippet_part_renders_closed_with_its_anchors(name, part, tmp_path):
    out = rig.render(SNIPPETS[name], part, tmp_path)
    m = measure(str(out["stl"]))
    assert m["closed"] and m["manifold"], m
    assert m["components"] == (2 if name == "pip" else 1), m
    assert not out["warnings"], out["warnings"]
    assert out["seconds"] < 3.0
    assert ANCHORS.get((name, part), set()) <= set(out["anchors"]), out["anchors"]

