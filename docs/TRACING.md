# Tracing: exact outlines from one photo on the Clay mat

This doc covers photo tracing: the printable Clay mat, how `clay-py trace`
turns one photo into true-scale outlines, how accurate those outlines are, and
how Clay reads the fit coupon from a photo. It is for users who trace tools
for holders and shadow boards, and for contributors who work on the tracer,
its Elixir API or its MCP tools. It is also the contract for tracing: if code
and this file disagree, fix one of them in the same change.

## Why

Holders, shadow boards and gridfinity bins need a tool's outline to half a
millimetre. Photogrammetry and single-photo 3D can't give that; a tape measure
and calipers can, but slowly. The Clay mat can: you lay the tools on a printed
sheet with four markers, take one photo from above, and the markers turn the
photo into a true-scale, top-down image. From that image Clay traces every
object's outline in millimetres and adds each one as a fixture.

## The mat

A printable page with four ArUco markers (OpenCV `DICT_4X4_50`), one in each
corner. Each marker is a 30 mm square, and its outer corner is 10 mm in from
the page corner. The marker ids tell the paper size, so a photo identifies its
own mat:

| paper | page (mm) | marker ids (TL, TR, BR, BL) |
|---|---|---|
| `letter` | 215.9 x 279.4 | 0, 1, 2, 3 |
| `a4` | 210 x 297 | 4, 5, 6, 7 |

Also on the page:

- a 100 mm scale bar between the bottom markers, so the user can check the
  print scale with a ruler
- the instructions, as three lines of 7 pt type centred between the top
  markers:
  - "Print at 100%. Lay tools flat inside the markers, clear of them."
  - "Keep them a finger's width apart, and tall tools their own height
    apart."
  - "Photograph from straight above with 2x zoom from about 50 cm, the whole
    page in the frame."

  From 50 cm with 2x zoom the page still fits, and a thick tool's parallax
  (see Accuracy) is about half what it is from the 28 cm that filling the
  frame at 1x takes. Tools closer than a few millimetres can trace as one
  outline, and a tall tool's shadow reaches further: a 45 mm tape measure
  15-17 mm from a block traced as one outline with it in 2 of 10 photos.
- nothing else inside the working area, which is the rectangle between the
  markers' inner edges. It stays white.

The scale bar and the instructions stay at least 5 mm (one marker cell) clear
of the markers, which ArUco needs as a white border.

Page coordinates are millimetres with the origin at the page's top-left corner,
x to the right and y down. `clay-py mat` renders the page at 300 dpi and saves a
PDF whose physical size is the paper size, so it prints at exact scale.

## Coordinates of traced outlines

Outlines leave `clay-py trace` in Clay's scene frame:

- millimetres
- origin at the centre of the page
- +X to the right
- +Y toward the top of the page (away from the person who took the photo, if
  they held the phone upright over the mat)

Each object's `points` are relative to its own centroid, and the object's
`centroid` gives where it lay on the mat. Adding the traced objects at their
centroids keeps the layout the user arranged, which is often exactly the
shadow-board layout they want.

## CLIs (JSON lines, same protocol as the rest of clay-py)

```
clay-py mat --out MAT.pdf [--paper letter|a4]
    -> done {"output", "paper", "size_mm": [w, h], "preview": "MAT.png"}

clay-py trace --image IMG --out-dir DIR [--paper auto|letter|a4] [--min-area 150]
    -> done {"outlines": "DIR/outlines.json", "preview": "DIR/preview.png",
             "rectified": "DIR/rectified.jpg", "paper", "count",
             "marker_rms_mm", "camera", "warnings": ["..."]}
```

`python -m clay_py.synth --out DIR --count N` makes synthetic mat photos with
known outlines (library tools, soft shadows, a tilted phone with blur, noise
and JPEG) and reports the tracing error against them.

`DIR/outlines.json`:

