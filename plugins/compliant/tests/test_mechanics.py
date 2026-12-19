"""Every guide snippet, placed and joined as the guide says, passes Clay's mechanics check
in PLA (PETG for the web hinge). The marginal bead explicitly warns at loose tolerance."""

import pytest

import compliant_rig as rig
from scenes import SCENES

SNIPPETS = rig.snippets()

# What the check measures for each snippet: (joint, key, low, high).
EXPECT = {
    "pin": ("pin1_in_a", "strain", 0.010, 0.017),
    "clip": ("clip_in_a", "strain", 0.008, 0.017),
    "hook": ("lid_hooks", "strain", 0.010, 0.0115),
    "bead": ("cap_on", "push_n", 15, 40),
    "detent": ("clicks", "strain", 0.002, 0.0041),
    "hinge": ("case_living_hinge", "strain", 0.003, 0.0062),
    "web": ("case_living_hinge", "strain", 0.004, 0.0085),
    "spring": ("housing_spring", "strain", 0.001, 0.0041),
}

@pytest.mark.parametrize("name", sorted(SCENES))
def test_snippet_passes_the_check(name, tmp_path, monkeypatch):
    monkeypatch.setenv("CLAY_MECHANICS_WORKERS", "1")
    scene = SCENES[name]
    out = rig.check(scene, SNIPPETS[scene.get("snippet", name)], tmp_path)
    issues = [(i["severity"], i["code"], i["message"]) for i in out["issues"] if i["severity"] in ("error", "warning")]
    if name == "bead":
        assert [(severity, code) for severity, code, _ in issues] == [("warning", "weak_hold")]
    else:
        assert issues == []
    if name in EXPECT:
        joint, key, lo, hi = EXPECT[name]
        flex = next(j["flex"] for j in out["joints"] if j["id"] == joint)
        assert flex["measured"]
        assert lo <= flex[key] <= hi, flex
