"""Each guide snippet placed as the guide says, with the joints the guide gives.

objects: {id: {part, parent, anchor, at, translate, rotate, print_rotate, material}}, the
first one the ground. A joint's `origin_anchor` names the anchor on `a` that gives its
origin, as the guide's "origin: the hinge_1 anchor" does."""


def snap(id, a, b, flex, purpose):
    return {"id": id, "type": "snap", "a": a, "b": b, "flex": flex, "purpose": purpose}


def connector(body):
    return {"body": body, "axis": [0, 0, 1]}


def press(kind, extra=None):
    return [{"id": "rod_in", "type": "press", "a": "rod", "b": "block", "flex": {"body": "block", "kind": kind, **(extra or {})},
             "purpose": f"The rod presses into the block's {kind.replace('_', ' ')}."}]


def slide(travel, retainer, flex):
    # the retaining detent first: the joint tool wants it there before the slide names it
    return [
        {"id": retainer, "type": "detent", "a": "slider", "b": "track", "flex": flex, "purpose": "The slider clicks along the track."},
        {"id": "run", "type": "slide", "a": "slider", "b": "track", "axis": [0, 1, 0], "travel": travel, "retained_by": retainer,
         "purpose": "The slider runs along the track's tunnel."},
    ]


def flexure(a, axis, anchor, travel, kind):
    return [{"id": f"{a}_{kind}", "type": "flexure", "a": a, "axis": axis, "origin_anchor": anchor, "travel": travel,
             "flex": {"body": a, "kind": kind}, "purpose": f"A {kind.replace('_', ' ')} printed in the {a}."}]


SCENES = {
    "pin": {
        "objects": {
            "a": {"part": "a"},
            "pin_1": {"part": "pin", "parent": "a", "anchor": "pin_1", "at": "seat", "print_rotate": [0, 90, 0]},
            "pin_2": {"part": "pin", "parent": "a", "anchor": "pin_2", "at": "seat", "print_rotate": [0, 90, 0]},
            "b": {"part": "b", "parent": "a", "translate": [0, 0, 15], "print_rotate": [180, 0, 0]},
        },
        "joints": [
            snap("pin1_in_a", "pin_1", "a", connector("pin_1"), "Pin 1 clicks into a."),
            snap("pin2_in_a", "pin_2", "a", connector("pin_2"), "Pin 2 clicks into a."),
            snap("b_on_pin1", "b", "pin_1", connector("pin_1"), "b clicks onto pin 1."),
            snap("b_on_pin2", "b", "pin_2", connector("pin_2"), "b clicks onto pin 2."),
        ],
    },
    "clip": {
        "objects": {
            "a": {"part": "a"},
            "clip": {"part": "clip", "parent": "a", "anchor": "clip_1", "at": "seat", "print_rotate": [90, 0, 0]},
            "b": {"part": "b", "parent": "a", "translate": [0, 0, 12], "print_rotate": [180, 0, 0]},
        },
        "joints": [
            snap("clip_in_a", "clip", "a", connector("clip"), "The clip clicks into a."),
            snap("b_on_clip", "b", "clip", connector("clip"), "b clicks onto the clip."),
        ],
    },
    "hook": {
        "objects": {
            "box": {"part": "box"},
            "lid": {"part": "lid", "parent": "box", "anchor": "window_1", "at": "hook_1", "print_rotate": [90, 0, 0]},
        },
        "joints": [snap("lid_hooks", "lid", "box", {"body": "lid", "repeat": True}, "Two hooks on the lid click into windows in the box.")],
    },
    "bead": {
        "objects": {
            "tube": {"part": "tube"},
            "cap": {"part": "cap", "parent": "tube", "anchor": "bead_1", "at": "groove_1", "print_rotate": [180, 0, 0]},
        },
        "joints": [snap("cap_on", "cap", "tube", {"body": "cap", "kind": "annular"}, "The cap's groove clicks over the tube's bead.")],
    },
    "fins": {
        "objects": {
            "block": {"part": "fins"},
            "rod": {"part": "rod", "parent": "block", "anchor": "fins_1", "translate": [0, 0, 10], "rotate": [180, 0, 0]},
        },
        "joints": press("fins"),
    },
    "ribs": {
        "snippet": "fins",
        "objects": {
            "block": {"part": "ribs"},
            "rod": {"part": "rod", "parent": "block", "anchor": "ribs_1", "translate": [0, 0, 10], "rotate": [180, 0, 0]},
        },
        "joints": press("crush_ribs", {"repeat": False}),
    },
    "detent": {
        "objects": {"track": {"part": "track"}, "slider": {"part": "slider", "parent": "track"}},
        "joints": slide([0, 10], "clicks", {"body": "slider"}),
    },
    "ratchet": {
        "objects": {"track": {"part": "track"}, "slider": {"part": "slider", "parent": "track"}},
        "joints": slide([0, 20], "pawl", {"body": "slider", "repeat": False}),
    },
    "hinge": {"objects": {"case": {"part": "case"}}, "joints": flexure("case", [0, 0, 1], "hinge_1", [0, 30], "living_hinge")},
    "web": {
        "objects": {"case": {"part": "case", "material": "petg"}},
        "joints": flexure("case", [1, 0, 0], "hinge_1", [0, 45], "living_hinge"),
    },
    "spring": {"objects": {"housing": {"part": "housing"}}, "joints": flexure("housing", [0, -1, 0], "spring_1", [0, 3], "spring")},
    "pip": {"objects": {"hinge": {"part": "hinge"}}, "joints": []},
}