```json
{
  "paper": "letter",
  "px_per_mm": 10,
  "marker_rms_mm": 0.11,
  "camera": {"height_mm": 281.9, "tilt_deg": 4.0, "nadir": [0.0, -19.7]},
  "warnings": ["t3: trimmed a shadow reaching 11 mm beyond it. ..."],
  "objects": [
    {
      "id": "t1",
      "points": [[x, y], ...],
      "holes": [[[x, y], ...], ...],
      "centroid": [x, y],
      "bbox_mm": [w, h],
      "area_mm2": 1234.5,
      "touches_edge": false,
      "incomplete": true
    }
  ]
}
```

- `camera` is where the phone was, estimated from the homography (see
  Accuracy): its height above the mat, its tilt from straight down, and
  `nadir`, the point on the mat right below the lens, in the scene frame.
  Parallax at any thickness follows from it.
- `points` is the outer boundary, counterclockwise, simplified to within
  0.15 mm of the traced contour. `holes` are inner boundaries (a pair of
  pliers' handle loop, a key ring), clockwise.
- `id`s are `t1`, `t2`, ... in reading order: top to bottom, then left to
  right, with rows judged by vertical overlap.
- `touches_edge` is true when the outline reaches the page edge (4 mm in), a
  marker, the printed text or scale bar, or the edge of the photo, so part of
  the object may be cut off; a warning names what it touches.
- `incomplete` is there, true, when much of the outline is a guess: at least
  40% of it runs over flat colour, or a bite over 5 mm deep had to be filled
  (step 6). The object is probably white, light grey or bare aluminium, which
  doesn't stand out from the paper, and part of it may be missing; a warning
  says so.
- `warnings` are the done event's, kept here so a phone that reloads still
  shows them. An object's own warnings start with its id ("t2: ..." or "t2
  touches ..."), so the phone and the `trace` tool attach them to its row.
- `preview.png` is the rectified mat with each outline drawn in a distinct
  colour, its id, and its width x height in mm. Trimmed shadows are shaded
  purple, and a footer gives the paper, the count and the marker fit. An
  agent or a person should be able to check the trace from this one image.

### How tracing works

1. Detect markers. Paper comes from their ids. Fewer than 3 markers found is an
   error that says which ones are missing and how to retake the photo.
2. Fit a homography from all detected marker corners (up to 16 points) to
   their page positions, with RANSAC. `marker_rms_mm` is the fit residual. A
   marker whose corners still fit more than 0.5 mm off (partly covered, or on
   a bent corner) is dropped while three others remain, and the rest are
   refitted. `marker_rms_mm` is typically ~0.1 mm, because detected corners
   sit slightly inside the printed ones. Above 1 mm, warn that the paper
   wasn't flat. A print that isn't at 100% scales all four markers alike and
   still fits exactly, so the markers can't catch it; the scale bar is for
   that.
3. Warp to a rectified top-down image at 10 px/mm.
4. Mask out everything printed: the markers, scale bar and text.
5. Separate objects from the white paper. A smooth model of the paper's
   colour is divided out, so light gradients and colour casts don't matter.
   Shadows are the classic failure: a shadow is darker but has the paper's
   hue. A watershed floods the page from seeds, with the flooding height set by
   how much steeper the colour changes over 1 px than over 3 px:
   - paper that is white beyond doubt (within 4 of it, chroma counting double:
     a steel blade catching the lamp came within 3 L* of the paper on rendered
     photos, but a little blue or warm);
   - dark or colourful pixels, a pixel in from their edge (a round tool's flank
     darkens as it turns away and can meet its own shadow with hardly an edge
     between);
   - grey pixels just behind a sharp edge seen from the paper, lit or in a
     tool's soft shade, where the edge is a step: a crisp shadow's edge is a
     ramp that keeps darkening past it.

   A soft shadow fades, so it goes to the paper, while even a
   faint object edge holds; the sharpness threshold is calibrated per photo
   from the markers' printed edges. Each edge then moves to the zero-crossing
   of the second derivative in linear light, which a fading shadow can't pull
   outward. Warn when a trimmed shadow reached 10 mm or more, and say that it
   may be a steel blade as light as the paper. Grey objects
   (steel) look like shadows by colour; what tells them apart is that edge
   toward the paper, sharp for an object. Where a grey part lies in a shadow
   as dark as itself, its outline there is a guess (step 6), and trace warns.
   White, light grey and bare aluminium tools look like the paper or its
   shadows, so they trace short or not at all: measure those instead.
6. Take each connected component, and where its outline is a guess, err
   large, so a pocket cut from it still takes the tool:
   - A hole is kept only if sharp edges ring it (under half of its walls run
     over flat colour), at most half of it is brighter than the paper, and it
     isn't a stripe under 3 mm wide and 20 times as long. A real hole shows the
     paper, lit or in its tool's shadow, inside the tool's edge; a light grey
     tool's own face trimmed as shadow is walled by guesses (on the rendered
     grey block, all of its walls, though half of it looked like lit paper),
     and a highlight along a glossy tool's rounded edge is a bright stripe.
   - A bite out of the outline (what a closing with a 20 mm disk adds) is
     filled when at least 40% of its walls run over flat colour, where the
     edge was lost in a shadow as dark as the tool: bright steel beside its
     own shadow. A real notch, such as a wrench's jaw, has sharp walls. On
     rendered photos, false bites had 48% or more of their walls flat and
     real concavities over 1 mm deep 37% at most. A bite over 1 mm deep gets
     a warning; one over 5 mm marks the object `incomplete`.
