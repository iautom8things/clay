"""Every lid style (compliant/lids.scad, the manifest's lid examples) renders closed with its
anchors, and its box and lid pass Clay's mechanics check as the examples join them."""

import pytest

import compliant_rig as rig
from clay_py.plugin_check import measure
from scenes import LIDS

EXAMPLES = rig.lid_examples()


def code(style):
    """The example for a style; the rectangular ones share the snug-lid example."""
    return EXAMPLES.get(style) or EXAMPLES["fins"].replace('cp_lid("fins"', f'cp_lid("{style}"')


def test_the_manifest_has_the_lid_examples():
    assert {"fins", "bayonet", "thread"} <= set(EXAMPLES)


@pytest.mark.parametrize("style", ["plug", "star", "fins", "springs", "shoes", "latch", "bayonet", "thread"])
def test_lid_parts_render_closed_with_their_anchors(style, tmp_path):
    for part, anchor in (("box", "lid_1"), ("lid", "seat")):
        out = rig.render(code(style), part, tmp_path / part, header="")
        m = measure(str(out["stl"]))
        assert m["closed"] and m["manifold"] and m["components"] == 1, (part, m)
        assert not out["warnings"], out["warnings"]
        assert anchor in out["anchors"]


# What the check measures: (joint, key, low, high)
EXPECT = {
    "fins": ("lid_on", "strain", 0.004, 0.0102),
    "star": ("lid_on", "strain", 0.006, 0.0102),
    "plug": ("lid_on", "strain", 0.006, 0.0102),
    "latch": ("lid_on", "strain", 0.006, 0.0102),
}


@pytest.mark.parametrize("style", sorted(LIDS))
def test_lid_passes_the_check(style, tmp_path, monkeypatch):
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "1")
    out = rig.check(LIDS[style], code(style), tmp_path, header="")
    issues = [(i["severity"], i["code"]) for i in out["issues"] if i["severity"] in ("error", "warning")]
    # the bayonet's detent arc is sliced along a straight axis: its round root reads sharp
    allowed = {("warning", "sharp_root")} if style == "bayonet" else set()
    assert set(issues) <= allowed, out["issues"]
    assert out["sequence"]["ok"], out["sequence"]
    if style in EXPECT:
        joint, key, lo, hi = EXPECT[style]
        flex = next(j["flex"] for j in out["joints"] if j["id"] == joint)
        assert flex["measured"]
        assert lo <= flex[key] <= hi, flex