# Lids (the manifest's lid examples, compliant/lids.scad): the box is ground, the lid pinned
# at its seat on the box's lid_1, both printed as modelled.
def lid(joints, path=None):
    lid_obj = {"part": "lid", "parent": "box", "anchor": "lid_1", "at": "seat"}
    if path:
        lid_obj["path"] = path
    return {"objects": {"box": {"part": "box"}, "lid": lid_obj}, "joints": joints}


def lid_press(purpose):
    return [{"id": "lid_on", "type": "press", "a": "lid", "b": "box", "axis": [0, 0, 1],
             "flex": {"body": "lid", "kind": "fins", "repeat": True}, "purpose": purpose}]


def unscrew(deg, pitch):
    """The motion path Clay gives a thread joint's a: back a turn per pitch, 15° a keyframe."""
    n = -(-deg // 15)
    return [{"rotate": [0, 0, -deg * k / n], "translate": [0, 0, -pitch * deg * k / n / 360]} for k in range(1, n + 1)]


LIDS = {
    "fins": lid(lid_press("Grip fins all round the lid's skirt press the box walls.")),
    "star": lid(lid_press("The star skirt's arms press the box walls near the corners.")),
    "plug": lid(lid_press("The plug's freed panels press their nubs into the box walls.")),
    "shoes": lid(lid_press("A U spring shoe on each side presses the box wall.")),
    "latch": lid([snap("lid_on", "lid", "box", {"body": "lid", "repeat": True}, "Two latch heads click into catches in the box's long walls.")]),
    "bayonet": lid(
        [
            {"id": "lid_click", "type": "detent", "a": "lid", "b": "box", "flex": {"body": "lid"},
             "purpose": "Bumps on two springs in the skirt click over nubs in the jar wall."},
            {"id": "lid_twist", "type": "hinge", "a": "lid", "b": "box", "axis": [0, 0, 1], "origin": [0, 0, 0], "travel": [0, 90],
             "removable": True, "retained_by": "lid_click", "purpose": "The lugs turn a quarter turn along their channels."},
        ],
        [{"rotate": [0, 0, 90]}, {"rotate": [0, 0, 90], "translate": [0, 0, -40]}],
    ),
    "thread": lid(
        [{"id": "cap_on", "type": "thread", "a": "lid", "b": "box", "axis": [0, 0, 1], "origin": [0, 0, 0], "pitch": 4, "travel": [0, 810],
          "purpose": "The cap screws onto the jar's neck."}],
        unscrew(810, 4),
    ),
}