7. Take contours, with holes, dropping objects and holes under `--min-area`
   mm² (a steel ruler's 6 mm hanging hole goes).
8. Simplify, convert to the scene frame, and write the outputs.

### Accuracy

The target is ±0.5 mm on a 150 mm flat object in a phone photo taken roughly
from above, with tilt up to 20°. The homography is exact only in the mat's
plane, so anything with thickness traces bigger than it is.

**Flat tools.** `python -m clay_py.synth --out DIR --count N` paints library
tools flat onto the page, with soft shadows and tilt up to 20°. On 30 such
photos (112 tools) every outline was within 0.5 mm: 0.25 mm Hausdorff on
average and 0.49 mm at worst, after aligning centroids. That holds for tools
under about 1 mm thick, such as a card, a ruler or a square.

**Thick tools.** `python -m clay_py.synth3d --out DIR --count N` renders the
library's meshes at their real thickness, settled on the mat as they would
lie: chisels on 22 mm handles, a 28 mm screwdriver, a 45 mm tape measure, a
drill on its side, a 40 mm block, a hex key set, a knife, pliers, a 12 mm pen,
a pencil and a ruler. The phone is a perspective camera 40-60 cm from the
page, at 1x or 2x zoom, tilted up to 20°. Every point of the page shows what
the ray from the lens meets first, so a tool's top lands beyond its footprint
and a round handle hides the paper under its flanks. The tools are shaded,
cast soft shadows from a lamp and the room, and go through synth.py's blur,
noise and JPEG. The truth is each tool's footprint (its mesh projected
straight down: what a pocket must hold) and its silhouette (what the lens
sees, what a perfect tracer would find). A pocket cut to an outline takes the
tool when the tool, slid to its best place, sticks out of it by no more than
the default 0.5 mm clearance.

On 50 photos, 124 thick tools and 10 rulers, at 1x from 40, 50 and 60 cm and
2x from 50 and 60 cm:

- The camera came within 0.13 mm of the phone's true height and 0.4 mm of
  its nadir, with the focal length from EXIF.
- The tracer found each silhouette to a median 2.0 mm, most of it a fringe
  of the tool's own shadow where a dark wall meets it, so pockets err loose
  there. It fell short of a silhouette by more than 2 mm once, a steel blade
  as light as the paper (Limits).
- As traced, a thick tool's far side stands out by its parallax: a median
  4.2 mm past the footprint and up to 25 mm (a 40 mm block from 40 cm,
  tilted 18°), over the 55 tools whose trace matched their silhouette to
  within 2 mm. Its near side can come up short too, because a round handle
  is widest halfway up and hides the paper beneath it. Of all 124, 114 went
  into a pocket cut to their own traced outline.
- With each tool's thickness and `sides` taken out (below), 119 of 124 went
  in. Of the 55 cleanly traced, 54 went in, with the outline a median 2.1 mm
  past the footprint and its widest gap 2.3 mm.
- The rule Clay used before this study, the outline intersected with itself
  scaled for the whole thickness (`straight`) or half of it (`round`), took
  80 of 124. It cut into every tape measure (16 of 16), by up to 5.3 mm,
  because a real case has rounded edges and a lock button standing out
  partway up. It also cut too tight 7 of 10 hex key sets, 2 of 13 pens and 4
  of 9 pencils.

| tool | mm thick | `sides` | as traced | before this study | now |
|---|---|---|---|---|---|
| tape measure | 45 | straight | 16/16 | 0/16 | 16/16 |
| block | 40 | straight | 10/10 | 10/10 | 9/10 |
| hex key set | 30 | straight | 10/10 | 3/10 | 10/10 |
| knife | 19 | straight | 10/10 | 9/10 | 10/10 |
| pliers | 12 | straight | 10/10 | 9/10 | 9/10 |
| pen | 12 | round | 13/13 | 11/13 | 13/13 |
| pencil | 7 | straight | 9/9 | 5/9 | 9/9 |
| drill | 60 | uneven | 5/10 | 5/10 | 9/10 |
| screwdriver | 28 | uneven | 7/7 | 6/7 | 7/7 |
| chisel | 22 | uneven | 12/14 | 11/14 | 14/14 |
| narrow chisel | 22 | uneven | 12/15 | 11/15 | 13/15 |

Pockets that took their tool, out of the photos each tool was in. "As
traced" is today's tracer with nothing taken out; "before this study" is the
old tracer with the old rule (`uneven` tools had none). Of the five misses
left, one block was traced as one outline with a tape measure beside it, one
blade was left out, one pair of pliers traced 1.3 mm short, and two were 0.51
and 0.61 mm tight.

**Why.** A point z mm up, r mm from the nadir (the point on the mat under the
lens), traces r·z/(H − z) further out, H the phone's height above the mat. A
tool's far side traces from its top edge. Its near side traces from its
lowest outermost point: a box's near wall meets the mat, so a box's near side
is exact, but a round handle is widest halfway up, so its near side traces as
far out as its middle does.

**The camera.** trace estimates the phone's height, tilt and nadir from the
homography, and writes them into outlines.json as `camera`. The focal length
comes from EXIF, else from the homography when the photo is tilted 3° or
more, else it's taken as 52 mm (2x, what the mat asks for). Without EXIF the
height came within 2% from 3° of tilt, and within 8% for a level 2x photo. A
level 1x photo reads twice as high, so only half its parallax comes out. That
leaves a pocket loose rather than tight, which is why the guess is the long
lens: guessing 26 mm made a level 2x photo read 46% low and would take out
twice the parallax.

**Taking parallax out.** `clay_py.trace.footprint(outline, camera,
thickness, sides)` scales the outline's near sides back by (H − z_near) / H
about the nadir and its far sides by (H − z_far) / H, neither by less than
0.5. It takes the intersection of the two scaled outlines, or their union
where z_near > z_far, and keeps the intersection's largest piece. Clay's
`outline` sources render the same way (Scene source type `outline`).

| `sides` | z_near | z_far | for |
|---|---|---|---|
| `straight` | t/3 | 2t/3 | a tool that thick all along with flat faces: a tape measure, a case, a block, pliers, a knife |
| `round` | t/2 | t/2 | round across: a pen, a dowel, a hex key |
| `uneven` | t/2 | 0 | a thick round handle on a thin blade or shaft: a chisel, a screwdriver, a file, a drill |
| none | | | flat tools: the outline stays as traced |

A sharp box would be (0, t). The thirds cover rounded edges and parts
standing out partway up, and on a sharp box they leave a third of the
parallax loose on each side: a 40 mm block came out a median 4.5 mm past
its footprint instead of 13.8. `uneven` never cuts. It only moves the near
sides toward the lens, by the parallax of half the thickness, which is where
a round handle hides the paper; the far sides stay as traced, so its pockets
stay as loose as the raw trace on that side.

Clay's renders match it. Every outline traced from the 50 photos
`synth3d.study()` renders (seeds 3000-3049) went through
`Clay.Tracing.add_objects/4` and `Clay.Assembly.render/2` once for each
`sides` and once without, 520 fixtures in all. Each rendered footprint came
within 0.00001 mm of `footprint`'s, apart from its largest-piece rule: 7 of
the 130 `straight` intersections had small extra pieces, 0.002-2.2 mm² in
all and up to 2.3 mm from the main one, which Clay keeps and `footprint`
drops. Cut to Clay's
renders with each tool's own `sides` and the trace's camera, 130 of the 132
tools found (8 of them rulers) went into their pockets, against 120 as
traced and 87 with the rule Clay rendered before, which cut into all 15 tape
measures, by up to 3.1 mm, and 9 of 10 hex key sets.

**Photography.** Parallax at a tool's top is r·z/(H − z), in mm, at
r = 100 mm from the nadir:

| phone | height | 10 mm tool | 22 mm handle | 45 mm case |
|---|---|---|---|---|
| 1x, the page filling the frame | 28 cm | 3.7 | 8.5 | 19.1 |
| 1x | 40 cm | 2.6 | 5.8 | 12.7 |
| 2x | 50 cm | 2.0 | 4.6 | 9.9 |
| 2x | 60 cm | 1.7 | 3.8 | 8.1 |

Tilt moves the nadir off the page's middle by H·tan(tilt): 9 cm at 10° from
50 cm, which nearly doubles r for the tools on the far side. The advice:

- 2x zoom from 50-60 cm. The letter page still fills 84% of the frame from
  50 cm and 70% from 60 cm, at 12 and 10 px/mm; 1x from 50-60 cm gives only
  5-6 px/mm. Thin tools (a ruler, a pencil, a pen, pliers) traced to a median
  0.5 mm of their silhouette at 2x from 50 cm, 0.8 mm at 2x from 60 cm, and
  0.8-2.0 mm at 1x.
- Hold the phone level over the middle of the page, and put the thickest tools
  nearest the middle.
- Keep tall tools at least their own height from the next tool. A 45 mm tape
  measure 15-17 mm from a block traced as one outline with it in 2 of 10
  photos: its shadow bridged the gap.
- Give every thick tool its thickness and `sides`. After that, the widest gap
  in a cleanly traced pocket was a median 2.3 mm at 2x from 50 or 60 cm, and
  4.3 mm at 1x from 40 cm.

**Limits.**

- A steel blade that catches the lamp can come out as light as the paper,
  and then the tracer can't tell it from the paper or its shadow. In the
  renders, one chisel blade in 29 was left out; the old tracer left out four
  steel parts. trace warns that it trimmed a long shadow there: check the
  preview, and retake with the lamp off to one side or measure the blade.
- The outline takes a fringe of a thick tool's own shadow where a dark wall
  meets it (the median 2 mm above; a drill's reached 16 mm). Pockets err
  loose there.
- The renders are not photos. Real phone photos haven't been measured yet.

## Reading the fit coupon

`/fit` in Clay Local can read the fit coupon (`priv/static/gallery/fit-coupon`)
from a photo instead of the user picking labels (`Clay.FitCalibration.read_coupon/2`).
The user leaves the peg in the tightest hole it slides into and, with a second
peg, one in the tightest it presses into, handles pointing off the front edge,
and photographs the coupon on the mat. The page picks the holes on its ladders;
the user checks them and saves as usual.

```
clay-py fit-coupon --image IMG [--paper auto|letter|a4]
    -> done {"slip": 0.1, "press": null, "paper", "marker_rms_mm",
             "holes": [{"label": ".10", "covered": true, "contrast": 0.01, "showing": 0.0, "handle": 1.0}, ...]}
    -> done {"refused": "No Clay mat markers found. ..."}
```

`slip` is the clearance of the loosest covered hole, the one the peg slides
into, and `press` that of the tighter one, `null` with one peg. A photo it
can't read is still a `done` event: `refused` says what to change, and Clay
shows it to the user as it is, with the photo called by the user's own file
name. An `error` event is the tool failing, and Clay says only to try another
photo. Everything is deterministic: no model is asked
anything.

How it reads (`clay_py.coupon`):

1. The mat check (`trace.checked_mat`, the same as `mat-check`) and the
   rectified page at 10 px/mm, divided by the paper's own light.
2. Open holes: an open hole shows the paper through it, so a 4 mm disk there
   is nearer the paper's colour than the ring of plate round it, all the way
   round (the coupon's edge has paper on one side only).
3. The row: the most of those a pitch (9.8 mm) apart on a line, at least 4.
   The pitch must measure within 3% of the coupon's, or the coupon or mat was
   scaled when printed.
4. Which way round and which hole is which: every placement of the eight
   holes that fits the open ones, both ways round. A hole it didn't see open
   must have the plate's colour round it (a covered hole, or one partly
   hidden by a neighbour's handle); the coupon's outline must fit, not-paper
   inside and paper round it, clearly better than any other placement. The
   holes sit 5.9 mm from the front edge and 12.6 mm from the back of the
   wall, which gives the way round. When the outline only fits with
   something in another colour round those holes, such as a peg printed in
   another filament, the photo is refused for that.
5. A hole holds a peg when its handle hides all of it: next to no contrast and
   the plate's colour over its middle. Under 10% of the middle showing paper
   is covered; 10-15% is unsure and the photo is refused.
6. Each covered hole's handle must point off the front edge: on a line from
   the hole's centre, 5 to 13 mm past the edge and turned up to 25° either
   way, at least 80% is the plate's colour (`handle`). A handle lying along
   the row hides the next hole as well; at the row's end that is exactly two
   holes, which would otherwise read as a slide and a press. The line skips
   the mat's printing and the margin round it (`trace.blocked`), so printed
   text or a marker can't pass for a black or grey coupon's handle. On 40
   fresh renders that changed no handle, and all 40 read right.

It refuses, saying how to retake the photo, when the mat check fails, when it
can't find the row (a white or light grey coupon doesn't stand out from the
paper), when the placement is unclear, when something in another colour lies
over the holes, when a hole is unsure, when no hole is covered, when more than
two are, and when a covered hole has no handle off the front edge.

**Accuracy.** `python -m clay_py.synth_coupon --out DIR --count N` renders the
printed STLs through `clay_py.synth3d`: the coupon at any angle near the
middle of the mat, pegs upside down in their holes with the tip on the paper
and the handle off the front edge, in the coupon's filament (orange, red,
blue, green, black or grey), a phone 40-60 cm up at 1x or 2x and tilted up
to 20°, a soft lamp and the room, shadows on the mat, then blur, noise and
JPEG at 12 or 3 MP. The thresholds were set on 132 photos, one or two pegs,
handles turned up to about 20° off straight; on 60 more rendered afterwards
it read every pair right, with no refusals and no wrong readings.

The handle check (step 6) came after, and was measured on 174 more:

| Photos | Handles | Read right | Refused | Wrong |
|---|---|---|---|---|
| 60 | one or two pegs, off the front edge give or take 10° | 60 | 0 | 0 |
| 30 | one peg, turned up to 20° off straight | 30 | 0 | 0 |
| 36 | one peg beside an end hole, lying along the row over it, every colour | 0 | 36 | 0 |
| 48 | one peg, its handle every 15° round | 13 | 35 | 0 |

A handle within 25° of straight filled the whole line every time; one turned
45° or more filled at most 61% of it, and one along the row none. Of 18
photos with the pegs in another colour than the coupon, 16 were refused for
the colour, one for the handle, and one read right.

The renders are not phone photos. They have exact geometry and real phone
poses, but no shadow falls on the coupon itself (a handle 4 mm above the
plate casts none), no light bounces off the hole walls into the hole, the
plastic has no layer lines, gloss or stringing, the paper lies perfectly
flat, and no hand or other object is in the frame. The lamp is 5-35° from
overhead, so a handle's shadow on the mat reaches at most about 7 mm; a lower
lamp could cast a dark one onto the line in step 6, which for a grey or black
coupon may pass for a handle. White and light grey filament isn't rendered:
it is expected to be refused. Real phone photos are still to be checked.

## Scene source type `outline`

```json
{"type": "outline", "points": [[x, y], ...], "holes": [[[x, y], ...]], "thickness": 18,
 "camera": {"height": 281.9, "nadir": [-39.57, 29.34]}, "sides": "straight"}
```

It renders as `linear_extrude(height = thickness) polygon(points, paths)`: the
traced shape standing on z = 0, with its centroid at the origin. `thickness` is
the object's height lying flat, which a photo can't see, so the user or the
agent supplies it. Default 10 mm. `holes` is optional.

`camera` is the trace's camera in the outline's own frame: `height` above the
mat and `nadir`, the point below the lens, relative to the centroid. `sides`
says the tool's shape, and so how far up each side of it the photo saw
(Accuracy, "Taking parallax out"). With both, the polygon's near sides, which
face `nadir`, scale about it by k_near = (height − z_near) / height, and its
far sides by k_far = (height − z_far) / height, neither under 0.5:

| `sides` | z_near | z_far | renders as |
|---|---|---|---|
| `"straight"` | thickness / 3 | 2 · thickness / 3 | the intersection of the polygon scaled by k_near and by k_far |
| `"round"` | thickness / 2 | thickness / 2 | the polygon scaled by k_near |
| `"uneven"` | thickness / 2 | 0 | the union of the polygon scaled by k_near and the polygon as traced |
| none | | | the polygon as traced |

A scale under 1 moves a side toward the lens: the near sides out of the
outline by the parallax of z_near, where a tool is wider above the mat than
on it (a round handle hides the paper under its flanks), and the far sides
into it by the parallax of z_far, which pushed them away from the lens. An
`"uneven"` tool's far sides (k_far = 1) stay as traced, so a correction for
a chisel's handle never cuts into its blade. This is `clay_py.trace.footprint`, except
that an intersection keeps every piece where `footprint` keeps the largest.

Clay checks that `points` and each hole have at least 3 `[x, y]` pairs, that
`thickness` is above 0, that `camera` has a positive `height` and an `[x, y]`
`nadir`, and that `sides` is `"straight"`, `"round"` or `"uneven"`.

## Elixir API (`Clay.Tracing`)

- `run(project, photo, opts \\ [])`: runs `clay-py trace` on a project-relative
  photo into `.clay/traces/<unix ms>/`; Clay keeps the newest 20 traces.
  Options: `paper`, `min_area`, and `on_event` (called with each progress
  event). Returns `{:ok, %{outlines:, preview:, rectified:, objects:, warnings:,
  paper:, marker_rms_mm:, camera:}}`: project-relative paths, the `objects` and
  `camera` of outlines.json as they are, and the trace's warnings. A photo
  whose markers can't be found is `{:error, msg}`, and `msg` says how to
  retake it.
- `latest(project)`: outlines.json of the newest finished trace,
  project-relative, or nil.
- `add_objects(project, outlines, picks, opts \\ [])` adds traced objects as
  fixtures and returns `{:ok, objects}`. It doesn't render.
  - `outlines` is the path `run/3` returned (or an absolute one inside the
    project).
  - `picks` is `[%{"id" => "t1", "name" => "Chisel", "thickness" => 22,
    "sides" => "uneven"}]`. `name` defaults to "Tool 1" for `t1` and
    `thickness` to 10. `sides` is `"straight"`, `"round"` or `"uneven"` (Scene
    source type `outline`); left out, as for a flat tool, the outline stays as
    traced.
  - Each object's id comes from its name (`chisel`, then `chisel_2`), its
    source is the outline with the trace's `camera` and the pick's `sides`,
    and its transform translates it to its centroid, keeping the mat layout.
  - `opts`: `parent` and `anchor` pin every object there (a shadow board and
    its pocket anchor); otherwise each is a root. `clearance` defaults to 0.5.
    There's no motion unless `motion` is given (a flat tool lifts out straight
    up).
  - All or nothing: a bad pick adds nothing.
- `parallax_mm(camera, object, thickness)`: how far parallax pushes a traced
  object's far side out at that thickness, in mm, from outlines.json's
  `camera` and object; nil without a camera.
- `parallax(source)`: the same for an `outline` source, as `%{grow:, taken:}`.
  `taken` is how far its `sides` bring its farthest point back in: 0 without
  `sides`, and for `"uneven"`, whose far sides stay as traced. nil without a
  camera.
- `parallax_scale(source)`: `{k_near, k_far, nadir}`, the scales its render
  takes about `nadir` (the `sides` table above), or nil without `camera` and
  `sides`.
- `mat_path(paper)`: `{:ok, "/mat/clay-mat-<paper>.pdf"}` for `"letter"` or
  `"a4"`. `clay-py mat` makes it once into `priv/static/mat/`, and again when
  mat.py changes; its preview sits beside it as `clay-mat-<paper>.png`.
  Tests read stand-ins from `_build/test/mat` (`:mat_dir`, written by
  test_helper.exs), so a project page's mount never runs clay-py there.

## MCP tools

- `mat`: the download URL of the mat PDF for each paper size, plus the
  photography tips.
- `trace(photo, paper?, min_area?)`: runs `clay-py trace` on a project photo.
  Returns the preview image as image content and a line per object (id, size
  in mm, area, where it lay, holes), then the warnings, and a reminder that a
  photo can't see thickness, that the parallax warning is for 10 mm, and to
  ask each tool's thickness and shape, which is its `sides`.
- `add_traced(picks, parent?, anchor?, clearance?, motion?, outlines?,
  render?)`: adds picked outlines as fixtures (from the latest trace unless
  `outlines` names another) and returns a look image. A pick may carry
  `sides`. Into a template part: `parent` the part with its `"pocket"`
  anchor, then `set_params` its `holds` to the new ids; the reply says so. It
  also says, per tool at its thickness, how much parallax was taken out or is
  left in, and it posts the trace preview to the chat captioned with which
  outline became which tool at what thickness ("t1 Screwdriver 15 mm · t2
  Block 40 mm, straight"), so a mix-up shows before it's carved. `motion` is
  a preset such as `"lift"`.
- `set_params` on a traced fixture sets its `thickness` and `sides` (null
  clears it), and says how much parallax that leaves.

## Phone UI

In the Media tab, a "Trace tools on the Clay mat" card:

1. Links to download the mat (Letter, A4).
2. Upload or take a photo, which starts a job with progress.
3. Shows the preview image, then a list of traced objects. Each row has a
   checkbox, a name field (default "Tool 1", ...), a thickness field (mm), and
   its size.
4. "Add N fixtures" adds them and switches to the Objects tab.

A row whose outline is already in the scene (added from this card or by the
agent's `add_traced`, before a reload too) says "In the scene" with the
object's name instead of a checkbox, and the count leaves it out, so adding
the rest never puts a second copy on top of the first. The card tells them
apart by the outline's points, which a fixture keeps to the micron; a deleted
one is offered again. The folded card says how many are in the scene.

An object's own warnings sit under its row; the rest (a missing marker,
parallax) sit under the preview.

When tracing fails (markers missing), the card says exactly what to do. On the
Media tab the card has the whole message, so the job banner shows it only on
the other tabs.

The photo starts tracing as soon as it's uploaded; the job's stages show on
the card and in the job banner. The newest trace (`Clay.Tracing.latest/1`)
stays on the card, folded, so a phone that reloads mid-trace can still add
it. A traced fixture's panel, and the Tune tab when it's selected, set its
thickness.
